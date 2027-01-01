# Run a program in a private terminal

Use `tmux_program` to own the application, terminal and tmux server together.
Managed programs require tmux 3.8's history counters. Use
`tmux_capability:describe(program_owned)` to inspect the minimum and
`tmux_capability:decision/2` with a known daemon version.

## Run to completion

Pass the absolute path to tmux as `Executable`. The first entry in `Argv`
is the absolute application path. tmux receives the remaining binary arguments
literally, including empty arguments and the text below.

<!-- example: examples/program_demo.erl#run -->

```erlang
Text = <<"build; #{pane_id}">>,
Argv = [<<"/usr/bin/printf">>, <<"%s\n">>, Text],
Result = tmux_program:run(Executable, Argv, #{height => 4}),
```

The rendered screen starts with `build; #{pane_id}`. The result records
`{status, 0}` and confirmed cleanup. A nonzero exit can also have a complete
capture. A signal is returned as `{signal, Signal}`. This program exits right
after writing, so [the end of its output can be missing](#capture-and-cleanup).

From the checkout, compile the core and run [the example](../examples/program_demo.erl).

```console
$ rebar3 compile
```

```console
$ escript scripts/check/run_examples.escript program
```

On tmux 3.8 the example checks the literal line, the interactive reply
`heard build` and cleanup after stop. On earlier supported releases it checks
`unsupported_capability` with the found and required versions.

## Send input and stop

`tmux_program:start/3` returns a handle while the program starts. Wait for
the launch gate before sending input. The example's line reader uses
`/bin/sh -c` explicitly and reads one line in the terminal's default mode.

<!-- example: examples/program_demo.erl#input -->

```erlang
{ok, #{state := released}} = tmux_program:await_started(Program, 900),
{ok, #{bytes := 6}} = tmux_program:send_text(Program, <<"build\n">>),
{ok, #{exit := {status, 0}, screen := Screen, cleanup := complete}} =
    tmux_program:await(Program, 900),
```

The launch gate reports release to the terminal. The application controls its
input mode and readiness. The final result verifies the exit and launch
report. One input request can occupy the slot at a time, up to 2,000 bytes.
Treat `input_unconfirmed` as an unknown delivery outcome before retrying.

An await timeout ends that wait. Other waits and the run keep their own
deadlines. To stop a running program, request stop and collect the receipt.

<!-- example: examples/program_demo.erl#stop -->

```erlang
{ok, #{state := released}} = tmux_program:await_started(Program, 900),
{error, #{code := await_timeout}} = tmux_program:await(Program, 0),
{ok, stop_requested} = tmux_program:stop(Program),
{error, #{code := program_stopped, cleanup := complete}} =
    tmux_program:await(Program, 900),
```

Call `tmux_program:release/1` after collection. The example uses an `after`
block to request stop, collect and release if work fails. Exiting the
starting Erlang process requests stop as well.

## Capture and cleanup

The capture contains terminal cells and retained scrollback. Standard output
and standard error share the PTY. Wrapping, erasure and overwrites affect
what the terminal retains. `history.collected` counts history lines tmux
discarded. `pending_bytes` counts bytes left in incomplete escape sequences.

The history counters are a lower bound for the rows a screen lacks. tmux
counts no rows with `history_lines => 0` or on the alternate screen, so 0 does
not mean that every row is there. An erased history raises
`history.generation` and leaves `history.collected` as it was.

The screen is what tmux has read from the program's terminal. When a program
exits right after writing, the end of its output can be missing, while the
exit status or signal is exact. tmux
[marks the pane exited when it collects the program](https://github.com/tmux/tmux/blob/3.8/server.c#L489-L515)
and [closes the terminal unless it then sees bytes pending there](https://github.com/tmux/tmux/blob/3.8/window.c#L494-L516).
Keep a program running until its last output is on the screen when a caller
reads that output.

When tmux does see pending bytes, it keeps the pane alive to read them, until
the terminal closes. This library holds the terminal open until cleanup, so
that no other pane can take its name. The run returns the exit that
[tmux has recorded](https://github.com/tmux/tmux/blob/3.8/server.c#L498-L503)
for the program, and reads the screen until two reads in a row find no new
output. A child that the program leaves behind can write without a pause while
the terminal stays open. The run then returns the last screen it read within a
second, with `screen_settled` set to `false`. That screen lacks what came later.

A program can set a pipe on its own pane with `tmux pipe-pane`. The run then
waits until
[tmux has written the output to the pipe](https://github.com/tmux/tmux/blob/3.8/window.c#L494-L516),
or until two seconds before its deadline. Cleanup also stops the pipe's command,
so a slow one loses what it has not read by then.

`target_gone` means the program's pane was removed. The run reports it
without waiting for its deadline. `program_generation_changed` means that
another client respawned or emptied the pane. A pane that is emptied just after
the program's exit can give `exit_not_observed`. The run returns no text from
such a pane.

tmux from 3.7
[cuts a reply short](https://github.com/tmux/tmux/blob/3.8/format.c#L4748-L4764)
when a format takes it more than 100 ms. The run reads most replies once more:
the server's identity before each command, the new pane, the pane's state, the
answer to an action and the screen. It fails, although the pane is unchanged,
when

- a reply that it does not read again is cut: the first one from its server
  (`startup_binding_changed`) or one with the pane's fields (`target_gone`,
  `invalid_value`, `invalid_scalar_observation` or `invalid_observation`). See
  [issue 82](https://github.com/libtmux/libtmux-erlang/issues/82).
- the second reply is cut too: `invalid_server_identity`,
  `invalid_tmux_version`, `program_generation_changed`,
  `program_launch_unverified`, `invalid_program_capture`, `invalid_pane_state`
  or `pane_generation_unavailable`.

The run's server reads no tmux configuration, so your hooks and options do not
apply to it. A hook that the program or another client sets on that server can
fail the run or add text to its screen.

The program inherits the environment of the Erlang node. `env` adds to it or
replaces variables, except for those that tmux supplies: `PATH`, `SHELL`,
`PWD`, `TERM`, `TERM_PROGRAM`, `TERM_PROGRAM_VERSION`, `COLORTERM`, `TMUX` and
`TMUX_PANE`. The program gets the node's `PATH`. To set another one, start the
program with `/usr/bin/env`, for example
`[<<"/usr/bin/env">>, <<"PATH=/opt/tools/bin:/usr/bin">>, <<"tool">>]`.

| Option | Default |
| --- | --- |
| `cwd` | Current working directory |
| `env` | No overrides |
| `width` and `height` | 80 columns and 24 rows |
| `history_lines` | 1,000 lines |
| `max_bytes` | 131,072 rendered bytes |
| `deadline_ms` | 30,000 ms for setup, execution and capture |

Limit `width * (height + history_lines)` to 1,048,576 cells. Pending
bytes have a separate limit of up to 4,096 bytes, also capped
by `max_bytes`. An `output_limit` result carries the verified exit, byte
limit and history, and no screen. Its `stream` is `stdout` for rendered
capture or `pending` for incomplete terminal input.

The default `max_bytes` holds a full default terminal of one-byte characters:
1,000 history lines and 24 rows of 80 columns are 82,944 bytes with their
line ends. Characters of several bytes can need more. Raise `max_bytes`, up
to 262,144, or lower `history_lines`.

The tmux version check, the server start, the program's terminal hold, the
registration of the exit wait and the reads of the pane each use the time
`deadline_ms` has left, so a slow tmux uses more of the deadline and the run
still completes.

Eight slots per Erlang node cover active runs, completed results and native
cleanup awaiting confirmation. Completed results expire after 60 seconds.
Free a result sooner with `release/1`.

On `program_cleanup_incomplete`, read `primary` and `causes`. When
`resources.ownership` is present, pass it to `tmux_server:stop_owned/1` to
retry daemon retirement. A slot remains reserved until cleanup is confirmed.

Cleanup stops the run's private tmux server and every process that descends from
it. That includes a pane that another client replaced or added on that server,
and a tmux server that the program starts. tmux servers that the run did not
start keep running.

Cleanup covers a finite tree of owned processes. If the helper receives
`SIGKILL` or the program keeps forking during teardown, cleanup can remain
incomplete. If the Erlang node is killed during a run, the helper still ends
those processes, but the run's socket directory stays in `/tmp`. See
[daemon ownership](ownership.md) and the
[helper protocol](../apps/libtmux_erlang/c_src/README.md).

Each program runs with the caller's OS permissions. Manage its files and work
delegated to external services through their own lifecycles.

For a job in an existing pane, see [wait for a terminal job](jobs.md).
