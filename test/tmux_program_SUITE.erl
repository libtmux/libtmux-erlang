-module(tmux_program_SUITE).
-compile(nowarn_missing_spec).
-export([all/0, groups/0, init_per_suite/1, end_per_suite/1, init_per_group/2,
         end_per_group/2, version_gate/1, exit_results/1, capture_limits/1,
         replaced_capture/1, retained_slots/1, controller_crash/1, setup_retirement/1,
         running_stop/1, launch_environment/1, independent_waits/1, descendant_retirement/1,
         literal_argv/1, owned_exit/1, owned_cleanup/1, slow_setup/1,
         default_capture/1, unread_output/1, replaced_unread_output/1,
         writing_descendant/1, piped_output/1, removed_pane/1, closed_terminal/1, cut_start/1,
         emptied_pane/1, unlisted_release/1, short_reply/1, lost_terminal_hold/1,
         unicode_and_vt/1]).

%% Shell text that keeps a program until its output is on the screen. tmux
%% answers the cursor position request after it has read what came before.
-define(SETTLE, "stty -echo -icanon min 1 time 0; printf '\\033[6n'; "
                "dd bs=1 count=1 >/dev/null 2>&1").

%% Outer: the program cases exercise a private native tmux and real PTYs.
all() -> [version_gate, {group, programs}].

