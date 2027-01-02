# Run a program in a private terminal

Use `tmux_program` to own the application, terminal and tmux server together.
Managed programs require tmux 3.8's history counters. Use
`tmux_capability:describe(program_owned)` to inspect the minimum and
`tmux_capability:decision/2` with a known daemon version.

## Run to completion

Pass the absolute path to tmux as `TmuxPath` (for example,
`list_to_binary(os:find_executable("tmux"))`). The first entry in `Argv` is the
absolute application path. tmux receives the remaining binary arguments
literally, including empty arguments, non-ASCII UTF-8 and the text below.

<!-- example: examples/program_demo.erl#run -->

```erlang
Text = <<"build; #{pane_id}">>,
Argv = [<<"/usr/bin/printf">>, <<"%s\n">>, Text],
Result = tmux_program:run(TmuxPath, Argv, #{height => 4}),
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
{ok, #{state := released}} = tmux_program:await_started(Program, 5000),
{ok, #{bytes := 6}} = tmux_program:send_text(Program, <<"build\n">>),
{ok, #{exit := {status, 0}, screen := Screen, cleanup := complete}} =
    tmux_program:await(Program, 5000),
```

The launch gate reports release to the terminal. The application controls its
input mode and readiness. The final result verifies the exit and launch
report. One input request can occupy the slot at a time, up to 2,000 bytes.
Treat `input_unconfirmed` as an unknown delivery outcome before retrying.

An await timeout ends that wait. Other waits and the run keep their own
deadlines. To stop a running program, request stop and collect the receipt.

<!-- example: examples/program_demo.erl#stop -->

```erlang
{ok, #{state := released}} = tmux_program:await_started(Program, 5000),
{error, #{code := await_timeout}} = tmux_program:await(Program, 0),
{ok, stop_requested} = tmux_program:stop(Program),
{error, #{code := program_stopped, cleanup := complete}} =
    tmux_program:await(Program, 5000),
```

Call `tmux_program:release/1` after collection. The example uses an `after`
block to request stop, collect and release if work fails. Exiting the
starting Erlang process requests stop as well.

## Screen format and encoding

`encoding := terminal_bytes` means `screen` holds the raw bytes from
`capture-pane -p -S -` on a private tmux server started with `-u` (UTF-8 mode),
with no re-encoding:

- SGR attributes and colors are dropped (`-e` is not passed).
- Trailing spaces on every line are trimmed (`-N` is not passed).
- Wrapped lines are split at `width` with `\n` (`-J` is not passed).
- CRLF is normalized to `\n`; CR overwrites from column 0; tabs are kept.
- Wide characters wrap whole to the next line when only one column remains;
  combining marks are preserved.
- Invalid UTF-8 bytes are replaced with U+FFFD (`<<239, 191, 189>>`).

