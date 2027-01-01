-module(tmux_capability_tests).
-compile(nowarn_missing_spec).
-include_lib("eunit/include/eunit.hrl").

shared_gate_registry_test() ->
    {ok, Old} = tmux_version:parse(<<"tmux 3.3a">>),
    {ok, Current} = tmux_version:parse(<<"tmux 3.8">>),
    Features = tmux_capability:features(),
    ?assertEqual(Features, lists:usort(Features)),
    lists:foreach(fun(Feature) ->
        {ok, Info} = tmux_capability:describe(Feature),
        ?assert(is_binary(maps:get(minimum, Info))),
        ?assertMatch([_ | _], maps:get(apis, Info)),
        ?assertMatch({ok, #{supported := true}},
            tmux_capability:decision(Current, Feature))
    end, Features),
    lists:foreach(fun(Feature) ->
        ?assertMatch({ok, #{supported := false}},
            tmux_capability:decision(Old, Feature))
    end, [paste_sanitize, cleaned_names, rename_replaces,
          strict_named_target, control_no_detach]),
    ?assertMatch({error, #{code := unknown_capability}},
        tmux_capability:decision(Current, unknown)),
    #{schema := <<"libtmux-capabilities/1">>, port := <<"erlang">>,
      floor := #{minimum := <<"3.3a">>}, capabilities := Manifest,
      workarounds := []} = tmux_capability:manifest(),
    Ids = [Id || #{id := Id} <- Manifest],
    ?assertEqual(length(Ids), length(lists:usort(Ids))),
    [KeepAttached] = [Entry || #{id := <<"control-no-detach-on-destroy">>} = Entry <- Manifest],
    ?assertMatch(#{handling := <<"fallback">>, since := <<"3.6">>,
                   fallback := <<"omit-no-detach-on-destroy">>}, KeepAttached),
    ?assertNot(maps:is_key(error, KeepAttached)),
    [Stream] = [Entry || #{id := <<"control-stream">>} = Entry <- Manifest],
    ?assertMatch(#{handling := <<"refuse">>, since := <<"3.3a">>,
                   apis := [<<"tmux_stream:subscribe/3">>]}, Stream),
    [Layout] = [Entry || #{id := <<"layout-json">>} = Entry <- Manifest],
    ?assertMatch(#{handling := <<"refuse">>, since := <<"3.8">>,
                   error := <<"t:tmux_capability:refusal/0">>}, Layout).

native_catalogue_test() ->
    {ok, Floor} = tmux_version:parse(<<"tmux 3.3">>),
    {ok, NewKeys} = tmux_version:parse(<<"tmux 3.4">>),
    {ok, Latest} = tmux_version:parse(<<"tmux 3.8">>),
    {ok, #{argument_spec := FloorKeys, source := Source}} =
        tmux_capability:command(Floor, <<"send-keys">>),
    ?assertEqual(nomatch, binary:match(FloorKeys, <<"K">>)),
    ?assertEqual(<<"cmd-send-keys.c">>, maps:get(file, Source)),
    ?assertEqual(64, byte_size(maps:get(sha256, Source))),
    {ok, #{argument_spec := ClientKeys}} =
        tmux_capability:command(NewKeys, <<"send-keys">>),
    ?assertNotEqual(nomatch, binary:match(ClientKeys, <<"K">>)),
    {ok, #{argument_spec := Formats}} =
        tmux_capability:command(Latest, <<"list-keys">>),
    ?assertNotEqual(nomatch, binary:match(Formats, <<"F:">>)),
    {ok, Commands} = tmux_capability:commands(Floor),
    ?assertEqual(Commands, lists:usort(Commands)),
    ?assert(lists:member(<<"bind-key">>, Commands)),
    ?assertMatch({error, #{code := unknown_command}},
        tmux_capability:command(Floor, <<"lsk">>)),
    {ok, Uncatalogued} = tmux_version:parse(<<"tmux 3.99">>),
    ?assertMatch({error, #{code := unsupported_command_catalogue}},
        tmux_capability:commands(Uncatalogued)),
    ?assertEqual(ok, tmux_capability:require(Uncatalogued, layout_json)),
    {ok, Tracking} = tmux_version:parse(<<"tmux next-3.8">>),
    ?assertMatch({error, #{code := unsupported_command_catalogue}},
        tmux_capability:commands(Tracking)),
    ?assertMatch({error, #{code := unsupported_capability}},
        tmux_capability:require(Tracking, layout_json)),
    {ok, Candidate} = tmux_version:parse(<<"tmux 3.8-rc2">>),
    ?assertMatch({error, #{code := unsupported_command_catalogue}},
        tmux_capability:commands(Candidate)),
    ?assertMatch({error, #{code := unsupported_capability}},
        tmux_capability:require(Candidate, layout_json)),
    lists:foreach(fun(Release) ->
        {ok, Version} = tmux_version:require(<<"tmux ", Release/binary>>),
        ?assertMatch({ok, _},
            tmux_capability:command(Version, <<"send-keys">>))
    end, [<<"3.3a">>, <<"3.4">>, <<"3.5">>, <<"3.5a">>, <<"3.6">>,
          <<"3.6a">>, <<"3.6b">>, <<"3.7">>, <<"3.7a">>, <<"3.7b">>,
          <<"3.7c">>, <<"3.8">>, <<"3.8a">>, <<"3.8b">>]).

feature_gates_test() ->
    {ok, Floor} = tmux_version:parse(<<"tmux 3.3">>),
    {ok, ClientKeys} = tmux_version:parse(<<"tmux 3.4">>),
    {ok, Formats} = tmux_version:parse(<<"tmux 3.7c">>),
    {ok, Latest} = tmux_version:parse(<<"tmux 3.8">>),
    ?assertMatch({ok, #{minimum := <<"3.8">>}}, tmux_capability:describe(layout_json)),
    ?assertEqual({error, #{code => unsupported_capability,
        capability => layout_json, minimum => <<"3.8">>, found => <<"3.3">>,
        required => <<"3.8">>, hint => <<"Use a tmux daemon at or above the required release.">>}},
        tmux_capability:require(Floor, layout_json)),
    ?assertEqual(ok, tmux_capability:require(Latest, layout_json)),
    ?assertEqual(ok, tmux_capability:require(Floor, native_list_filter)),
    ?assertMatch({error, #{code := unsupported_capability, found := <<"3.3">>,
                           required := <<"3.3a">>, hint := _}},
        tmux_capability:require(Floor, control_stream)),
    ?assertMatch({error, #{code := unsupported_capability}},
        tmux_capability:require(Floor, send_client_keys)),
    ?assertEqual(ok, tmux_capability:require(ClientKeys, send_client_keys)),
    ?assertEqual(ok, tmux_capability:require(Formats, key_list_format)),
    ?assertMatch({error, #{code := unknown_capability}},
        tmux_capability:describe(unknown)),
    ?assertMatch({error, #{code := invalid_version}},
        tmux_capability:require(invalid, layout_json)),
    lists:foreach(fun(Invalid) ->
        ?assertMatch({error, #{code := invalid_version}},
            tmux_capability:decision(Invalid, layout_json))
    end, [Latest#{candidate => -1}, Latest#{candidate => invalid},
          Latest#{candidate => 1, tracking => true},
          Latest#{candidate => 1, patch => <<"a">>},
          Latest#{tracking => true, patch => <<"a">>}]).

pane_exit_event_gate_test() ->
    {ok, BeforeEvents} = tmux_version:parse(<<"tmux 3.7c">>),
    {ok, NativeEvents} = tmux_version:parse(<<"tmux 3.8">>),
    {ok, #{argument_spec := OldFlags}} =
        tmux_capability:command(BeforeEvents, <<"wait-for">>),
    {ok, #{argument_spec := NewFlags}} =
        tmux_capability:command(NativeEvents, <<"wait-for">>),
    ?assertEqual(nomatch, binary:match(OldFlags, <<"E">>)),
    ?assertNotEqual(nomatch, binary:match(NewFlags, <<"EF:">>)),
    ?assertNotEqual(nomatch, binary:match(NewFlags, <<"l">>)),
    {ok, #{minimum := <<"3.8">>, handling := fallback,
           flags := #{<<"wait-for">> := [<<"-E">>, <<"-F">>, <<"-l">>]},
           fallback := <<"supervised-pane-died-hook">>}} =
        tmux_capability:describe(pane_exit_event),
    lists:foreach(fun({Release, Supported}) ->
        {ok, Version} = tmux_version:parse(<<"tmux ", Release/binary>>),
        ?assertMatch({ok, #{supported := Supported}},
            tmux_capability:decision(Version, pane_exit_event))
    end, [{<<"3.3a">>, false}, {<<"3.7c">>, false}, {<<"next-3.8">>, false},
          {<<"3.8-rc2">>, false}, {<<"3.8">>, true}, {<<"3.8a">>, true}]),
    lists:foreach(fun(Invalid) ->
        ?assertMatch({error, #{code := invalid_version}},
            tmux_capability:decision(Invalid, pane_exit_event))
    end, [#{major => 3}, NativeEvents#{candidate => invalid},
          NativeEvents#{tracking => true, patch => <<"a">>}]),
    #{capabilities := Entries} = tmux_capability:manifest(),
    [Entry] = [Item || #{id := <<"pane-exit-event">>} = Item <- Entries],
    ?assertMatch(#{since := <<"3.8">>, handling := <<"fallback">>,
                   fallback := <<"supervised-pane-died-hook">>}, Entry).

program_gate_test() ->
    {ok, BelowFloor} = tmux_version:parse(<<"tmux 3.3">>),
    {ok, Floor} = tmux_version:parse(<<"tmux 3.3a">>),
    {ok, BeforeCounters} = tmux_version:parse(<<"tmux 3.7c">>),
    {ok, Counters} = tmux_version:parse(<<"tmux 3.8">>),
    ?assertMatch({error, #{code := unsupported_capability, capability := program_argv,
                           found := <<"3.3">>, required := <<"3.3a">>}},
        tmux_capability:require(BelowFloor, program_argv)),
    ?assertEqual(ok, tmux_capability:require(Floor, program_argv)),
    ?assertMatch({error, #{code := unsupported_capability, capability := program_owned,
                           found := <<"3.7c">>, required := <<"3.8">>}},
        tmux_capability:require(BeforeCounters, program_owned)),
    ?assertEqual(ok, tmux_capability:require(Counters, program_owned)),
    #{capabilities := Entries} = tmux_capability:manifest(),
    Apis = [<<"tmux_program:run/3">>, <<"tmux_program:start/3">>],
    ?assertEqual([<<"pane-exit-event">>, <<"program-argv">>, <<"program-owned">>],
        lists:sort([Id || #{id := Id} <- Entries,
                          binary:match(Id, [<<"program">>, <<"pane-exit">>]) =/= nomatch])),
    [Argv] = [Entry || #{id := <<"program-argv">>} = Entry <- Entries],
    ?assertMatch(#{handling := <<"refuse">>, error := <<"t:tmux_capability:refusal/0">>,
                   apis := [<<"tmux_session:create/2">>, <<"tmux_window:create/2">>,
                            <<"tmux_pane:split/2">>, <<"tmux_pane:respawn/2">>,
                            <<"tmux_window:respawn/2">>]}, Argv),
    %% The floor entry lists no API that another entry refuses above the floor.
    Refused = lists:append([Listed || #{handling := <<"refuse">>, since := Since,
                                        apis := Listed} <- Entries,
                                      not tmux_version:at_least(Floor, Since)]),
    ?assertEqual(Apis, [Api || Api <- Apis, lists:member(Api, Refused)]),
    ?assertEqual([], [Api || Api <- maps:get(apis, Argv), lists:member(Api, Refused)]),
    ?assertEqual([<<"new-session">>, <<"new-window">>, <<"split-window">>,
                  <<"respawn-pane">>, <<"respawn-window">>],
        [Command || #{command := Command} <- maps:get(commands, Argv)]),
    ?assertEqual(tmux_version:floor(), maps:get(since, Argv)),
    [Owned] = [Entry || #{id := <<"program-owned">>} = Entry <- Entries],
    ?assertMatch(#{since := <<"3.8">>, handling := <<"refuse">>,
                   error := <<"t:tmux_capability:refusal/0">>, apis := Apis,
                   commands := [#{command := <<"display-message">>, flags := [<<"-F">>, <<"-I">>]},
                                #{command := <<"capture-pane">>,
                                  flags := [<<"-C">>, <<"-P">>, <<"-S">>]}]}, Owned).

manifest_apis_are_exported_test() ->
    #{capabilities := Entries} = tmux_capability:manifest(),
    lists:foreach(fun(Api) ->
        [Module, Call] = binary:split(Api, <<":">>),
        [Function, Arity] = binary:split(Call, <<"/">>),
        {module, Loaded} = code:ensure_loaded(binary_to_existing_atom(Module)),
        ?assert(erlang:function_exported(Loaded, binary_to_existing_atom(Function),
                                         binary_to_integer(Arity)), Api)
    end, lists:usort(lists:append([Apis || #{apis := Apis} <- Entries]))).

%% The docs site resolves `error` as a type the API reference documents.
manifest_errors_are_documented_types_test() ->
    #{capabilities := Entries} = tmux_capability:manifest(),
    Errors = lists:usort([Error || #{error := Error} <- Entries]),
    ?assertEqual(length([refuse || #{handling := <<"refuse">>} <- Entries]),
                 length([Error || #{error := Error} <- Entries])),
    lists:foreach(fun(<<"t:", Name/binary>> = Error) ->
        [Module, Type] = binary:split(Name, <<":">>),
        [Label, Arity] = binary:split(Type, <<"/">>),
        {ok, {docs_v1, _, erlang, _, _, _, Docs}} =
            code:get_doc(binary_to_existing_atom(Module)),
        Kind = {type, binary_to_existing_atom(Label), binary_to_integer(Arity)},
        ?assertMatch([#{exported := true}],
            [Meta || {Entry, _, _, #{<<"en">> := _}, Meta} <- Docs, Entry =:= Kind], Error)
    end, Errors),
    {ok, Old} = tmux_version:parse(<<"tmux 3.7c">>),
    {error, Refusal} = tmux_capability:require(Old, program_owned),
    ?assertEqual([capability, code, found, hint, minimum, required],
                 lists:sort(maps:keys(Refusal))).
