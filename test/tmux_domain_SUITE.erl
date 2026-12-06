-module(tmux_domain_SUITE).
-compile(nowarn_missing_spec).
-export([all/0, groups/0, init_per_suite/1, end_per_suite/1, creation_and_identity/1,
         launch_and_input/1, capture_bytes/1, linked_snapshot/1, snapshot_limits/1,
         geometry/1, window_geometry/1, membership_actions/1, respawn/1, observed_identity/1]).

%% Outer: public domain calls, literal values, explicit binding and owned teardown.
all() -> [{group, parallel}, observed_identity, window_geometry, linked_snapshot].

groups() ->
    [{parallel, [parallel], [creation_and_identity, launch_and_input, capture_bytes,
                             snapshot_limits, geometry, membership_actions, respawn]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(libtmux_erlang),
    Path = case os:getenv("LIBTMUX_TEST_TMUX") of
        false -> os:find_executable("tmux");
        Value -> Value
    end,
    [{executable, list_to_binary(Path)} | Config].

end_per_suite(_) -> ok = application:stop(libtmux_erlang).

observed_identity(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        Launch = #{argv => [<<"/bin/cat">>]},
        {ok, Session} = tmux_session:create(Server,
            #{name => <<"observed">>, launch => Launch}),
        {ok, Other} = tmux_session:create(Server,
            #{name => <<"other">>, launch => Launch}),
        {ok, Snapshot} = tmux_server:snapshot(Server),
        [Pane, OtherPane] = tmux_snapshot:panes(Snapshot),
        [Window, OtherWindow] = tmux_snapshot:windows(Snapshot),
        SessionId = tmux_model:get(id, Session),
        {ok, Link} = tmux_window_link:get(Server, SessionId, 0),
        {ok, _} = tmux_window_link:link(Link, Session, #{index => 7}),
        #{socket := Socket} = tmux_test_fixture:info(Fixture),
        {ok, Second} = tmux_server:open(#{socket_path => Socket,
            executable => proplists:get_value(executable, Config)}),
        try
            {ok, OtherOrigin} = tmux_server:origin(Second),
            OtherId = tmux_model:get(id, OtherPane),
            Edited = Pane#tmux_model:pane{id = OtherId},
            Trace = trace:session_create(observed_identity, self(), []),
            try
                1 = trace:function(Trace, {tmux_server, command, 3}, true, [call_count]),
                lists:foreach(fun(Changed) ->
                    {error, #{code := observation_mismatch}} =
                        tmux_pane:resize_command(Changed, #{width => 40}),
                    {error, #{code := observation_mismatch}} =
                        tmux_pane:send_text(Changed, <<"must not arrive">>)
                end, [Edited, Pane#tmux_model:pane{origin = OtherOrigin},
                      Pane#tmux_model:pane{snapshot_id = make_ref()},
                      Pane#tmux_model:pane{window_id = tmux_model:get(id, OtherWindow)},
                      Pane#tmux_model:pane{index = 7},
                      Pane#tmux_model:pane{observation =
                          OtherPane#tmux_model:pane.observation}]),
                {error, #{code := observation_mismatch}} = tmux_session:rename_command(
                    Session#tmux_model:session{id = tmux_model:get(id, Other)}, <<"changed">>),
                {error, #{code := observation_mismatch}} = tmux_window:rename(
                    Window#tmux_model:window{id = tmux_model:get(id, OtherWindow)}, <<"changed">>),
                lists:foreach(fun(ChangedLink) ->
                    {error, #{code := observation_mismatch}} =
                        tmux_window_link:select(ChangedLink)
                end, [Link#tmux_model:window_link{index = 7},
                      Link#tmux_model:window_link{session_id = tmux_model:get(id, Other)},
                      Link#tmux_model:window_link{window_id = tmux_model:get(id, OtherWindow)}]),
                {ok, Detached} = tmux_model:pane(tmux_model:to_map(Pane)),
                {error, #{code := observation_mismatch}} = tmux_pane:resize_command(
                    Detached#tmux_model:pane{origin = tmux_model:origin(Pane),
                        snapshot_id = tmux_model:snapshot_id(Pane)}, #{width => 40}),
                {ok, _} = tmux_pane:resize_command(
                    Pane#tmux_model:pane{title = <<"local annotation">>}, #{width => 40}),
                {call_count, 0} = trace:info(Trace, {tmux_server, command, 3}, call_count)
            after true = trace:session_destroy(Trace)
            end,
            {ok, Rebound} = tmux_server:bind(Server, Edited),
            OtherId = tmux_model:get(id, Rebound),
            {ok, _} = tmux_pane:send_text(Rebound, <<"deliberately rebound">>),
            {ok, ReboundLink} = tmux_server:bind(Server,
                Link#tmux_model:window_link{index = 7}),
            {ok, _} = tmux_window_link:select(ReboundLink),
            {ok, CurrentLink} = tmux_window_link:get(Server, SessionId, 7),
            true = tmux_model:get(active, CurrentLink)
        after ok = tmux_server:close(Second)
        end
    end).

creation_and_identity(Config) ->
    with_server(Config, fun(Server, _) ->
        {ok, Session} = tmux_session:create(Server,
            #{name => <<"api-#{pid};">>, width => 100, height => 30}),
        <<"api-#{pid};">> = tmux_model:get(name, Session),
        Id = tmux_model:get(id, Session),
        {ok, Detached} = tmux_model:session(#{id => Id}),
        {error, #{code := detached_reference}} = tmux_session:rename(Detached, <<"invalid">>),
        {ok, Bound} = tmux_server:bind(Server, Detached),
        {ok, _} = tmux_session:rename(Bound, <<"renamed-#{pid};">>),
        {ok, Renamed} = tmux_session:get(Server, Id),
        <<"renamed-#{pid};">> = tmux_model:get(name, Renamed),
        <<"api-#{pid};">> = tmux_model:get(name, Session),
        {ok, Window} = tmux_window:create(Session, #{name => <<"win-#{pane_id}%s;">>}),
        <<"win-#{pane_id}%s;">> = tmux_model:get(name, Window),
        {error, #{code := wrong_target_kind}} = tmux_session:kill(Window),
        {ok, Pane} = tmux_pane:split(Window, #{direction => horizontal,
            size => {percent, 40}, launch => #{shell => <<>>}}),
        none = tmux_model:get(pid, Pane),
        WindowId = tmux_model:get(id, Window),
        WindowId = tmux_model:get(window_id, Pane),
        {ok, _} = tmux_window:kill(Window),
        {error, #{code := target_gone}} = tmux_window:rename(Window, <<"gone">>),
        {error, #{code := target_gone}} = tmux_pane:get(Server, tmux_model:get(id, Pane)),
        {ok, _} = tmux_session:kill(Session),
        {error, #{code := target_gone}} = tmux_session:get(Server, Id),
        ok = tmux_server:close(Server),
        {error, #{code := stale_reference}} = tmux_session:rename(Session, <<"stale">>)
    end).

launch_and_input(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        #{directory := Directory} = tmux_test_fixture:info(Fixture),
        BaseCwd = list_to_binary(filename:join(Directory,
            "cwd #{pane_id};\n%end\r $HOME \\n")),
        Cwd = <<BaseCwd/binary, 9, 255>>,
        ok = file:make_dir(Cwd),
        Ready = filename:join(Directory, "input-ready"),
        {ok, Listener} = gen_tcp:listen(0, [local, {ifaddr, {local, Ready}}, binary,
                                          {active, false}]),
        Argument = <<"literal;\n#{pid}">>,
        Environment = <<"value;\n%end 1 2 3">>,
        {Child, ChildArguments} = tmux_test_child:command(<<"launch-report">>,
            [list_to_binary(Ready), Argument]),
        try
            {ok, Session} = tmux_session:create(Server, #{name => <<"launch">>}),
            {ok, Window} = tmux_window:create(Session, #{launch => #{argv => [<<"/bin/cat">>]}}),
            {ok, Pane} = tmux_pane:split(Window, #{cwd => Cwd,
                env => #{<<"LIBTMUX_VALUE">> => Environment},
                launch => #{argv => [Child | ChildArguments]}}),
            {ok, Peer} = gen_tcp:accept(Listener, 10000),
            try
                {ok, <<Length:32>>} = gen_tcp:recv(Peer, 4, 10000),
                {ok, Payload} = gen_tcp:recv(Peer, Length, 10000),
                [[Argument], CwdHex, Environment] = json:decode(Payload),
                Cwd = binary:decode_hex(CwdHex),
                {ok, Current} = tmux_pane:get(Server, tmux_model:get(id, Pane)),
                Cwd = tmux_model:get(current_path, Current),
                {ok, Captured} = tmux_server:snapshot(Server),
                {ok, CapturedPane} = tmux_snapshot:get(pane, tmux_model:get(id, Pane), Captured),
                Cwd = tmux_model:get(current_path, CapturedPane),
                Input = <<0, 255, 27, 10, 13, $;, 16#c3, 16#a9>>,
                {ok, _} = tmux_pane:send_text(Pane, Input),
                {ok, _} = tmux_pane:send_keys(Pane, [enter]),
                Expected = <<Input/binary, 13>>,
                {ok, Expected} = gen_tcp:recv(Peer, 9, 900)
            after ok = gen_tcp:close(Peer)
            end,
            {ok, _} = tmux_session:kill(Session)
        after ok = gen_tcp:close(Listener)
        end
    end).

geometry(Config) ->
    with_server(Config, fun(Server, _) ->
        Launch = #{argv => [<<"/bin/cat">>]},
        {ok, Session} = tmux_session:create(Server,
            #{name => <<"geometry">>, width => 120, height => 40, launch => Launch}),
        {ok, Window} = tmux_window:create(Session, #{launch => Launch}),
        {ok, Pane} = tmux_pane:split(Window,
            #{direction => horizontal, launch => Launch}),
        {ok, _} = tmux_window:select_layout(Window, even_horizontal),
        {ok, _} = tmux_pane:resize(Pane, #{width => 30}),
        PaneId = tmux_model:get(id, Pane),
        {ok, Resized} = tmux_pane:get(Server, PaneId),
        30 = tmux_model:get(width, Resized),
        {ok, _} = tmux_window:select_layout(Window, even_vertical),
        {ok, Vertical} = tmux_pane:get(Server, PaneId),
        120 = tmux_model:get(width, Vertical),
        true = tmux_model:get(height, Vertical) < 40,
        {ok, _} = tmux_pane:resize(Pane, #{height => 10}),
        {ok, HeightOnly} = tmux_pane:get(Server, PaneId),
        10 = tmux_model:get(height, HeightOnly),
        {ok, _} = tmux_pane:resize(Pane, #{width => 120, height => 12}),
        {ok, Both} = tmux_pane:get(Server, PaneId),
        120 = tmux_model:get(width, Both),
        12 = tmux_model:get(height, Both),
        30 = tmux_model:get(width, Resized),
        {ok, CurrentWindow} = tmux_window:get(Server, tmux_model:get(id, Window)),
        Layout = tmux_model:get(layout, CurrentWindow),
        {ok, _} = tmux_window:select_layout(Window, main_horizontal),
        {ok, _} = tmux_window:select_layout(Window, Layout),
        {ok, Restored} = tmux_pane:get(Server, PaneId),
        120 = tmux_model:get(width, Restored),
        12 = tmux_model:get(height, Restored),
        lists:foreach(fun(Bad) ->
            {error, #{code := invalid_layout}} = tmux_window:select_layout(Window, Bad)
        end, [<<"tiled; kill-server;">>, <<"not-a-layout">>, <<"a">>, <<"-n">>]),
        {error, #{code := command_error}} = tmux_window:select_layout(Window, <<"0000,x">>),
        {ok, Version} = tmux_server:version(Server),
        Json = <<"{\"V\":2,\"L\":{}}">>,
        case tmux_version:at_least(Version, {3, 8}) of
            false ->
                {error, #{code := unsupported_capability, capability := layout_json}} =
                    tmux_window:select_layout(Window, Json);
            true ->
                {error, #{code := command_error}} = tmux_window:select_layout(Window, Json)
        end,
        {ok, _} = tmux_session:kill(Session),
        {error, #{code := target_gone}} = tmux_pane:resize(Pane, #{width => 30})
    end).

window_geometry(Config) ->
    Info = with_server(Config, fun(Server, Fixture) ->
        Launch = #{argv => [<<"/bin/cat">>]},
        {ok, Session} = tmux_session:create(Server,
            #{name => <<"window-geometry">>, width => 100, height => 30, launch => Launch}),
        {ok, Initial} = tmux_server:snapshot(Server),
        [Window] = tmux_snapshot:windows(Initial),
        WindowId = tmux_model:get(id, Window),
        {ok, Command} = tmux_window:resize_command(Window, #{width => 80, height => 24}),
        {ok, Operation} = tmux_operation:start(Server, Command, #{}),
        {ok, #{cleanup := complete}} = tmux_operation:await(Operation, 900),
        {ok, Both} = tmux_window:get(Server, WindowId),
        {80, 24} = dimensions(Both),
        {ok, _} = tmux_window:resize(Window, #{width => 110}),
        {ok, WidthOnly} = tmux_window:get(Server, WindowId),
        {110, 24} = dimensions(WidthOnly),
        {ok, _} = tmux_window:resize(Window, #{height => 31}),
        {ok, HeightOnly} = tmux_window:get(Server, WindowId),
        {110, 31} = dimensions(HeightOnly),
        {100, 30} = dimensions(Window),
        {ok, _} = tmux_pane:split(Window,
            #{direction => horizontal, launch => Launch}),
        {ok, _} = tmux_window:select_layout(Window, even_horizontal),
        {ok, Arranged} = tmux_window:get(Server, WindowId),
        {110, 31} = dimensions(Arranged),
        {ok, Keeper} = tmux_window:create(Session, #{launch => Launch}),
        KeeperId = tmux_model:get(id, Keeper),
        {ok, KeeperBefore} = tmux_window:get(Server, KeeperId),
        {ok, BeforeRemoval} = tmux_server:snapshot(Server),
        lists:foreach(fun(Pane) ->
            ok = tmux_test_fixture:track_process(Fixture, tmux_model:get(pid, Pane))
        end, tmux_snapshot:panes(BeforeRemoval)),
        Trace = trace:session_create(window_resize_validation, self(), []),
        try
            1 = trace:function(Trace, {tmux_server, command, 3}, true, [call_count]),
            {error, #{code := invalid_option}} = tmux_window:resize(Window, #{width => 0}),
            {error, #{code := invalid_option}} = tmux_window:resize(Window, #{width => 10001}),
            {error, #{code := unknown_option}} = tmux_window:resize(Window, #{shrink => true}),
            {error, #{code := wrong_target_kind}} = tmux_window:resize(Session, #{width => 80}),
            {error, #{code := observation_mismatch}} = tmux_window:resize(
                Window#tmux_model:window{id = KeeperId}, #{width => 80}),
            {call_count, 0} = trace:info(Trace, {tmux_server, command, 3}, call_count)
        after true = trace:session_destroy(Trace)
        end,
        {ok, _} = tmux_window:kill(Window),
        {error, #{code := target_gone}} = tmux_window:resize(Window, #{width => 80}),
        {ok, KeeperAfter} = tmux_window:get(Server, KeeperId),
        true = dimensions(KeeperBefore) =:= dimensions(KeeperAfter),
        ok = tmux_server:close(Server),
        {error, #{code := stale_reference}} = tmux_window:resize(Keeper, #{height => 20}),
        tmux_test_fixture:info(Fixture)
    end),
    false = filelib:is_dir(maps:get(directory, Info)),
    ct:log("window resize fixture removed: ~ts; tracked processes: ~p",
        [maps:get(directory, Info), maps:keys(maps:get(tracked_processes, Info))]).

dimensions(Window) -> {tmux_model:get(width, Window), tmux_model:get(height, Window)}.

membership_actions(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        Launch = #{launch => #{argv => [<<"/bin/cat">>]}},
        {ok, Work} = tmux_session:create(Server, Launch#{name => <<"work">>}),
        {ok, Mirror} = tmux_session:create(Server, Launch#{name => <<"mirror">>}),
        WorkId = tmux_model:get(id, Work),
        MirrorId = tmux_model:get(id, Mirror),
        {ok, Shared} = tmux_window:create(Work, Launch),
        SharedId = tmux_model:get(id, Shared),
        {ok, Source} = tmux_window_link:get(Server, WorkId, 1),
        SharedId = tmux_model:get(window_id, Source),
        {ok, Detached} = tmux_model:window_link(tmux_model:to_map(Source)),
        {error, #{code := detached_reference}} = tmux_window_link:select(Detached),
        {ok, Bound} = tmux_server:bind(Server, Detached),
        SharedId = tmux_model:get(window_id, Bound),
        {ok, _} = tmux_window_link:link(Source, Work, #{index => 7}),
        {ok, _} = tmux_window_link:link(Source, Mirror, #{index => 9}),
        {error, #{code := command_error}} =
            tmux_window_link:link(Source, Mirror, #{index => 9}),
        {ok, Copy} = tmux_window_link:get(Server, WorkId, 7),
        {ok, OriginalMirror} = tmux_window_link:get(Server, MirrorId, 0),
        OtherId = tmux_model:get(window_id, OriginalMirror),
        {ok, Mirrored} = tmux_window_link:get(Server, MirrorId, 9),
        {ok, _} = tmux_window_link:swap(Mirrored, OriginalMirror, #{}),
        {error, #{code := stale_link, expected := SharedId, actual := OtherId}} =
            tmux_window_link:unlink(Mirrored, #{force => true}),
        {error, #{code := stale_link, expected := SharedId, actual := OtherId}} =
            tmux_server:bind(Server, Mirrored),
        {ok, StillThere} = tmux_window_link:get(Server, MirrorId, 9),
        OtherId = tmux_model:get(window_id, StillThere),
        {ok, _} = tmux_window_link:move(Copy, Work, #{index => 11}),
        {error, #{code := target_gone}} = tmux_window_link:get(Server, WorkId, 7),
        {error, #{code := stale_link}} = tmux_window_link:select(Copy),
        {ok, Moved} = tmux_window_link:get(Server, WorkId, 11),
        SharedId = tmux_model:get(window_id, Moved),
        {ok, _} = tmux_window_link:unlink(Moved, #{}),
        {ok, Kept} = tmux_window_link:get(Server, WorkId, 1),
        SharedId = tmux_model:get(window_id, Kept),
        {ok, Selected} = tmux_window_link:get(Server, MirrorId, 0),
        {ok, _} = tmux_window_link:select(Selected),
        {ok, Active} = tmux_window_link:get(Server, MirrorId, 0),
        true = tmux_model:get(active, Active),
        {error, #{code := command_error}} = tmux_window_link:unlink(StillThere, #{}),
        {ok, _} = tmux_window_link:unlink(StillThere, #{force => true}),
        {error, #{code := target_gone}} = tmux_window:get(Server, OtherId),
        #{socket := Socket} = tmux_test_fixture:info(Fixture),
        {ok, SecondOwner} = tmux_server:open(#{socket_path => Socket,
            executable => proplists:get_value(executable, Config)}),
        try
            {ok, OtherOwnerSession} = tmux_session:get(SecondOwner, WorkId),
            {error, #{code := different_owner}} =
                tmux_window_link:link(Source, OtherOwnerSession, #{index => 13})
        after ok = tmux_server:close(SecondOwner)
        end,
        {ok, _} = tmux_session:kill(Mirror),
        {ok, _} = tmux_session:kill(Work)
    end).

respawn(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        #{directory := Directory} = tmux_test_fixture:info(Fixture),
        Cwd = list_to_binary(filename:join(Directory, "respawn-#{pid};")),
        ok = file:make_dir(Cwd),
        Ready = filename:join(Directory, "respawn-ready"),
        {ok, Listener} = gen_tcp:listen(0, [local, {ifaddr, {local, Ready}},
            binary, {packet, 4}, {active, false}]),
        Argument = <<"literal; #{pid}\n">>,
        Value = <<"fresh;\n#{pane_id}">>,
        Key = <<"LIBTMUX_PROBE_", (binary:encode_hex(crypto:strong_rand_bytes(8)))/binary>>,
        {Child, ChildArguments} = tmux_test_child:command(<<"respawn-report">>,
            [list_to_binary(Ready), Argument, Key]),
        try
            Launch = #{launch => #{argv => [<<"/bin/cat">>]}},
            {ok, Session} = tmux_session:create(Server, Launch),
            {ok, Window} = tmux_window:create(Session, Launch),
            {ok, Pane} = tmux_pane:split(Window, Launch),
            PaneId = tmux_model:get(id, Pane),
            OriginalPid = tmux_model:get(pid, Pane),
            {ok, Before} = tmux_server:snapshot(Server),
            lists:foreach(fun(Row) ->
                ok = tmux_test_fixture:track_process(Fixture, tmux_model:get(pid, Row))
            end, tmux_snapshot:panes(Before)),
            WindowId = tmux_model:get(id, Window),
            {ok, First} = tmux_select:one(#{window_id => WindowId, index => 0},
                tmux_select:panes(Before)),
            {ok, Inactive} = tmux_select:one(#{window_id => WindowId},
                tmux_select:window_links(Before)),
            false = tmux_model:get(active, Inactive),
            {error, #{code := command_error}} = tmux_pane:respawn(Pane, #{}),
            {ok, Unchanged} = tmux_pane:get(Server, PaneId),
            OriginalPid = tmux_model:get(pid, Unchanged),
            {error, #{code := command_error}} = tmux_window:respawn(Window, #{}),
            {ok, _} = tmux_pane:respawn(Pane, #{force => true, cwd => Cwd,
                env => #{Key => Value}, launch => #{argv => [Child | ChildArguments]}}),
            {ok, Spawned} = tmux_pane:get(Server, PaneId),
            NewPid = tmux_model:get(pid, Spawned),
            ok = tmux_test_fixture:track_process(Fixture, NewPid),
            {ok, Peer} = gen_tcp:accept(Listener, 10000),
            try
                {ok, Payload} = gen_tcp:recv(Peer, 0, 10000),
                [Argument, Cwd, Value, NewPid] = json:decode(Payload),
                true = NewPid =/= OriginalPid,
                {ok, Fresh} = tmux_pane:get(Server, PaneId),
                NewPid = tmux_model:get(pid, Fresh),
                OriginalPid = tmux_model:get(pid, Pane)
            after ok = gen_tcp:close(Peer)
            end,
            {ok, _} = tmux_pane:respawn(Pane, #{force => true}),
            {ok, Reused} = tmux_pane:get(Server, PaneId),
            ReusedPid = tmux_model:get(pid, Reused),
            ok = tmux_test_fixture:track_process(Fixture, ReusedPid),
            {ok, ReusedPeer} = gen_tcp:accept(Listener, 10000),
            try
                {ok, ReusedPayload} = gen_tcp:recv(ReusedPeer, 0, 10000),
                [Argument, Cwd, <<"unset">>, ReusedPid] = json:decode(ReusedPayload)
            after ok = gen_tcp:close(ReusedPeer)
            end,
            {ok, _} = tmux_window:respawn(Window, #{force => true}),
            {ok, OnePane} = tmux_window:get(Server, tmux_model:get(id, Window)),
            1 = tmux_model:get(pane_count, OnePane),
            {error, #{code := target_gone}} = tmux_pane:get(Server, PaneId),
            {ok, Restarted} = tmux_pane:get(Server, tmux_model:get(id, First)),
            ok = tmux_test_fixture:track_process(Fixture, tmux_model:get(pid, Restarted)),
            true = tmux_model:get(pid, Restarted) =/= tmux_model:get(pid, First),
            {ok, Selected} = tmux_window_link:get(Server,
                tmux_model:get(session_id, Inactive), tmux_model:get(index, Inactive)),
            true = tmux_model:get(active, Selected),
            {ok, _} = tmux_session:kill(Session)
        after ok = gen_tcp:close(Listener)
        end
    end).

capture_bytes(Config) ->
    with_server(Config, fun(Server, _) ->
        {ok, Session} = tmux_session:create(Server, #{name => <<"capture">>}),
        {ok, Window} = tmux_window:create(Session, #{launch => #{argv => [<<"/bin/cat">>]}}),
        {ok, Pane} = tmux_pane:split(Window, #{launch => #{shell => <<>>}}),
        {ok, Input} = tmux_command:raw(<<"display-message">>,
            [<<"-I">>, <<"-t">>, tmux_model:get(id, Pane)]),
        {ok, _} = tmux_server:command(Server, Input, #{stdin => <<"first\r\nsecond">>}),
        {ok, <<"first\nsecond\n">>} = tmux_pane:capture(Pane, #{start => 0, 'end' => 1}),
        {ok, _} = tmux_pane:kill(Pane),
        {error, #{code := target_gone}} = tmux_pane:capture(Pane, #{}),
        {ok, _} = tmux_session:kill(Session)
    end).

linked_snapshot(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        {ok, Session} = tmux_session:create(Server,
            #{name => <<"graph">>, window_name => <<"before">>, launch => #{argv => [<<"/bin/cat">>]}}),
        {ok, Other} = tmux_session:create(Server,
            #{name => <<"other">>, launch => #{argv => [<<"/bin/cat">>]}}),
        SessionId = tmux_model:get(id, Session),
        OtherId = tmux_model:get(id, Other),
        {ok, #{stdout := WindowOutput, exit_status := 0}} = tmux_test_fixture:command(Fixture,
            [<<"list-windows">>, <<"-t">>, SessionId, <<"-F">>, <<"#{window_id}">>]),
        WindowId = string:trim(WindowOutput, trailing, "\n"),
        {ok, Window} = tmux_window:get(Server, WindowId),
        {ok, Pane} = tmux_pane:split(Window, #{launch => #{shell => <<>>}}),
        lists:foreach(fun(Target) ->
            {ok, #{exit_status := 0}} = tmux_test_fixture:command(Fixture,
                [<<"link-window">>, <<"-d">>, <<"-s">>, WindowId, <<"-t">>, Target])
        end, [<<SessionId/binary, ":7">>, <<SessionId/binary, ":11">>,
              <<OtherId/binary, ":4">>]),
        Title = <<"line one %end 1 2 3 #{pid} $HOME ${literal}">>,
        {ok, LiteralTitle} = tmux_command:literal_format(Title),
        {ok, SetTitle} = tmux_command:raw(<<"select-pane">>,
            [<<"-t">>, tmux_model:get(id, Pane), <<"-T">>, LiteralTitle]),
        {ok, _} = tmux_server:command(Server, SetTitle, #{}),
        {ok, Snapshot} = tmux_server:snapshot(Server),
        2 = length(tmux_snapshot:sessions(Snapshot)),
        2 = length(tmux_snapshot:windows(Snapshot)),
        3 = length(tmux_snapshot:panes(Snapshot)),
        5 = length(tmux_snapshot:window_links(Snapshot)),
        {ok, CapturedSession} = tmux_snapshot:get(session, SessionId, Snapshot),
        {ok, CapturedWindow} = tmux_snapshot:get(window, WindowId, Snapshot),
        {ok, [CapturedWindow]} = tmux_snapshot:related(windows, CapturedSession, Snapshot),
        {ok, Memberships} = tmux_snapshot:related(window_links, CapturedSession, Snapshot),
        [0, 7, 11] = [tmux_model:get(index, L) || L <- Memberships],
        {ok, Children} = tmux_snapshot:related(panes, CapturedWindow, Snapshot),
        [0, 1] = [tmux_model:get(index, P) || P <- Children],
        {ok, CapturedPane} = tmux_snapshot:get(pane, tmux_model:get(id, Pane), Snapshot),
        Title = tmux_model:get(title, CapturedPane),
        #{id := SnapshotId, generation := Generation, capture_started := Start,
          capture_finished := Finish, source_calls := Calls, observed_bytes := Bytes} =
            tmux_snapshot:metadata(Snapshot),
        true = is_reference(Generation),
        true = Start =< Finish,
        9 = length(Calls),
        {ok, Isolated} = tmux_server:snapshot(Server, #{hydration => isolated}),
        21 = length(maps:get(source_calls, tmux_snapshot:metadata(Isolated))),
        lists:foreach(fun(Entity) ->
            Expected = [tmux_model:to_map(R) || R <- tmux_snapshot:rows(Entity, Snapshot)],
            Expected = [tmux_model:to_map(R) || R <- tmux_snapshot:rows(Entity, Isolated)]
        end, [session, window, window_link, pane]),
        Bytes = lists:sum([maps:get(stdout_bytes, Call) || Call <- Calls]),
        true = lists:all(fun(#{started := A, finished := B}) ->
            Start =< A andalso A =< B andalso B =< Finish
        end, Calls),
        SnapshotId = tmux_model:snapshot_id(CapturedPane),
        ok = tmux_snapshot:require([{relation, session, windows}, {field, pane, title}], Snapshot),
        {ok, _} = tmux_window:rename(Window, <<"after">>),
        <<"before">> = tmux_model:get(name, CapturedWindow),
        {ok, NewSnapshot} = tmux_server:snapshot(Server),
        {ok, NewWindow} = tmux_snapshot:get(window, WindowId, NewSnapshot),
        <<"after">> = tmux_model:get(name, NewWindow),
        {error, #{code := snapshot_row_mismatch}} =
            tmux_snapshot:related(panes, CapturedWindow, NewSnapshot),
        ok = tmux_server:close(Server),
        {ok, Children} = tmux_snapshot:related(panes, CapturedWindow, Snapshot),
        %% Count real calls in an isolated trace session. Local filtering must
        %% remain independent of the now-closed owner and stop on match two.
        Trace = trace:session_create(local_query, self(), []),
        Boundaries = [{tmux_transport, run, 3}, {tmux_operation, start, 3},
                      {tmux_server, command, 3}, {tmux_observe, snapshot, 2},
                      {tmux_observe, get, 3}],
        try
            lists:foreach(fun(MFA) -> 1 = trace:function(Trace, MFA, true, [call_count]) end, Boundaries),
            Selection = tmux_select:panes(Snapshot),
            Criteria = #{title => Title, pid => #{present => false},
                         window => #{is => #{name => <<"before">>}}},
            {ok, CapturedPane} = tmux_select:one(Criteria, Selection),
            1 = tmux_select:count(#{panes => #{count => #{gte => 2}}}, tmux_select:windows(Snapshot)),
            1 = tmux_select:count(#{window_links => #{count => 3}}, tmux_select:sessions(Snapshot)),
            1 = trace:function(Trace, {tmux_filter_eval, matches, 2}, true, [call_count]),
            {error, {multiple_matches, #{at_least := 2}}} = tmux_select:one(#{}, Selection),
            {call_count, 2} = trace:info(Trace, {tmux_filter_eval, matches, 2}, call_count),
            lists:foreach(fun(MFA) -> {call_count, 0} = trace:info(Trace, MFA, call_count) end, Boundaries)
        after true = trace:session_destroy(Trace)
        end,
        {error, #{code := stale_reference}} = tmux_window:rename(CapturedWindow, <<"closed">>)
    end).

snapshot_limits(Config) ->
    with_server(Config, fun(Server, Fixture) ->
        {ok, Empty} = tmux_server:snapshot(Server),
        [] = tmux_snapshot:panes(Empty),
        ok = tmux_snapshot:require([{relation, session, windows}, {field, pane, title}], Empty),
        {ok, _} = tmux_session:create(Server, #{name => <<"limits">>, launch => #{argv => [<<"/bin/cat">>]}}),
        {error, #{code := capture_limit, limit := max_rows}} =
            tmux_server:snapshot(Server, #{max_rows => 1}),
        {error, #{code := output_limit, stream := stdout}} =
            tmux_server:snapshot(Server, #{max_bytes => 1}),
        {error, #{code := unsupported_consistency}} =
            tmux_server:snapshot(Server, #{consistency => atomic}),
        {error, #{code := invalid_capture_options}} =
            tmux_server:snapshot(Server, #{max_rows => 0}),
        {ok, Snapshot} = tmux_server:snapshot(Server),
        [_] = tmux_snapshot:sessions(Snapshot),
        %% A real after-hook changes membership after the first pane scan.
        Hook = <<"set-hook -gu after-list-panes ; "
                 "new-window -d -t limits: -n added /bin/cat">>,
        {ok, #{exit_status := 0}} = tmux_test_fixture:command(Fixture,
            [<<"set-hook">>, <<"-g">>, <<"after-list-panes">>, Hook]),
        {error, #{code := inconsistent_capture, reason := topology_changed}} =
            tmux_server:snapshot(Server),
        {ok, Repeated} = tmux_server:snapshot(Server),
        2 = length(tmux_snapshot:windows(Repeated))
    end).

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
