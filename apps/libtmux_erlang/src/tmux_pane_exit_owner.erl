-module(tmux_pane_exit_owner).
-moduledoc false.
-behaviour(gen_server).
-export([start/5, check/1, check/2, release/1, remove_hook/1, start_link/6, init/1,
         handle_continue/2, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, format_status/1]).
%% A wait prints nothing. A default reservation would let three waits fill the
%% output capacity of their endpoint and block its other commands.
-define(WAIT_LIMITS, #{max_stdout => 4096, max_stderr => 4096}).
%% Hook registration and removal ignore stdout/stderr; drain them in O(1) memory
%% so printing hooks never hit output_limit and kill the client on tmux 3.5-3.7c.
-define(DISCARD_LIMITS, #{max_stdout => discard, max_stderr => discard}).
-define(LIST_LIMITS, #{max_stdout => 8192, max_stderr => 4096}).
%% Index 0 of a pane-died array that the wait adds to a pane. It does nothing.
-define(ARRAY_MARK, <<"if-shell -F 0 libtmux-exit">>).
%% Interval between checks of the caller while tmux registers the wait.
-define(CALLER_CHECK_MS, 100).

-doc """
Register a wait for the pane's exit and pin its terminal. `Until` ends the wait
and `ReadyBy` its registration, both in native monotonic milliseconds.
""".
-spec start(tmux_server:t(), binary(), integer(), integer(), binary()) ->
    {ok, pid(), tmux_operation:t()} | {error, map()}.
start(Server, Target, Until, ReadyBy, Tty) ->
    Token = make_ref(),
    Child = #{id => Token, start => {?MODULE, start_link,
        [self(), Server, Target, Until, ReadyBy, Tty]}, restart => temporary, shutdown => 1000},
    try supervisor:start_child(tmux_sup, Child) of
        {ok, Pid} ->
            try gen_server:call(Pid, ready, time_left(ReadyBy)) of
                {ok, Operation} -> {ok, Pid, Operation};
                {error, _} = Error -> release(Pid), Error
            catch
                exit:_ ->
                    gen_server:cast(Pid, release),
                    {error, #{code => deadline}}
            end;
        {error, _} -> {error, #{code => pane_wait_unavailable}}
    catch exit:_ -> {error, #{code => pane_wait_unavailable}}
    end.

-spec check(pid()) -> ok | {error, map()}.
check(Pid) -> check(Pid, 900).

-spec check(pid(), pos_integer()) -> ok | {error, map()}.
check(Pid, Timeout) ->
    try gen_server:call(Pid, check, Timeout)
    catch exit:_ -> {error, #{code => pane_terminal_unavailable}}
    end.

-spec release(pid()) -> ok.
release(Pid) ->
    try gen_server:stop(Pid, normal, 900)
    catch
        exit:_ -> ok;
        %% OTP raises this when the process ends just after the limit.
        error:timeout_value -> ok
    end.

-spec start_link(pid(), tmux_server:t(), binary(), integer(), integer(), binary()) ->
    gen_server:start_ret().
start_link(Owner, Server, Target, Until, ReadyBy, Tty) ->
    gen_server:start_link(?MODULE, {Owner, Server, Target, Until, ReadyBy, Tty}, []).

-spec init({pid(), tmux_server:t(), binary(), integer(), integer(), binary()}) ->
    {ok, map(), {continue, prepare}}.
init({Owner, Server, Target, Until, ReadyBy, Tty}) ->
    process_flag(trap_exit, true),
    Suffix = binary:encode_hex(crypto:strong_rand_bytes(8), lowercase),
    Hook = <<"pane-died[", (integer_to_binary(1000000000 + rand:uniform(1000000000)))/binary, "]">>,
    {ok, #{owner_monitor => monitor(process, Owner), server => Server, target => Target,
        until => Until, tty => Tty, hook => Hook, channel => <<"libtmux-exit-", Suffix/binary>>,
        holder => none, pin => none, operation => none, native => false,
        ready_by => ReadyBy, ready => none}, {continue, prepare}}.

-spec handle_continue(prepare, map()) -> {noreply, map()} | {stop, normal, map()}.
handle_continue(prepare, State) ->
    case prepare(State) of
        {caller_down, Next} -> {stop, normal, Next};
        {Result, Next} -> {noreply, Next#{ready => Result}}
    end.

prepare(State) ->
    case wait_command(State) of
        {ok, Wait, Native} -> start_wait(Wait, State#{native => Native});
        {error, _} = Error -> {Error, State}
    end.

wait_command(#{server := Server, target := Target, channel := Channel}) ->
    maybe
        {ok, Version} ?= tmux_server:version(Server),
        {ok, #{supported := Native}} ?= tmux_capability:decision(Version, pane_exit_event),
        {ok, Wait} ?= case Native of
            true ->
                Filter = <<"#{==:#{pane},", Target/binary, "}">>,
                tmux_command:raw(<<"wait-for">>,
                    [<<"-E">>, <<"-F">>, Filter, <<"pane-died">>]);
            false -> tmux_command:wait_for(Channel, wait)
        end,
        {ok, Wait, Native}
    end.

start_wait(Wait, #{server := Server, until := Until} = State) ->
    case tmux_operation:start_before(Server, Wait, ?WAIT_LIMITS, Until) of
        {ok, Operation} ->
            Next = State#{operation => Operation},
            case pin_terminal(Next) of
                {ok, Pinned} -> {signal_on_exit(Pinned), Pinned};
                {error, Error, Failed} ->
                    {{error, #{code => pane_generation_unavailable, cause => Error}}, Failed}
            end;
        {error, _} = Error -> {Error, State}
    end.

pin_terminal(#{tty := Tty, ready_by := ReadyBy} = State) ->
    Helper = unicode:characters_to_binary(filename:absname(filename:join(
        code:priv_dir(libtmux_erlang), "tmux_owned_io"))),
    Startup = max(1, time_left(ReadyBy)),
    case tmux_transport:start_channel(Helper, [<<"--hold-program-tty">>, Tty],
            #{startup_timeout_ms => Startup}) of
        {ok, Holder} ->
            Next = State#{holder => Holder},
            receive
                {tmux_transport, Holder, {data, stdout, Sequence, <<"R">>}} ->
                    maybe
                        ok ?= tmux_transport:ack(Holder, stdout, Sequence),
                        {ok, #{child_pid := Pid}} ?= tmux_transport:status(Holder),
                        {ok, Identity} ?= tmux_identity:observe(Pid),
                        {ok, Next#{pin => {Pid, Identity}}}
                    else
                        {error, Detail} -> {error, Detail, Next}
                    end;
                {tmux_transport, Holder, _} ->
                    {error, #{code => pane_terminal_unavailable}, Next}
            after time_left(ReadyBy) -> {error, #{code => pane_terminal_unavailable}, Next}
            end;
        {error, Detail} -> {error, Detail, State}
    end.

signal_on_exit(#{native := true, operation := Operation, ready_by := ReadyBy} = State) ->
    maybe
        {ok, _} ?= await_step(fun(Time) -> tmux_operation:await_started(Operation, Time) end, State),
        case tmux_operation:client_pid(Operation, time_left(ReadyBy)) of
            {ok, Pid} ->
                Client = <<"client-", (integer_to_binary(Pid))/binary>>,
                native_registered(Client, State);
            {error, _} -> completed_wait(Operation, ReadyBy)
        end
    end;
%% Register and check together so a published exit cannot fall between them.
signal_on_exit(#{server := Server, target := Target, channel := Channel,
                 hook := Hook, operation := Operation} = State) ->
    Signal = <<"wait-for -S ", Channel/binary>>,
    Ready = <<"#{&&:#{==:#{pane_id},", Target/binary, "},"
              "#{&&:#{pane_dead},"
              "#{||:#{!=:#{pane_dead_status},},#{!=:#{pane_dead_signal},}}}}">>,
    maybe
        {ok, Set} ?= tmux_command:raw(<<"set-hook">>,
            [<<"-p">>, <<"-t">>, Target, <<"--">>, Hook, Signal]),
        {ok, Check} ?= tmux_command:raw(<<"if-shell">>,
            [<<"-F">>, <<"-t">>, Target, <<"--">>, Ready, Signal]),
        {ok, Mark} ?= mark_array(Server, Target),
        {ok, _} ?= register_hook(Server, Mark, [Set, Check], State),
        {ok, Operation}
    end.

%% A failing after-set-option hook of the user fails the client, although tmux
%% has set the mark. Register again without it.
%% Use start_before + await_step so slow hooks stay alive up to ReadyBy without
%% killing the client on tmux 3.5-3.7c, while a dead caller still retires it.
register_hook(Server, Mark, Hook, #{ready_by := ReadyBy} = State) ->
    maybe
        {ok, Sequence} ?= tmux_command:sequence(Mark ++ Hook),
        {ok, Op} ?= tmux_operation:start_before(Server, Sequence, ?DISCARD_LIMITS, ReadyBy),
        case await_step(fun(Time) -> tmux_operation:await(Op, Time) end, State) of
            {error, #{code := command_error}} when Mark =/= [] ->
                register_hook(Server, [], Hook, State);
            caller_down ->
                _ = tmux_operation:cancel(Op),
                _ = tmux_operation:await(Op, 900),
                caller_down;
            Result -> Result
        end
    end.

%% A pane-died array on the pane hides the array of its window and the global
%% one, also when it is empty. tmux sets the mark only on a pane without one.
mark_array(Server, Target) ->
    maybe
        {ok, Version} ?= tmux_server:version(Server),
        %% Before 3.5 tmux prints nothing for a whole array.
        true ?= tmux_version:at_least(Version, {3, 5}),
        {ok, Mark} ?= tmux_command:raw(<<"set-option">>,
            [<<"-p">>, <<"-o">>, <<"-q">>, <<"-t">>, Target, <<"--">>, <<"pane-died">>, ?ARRAY_MARK]),
        {ok, [Mark]}
    else
        false -> {ok, []};
        {error, _} = Error -> Error
    end.

%% Remove the array with the last entry besides the mark, in one tmux command,
%% so that a hook added meanwhile stays. Run in a detached process with a daemon
%% PID guard and stop waiting after 900 ms without killing the tmux client: on
%% tmux 3.5-3.7c killing a set-hook client while a printing after-set-hook runs
%% ends the user's server.
-doc false.
-spec remove_hook(map()) -> ok | {error, map()}.
remove_hook(#{server := Server, target := Target, hook := Hook}) ->
    OnlyMark = <<"#{==:#{pane-died},", ?ARRAY_MARK/binary, "}">>,
    Unset = fun(Name) ->
        tmux_command:raw(<<"set-hook">>, [<<"-p">>, <<"-u">>, <<"-t">>, Target, <<"--">>, Name])
    end,
    maybe
        {ok, Executable, Socket, Pid, Identity} ?= tmux_server:detached_target(Server),
        {ok, Entry} ?= Unset(Hook),
        {ok, Array} ?= Unset(<<"pane-died">>),
        {ok, Action} ?= tmux_command:to_config(Array),
        {ok, Remove} ?= tmux_command:raw(<<"if-shell">>,
            [<<"-F">>, <<"-t">>, Target, <<"--">>, OnlyMark, Action]),
        {ok, Body} ?= tmux_command:to_config([Entry, Remove]),
        SameDaemon = <<"#{==:#{pid},", (integer_to_binary(Pid))/binary, "}">>,
        {ok, Guarded} ?= tmux_command:raw(<<"if-shell">>,
            [<<"-F">>, <<"--">>, SameDaemon, Body]),
        Args = [<<"-u">>, <<"-N">>, <<"-S">>, Socket | tmux_command:argv(Guarded)],
        Self = self(),
        Ref = make_ref(),
        spawn(fun() ->
            Result = case tmux_identity:check(Identity, Pid) of
                ok -> tmux_transport:run(Executable, Args,
                    #{timeout_ms => 600000, max_stdout => discard, max_stderr => discard});
                Error -> Error
            end,
            Self ! {Ref, Result}
        end),
        receive
            {Ref, _} -> ok
        after 900 -> ok
        end
    end.

%% The native listing proves this exact client registered, rather than merely exec'd.
native_registered(Client, #{server := Server, operation := Operation, ready_by := ReadyBy} = State) ->
    maybe
        {ok, List} ?= tmux_command:raw(<<"wait-for">>, [<<"-E">>, <<"-l">>, <<"pane-died">>]),
        {ok, Listing} ?= tmux_operation:start_before(Server, List, ?LIST_LIMITS, ReadyBy),
        {ok, #{stdout := Output}} ?= await_step(
            fun(Time) -> tmux_operation:await(Listing, Time) end, State),
        case lists:member(Client, binary:split(Output, <<"\n">>, [global])) of
            true -> {ok, Operation};
            false ->
                case completed_wait(Operation, ReadyBy) of
                    {error, #{code := await_timeout}} -> native_registered(Client, State);
                    Result -> Result
                end
        end
    end.

%% The owner handles no message while it registers the wait, so look for the end
%% of its caller between short waits.
await_step(Await, #{ready_by := ReadyBy, owner_monitor := Monitor} = State) ->
    case Await(min(?CALLER_CHECK_MS, time_left(ReadyBy))) of
        {error, #{code := await_timeout}} ->
            receive
                {'DOWN', Monitor, process, _, _} -> caller_down
            after 0 ->
                case time_left(ReadyBy) of
                    0 -> {error, #{code => deadline}};
                    _ -> await_step(Await, State)
                end
            end;
        Result -> Result
    end.

completed_wait(Operation, ReadyBy) ->
    case tmux_operation:status(Operation) of
        {ok, #{outcome := pending}} -> {error, #{code => await_timeout}};
        {ok, #{outcome := success, cleanup := complete}} -> {ok, Operation};
        {ok, _} ->
            case tmux_operation:await(Operation, time_left(ReadyBy)) of
                {ok, _} -> {ok, Operation};
                {error, _} = Error -> Error
            end;
        {error, _} = Error -> Error
    end.

-spec handle_call(term(), gen_server:from(), map()) -> {reply, term(), map()}.
handle_call(ready, _, #{ready := Ready} = State) -> {reply, Ready, State};
handle_call(check, _, #{pin := {Pid, Identity}} = State) ->
    Result = case tmux_identity:check(Identity, Pid) of
        ok -> ok;
        _ -> {error, #{code => pane_terminal_unavailable}}
    end,
    {reply, Result, State};
handle_call(_, _, State) -> {reply, {error, #{code => invalid_pane_wait}}, State}.

-spec handle_cast(term(), map()) -> {noreply, map()} | {stop, normal, map()}.
handle_cast(release, State) -> {stop, normal, State};
handle_cast(_, State) -> {noreply, State}.

-spec handle_info(term(), map()) -> {noreply, map()} | {stop, normal, map()}.
handle_info({'DOWN', Monitor, process, _, _}, #{owner_monitor := Monitor} = State) ->
    {stop, normal, State};
handle_info(_, State) -> {noreply, State}.

-spec terminate(term(), map()) -> ok.
terminate(_, #{operation := Operation, holder := Holder, native := Native} = State) ->
    case Native of
        true -> ok;
        false -> _ = remove_hook(State), ok
    end,
    case Operation of
        none -> ok;
        _ ->
            _ = tmux_operation:cancel(Operation),
            _ = tmux_operation:await(Operation, 900),
            ok
    end,
    case Holder of none -> ok; _ -> _ = tmux_transport:close(Holder), ok end.

-spec format_status(map()) -> map().
format_status(Status) ->
    maps:map(fun
        (state, _) -> redacted;
        (message, _) -> redacted;
        (reason, _) -> redacted;
        (_, Value) -> Value
    end, maps:remove(log, Status)).

time_left(Until) -> max(0, Until - erlang:monotonic_time(millisecond)).
