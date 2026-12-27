# Ravine fork of Blood

`amontlabs/blood` is Ravine's fork of [Blood](https://github.com/anomalyco/blood) and tracks upstream releases starting at `v0.0.22`. The default `ravine` branch carries a minimal set of general `pkg/ui`, `pkg/ui/app`, and `std/rt` fixes with ready-to-submit `pr/<topic>` branches prepared against `anomalyco/blood` `dev`, plus zero Ravine-specific engine hooks (Ravine-specific macOS integrations live outside this fork in Ravine's own repository).

## Branch and release layout

- `ravine` is the default branch of this fork and rebases linearly onto each upstream release tag (current base: `v0.0.22`) without merge commits.
- `production` mirrors `anomalyco/blood` `production` unchanged.
- `dev` mirrors `anomalyco/blood` `dev` unchanged.
- `pr/<topic>` branches start from `anomalyco/blood` `dev` for upstream pull requests once external contributions open.
- Annotated tags named `ravine-v<upstream>-r<N>` (for example, `ravine-v0.0.22-r3`) pin the fork commit consumed by `amontlabs/ravine` via its `PIN` file and `bump.sh` script.

## Change ledger

Every commit carried on `ravine`, or previously carried and now fixed upstream, appears in one of the three tables below. Keep ledger updates in their own commit on `ravine` so code commits cherry-pick cleanly onto `pr/*` branches.

### Fixed upstream, no longer carried

Issues already fixed in upstream `anomalyco/blood` that no longer need fork commits.

| Subsystem | Change | Upstream |
| --- | --- | --- |
| _(none yet)_ | — | — |

### Ready for upstream PR (pending open contributions)

General fixes and enhancements carried on `ravine` with self-contained `pr/<topic>` branches cut from `anomalyco/blood` `dev`. Each `pr/<topic>` branch builds alone on `anomalyco/blood` `dev` (`pr/zero-growth-ax-id` includes and supersedes `pr/mac-a11y-identifier`, and the `pkg/ui/mac` branches share `smoke_mac.m`/`metal_mac.m` and rebase as each lands). Each commit passes `blood check`, `blood test` (including headless real-Metal `mac_smoke_tests`), `blood lint`, and `sh tools/kaizen-check --strict`, keeping wire and binary ABI layout-compatible (struct sizes preserved; two trailing padding fields on `A11yNode` renamed).

| Subsystem | Change | `ravine` commit | `pr/*` branch (commit) | Upstream PR |
| --- | --- | --- | --- | --- |
| `pkg/ui` | Virtual lists relayout inside the OS live-resize loop (`View.open_list` no longer sets `reads_viewport`), then one viewport rebuild fills in the rows the new size shows (`View.resize_rebuilds`, `Window.poll_window`, `LiveRelayoutPool.unpark_last`) | `f99186b2` | `pr/list-live-resize` (`fc480744`) | Pending open PRs |
| `pkg/ui/mac` | Implement `-accessibilityIdentifier` on `UiA11yElement` returning the stable `nodeId` as 16 lowercase hex digits (zero ABI change) | `4d80b99c` | `pr/mac-a11y-identifier` (`ff12f287`) | Pending open PRs |
| `pkg/ui/app` | Route `EV_QUIT` with `ui.QUIT_APP` once to `Shell.on_quit` across fanned-out macOS windows without invoking per-window `on_close` | `de52b2eb` | `pr/runner-quit-app` (`77a4d01f`) | Pending open PRs |
| `pkg/ui/app` | Skip the 16 ms multi-window idle cap on non-headless macOS where AppKit's shared event queue wakes any live window | `2bc4cb0b` | `pr/runner-idle-wait` (`9ed1c761`) | Pending open PRs |
| `pkg/ui`, `pkg/ui/mac` | Repurpose trailing 6 bytes of `UiA11yNode` (`id_len`, `id_at`) for zero-growth explicit `AXIdentifier`, add `View.identify` / `View.landmark` (with identified `Icon`/`Canvas`/`Image`/`Spacer` leaves), prune empty `AXGroup` wrappers with focus-flip `AXLayoutChanged`, retain `TEXT_FIELD` labels when equal to value, emit `UI_A11Y_ACT_VOICE` before focus, and wire `AXCancel` on enabled dialogs | `7f489e65` | `pr/zero-growth-ax-id` (`77f68c1f`) | Pending open PRs |
| `pkg/ui/mac` | Add precompiled material `.metallib` registration API (`blood_mac_register_material_metallib` / `ui_metal_register_material_metallib`) and share a `pso_mu`-guarded SHA-256 `MTLLibrary` cache across metallib and MSL material paths | `1c6e6d39` | `pr/mac-material-metallib` (`613e72b9`) | Pending open PRs |
| `pkg/ui/mac` | Cut Metal footprint by setting main `CAMetalLayer.maximumDrawableCount = 2` and bounding the command queue to `RING_COUNT` via `newCommandQueueWithMaxCommandBufferCount:RING_COUNT`, keeping the Frame-1 `atlas_needs_clear` AGX guard | `05d36455` | `pr/mac-metal-footprint` (`2c9aaecd`) | Pending open PRs |
| `std/rt` | Gate `%BufCacheExt` and inline free-list link XOR obfuscation on `CACHE_SCRUB_ON` so plain release binaries report zero leaks under macOS `/usr/bin/leaks` while keeping full scrub checks under `BLOOD_RT_SCRUB=1` | `a0c1b229` | `pr/buf-cache-scrub-gate` (`82652826`) | Pending open PRs |

