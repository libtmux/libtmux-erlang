-module(tmux_program_tests).
-compile(nowarn_missing_spec).
-include_lib("eunit/include/eunit.hrl").

%% A later read that runs out of time leaves the first screen. admission_expired
%% means the endpoint took over 900 ms to accept the read.
late_read_keeps_the_screen_test() ->
    [?assertEqual({ok, #{screen => <<"first">>, screen_settled => false}},
                  settled(5000, {error, #{code => Code}}))
     || Code <- [deadline, admission_expired]].

failed_read_fails_the_run_test() ->
    Error = {error, #{code => program_generation_changed}},
    ?assertEqual(Error, settled(5000, Error)).

%% The owner ends the run at the deadline, so the later reads stop before it.
later_reads_leave_time_to_return_test() ->
    Deadline = now_ms() + 600,
    Read = fun
        (#{deadline := Until}) when Until =:= Deadline -> first();
        (#{deadline := Until}) ->
            ?assert(Until =< Deadline - 200),
            {error, #{code => deadline}}
    end,
    ?assertMatch({ok, #{screen_settled := false}},
                 tmux_program:settled_capture(Read, #{deadline => Deadline})).

settled(Time, Later) ->
    Deadline = now_ms() + Time,
    Read = fun(#{deadline := Until}) when Until =:= Deadline -> first(); (_) -> Later end,
    tmux_program:settled_capture(Read, #{deadline => Deadline}).

first() -> {{alive, <<"1">>}, {ok, #{screen => <<"first">>}}}.

now_ms() -> erlang:monotonic_time(millisecond).

count_pending_test() ->
    ?assertEqual(0, tmux_program:count_pending(<<>>, 0)),
    %% Signed-char (x86_64) escapes 0x80..0xff as \ooo; unsigned-char (arm64) keeps them literal.
    ?assertEqual(9, tmux_program:count_pending(<<"\\033]0;caf\\303\\251">>, 0)),
    ?assertEqual(9, tmux_program:count_pending(<<"\\033]0;caf", 16#c3, 16#a9>>, 0)),
    ?assertEqual(8, tmux_program:count_pending(<<"\\033]0;a\\015\\012\\134">>, 0)),
    ?assertEqual(4, tmux_program:count_pending(<<"\\377\x7f\\x">>, 0)),
    ?assertEqual(4, tmux_program:count_pending(<<16#ff, 16#7f, "\\x">>, 0)),
    %% Non-octal digits and a trailing backslash count as literal bytes.
    ?assertEqual(5, tmux_program:count_pending(<<"\\400\\">>, 0)).

capture_result_boundaries_test() ->
    Target = {<<"%1">>, <<"100">>, <<"/dev/pts/4">>},
    Utf8 = <<"caf", 16#c3, 16#a9, "\n">>,
    Header = <<"%1\t100\t/dev/pts/4\t1\t2\t7\t\tS\t1\t1000\t2\t3\t4\n">>,
    %% Exact byte limit keeps the full UTF-8 screen.
    ?assertMatch({dead, {ok, #{exit := {status, 7}, screen := Utf8,
                               encoding := terminal_bytes, pending_bytes := 0,
                               history := #{size := 1, limit := 1000, added := 2,
                                            collected := 3, generation := 4}}}},
        tmux_program:capture_result({complete, <<Header/binary, "\n", Utf8/binary>>},
                                    Target, {status, 7}, byte_size(Utf8), 8)),
    %% One byte over the limit drops the whole screen rather than cutting UTF-8.
    {dead, {error, TooBig}} = tmux_program:capture_result(
        {complete, <<Header/binary, "\n", Utf8/binary>>},
        Target, {status, 7}, byte_size(Utf8) - 1, 8),
    ?assertMatch(#{code := output_limit, stream := stdout, limit := 5,
                   exit := {status, 7}, pending_bytes := 0}, TooBig),
    ?assertNot(maps:is_key(screen, TooBig)),
    %% Escaped UTF-8 pending bytes count as raw bytes (2 bytes for \303\251).
    Pending = <<"\\033]0;caf\\303\\251">>,
    ?assertMatch({dead, {ok, #{pending_bytes := 9, screen := Utf8}}},
        tmux_program:capture_result({complete, <<Header/binary, Pending/binary, "\n", Utf8/binary>>},
                                    Target, {status, 7}, 64, 9)),
    {dead, {error, PendingBig}} = tmux_program:capture_result(
        {complete, <<Header/binary, Pending/binary, "\n", Utf8/binary>>},
        Target, {status, 7}, 64, 8),
    ?assertMatch(#{code := output_limit, stream := pending, limit := 8, pending_bytes := 9},
                 PendingBig),
    ?assertNot(maps:is_key(screen, PendingBig)),
    %% Truncated output inside the pending line reports pending limit.
    ?assertMatch({dead, {error, #{code := output_limit, stream := pending, limit := 8}}},
        tmux_program:capture_result({limited, <<Header/binary, Pending/binary>>},
                                    Target, {status, 7}, 64, 8)).

capture_result_errors_test() ->
    Target = {<<"%1">>, <<"100">>, <<"/dev/pts/4">>},
    ?assertEqual({error, #{code => invalid_program_capture}},
        tmux_program:capture_result({complete, <<"short">>}, Target, {status, 7}, 64, 8)),
    WrongPane = <<"%2\t100\t/dev/pts/4\t1\t2\t7\t\tS\t1\t1000\t0\t0\t0\n\n">>,
    ?assertEqual({error, #{code => program_generation_changed}},
        tmux_program:capture_result({complete, WrongPane}, Target, {status, 7}, 64, 8)),
    WrongStatus = <<"%1\t100\t/dev/pts/4\t1\t2\t8\t\tS\t1\t1000\t0\t0\t0\n\n">>,
    ?assertEqual({error, #{code => program_generation_changed}},
        tmux_program:capture_result({complete, WrongStatus}, Target, {status, 7}, 64, 8)),
    ExecFail = <<"%1\t100\t/dev/pts/4\t1\t2\t125\t\tX13\t0\t0\t0\t0\t0\n\n">>,
    ?assertEqual({error, #{code => program_launch_failed, stage => exec, errno => 13}},
        tmux_program:capture_result({complete, ExecFail}, Target, {status, 125}, 64, 8)),
    MissingReport = <<"%1\t100\t/dev/pts/4\t1\t2\t0\t\t\t0\t0\t0\t0\t0\n\n">>,
    ?assertEqual({error, #{code => program_launch_unverified}},
        tmux_program:capture_result({complete, MissingReport}, Target, {status, 0}, 64, 8)),
    ?assertEqual({error, #{code => program_generation_changed}},
        tmux_program:capture_output({ok, #{}}, <<"%7">>)),
    ?assertEqual({ok, {complete, <<"body">>}},
        tmux_program:capture_output({error, #{code => command_error,
                                              stderr => <<"pane is not empty\n">>,
                                              stdout => <<"body">>}}, <<"%7">>)),
    ?assertEqual({error, #{code => target_gone}},
        tmux_program:capture_output({error, #{code => command_error,
                                              stderr => <<"can't find pane: %7\n">>,
                                              stdout => <<>>}}, <<"%7">>)),
    ?assertEqual({error, #{code => command_error, stderr => <<"other\n">>, exit_status => 1}},
        tmux_program:capture_output({error, #{code => command_error, stderr => <<"other\n">>,
                                              stdout => <<"drop">>, exit_status => 1}}, <<"%7">>)).

invalid_launch_and_option_paths_test() ->
    Tmux = <<"/usr/bin/tmux">>,
    Argv = [<<"/usr/bin/true">>],
    ?assertEqual({error, #{code => invalid_program_launch, path => [tmux]}},
        tmux_program:start(<<"tmux">>, Argv, #{})),
    ?assertEqual({error, #{code => invalid_program_launch, path => [argv]}},
        tmux_program:start(Tmux, [<<"true">>], #{})),
    ?assertEqual({error, #{code => invalid_program_options, path => []}},
        tmux_program:start(Tmux, Argv, invalid)),
    ?assertEqual({error, #{code => invalid_program_options, path => [extra]}},
        tmux_program:start(Tmux, Argv, #{extra => 1})),
    ?assertEqual({error, #{code => invalid_program_options, path => [width]}},
        tmux_program:start(Tmux, Argv, #{width => 0})),
    ?assertEqual({error, #{code => invalid_program_options, path => [height]}},
        tmux_program:start(Tmux, Argv, #{height => 0})),
    ?assertEqual({error, #{code => invalid_program_options, path => [history_lines]}},
        tmux_program:start(Tmux, Argv, #{history_lines => -1})),
    ?assertEqual({error, #{code => invalid_program_options, path => [width, height, history_lines]}},
        tmux_program:start(Tmux, Argv, #{width => 65535, height => 65535})),
    ?assertEqual({error, #{code => invalid_program_options, path => [max_bytes]}},
        tmux_program:start(Tmux, Argv, #{max_bytes => 262145})),
    ?assertEqual({error, #{code => invalid_program_options, path => [deadline_ms]}},
        tmux_program:start(Tmux, Argv, #{deadline_ms => 600001})),
    ?assertEqual({error, #{code => invalid_program_directory, path => [cwd]}},
        tmux_program:start(Tmux, Argv, #{cwd => <<"relative">>})),
    ?assertEqual({error, #{code => invalid_environment, path => [env]}},
        tmux_program:start(Tmux, Argv, #{env => #{<<"BAD=KEY">> => <<"v">>}})).
