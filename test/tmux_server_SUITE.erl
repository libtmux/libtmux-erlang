-module(tmux_server_SUITE).
-compile(nowarn_missing_spec).
-export([all/0, init_per_suite/1, end_per_suite/1,
         borrowed_commands/1, cancellation/1, client_deadline/1, full_endpoint_close/1,
         operation_owner/1, short_identity/1, stale_endpoint/1,
         replacement_endpoint/1, retirement_requests/1,
         ownership_transfer/1, transfer_timeout/1, endpoint_owner/1, admission_limits/1, result_retention/1,
         admission_expiry/1, registry_restart/1, command_origins/1,
         capability_bootstrap/1, typed_kill/1, typed_kill_stale/1,
         typed_kill_dispatch_replacement/1]).

%% Outer: real tmux commands, operation ownership and borrowed-server survival.
all() -> [borrowed_commands, cancellation, client_deadline, full_endpoint_close,
          operation_owner, short_identity, stale_endpoint,
          replacement_endpoint, retirement_requests,
          ownership_transfer, transfer_timeout, endpoint_owner, admission_limits, result_retention,
          admission_expiry, registry_restart, command_origins, capability_bootstrap,
          typed_kill, typed_kill_stale, typed_kill_dispatch_replacement].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(libtmux_erlang),
    Executable = case os:getenv("LIBTMUX_TEST_TMUX") of
        false -> os:find_executable("tmux");
        Path -> Path
    end,
    true = is_list(Executable),
    [{executable, unicode:characters_to_binary(Executable)} | Config].

end_per_suite(_) -> ok = application:stop(libtmux_erlang).

