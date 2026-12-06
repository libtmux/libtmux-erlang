# CI source builds

The workflow uses the latest stable OTP release, pinned with Rebar3 in
.tool-versions. Four Ubuntu 24.04 cells cross tmux 3.3a and 3.8 with x86_64 and
arm64. These are the oldest supported and newest stable tmux releases.
Support includes the releases between them. Each cell runs the current
core checks and clean source-package installation; remaining suite features
retain their implementation gates.

The workflow installs tmux with
[libtmux/setup-tmux](https://github.com/libtmux/setup-tmux) (`v0.1.0`) and
installs packages with the shared
[apt-get action](https://github.com/libtmux/.github/blob/30f81842b1e639ea4e25f93f1f2543504178e228/actions/apt-get/README.md).
The `native` matrix sets `compile: true` on `setup-tmux` because
`tmux_pane_exit_SUITE` uses `LD_PRELOAD` (incompatible with static musl
prebuilt binaries) and raw non-UTF-8 byte tests require glibc behavior;
`setup-tmux` caches validated source builds per OS ABI. Both actions are
pinned to a full commit.

The [setup-beam documentation](https://github.com/erlef/setup-beam/blob/54075bcc5e249e4758d363f27d099f55d843f124/README.md)
recommends exact versions with strict matching. Actions are pinned to complete
commit IDs, checkout credentials are not persisted, and the workflow token
has contents read permission. Failed matrix cells retain their logs and
receipts; fail-fast is disabled.

PropEr 1.5.0 and rebar3_proper 0.12.1 are isolated in the property profile.
The core application has no runtime dependency on them. Prepare that profile
outside timed inner/mid checks:

```console
$ rebar3 as property,test get-deps
```

Run the generated properties separately:

```console
$ time escript scripts/check/check.erl properties
```

The runner preserves both output streams, failure status and whole-command
timing in `_build/checks/properties-1.log` and `properties.json`.

EUnit owns the small deterministic checks. Common Test owns real tmux
lifecycle, cleanup, framing and installed-consumer cases, including native
ct_doctest examples. The initial generated properties check portable-filter
round trips, Boolean composition and arbitrary byte operands. Generated
state-machine sequences remain part of the lifecycle qualification work.