### Ravine-specific (not contributed upstream)

Zero Ravine-specific code hooks are carried in `pkg/ui`; only the fork's own documentation is.

| Subsystem | Change | Notes |
| --- | --- | --- |
| `repo` | Fork documentation | [Files that stay on `ravine`](UPSTREAMING.md#files-that-stay-on-ravine) |

## Release tags

| Tag | Changes |
| --- | --- |
| `ravine-v0.0.22-r3` | Adds zero-growth `AXIdentifier`/landmarks/VoiceOver fixes, precompiled material `.metallib` API, Metal drawable/command-queue footprint cuts, and the `std/rt` `CACHE_SCRUB_ON` link-obfuscation gate |
| `ravine-v0.0.22-r2` | Fixes `pr/list-live-resize`: in `r1`, a window dragged taller kept blank space below the last realized row of a virtual list |
| `ravine-v0.0.22-r1` | First release on `v0.0.22`, with the first four `pr/*` changes above |

## Rebase and release checklist

1. `git fetch upstream --tags` and fast-forward `production` and `dev` to `upstream/production` and `upstream/dev`.
2. Rebase `ravine` linearly onto the new upstream release tag `v0.0.XX` (`git rebase --onto v0.0.XX <old-base> ravine`).
3. Drop any commits now included in `v0.0.XX`, move their rows to **Fixed upstream, no longer carried**, and update the base tag in `RAVINE.md` and `README.md`.
4. Verify cleanly against the pinned Blood toolchain:
   - `blood check pkg/ui/ pkg/ui/app/ std/rt/`
   - `blood lint pkg/ui/ pkg/ui/app/ std/rt/`
   - `blood test pkg/ui/a11y_tests.blood pkg/ui/engine_memo_tests.blood pkg/ui/phase0_contract_tests.blood pkg/ui/layout_lint_tests.blood pkg/ui/window_host_tests.blood pkg/ui/gpu_abi_tests.blood pkg/ui/mac_smoke_tests.blood pkg/ui/web/surface_tests.blood pkg/ui/app/runner_internal_tests.blood std/rt/buf_tests.blood std/rt/buf_realloc_tests.blood std/rt/slab_tests.blood`
   - `BLOOD_RT_SCRUB=1 blood test std/rt/buf_tests.blood std/rt/buf_realloc_tests.blood` and `BLOOD_RT_SCRUB=1 BLOOD_RT_NOCACHE=1 blood test std/rt/buf_tests.blood std/rt/buf_realloc_tests.blood`
   - `node pkg/ui/web/js/abi_check.js`
   - `sh tools/kaizen-check --strict`
5. Tag the tip of `ravine` as `ravine-v0.0.XX-r1`, push `ravine`, `pr/*`, and the tag to `origin`, and run `bump.sh ravine-v0.0.XX-r1` in `amontlabs/ravine`.