`pending_bytes` counts raw bytes left in incomplete escape sequences from
`capture-pane -p -P -C`.
[`cmd-capture-pane.c`](https://github.com/tmux/tmux/blob/3.8/cmd-capture-pane.c#L199-L203)
leaves bytes `>= 0x20` other than `\` literal (including `0x7f` DEL, and
`0x80..0xff` on unsigned-`char` builds such as arm64) and escapes the rest as
`\ooo`. Each literal byte and each octal escape counts as one byte.

Limit enforcement is all-or-nothing. When `byte_size(screen) > max_bytes` or
`pending_bytes > min(max_bytes, 4096)`, the call returns `output_limit` with
`stream => stdout | pending`, `limit`, `exit`, `history`, `pending_bytes` and
no `screen` key. `screen` is intentionally omitted so a UTF-8 code point or
escape sequence is never cut.

## Capture and cleanup

Stdout and stderr share the PTY. Wrapping, erasure and overwrites affect the
retained cells and scrollback. `history` counters are a lower bound on missing
rows: tmux counts none with `history_lines => 0` or on the alternate screen,
and an erased history raises `history.generation` without changing
`history.collected`.

- **Fast exits:** tmux
  [marks the pane exited](https://github.com/tmux/tmux/blob/3.8/server.c#L489-L515)
  and [closes the PTY unless bytes are pending](https://github.com/tmux/tmux/blob/3.8/window.c#L494-L516).
  Trailing output can be missing while the exit status or signal stays exact.
  Keep a program running until its last output renders when the screen matters.
- **Unread output and descendants:** while holding the PTY open, the run
  returns tmux's
  [recorded exit](https://github.com/tmux/tmux/blob/3.8/server.c#L498-L503) and
  re-reads until two reads match. A nonstop child stops settling after about
  1 s and returns the last screen read with `screen_settled => false`.
- **Pane pipes:** if the program sets `tmux pipe-pane`, the run waits until
  [tmux writes to the pipe](https://github.com/tmux/tmux/blob/3.8/window.c#L494-L516)
  or until two seconds before `deadline_ms`. Cleanup stops the pipe command.
- **Removed or replaced panes:** `target_gone` returns before the deadline.
  `program_generation_changed` reports a respawned or emptied pane (no text is
  returned); emptying just after exit can return `exit_not_observed`.
- **Cut replies (tmux 3.7+):** tmux
  [cuts format replies](https://github.com/tmux/tmux/blob/3.8/format.c#L4748-L4764)
  past 100 ms. Most reads retry once; failures stay `startup_binding_changed`
  or pane-field errors ([issue 82](https://github.com/libtmux/libtmux-erlang/issues/82))
  on the first cut, and `invalid_server_identity`, `invalid_tmux_version`,
  `program_generation_changed`, `program_launch_unverified`,
  `invalid_program_capture`, `invalid_pane_state` or
  `pane_generation_unavailable` on the second.
- **Hook isolation:** the private server starts with `-f /dev/null` and no
  user hooks, so another server's `command-error` hook cannot redirect a
  refused start or print a pane ID into it. A hook set inside the private
  server can still fail the run or add text.

The program inherits the environment of the Erlang node. `env` adds to it or
replaces variables, except for those that tmux supplies: `PATH`, `SHELL`,
`PWD`, `TERM`, `TERM_PROGRAM`, `TERM_PROGRAM_VERSION`, `COLORTERM`, `TMUX` and
`TMUX_PANE`. The program gets the node's `PATH`. To set another one or clear
inherited variables, start the program through `/usr/bin/env`, for example
`[<<"/usr/bin/env">>, <<"-i">>, <<"PATH=/opt/tools/bin:/usr/bin">>, <<"tool">>]`.

| Option | Default | Limit |
| --- | --- | --- |
| `cwd` | Current working directory | Absolute existing directory |
| `env` | No overrides | Up to 256 entries, `byte_size(Key) + byte_size(Value) < 32,768` per entry |
| `width` and `height` | 80 columns and 24 rows | `1..65535` each |
| `history_lines` | 1,000 lines | `0..65535` |
| `max_bytes` | 131,072 rendered bytes | `1..262144` |
| `deadline_ms` | 30,000 ms for setup, execution and capture | `1..600000` (10 minutes) |

Limit `width * (height + history_lines)` to 1,048,576 cells. Pending
bytes have a separate limit of up to 4,096 bytes, also capped
by `max_bytes`.

The default `max_bytes` holds a full default terminal of one-byte characters:
1,000 history lines and 24 rows of 80 columns are 82,944 bytes with their
line ends. Characters of several bytes can need more. Raise `max_bytes`, up
to 262,144, or lower `history_lines`.

The version probe, server start, admission, terminal hold, exit-wait
registration and pane reads each share the time `deadline_ms` has left. Control
calls (`send_text/2`, `stop/1`, `release/1`) keep a 900 ms request bound, and
automatic resource cleanup keeps a 950 ms timer beneath the supervisor's
1,000 ms shutdown limit.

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

## Error codes

Option and launch failures return `path` before any OS process starts:

<!-- example: examples/program_demo.erl#failure -->

```erlang
{error, #{code := invalid_program_options, path := [width]}} =
    tmux_program:run(TmuxPath, [<<"/usr/bin/true">>], #{width => 0}),
```

See `t:tmux_program:error_code/0` and `t:tmux_program:error_detail/0`.

| Code | Meaning | Next step |
| --- | --- | --- |
| `invalid_program_launch` | `TmuxPath` or `Argv` is not an absolute binary path (`path` is `[tmux]` or `[argv]`). | Pass absolute binary paths. |
| `invalid_program_options` | Unknown key, non-map options or out-of-range value (`path` is `[]`, `[width, height, history_lines]`, or `[field_name]`). | Fix the option at `path`. |
| `invalid_program_directory` | `cwd` is missing, relative or not a directory (`path` is `[cwd]`). | Pass an existing directory. |
| `invalid_option` | `env` count (`> 256`), non-map `env`, or option encoding rejected by `tmux_args`. | Fix the option at `path`. |
| `invalid_environment` | Non-binary key/value, empty key, `=` or NUL in key, NUL in value, or `byte_size(Key) + byte_size(Value) >= 32768` (`path` is `[env]`). | Fix the `env` entry. |
| `invalid_argument` | NUL byte in `TmuxPath`, or non-binary or NUL-bearing element in `Argv`. | Pass NUL-free binary arguments. |
| `invalid_program` | Bad handle or invalid call arguments. | Pass the handle from `start/3`. |
| `invalid_text` | `send_text/2` received a non-binary value. | Pass a binary. |
| `command_limit` | Input exceeds 2,000 bytes or rendered command exceeds tmux's limit. | Shorten input or argv. |
| `application_unavailable` | `libtmux_erlang` application or helper binary is unavailable. | Start the application and rebuild. |
| `invalid_tmux_version` | `tmux -V` output could not be parsed. | Select a tmux executable whose `-V` output is valid (for example tmux 3.8). |
| `unsupported_capability` | Client or daemon is below 3.8 (`program_owned`), or `/proc` lacks `children` (`proc_children`). | Upgrade tmux or check Linux `/proc`. |
| `program_client_probe_failed` | `tmux -V` exited nonzero or failed to run. | Check `TmuxPath` and permissions. |
| `program_busy` | All eight program slots on this node are in use or awaiting cleanup. | Call `release/1` on completed handles or retry. |
| `program_active` | `release/1` was called while the run is still active. | Stop and `await/2` first. |
| `program_expired` | Result expired after 60 s or controller exited. | Retain results before expiry. |
| `program_not_running` | `send_text/2` ran after the program started stopping or finished. | Wait for `await/2`. |
| `program_input_busy` | Another `send_text/2` currently holds the single input slot. | Wait for the first send to finish. |
| `program_owner_exited` | The Erlang process that called `start/3` exited. | Keep the starter alive until `await/2`. |
| `program_owner_unavailable` | The supervisor could not start a program slot. | Check `libtmux_erlang` application health. |
| `program_worker_failed` | Internal worker process crashed during the run. | Report with the error map. |
| `program_stopped` | `stop/1` stopped the run. | Expected after explicit stop. |
| `too_many_waiters` | 16 processes are already waiting on this handle. | Share one waiter result. |
| `await_timeout` | Caller's `await/2` or `await_started/2` timeout elapsed. | Run stays active; call again or `stop/1`. |
| `admission_expired` | Admission lease expired before dispatch. | Retry with a larger `deadline_ms`. |
| `deadline` | `deadline_ms` elapsed during setup, execution or capture. | Retry or raise `deadline_ms`. |
| `resource_expired` | Internal resource process exited before answering. | Check `cleanup` and retry. |
| `target_gone` | Another client or the program removed the pane. | Expected if the pane was killed. |
| `program_generation_changed` | Another client respawned or emptied the pane, or a reply stayed cut. | Discard the run; never trust mixed output. |
| `program_terminal_unavailable` | Terminal holder helper exited or failed to open the PTY. | Retry; check helper health. |
| `program_launch_failed` | Helper failed before/during `execv` (`stage` and `errno` set). | Fix path, cwd or permissions. |
| `program_launch_unverified` | Capture lacked the helper's diagnostic report. | Retry; check for cut replies or hooks. |
| `program_action_unconfirmed` | Release or input action gave an unexpected reply. | Outcome is unknown; do not blindly retry input. |
| `invalid_program_capture` | Capture header or body did not match the expected framing. | Retry; check for hooks printing to stdout. |
| `output_limit` | Screen or pending bytes exceeded `max_bytes` (or 4,096 pending bytes). | Raise `max_bytes` or lower `history_lines`. |
| `input_unconfirmed` | `send_text/2` timed out or the controller exited during send. | Treat delivery as unknown before retrying. |
| `program_cleanup_incomplete` | Resource retirement timed out or failed (`primary`, `causes`, `resources`). | Pass `resources.ownership` to `tmux_server:stop_owned/1`. |
| `cleanup_timeout` | A cleanup step timed out inside `causes`. | Retry retirement with `resources.ownership`. |

Each program runs with the caller's OS permissions. Manage its files and work
delegated to external services through their own lifecycles.

For a job in an existing pane, see [wait for a terminal job](jobs.md).
