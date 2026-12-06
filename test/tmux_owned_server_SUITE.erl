-module(tmux_owned_server_SUITE).
-compile(nowarn_missing_spec).
-include_lib("kernel/include/file.hrl").
-export([all/0, groups/0, init_per_suite/1, end_per_suite/1, owned_lifetime/1,
         namespace_replacement/1, owner_death/1, application_shutdown/1, startup_errors/1,
         scoped_lifetime/1, scoped_failures/1, scoped_timeout/1]).

%% Outer: public owned lifetime, borrowed close and actual daemon retirement.
all() -> [{group, parallel}, application_shutdown].

groups() ->
    [{parallel, [parallel], [owned_lifetime, namespace_replacement, owner_death,
                             startup_errors, scoped_lifetime, scoped_failures,
                             scoped_timeout]}].
init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(libtmux_erlang),
    Executable = case os:getenv("LIBTMUX_TEST_TMUX") of
        false -> os:find_executable("tmux");
        Path -> Path
    end,
    true = is_list(Executable),
    [{executable, unicode:characters_to_binary(Executable)} | Config].
end_per_suite(_) -> ok = application:stop(libtmux_erlang).

scoped_lifetime(Config) ->
    Executable = proplists:get_value(executable, Config),
    {error, #{code := exec_failed, outcome := not_started,
              cleanup := complete}} = tmux_server:with_owned(
        #{executable => <<"/missing-tmux-scope-executable">>},
        fun(_) -> ct:fail(callback_after_startup_failure) end),
    {ok, {Socket, Directory, Pid, Identity}} = tmux_server:with_owned(
        #{executable => Executable}, fun observation/1),
    {error, #{code := stale_server}} = tmux_identity:check(Identity, Pid),
    {error, enoent} = file:read_link_info(Socket),
    {error, enoent} = file:read_link_info(Directory),
    {ok, Fixture} = tmux_test_fixture:start(Executable),
    try
        #{socket := BorrowedSocket} = tmux_test_fixture:info(Fixture),
        Options = #{socket_path => BorrowedSocket, executable => Executable},
        {ok, {error, ordinary_value}} = tmux_server:with_server(Options,
            fun(_) -> {error, ordinary_value} end),
        lists:foreach(fun(Class) ->
            Tag = make_ref(),
            Actual = try tmux_server:with_server(Options, fun(Server) ->
                try case Class of
                    error -> error(original_failure);
                    throw -> throw(original_failure);
                    exit -> exit(original_failure)
                end
                catch C:R:S ->
                    self() ! {Tag, Server, S},
                    erlang:raise(C, R, S)
                end
            end)
            catch C:R:S -> {C, R, S}
            end,
            receive
                {Tag, Server, [_ | _] = Stack} ->
                    {Class, original_failure, Stack} = Actual,
                    {ok, #{phase := closed}} = tmux_server:status(Server)
            after 0 -> ct:fail(missing_scope_callback)
            end
        end, [error, throw, exit]),
        {ok, #{exit_status := 0}} = tmux_test_fixture:command(Fixture,
            [<<"display-message">>, <<"-p">>, <<"survived">>])
    after ok = tmux_test_fixture:close(Fixture)
    end.

scoped_failures(Config) ->
    Executable = proplists:get_value(executable, Config),
    lists:foreach(fun(Kind) ->
        Tag = make_ref(),
        Result = try tmux_server:with_owned(#{executable => Executable},
            fun(Server) ->
                {_, Directory, Pid, Identity} = observation(Server),
                Ownership = scope_ownership(Server),
                Marker = filename:join(Directory, <<"scope-preserve">>),
                self() ! {Tag, Server, Ownership, Marker, Directory, Pid, Identity},
                ok = file:write_file(Marker, <<"retained">>),
                case Kind of
                    value -> {error, ordinary_value};
                    exception -> error(original_failure)
                end
            end)
        catch C:R:S -> {unexpected_exception, C, R, S}
        end,
        receive
            {Tag, Server, Ownership, Marker, Directory, Pid, Identity} ->
                try
                    {error, #{code := scope_cleanup_failed, primary := Primary,
                        server := Server, ownership := Ownership,
                        cleanup := {error, #{code := cleanup_incomplete,
                            process_cleanup := complete,
                            namespace_cleanup := {directory_delete, Reason}}}}} = Result,
                    true = lists:member(Reason, [eexist, enotempty]),
                    case Kind of
                        value -> {ok, {error, ordinary_value}} = Primary;
                        exception -> {exception, error, original_failure, [_ | _]} = Primary
                    end,
                    {error, #{code := stale_server}} = tmux_identity:check(Identity, Pid),
                    {ok, <<"retained">>} = file:read_file(Marker)
                after
                    Removed = file:delete(Marker),
                    Stopped = tmux_server:stop_owned(Ownership),
                    ok = Removed,
                    ok = Stopped,
                    {error, enoent} = file:read_link_info(Directory)
                end
        after 0 -> ct:fail(missing_owned_scope_callback)
        end
    end, [value, exception]).

%% Outer fault injection: suspend the endpoint to force a real close timeout.
scoped_timeout(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Fixture} = tmux_test_fixture:start(Executable),
    try
        #{socket := Socket} = tmux_test_fixture:info(Fixture),
        Tag = make_ref(),
        Result = tmux_server:with_server(
            #{socket_path => Socket, executable => Executable}, fun(Server) ->
                {ok, #{owner := Owner}} = tmux_server:status(Server),
                self() ! {Tag, Server, Owner},
                ok = sys:suspend(Owner),
                completed_value
            end),
        receive
            {Tag, Server, Owner} ->
                try
                    {error, #{code := scope_cleanup_failed,
                        primary := {ok, completed_value}, server := Server,
                        cleanup := {error, #{code := cleanup_incomplete}}}} = Result
                after
                    ok = sys:resume(Owner),
                    ok = tmux_server:close(Server)
                end
        after 0 -> ct:fail(missing_borrowed_scope_callback)
        end,
        {ok, #{exit_status := 0}} = tmux_test_fixture:command(Fixture,
            [<<"display-message">>, <<"-p">>, <<"survived">>])
    after ok = tmux_test_fixture:close(Fixture)
    end.

%% Capture the owned token independently so a broken scope result cannot leak
%% the injected namespace obstacle when this regression fails.
scope_ownership(Server) ->
    [Ownership] = [begin
        #{token := Token} = State,
        {owned_server, Pid, Token}
    end || {_, Pid, worker, [tmux_owned_server]} <- supervisor:which_children(tmux_sup),
        is_pid(Pid), State <- [try sys:get_state(Pid) catch exit:_ -> #{} end],
        maps:get(endpoint, State, none) =:= Server],
    Ownership.

owned_lifetime(Config) ->
    {error, #{code := invalid_ownership}} = tmux_server:stop_owned(invalid),
    Executable = proplists:get_value(executable, Config),
    {ok, Server, Ownership} = tmux_server:start_owned(#{executable => Executable}),
    try
        {ok, #{endpoint := #{socket_path := Socket}}} =
            tmux_server:observation_context(Server),
        Directory = filename:dirname(Socket),
        {ok, #file_info{type = directory, mode = Mode}} =
            file:read_link_info(Directory),
        8#700 = Mode band 8#777,
        {ok, Snapshot} = tmux_server:snapshot(Server),
        [] = tmux_snapshot:sessions(Snapshot),
        [] = tmux_snapshot:windows(Snapshot),
        [] = tmux_snapshot:panes(Snapshot),
        {ok, Probe} = tmux_command:raw(<<"display-message">>, [<<"-p">>, <<"#{pid}">>]),
        {ok, #{stdout := PidLine}} = tmux_server:command(Server, Probe, #{}),
        Pid = binary_to_integer(string:trim(PidLine)),
        {ok, Identity} = tmux_identity:observe(Pid),
        {ok, _} = tmux_session:create(Server,
            #{name => <<"owned">>, launch => #{argv => [<<"cat">>]}}),
        {error, #{code := invalid_ownership}} = tmux_server:stop_owned(Server),
        {ok, #{owner := Endpoint}} = tmux_server:status(Server),
        ok = tmux_server:close(Server),
        Monitor = monitor(process, Endpoint),
        #{retention_timer := Timer} = sys:get_state(Endpoint),
        Endpoint ! {timeout, Timer, expire},
        receive {'DOWN', Monitor, process, Endpoint, normal} -> ok
        after 900 -> ct:fail(endpoint_expiry_timeout)
        end,
        ok = tmux_identity:check(Identity, Pid),
        {ok, Borrowed} = tmux_server:open(#{socket_path => Socket, executable => Executable}),
        try
            {ok, Fresh} = tmux_server:snapshot(Borrowed),
            [#tmux_model:session{name = <<"owned">>}] = tmux_snapshot:sessions(Fresh)
        after ok = tmux_server:close(Borrowed)
        end,
        ok = tmux_server:stop_owned(Ownership),
        {error, #{code := stale_server}} = tmux_identity:check(Identity, Pid),
        {error, enoent} = file:read_link_info(Socket),
        {error, enoent} = file:read_link_info(Directory),
        ok = tmux_server:stop_owned(Ownership)
    after _ = tmux_server:stop_owned(Ownership)
    end.

namespace_replacement(Config) ->
    Executable = proplists:get_value(executable, Config),
    {ok, Server, Ownership} = tmux_server:start_owned(#{executable => Executable}),
    {Socket, Directory, Pid, Identity} = observation(Server),
    Backup = <<Socket/binary, ".original">>,
    {ok, Fixture} = tmux_test_fixture:start(Executable),
    #{socket := OtherSocket, server_pid := ReplacementPid} = tmux_test_fixture:info(Fixture),
    try
        ok = file:rename(Socket, Backup),
        ok = file:rename(OtherSocket, Socket),
        {error, #{code := cleanup_incomplete, process_cleanup := complete,
                  endpoint_cleanup := complete, namespace_cleanup := socket_changed}} =
            tmux_server:stop_owned(Ownership),
        {error, #{code := stale_server}} = tmux_identity:check(Identity, Pid),
        {ok, Replacement} = tmux_server:open(#{socket_path => Socket, executable => Executable}),
        try
            {ok, Probe} = tmux_command:raw(<<"display-message">>, [<<"-p">>, <<"#{pid}">>]),
            Expected = <<(integer_to_binary(ReplacementPid))/binary, $\n>>,
            {ok, #{stdout := Expected}} = tmux_server:command(Replacement, Probe, #{}),
            {ok, _} = tmux_session:create(Replacement,
                #{name => <<"replacement-survives">>, launch => #{argv => [<<"cat">>]}})
        after ok = tmux_server:close(Replacement)
        end
    after
        restore(Socket, OtherSocket),
        restore(Backup, Socket),
        ok = tmux_test_fixture:ensure_closed(Fixture),
        ok = tmux_server:stop_owned(Ownership)
    end,
    {error, enoent} = file:read_link_info(Directory),
    {ok, Second, SecondOwnership} = tmux_server:start_owned(#{executable => Executable}),
    {_, SecondDirectory, SecondPid, SecondIdentity} = observation(Second),
    SavedDirectory = <<SecondDirectory/binary, ".original">>,
    Marker = <<SecondDirectory/binary, "/preserve">>,
    try
        ok = file:rename(SecondDirectory, SavedDirectory),
        ok = file:make_dir(SecondDirectory),
        ok = file:change_mode(SecondDirectory, 8#700),
        ok = file:write_file(Marker, <<"replacement">>),
        {error, #{code := cleanup_incomplete, process_cleanup := complete,
                  endpoint_cleanup := complete, namespace_cleanup := directory_changed}} =
            tmux_server:stop_owned(SecondOwnership),
        {ok, <<"replacement">>} = file:read_file(Marker),
        {error, #{code := stale_server}} = tmux_identity:check(SecondIdentity, SecondPid)
    after
        ok = file:delete(Marker),
        ok = file:del_dir(SecondDirectory),
        ok = file:rename(SavedDirectory, SecondDirectory),
        ok = tmux_server:stop_owned(SecondOwnership)
    end.

owner_death(Config) ->
    Parent = self(),
    Executable = proplists:get_value(executable, Config),
    {Owner, OwnerMonitor} = spawn_monitor(fun() ->
        {ok, Server, {owned_server, Controller, _}} =
            tmux_server:start_owned(#{executable => Executable}),
        {ok, _} = tmux_session:create(Server,
            #{name => <<"owner-death">>, launch => #{argv => [<<"cat">>]}}),
        Parent ! {owned_ready, self(), Controller, observation(Server)},
        receive finish -> ok end
    end),
    try
        receive
            {owned_ready, Owner, Controller, {Socket, Directory, Pid, Identity}} ->
                Monitor = monitor(process, Controller),
                exit(Owner, kill),
                receive {'DOWN', Monitor, process, Controller, normal} -> ok
                after 900 -> ct:fail(owned_retirement_timeout)
                end,
                {error, #{code := stale_server}} = tmux_identity:check(Identity, Pid),
                {error, enoent} = file:read_link_info(Socket),
                {error, enoent} = file:read_link_info(Directory)
        after 900 -> ct:fail(owned_start_timeout)
        end,
        receive {'DOWN', OwnerMonitor, process, Owner, killed} -> ok
        after 900 -> ct:fail(initiator_alive)
        end
    after exit(Owner, kill)
    end.

application_shutdown(Config) ->
    {ok, Server, Ownership} = tmux_server:start_owned(
        #{executable => proplists:get_value(executable, Config)}),
    {Socket, Directory, Pid, Identity} = observation(Server),
    {ok, _} = tmux_session:create(Server,
        #{name => <<"shutdown">>, launch => #{argv => [<<"cat">>]}}),
    try
        ok = application:stop(libtmux_erlang),
        {error, #{code := stale_server}} = tmux_identity:check(Identity, Pid),
        {error, enoent} = file:read_link_info(Socket),
        {error, enoent} = file:read_link_info(Directory),
        {error, #{code := ownership_expired}} = tmux_server:stop_owned(Ownership)
    after {ok, _} = application:ensure_all_started(libtmux_erlang)
    end,
    {ok, Unclean, Token} = tmux_server:start_owned(
        #{executable => proplists:get_value(executable, Config)}),
    {_, UncleanDirectory, UncleanPid, UncleanIdentity} = observation(Unclean),
    Marker = <<UncleanDirectory/binary, "/preserve">>,
    ok = file:write_file(Marker, <<"retain">>),
    {error, #{reports := Reports}} = tmux_owned_server:prepare_stop(),
    [#{recovery_report := {ok, Report}} | _] = Reports,
    RecoveryDirectory = filename:dirname(Report),
    try
        {ok, #file_info{mode = RecoveryMode}} = file:read_link_info(RecoveryDirectory),
        8#700 = RecoveryMode band 8#777,
        {ok, #file_info{mode = ReportMode}} = file:read_link_info(Report),
        8#600 = ReportMode band 8#777,
        {ok, Document} = file:read_file(Report),
        #{<<"automatic_recovery">> := false, <<"process_cleanup">> := true,
          <<"directory">> := UncleanDirectory} = json:decode(Document),
        ok = application:stop(libtmux_erlang),
        {ok, <<"retain">>} = file:read_file(Marker),
        {ok, Document} = file:read_file(Report),
        {error, #{code := stale_server}} = tmux_identity:check(UncleanIdentity, UncleanPid),
        {error, #{code := ownership_expired}} = tmux_server:stop_owned(Token)
    after
        {ok, _} = application:ensure_all_started(libtmux_erlang),
        ok = file:delete(Marker),
        ok = file:del_dir(UncleanDirectory),
        ok = file:delete(Report),
        ok = file:del_dir(RecoveryDirectory)
    end.

startup_errors(Config) ->
    Executable = proplists:get_value(executable, Config),
    {error, #{code := invalid_owned_options}} = tmux_server:start_owned(
        #{executable => Executable, socket_path => <<"/ignored">>}),
    {error, #{code := invalid_owned_options}} = tmux_server:start_owned(
        #{executable => Executable, startup_timeout_ms => 0}),
    {error, #{code := invalid_executable}} = tmux_server:start_owned(#{executable => <<"tmux">>}),
    {error, #{cleanup := complete}} = tmux_server:start_owned(
        #{executable => <<"/no-such-owned-tmux">>}),
    {ok, DirectoryName} = tmux_test_sandbox:fixture_directory(),
    Directory = unicode:characters_to_binary(DirectoryName),
    Fake = <<Directory/binary, "/tmux">>,
    Script = iolist_to_binary([<<"#!">>, tmux_test_child:escript(), <<"\nmain(Arguments) ->\n">>,
        io_lib:format("    ok = code:add_pathsa([~w]),~n", [filename:dirname(code:which(tmux_test_child))]),
        io_lib:format("    tmux_test_child:fake_tmux(~w, Arguments).~n", [binary_to_list(Executable)])]),
    ok = file:write_file(Fake, Script),
    ok = file:change_mode(Fake, 8#700),
    try
        ModePath = <<Directory/binary, "/mode">>,
        ok = file:write_file(ModePath, <<"older-client">>),
        {error, #{code := unsupported_tmux_version, component := client,
                  found := <<"3.2a">>, required := <<"3.3a">>, hint := ClientHint}} =
            tmux_server:open(#{executable => Fake, socket_path => <<Directory/binary, "/s">>}),
        true = byte_size(ClientHint) > 0,
        {error, enoent} = file:read_link_info(<<Directory/binary, "/socket">>),
        ok = file:write_file(ModePath, <<"older-daemon">>),
        tmux_test_fixture:with_server(Executable, fun(_Server, Fixture) ->
            #{socket := Socket, server_pid := Pid, server_identity := Identity} =
                tmux_test_fixture:info(Fixture),
            {error, #{code := unsupported_tmux_version, component := daemon,
                      found := <<"3.2a">>, required := <<"3.3a">>, hint := DaemonHint}} =
                tmux_server:open(#{executable => Fake, socket_path => Socket}),
            true = byte_size(DaemonHint) > 0,
            true = tmux_test_fixture:same_process(Pid, Identity)
        end),
        lists:foreach(fun(Mode) ->
            ok = file:write_file(<<Directory/binary, "/mode">>, Mode),
            Timeout = case Mode of <<"timeout">> -> 1000; _ -> 6000 end,
            Options = #{executable => Fake, startup_timeout_ms => Timeout},
            {error, #{cleanup := complete} = Error} = tmux_server:start_owned(Options),
            case Mode of
                <<"binding">> -> #{code := startup_binding_changed} = Error;
                <<"timeout">> -> #{code := startup_timeout} = Error;
                <<"partial">> -> ok
            end,
            {ok, Socket} = file:read_file(<<Directory/binary, "/socket">>),
            {error, enoent} = file:read_link_info(filename:dirname(Socket))
        end, [<<"binding">>, <<"partial">>, <<"timeout">>]),
        {ok, ProbeData} = file:read_file(<<Directory/binary, "/probe">>),
        #{<<"pid">> := Pid, <<"start">> := Start} = json:decode(ProbeData),
        false = tmux_test_fixture:same_process(Pid, Start),
        ok = file:write_file(<<Directory/binary, "/mode">>, <<"directory">>),
        Changed = tmux_server:start_owned(#{executable => Fake, startup_timeout_ms => 10000}),
        {ok, ChangedSocket} = file:read_file(<<Directory/binary, "/socket">>),
        ChangedDirectory = filename:dirname(ChangedSocket),
        try
            {error, #{code := cleanup_incomplete, namespace_cleanup := directory_changed}} = Changed,
            {ok, #file_info{type = symlink}} = file:read_link_info(ChangedDirectory)
        after
            ok = file:delete(ChangedDirectory),
            ok = file:rename(<<ChangedDirectory/binary, ".original">>, ChangedDirectory),
            ChangedToken = case Changed of
                {ok, _, Ownership} -> Ownership;
                {error, #{ownership := Ownership}} -> Ownership
            end,
            ok = tmux_server:stop_owned(ChangedToken)
        end,
        ok = file:write_file(<<Directory/binary, "/mode">>, <<"namespace">>),
        {error, #{code := cleanup_incomplete, ownership := Token,
                  process_cleanup := complete, resources := #{socket := UnknownSocket}}} =
            tmux_server:start_owned(#{executable => Fake, startup_timeout_ms => 10000}),
        try
            {ok, <<"preserve">>} = file:read_file(UnknownSocket),
            {error, #{namespace_cleanup := socket_unverified}} = tmux_server:stop_owned(Token),
            ok = file:delete(UnknownSocket),
            ok = tmux_server:stop_owned(Token),
            {error, enoent} = file:read_link_info(filename:dirname(UnknownSocket))
        after _ = tmux_server:stop_owned(Token)
        end
    after
        ok = file:del_dir_r(Directory)
    end.

observation(Server) ->
    {ok, #{endpoint := #{socket_path := Socket}}} = tmux_server:observation_context(Server),
    {ok, Command} = tmux_command:raw(<<"display-message">>, [<<"-p">>, <<"#{pid}">>]),
    {ok, #{stdout := Raw}} = tmux_server:command(Server, Command, #{}),
    Pid = binary_to_integer(string:trim(Raw)),
    {ok, Identity} = tmux_identity:observe(Pid),
    {Socket, filename:dirname(Socket), Pid, Identity}.

restore(Source, Target) ->
    case file:read_link_info(Source) of
        {error, enoent} -> ok;
        {ok, _} -> ok = file:rename(Source, Target)
    end.
