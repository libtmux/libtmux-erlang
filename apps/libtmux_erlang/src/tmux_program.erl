-module(tmux_program).
-moduledoc """
Run an application in a PTY on a private tmux server.

Pass the absolute path to tmux (`TmuxPath`) and a list of binary arguments
starting with the application's absolute path. tmux runs that argv without a
shell. The result reads history counters that tmux formats from 3.8. Check the
minimum with `tmux_capability:describe/1` and the feature `program_owned`.

`run/3` starts, awaits and releases the program. Use `start/3` when you need
to send input, wait from more than one process or request an early stop.
The caller that starts the program owns its lifetime.

`screen` holds the raw bytes from `capture-pane -p -S -` on a server started
with `-u` (UTF-8 mode). Attributes are dropped, trailing spaces are trimmed,
wrapped lines are split at `width` with `\n`, CRLF becomes `\n`, tabs are
kept, and invalid UTF-8 bytes become U+FFFD. `pending_bytes` counts bytes in
incomplete escape sequences from `capture-pane -p -P -C`, which leaves bytes
`>= 0x20` other than `\` literal (including `0x7f` DEL, and `0x80..0xff` on
unsigned-`char` builds such as arm64) and escapes the rest as `\ooo`. Each
literal byte and each octal escape counts as one byte. When `screen` or
`pending_bytes` exceeds the limit, `output_limit` omits `screen` altogether,
so no UTF-8 code point or escape sequence is ever cut.

When a program exits right after writing, the end of its output can be missing,
while the exit status or signal is exact.

See [Run a program in a private terminal](programs.md) for an executable
example, error codes, capture limits and cleanup recovery.
""".
-include_lib("kernel/include/file.hrl").
-export([start/3, run/3, await_started/2, await/2, send_text/2, stop/1, release/1]).
-export([submit_input/2, settled_capture/2, capture_result/5, capture_output/2, count_pending/2]).
-export_type([t/0, options/0, result/0, capture/0, history/0, error_code/0, error_detail/0]).
%% Time to read a screen again that keeps changing after its program has gone.
-define(SETTLE_MS, 1000).
%% What a run keeps of its deadline to hand over a capture.
-define(HANDOVER_MS, 250).
-define(TARGET_FORMAT, <<"#{pane_id}\t#{pane_pid}\t#{pid}\t#{pane_tty}">>).
-doc "A handle for one owned program and its retained result.".
-opaque t() :: tmux_program_owner:t().

-doc """
Resource limits and environment for an owned launch. tmux supplies PATH, SHELL,
PWD, TERM and its own variables after it has merged `env`, so values for those
do not reach the program. Its PATH is the PATH of the Erlang node.
""".
-type options() :: #{cwd => binary(), env => #{binary() => binary()},
    width => 1..65535, height => 1..65535, history_lines => 0..65535,
    max_bytes => 1..262144, deadline_ms => 1..600000}.

-doc """
The tmux history size, limit, line counters and generation. The counters are a
lower bound for the rows a screen lacks. tmux counts none with
`history_lines => 0` or on the alternate screen, and an erased history raises
`generation`, not `collected`.
""".
-type history() :: #{size := non_neg_integer(), limit := non_neg_integer(),
    added := non_neg_integer(), collected := non_neg_integer(), generation := non_neg_integer()}.

-doc """
The verified application exit, rendered terminal bytes and cleanup receipt.
`encoding := terminal_bytes` means raw bytes from `capture-pane -p -S -` on a
UTF-8 (`-u`) tmux server with no re-encoding: SGR attributes are dropped,
trailing spaces are trimmed, wrapped lines are split at `width` with `\n`,
CRLF is normalized to `\n`, tabs are kept, and invalid UTF-8 bytes become
U+FFFD. `screen_settled` is `false` when output was still arriving at the last
read, for example from a child that writes without a pause. `screen` then
lacks what came later. `true` does not prove that `screen` is complete: a
child can write again after the last read, and tmux can have lost the end of
the output of a program that exits right after writing.
""".
-type capture() :: #{exit := tmux_pane:exit(), screen := binary(),
    screen_settled := boolean(), encoding := terminal_bytes,
    history := history(), pending_bytes := non_neg_integer(), cleanup := complete}.