groups() ->
    [{programs, [], [exit_results, literal_argv, owned_exit, owned_cleanup,
                     default_capture, launch_environment, independent_waits,
                     descendant_retirement, capture_limits, replaced_capture,
                     retained_slots, controller_crash, setup_retirement, running_stop,
                     slow_setup, unread_output, replaced_unread_output,
                     writing_descendant, piped_output, removed_pane, closed_terminal, cut_start,
                     emptied_pane, unlisted_release, short_reply, lost_terminal_hold,
                     unicode_and_vt]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(libtmux_erlang),
    Path = case os:getenv("LIBTMUX_TEST_TMUX") of
        false -> os:find_executable("tmux");
        Value -> Value
    end,
    Executable = list_to_binary(Path),
    {ok, #{exit_status := 0, stdout := Raw}} =
        tmux_transport:run(Executable, [<<"-V">>], #{timeout_ms => 900, max_stdout => 64}),
    {ok, Version} = tmux_version:parse(Raw),
    [{executable, Executable}, {version, Version} | Config].

end_per_suite(_) -> ok = application:stop(libtmux_erlang).

init_per_group(programs, Config) ->
    Version = proplists:get_value(version, Config),
    case tmux_capability:require(Version, program_owned) of
        ok -> Config;
        {error, #{code := unsupported_capability}} -> {skip, "managed programs require tmux 3.8"}
    end.

end_per_group(_, _) -> ok.

version_gate(Config) ->
    Executable = proplists:get_value(executable, Config),
    Version = proplists:get_value(version, Config),
    {ok, Dir} = tmux_test_sandbox:fixture_directory(),
    Marker = list_to_binary(filename:join(Dir, "ran")),
    Argv = [<<"/usr/bin/touch">>, Marker],
    Before = owned_controllers(),
    {error, #{code := invalid_program_options}} =
        tmux_program:start(Executable, Argv, #{width => 65535, height => 65535}),
    case tmux_capability:require(Version, program_owned) of
        ok -> ok;
        {error, #{found := Found, required := <<"3.8">>}} ->
            {error, #{code := unsupported_capability, found := Found, required := <<"3.8">>}} =
                tmux_program:run(Executable, Argv, #{})
    end,
    Before = owned_controllers(),
    {error, enoent} = file:read_file(Marker),
    Fixture = compile_fixture(Config, "setup"),
    Env = [{"LIBTMUX_TEST_PROGRAM_REAL", binary_to_list(Executable)},
           {"LIBTMUX_TEST_PROGRAM_BLOCK", "new-session"},
           {"LIBTMUX_TEST_PROGRAM_MARKER", binary_to_list(Marker)}],
    with_env([{"LIBTMUX_TEST_PROGRAM_VERSION", "tmux mystery"} | Env], fun() ->
        {error, #{code := invalid_tmux_version, component := client,
                  required := <<"3.8">>, outcome := not_started, cleanup := complete}} =
            tmux_program:run(Fixture, Argv, #{}),
        Before = owned_controllers(),
        {error, enoent} = file:read_file(Marker)
    end),
    %% A client below the supported floor is refused before any session exists.
    with_env([{"LIBTMUX_TEST_PROGRAM_VERSION", "tmux 3.3"} | Env], fun() ->
        {error, #{code := unsupported_capability, capability := program_owned,
                  found := <<"3.3">>, required := <<"3.8">>, cleanup := complete}} =
            tmux_program:run(Fixture, Argv, #{}),
        Before = owned_controllers(),
        {error, enoent} = file:read_file(Marker)
    end),
    case tmux_capability:require(Version, program_owned) of
        ok -> ok;
        {error, #{found := DaemonVersion}} ->
            with_env([{"LIBTMUX_TEST_PROGRAM_VERSION", "tmux 3.8"} | Env], fun() ->
                Refusal = tmux_program:run(Fixture, Argv, #{}),
                {error, enoent} = file:read_file(Marker),
                {error, #{code := unsupported_capability, capability := program_owned,
                          found := DaemonVersion, required := <<"3.8">>, cleanup := complete}} =
                    Refusal
            end),
            Before = owned_controllers()
    end.

owned_controllers() ->
    lists:sort([Pid || {_, Pid, worker, [tmux_owned_server]} <- supervisor:which_children(tmux_sup),
                      is_pid(Pid)]).

exit_results(Config) ->
    Executable = proplists:get_value(executable, Config),
    Code = <<"printf '<%s>\\n' \"$@\"; printf 'stderr\\n' >&2; printf '\\033['; exit 126">>,
    Argv = [<<"/bin/sh">>, <<"-c">>, Code, <<"program">>, <<>>, <<"literal; #{pane_id}">>],
    {ok, #{exit := {status, 126}, screen := Screen, pending_bytes := 2, cleanup := complete}} =
        tmux_program:run(Executable, Argv, #{}),
    {0, _} = binary:match(Screen, <<"<>\n<literal; #{pane_id}>\nstderr\n">>),
    {ok, #{exit := {signal, 9}, cleanup := complete}} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, <<"kill -KILL $$">>], #{}),
    {ok, Dir} = tmux_test_sandbox:fixture_directory(),
    Missing = list_to_binary(filename:join(Dir, "missing")),
    {error, #{code := program_launch_failed, stage := exec, cleanup := complete}} =
        tmux_program:run(Executable, [Missing], #{}).

literal_argv(Config) ->
    Executable = proplists:get_value(executable, Config),
    Literal = [<<"a b">>, <<"$HOME">>, <<>>, <<"semi;">>],
    Print = <<"printf '<%s>\\n' \"$@\"; ", ?SETTLE>>,
    Argv = [<<"/bin/sh">>, <<"-c">>, Print, <<"program">> | Literal],
    {ok, #{exit := {status, 0}, screen := Screen, cleanup := complete}} =
        tmux_program:run(Executable, Argv, #{}),
    {0, _} = binary:match(Screen, <<"<a b>\n<$HOME>\n<>\n<semi;>\n">>),
    {ok, Dir} = tmux_test_sandbox:fixture_directory(),
    Alone = filename:join(Dir, "one program; alone"),
    ok = file:write_file(Alone, <<"#!/bin/sh\nprintf 'arguments=%s\\n' \"$#\"\n",
                                  ?SETTLE, "\nexit 7\n">>),
    ok = file:change_mode(Alone, 8#700),
    {ok, #{exit := {status, 7}, screen := Single, cleanup := complete}} =
        tmux_program:run(Executable, [list_to_binary(Alone)], #{}),
    {0, _} = binary:match(Single, <<"arguments=0\n">>).

owned_exit(Config) ->
    Executable = proplists:get_value(executable, Config),
    %% The program ends as soon as its launch gate opens.
    {ok, #{exit := {status, 7}, cleanup := complete}} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, <<"exit 7">>], #{}),
    {ok, #{exit := {signal, 15}, cleanup := complete}} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, <<"kill -TERM $$">>], #{}).

%% Cleanup removes the program's pane and server, and no other session.
owned_cleanup(Config) ->
    Executable = proplists:get_value(executable, Config),
    tmux_test_fixture:with_server(Executable, fun(Bystander, Fixture) ->
        {ok, _} = tmux_session:create(Bystander,
            #{name => <<"kept">>, launch => #{argv => [<<"/bin/cat">>]}}),
        Kept = bystander(Bystander),
        {_, _, KeptPid} = Kept,
        ok = tmux_test_fixture:track_process(Fixture, KeptPid),
        %% The program reports the server and pane that tmux started it in.
        Code = <<"printf '%s,%s\\n' \"$TMUX\" \"$TMUX_PANE\"; ", ?SETTLE, "; exit 7">>,
        {ok, #{exit := {status, 7}, screen := Screen, cleanup := complete}} =
            tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, Code], #{width => 200}),
        [Line | _] = binary:split(Screen, <<"\n">>),
        [Socket, Daemon, _, <<"%", _/binary>>] = binary:split(Line, <<",">>, [global]),
        #{socket := Other} = tmux_test_fixture:info(Fixture),
        true = Socket =/= Other,
        {error, enoent} = file:read_link_info(Socket),
        {error, _} = tmux_identity:observe(binary_to_integer(Daemon)),
        Kept = bystander(Bystander)
    end).

%% The default byte limit holds a full default terminal of one-byte text:
%% 1,000 history lines and 24 rows of 80 columns, with their line ends.
default_capture(Config) ->
    Executable = proplists:get_value(executable, Config),
    Code = <<"i=0; while [ $i -lt 1023 ]; do printf '%080d\\n' $i; i=$((i+1)); done; ",
             ?SETTLE>>,
    {ok, #{exit := {status, 0}, screen := Screen, cleanup := complete,
           history := #{size := 1000, limit := 1000}}} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, Code], #{}),
    82864 = byte_size(Screen),
    {0, _} = binary:match(Screen, <<(binary:copy(<<"0">>, 80))/binary, "\n">>),
    Last = <<(binary:copy(<<"0">>, 76))/binary, "1022\n">>,
    {_, _} = binary:match(Screen, Last).

bystander(Server) ->
    {ok, Snapshot} = tmux_server:snapshot(Server),
    [Session] = tmux_snapshot:sessions(Snapshot),
    [Pane] = tmux_snapshot:panes(Snapshot),
    {tmux_model:get(id, Session), tmux_model:get(name, Session), tmux_model:get(pid, Pane)}.

launch_environment(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Directory} = tmux_test_sandbox:fixture_directory(),
    Cwd = list_to_binary(Directory),
    Value = <<"literal; #{pane_id}">>,
    Code = <<"[ -t 0 ] && [ -t 1 ] || exit 60; pwd -P; "
             "printf '<%s><%s>\\n' \"$PROGRAM_VALUE\" \"$PROGRAM_EMPTY\"; "
             "[ \"${PROGRAM_EMPTY+x}\" = x ] || exit 61; stty size; exit 17">>,
    {ok, #{exit := {status, 17}, screen := Screen, cleanup := complete}} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, Code],
            #{cwd => Cwd, env => #{<<"PROGRAM_VALUE">> => Value, <<"PROGRAM_EMPTY">> => <<>>},
              width => 72, height => 7}),
    Expected = <<Cwd/binary, "\n<", Value/binary, "><>\n7 72\n">>,
    {0, _} = binary:match(Screen, Expected).

independent_waits(Config) ->
    Executable = proplists:get_value(executable, Config),
    Code = <<"IFS= read -r line; printf 'complete %s\\n' \"$line\"; exit 23">>,
    {ok, {program, Controller, Token, _} = Program} =
        tmux_program:start(Executable, [<<"/bin/sh">>, <<"-c">>, Code], #{}),
    tmux_scope:run_or_error(fun() ->
        {ok, #{state := released}} = tmux_program:await_started(Program, 900),
        {error, #{code := await_timeout}} = tmux_program:await(Program, 0),
        Waits = [gen_server:send_request(Controller, {Token, await, make_ref()}) || _ <- [1, 2]],
        #{waiters := Waiters, stopping := Stopping} = sys:get_state(Controller),
        none = Stopping,
        2 = map_size(Waiters),
        Parent = self(),
        {Waiter, Monitor} = spawn_monitor(fun() ->
            Request = gen_server:send_request(Controller, {Token, await, make_ref()}),
            #{waiters := Registered} = sys:get_state(Controller),
            3 = map_size(Registered),
            Parent ! {waiting, self()},
            gen_server:receive_response(Request, infinity)
        end),
        tmux_scope:run_or_error(fun() ->
            receive {waiting, Waiter} -> ok after 900 -> ct:fail(waiter_registration_timeout) end,
            exit(Waiter, kill),
            receive {'DOWN', Monitor, process, Waiter, killed} -> ok
            after 900 -> ct:fail(waiter_retirement_timeout)
            end,
            {ok, #{bytes := 6}} = tmux_program:send_text(Program, <<"value\n">>),
            [First, First] = [gen_server:receive_response(Request, 900) || Request <- Waits],
            {reply, {ok, #{exit := {status, 23}, screen := Screen, cleanup := complete}}} = First,
            {_, _} = binary:match(Screen, <<"complete value\n">>),
            #{waiters := #{}} = sys:get_state(Controller)
        end, fun() ->
            exit(Waiter, kill),
            retire_process(Waiter, Monitor)
        end)
    end, fun() -> retire_program(Program) end).

descendant_retirement(Config) ->
    Executable = proplists:get_value(executable, Config),
    Fixture = compile_fixture(Config, "tree"),
    lists:foreach(fun(Mode) -> descendant_case(Executable, Fixture, Mode) end,
                  [complete, stop, owner_exit]).

descendant_case(Executable, Fixture, Mode) ->
    {ok, Directory} = tmux_test_sandbox:fixture_directory(),
    Fifo = list_to_binary(filename:join(Directory, "tree-ready")),
    {ok, #{exit_status := 0}} =
        tmux_transport:run(<<"/usr/bin/mkfifo">>, [Fifo], #{timeout_ms => 900}),
    Parent = self(),
    {Owner, OwnerMonitor} = spawn_monitor(fun() ->
        {ok, Program} = tmux_program:start(Executable, [Fixture, Fifo], #{}),
        Parent ! {program, self(), Program},
        receive finish -> ok end
    end),
    tmux_scope:run_or_error(fun() ->
        receive
            {program, Owner, Program} ->
                try collect_descendants(Program, Owner, Fifo, Mode)
                after
                    _ = tmux_program:stop(Program),
                    _ = tmux_program:await(Program, 900),
                    _ = tmux_program:release(Program)
                end;
            {'DOWN', OwnerMonitor, process, Owner, Reason} -> ct:fail({tree_setup_failed, Reason})
        after 900 -> ct:fail(tree_setup_timeout)
        end
    end, fun() ->
        Owner ! finish,
        retire_process(Owner, OwnerMonitor)
    end).

retire_process(Pid, Monitor) ->
    case is_process_alive(Pid) of
        false -> demonitor(Monitor, [flush]), ok;
        true ->
            receive {'DOWN', Monitor, process, Pid, _} -> ok
            after 900 ->
                exit(Pid, kill),
                receive {'DOWN', Monitor, process, Pid, _} ->
                    {error, fixture_process_did_not_finish}
                after 900 -> {error, fixture_process_cleanup_timeout}
                end
            end
    end.

collect_descendants({program, Controller, Token, _} = Program, Owner, Fifo, Mode) ->
    {ok, #{state := released}} = tmux_program:await_started(Program, 900),
    {ok, #{exit_status := 0, stdout := Ready}} =
        tmux_transport:run(<<"/bin/cat">>, [Fifo], #{timeout_ms => 900, max_stdout => 200}),
    [Leader, Child, Leader, Child] = binary:split(string:trim(Ready), <<"\t">>, [global]),
    #{target := #{server := Server, pane := Pane, daemon := Daemon},
      terminal_holder := Holder, ownership := Ownership} = sys:get_state(Controller),
    Leader = integer_to_binary(tmux_model:get(pid, Pane)),
    {ok, #{child_pid := HolderPid}} = tmux_transport:status(Holder),
    Identities = [observe(Pid) || Pid <- [Leader, Child, Daemon, integer_to_binary(HolderPid)]],
    {ok, #{endpoint := #{socket_path := Socket}}} = tmux_server:observation_context(Server),
    try
        Collection = gen_server:send_request(Controller, {Token, await, make_ref()}),
        #{waiters := Waiters} = sys:get_state(Controller),
        1 = map_size(Waiters),
        case Mode of
            complete ->
                {ok, #{bytes := 1}} = tmux_program:send_text(Program, <<"\n">>),
                {reply, {ok, #{exit := {status, 17}, screen := Screen, cleanup := complete}}} =
                    gen_server:receive_response(Collection, 900),
                {_, _} = binary:match(Screen, <<"final stdout\nfinal stderr\n">>);
            _ ->
                Code = case Mode of
                    stop -> {ok, stop_requested} = tmux_program:stop(Program), program_stopped;
                    owner_exit -> Owner ! finish, program_owner_exited
                end,
                {reply, {error, #{code := Code, cleanup := complete}}} =
                    gen_server:receive_response(Collection, 900)
        end,
        lists:foreach(fun({Pid, Identity}) ->
            {error, #{code := stale_server}} = tmux_identity:check(Identity, Pid)
        end, Identities),
        {error, enoent} = file:read_link_info(Socket),
        {error, enoent} = file:read_link_info(filename:dirname(Socket))
    after _ = tmux_server:stop_owned(Ownership)
    end.

capture_limits(Config) ->
    Executable = proplists:get_value(executable, Config),
    check_limit(Executable, <<"printf '%072d\\n' 1 2 3 4 5 6 7 8 9 10; exit 23">>, stdout, 23),
    check_limit(Executable, <<"printf '\\033]0;%0600d' 0; exit 24">>, pending, 24),
    {ok, #{screen := Screen, history := #{size := 2, collected := 7}, cleanup := complete}} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>,
            <<"printf 'line %s\\n' 1 2 3 4 5 6 7 8 9 10 11 12">>],
            #{width => 20, height => 4, history_lines => 2}),
    {_, _} = binary:match(Screen, <<"line 12\n">>).

check_limit(Executable, Code, Stream, Status) ->
    {error, #{code := output_limit, stream := Stream, exit := {status, Status},
              limit := 8, encoding := terminal_bytes, history := _, cleanup := complete} = Detail} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, Code], #{max_bytes => 8}),
    0 = map_size(maps:with([stdout, stderr, screen], Detail)).

replaced_capture(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Dir} = tmux_test_sandbox:fixture_directory(),
    Marker = list_to_binary(filename:join(Dir, "replacement")),
    Code = <<"if [ -f \"$1\" ]; then printf 'replacement\\n'; exit 0; fi; "
             "printf 'original\\n'; IFS= read -r line">>,
    Argv = [<<"/bin/sh">>, <<"-c">>, Code, <<"program">>, Marker],
    {ok, Program = {program, Controller, _, _}} = tmux_program:start(Executable, Argv, #{}),
    try
        {ok, #{state := released}} = tmux_program:await_started(Program, 900),
        #{worker := Worker, target := #{server := Server, pane := Pane}} = sys:get_state(Controller),
        Id = tmux_model:get(id, Pane),
        {ok, _} = tmux_pane:wait_for_text(Pane, <<"original">>, #{deadline_ms => 700}),
        {OldTty, Command} = pane_launch(Server, Id),
        {match, [Gate]} = re:run(Command, <<"libtmux-program-[0-9a-f]{24}">>,
                                [{capture, first, binary}]),
        ok = file:write_file(Marker, <<>>),
        %% The run ends once it sees the respawn. Hold it until the replacement ends.
        true = erlang:suspend_process(Worker),
        {ok, _} = tmux_target:run(Server, <<"respawn-pane">>, [<<"-k">>, <<"-t">>, Id]),
        {NewTty, Command} = pane_launch(Server, Id),
        true = OldTty =/= NewTty,
        {error, #{code := program_generation_changed, outcome := not_started}} =
            tmux_program:send_text(Program, <<"stale\n">>),
        {ok, Signal} = tmux_command:wait_for(Gate, signal),
        {ok, _} = tmux_server:command(Server, Signal, #{}),
        await_pane_state(Server, Id, <<"1|0\n">>),
        true = erlang:resume_process(Worker),
        {error, #{code := program_generation_changed, cleanup := complete}} =
            tmux_program:await(Program, infinity)
    after retire_program(Program)
    end.

%% From tmux 3.7 the pane stays alive while the run holds its terminal. The
%% result carries the exit and what tmux read after it. tmux reads 4,095 of the
%% 6,001 bytes first. If the kernel has not moved the rest by then, tmux closes
%% the terminal and the rest is lost. That is rare, so one of five runs must
%% have it all. Each one has the exit.
unread_output(Config) -> unread_output(proplists:get_value(executable, Config), 5).

unread_output(Executable, Runs) when Runs > 0 ->
    {Argv, Fifos} = tmux_test_fixture:unread_writer(),
    {ok, {program, Controller, _, _} = Program} =
        tmux_program:start(Executable, Argv, #{}),
    Last = try
        {ok, #{state := released}} = tmux_program:await_started(Program, infinity),
        #{target := #{daemon := Daemon}} = sys:get_state(Controller),
        ok = tmux_test_fixture:unread_exit({binary_to_integer(Daemon), Fifos}),
        {ok, #{exit := {status, 7}, screen := Screen, screen_settled := true,
               cleanup := complete}} = tmux_program:await(Program, infinity),
        binary:match(Screen, <<"001\n">>)
    after retire_program(Program)
    end,
    case Last of
        nomatch -> unread_output(Executable, Runs - 1);
        {_, _} -> ok
    end.

%% The pane is respawned between the exit and the capture. The replacement ends
%% with the same status, and its screen must not be reported.
replaced_unread_output(Config) ->
    Executable = proplists:get_value(executable, Config),
    Fixture = compile_fixture(Config, "setup"),
    {Argv, Fifos} = tmux_test_fixture:unread_writer(),
    {_, {Paused, Resume}} = tmux_test_fixture:unread_writer(),
    Env = [{"LIBTMUX_TEST_PROGRAM_REAL", binary_to_list(Executable)},
           {"LIBTMUX_TEST_PROGRAM_PAUSE", "capture-pane"},
           {"LIBTMUX_TEST_PROGRAM_READY", binary_to_list(Paused)},
           {"LIBTMUX_TEST_PROGRAM_RESUME", binary_to_list(Resume)}],
    with_env(Env, fun() ->
        {ok, {program, Controller, _, _} = Program} =
            tmux_program:start(Fixture, Argv, #{}),
        try
            {ok, #{state := released}} = tmux_program:await_started(Program, infinity),
            #{target := #{server := Server, pane := Pane, daemon := Daemon}} =
                sys:get_state(Controller),
            Id = tmux_model:get(id, Pane),
            ok = tmux_test_fixture:unread_exit({binary_to_integer(Daemon), Fifos}),
            {ok, #{exit_status := 0, stdout := <<"paused\n">>}} =
                tmux_transport:run(<<"/bin/cat">>, [Paused], #{timeout_ms => 5000, max_stdout => 32}),
            {ok, _} = tmux_target:run(Server, <<"respawn-pane">>,
                [<<"-k">>, <<"-t">>, Id, <<"--">>,
                 <<"/bin/sh">>, <<"-c">>, <<"printf 'other\\n'; exit 7">>]),
            await_pane_state(Server, Id, <<"1|7\n">>),
            {ok, #{exit_status := 0}} = tmux_transport:run(<<"/bin/sh">>,
                [<<"-c">>, <<"echo > \"$1\"">>, <<"resume">>, Resume], #{timeout_ms => 5000}),
            {error, #{code := program_generation_changed, cleanup := complete}} =
                tmux_program:await(Program, infinity)
        after retire_program(Program)
        end
    end).

%% A descendant that writes without a pause keeps the pane alive, and its screen
%% need not settle. The run returns the exit while the descendant still writes.
%% It keeps the first screen when tmux is too slow for a second read.
writing_descendant(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Program} = tmux_program:start(Executable, flood(), #{}),
    try
        {ok, #{state := released}} = tmux_program:await_started(Program, infinity),
        {ok, #{exit := {status, 7}, screen_settled := Settled, cleanup := complete}} =
            tmux_program:await(Program, 15000),
        true = is_boolean(Settled)
    after retire_program(Program)
    end,
    Env = [{"LIBTMUX_TEST_PROGRAM_REAL", binary_to_list(Executable)},
           {"LIBTMUX_TEST_PROGRAM_SLOW", "capture-pane"}],
    Slow = compile_fixture(Config, "setup"),
    with_env(Env, fun() -> false = settled_screen(Slow, 8) end).

%% tmux can close the terminal at the exit, which settles the screen. Most runs
%% see it stay open.
settled_screen(Client, Runs) when Runs > 0 ->
    {ok, #{exit := {status, 7}, screen := Screen, screen_settled := Settled,
           cleanup := complete}} =
        tmux_program:run(Client, flood(), #{deadline_ms => 15000}),
    {_, _} = binary:match(Screen, <<"bg\n">>),
    Settled andalso settled_screen(Client, Runs - 1).

flood() ->
    [<<"/bin/sh">>, <<"-c">>, <<"/usr/bin/timeout -s KILL 30 yes bg & sleep 0.3; exit 7">>].

%% A program can pipe its own pane. Cleanup stops the reader, so the run waits
%% until tmux has written the output to the pipe. The reader can still miss the
%% end, which then waits in the pipe.
piped_output(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Directory} = tmux_test_sandbox:fixture_directory(),
    [Release, Log] = [filename:join(Directory, Name) || Name <- ["release", "log"]],
    {ok, #{exit_status := 0}} = tmux_transport:run(
        <<"/usr/bin/mkfifo">>, [list_to_binary(Release)], #{timeout_ms => 5000}),
    Code = iolist_to_binary(["\"$0\" pipe-pane -t \"$TMUX_PANE\" \"read -r line < '", Release,
                             "'; exec cat > '", Log, "'\"; seq 1 200000; exit 7"]),
    {ok, {program, Controller, _, _} = Program} = tmux_program:start(Executable,
        [<<"/bin/sh">>, <<"-c">>, Code, Executable], #{deadline_ms => 30000}),
    try
        {ok, #{state := released}} = tmux_program:await_started(Program, infinity),
        #{target := #{server := Server, pane := Pane}} = sys:get_state(Controller),
        await_pane_state(Server, tmux_model:get(id, Pane), <<"0|7\n">>),
        {error, #{code := await_timeout}} = tmux_program:await(Program, 3000),
        ok = file:write_file(Release, <<"\n">>),
        {ok, #{exit := {status, 7}, cleanup := complete}} = tmux_program:await(Program, infinity),
        {ok, Bytes} = file:read_file(Log),
        true = length(binary:matches(Bytes, <<"\n">>)) > 100000
    after retire_program(Program)
    end.

%% A removed pane ends the run well before its deadline.
removed_pane(Config) ->
    Executable = proplists:get_value(executable, Config),
    Code = <<"trap '' HUP; \"$0\" kill-pane -t \"$TMUX_PANE\"; exec sleep 600">>,
    Started = erlang:monotonic_time(millisecond),
    {error, #{code := target_gone, cleanup := complete}} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, Code, Executable],
                         #{deadline_ms => 60000}),
    true = erlang:monotonic_time(millisecond) - Started < 30000.

await_pane_state(Server, Id, State) ->
    await_condition(fun() ->
        {ok, #{stdout := Current}} = tmux_target:run(Server, <<"display-message">>,
            [<<"-p">>, <<"-t">>, Id, <<"-F">>, <<"#{pane_dead}|#{pane_dead_status}">>]),
        Current =:= State
    end, erlang:monotonic_time(millisecond) + 5000).

pane_launch(Server, Id) ->
    Format = <<"#{pane_tty}\t#{pane_start_command_list}">>,
    {ok, #{stdout := Output}} = tmux_target:run(Server, <<"display-message">>,
        [<<"-p">>, <<"-t">>, Id, <<"-F">>, Format]),
    [Tty, Command] = binary:split(string:trim(Output, trailing, "\n"), <<"\t">>, [global]),
    {Tty, Command}.

retained_slots(Config) ->
    Executable = proplists:get_value(executable, Config),
    Argv = [<<"/usr/bin/true">>],
    Programs = [retain(Executable, Argv) || _ <- lists:seq(1, 8)],
    [First | _] = Programs,
    try
        {error, #{code := program_busy, outcome := not_started}} =
            tmux_program:start(Executable, Argv, #{}),
        ok = tmux_program:release(First),
        readmit(Executable, Argv, erlang:monotonic_time(millisecond) + 700)
    after lists:foreach(fun(Program) -> _ = tmux_program:release(Program) end, Programs)
    end.

retain(Executable, Argv) ->
    {ok, Program} = tmux_program:start(Executable, Argv, #{}),
    {ok, #{exit := {status, 0}, cleanup := complete}} = tmux_program:await(Program, 900),
    Program.

readmit(Executable, Argv, Deadline) ->
    case tmux_program:run(Executable, Argv, #{}) of
        {ok, #{exit := {status, 0}, cleanup := complete}} -> ok;
        {error, #{code := program_busy, outcome := not_started}} ->
            true = erlang:monotonic_time(millisecond) < Deadline,
            erlang:yield(),
            readmit(Executable, Argv, Deadline)
    end.

controller_crash(Config) ->
    Executable = proplists:get_value(executable, Config),
    Argv = [<<"/usr/bin/true">>],
    Retained = [retain(Executable, Argv) || _ <- lists:seq(1, 7)],
    try check_crash_slot(Executable, Argv)
    after lists:foreach(fun(Program) -> ok = tmux_program:release(Program) end, Retained)
    end.

check_crash_slot(Executable, Argv) ->
    {ok, {program, Controller, _, _} = Program} =
        tmux_program:start(Executable, [<<"/bin/cat">>], #{}),
    {ok, #{state := released}} = tmux_program:await_started(Program, 900),
    #{version_probe := none, ownership := {owned_server, Owned, _},
      terminal_holder := {transport, Holder, _, _},
      target := #{daemon := DaemonBytes, server := Server}} = sys:get_state(Controller),
    {ok, #{endpoint := #{socket_path := Socket}}} = tmux_server:observation_context(Server),
    {Daemon, Identity} = observe(DaemonBytes),
    OwnerMonitor = monitor(process, Owned),
    HolderMonitor = monitor(process, Holder),
    {ok, Pool} = tmux_registry:program_pool(),
    ok = sys:suspend(Holder),
    try
        ok = sys:suspend(Owned),
        try
            crash_controller(Controller, Pool),
            ok = tmux_identity:check(Identity, Daemon),
            {ok, _} = file:read_link_info(Socket),
            {error, #{code := program_busy, outcome := not_started}} =
                tmux_program:start(Executable, Argv, #{}),
            ok = sys:terminate(whereis(tmux_registry), normal, 900),
            await_condition(fun() ->
                case tmux_registry:program_pool() of
                    {ok, NewPool} -> NewPool =/= Pool;
                    {error, _} -> false
                end
            end, erlang:monotonic_time(millisecond) + 700),
            {error, #{code := program_busy, outcome := not_started}} =
                tmux_program:start(Executable, Argv, #{})
        after ok = sys:resume(Owned)
        end,
        wait_exit(OwnerMonitor, Owned),
        {error, #{code := stale_server}} = tmux_identity:check(Identity, Daemon),
        {error, enoent} = file:read_link_info(Socket),
        {error, #{code := program_busy, outcome := not_started}} =
            tmux_program:start(Executable, Argv, #{})
    after ok = sys:resume(Holder)
    end,
    wait_exit(HolderMonitor, Holder),
    readmit(Executable, Argv, erlang:monotonic_time(millisecond) + 700).

crash_controller(Controller, Pool) ->
    Monitor = monitor(process, Controller),
    ok = sys:terminate(Controller, test_controller_failure, 900),
    receive {'DOWN', Monitor, process, Controller, test_controller_failure} -> ok
    after 900 -> ct:fail(controller_still_alive)
    end,
    await_condition(fun() ->
        {ok, #{operations := Count}} = tmux_admission:stats(Pool),
        Count =:= 7 andalso not lists:keymember(Controller, 2, supervisor:which_children(tmux_sup))
    end, erlang:monotonic_time(millisecond) + 700).

await_condition(Check, Deadline) ->
    case Check() of
        true -> ok;
        false ->
            true = erlang:monotonic_time(millisecond) < Deadline,
            erlang:yield(),
            await_condition(Check, Deadline)
    end.

setup_retirement(Config) ->
    Executable = proplists:get_value(executable, Config),
    Fixture = compile_fixture(Config, "setup"),
    lists:foreach(fun(Mode) -> setup_case(Executable, Fixture, Mode) end, [stop, owner_exit]),
    with_probe(Executable, Fixture, fun stop_probe/3),
    probe_crash(Executable, Fixture).

compile_fixture(Config, Name) ->
    {ok, Directory} = tmux_test_sandbox:fixture_directory(),
    Fixture = list_to_binary(filename:join(Directory, Name)),
    Source = list_to_binary(filename:join(proplists:get_value(data_dir, Config), Name ++ ".c")),
    Compiler = list_to_binary(os:find_executable("cc")),
    {ok, #{exit_status := 0}} = tmux_transport:run(
        Compiler, [<<"-std=c11">>, <<"-Wall">>, <<"-Wextra">>, <<"-Werror">>,
                   Source, <<"-o">>, Fixture], #{timeout_ms => 900}),
    Fixture.

probe_crash(Executable, Fixture) ->
    Argv = [<<"/usr/bin/true">>],
    Retained = [retain(Executable, Argv) || _ <- lists:seq(1, 7)],
    try
        with_probe(Executable, Fixture, fun(Program, Probe, Identities) ->
            check_probe_slot(Program, Probe, Identities, Executable, Argv)
        end)
    after lists:foreach(fun(Program) -> ok = tmux_program:release(Program) end, Retained)
    end.

with_probe(Executable, Fixture, Check) ->
    {ok, Dir} = tmux_test_sandbox:fixture_directory(),
    Fifo = list_to_binary(filename:join(Dir, "probe-ready")),
    Marker = list_to_binary(filename:join(Dir, "application-ran")),
    {ok, #{exit_status := 0}} =
        tmux_transport:run(<<"/usr/bin/mkfifo">>, [Fifo], #{timeout_ms => 900}),
    Env = [{"LIBTMUX_TEST_PROGRAM_BLOCK", "-V"},
           {"LIBTMUX_TEST_PROGRAM_READY", binary_to_list(Fifo)},
           {"LIBTMUX_TEST_PROGRAM_REAL", binary_to_list(Executable)}],
    with_env(Env, fun() ->
        {ok, {program, Controller, _, _} = Program} =
            tmux_program:start(Fixture, [<<"/usr/bin/touch">>, Marker], #{deadline_ms => 120000}),
        {ok, #{exit_status := 0, stdout := Ready}} =
            tmux_transport:run(<<"/bin/cat">>, [Fifo], #{timeout_ms => 900, max_stdout => 200}),
        [Leader, Child, Leader, <<"-">>] = binary:split(string:trim(Ready), <<"\t">>, [global]),
        Identities = [observe(Pid) || Pid <- [Leader, Child]],
        #{version_probe := {transport, Probe, _}, ownership := none} = sys:get_state(Controller),
        ok = Check(Program, Probe, Identities),
        {error, enoent} = file:read_file(Marker),
        ok
    end).

stop_probe({program, Controller, _, _} = Program, Probe, Identities) ->
    ControllerMonitor = monitor(process, Controller),
    ProbeMonitor = monitor(process, Probe),
    ok = sys:suspend(Probe),
    try await_cleanup_timeout(Program, Controller, version_probe, not_started)
    after ok = sys:resume(Probe)
    end,
    wait_probe_retirement(ProbeMonitor, Probe, Identities),
    ok = tmux_program:release(Program),
    wait_exit(ControllerMonitor, Controller).

check_probe_slot({program, Controller, _, _}, Probe, Identities, Executable, Argv) ->
    Monitor = monitor(process, Probe),
    {ok, Pool} = tmux_registry:program_pool(),
    ok = sys:suspend(Probe),
    try
        crash_controller(Controller, Pool),
        lists:foreach(fun({Pid, Identity}) -> ok = tmux_identity:check(Identity, Pid) end, Identities),
        {error, #{code := program_busy, outcome := not_started}} =
            tmux_program:start(Executable, Argv, #{})
    after ok = sys:resume(Probe)
    end,
    wait_probe_retirement(Monitor, Probe, Identities),
    readmit(Executable, Argv, erlang:monotonic_time(millisecond) + 700).

wait_probe_retirement(Monitor, Probe, Identities) ->
    wait_exit(Monitor, Probe),
    lists:foreach(fun({Pid, Identity}) ->
        {error, #{code := stale_server}} = tmux_identity:check(Identity, Pid)
    end, Identities).

running_stop(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, {program, Controller, _, _} = Program} =
        tmux_program:start(Executable, [<<"/bin/cat">>], #{deadline_ms => 120000}),
    {ok, #{state := released}} = tmux_program:await_started(Program, 900),
    #{ownership := {owned_server, Owned, _} = Ownership,
      target := #{daemon := DaemonBytes, server := Server}} = sys:get_state(Controller),
    {ok, #{endpoint := #{socket_path := Socket}}} = tmux_server:observation_context(Server),
    {Daemon, Identity} = observe(DaemonBytes),
    OwnerMonitor = monitor(process, Owned),
    ControllerMonitor = monitor(process, Controller),
    ok = sys:suspend(Owned),
    try
        #{ownership := Ownership} = await_cleanup_timeout(Program, Controller, ownership, unknown),
        ok = tmux_identity:check(Identity, Daemon),
        {ok, _} = file:read_link_info(Socket)
    after ok = sys:resume(Owned)
    end,
    ok = tmux_server:stop_owned(Ownership),
    ok = tmux_program:release(Program),
    wait_exit(ControllerMonitor, Controller),
    wait_exit(OwnerMonitor, Owned),
    {error, #{code := stale_server}} = tmux_identity:check(Identity, Daemon),
    {error, enoent} = file:read_link_info(Socket).

%% Each step has the run's deadline, so a slow tmux still completes. One read of
%% a pane sends several display-message commands.
slow_setup(Config) ->
    Executable = proplists:get_value(executable, Config),
    Fixture = compile_fixture(Config, "setup"),
    Argv = [<<"/bin/sh">>, <<"-c">>, <<"exit 7">>],
    lists:foreach(fun(Step) ->
        Env = [{"LIBTMUX_TEST_PROGRAM_REAL", binary_to_list(Executable)},
               {"LIBTMUX_TEST_PROGRAM_SLOW", Step}],
        with_env(Env, fun() ->
            {Step, {ok, #{exit := {status, 7}, cleanup := complete}}} =
                {Step, tmux_program:run(Fixture, Argv, #{deadline_ms => 60000})}
        end)
    end, ["-V", "start-server", "wait-for", "display-message"]).

%% The run needs no entry for the release in the option catalogue.
unlisted_release(Config) ->
    Executable = proplists:get_value(executable, Config),
    Fixture = compile_fixture(Config, "setup"),
    Env = [{"LIBTMUX_TEST_PROGRAM_REAL", binary_to_list(Executable)},
           {"LIBTMUX_TEST_PROGRAM_VERSION", "tmux 3.99"},
           {"LIBTMUX_TEST_PROGRAM_DAEMON", "3.99"}],
    with_env(Env, fun() ->
        {ok, #{exit := {status, 7}, history := #{limit := 50}, cleanup := complete}} =
            tmux_program:run(Fixture, [<<"/bin/sh">>, <<"-c">>, <<"exit 7">>],
                             #{history_lines => 50, deadline_ms => 60000})
    end).

%% A tmux that is slow to fill in a format cuts its reply after some fields, or
%% takes a condition as false. Once is not another program's pane.
short_reply(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Dir} = tmux_test_sandbox:fixture_directory(),
    Client = filename:join(Dir, "client"),
    ok = file:make_symlink(Executable, filename:join(Dir, "tmux")),
    ok = file:write_file(Client, short_client()),
    ok = file:change_mode(Client, 8#700),
    lists:foreach(fun({Command, Fields}) ->
        Env = [{"LIBTMUX_TEST_PROGRAM_SHORT", Command},
               {"LIBTMUX_TEST_PROGRAM_FIELDS", Fields}],
        with_env(Env, fun() ->
            {Command, Fields, {ok, #{exit := {status, 7}, cleanup := complete}}} =
                {Command, Fields, tmux_program:run(list_to_binary(Client),
                    [<<"/bin/sh">>, <<"-c">>, <<"exit 7">>], #{deadline_ms => 60000})}
        end),
        {Command, Fields, ok} = {Command, Fields, file:del_dir(filename:join(Dir, "cut"))}
    end, [{"list-commands", "0"}, {"list-commands", "1"},
          {"new-session", "0"}, {"new-session", "3"}, {"applied", "none"},
          {"#{remain-on-exit}", "0"}, {"#{remain-on-exit}", "6"},
          {"pane_output_generation", "0"}, {"pane_output_generation", "5"},
          {"pane_output_generation", "7"}, {"pane_output_generation", "12"}]).

short_client() ->
    <<"#!/bin/sh\n"
      "dir=$(dirname \"$0\")\n"
      "case \"$*\" in *\"$LIBTMUX_TEST_PROGRAM_SHORT\"*)\n"
      "  if mkdir \"$dir/cut\" 2>/dev/null; then\n"
      "    [ \"$LIBTMUX_TEST_PROGRAM_FIELDS\" != none ] || { echo refused; exit 0; }\n"
      "    \"$dir/tmux\" \"$@\" > \"$dir/reply\"\n"
      "    status=$?\n"
      "    awk -v n=\"$LIBTMUX_TEST_PROGRAM_FIELDS\" '\n"
      "      NR > 1 { print; next }\n"
      "      { count = split($0, field, \"\\t\")\n"
      "        for (i = 1; i <= n && i <= count; i++) printf \"%s\\t\", field[i]\n"
      "        print \"\" }' \"$dir/reply\"\n"
      "    exit $status\n"
      "  fi;;\n"
      "esac\n"
      "exec \"$dir/tmux\" \"$@\"\n">>.

%% Without the hold, another pane can take the name of the program's terminal.
lost_terminal_hold(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, {program, Controller, _, _} = Program} = tmux_program:start(Executable,
        [<<"/bin/sh">>, <<"-c">>, <<"IFS= read -r line; exit 7">>], #{deadline_ms => 60000}),
    try
        {ok, #{state := released}} = tmux_program:await_started(Program, infinity),
        #{terminal_holder := Holder} = sys:get_state(Controller),
        {ok, #{child_pid := Child}} = tmux_transport:status(Holder),
        {ok, Identity} = tmux_identity:observe(Child),
        {ok, #{exit_status := 0}} = tmux_transport:run(<<"/bin/kill">>,
            [<<"-KILL">>, integer_to_binary(Child)], #{timeout_ms => 5000}),
        await_condition(fun() -> tmux_identity:check(Identity, Child) =/= ok end,
                        erlang:monotonic_time(millisecond) + 5000),
        {ok, _} = tmux_program:send_text(Program, <<"\n">>),
        {error, #{code := program_terminal_unavailable, cleanup := complete}} =
            tmux_program:await(Program, infinity)
    after retire_program(Program)
    end.

%% Verify UTF-8, combining marks, wide-char wrap, SGR stripping, CRLF/CR, tabs,
%% invalid UTF-8 replacement, pending UTF-8 byte counting, byte-limit cutoff
%% without partial code points, and non-ASCII literal argv.
unicode_and_vt(Config) ->
    Executable = proplists:get_value(executable, Config),
    Code = <<"printf 'caf\\303\\251   \\n';"
             "printf 'abcdefgh\\346\\227\\245\\n';"
             "printf 'e\\314\\201\\n';"
             "printf '\\033[31mred\\033[0m\\r\\n';"
             "printf 'ab\\rX\\n';"
             "printf 'A\\tB\\n';"
             "printf '\\360\\237\\232\\200\\n';"
             "printf 'bad:\\377\\376:\\200\\n'; ", ?SETTLE>>,
    {ok, #{exit := {status, 0}, screen := Screen, encoding := terminal_bytes,
           pending_bytes := 0, cleanup := complete}} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, Code],
                         #{width => 9, height => 14}),
    Expected = <<"caf", 16#c3, 16#a9, "\n",
                 "abcdefgh\n",
                 16#e6, 16#97, 16#a5, "\n",
                 "e", 16#cc, 16#81, "\n",
                 "red\n",
                 "Xb\n",
                 "A\tB\n",
                 16#f0, 16#9f, 16#9a, 16#80, "\n",
                 "bad:", 16#ef, 16#bf, 16#bd, 16#ef, 16#bf, 16#bd,
                 ":", 16#ef, 16#bf, 16#bd, "\n">>,
    {0, _} = binary:match(Screen, Expected),
    %% Pending escape with UTF-8 bytes counts raw bytes (2 for U+00E9) on both
    %% signed-char (x86_64) and unsigned-char (arm64) tmux builds.
    {ok, {program, Controller, _, _} = PendingProg} =
        tmux_program:start(Executable,
            [<<"/bin/sh">>, <<"-c">>,
             <<"stty -echo; printf '\\033]0;caf\\303\\251'; IFS= read -r _">>],
            #{height => 2}),
    try
        {ok, #{state := released}} = tmux_program:await_started(PendingProg, 5000),
        #{target := #{server := Server, pane := Pane}} = sys:get_state(Controller),
        Id = tmux_model:get(id, Pane),
        await_condition(fun() ->
            {ok, #{stdout := Out}} = tmux_target:run(Server, <<"capture-pane">>,
                [<<"-p">>, <<"-P">>, <<"-C">>, <<"-t">>, Id]),
            tmux_program:count_pending(string:trim(Out, trailing, "\n"), 0) =:= 9
        end, erlang:monotonic_time(millisecond) + 5000),
        {ok, #{bytes := 1}} = tmux_program:send_text(PendingProg, <<"\n">>),
        {ok, #{exit := {status, 0}, pending_bytes := 9, cleanup := complete}} =
            tmux_program:await(PendingProg, 5000)
    after retire_program(PendingProg)
    end,
    %% Boundary cutoff is all-or-nothing: exact 6 bytes pass, 5 omits screen.
    Cafe = <<"caf", 16#c3, 16#a9, "\n">>,
    CafeCode = <<"printf 'caf\\303\\251'; ", ?SETTLE>>,
    {ok, #{exit := {status, 0}, screen := Cafe, cleanup := complete}} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, CafeCode],
                         #{width => 10, height => 1, history_lines => 0, max_bytes => 6}),
    {error, #{code := output_limit, stream := stdout, limit := 5,
              exit := {status, 0}, cleanup := complete} = Over} =
        tmux_program:run(Executable, [<<"/bin/sh">>, <<"-c">>, CafeCode],
                         #{width => 10, height => 1, history_lines => 0, max_bytes => 5}),
    false = maps:is_key(screen, Over),
    %% Non-ASCII UTF-8 and raw non-UTF-8 bytes in argv reach the program intact.
    Utf8Arg1 = <<"caf", 16#c3, 16#a9>>,
    Utf8Arg2 = unicode:characters_to_binary("日本語"),
    RawArg = <<16#ff, 16#fe>>,
    Print = <<"printf '<%s>\\n' \"$1\" \"$2\"; printf '%s' \"$3\" | od -An -tx1; ", ?SETTLE>>,
    {ok, #{exit := {status, 0}, screen := ArgScreen, cleanup := complete}} =
        tmux_program:run(Executable,
            [<<"/bin/sh">>, <<"-c">>, Print, <<"prog">>, Utf8Arg1, Utf8Arg2, RawArg],
            #{width => 20, height => 5}),
    {0, _} = binary:match(ArgScreen, <<"<", Utf8Arg1/binary, ">\n<", Utf8Arg2/binary, ">\n">>),
    {_, _} = binary:match(ArgScreen, <<"ff fe">>).

%% respawn-pane -E ends the program and leaves its pane empty, with the same ID
%% and terminal, for text from any client. The second run ends its client at the byte limit.
emptied_pane(Config) ->
    Executable = proplists:get_value(executable, Config),
    %% From 3.8a tmux does not mark an emptied pane as dead.
    Emptied = case tmux_version:at_least(proplists:get_value(version, Config), <<"3.8a">>) of
        true -> <<"0|\n">>;
        false -> <<"1|\n">>
    end,
    lists:foreach(fun(Options) ->
        {ok, {program, Controller, _, _} = Program} = tmux_program:start(Executable,
            [<<"/bin/sh">>, <<"-c">>, <<"printf 'original\\n'; IFS= read -r line">>], Options),
        try
            {ok, #{state := released}} = tmux_program:await_started(Program, infinity),
            #{worker := Worker, target := #{server := Server, pane := Pane}} =
                sys:get_state(Controller),
            Id = tmux_model:get(id, Pane),
            true = erlang:suspend_process(Worker),
            {ok, _} = tmux_target:run(Server, <<"respawn-pane">>,
                                      [<<"-k">>, <<"-E">>, <<"-t">>, Id]),
            {ok, Input} = tmux_command:raw(<<"display-message">>, [<<"-I">>, <<"-t">>, Id]),
            Other = binary:copy(<<"other\n">>, 100),
            {ok, _} = tmux_server:command(Server, Input, #{stdin => Other}),
            await_pane_state(Server, Id, Emptied),
            true = erlang:resume_process(Worker),
            {Options, {error, #{code := program_generation_changed, cleanup := complete}}} =
                {Options, tmux_program:await(Program, infinity)}
        after retire_program(Program)
        end
    end, [#{}, #{max_bytes => 8}]).

%% A program that ignores SIGHUP and closes its terminal still runs. The run
%% reports no exit for it, and a stop ends it.
closed_terminal(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Dir} = tmux_test_sandbox:fixture_directory(),
    File = list_to_binary(filename:join(Dir, "closed-terminal")),
    Code = <<"trap '' HUP TERM; exec 0<&- 1>&- 2>&-; echo $$ >\"$1.new\"; "
             "mv \"$1.new\" \"$1\"; while :; do sleep 1; done">>,
    {ok, Program} = tmux_program:start(Executable,
        [<<"/bin/sh">>, <<"-c">>, Code, <<"program">>, File], #{deadline_ms => 120000}),
    try
        {ok, Text} = await_file(File, 200),
        {Pid, Identity} = observe(string:trim(Text)),
        {error, #{code := await_timeout}} = tmux_program:await(Program, 500),
        ok = tmux_identity:check(Identity, Pid),
        {ok, stop_requested} = tmux_program:stop(Program),
        {error, #{code := program_stopped, cleanup := complete}} =
            tmux_program:await(Program, infinity),
        {error, #{code := stale_server}} = tmux_identity:check(Identity, Pid)
    after retire_program(Program)
    end.

%% A start that ends early leaves tmux's start lock, or a socket whose daemon
%% is gone. Cleanup removes both and keeps a socket that another process serves.
cut_start(Config) ->
    Executable = proplists:get_value(executable, Config),
    Fixture = compile_fixture(Config, "setup"),
    lists:foreach(fun({Cut, Left}) ->
        cut_start(Executable, Fixture, Cut, fun(Program, _, Socket) ->
            Directory = filename:dirname(Socket),
            {ok, Left} = await_directory(Directory, Left, 200),
            {ok, stop_requested} = tmux_program:stop(Program),
            {Cut, {error, #{code := program_stopped, cleanup := complete}}} =
                {Cut, tmux_program:await(Program, infinity)},
            {error, enoent} = file:read_link_info(Directory)
        end)
    end, [{"lock", ["s.lock"]}, {"ready", ["s"]}]),
    cut_start(Executable, Fixture, "lock", fun(Program, Ownership, Socket) ->
        Directory = filename:dirname(Socket),
        {ok, _} = await_directory(Directory, ["s.lock"], 200),
        {ok, Listener} = gen_tcp:listen(0, [local, {ifaddr, {local, Socket}}, {active, false}]),
        try
            {ok, stop_requested} = tmux_program:stop(Program),
            {error, #{code := program_cleanup_incomplete, causes := #{ownership :=
                {error, #{process_cleanup := complete,
                          namespace_cleanup := socket_unverified}}}}} =
                tmux_program:await(Program, infinity),
            {ok, _} = file:read_link_info(Socket)
        after ok = gen_tcp:close(Listener)
        end,
        ok = tmux_server:stop_owned(Ownership),
        {error, enoent} = file:read_link_info(Directory)
    end).

cut_start(Executable, Fixture, Cut, Check) ->
    Env = [{"LIBTMUX_TEST_PROGRAM_REAL", binary_to_list(Executable)},
           {"LIBTMUX_TEST_PROGRAM_CUT", Cut}],
    with_env(Env, fun() ->
        {ok, {program, Controller, _, _} = Program} =
            tmux_program:start(Fixture, [<<"/bin/cat">>], #{deadline_ms => 120000}),
        try
            {owned_server, Owned, _} = Ownership = await_ownership(Controller, 200),
            #{socket := Socket} = sys:get_state(Owned),
            Check(Program, Ownership, Socket)
        after retire_program(Program)
        end
    end).

await_ownership(Controller, Attempts) when Attempts > 0 ->
    case sys:get_state(Controller) of
        #{ownership := {owned_server, _, _} = Ownership} -> Ownership;
        _ -> timer:sleep(50), await_ownership(Controller, Attempts - 1)
    end.

await_directory(Directory, Names, Attempts) ->
    case file:list_dir(Directory) of
        {ok, Names} -> {ok, Names};
        Other when Attempts =:= 0 -> Other;
        _ -> timer:sleep(50), await_directory(Directory, Names, Attempts - 1)
    end.

await_file(File, Attempts) ->
    case file:read_file(File) of
        {error, enoent} when Attempts > 0 -> timer:sleep(50), await_file(File, Attempts - 1);
        Result -> Result
    end.

await_cleanup_timeout(Program, Controller, Resource, Outcome) ->
    {ok, stop_requested} = tmux_program:stop(Program),
    #{cleanup_timer := Timer} = sys:get_state(Controller),
    %% Deliver the cleanup timer while the native resource is still held.
    Controller ! {timeout, Timer, cleanup},
    {error, #{code := program_cleanup_incomplete, cleanup := incomplete,
              primary := {error, #{code := program_stopped, outcome := Outcome}},
              causes := #{Resource := {error, #{code := cleanup_timeout}}},
              resources := Resources}} =
        tmux_program:await(Program, 900),
    Resources.

setup_case(Executable, Fixture, Mode) ->
    {ok, Dir} = tmux_test_sandbox:fixture_directory(),
    Fifo = list_to_binary(filename:join(Dir, "setup-ready")),
    Marker = list_to_binary(filename:join(Dir, "application-ran")),
    {ok, #{exit_status := 0}} =
        tmux_transport:run(<<"/usr/bin/mkfifo">>, [Fifo], #{timeout_ms => 900}),
    Env = [{"LIBTMUX_TEST_PROGRAM_BLOCK", "new-session"},
           {"LIBTMUX_TEST_PROGRAM_REAL", binary_to_list(Executable)},
           {"LIBTMUX_TEST_PROGRAM_READY", binary_to_list(Fifo)}],
    with_env(Env, fun() -> await_setup(Fixture, Mode, Fifo, Marker) end).

await_setup(Fixture, Mode, Fifo, Marker) ->
    Caller = self(),
    {Owner, OwnerMonitor} = spawn_monitor(fun() ->
        {ok, Program} = tmux_program:start(Fixture, [<<"/usr/bin/touch">>, Marker], #{}),
        Caller ! {setup, self(), Program},
        receive finish -> ok end
    end),
    try
        receive
            {setup, Owner, Program} -> stop_setup(Program, Owner, Mode, Fifo, Marker);
            {'DOWN', OwnerMonitor, process, Owner, Reason} -> ct:fail({setup_failed, Reason})
        after 900 -> ct:fail(setup_timeout)
        end,
        wait_exit(OwnerMonitor, Owner)
    after Owner ! finish
    end.

stop_setup({program, Controller, Token, _} = Program, Owner, Mode, Fifo, Marker) ->
    {ok, #{exit_status := 0, stdout := Ready}} =
        tmux_transport:run(<<"/bin/cat">>, [Fifo], #{timeout_ms => 900, max_stdout => 200}),
    [Leader, Child, Leader, Socket] = binary:split(string:trim(Ready), <<"\t">>, [global]),
    {error, #{code := await_timeout}} = tmux_program:await_started(Program, 0),
    #{ownership := {owned_server, Owned, _}, terminal_holder := none} = sys:get_state(Controller),
    #{endpoint := Endpoint, socket := Socket, phase := running} = sys:get_state(Owned),
    {ok, #{stdout := Daemon}} = tmux_target:run(Endpoint, <<"display-message">>, [<<"-p">>, <<"#{pid}">>]),
    Identities = [observe(Pid) || Pid <- [Leader, Child, string:trim(Daemon)]],
    Monitor = monitor(process, Controller),
    Collection = gen_server:send_request(Controller, {Token, await, make_ref()}),
    #{waiters := Waiters} = sys:get_state(Controller),
    1 = map_size(Waiters),
    Expected = case Mode of
        stop -> {ok, stop_requested} = tmux_program:stop(Program), program_stopped;
        owner_exit -> Owner ! finish, program_owner_exited
    end,
    {reply, {error, #{code := Expected, cleanup := complete}}} =
        gen_server:receive_response(Collection, 900),
    lists:foreach(fun({Pid, Identity}) ->
        {error, #{code := stale_server}} = tmux_identity:check(Identity, Pid)
    end, Identities),
    {error, enoent} = file:read_link_info(Socket),
    {error, enoent} = file:read_link_info(filename:dirname(Socket)),
    {error, enoent} = file:read_file(Marker),
    case Mode of
        stop -> ok = tmux_program:release(Program), Owner ! finish;
        owner_exit -> ok
    end,
    wait_exit(Monitor, Controller).

with_env(Env, Function) ->
    Previous = [{Name, os:getenv(Name)} || {Name, _} <- Env],
    lists:foreach(fun set_env/1, Env),
    try Function()
    after lists:foreach(fun set_env/1, Previous)
    end.

set_env({Name, false}) -> true = os:unsetenv(Name);
set_env({Name, Value}) -> true = os:putenv(Name, Value).

observe(Text) ->
    Pid = binary_to_integer(Text),
    {ok, Identity} = tmux_identity:observe(Pid),
    {Pid, Identity}.

wait_exit(Monitor, Pid) ->
    receive {'DOWN', Monitor, process, Pid, normal} -> ok
    after 900 -> ct:fail({retirement_timeout, Pid})
    end.

retire_program(Program) ->
    _ = tmux_program:stop(Program),
    _ = tmux_program:await(Program, 900),
    ok = tmux_program:release(Program).
