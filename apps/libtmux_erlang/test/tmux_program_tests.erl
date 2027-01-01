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
