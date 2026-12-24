# Ravine fork of Blood

`amontlabs/blood` is Ravine's fork of [Blood](https://github.com/anomalyco/blood) and tracks upstream releases starting at `v0.0.22`. The default `ravine` branch carries a minimal set of general `pkg/ui` and `pkg/ui/app` fixes with ready-to-submit `pr/<topic>` branches prepared against `anomalyco/blood` `dev`, plus zero Ravine-specific engine hooks (Ravine-specific macOS integrations live outside this fork in Ravine's own repository).

## Branch and release layout

- `ravine` is the default branch of this fork and rebases linearly onto each upstream release tag (current base: `v0.0.22`) without merge commits.
- `production` mirrors `anomalyco/blood` `production` unchanged.
- `dev` mirrors `anomalyco/blood` `dev` unchanged.
- `pr/<topic>` branches start from `anomalyco/blood` `dev` for upstream pull requests once external contributions open.
- Annotated tags named `ravine-v<upstream>-r<N>` (for example, `ravine-v0.0.22-r1`) pin the fork commit consumed by `amontlabs/ravine` via its `PIN` file and `bump.sh` script.

## Change ledger

Every commit carried on `ravine`, or previously carried and now fixed upstream, appears in one of the three tables below. Keep ledger updates in their own commit on `ravine` so code commits cherry-pick cleanly onto `pr/*` branches.

### Fixed upstream, no longer carried

Issues already fixed in upstream `anomalyco/blood` that no longer need fork commits.

| Subsystem | Change | Upstream |
| --- | --- | --- |
| _(none yet)_ | — | — |

### Ready for upstream PR (pending open contributions)

General fixes and enhancements carried on `ravine` with independent, self-contained `pr/<topic>` branches cut from `anomalyco/blood` `dev`. Each commit passes `blood check`, `blood test` (including headless real-Metal `mac_smoke_tests`), `blood lint`, and `sh tools/kaizen-check --strict` with zero ABI changes.

| Subsystem | Change | `ravine` commit | `pr/*` branch | Upstream PR |
| --- | --- | --- | --- | --- |
| `pkg/ui` | Remove `v.reads_viewport = true` from `View.open_list` so virtual lists relayout smoothly inside the OS live-resize loop (`LiveRelayoutPool`) | `d88c86ae` | `pr/list-live-resize` | Pending open PRs |
| `pkg/ui/mac` | Implement `-accessibilityIdentifier` on `UiA11yElement` returning the stable `nodeId` as 16 lowercase hex digits (zero ABI change) | `c35732c5` | `pr/mac-a11y-identifier` | Pending open PRs |
| `pkg/ui/app` | Route `EV_QUIT` with `ui.QUIT_APP` once to `Shell.on_quit` across fanned-out macOS windows without invoking per-window `on_close` | `902e063d` | `pr/runner-quit-app` | Pending open PRs |
| `pkg/ui/app` | Skip the 16 ms multi-window idle cap on non-headless macOS where AppKit's shared event queue wakes any live window | `ea63d39d` | `pr/runner-idle-wait` | Pending open PRs |

### Ravine-specific (not contributed upstream)

Fork governance files kept strictly on `ravine` and excluded from every `pr/*` branch. Zero Ravine-specific code hooks are carried in `pkg/ui`.

| Subsystem | Change | Notes |
| --- | --- | --- |
| `repo` | Fork documentation (`RAVINE.md`, `UPSTREAMING.md`, `README.md` fork notice, `AGENTS.md` fork section) | Fork only; excluded from `pr/*` branches |

## Rebase and release checklist

1. `git fetch upstream --tags` and fast-forward `production` and `dev` to `upstream/production` and `upstream/dev`.
2. Rebase `ravine` linearly onto the new upstream release tag `v0.0.XX` (`git rebase --onto v0.0.XX <old-base> ravine`).
3. Drop any commits now included in `v0.0.XX`, move their rows to **Fixed upstream, no longer carried**, and update the base tag in `RAVINE.md` and `README.md`.
4. Verify cleanly against the pinned Blood toolchain:
   - `blood check pkg/ui/ pkg/ui/app/`
   - `blood lint pkg/ui/ pkg/ui/app/`
   - `blood test pkg/ui/a11y_tests.blood pkg/ui/phase0_contract_tests.blood pkg/ui/layout_lint_tests.blood pkg/ui/window_host_tests.blood pkg/ui/gpu_abi_tests.blood pkg/ui/mac_smoke_tests.blood pkg/ui/app/runner_internal_tests.blood`
   - `sh tools/kaizen-check --strict`
5. Tag the tip of `ravine` as `ravine-v0.0.XX-r1`, push `ravine`, `pr/*`, and the tag to `origin`, and run `bump.sh ravine-v0.0.XX-r1` in `amontlabs/ravine`.
