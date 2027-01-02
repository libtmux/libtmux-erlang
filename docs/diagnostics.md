# Observe transport, operations and captures

## Read a version refusal

When `tmux_server:open/1` returns `unsupported_tmux_version`, check `component`
for `client` or `daemon`. `found` gives the observed release, `required` gives
the floor, and `hint` tells you which executable or socket to change.

A feature can require a later release. For example, a JSON layout requires
tmux 3.8. A version-based `unsupported_capability` error names the feature
in `capability` and gives its `found`, `required` and `hint` fields. See
[support and feature discovery](compatibility.md#check-a-feature-before-use).

## Read a pane-exit error

- For `remain_on_exit_required`, set `remain-on-exit` to `on` before
  starting a job whose exit you need.
- `target_gone`, `stale_pane` or `stale_server` means the original target
  disappeared or changed. Open a fresh endpoint or capture a fresh pane
  before acting on the replacement. A wait reports a removed or respawned
  pane without waiting for its deadline, also when that happened before the
  call. From tmux 3.8 it cannot tell a replacement that ended before the call
  ([issue 83](https://github.com/libtmux/libtmux-erlang/issues/83)).
- `pane_generation_unavailable` means the wait could not confirm the
  original process and terminal. If the process ended while the wait
  registered, a second call returns its exit.
- `deadline` means the wait reached its bound (including registration), or tmux
  did not register it in time. On tmux 3.5 to 3.7c, caller-initiated
  cancellation or reaching `deadline_ms` while a user's `run-shell` hook prints
  or exits nonzero can end the tmux server (fixed in 3.8). If the original pane
  is still running, the caller can wait again.
- `busy` means that the endpoint had no room for the wait. About 30 waits can
  start together on one endpoint. Call again when others have registered.
- In the source checkout, `exit_status_unavailable` means the bound
  process has exited and tmux still has neither a status nor a signal
  at the deadline.

Unpatched builds before tmux 3.6 that link `libutempter` can delay native
exit reporting. Ubuntu 24.04's `3.4-1ubuntu0.2` timed out in the packaged
check. For jobs that need timely native status, use a daemon with the
[upstream reaping change](https://github.com/tmux/tmux/commit/fa5f3cef3d651b0eb9abfa77fc37ccade81679b5)
from tmux 3.6 or verify that your distribution backported it. Restart
the daemon and reopen the endpoint after changing the executable.
See the [Ubuntu compatibility issue](https://github.com/libtmux/libtmux-erlang/issues/40).

## Read log reports

The core emits structured OTP Logger reports under the `[libtmux]` domain.

- It adds no handler, telemetry dependency or background logging process.
- Your Logger configuration controls delivery and cost.

## Turn reports on

- Enable debug reports with `logger:set_module_level(tmux_log, debug)`.
- Restore the inherited level with `logger:unset_module_level(tmux_log)`, or
  restore the override that `logger:get_module_level/1` returned.
- A handler must also admit debug events. Filter its metadata by the
  `[libtmux]` domain prefix or one child domain.
- These are standard
  [OTP Logger configuration](https://www.erlang.org/doc/apps/kernel/logger_chapter.html#configuration)
  operations. They affect the whole Erlang node.
- The level is checked before a report is built. Completion and credit reports
  use debug. Helper setup failures, incomplete cleanup and owned-daemon
  failures use warning. The application-shutdown cleanup summary uses error.
- `logger:set_module_level(tmux_log, none)` suppresses all of them.
- Reports keep the recorded outcome and cleanup evidence. Emitting them adds
  latency and can use command-deadline or caller-wait budgets.

## Report fields

### `[libtmux, transport]`

- `transport_result` appears once a client result is available. `transport` is
  the client's reference ID. Fields: `result`, `code`, `outcome`, `cleanup`,
  `mode`, `duration_us`, `stdout_bytes`, `stderr_bytes`, `stdin_delivered`.
- Duration starts when the transport owner initializes and includes native
  setup and retirement.
- A successful transport result can hold a nonzero client exit status. The
  endpoint decides the tmux operation's outcome.
- Better cleanup evidence later produces another result report with the same
  reference.
- `transport_credit_held` appears when a channel delivers a chunk and withholds
  more read credit until acknowledged. `stream`, `sequence` and `held_bytes`
  identify the delivery.
- That is a flow-control transition. It does not show a slow subscriber or a
  backlog size inside tmux. One-shot output exhaustion appears as
  `output_limit` in its result report.
- See [control attachments](control.md) for the control surface that exists.

### `[libtmux, stream]`

- `stream_gap` is a debug report with the generation, last delivered
  sequence and reason. The subscriber also receives its terminal gap in
  the mailbox.

### `[libtmux, operation]`

- `operation_result` carries `generation` and `operation` reference IDs.
  `phase`, `stage`, `outcome`, `cleanup`, `result`, `code` and output byte
  counts match `tmux_operation:status/1` and `tmux_operation:await/2`.
- `tracked_duration_us` starts when the endpoint begins tracking the operation.
  It excludes time spent holding an unused admission lease.
- Incomplete cleanup can first give a `responded` report and later a `retired`
  report. Retirement does not turn an unknown remote outcome into success.
- See [jobs and operations](jobs.md).

### `[libtmux, query]`

- `capture_result` covers an admitted snapshot or query capture, including
  rejections after the endpoint context exists. `capture` matches the
  snapshot's metadata ID. `generation` matches the endpoint.
- `duration_us` covers that capture's observation interval and validation.
- Success adds logical `source_calls` and `observed_bytes`. Failure adds `code`
  and, when available, an atom `reason`.
- Invalid options, and failures before the endpoint context exists, return
  their normal errors with no report.
- Each query retry gets its own capture ID.
- The counters leave out the transport's identity-preflight clients.
- Snapshot metadata records the hydration strategy. Batched hydration uses
  three field scans on a nonempty graph. Isolated hydration uses one command per
  text or byte field per physical row. Both keep the six bracketing spine
  scans. See [source plans](querying.md#source-plans).

### `[libtmux, ownership]`

- `owned_server_failure`, `owned_server_cleanup_incomplete` and
  `owned_server_recovery_report_failed` carry an `ownership` reference ID, a
  `code` and an optional atom `reason`.
- Keep the original API error for recovery handles and resource evidence. A
  report gives no authority to stop a server.
- Application shutdown reports `owned_server_shutdown_incomplete` with
  `scope => application`, `code` and `failed_owners`. The summary omits nested
  resource reports. Private recovery files keep that evidence; see
  [daemon ownership](ownership.md).

## Cost and data boundaries

- Reports hold a fixed set of reference IDs, atoms and integer counters.
- They omit executable paths, socket paths, argv, environment values, terminal
  bytes, names, filter criteria and full error maps.
- They are observations, not audit records and not a substitute for returned
  errors. Reference IDs identify lifetimes in this VM and are not persistent
  resource identities.
- Your Logger metadata, filters and handlers stay under your control. Handler
  callbacks run in the emitting process. A custom handler can delay it, and a
  standard handler can switch to synchronous backpressure under load.
- Set handler levels and overload protection for production. Debug on a large
  capture emits a report per transport and operation.

## Local programming errors

- Validation, coverage, cardinality and explicit raising-helper exceptions
  carry native EEP-54 metadata.
- `m:tmux_error` adds explanations to the shell and to
  `erl_error:format_exception/3`: the input path, allowed names or missing
  observations when known.
- Exception reasons and tagged results keep their structured data. Exceptions
  from your callbacks keep their original stack. The library does not relabel
  them as filter failures.
- This formatting does no I/O and is separate from Logger reports.

The [local filter program](querying.md#portable-input) checks a malformed
criterion and formats its native exception.
