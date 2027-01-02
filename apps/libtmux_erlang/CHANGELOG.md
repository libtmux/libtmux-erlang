# Changelog

## Unreleased

- Submit ID reads, session renames and window or pane resizes with
  `tmux_control:submit/3` on an owned attachment. Await ordered replies
  or cancel the group. An interrupted group keeps confirmed replies and can
  leave the remaining outcome unknown.
- Read live pane output and native notifications on borrowed sessions with
  `tmux_stream:subscribe/3`. It uses a dedicated client and skips the session
  environment update.
- Open borrowed endpoints without firing discovery after-hooks. Native command
  aliases keep their tmux behavior; discovery requires native `list-commands`.
- Explicitly destroy a borrowed daemon with `tmux_server:kill/1`. Process
  preflight and a native daemon PID guard refuse observed replacements. Stop
  owned daemons with their ownership token instead.
- Wait for screen text on live borrowed panes with `tmux_pane:wait_for_text/3`
  or `tmux_pane_text:start/3`. Replacement and respawn end the observation.
- Wait for pane exit with `tmux_pane:wait_exit/2`. tmux 3.8 uses a filtered
  native event. Older supported daemons use a private hook. The owner
  retires the wait client on caller death and rejects observed replacements.
- Return `exit_status_unavailable` at the deadline when the bound process
  has exited and tmux has published neither a status nor a signal. Return
  `pane_generation_unavailable` if registration cannot pin the terminal
  and confirm the live process.
- Report unrecognized tmux client versions as `invalid_tmux_version` when
  starting a managed program. The error includes the required release and
  confirmed probe cleanup.
- Replace the feature `program_history` with `program_owned` in calls to
  `tmux_capability:describe/1`, `decision/2` and `require/2`. A refusal from
  `tmux_program:run/3` or `start/3` names `capability => program_owned`, and
  `tmux_capability:manifest/0` publishes the ID `program-owned` in place of
  `program-history`. The requirement stays tmux 3.8.
- Check literal program arguments with the feature `program_argv` and replace
  `pane_exit_events` with `pane_exit_event` (manifest ID `pane-exit-event` in
  place of `pane-exit-events`). The manifest publishes `program-argv` and
  `pane-exit-event` and carries an empty `workarounds` list.
- Describe the error that `tmux_capability:require/2` returns with the type
  `tmux_capability:refusal/0`. Each refusing manifest entry names
  `t:tmux_capability:refusal/0` as its `error` in place of the atom
  `unsupported_capability`. The returned map is unchanged.
- Give each setup step of `tmux_program:run/3` and `start/3` the time
  `deadline_ms` has left. The tmux version check, the server start, the
  terminal hold and the registration of the exit wait had 900 ms each, so a
  slow host failed runs that fit their deadline.