-doc """
Error codes returned by `tmux_program`. Delegated checks from
`tmux_capability`, `tmux_owned_server`, `tmux_pane`, `tmux_observe` or
`tmux_operation` can also return their own codes.
""".
-doc #{since => <<"0.0.4">>}.
-type error_code() :: invalid_program_launch | invalid_program_options |
    invalid_program_directory | invalid_option | invalid_environment |
    invalid_argument | unsupported_capability | invalid_program | invalid_text |
    command_limit | application_unavailable | invalid_tmux_version |
    program_client_probe_failed |
    program_busy | program_active | program_expired | program_not_running |
    program_input_busy | program_owner_exited | program_owner_unavailable |
    program_worker_failed | program_stopped | too_many_waiters | await_timeout |
    admission_expired | deadline | resource_expired | target_gone |
    program_generation_changed | program_terminal_unavailable |
    program_launch_failed | program_launch_unverified | program_action_unconfirmed |
    invalid_program_capture | output_limit | input_unconfirmed |
    program_cleanup_incomplete | cleanup_timeout | atom().

-doc "Structured failure returned by `tmux_program` operations.".
-doc #{since => <<"0.0.4">>}.
-type error_detail() :: #{code := error_code(), atom() => term()}.

-doc "A completed capture or a structured failure. A nonzero exit can have a complete capture.".
-type result() :: {ok, capture()} | {error, error_detail()}.

-doc """
Start a private terminal, await its result and release the result handle.
`TmuxPath` is the absolute path to the tmux executable.
""".
-spec run(TmuxPath :: binary(), Argv :: [binary()], options()) -> result().
run(TmuxPath, Argv, Options) ->
    maybe
        {ok, Program} ?= start(TmuxPath, Argv, Options),
        try await(Program, infinity)
        after _ = release(Program)
        end
    end.

-doc """
Admit a run and return its handle while native setup continues.
`TmuxPath` is the absolute path to the tmux executable. The deadline covers
setup, execution and capture. Cleanup is collected separately. Eight program
slots are shared across each Erlang node.
""".
-spec start(TmuxPath :: binary(), Argv :: [binary()], options()) ->
    {ok, t()} | {error, error_detail()}.
