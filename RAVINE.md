# Ravine fork of Blood

`amontlabs/blood` is Ravine's fork of [Blood](https://github.com/anomalyco/blood) and tracks upstream releases starting at `v0.0.22`. The default `ravine` branch carries Ravine's general-purpose `pkg/ui`, `pkg/ui/desktop`, `pkg/ui/app`, and `std/rt` enhancements and fixes on top of `v0.0.22`, tracked per commit below with standalone `pr/<topic>` branches for independent changes and explicit dependency notes for stacked changes. It carries no Ravine-specific engine hooks (Ravine-specific macOS integrations live outside this fork in Ravine's own repository).

This is a substantial fork, not a handful of patches. As of `ravine-v0.0.22-r5` it is 23 code commits adding about 25,800 lines, tests included (`git diff --shortstat v0.0.22 ravine -- pkg/ui std/rt`). 16 of them have a standalone `pr/<topic>` branch; the other 7 build on earlier commits and have none yet. None has been submitted upstream.

## Branch and release layout

- `ravine` is the default branch of this fork and rebases linearly onto each upstream release tag (current base: `v0.0.22`) without merge commits.
- `production` mirrors `anomalyco/blood` `production` unchanged.
- `dev` mirrors `anomalyco/blood` `dev` unchanged.
- `pr/<topic>` branches start from `anomalyco/blood` `dev` for upstream pull requests once external contributions open.
- Annotated tags named `ravine-v<upstream>-r<N>` (for example, `ravine-v0.0.22-r5`) pin the fork commit consumed by `amontlabs/ravine` via its `PIN` file and `bump.sh` script.

## Change ledger

Every commit carried on `ravine`, or previously carried and now fixed upstream, appears in one of the three tables below. Keep ledger updates in their own commit on `ravine` so code commits cherry-pick cleanly onto `pr/*` branches.

### Fixed upstream, no longer carried

Issues already fixed in upstream `anomalyco/blood` that no longer need fork commits.

| Subsystem | Change | Upstream |
| --- | --- | --- |
| _(none yet)_ | — | — |

### Intended for upstream (pending open contributions)

General fixes and enhancements in `pkg/ui`, `pkg/ui/desktop`, `pkg/ui/app`, and `std/rt` carried on `ravine`. Independent changes have a self-contained `pr/<topic>` branch cut from `anomalyco/blood` `dev`. Stacked changes have no branch yet: they are marked `waiting on ...` with the branches or commits they need, and get one once those land. Each `pr/<topic>` branch builds alone on `anomalyco/blood` `dev` (`pr/zero-growth-ax-id` includes and supersedes `pr/mac-a11y-identifier`, and the `pkg/ui/mac` branches share `shell_mac.m`/`smoke_mac.m`/`metal_mac.m` and rebase as each lands). Each commit passes `blood check`, `blood test` (including headless real-Metal `mac_smoke_tests`), introduces zero new `blood lint` warnings on changed files, and passes `sh tools/kaizen-check --strict`, keeping existing wire and binary ABI struct sizes preserved (`A11yNode` remains 64 B across roles 12–22, landmarks, and selectable text; `ImeCursor` remains 32 B with its unused `pad` renamed `text_range`; `TextContext` / `blood_ui_set_text_context` and sheet panel entrypoints are purely additive).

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
| `pkg/ui` | Add relayout-responsive single-line `Style.text_cut` (`ui.TextCut.{None, End, Middle}`) ellipsis with kerning-verified UAX #29 grapheme boundaries, live-resize `HostMemo` caching, pre-reserved `Laid.cut_scratch` (0 warm allocs), and full untruncated text in `a11y` | `c3ab1c9a` | `pr/text-ellipsis` (`b5dac5cb`) | Pending open PRs |
| `pkg/ui/mac` | Wire Cocoa Edit menu responder actions (`undo:`, `redo:`, `cut:`, `copy:`, `paste:`, `selectAll:`, `delete:`) and `validateUserInterfaceItem:`/`validateMenuItem:` on `UiMetalView`, skipping `g_edit_menu` in `menu_bar_perform_key` so keyboard chords never double-fire | `ce30817a` | `pr/mac-edit-responder` (`310433a3`) | Pending open PRs |
| `pkg/ui`, `pkg/ui/mac` | Sync focused single-line field `TextContext` (`blood_ui_set_text_context`, additive ABI) for real `NSTextInputClient` `replacementRange` (atomic `UI_EV_SELECT` + guarded `EV_COMMIT`/`EV_PREEDIT`, UAX #29 grapheme expansion, >1023 B chunking, optimistic resync), CoreText queries, and macOS Services | `805d1052` | waiting on `pr/mac-edit-responder` | Pending open PRs |
| `pkg/ui`, `pkg/ui/mac` | Add a11y roles 12–22 (`Slider`..`Progress`), `View.role`, `View.heading(level)`, `View.landmark_as` (keeping `A11yNode` at 64 B), `AXHeading`/`AXTable`/`AXRow`/`AXSwitch`/`AXLandmark*` macOS mappings, `ui.kit.checkbox` `Role.Checkbox`, and inline `Embed` view claiming with `accessibilityParent` symmetry | `ee245880` | waiting on `pr/zero-growth-ax-id` | Pending open PRs |
| `pkg/ui/mac` | Add VoiceOver text range queries (`accessibilityNumberOfCharacters`, `accessibilityStringForRange:`, `accessibilityFrameForRange:`, `accessibilitySelectedTextRange`, line mapping, selection-change notifications) and writable range/value setters routed atomically through `TextContext` and `UI_EV_SELECT`+guarded `UI_EV_COMMIT` | `94fdd193` | waiting on `805d1052`, `ee245880` | Pending open PRs |
| `pkg/ui`, `pkg/ui/mac` | Filter OS key auto-repeats (`MOD_REPEAT` / `Input.Key.is_repeat`) via `ui.repeat_acts` / `ui.repeat_acts_on` before activations and shortcuts, skip repeated `Cmd+C`/`Cmd+X` clipboard writes, and swallow repeated non-Edit `Cmd` menu equivalents in `shell_mac.m` | `316b9342` | `pr/key-repeat-activation` (`03861a5c`) | Pending open PRs |
| `pkg/ui`, `pkg/ui/mac` | Propagate macOS `[NSApp isFullKeyboardAccessEnabled]` via `EV_FOCUS` bit 0 (`FOCUS_FULL_KEYBOARD_ACCESS`) into `Scene.full_keyboard_access()`, restricting `Tab`/`Shift+Tab` to text inputs, lists (including `SELECTABLE` rows), surfaces, and custom `on_input` controls when off | `b5cfcc23` | `pr/full-keyboard-access` (`0afddbbc`) | Pending open PRs |
| `pkg/ui`, `pkg/ui/mac` | Pack inactive-window press (`MOD_INACTIVE`) and AppKit click count (`MOD_CLICK_COUNT_MASK`) into `EV_DOWN`, add `FirstClick.{Acts, Activates}` (`WindowSpec.first_click`, `Scene.set_first_click`, `View.first_click`), and feed host click counts to `TextField`, `View.field`, and `View.on_input` | `896c6045` | `pr/mac-pointer-down-info` (`b5baaa4b`) | Pending open PRs |
| `pkg/ui/mac` | Present a native macOS Edit context menu (`Cut`/`Copy`/`Paste`/`Delete`/`Select All`) on right-click or `Ctrl+left-click` over unoccluded Blood text fields, and deliver right-button `EV_DOWN`/`EV_UP` (`ui.Button.Right`) elsewhere | `fcd414e8` | waiting on `pr/mac-pointer-down-info` | Pending open PRs |
| `pkg/ui`, `pkg/ui/mac` | Expose trackpad wheel `phase` and `momentum_phase` on `ui.InputKind.Wheel`, bubble `.Pass` across `View.on_input` handlers, and prioritize terminal `EV_SCROLL` boundaries in `ui_inbox.h` without ever blocking Rank 0 or discrete/stateful events | `d83fc080` | `pr/wheel-phase` (`d7aa27e6`) | Pending open PRs |
| `pkg/ui` | Add macOS overlay `ui.kit.scroller_with` (`ScrollerState`, `ScrollerSpec`, `ScrollerEvent`) and pure `rubber_band` helper, keeping `View.decorative()` non-`Button` `on_input` nodes out of Tab traversal, focus rings, and click focus transfer | `c7943561` | waiting on `pr/wheel-phase` | Pending open PRs |
| `pkg/ui/desktop` | Add macOS parent-window sheet support (`parent_window` handle) for open/save file panels with native modal sheet presentation and fallback when detached or headless | `46575e81` | `pr/desktop-panel-sheet` (`e105755f`) | Pending open PRs |
| `pkg/ui/app` | Add `Runner.detach_all`, `Runner.stage_adopt`, `Runner.clear_staged_adopts`, and `DetachedWindow` to hand off live OS windows, dismissal tombstones, and mid-flight morph snapshots across `Runner` generations without closing or reopening | `764d9f2c` | `pr/runner-adopt-detach` (`7bc7f1da`) | Pending open PRs |
| `pkg/ui` | Add engine-owned read-only GPU `View.selectable_text` (`SelectableSpec`, single selection per window in `Ephemera.text_sel`, clip-visible CoreText/fallback stops, zero-alloc warm scroll/relayout, pointer/keyboard/Cmd+A/Cmd+C selection, I-beam cursor, `Role.Label` a11y, zero ABI changes) | `8adf66da` | waiting on `pr/text-ellipsis` | Pending open PRs |
| `pkg/ui`, `pkg/ui/mac` | Present a native macOS read-only context menu (`Copy`/`Select All`) on right-click or `Ctrl+left-click` over unoccluded `View.selectable_text`, focusing the clicked block first, using the engine-owned `SELECTABLE_TEXT` bit of `A11yNode.flags` and `ImeCursor.text_range` (the former `pad`), and resend that cursor after a composition cancel | `68a5a698` | waiting on `fcd414e8`, `8adf66da` | Pending open PRs |

### Ravine-specific (not contributed upstream)

Zero Ravine-specific code hooks are carried in `pkg/ui`; only the fork's own documentation is.

| Subsystem | Change | Notes |
| --- | --- | --- |
| `repo` | Fork documentation | [Files that stay on `ravine`](UPSTREAMING.md#files-that-stay-on-ravine) |

## Release tags

| Tag | Changes |
| --- | --- |
| `ravine-v0.0.22-r5` | Adds the native `Copy`/`Select All` context menu on `View.selectable_text`, and corrects this ledger's description of the fork's size and of which changes have standalone `pr/*` branches |
| `ravine-v0.0.22-r4` | Adds 14 native macOS UX, accessibility, and hot-reload commits: relayout-responsive `TextCut` ellipsis, engine-owned GPU `View.selectable_text`, Cocoa Edit menu responder + `TextContext` `replacementRange` + Services, a11y roles 12–22/headings/landmarks/inline `Embed` + VoiceOver range queries & writable setters, key-repeat filtering & Full Keyboard Access Tab traversal, inactive first-click policy + AppKit click count + native field Edit context menu, trackpad wheel phase/momentum + overlay `Scroller`/`rubber_band`, macOS parent-window file-panel sheets, and `Runner` live window handoff across code generations |
| `ravine-v0.0.22-r3` | Adds zero-growth `AXIdentifier`/landmarks/VoiceOver fixes, precompiled material `.metallib` API, Metal drawable/command-queue footprint cuts, and the `std/rt` `CACHE_SCRUB_ON` link-obfuscation gate |
| `ravine-v0.0.22-r2` | Fixes `pr/list-live-resize`: in `r1`, a window dragged taller kept blank space below the last realized row of a virtual list |
| `ravine-v0.0.22-r1` | First release on `v0.0.22`, with the first four `pr/*` changes above |

## Rebase and release checklist

1. `git fetch upstream --tags` and fast-forward `production` and `dev` to `upstream/production` and `upstream/dev`.
2. Rebase `ravine` linearly onto the new upstream release tag `v0.0.XX` (`git rebase --onto v0.0.XX <old-base> ravine`).
3. Drop any commits now included in `v0.0.XX`, move their rows to **Fixed upstream, no longer carried**, and update the base tag in `RAVINE.md` and `README.md`.
4. Verify cleanly against the pinned Blood toolchain:
   - `blood check pkg/ui/ pkg/ui/desktop/ pkg/ui/app/ pkg/ui/web/ std/rt/`
   - `blood lint pkg/ui/ pkg/ui/desktop/ pkg/ui/app/ std/rt/`
   - `blood test pkg/ui/text_cut_tests.blood pkg/ui/text_context_tests.blood pkg/ui/selectable_text_tests.blood pkg/ui/key_repeat_tests.blood pkg/ui/full_keyboard_access_tests.blood pkg/ui/first_click_tests.blood pkg/ui/wheel_phase_tests.blood pkg/ui/kit/scroller_tests.blood pkg/ui/a11y_tests.blood pkg/ui/ios_surface_tests.blood pkg/ui/sidecar_trim_tests.blood pkg/ui/engine_memo_tests.blood pkg/ui/engine_motion_tests.blood pkg/ui/phase0_contract_tests.blood pkg/ui/layout_lint_tests.blood pkg/ui/mac_shell_tests.blood pkg/ui/window_host_tests.blood pkg/ui/gpu_abi_tests.blood pkg/ui/mac_smoke_tests.blood pkg/ui/desktop/desktop_tests.blood pkg/ui/web/surface_tests.blood pkg/ui/app/runner_internal_tests.blood std/rt/buf_tests.blood std/rt/buf_realloc_tests.blood std/rt/slab_tests.blood`
   - `BLOOD_RT_SCRUB=1 blood test std/rt/buf_tests.blood std/rt/buf_realloc_tests.blood` and `BLOOD_RT_SCRUB=1 BLOOD_RT_NOCACHE=1 blood test std/rt/buf_tests.blood std/rt/buf_realloc_tests.blood`
   - `node pkg/ui/web/js/abi_check.js && node pkg/ui/web/js/window_render_test.js`
   - `sh pkg/ui/mac/build-metallib.sh --check`
   - `sh tools/kaizen-check --strict`
5. Tag the tip of `ravine` as `ravine-v0.0.XX-r1`, push `ravine`, `pr/*`, and the tag to `origin`, and run `bump.sh ravine-v0.0.XX-r1` in `amontlabs/ravine`.