typed_kill(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        #{server_pid := Pid, server_identity := Identity} = tmux_test_fixture:info(Fixture),
        #{transport := Lifetime} = sys:get_state(Fixture),
        {ok, #{cleanup := complete, outcome := success}} = tmux_server:kill(Server),
        {_, #{cleanup := complete}} = tmux_transport:await(Lifetime, 900),
        false = tmux_test_fixture:same_process(Pid, Identity)
    end),
    Executable = proplists:get_value(executable, Config),
    {ok, ok} = tmux_server:with_owned(#{executable => Executable}, fun(Server) ->
        {error, #{code := owned_server_requires_stop, submitted := false}} =
            tmux_server:kill(Server),
        {ok, #{phase := open}} = tmux_server:status(Server),
        ok
    end).

typed_kill_stale(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        #{server_pid := OldPid, server_identity := OldIdentity} =
            tmux_test_fixture:info(Fixture),
        ok = tmux_test_fixture:replace(Fixture),
        false = tmux_test_fixture:same_process(OldPid, OldIdentity),
        #{server_pid := Pid, server_identity := Identity} = tmux_test_fixture:info(Fixture),
        {ok, _} = tmux_test_fixture:command(Fixture,
            [<<"set-option">>, <<"-s">>, <<"command-alias[91]">>,
             <<"list-commands=set-option -s @kill-probe touched ; lscm">>]),
        {error, #{code := stale_server, submitted := false}} = tmux_server:kill(Server),
        true = tmux_test_fixture:same_process(Pid, Identity),
        Expected = <<(integer_to_binary(Pid))/binary, $\n>>,
        {ok, #{stdout := Expected}} = tmux_test_fixture:command(Fixture,
            [<<"lscm">>, <<"-F">>, <<"#{pid}">>, <<"kill-server">>]),
        Read = [<<"lscm">>, <<"-F">>, <<"#{@kill-probe}">>, <<"kill-server">>],
        {ok, #{stdout := <<>>}} = tmux_test_fixture:command(Fixture, Read),
        {ok, _} = tmux_test_fixture:command(Fixture,
            [<<"list-commands">> | tl(Read)]),
        {ok, #{stdout := <<"touched\n">>}} = tmux_test_fixture:command(Fixture, Read)
    end).

typed_kill_dispatch_replacement(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        Executable = proplists:get_value(executable, Config),
        tmux_test_fixture:with_server(Executable, fun(_, Replacement) ->
            #{socket := Socket, server_pid := OldPid, server_identity := OldIdentity} =
                tmux_test_fixture:info(Fixture),
            #{socket := OtherSocket, server_pid := NewPid, server_identity := NewIdentity} =
                tmux_test_fixture:info(Replacement),
            Suffix = integer_to_binary(erlang:unique_integer([positive])),
            Ready = <<"kill-preflight-", Suffix/binary>>,
            Gate = <<"kill-dispatch-", Suffix/binary>>,
            {ok, Listener} = tmux_test_fixture:start_command(Fixture,
                [<<"wait-for">>, Ready]),
            {ok, _} = tmux_transport:await_started(Listener, 900),
            Alias = <<"list-commands=wait-for -S ", Ready/binary,
                      " ; wait-for ", Gate/binary, " ; lscm">>,
            {ok, _} = tmux_test_fixture:command(Fixture,
                [<<"set-option">>, <<"-s">>, <<"command-alias[91]">>, Alias]),
            Parent = self(),
            {Caller, Monitor} = spawn_monitor(fun() ->
                Parent ! {kill_result, self(), tmux_server:kill(Server)}
            end),
            try
                {ok, #{cleanup := complete}} = tmux_transport:await(Listener, 900),
                {ok, #{owner := Endpoint}} = tmux_server:status(Server),
                ok = sys:suspend(Endpoint),
                try
                    {ok, _} = tmux_test_fixture:command(Fixture,
                        [<<"wait-for">>, <<"-S">>, Gate]),
                    #{operations := Operations} = sys:get_state(Endpoint),
                    [#{stage := preflight, handle := Preflight}] = maps:values(Operations),
                    {ok, #{cleanup := complete}} = tmux_transport:await(Preflight, 900),
                    swap_socket_paths(Socket, OtherSocket, fun() ->
                        ok = sys:resume(Endpoint),
                        receive
                            {kill_result, Caller,
                             {error, #{code := stale_server, outcome := not_started,
                                       cleanup := complete}}} -> ok;
                            {kill_result, Caller, Result} -> ct:fail({replacement_kill, Result})
                        after 900 -> ct:fail(missing_kill_result)
                        end,
                        true = tmux_test_fixture:same_process(OldPid, OldIdentity),
                        true = tmux_test_fixture:same_process(NewPid, NewIdentity),
                        Expected = <<(integer_to_binary(NewPid))/binary, $\n>>,
                        {ok, #{stdout := Expected}} = tmux_test_fixture:command(Fixture,
                            [<<"list-commands">>, <<"-F">>, <<"#{pid}">>, <<"kill-server">>])
                    end)
                after _ = sys:resume(Endpoint)
                end,
                receive {'DOWN', Monitor, process, Caller, normal} -> ok
                after 900 -> ct:fail(kill_caller_alive)
                end
            after
                exit(Caller, kill),
                _ = tmux_transport:close(Listener)
            end
        end)
    end).

capability_bootstrap(Config) ->
    with_server(Config, fun(Setup, Fixture) ->
        Executable = proplists:get_value(executable, Config),
        Client = case os:getenv("LIBTMUX_TEST_CLIENT_TMUX") of
            false -> Executable;
            Path -> unicode:characters_to_binary(Path)
        end,
        {ok, _} = tmux_session:create(Setup,
            #{name => <<"capabilities">>, launch => #{argv => [<<"/bin/cat">>]}}),
        Read = [<<"list-commands">>, <<"-F">>,
                <<"#{@capability-probe}">>, <<"list-sessions">>],
        lists:foreach(fun(Hook) ->
            {ok, #{exit_status := 0}} = tmux_test_fixture:command(Fixture,
                [<<"set-hook">>, <<"-g">>, Hook,
                 <<"set-option -g @capability-probe hook">>])
        end, [<<"after-display-message">>, <<"after-show-options">>]),
        {ok, #{stdout := <<>>}} = tmux_test_fixture:command(Fixture, Read),
        #{socket := Socket} = tmux_test_fixture:info(Fixture),
        {ok, Server} = tmux_server:open(#{socket_path => Socket,
                                       executable => Client}),
        try
            {ok, Version} = tmux_server:version(Server),
            {ok, #{stdout := Native}} = tmux_test_fixture:command(Fixture,
                [<<"list-commands">>, <<"-F">>,
                 <<"#{version}">>, <<"list-sessions">>]),
            {ok, Version} = tmux_version:parse(<<"tmux ", Native/binary>>),
            {ok, #{stdout := <<>>}} = tmux_test_fixture:command(Fixture, Read),
            {ok, _} = tmux_server:command(Server, raw(<<"list-sessions">>, []), #{}),
            {ok, #{stdout := <<>>}} = tmux_test_fixture:command(Fixture, Read),
            {ok, _} = tmux_test_fixture:command(Fixture,
                [<<"display-message">>, <<"-p">>, <<"positive hook control">>]),
            {ok, #{stdout := <<"hook\n">>}} = tmux_test_fixture:command(Fixture, Read),
            {ok, _} = tmux_test_fixture:command(Fixture,
                [<<"set-option">>, <<"-s">>, <<"command-alias[91]">>,
                 <<"list-sessions=set-option -g @native-alias preserved ; ls">>]),
            {ok, _} = tmux_server:command(Server, raw(<<"list-sessions">>, []), #{}),
            {ok, #{stdout := <<"preserved\n">>}} = tmux_test_fixture:command(Fixture,
                [<<"list-commands">>, <<"-F">>,
                 <<"#{@native-alias}">>, <<"list-sessions">>])
        after ok = tmux_server:close(Server)
        end,
        {ok, _} = tmux_test_fixture:command(Fixture,
            [<<"set-option">>, <<"-s">>, <<"command-alias[92]">>,
             <<"list-commands=set-option -g @capability-probe alias ; lscm">>]),
        {ok, Aliased} = tmux_server:open(#{socket_path => Socket,
                                        executable => Client}),
        try
            {ok, #{stdout := <<"alias\n">>}} = tmux_test_fixture:command(Fixture,
                [<<"lscm">> | tl(Read)])
        after ok = tmux_server:close(Aliased)
        end
    end).

command_origins(Config) ->
    with_server(Config, fun(First, _) ->
        {ok, Session} = tmux_session:create(First,
            #{name => <<"first">>, launch => #{argv => [<<"/bin/cat">>]}}),
        {ok, Snapshot} = tmux_server:snapshot(First),
        [Pane] = tmux_snapshot:panes(Snapshot),
        {ok, Rename} = tmux_session:rename_command(Session, <<"renamed">>),
        {ok, Resize} = tmux_pane:resize_command(Pane, #{width => 60}),
        with_server(Config, fun(Second, _) ->
            {ok, Other} = tmux_session:create(Second,
                #{name => <<"second">>, launch => #{argv => [<<"/bin/cat">>]}}),
            Id = tmux_model:get(id, Session),
            Id = tmux_model:get(id, Other),
            lists:foreach(fun(Command) ->
                {error, #{code := different_owner, outcome := error,
                          submitted := false, cleanup := complete}} =
                    tmux_server:command(Second, Command, #{})
            end, [Rename, Resize]),
            {ok, Unchanged} = tmux_session:get(Second, Id),
            <<"second">> = tmux_model:get(name, Unchanged),
            {ok, #{exit_status := 0, cleanup := complete}} =
                tmux_server:command(First, Rename, #{}),
            {ok, Fresh} = tmux_session:get(First, Id),
            <<"renamed">> = tmux_model:get(name, Fresh),
            <<"first">> = tmux_model:get(name, Session)
        end)
    end).

borrowed_commands(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        #{server_pid := Pid, socket := Socket} = tmux_test_fixture:info(Fixture),
        {ok, Origin} = tmux_server:origin(Server),
        {ok, Server} = tmux_server:from_origin(Origin),
        {ok, _} = tmux_server:version(Server),
        {error, #{code := stale_reference}} = tmux_server:from_origin(make_ref()),
        Expected = <<(integer_to_binary(Pid))/binary, $\n>>,
        {ok, #{stdout := Expected, cleanup := complete, outcome := success}} =
            tmux_server:command(Server, raw(<<"display-message">>, [<<"-p">>, <<"#{pid}">>]), #{}),
        {error, #{code := command_error, exit_status := 1, outcome := error,
                  cleanup := complete}} =
            tmux_server:command(Server, raw(<<"no-such-tmux-command">>, []), #{}),
        {error, #{code := unsupported_identity_guarantee}} =
            tmux_operation:start(Server, raw(<<"list-sessions">>, []),
                                 #{identity => same_connection}),
        Missing = <<Socket/binary, "-absent">>,
        {error, _} = tmux_server:open(#{socket_path => Missing,
                                      executable => proplists:get_value(executable, Config)}),
        {error, enoent} = file:read_file_info(Missing),
        ok = tmux_server:close(Server),
        ok = tmux_server:close(Server),
        {error, #{code := stale_reference}} = tmux_server:from_origin(Origin),
        {ok, #{stdout := Expected}} = tmux_test_fixture:command(Fixture,
            [<<"display-message">>, <<"-p">>, <<"#{pid}">>])
    end).

cancellation(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        Blocked = [begin
            {ok, Op} = tmux_operation:start(Server,
                raw(<<"wait-for">>, [integer_to_binary(N)]), #{deadline_ms => 5000}),
            {ok, #{phase := sent}} = tmux_operation:await_started(Op, 900),
            Op
        end || N <- lists:seq(1, 3)],
        {ok, Queued} = tmux_operation:start(Server,
            raw(<<"set-option">>, [<<"-g">>, <<"@queued">>, <<"ran">>]), #{}),
        {ok, #{phase := queued}} = tmux_operation:status(Queued),
        {error, #{code := await_timeout}} = tmux_operation:await(Queued, 0),
        {ok, cancelled_before_send} = tmux_operation:cancel(Queued),
        {error, #{outcome := cancelled_before_send, cleanup := complete}} =
            tmux_operation:await(Queued, 900),
        lists:foreach(fun(Op) ->
            {ok, cancel_requested} = tmux_operation:cancel(Op),
            {error, #{outcome := unknown, cleanup := complete}} = tmux_operation:await(Op, 900)
        end, Blocked),
        {ok, #{exit_status := 1}} = tmux_test_fixture:command(Fixture,
            [<<"show-option">>, <<"-gv">>, <<"@queued">>]),
        {ok, #{operations := 0, command_bytes := 0, active_bytes := 0}} =
            tmux_server:status(Server)
    end).

raw(Name, Arguments) -> {ok, Command} = tmux_command:raw(Name, Arguments), Command.

%% Every cancelled operation pushes one of the 64 retained results out.
full_endpoint_close(Config) ->
    with_server(Config, fun(Server, _Fixture) ->
        lists:foreach(fun(_) ->
            {ok, _} = tmux_target:run(Server, <<"display-message">>, [<<"-p">>, <<"kept">>], #{})
        end, lists:seq(1, 64)),
        fill_endpoint(Server),
        ok = tmux_server:close(Server)
    end).

fill_endpoint(Server) ->
    case tmux_operation:start(Server, raw(<<"wait-for">>, [<<"full">>]), #{deadline_ms => 60000}) of
        {ok, _} -> fill_endpoint(Server);
        {error, #{code := busy}} -> ok
    end.

%% The client ends at the operation's deadline before the endpoint's own timer.
client_deadline(Config) ->
    with_server(Config, fun(Server, _Fixture) ->
        {ok, {operation, Endpoint, _, Lease} = Operation} = tmux_operation:start(Server,
            raw(<<"wait-for">>, [<<"client-deadline">>]), #{deadline_ms => 2000}),
        _ = sys:replace_state(Endpoint, fun(#{operations := Operations} = State) ->
            #{Lease := #{timer := Timer} = Op} = Operations,
            _ = erlang:cancel_timer(Timer),
            State#{operations := Operations#{Lease := Op#{timer := none}}}
        end),
        {error, #{code := deadline, cleanup := complete}} = tmux_operation:await(Operation, 20000)
    end).

operation_owner(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        Parent = self(),
        {Owner, Monitor} = spawn_monitor(fun() ->
            {ok, Op} = tmux_operation:start(Server, raw(<<"wait-for">>, [<<"owner">>]),
                                           #{deadline_ms => 5000}),
            {ok, _} = tmux_operation:await_started(Op, 900),
            Parent ! {owned, self(), Op},
            receive finish -> ok end
        end),
        Op = receive {owned, Owner, Handle} -> Handle
             after 900 -> ct:fail(owner_start_timeout)
             end,
        {error, #{code := await_timeout}} = tmux_operation:await(Op, 0),
        exit(Owner, kill),
        receive {'DOWN', Monitor, process, Owner, killed} -> ok
        after 900 -> ct:fail(owner_exit_timeout)
        end,
        {error, #{code := owner_down, outcome := unknown, cleanup := complete}} =
            tmux_operation:await(Op, 900),
        {ok, #{operations := 0, active_bytes := 0}} = tmux_server:status(Server),
        {ok, #{exit_status := 0}} = tmux_test_fixture:command(Fixture,
            [<<"display-message">>, <<"-p">>, <<"#{pid}">>])
    end).

%% A tmux that is slow to fill in a format cuts the identity reply. Only a
%% complete reply shows another daemon.
short_identity(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Dir} = tmux_test_sandbox:fixture_directory(),
    Client = filename:join(Dir, "client"),
    ok = file:make_symlink(Executable, filename:join(Dir, "tmux")),
    ok = file:write_file(Client, probe_client()),
    ok = file:change_mode(Client, 8#700),
    with_server(Config, fun(_, Fixture) ->
        #{socket := Socket, server_pid := Pid} = tmux_test_fixture:info(Fixture),
        {ok, Server} = tmux_server:open(#{socket_path => Socket,
                                         executable => list_to_binary(Client)}),
        try
            {ok, Version} = tmux_server:version(Server),
            {ok, Origin} = tmux_server:origin(Server),
            PidText = integer_to_binary(Pid),
            Pane = <<PidText/binary, $\n>>,
            Command = fun(Replies) ->
                _ = [ok = file:write_file(filename:join(Dir, "reply." ++ integer_to_list(N)), Reply)
                     || {N, Reply} <- lists:enumerate(Replies)],
                Result = tmux_server:command(Server,
                    raw(<<"display-message">>, [<<"-p">>, <<"#{pid}">>]), #{deadline_ms => 30000}),
                {Replies, []} = {Replies, filelib:wildcard("reply.*", Dir)},
                Result
            end,
            NoPid = <<>>, NoVersion = <<PidText/binary, "\t\n">>,
            _ = [{Cut, {ok, #{stdout := Pane}}} = {Cut, Command([Cut])}
                 || Cut <- [NoPid, <<$\n>>, NoVersion]],
            {error, #{code := invalid_server_identity, submitted := false}} =
                Command([NoPid, NoPid]),
            {error, #{code := invalid_tmux_version, submitted := false}} =
                Command([NoVersion, NoVersion]),
            {ok, Server} = tmux_server:from_origin(Origin),
            {ok, #{stdout := Pane}} = Command([]),
            Other = iolist_to_binary([integer_to_binary(Pid + 1), $\t,
                                      tmux_version:format(Version), $\n]),
            {error, #{code := stale_server, submitted := false}} = Command([NoPid, Other]),
            {error, #{code := stale_reference}} = tmux_server:from_origin(Origin)
        after ok = tmux_server:close(Server)
        end
    end).

probe_client() ->
    <<"#!/bin/sh\n"
      "dir=$(dirname \"$0\")\n"
      "case \"$*\" in *list-commands*)\n"
      "  for reply in \"$dir\"/reply.*; do\n"
      "    [ -e \"$reply\" ] || break\n"
      "    cat \"$reply\"\n"
      "    rm \"$reply\"\n"
      "    exit 0\n"
      "  done;;\n"
      "esac\n"
      "exec \"$dir/tmux\" \"$@\"\n">>.

stale_endpoint(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        {ok, Origin} = tmux_server:origin(Server),
        {ok, Watch, #{owner := Endpoint, generation := Generation,
                      admission := Admission}} = tmux_server:watch_closing(Server),
        ok = tmux_test_fixture:close(Fixture),
        {error, #{code := stale_server, submitted := false}} =
            tmux_server:command(Server, raw(<<"new-session">>, [<<"-d">>]), #{}),
        receive {tmux_server_closing, Endpoint, Generation, Watch, invalidated} -> ok
        after 900 -> ct:fail(missing_parent_invalidation)
        end,
        {ok, #{open := false}} = tmux_admission:stats(Admission),
        ok = tmux_server:unwatch_closing(Server, Watch),
        {error, #{code := stale_reference}} = tmux_server:watch_closing(Server),
        {error, #{code := stale_reference}} = tmux_server:from_origin(Origin),
        {ok, #{operations := 0, active_bytes := 0}} = tmux_server:status(Server)
    end).

replacement_endpoint(Config) ->
    with_server(Config, fun(OldServer, Fixture) ->
        #{socket := Socket, server_pid := OldPid} = tmux_test_fixture:info(Fixture),
        {ok, OldSession} = tmux_session:create(OldServer,
            #{name => <<"original">>, launch => #{argv => [<<"cat">>]}}),
        {ok, OldSnapshot} = tmux_server:snapshot(OldServer),
        Fingerprint = fun(Snapshot) ->
            #{server_instance := Instance} = tmux_snapshot:metadata(Snapshot),
            {ok, Key} = tmux_identity:fingerprint(Instance),
            Key
        end,
        OldKey = Fingerprint(OldSnapshot),
        Executable = proplists:get_value(executable, Config),
        {ok, Reconnected} = tmux_server:open(#{socket_path => Socket,
                                             executable => Executable}),
        try
            {ok, ReconnectedSnapshot} = tmux_server:snapshot(Reconnected),
            OldKey = Fingerprint(ReconnectedSnapshot),
            #{generation := OldGeneration} = tmux_snapshot:metadata(OldSnapshot),
            #{generation := ReconnectedGeneration} =
                tmux_snapshot:metadata(ReconnectedSnapshot),
            false = OldGeneration =:= ReconnectedGeneration
        after ok = tmux_server:close(Reconnected)
        end,
        [OldWindow] = tmux_snapshot:windows(OldSnapshot),
        [OldPane] = tmux_snapshot:panes(OldSnapshot),
        #tmux_model:session{id = SessionId} = OldSession,
        #tmux_model:window{id = WindowId} = OldWindow,
        #tmux_model:pane{id = PaneId} = OldPane,
        {ok, Origin} = tmux_server:origin(OldServer),
        ok = tmux_test_fixture:replace(Fixture),
        #{socket := Socket, server_pid := NewPid} = tmux_test_fixture:info(Fixture),
        true = NewPid =/= OldPid,
        {ok, NewServer} = tmux_server:open(#{socket_path => Socket,
                                           executable => Executable}),
        try
            {ok, #tmux_model:session{id = SessionId}} = tmux_session:create(NewServer,
                #{name => <<"replacement">>, launch => #{argv => [<<"cat">>]}}),
            {ok, NewSnapshot} = tmux_server:snapshot(NewServer),
            false = OldKey =:= Fingerprint(NewSnapshot),
            [#tmux_model:window{id = WindowId}] = tmux_snapshot:windows(NewSnapshot),
            [#tmux_model:pane{id = PaneId}] = tmux_snapshot:panes(NewSnapshot),
            {error, #{code := stale_server, submitted := false}} =
                tmux_session:rename(OldSession, <<"forbidden">>),
            {error, #{code := stale_reference}} = tmux_window:kill(OldWindow),
            {error, #{code := stale_reference}} = tmux_pane:kill(OldPane),
            {error, #{code := stale_reference}} = tmux_server:from_origin(Origin),
            ok = tmux_server:close(OldServer),
            Expected = <<(integer_to_binary(NewPid))/binary, $\n>>,
            {ok, #{stdout := Expected}} = tmux_test_fixture:command(Fixture,
                [<<"display-message">>, <<"-p">>, <<"#{pid}">>]),
            {ok, #tmux_model:session{name = <<"replacement">>}} =
                tmux_session:get(NewServer, SessionId),
            {ok, #tmux_model:window{id = WindowId}} = tmux_window:get(NewServer, WindowId),
            {ok, #tmux_model:pane{id = PaneId}} = tmux_pane:get(NewServer, PaneId)
        after ok = tmux_server:close(NewServer)
        end
    end).

retirement_requests(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        {ok, Op} = tmux_operation:start(Server,
            raw(<<"wait-for">>, [<<"retirement">>]), #{deadline_ms => 5000}),
        {ok, #{phase := sent}} = tmux_operation:await_started(Op, 900),
        {ok, #{owner := Endpoint}} = tmux_server:status(Server),
        {ok, Watch, #{owner := Endpoint, generation := Generation,
                      admission := Admission}} = tmux_server:watch_closing(Server),
        {ok, #{open := true}} = tmux_admission:stats(Admission),
        Extra = [begin {ok, Ref, _} = tmux_server:watch_closing(Server), Ref end
                 || _ <- lists:seq(1, 15)],
        {error, #{code := too_many_closing_watchers}} = tmux_server:watch_closing(Server),
        [Removed | Kept] = Extra,
        ok = tmux_server:unwatch_closing(Server, Removed),
        {ok, ReplacementWatch, _} = tmux_server:watch_closing(Server),
        [#{handle := Handle}] = maps:values(maps:get(operations, sys:get_state(Endpoint))),
        {ok, #{helper_pid := Helper}} = tmux_transport:status(Handle),
        Identity = tmux_test_fixture:process_identity(Helper),
        try
            signal_helper(Helper, Identity, <<"-STOP">>),
            Retired = tmux_server:send_request(Server, retired),
            {ok, #{phase := open}} = tmux_server:status(Server),
            Others = [tmux_server:send_request(Server, retired)
                      || _ <- lists:seq(1, 14)],
            Closing = tmux_server:send_request(Server, close),
            Overflow = tmux_server:send_request(Server, retired),
            {reply, {error, #{code := too_many_waiters}}} =
                gen_server:receive_response(Overflow, 900),
            {ok, #{phase := closing}} = tmux_server:status(Server),
            {ok, #{open := false}} = tmux_admission:stats(Admission),
            lists:foreach(fun(Ref) ->
                receive {tmux_server_closing, Endpoint, Generation, Ref, closing} -> ok
                after 900 -> ct:fail(missing_parent_closing_notification)
                end
            end, [Watch, ReplacementWatch | Kept]),
            receive {tmux_server_closing, Endpoint, _, Removed, _} ->
                ct:fail(cancelled_watcher_notified)
            after 0 -> ok
            end,
            {error, #{code := stale_reference}} = tmux_server:watch_closing(Server),
            #{close_timer := Timer} = sys:get_state(Endpoint),
            %% Deliver the actual timer's event while native cleanup is paused.
            %% No elapsed-time wait is needed to exercise the deadline branch.
            Endpoint ! {timeout, Timer, close},
            {reply, {error, #{code := cleanup_incomplete}}} =
                gen_server:receive_response(Closing, 900),
            lists:foreach(fun(Request) ->
                timeout = gen_server:wait_response(Request, 0)
            end, [Retired | Others]),
            signal_helper(Helper, Identity, <<"-CONT">>),
            lists:foreach(fun(Request) ->
                {reply, ok} = gen_server:receive_response(Request, 900)
            end, [Retired | Others]),
            false = tmux_test_fixture:same_process(Helper, Identity),
            {ok, #{phase := closed, operations := 0}} = tmux_server:status(Server)
        after
            case tmux_test_fixture:same_process(Helper, Identity) of
                true -> signal_helper(Helper, Identity, <<"-CONT">>);
                false -> ok
            end
        end,
        #{socket := Socket} = tmux_test_fixture:info(Fixture),
        {ok, Full} = tmux_server:open(#{socket_path => Socket,
            executable => proplists:get_value(executable, Config)}),
        try
            {ok, #{owner := FullEndpoint, generation := FullGeneration}} = tmux_server:status(Full),
            ok = sys:suspend(FullEndpoint),
            try
                {error, #{code := await_timeout}} = tmux_server:watch_closing(Full, 0)
            after ok = sys:resume(FullEndpoint)
            end,
            {ok, _} = tmux_server:status(Full),
            FullWatches = [begin {ok, Ref, _} = tmux_server:watch_closing(Full), Ref end
                           || _ <- lists:seq(1, 15)],
            Parent = self(),
            {Watcher, WatcherMonitor} = spawn_monitor(fun() ->
                {ok, Ref, _} = tmux_server:watch_closing(Full),
                Parent ! {closing_watcher_ready, self(), Ref},
                receive finish -> ok end
            end),
            Reclaimed = try
                Foreign = receive {closing_watcher_ready, Watcher, ForeignRef} -> ForeignRef
                          after 900 -> ct:fail(watcher_not_registered)
                          end,
                {error, #{code := not_owner}} = tmux_server:unwatch_closing(Full, Foreign),
                {error, #{code := too_many_closing_watchers}} = tmux_server:watch_closing(Full),
                exit(Watcher, kill),
                receive {'DOWN', WatcherMonitor, process, Watcher, killed} -> ok
                after 900 -> ct:fail(watcher_alive)
                end,
                {ok, NewRef, _} = tmux_server:watch_closing(Full),
                NewRef
            after exit(Watcher, kill)
            end,
            Passive = [tmux_server:send_request(Full, retired)
                       || _ <- lists:seq(1, 16)],
            {ok, #{phase := open}} = tmux_server:status(Full),
            ok = tmux_server:close(Full),
            lists:foreach(fun(Ref) ->
                receive {tmux_server_closing, FullEndpoint, FullGeneration, Ref, closing} -> ok
                after 900 -> ct:fail(missing_closing_watcher)
                end
            end, [Reclaimed | FullWatches]),
            lists:foreach(fun(Request) ->
                {reply, ok} = gen_server:receive_response(Request, 900)
            end, Passive)
        after _ = tmux_server:close(Full)
        end
    end).

signal_helper(Pid, Identity, Signal) ->
    true = tmux_test_fixture:same_process(Pid, Identity),
    {ok, #{exit_status := 0, cleanup := complete}} = tmux_transport:run(
        <<"/bin/kill">>, [Signal, integer_to_binary(Pid)], #{}),
    ok.

ownership_transfer(Config) ->
    with_server(Config, fun(Server, _) ->
        Parent = self(),
        {NewOwner, NewMonitor} = spawn_monitor(fun() -> receive finish -> ok end end),
        {OldOwner, OldMonitor} = spawn_monitor(fun() ->
            {ok, Op} = tmux_operation:start(Server, raw(<<"wait-for">>, [<<"transfer">>]),
                                           #{deadline_ms => 5000}),
            {ok, _} = tmux_operation:await_started(Op, 900),
            ok = tmux_operation:transfer(Op, NewOwner),
            Parent ! {transferred, self(), Op}
        end),
        try
            Op = receive {transferred, OldOwner, Handle} -> Handle
                 after 900 -> ct:fail(transfer_timeout)
                 end,
            receive {'DOWN', OldMonitor, process, OldOwner, normal} -> ok
            after 900 -> ct:fail(old_owner_alive)
            end,
            {ok, #{owner := NewOwner, outcome := pending}} = tmux_operation:status(Op),
            exit(NewOwner, kill),
            receive {'DOWN', NewMonitor, process, NewOwner, killed} -> ok
            after 900 -> ct:fail(new_owner_alive)
            end,
            {error, #{code := owner_down, outcome := unknown, cleanup := complete}} =
                tmux_operation:await(Op, 900)
        after
            exit(OldOwner, kill), exit(NewOwner, kill)
        end
    end).

transfer_timeout(Config) ->
    %% Outer: exercise the public 900 ms abandonment bound on a suspended owner.
    with_server(Config, fun(Server, _) ->
        Parent = self(),
        {ok, #{owner := Endpoint}} = tmux_server:status(Server),
        {NewOwner, NewMonitor} = spawn_monitor(fun() -> receive finish -> ok end end),
        {OldOwner, OldMonitor} = spawn_monitor(fun() ->
            {ok, Op} = tmux_operation:start(Server, raw(<<"wait-for">>, [<<"late-transfer">>]),
                                           #{deadline_ms => 5000}),
            {ok, _} = tmux_operation:await_started(Op, 900),
            Parent ! {ready, self(), Op},
            receive transfer ->
                Parent ! {transfer_result, self(), tmux_operation:transfer(Op, NewOwner)}
            end,
            receive finish -> ok end
        end),
        try
            Op = receive {ready, OldOwner, Handle} -> Handle
                 after 900 -> ct:fail(operation_start_timeout)
                 end,
            ok = sys:suspend(Endpoint),
            try
                OldOwner ! transfer,
                receive {transfer_result, OldOwner, {error, #{code := await_timeout}}} -> ok
                after 1000 -> ct:fail(transfer_wait_did_not_expire)
                end
            after ok = sys:resume(Endpoint)
            end,
            %% The timed-out request still changes ownership after resumption.
            OldOwner ! finish,
            receive {'DOWN', OldMonitor, process, OldOwner, normal} -> ok
            after 900 -> ct:fail(old_owner_alive)
            end,
            {ok, #{owner := NewOwner, outcome := pending}} = tmux_operation:status(Op),
            exit(NewOwner, kill),
            receive {'DOWN', NewMonitor, process, NewOwner, killed} -> ok
            after 900 -> ct:fail(new_owner_alive)
            end,
            {error, #{code := owner_down, outcome := unknown, cleanup := complete}} =
                tmux_operation:await(Op, 900)
        after
            exit(OldOwner, kill), exit(NewOwner, kill)
        end
    end).

endpoint_owner(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Fixture} = tmux_test_fixture:start(Executable),
    Parent = self(),
    #{socket := Socket} = tmux_test_fixture:info(Fixture),
    Initiator = spawn(fun() ->
        {ok, Server} = tmux_server:open(#{socket_path => Socket, executable => Executable}),
        {ok, Op} = tmux_operation:start(Server, raw(<<"wait-for">>, [<<"endpoint">>]),
                                       #{deadline_ms => 5000}),
        {ok, _} = tmux_operation:await_started(Op, 900),
        {ok, #{owner := Owner}} = tmux_server:status(Server),
        {ok, Origin} = tmux_server:origin(Server),
        Parent ! {endpoint, self(), Owner, Origin},
        receive finish -> ok end
    end),
    try
        {Owner, Origin} = receive {endpoint, Initiator, Pid, Ref} -> {Pid, Ref}
                after 900 -> ct:fail(endpoint_start_timeout)
                end,
        Monitor = monitor(process, Owner),
        exit(Initiator, kill),
        receive {'DOWN', Monitor, process, Owner, normal} -> ok
        after 900 -> ct:fail(endpoint_cleanup_timeout)
        end,
        {error, #{code := stale_reference}} = tmux_server:from_origin(Origin),
        {ok, #{exit_status := 0}} = tmux_test_fixture:command(Fixture,
            [<<"display-message">>, <<"-p">>, <<"#{pid}">>])
    after
        exit(Initiator, kill),
        ok = tmux_test_fixture:ensure_closed(Fixture)
    end.

admission_limits(Config) ->
    with_server(Config, fun(Server, _) ->
        Blocking = raw(<<"wait-for">>, [<<"capacity">>]),
        Active = [begin
            {ok, Op} = tmux_operation:start(Server, Blocking, #{deadline_ms => 5000}),
            {ok, _} = tmux_operation:await_started(Op, 900), Op
        end || _ <- lists:seq(1, 3)],
        Pending = [begin
            {ok, Op} = tmux_operation:start(Server, Blocking, #{deadline_ms => 5000}), Op
        end || _ <- lists:seq(1, 61)],
        {error, #{code := busy}} = tmux_operation:start(Server, Blocking, #{}),
        {ok, #{operations := 64, active_bytes := Used}} = tmux_server:status(Server),
        true = Used =< 8388608,
        lists:foreach(fun(Op) ->
            {ok, cancelled_before_send} = tmux_operation:cancel(Op)
        end, Pending),
        {ok, Large} = tmux_operation:start(Server, Blocking,
            #{stdin => binary:copy(<<1>>, 200000)}),
        {error, #{code := busy}} = tmux_operation:start(Server, Blocking,
            #{stdin => binary:copy(<<2>>, 100000)}),
        {ok, cancelled_before_send} = tmux_operation:cancel(Large),
        lists:foreach(fun(Op) ->
            {ok, cancel_requested} = tmux_operation:cancel(Op),
            {error, #{cleanup := complete}} = tmux_operation:await(Op, 900)
        end, Active),
        {ok, #{operations := 0, command_bytes := 0, active_bytes := 0,
               retained_results := Count}} = tmux_server:status(Server),
        true = Count =< 64,
        {error, #{code := operation_expired}} = tmux_operation:status(hd(Pending))
    end).

result_retention(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        #{executable := Executable, socket := Socket} = tmux_test_fixture:info(Fixture),
        Bytes = binary:copy(<<"x">>, 1048576),
        {ok, #{exit_status := 0}} = tmux_transport:run(Executable,
            [<<"-N">>, <<"-S">>, Socket, <<"load-buffer">>, <<"-b">>, <<"retention">>, <<"-">>],
            #{stdin => Bytes}),
        Operations = [begin
            {ok, Op} = tmux_operation:start(Server,
                raw(<<"save-buffer">>, [<<"-b">>, <<"retention">>, <<"-">>]), #{}),
            {ok, #{stdout := Bytes, cleanup := complete}} = tmux_operation:await(Op, 900), Op
        end || _ <- lists:seq(1, 5)],
        {error, #{code := operation_expired}} = tmux_operation:status(hd(Operations)),
        {ok, #{operations := 0, active_bytes := 0, result_bytes := 4194304,
               retained_results := 4}} = tmux_server:status(Server)
    end).

admission_expiry(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        {ok, #{owner := Endpoint}} = tmux_server:status(Server),
        ok = sys:suspend(Endpoint),
        Op = try
            {ok, Handle} = tmux_operation:start(Server,
                raw(<<"set-option">>, [<<"-g">>, <<"@expired">>, <<"ran">>]),
                #{deadline_ms => 20}),
            Timer = erlang:start_timer(30, self(), operation_expired),
            receive {timeout, Timer, operation_expired} -> ok
            after 900 -> ct:fail(deadline_timer)
            end,
            Handle
        after ok = sys:resume(Endpoint)
        end,
        {error, #{outcome := cancelled_before_send, submitted := false, cleanup := complete}} =
            tmux_operation:await(Op, 900),
        {ok, #{exit_status := 1}} = tmux_test_fixture:command(Fixture,
            [<<"show-option">>, <<"-gv">>, <<"@expired">>]),
        {ok, #{operations := 0, command_bytes := 0}} = tmux_server:status(Server)
    end).

registry_restart(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        {ok, Origin} = tmux_server:origin(Server),
        {ok, Op} = tmux_operation:start(Server, raw(<<"wait-for">>, [<<"registry">>]),
                                       #{deadline_ms => 5000}),
        {ok, #{phase := sent}} = tmux_operation:await_started(Op, 900),
        ok = supervisor:terminate_child(tmux_sup, tmux_registry),
        {error, #{code := stale_reference}} = tmux_server:from_origin(Origin),
        {ok, _} = supervisor:restart_child(tmux_sup, tmux_registry),
        ok = tmux_server:close(Server),
        {ok, #{phase := closed, operations := 0}} = tmux_server:status(Server),
        {error, #{code := stale_reference}} = tmux_server:from_origin(Origin),
        #{socket := Socket} = tmux_test_fixture:info(Fixture),
        {ok, New} = tmux_server:open(#{socket_path => Socket,
                                     executable => proplists:get_value(executable, Config)}),
        try
            {ok, NewOrigin} = tmux_server:origin(New),
            true = NewOrigin =/= Origin,
            {ok, New} = tmux_server:from_origin(NewOrigin)
        after ok = tmux_server:close(New)
        end
    end).

swap_socket_paths(Socket, OtherSocket, Function) ->
    Parked = <<Socket/binary, ".parked">>,
    ok = file:rename(Socket, Parked),
    try
        ok = file:rename(OtherSocket, Socket),
        try Function()
        after
            case file:rename(Socket, OtherSocket) of
                ok -> ok;
                {error, enoent} -> ok
            end
        end
    after ok = file:rename(Parked, Socket)
    end.

with_server(Config, Fun) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Fixture} = tmux_test_fixture:start(Executable),
    try
        #{socket := Socket} = tmux_test_fixture:info(Fixture),
        {ok, Server} = tmux_server:open(#{socket_path => Socket, executable => Executable}),
        try Fun(Server, Fixture)
        after ok = tmux_server:close(Server)
        end
    after ok = tmux_test_fixture:ensure_closed(Fixture)
    end.
