-module(program_demo).
-moduledoc "Run a literal command, send input and stop a private PTY program.".
-export([run/1]).

-spec run(binary()) -> map().
run(TmuxPath) ->
    % docs:begin failure
    {error, #{code := invalid_program_options, path := [width]}} =
        tmux_program:run(TmuxPath, [<<"/usr/bin/true">>], #{width => 0}),
    % docs:end failure
    % docs:begin run
    Text = <<"build; #{pane_id}">>,
    Argv = [<<"/usr/bin/printf">>, <<"%s\n">>, Text],
    Result = tmux_program:run(TmuxPath, Argv, #{height => 4}),
    % docs:end run
    case Result of
        {ok, #{exit := {status, 0}, screen := Screen, cleanup := complete}} ->
            [Text | _] = binary:split(Screen, <<"\n">>),
            #{literal => Text, interactive => interactive(TmuxPath),
              stopped => stop_program(TmuxPath)};
        {error, #{code := unsupported_capability, capability := program_owned,
                  found := Found, required := Required}} ->
            #{found => Found, required => Required}
    end.

interactive(TmuxPath) ->
    Code = <<"IFS= read -r line; printf 'heard %s\\n' \"$line\"">>,
    Argv = [<<"/bin/sh">>, <<"-c">>, Code],
    with_program(TmuxPath, Argv, fun(Program) ->
        % docs:begin input
        {ok, #{state := released}} = tmux_program:await_started(Program, 5000),
        {ok, #{bytes := 6}} = tmux_program:send_text(Program, <<"build\n">>),
        {ok, #{exit := {status, 0}, screen := Screen, cleanup := complete}} =
            tmux_program:await(Program, 5000),
        % docs:end input
        Line = <<"heard build">>,
        true = lists:member(Line, binary:split(Screen, <<"\n">>, [global])),
        Line
    end).

stop_program(TmuxPath) ->
    with_program(TmuxPath, [<<"/bin/cat">>], fun(Program) ->
        % docs:begin stop
        {ok, #{state := released}} = tmux_program:await_started(Program, 5000),
        {error, #{code := await_timeout}} = tmux_program:await(Program, 0),
        {ok, stop_requested} = tmux_program:stop(Program),
        {error, #{code := program_stopped, cleanup := complete}} =
            tmux_program:await(Program, 5000),
        % docs:end stop
        complete
    end).

with_program(TmuxPath, Argv, Function) ->
    {ok, Program} = tmux_program:start(TmuxPath, Argv, #{}),
    try Function(Program)
    after
        {ok, _} = tmux_program:stop(Program),
        _ = tmux_program:await(Program, infinity),
        ok = tmux_program:release(Program)
    end.
