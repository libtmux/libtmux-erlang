-module(tmux_test_fixture).
-compile(nowarn_missing_spec).
-behaviour(gen_server).
-export([start/1, start/2, info/1, command/2, start_command/2, replace/1, close/1, ensure_closed/1,
         process_identity/1, same_process/2, track_process/2, with_server/2, with_server/3,
         with_client/4, client_session/1, unread_writer/0, unread_exit/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(READY_MS, 2500).
-define(READY_FORMAT, <<"#{pid}\t#{version}">>).

start(Executable) -> start(Executable, #{}).

start(Executable, Options) ->
    Log = maps:get(log_directory, Options, os:getenv("LIBTMUX_TEST_TMUX_LOG")),
    Session = maps:get(seed_session, Options, none),
    case tmux_test_sandbox:require() of
        ok -> gen_server:start(?MODULE, {self(), Executable, Log, Session}, []);
        Error -> Error
    end.
info(Fixture) -> gen_server:call(Fixture, info, 900).
replace(Fixture) -> gen_server:call(Fixture, replace, 5000).
close(Fixture) -> gen_server:call(Fixture, close, 1000).
track_process(Fixture, Pid) -> gen_server:call(Fixture, {track_process, Pid}, 900).

with_server(Executable, Function) ->
    with_server(Executable, #{}, Function).

with_server(Executable, Options, Function) ->
    {ok, Fixture} = start(Executable, Options),
    try
        #{socket := Socket} = info(Fixture),
        {ok, Server} = tmux_server:open(#{socket_path => Socket, executable => Executable}),
        try Function(Server, Fixture)
        after ok = tmux_server:close(Server)
        end
    after ok = ensure_closed(Fixture)
    end.

ensure_closed(Fixture) ->
    case is_process_alive(Fixture) of
        true -> close(Fixture);
        false -> ok
    end.

command(Fixture, Arguments) ->
    #{executable := Executable, socket := Socket} = info(Fixture),
    tmux_transport:run(Executable, [<<"-N">>, <<"-S">>, Socket | Arguments], #{}).

start_command(Fixture, Arguments) ->
    #{executable := Executable, socket := Socket} = info(Fixture),
    tmux_transport:start(Executable, [<<"-N">>, <<"-S">>, Socket | Arguments],
                         #{timeout_ms => 5000}).

%% A program that waits, writes 6,000 bytes and exits 7. One read by tmux takes
%% at most 4,096 of them.
unread_writer() ->
    {ok, Directory} = tmux_test_sandbox:fixture_directory(),
    [Ready, Release] = Fifos =
        [list_to_binary(filename:join(Directory, Name)) || Name <- ["ready", "release"]],
    {ok, #{exit_status := 0}} =
        tmux_transport:run(<<"/usr/bin/mkfifo">>, Fifos, #{timeout_ms => 5000}),
    Code = <<"printf '%s\\n' \"$$\" > \"$1\"; IFS= read -r line < \"$2\"; ",
             "printf '%06000d\\n' 1; exit 7">>,
    {[<<"/bin/sh">>, <<"-c">>, Code, <<"unread-writer">>, Ready, Release], {Ready, Release}}.

%% Stop the daemon while the program writes and exits. It then finds the exit
%% and unread output together.
unread_exit({Daemon, {Ready, Release}}) ->
    {ok, #{exit_status := 0, stdout := PidLine}} =
        tmux_transport:run(<<"/bin/cat">>, [Ready], #{timeout_ms => 5000, max_stdout => 32}),
    ok = signal(<<"-STOP">>, Daemon),
    try
        {ok, #{exit_status := 0}} = tmux_transport:run(<<"/bin/sh">>,
            [<<"-c">>, <<"echo > \"$1\"">>, <<"release">>, Release], #{timeout_ms => 5000}),
        ended(binary_to_integer(string:trim(PidLine)), erlang:monotonic_time(millisecond) + 5000)
    after ok = signal(<<"-CONT">>, Daemon)
    end.

signal(Name, Pid) ->
    {ok, #{exit_status := 0}} = tmux_transport:run(<<"/bin/kill">>,
        [Name, integer_to_binary(Pid)], #{timeout_ms => 5000}),
    ok.

ended(Pid, Deadline) ->
    case tmux_identity:observe(Pid) of
        {error, #{code := target_gone}} -> ok;
        {ok, _} ->
            true = erlang:monotonic_time(millisecond) < Deadline,
            timer:sleep(1),
            ended(Pid, Deadline)
    end.

%% Test-only control attachment. It does not qualify the public transport.
with_client(Fixture, Session, Environment, Function) ->
    #{executable := Executable, socket := Socket} = case Fixture of
        #{executable := _, socket := _} -> Fixture;
        _ -> info(Fixture)
    end,
    Port = open_port({spawn_executable, binary_to_list(Executable)},
        [binary, {line, 4096}, exit_status, use_stdio,
         {env, [{"TMUX", false}, {"TMUX_PANE", false} | Environment]},
         {args, ["-u", "-C", "-N", "-S", binary_to_list(Socket),
                 "attach-session", "-t", binary_to_list(Session)]}]),
    {os_pid, Pid} = erlang:port_info(Port, os_pid),
    Identity = process_identity(Pid),
    ok = case is_pid(Fixture) of
        true -> track_process(Fixture, Pid);
        false -> ok
    end,
    try
        Deadline = erlang:monotonic_time(millisecond) + 900,
        {ok, Budget} = client_attached(Port, tmux_control_codec:new(make_ref()),
            Deadline, 65536),
        {Name, Session} = client_session(Port, Deadline, Budget),
        Function(#{port => Port, name => Name})
    after
        case erlang:port_info(Port) of
            undefined -> ok;
            _ ->
                %% A wait may block this client's command queue. Detach
                %% through a separate client so cleanup cannot queue behind it.
                ClientName = <<"client-", (integer_to_binary(Pid))/binary>>,
                {ok, _} = tmux_transport:run(Executable,
                    [<<"-N">>, <<"-S">>, Socket, <<"detach-client">>,
                     <<"-t">>, ClientName], #{timeout_ms => 900, max_stdout => 0}),
                client_exit(Port, erlang:monotonic_time(millisecond) + 900, 65536)
        end,
        false = same_process(Pid, Identity)
    end.

client_session(#{port := Port}) -> client_session(Port);
client_session(Port) when is_port(Port) ->
    client_session(Port, erlang:monotonic_time(millisecond) + 900, 65536).

client_session(Port, Deadline, Budget) when Budget > 0 ->
    true = erlang:port_command(Port,
        <<"display-message -p 'fixture-client\t#{client_name}\t#{session_id}'\n">>),
    client_line(Port, Deadline, Budget);
client_session(_, _, _) -> error(client_output_limit).

%% Control stdin can become readable before the argv attachment is queued.
%% Match its empty native reply before submitting the identity probe.
client_attached(Port, Codec, Deadline, Budget) when Budget > 0 ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, {eol, Line}}} when byte_size(Line) < Budget ->
            NextBudget = Budget - byte_size(Line) - 1,
            {ok, Events, Next} = tmux_control_codec:feed(Codec, <<Line/binary, 10>>),
            case Events of
                [{block_end, #{flags := 0}, ok}] -> {ok, NextBudget};
                [{block_begin, #{flags := 0}}] ->
                    client_attached(Port, Next, Deadline, NextBudget);
                [{notification, _, _}] ->
                    client_attached(Port, Next, Deadline, NextBudget);
                _ -> error({client_attachment, Events})
            end;
        {Port, {data, {eol, _}}} -> error(client_output_limit);
        {Port, {data, {noeol, _}}} -> error(client_line_limit);
        {Port, {exit_status, Status}} -> error({client_exit, Status})
    after Remaining -> error(client_reply_timeout)
    end;
client_attached(_, _, _, _) -> error(client_output_limit).

client_line(Port, Deadline, Budget) when Budget > 0 ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, {eol, Line}}} when byte_size(Line) < Budget ->
            case Line of
                <<"fixture-client\t", Fields/binary>> ->
                    [Name, Session] = binary:split(Fields, <<"\t">>, [global]),
                    {Name, Session};
                _ -> client_line(Port, Deadline, Budget - byte_size(Line) - 1)
            end;
        {Port, {data, {eol, _}}} -> error(client_output_limit);
        {Port, {data, {noeol, _}}} -> error(client_line_limit);
        {Port, {exit_status, Status}} -> error({client_exit, Status})
    after Remaining -> error(client_reply_timeout)
    end;
client_line(_, _, _) -> error(client_output_limit).

client_exit(Port, Deadline, Budget) when Budget > 0 ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {exit_status, 0}} -> ok;
        {Port, {data, {_, Line}}} ->
            client_exit(Port, Deadline, Budget - byte_size(Line) - 1);
        {Port, {exit_status, Status}} -> error({client_exit, Status})
    after Remaining -> error(client_exit_timeout)
    end;
client_exit(_, _, _) -> error(client_output_limit).

init({Owner, Executable, Log, Session}) ->
    Monitor = monitor(process, Owner),
    {ok, Directory} = tmux_test_sandbox:fixture_directory(),
    try create(Executable, Directory, Log, Session) of
        State -> {ok, State#{owner_monitor => Monitor, cleaned => false,
                            tracked_processes => #{}}}
    catch Class:Reason:Stack ->
        ok = file:del_dir_r(Directory),
        erlang:raise(Class, Reason, Stack)
    end.

%% The client starts the daemon, prints its pid and version, then blocks on a
%% channel nobody signals. That line proves the server accepted a command, and
%% closing the channel retires the client, helper and daemon together.
create(Executable, Directory, Log, Session) ->
    Socket = list_to_binary(filename:join(Directory, "s")),
    {Verbose, Where} = verbose_log(Log),
    Arguments = [<<"-u">> | Verbose] ++ [<<"-S">>, Socket, <<"-f">>, <<"/dev/null">>]
        ++ startup(Session) ++ [<<";">>, <<"wait-for">>, <<"fixture-lifetime">>],
    Deadline = erlang:monotonic_time(millisecond) + ?READY_MS,
    {ok, Handle} = tmux_transport:start_channel(Executable, Arguments,
        Where#{startup_timeout_ms => ?READY_MS}),
    try
        {ok, #{helper_pid := HelperPid}} = tmux_transport:await_started(Handle, ?READY_MS),
        Pid = server_pid(ready_line(Handle, Deadline, <<>>)),
        #{executable => Executable, socket => Socket, directory => Directory,
          log_directory => Log, seed_session => Session,
          transport => Handle, server_pid => Pid, server_identity => process_identity(Pid),
          helper_pid => HelperPid, helper_identity => process_identity(HelperPid)}
    catch Class:Reason:Stack ->
        _ = tmux_transport:close(Handle),
        erlang:raise(Class, Reason, Stack)
    end.

startup(none) ->
    [<<"start-server">>, <<";">>,
     <<"set-option">>, <<"-s">>, <<"exit-empty">>, <<"off">>, <<";">>,
     <<"display-message">>, <<"-p">>, ?READY_FORMAT];
startup(Session) ->
    %% Old tmux releases need a session target to print a format.
    [<<"new-session">>, <<"-d">>, <<"-s">>, Session, <<"/bin/cat">>, <<";">>,
     <<"display-message">>, <<"-p">>, <<"-t">>, Session, ?READY_FORMAT].

%% LIBTMUX_TEST_TMUX_LOG names a directory that receives tmux's -vv client and
%% server logs, which CI keeps when a job fails.
verbose_log(false) -> {[], #{}};
verbose_log(Directory) ->
    Absolute = filename:absname(Directory),
    ok = filelib:ensure_path(Absolute),
    {[<<"-vv">>], #{cwd => unicode:characters_to_binary(Absolute)}}.

ready_line(Handle, Deadline, Seen) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {tmux_transport, Handle, {data, stdout, Sequence, Bytes}} ->
            Joined = <<Seen/binary, Bytes/binary>>,
            case binary:split(Joined, <<"\n">>) of
                [Line, <<>>] -> Line;
                [_] when byte_size(Joined) =< 128 ->
                    ok = tmux_transport:ack(Handle, stdout, Sequence),
                    ready_line(Handle, Deadline, Joined);
                _ -> error({server_readiness, Joined})
            end;
        {tmux_transport, Handle, {data, stderr, _, Bytes}} -> error({server_stderr, Bytes});
        {tmux_transport, Handle, {eof, stdout}} -> error({server_exited, Seen})
    after Remaining -> error(server_readiness_timeout)
    end.

server_pid(Line) ->
    [Pid, _Version] = binary:split(Line, <<"\t">>),
    binary_to_integer(Pid).

handle_call(info, _From, State) -> {reply, maps:without([transport, owner_monitor], State), State};
handle_call(replace, _From, #{executable := Executable, directory := Directory,
                            socket := Socket, log_directory := Log, seed_session := Session} = State) ->
    ok = retire(State),
    case file:delete(Socket) of
        ok -> ok;
        {error, enoent} -> ok
    end,
    try create(Executable, Directory, Log, Session) of
        Replacement ->
            Next = maps:merge(State, Replacement#{tracked_processes => #{}}),
            {reply, ok, Next}
    catch Class:Reason:Stack ->
        ok = file:del_dir_r(Directory),
        {stop, normal, {error, {Class, Reason, Stack}}, State#{cleaned => true}}
    end;
handle_call({track_process, Pid}, _From, State) ->
    Identity = process_identity(Pid),
    Tracked = maps:get(tracked_processes, State),
    {reply, ok, State#{tracked_processes => Tracked#{Pid => Identity}}};
handle_call(close, _From, State) ->
    Cleaned = cleanup(State),
    {stop, normal, ok, Cleaned}.

handle_cast(_, State) -> {noreply, State}.

handle_info({'DOWN', Monitor, process, _, _}, #{owner_monitor := Monitor} = State) ->
    {stop, normal, cleanup(State)};
handle_info(_, State) -> {noreply, State}.

terminate(_, #{cleaned := true}) -> ok;
terminate(_, State) -> _ = cleanup(State), ok.

cleanup(#{directory := Directory} = State) ->
    ok = retire(State),
    ok = file:del_dir_r(Directory),
    State#{cleaned => true}.

retire(#{transport := Handle, server_pid := Server,
          server_identity := ServerIdentity, helper_pid := Helper,
          helper_identity := HelperIdentity} = State) ->
    ok = tmux_transport:close(Handle),
    false = same_process(Server, ServerIdentity),
    false = same_process(Helper, HelperIdentity),
    maps:foreach(fun(Pid, Identity) ->
        false = same_process(Pid, Identity)
    end, maps:get(tracked_processes, State)),
    ok.

process_identity(Pid) ->
    {ok, Stat} = file:read_file("/proc/" ++ integer_to_list(Pid) ++ "/stat"),
    {Position, 2} = lists:last(binary:matches(Stat, <<") ">>)),
    Tail = binary:part(Stat, Position + 2, byte_size(Stat) - Position - 2),
    lists:nth(20, binary:split(Tail, <<" ">>, [global])).

same_process(Pid, Identity) ->
    try process_identity(Pid) =:= Identity
    catch error:{badmatch, {error, enoent}} -> false
    end.