- Return `stale_pane` from `tmux_pane:wait_exit/2` when the pane was respawned
  before the call. It waited for the replacement and returned that exit. To
  wait for the replacement, capture a fresh pane with `tmux_pane:get/2`. tmux
  from 3.8 does not show that a replacement which ended before the call is
  another program
  ([issue 83](https://github.com/libtmux/libtmux-erlang/issues/83)).
- Give `tmux_pane:wait_exit/2` registration the caller's full `deadline_ms` on
  both tmux 3.8+ and earlier releases, replacing the earlier 900 ms and
  5-second caps.
- Drain stdout and stderr in O(1) memory on internal hook registration and
  detached hook removal commands so printing hooks over 4 KiB never hit
  `output_limit` or kill the client on tmux 3.5 to 3.7c. Caller-initiated
  cancellation or reaching `deadline_ms` beside a hook that prints or exits
  nonzero remains a tmux limitation fixed in 3.8.
- Keep a `pane-died` hook of the window or the global table working after a
  `tmux_pane:wait_exit/2` on tmux 3.5 to 3.7c. The wait left an empty array on
  the pane, which hides them. It still does on tmux 3.3a and 3.4
  ([issue 81](https://github.com/libtmux/libtmux-erlang/issues/81)).
- Count `deadline_ms` of `tmux_pane:wait_exit/2` from its first read of the
  pane. It started after that read. The reads of a call share 2,500 ms after
  the deadline, in place of 2,500 ms each.
- Run more than three `tmux_pane:wait_exit/2` calls on one endpoint at a time.
  Three used its output capacity, so a fourth wait and other commands got
  `deadline`. About 30 can start together; with more, some return `busy`.
- Raise the default `max_bytes` of `tmux_program` from 65,536 to 131,072, which
  holds a full default terminal of one-byte characters. A screen between the
  two sizes is now returned where it was `output_limit`. Pass
  `max_bytes => 65536` to keep the earlier limit.
- Return the exit status or signal of a program that ends while tmux still has
  output to read. From tmux 3.7 tmux keeps such a pane alive until its terminal
  closes, and `tmux_program:run/3` and `tmux_pane:wait_exit/2` hold that
  terminal. Both used their whole deadline, then returned `deadline` or
  `exit_status_unavailable`. The pane that `wait_exit/2` returns can now have
  `dead => false`. Both still wait until tmux has written the output to a pipe
  that is set on the pane, within the deadline.
- Tell from `screen_settled` in the result of `tmux_program:run/3` and `await/2`
  whether output was still arriving at the last read of the screen. It is
  `false` when a child of the program writes without a pause while the terminal
  stays open. The run then returns about a second after it first read the
  screen.
- Report a pane that is removed or respawned while `tmux_program:run/3` or
  `tmux_pane:wait_exit/2` waits, in place of waiting for the deadline first. A
  run whose pane is removed returns `target_gone`; it returned `deadline`.
- Give each read of the pane the time the deadline of `tmux_program:run/3` or
  `tmux_pane:wait_exit/2` has left. Each had 2,500 ms, so a slow host could
  fail a run in its setup or lose an exit that tmux had recorded.
- Run programs on a tmux release that the option catalogue does not list.
  `tmux_program:run/3` returned `unsupported_option_catalogue` there, as on
  tmux 3.8a and 3.8b.
- Look up the options, hooks and commands of tmux 3.8a and 3.8b.
- Read most replies of a program's run once more when tmux cuts them short. tmux
  from 3.7 does so when a format takes over 100 ms, and the run failed with
  `program_generation_changed` or another error. The program guide lists what
  can still fail.
- Keep an endpoint open when tmux cuts the reply to the identity check before a
  command short. The check is repeated once. One such reply ended the endpoint,
  and its later calls returned `stale_reference`.
- Close an endpoint that holds 64 operations and 64 finished results.
  `tmux_server:close/1` returned `server_expired`, and the endpoint process
  crashed.
- Return `deadline` for an operation whose tmux client reaches the deadline
  before the endpoint does. The code could be `timeout`.
- Finish the cleanup of a private server whose start ends early. tmux can leave
  its start lock or an unused socket behind; cleanup stayed incomplete, no retry
  could finish it, and a `tmux_program` run kept its slot. Both files are now
  removed. A socket that another process serves is kept.
- Return `program_generation_changed` when another client empties a program's
  pane with `respawn-pane -k -E` on tmux 3.8. The run returned `{ok, _}` with
  the text that the other client had put there as the program's screen.
- Check `#{pane_id}` in `tmux_program`'s missing-report guard and the pre-3.8
  hook readiness check, and map a missing pane during capture to `target_gone`.
- Return `path` on `invalid_program_launch` and `invalid_program_options`,
  export `tmux_program:error_code/0` and `error_detail/0`, tighten
  `tmux_capability:require/2`'s spec, and document the `terminal_bytes` capture
  format, error codes and WSL test scope.

## 0.0.3 - 2026-11-22

- Use `tmux_stream:subscribe/3` to read pane bytes and native notifications
  from an owned session. Acknowledge each event and request more credit
  as needed.

## 0.0.2

- Run literal argv in a private tmux 3.8 terminal with `tmux_program:run/3`.
  Collect the application's exit, bounded screen and cleanup receipt. Use
  `tmux_program:start/3` to send input or stop an interactive run.
- Set absolute window width and height with `tmux_window:resize/2`.
- Use `tmux_pane:wait_exit/2` to read a pane's exit status or signal after tmux
  publishes it. Set `remain-on-exit` to retain the pane.
- Wait for literal screen text on an owned live pane with
  `tmux_pane:wait_for_text/3`. Use `tmux_pane_text:start/3` to observe the pane
  before sending input.
- Use `tmux_capability:decision/2` to see the release a feature requires and
  how it behaves on older daemons. Version checks order development builds,
  numbered release candidates, stable releases and letter patches.
- Errors for unsupported releases name the tmux client or daemon, the found
  and required releases, and what to change. Feature refusals give the same
  release details for operations such as JSON layouts and sanitized paste.

## 0.0.1 - 2026-11-13

- Publish the initial core application on Hex with its helper source,
  native records, captured graphs, filters and explicit tmux operations.

- Add bounded one-shot command sequences and ordered scalar option batches,
  with native ID envelopes, strict byte framing and explicit interval semantics.

- Include helper source provenance alongside its binary and license for
  standalone archives; helper protocol and source stay unchanged.

- Expose a versioned fingerprint of captured Linux process identity for
  persistent comparison across endpoint handles, without an I/O or liveness
  claim.

- Batch snapshot text and byte fields in one scan per entity, with strict
  byte framing, identity checks and unchanged capture bracketing. Capture and
  fetch options accept `hydration => isolated` for larger entity output under
  the existing per-command limit. Plans and metadata expose the strategy.

- Correct the minimum tmux version to 3.3a. Support includes all releases
  through 3.8; CI tests the two endpoints. Option, hook and native command
  metadata cover intermediate releases with their exact source provenance.

- Local library exceptions include native EEP-54 explanations for validation,
  missing observations and cardinality errors. Reasons and callback stacks
  retain their existing contracts.

- Emit bounded OTP Logger reports for client results, operation outcomes,
  capture rejection, held read credit and owned-daemon failures. Reports omit
  command payloads, terminal output and resource paths.

- Scoped server lifetimes preserve callback and cleanup outcomes together,
  including recovery handles after incomplete cleanup. Nested resource scopes
  preserve failures in examples without masking the original diagnostic.

- Entity constructors expose generated input-map types and structured
  validation errors. Installed consumer checks verify useful Dialyzer
  diagnostics for invalid fields and missing required identities.

- Source packages include the C helper's source, build rules and provenance.
  Installation compiles the helper; prebuilt executables are excluded.

- Model version 2 binds action targets to their captured identity. Editing
  row identity or provenance fails action validation; valid-shaped binding
  mismatches return `observation_mismatch`. Bind a fresh observation to retarget. Discard retained version-1 rows and
  snapshots and restart consumers when upgrading. No hot-upgrade conversion
  is provided.