start(TmuxPath, Argv, Options) ->
    maybe
        {ok, #{deadline := Deadline} = Config} ?= prepare(TmuxPath, Argv, Options, now_ms()),
        case application:ensure_all_started(libtmux_erlang) of
            {ok, _} ->
                tmux_program_owner:start(Deadline, fun(Context) -> execute(Config, Context) end);
            {error, _} -> {error, #{code => application_unavailable, outcome => not_started}}
        end
    end.

-doc "Wait for the launch gate to open. Use `await/2` for the application result.".
-spec await_started(t(), timeout()) -> {ok, #{state := released}} | {error, error_detail()}.
await_started(Program, Timeout) -> tmux_program_owner:request(Program, started, Timeout).

-doc "Wait for the result and cleanup receipt. An `await_timeout` leaves the run active.".
-spec await(t(), timeout()) -> result().
await(Program, Timeout) -> tmux_program_owner:request(Program, await, Timeout).

-doc """
Send up to 2,000 literal input bytes to the live program. The program's terminal
settings govern how it reads the bytes. A second input request returns
`program_input_busy` while the first occupies the input slot.
""".
-spec send_text(t(), binary()) -> {ok, #{bytes := non_neg_integer()}} | {error, error_detail()}.
send_text(Program, Text) ->
    tmux_program_owner:send_text(Program, Text).

-doc "Request stop. Use `await/2` to collect the outcome and confirm retirement.".
-spec stop(t()) -> {ok, stop_requested | already_completed} | {error, error_detail()}.
stop(Program) -> tmux_program_owner:request(Program, stop, 900).

-doc "Discard a completed result. Native resources with unconfirmed retirement keep their slot.".
-spec release(t()) -> ok | {error, error_detail()}.
release(Program) -> tmux_program_owner:request(Program, release, 900).

execute(#{executable := Executable} = Config, Context) ->
    maybe
        ok ?= require_client(Config, Context),
        {ok, TimeLeft} ?= remaining(Config),
        Options = #{executable => Executable, startup_timeout_ms => TimeLeft},
        {ok, Ownership} ?= permit(allocate, Options, Config, Context),
        {ok, StartupTime} ?= remaining(Config),
        {ok, Server, Ownership} ?= tmux_owned_server:await_ready(Ownership, StartupTime),
        run_owned(Server, Config, Context)
    end.

permit(Stage, Detail, Config, {Controller, Token}) ->
    maybe
        {ok, TimeLeft} ?= remaining(Config),
        Controller ! {Token, self(), permit, Stage, Detail},
        receive
            {Token, Stage, Decision} -> Decision
        after TimeLeft -> {error, #{code => deadline}}
        end
    end.

prepare(<<"/", _/binary>> = Executable, [<<"/", _/binary>> | _] = Argv, Options, Started)
  when is_map(Options) ->
    Defaults = #{width => 80, height => 24, env => #{}, history_lines => 1000,
                 max_bytes => 131072, deadline_ms => 30000},
    Allowed = [cwd | maps:keys(Defaults)],
    Config = maps:merge(Defaults, Options),
    maybe
        ok ?= validate_options(Allowed, Options, Config),
        {ok, Flags} ?= tmux_args:options(maps:with([width, height, env], Config),
            [{width, dimension, <<"-x">>}, {height, dimension, <<"-y">>},
             {env, environment, <<"-e">>}]),
        {ok, Cwd} ?= directory(maps:get(cwd, Config, default)),
        {ok, Helper} ?= helper(),
        Tag = binary:encode_hex(crypto:strong_rand_bytes(12), lowercase),
        Run = #{executable => Executable, argv => Argv, flags => Flags, cwd => Cwd,
                history_lines => maps:get(history_lines, Config),
                max_bytes => maps:get(max_bytes, Config), helper => Helper,
                channel => <<"libtmux-program-", Tag/binary>>,
                diagnostic => <<"@libtmux-program-report-", Tag/binary>>,
                deadline => Started + maps:get(deadline_ms, Config)},
        %% Check argv size against a 99-byte placeholder socket before launch.
        {ok, _} ?= spawn_command(binary:copy(<<"s">>, 99), Run),
        {ok, Run#{executable := binary:copy(Executable), cwd := binary:copy(Cwd),
                  argv := [binary:copy(Arg) || Arg <- Argv],
                  flags := [binary:copy(Flag) || Flag <- Flags]}}
    end;
prepare(<<"/", _/binary>>, _, Options, _) when is_map(Options) ->
    {error, #{code => invalid_program_launch, path => [argv]}};
prepare(<<"/", _/binary>>, _, _, _) ->
    {error, #{code => invalid_program_options, path => []}};
prepare(_, _, _, _) ->
    {error, #{code => invalid_program_launch, path => [tmux]}}.

validate_options(Allowed, Options, #{width := Width, height := Height, history_lines := History,
                                     max_bytes := Bytes, deadline_ms := Deadline}) ->
    case maps:keys(maps:without(Allowed, Options)) of
        Unknown when Unknown =/= [] ->
            {error, #{code => invalid_program_options, path => [hd(lists:sort(Unknown))]}};
        [] when not is_integer(Width, 1, 65535) ->
            {error, #{code => invalid_program_options, path => [width]}};
        [] when not is_integer(Height, 1, 65535) ->
            {error, #{code => invalid_program_options, path => [height]}};
        [] when not is_integer(History, 0, 65535) ->
            {error, #{code => invalid_program_options, path => [history_lines]}};
        [] when Width * (Height + History) > 1048576 ->
            {error, #{code => invalid_program_options, path => [width, height, history_lines]}};
        [] when not is_integer(Bytes, 1, 262144) ->
            {error, #{code => invalid_program_options, path => [max_bytes]}};
        [] when not is_integer(Deadline, 1, 600000) ->
            {error, #{code => invalid_program_options, path => [deadline_ms]}};
        [] -> ok
    end.

directory(default) ->
    case file:get_cwd() of
        {ok, Path} -> directory(unicode:characters_to_binary(Path));
        {error, Reason} ->
            {error, #{code => invalid_program_directory, path => [cwd], reason => Reason}}
    end;
directory(<<"/", _/binary>> = Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = directory}} -> {ok, Path};
        {ok, _} ->
            {error, #{code => invalid_program_directory, path => [cwd], reason => enotdir}};
        {error, Reason} ->
            {error, #{code => invalid_program_directory, path => [cwd], reason => Reason}}
    end;
directory(_) -> {error, #{code => invalid_program_directory, path => [cwd]}}.

helper() ->
    case code:priv_dir(libtmux_erlang) of
        {error, _} -> {error, #{code => application_unavailable}};
        Priv ->
            Path = filename:absname(filename:join(Priv, "tmux_owned_io")),
            {ok, unicode:characters_to_binary(Path)}
    end.

require_client(#{executable := Executable} = Config, Context) ->
    maybe
        {ok, TimeLeft} ?= remaining(Config),
        {ok, #{exit_status := 0, stdout := Output}} ?=
            permit(probe_version, {Executable, TimeLeft}, Config, Context),
        {ok, Version} ?= tmux_version:parse(Output),
        tmux_capability:require(Version, program_owned)
    else
        {ok, Result} -> {error, Result#{code => program_client_probe_failed}};
        {error, {invalid_tmux_version, _}} ->
            {ok, #{minimum := Required}} = tmux_capability:describe(program_owned),
            {error, #{code => invalid_tmux_version, component => client, required => Required,
                hint => <<"Select a tmux executable whose -V output is valid.">>,
                outcome => not_started}};
        {error, _} = Error -> Error
    end.

run_owned(Server, #{history_lines := History} = Config, Context) ->
    maybe
        {ok, Version} ?= tmux_server:version(Server),
        ok ?= tmux_capability:require(Version, program_owned),
        {ok, #{endpoint := #{socket_path := Path}}} ?= tmux_server:observation_context(Server),
        {ok, Defaults} ?= pane_defaults(History),
        {ok, _} ?= submit(Server, Defaults, Config, 64),
        {ok, Spawn} ?= spawn_command(Path, Config),
        {ok, #{stdout := Spawned}} ?= submit(Server, Spawn, Config, 64),
        {ok, Target} ?= program_target(Server, Spawned, Config),
        hold_terminal(Target, Config, Context)
    end.

%% tmux_option refuses a release without a catalogue entry. A run needs only
%% these options, which every release with program_owned has.
pane_defaults(History) ->
    maybe
        {ok, Limit} ?= tmux_command:raw(<<"set-option">>,
            [<<"-g">>, <<"history-limit">>, integer_to_binary(History)]),
        {ok, Retain} ?= tmux_command:raw(<<"set-option">>,
            [<<"-g">>, <<"-w">>, <<"remain-on-exit">>, <<"on">>]),
        {ok, Message} ?= tmux_command:raw(<<"set-option">>,
            [<<"-g">>, <<"-w">>, <<"remain-on-exit-format">>, <<>>]),
        tmux_command:sequence([Limit, Retain, Message])
    end.

hold_terminal(#{tty := Tty} = Target, #{helper := Helper, deadline := Deadline} = Config,
              {_, Token} = Context) ->
    maybe
        {ok, Startup} ?= remaining(Config),
        {ok, Holder} ?= permit(hold_terminal, {Helper, Tty, Startup}, Config, Context),
        {ok, Pin} ?= await_terminal(Holder, Token, Deadline),
        run_program(Target, Pin, Config, Context)
    end.

await_terminal(Holder, Token, ReadyBy) ->
    receive
        {Token, Holder, ok} ->
            maybe
                {ok, #{phase := running, child_pid := Pid}} ?= tmux_transport:status(Holder),
                {ok, Identity} ?= tmux_identity:observe(Pid),
                {ok, {Pid, Identity}}
            else
                _ -> {error, #{code => program_terminal_unavailable}}
            end;
        {Token, Holder, {error, _} = Error} -> Error
    after max(0, ReadyBy - now_ms()) ->
        {error, #{code => program_terminal_unavailable}}
    end.

run_program(#{pane := Pane} = Target, Pin, Config, Context) ->
    Start = fun() -> release_gate(Target, Config, Context) end,
    maybe
        {ok, TimeLeft} ?= remaining(Config),
        {ok, #{exit := Outcome}} ?= tmux_pane:wait_exit(Pane, #{deadline_ms => TimeLeft}, Start),
        finish(Target, Pin, Outcome, Config)
    else
        {error, #{code := stale_pane} = Detail} ->
            {error, Detail#{code => program_generation_changed}};
        {error, _} = Error -> Error
    end.

release_gate(Target, #{channel := Channel} = Config, {Controller, Token} = Context) ->
    maybe
        {ok, Release} ?= tmux_command:wait_for(Channel, signal),
        ok ?= permit(release, none, Config, Context),
        ok ?= program_action(Target, Release, Config),
        Controller ! {Token, self(), started, Target},
        ok
    end.

spawn_command(Socket, #{helper := Helper, cwd := Cwd, executable := Executable,
    channel := Channel, diagnostic := ErrorOption, argv := Argv, flags := Flags}) ->
    Launch = [Helper, <<"--exec-program">>, Executable, Socket, Channel, Cwd, ErrorOption | Argv],
    tmux_command:raw(<<"new-session">>, [<<"-d">>, <<"-P">>, <<"-F">>, ?TARGET_FORMAT,
        <<"-s">>, <<"program">>] ++ Flags ++ [<<"--">> | Launch]).

%% The program waits at its gate, so a second read finds the same pane.
program_target(Server, Spawned, Config) ->
    case read_target(Server, Spawned, Config) of
        {error, #{code := program_generation_changed}} ->
            maybe
                {ok, Read} ?= tmux_command:raw(<<"display-message">>,
                    [<<"-p">>, <<"-t">>, <<"=program:">>, <<"-F">>, ?TARGET_FORMAT]),
                {ok, #{stdout := Again}} ?= submit(Server, Read, Config, 64),
                read_target(Server, Again, Config)
            end;
        Target -> Target
    end.

read_target(Server, Spawned, Config) ->
    maybe
        [Id, PidBytes, Daemon, <<"/dev/pts/", _/binary>> = Tty] ?=
            binary:split(string:trim(Spawned), <<"\t">>, [global]),
        {ok, TimeLeft} ?= remaining(Config),
        {ok, Pane} ?= tmux_observe:get(Server, pane, Id, #{deadline_ms => TimeLeft}),
        Pid = tmux_model:get(pid, Pane),
        true ?= is_integer(Pid) andalso Pid > 0,
        PidBytes ?= integer_to_binary(Pid),
        {ok, Identity} ?= tmux_identity:observe(Pid),
        {ok, #{server => Server, pane => Pane, identity => Identity,
               daemon => Daemon, tty => Tty, deadline => maps:get(deadline, Config)}}
    else
        {error, _} = Error -> Error;
        _ -> {error, #{code => program_generation_changed}}
    end.

-doc false.
-spec submit_input(map(), binary()) -> {ok, #{bytes := non_neg_integer()}} | {error, map()}.
submit_input(#{pane := Pane, deadline := Deadline} = Target, Text) ->
    Id = tmux_model:get(id, Pane),
    maybe
        {ok, Hex} ?= tmux_pane:literal_keys(Text),
        {ok, Send} ?= tmux_command:raw(<<"send-keys">>, [<<"-t">>, Id, <<"-H">>, <<"--">> | Hex]),
        ok ?= program_action(Target, Send, #{deadline => Deadline}),
        {ok, #{bytes => byte_size(Text)}}
    end.

program_action(#{server := Server, pane := Pane, identity := Identity,
                 daemon := Daemon, tty := Tty}, Effect, Config) ->
    Pid = tmux_model:get(pid, Pane),
    Id = tmux_model:get(id, Pane),
    PidBytes = integer_to_binary(Pid),
    Live = <<"#{&&:#{==:#{pane_pid},", PidBytes/binary, "},#{==:#{pane_dead},0}}">>,
    SamePane = <<"#{&&:#{==:#{pane_tty},", Tty/binary, "},#{==:#{pane_id},", Id/binary, "}}">>,
    Condition = <<"#{&&:#{==:#{pid},", Daemon/binary, "},#{&&:", SamePane/binary, ",", Live/binary, "}}">>,
    maybe
        ok ?= live_program(Identity, Pid),
        {ok, Marker} ?= tmux_command:raw(<<"display-message">>, [<<"-p">>, <<"applied">>]),
        {ok, Action} ?= tmux_command:to_config([Effect, Marker]),
        {ok, Command} ?= tmux_command:raw(<<"if-shell">>,
            [<<"-F">>, <<"-t">>, Id, <<"--">>, Condition, Action, <<"display-message -p refused">>]),
        recheck(fun() -> apply_action(Server, Command, Config) end)
    end.

apply_action(Server, Command, Config) ->
    maybe
        {ok, #{stdout := Response}} ?= submit(Server, Command, Config, 32),
        case Response of
            <<"applied\n">> -> ok;
            <<"refused\n">> -> {error, #{code => program_generation_changed, outcome => not_started}};
            _ -> {error, #{code => program_action_unconfirmed, outcome => unknown}}
        end
    end.

%% From tmux 3.7 a daemon that needs over 100 ms for a format stops there, exits
%% 0 and leaves the rest out. That looks like another program's pane, so try
%% once more. A refused action changed nothing.
recheck(Attempt) ->
    case Attempt() of
        {error, #{code := Code}} when Code =:= program_generation_changed;
                Code =:= program_launch_unverified; Code =:= invalid_program_capture ->
            Attempt();
        Result -> Result
    end.

live_program(Identity, Pid) ->
    case tmux_identity:check(Identity, Pid) of
        ok -> ok;
        {error, #{code := stale_server}} -> {error, #{code => program_generation_changed, outcome => not_started}};
        {error, _} = Error -> Error
    end.

finish(#{server := Server, pane := Pane, daemon := Daemon, tty := Tty}, {Holder, Identity},
       Outcome, #{diagnostic := <<"@", Channel/binary>> = Option, max_bytes := Limit} = Config) ->
    Id = tmux_model:get(id, Pane),
    PendingLimit = min(Limit, 4096),
    Metadata = <<"#{pane_id}\t#{pid}\t#{pane_tty}\t#{pane_dead}\t",
        "#{pane_output_generation}\t#{pane_dead_status}\t#{pane_dead_signal}\t#{", Option/binary, "}\t",
        "#{history_size}\t#{history_limit}\t#{history_added}\t#{history_collected}\t#{history_generation}">>,
    MissingReport = <<"#{&&:#{==:#{pane_id},", Id/binary, "},"
        "#{&&:#{==:#{pane_tty},", Tty/binary, "},#{==:#{", Option/binary, "},}}}">>,
    maybe
        {ok, Wait} ?= tmux_command:wait_for(Channel, wait),
        {ok, WaitAction} ?= tmux_command:to_config(Wait),
        {ok, Report} ?= tmux_command:raw(<<"if-shell">>,
            [<<"-F">>, <<"-t">>, Id, <<"--">>, MissingReport, WaitAction]),
        {ok, Read} ?= tmux_command:raw(<<"display-message">>,
            [<<"-p">>, <<"-t">>, Id, <<"-F">>, Metadata]),
        {ok, Pending} ?= tmux_command:raw(<<"capture-pane">>,
            [<<"-p">>, <<"-P">>, <<"-C">>, <<"-t">>, Id]),
        {ok, Display} ?= tmux_command:raw(<<"capture-pane">>,
            [<<"-p">>, <<"-t">>, Id, <<"-S">>, <<"-">>]),
        %% An emptied pane keeps its ID, its terminal and the exit of the program
        %% that respawn-pane ended. tmux refuses input for every other pane, and
        %% this client sends none.
        {ok, Emptied} ?= tmux_command:raw(<<"display-message">>, [<<"-I">>, <<"-t">>, Id]),
        {ok, Command} ?= tmux_command:sequence([Report, Read, Pending, Display, Emptied]),
        Capture = fun(Within) ->
            LimitBytes = Limit + 4 * PendingLimit + 256,
            maybe
                {ok, Output} ?= capture_output(submit(Server, Command, Within, LimitBytes), Id),
                ok ?= check_emptied(Output, Server, Emptied, Id, Within),
                ok ?= held_terminal(Identity, Holder),
                capture_result(Output, {Id, Daemon, Tty}, Outcome, Limit, PendingLimit)
            end
        end,
        settled_capture(fun(Within) -> recheck(fun() -> Capture(Within) end) end, Config)
    end.

%% While tmux still reads the ended program's output, the pane is alive and
%% pane_output_generation rises. A descendant can keep writing, so the reads
%% after the first one have a time of their own. The last read then stands.
-doc false.
-spec settled_capture(fun((map()) -> term()), map()) -> {ok, map()} | {error, map()}.
settled_capture(Capture, #{deadline := Deadline} = Config) ->
    case Capture(Config) of
        {{alive, Generation}, Result} ->
            Until = min(now_ms() + ?SETTLE_MS, Deadline - ?HANDOVER_MS),
            settle(Capture, Config#{deadline := Until}, Generation, Result);
        {dead, Result} -> settled(true, Result);
        {error, _} = Error -> Error
    end.

settle(Capture, Config, Generation, Result) ->
    case Capture(Config) of
        {{alive, Generation}, Same} -> settled(true, Same);
        {{alive, Next}, Later} -> settle(Capture, Config, Next, Later);
        {dead, Last} -> settled(true, Last);
        {error, #{code := Code}} when Code =:= deadline; Code =:= admission_expired ->
            settled(false, Result);
        {error, _} = Error -> Error
    end.

settled(Settled, {ok, Capture}) -> {ok, Capture#{screen_settled => Settled}};
settled(_, {error, _} = Error) -> Error.

held_terminal(Identity, Pid) ->
    case tmux_identity:check(Identity, Pid) of
        ok -> ok;
        {error, _} -> {error, #{code => program_terminal_unavailable}}
    end.

%% The sequence ends with the check for an emptied pane, so it succeeds for one.
-doc false.
-spec capture_output({ok, map()} | {error, map()}, binary()) ->
    {ok, {complete | limited, binary()}} | {error, map()}.
capture_output({ok, _}, _) -> {error, #{code => program_generation_changed}};
capture_output({error, #{code := command_error, stderr := <<"pane is not empty\n">>,
                         stdout := Output}}, _) -> {ok, {complete, Output}};
capture_output({error, #{code := command_error, stderr := Stderr} = Error}, Id) ->
    Missing = <<"can't find pane: ", Id/binary, "\n">>,
    case Stderr of
        Missing -> {error, #{code => target_gone}};
        _ -> {error, maps:remove(stdout, Error)}
    end;
capture_output({error, #{code := output_limit, stream := stdout, stdout := Prefix}}, _) ->
    {ok, {limited, Prefix}};
capture_output({error, Error}, _) -> {error, maps:remove(stdout, Error)}.

%% A screen over the byte limit ends the client before the check.
check_emptied({complete, _}, _, _, _, _) -> ok;
check_emptied({limited, _}, Server, Emptied, Id, Config) ->
    maybe
        {ok, _} ?= capture_output(submit(Server, Emptied, Config, 64), Id),
        ok
    end.

-doc false.
-spec capture_result({complete | limited, binary()}, {binary(), binary(), binary()},
    tmux_pane:exit(), pos_integer(), pos_integer()) ->
    {{dead | {alive, binary()}}, {ok, map()} | {error, map()}} | {error, map()}.
capture_result({State, Output}, Target, Outcome, Limit, PendingLimit) ->
    maybe
        [Header, Rest] ?= binary:split(Output, <<"\n">>),
        {ok, Terminal, Meta} ?= capture_header(Header, Target, Outcome),
        {Terminal, capture_body(binary:split(Rest, <<"\n">>), State, Meta, Limit, PendingLimit)}
    else
        {error, _} = Error -> Error;
        _ -> {error, #{code => invalid_program_capture}}
    end.

capture_header(Header, {Id, Daemon, Tty}, Outcome) ->
    maybe
        [Id, Daemon, Tty, Dead, Generation, Status, Signal, Report | Counters] ?=
            binary:split(Header, <<"\t">>, [global]),
        true ?= matches_exit(Outcome, Status, Signal),
        {ok, Meta} ?= capture_metadata(Outcome, Report, Counters),
        {ok, case Dead of <<"1">> -> dead; <<"0">> -> {alive, Generation} end, Meta}
    else
        {error, _} = Error -> Error;
        _ -> {error, #{code => program_generation_changed}}
    end.

capture_body([Pending, Bytes], State, Metadata, Limit, PendingLimit) ->
    PendingBytes = count_pending(Pending, 0),
    Meta = Metadata#{pending_bytes => PendingBytes},
    if
        PendingBytes > PendingLimit -> output_limit(pending, PendingLimit, Meta);
        State =:= limited orelse byte_size(Bytes) > Limit -> output_limit(stdout, Limit, Meta);
        true -> {ok, Meta#{screen => binary:copy(Bytes)}}
    end;
capture_body([_], limited, Meta, _, PendingLimit) ->
    output_limit(pending, PendingLimit, Meta);
capture_body(_, complete, _, _, _) ->
    {error, #{code => invalid_program_capture}}.

output_limit(Stream, Limit, Metadata) ->
    {error, Metadata#{code => output_limit, stream => Stream, limit => Limit}}.

%% cmd-capture-pane.c leaves bytes >= ' ' other than '\\' literal (including
%% 0x7f, and 0x80..0xff on unsigned-char builds) and escapes the rest as \ooo.
-doc false.
-spec count_pending(binary(), non_neg_integer()) -> non_neg_integer().
count_pending(<<$\\, A, B, C, Rest/binary>>, Count)
  when A >= $0, A =< $3, B >= $0, B =< $7, C >= $0, C =< $7 ->
    count_pending(Rest, Count + 1);
count_pending(<<_, Rest/binary>>, Count) -> count_pending(Rest, Count + 1);
count_pending(<<>>, Count) -> Count.

capture_metadata({status, 125}, <<Stage, Raw/binary>>, _) when byte_size(Raw) > 0 ->
    try binary_to_integer(Raw) of
        Errno ->
            {error, #{code => program_launch_failed, stage => launch_stage(Stage), errno => Errno}}
    catch error:badarg -> {error, #{code => invalid_program_capture}}
    end;
capture_metadata(Outcome, <<"S">>, [_, _, _, _, _] = Counters) ->
    try lists:map(fun binary_to_integer/1, Counters) of
        [Size, Max, Added, Collected, Generation] ->
            {ok, #{exit => Outcome, encoding => terminal_bytes,
                history => #{size => Size, limit => Max, added => Added,
                             collected => Collected, generation => Generation}}}
    catch error:badarg -> {error, #{code => invalid_program_capture}}
    end;
capture_metadata(_, <<>>, _) -> {error, #{code => program_launch_unverified}};
capture_metadata(_, _, _) -> {error, #{code => invalid_program_capture}}.

launch_stage($G) -> gate;
launch_stage($D) -> cwd;
launch_stage($X) -> exec;
launch_stage($B) -> acknowledgement;
launch_stage(_) -> unknown.

matches_exit({status, Code}, Status, <<>>) -> integer_to_binary(Code) =:= Status;
matches_exit({signal, Number}, <<>>, Signal) when is_integer(Number) ->
    integer_to_binary(Number) =:= Signal;
matches_exit({signal, Signal}, <<>>, Signal) when is_binary(Signal) -> true;
matches_exit(_, _, _) -> false.

submit(Server, Command, #{deadline := Deadline}, Limit) ->
    maybe
        {ok, Operation} ?= tmux_operation:start_before(Server, Command,
            #{max_stdout => Limit, max_stderr => 4096}, Deadline),
        case tmux_operation:await(Operation, max(0, Deadline - now_ms())) of
            {ok, _} = Success -> Success;
            {error, #{code := await_timeout}} ->
                _ = tmux_operation:cancel(Operation),
                {error, #{code => deadline, outcome => unknown}};
            {error, Error} -> {error, Error}
        end
    end.

remaining(#{deadline := Deadline}) ->
    case Deadline - now_ms() of
        Time when Time > 0 -> {ok, Time};
        _ -> {error, #{code => deadline}}
    end.

now_ms() -> erlang:monotonic_time(millisecond).
