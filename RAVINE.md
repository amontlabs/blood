# Ravine fork of Blood

`amontlabs/blood` tracks [Blood](https://github.com/anomalyco/blood) releases starting at `v0.0.22`. The default branch, `ravine`, carries general-purpose changes to `pkg/ui`, `pkg/ui/desktop`, `pkg/ui/app`, `pkg/ui/terminal`, `pkg/vt`, `pkg/quic`, `apps/bterm` and `std/rt`.

The `ravine-v0.0.22-r6` release carries **45 code commits** on `v0.0.22`. Of these, **33** have standalone `pr/<topic>` branches, **11** wait on earlier changes and **1** backports an upstream fix. None of the 44 proposed changes has been submitted upstream.

The code diff spans **146 files, 30,073 insertions and 1,342 deletions**, including tests. Reproduce it with `git diff --shortstat v0.0.22 c25482b0 -- pkg/ui pkg/vt pkg/quic apps/bterm std/rt`.

## Branch and release layout

- `ravine` is the default branch of this fork and rebases linearly onto each upstream release tag (current base: `v0.0.22`) without merge commits.
- `production` mirrors `anomalyco/blood` `production` unchanged.
- `dev` mirrors `anomalyco/blood` `dev` unchanged.
- `pr/<topic>` branches start from `anomalyco/blood` `dev` for upstream pull requests once external contributions open.
- Tern-only work, including app-specific webviews and private hybrid TLS signature schemes, lives on `tern/parity-fixes`. Never merge it into `ravine` or include it in `pr/*`.
- Annotated tags named `ravine-v<upstream>-r<N>` (for example, `ravine-v0.0.22-r6`) pin the fork commit consumed by `amontlabs/ravine` via its `PIN` file and `bump.sh` script.

## Change ledger

Each code commit appears once below, including changes retired after an upstream release. Keep ledger updates in their own commit on `ravine` so code commits cherry-pick cleanly onto `pr/*` branches.

### Fixed upstream, no longer carried

Issues already fixed in upstream `anomalyco/blood` that no longer need fork commits.

| Subsystem | Change | Upstream |
| --- | --- | --- |
| _(none yet)_ | — | — |

### Backported from upstream `dev`

| Subsystem | Change | `ravine` commit | Upstream | Removal |
| --- | --- | --- | --- | --- |
| `pkg/vt`, `pkg/ui/terminal` | Emit OSC 52, 22, 777 and 9 progress and notification events via `OscExtEvent` | `2df26ba5` | `f6db8c47` ([#2215](https://github.com/anomalyco/blood/pull/2215)) | Drop at the next upstream release containing it. |

### Intended for upstream (pending open contributions)

Each independent branch starts at upstream `dev` (`9a7142d4` for r6). Rows marked `waiting on` list the prerequisites for a standalone branch. Rebase overlapping changes as they land. In particular, `pr/zero-growth-ax-id` includes and supersedes `pr/mac-a11y-identifier`. See [the verification requirements](UPSTREAMING.md#2-code-abi-and-verification-standards).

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
| `pkg/vt` | Preserve titles, working directories and hyperlinks when an OSC string contains invalid UTF-8 | `97afa7d5` | `pr/vt-osc-utf8` (`5e2b52ea`) | Pending open PRs |
| `pkg/vt`, `pkg/ui/terminal`, `apps/bterm` | Forward generic APC payloads up to 256 KiB to the host without intercepting Kitty graphics or glyph requests | `fcda58d2` | `pr/vt-apc-host` (`b7ca17b7`) | Pending open PRs |
| `pkg/vt`, `pkg/ui/terminal` | Allow 1 MiB for OSC 52, 1337 and 5522 transfers and decode unpadded or line-wrapped clipboard data | `19e07d70` | `pr/vt-osc-limits` (`185aa7b7`) | Pending open PRs |
| `pkg/vt` | Advertise OSC 52 and enabled Sixel support in primary device attributes (DA1) | `601991db` | `pr/vt-da1` (`10e9de50`) | Pending open PRs |
| `pkg/vt`, `pkg/ui/terminal` | Start and end synchronized output with `DCS = 1 s` and `DCS = 2 s` as well as DEC 2026 | `f85c1e09` | `pr/vt-dcs-sync` (`4673dbc8`) | Pending open PRs |
| `pkg/vt`, `pkg/ui/terminal` | Carry OSC 133 metadata on `PromptMark` events and expose prompt, command and exit details on `Terminal` | `6fa5dd25` | `pr/vt-prompt-metadata` (`2e26dfb8`) | Pending open PRs |
| `pkg/vt`, `pkg/ui/terminal` | Keep up to 64 OSC 1337 `SetUserVar` entries and clear them on reset | `e43ecde0` | waiting on `pr/vt-osc-limits` (`19e07d70` supplies `osc_ext_decode_base64`) | Pending open PRs |
| `pkg/vt` | Keep a 15-entry OSC 22 pointer stack per screen, answer shape queries and restore the default on RIS | `d87c959b` | `pr/vt-pointer-stack` (`328c5ded`) | Pending open PRs |
| `pkg/ui/terminal`, `apps/bterm` | Answer OSC 99 capability queries and honor notification occasions across chunks, hidden panes and background tabs | `8ec9dee5` | `pr/terminal-osc-99` (`6211ff3b`) | Pending open PRs |
| `pkg/ui` | Divide remaining layout space proportionally with `Sizing.Weight`, respecting minimum and maximum sizes | `1254ca02` | `pr/ui-sizing-weight` (`f00fe430`) | Pending open PRs |
| `pkg/ui`, `apps/bterm` | Draw drop shadows behind glass surfaces and include them in partial redraws | `27d77d6f` | `pr/ui-glass-shadow` (`afafaf5f`) | Pending open PRs |
| `pkg/ui` | Run internal motion, scroll springs and timers on `Scene.clock`, including during synchronous live resize | `9068d446` | `pr/ui-scene-clock` (`25ac4d3f`) | Pending open PRs |
| `pkg/ui/kit` | Scroll overflowing popovers and menus within `max_height` | `3f1da16e` | `pr/ui-kit-popover-scroll` (`93898928`) | Pending open PRs |
| `pkg/ui/kit` | Keep open select menus over their siblings without shifting layout | `05ecbeb8` | `pr/ui-kit-select-overlay` (`2ada109e`) | Pending open PRs |
| `pkg/ui/host` | Expand `PointerCursor` to 14 shapes across macOS, Linux and Windows | `ff453d77` | `pr/ui-pointer-cursors` (`d255210a`) | Pending open PRs |
| `pkg/ui/host` | Forward right and middle buttons and pointer modifiers while preserving native text context menus | `86ae71aa` | waiting on `fcd414e8`, `68a5a698` (field and selectable-text context menus) | Pending open PRs |
| `pkg/ui/host` | Scale wheel deltas by UI zoom on macOS and Windows and report the Win32 pointer position before scrolling | `a5b75ee5` | waiting on `pr/wheel-phase`, `86ae71aa` (pointer modifiers and event test helpers) | Pending open PRs |
| `pkg/ui/mac` | Give each headless macOS shell a private in-memory clipboard capped at 16 MiB | `4f918b16` | `pr/ui-mac-headless-clipboard` (`5b224951`) | Pending open PRs |
| `pkg/ui` | Reserve 64 bytes in `text_context_bytes` before the first field gains focus | `cd999694` | waiting on `805d1052` (focused field `TextContext`) | Pending open PRs |
| `pkg/ui/host` | Query the live OS appearance with `ui.system_dark()` on macOS and return `.None` on unsupported hosts | `efdff220` | `pr/ui-system-appearance` (`38a27599`) | Pending open PRs |
| `pkg/quic` | Expose the RFC 8446 TLS exporter and the authenticated peer’s DER-encoded public key (`peer_spki_der`) after handshake completion | `c25482b0` | `pr/quic-tls-exporter` (`b776bb29`) | Pending open PRs |

### Ravine-specific (not contributed upstream)

`ravine` carries zero Ravine-specific engine hooks. Tern-only hooks stay on `tern/parity-fixes`.

| Subsystem | Change | Notes |
| --- | --- | --- |
| `repo` | Fork documentation | [Files that stay on `ravine`](UPSTREAMING.md#files-that-stay-on-ravine) |

## Release tags

| Tag | Changes |
| --- | --- |
| `ravine-v0.0.22-r6` | Backports #2215 and adds 21 changes covering terminal protocols, layout, motion, desktop input, headless clipboard, OS appearance and QUIC session binding. |
| `ravine-v0.0.22-r5` | Adds the native `Copy`/`Select All` context menu on `View.selectable_text`, and corrects this ledger's description of the fork's size and of which changes have standalone `pr/*` branches |
| `ravine-v0.0.22-r4` | Adds 14 native macOS UX, accessibility, and hot-reload commits: relayout-responsive `TextCut` ellipsis, engine-owned GPU `View.selectable_text`, Cocoa Edit menu responder + `TextContext` `replacementRange` + Services, a11y roles 12–22/headings/landmarks/inline `Embed` + VoiceOver range queries & writable setters, key-repeat filtering & Full Keyboard Access Tab traversal, inactive first-click policy + AppKit click count + native field Edit context menu, trackpad wheel phase/momentum + overlay `Scroller`/`rubber_band`, macOS parent-window file-panel sheets, and `Runner` live window handoff across code generations |
| `ravine-v0.0.22-r3` | Adds zero-growth `AXIdentifier`/landmarks/VoiceOver fixes, precompiled material `.metallib` API, Metal drawable/command-queue footprint cuts, and the `std/rt` `CACHE_SCRUB_ON` link-obfuscation gate |
| `ravine-v0.0.22-r2` | Fixes `pr/list-live-resize`: in `r1`, a window dragged taller kept blank space below the last realized row of a virtual list |
| `ravine-v0.0.22-r1` | First release on `v0.0.22`, with the first four `pr/*` changes above |

## Rebase and release checklist

1. `git fetch upstream --tags` and fast-forward `production` and `dev` to `upstream/production` and `upstream/dev`.
2. Rebase `ravine` linearly onto the new upstream release tag `v0.0.XX` (`git rebase --onto v0.0.XX <old-base> ravine`).
3. Drop any commits now included in `v0.0.XX`, move their rows to **Fixed upstream, no longer carried**, and update the base tag in `RAVINE.md` and `README.md`.
4. Verify against the pinned Blood toolchain. Use a fresh temporary database for each worktree. Set `TMPDB=$(mktemp -d)` and prefix each Blood invocation below with `BLOOD_DAEMON=0 BLOOD_NO_VERDICT_CACHE=1`, placing `--db "$TMPDB"` immediately after `blood`. Remove the database on exit.
   - `blood load --stage-only .`
   - `blood check pkg/ui/ pkg/ui/desktop/ pkg/ui/app/ pkg/ui/web/ pkg/ui/terminal/ pkg/vt/ pkg/quic/ apps/bterm/ std/rt/`
   - `blood lint pkg/ui/ pkg/ui/desktop/ pkg/ui/app/ pkg/ui/web/ pkg/ui/terminal/ pkg/vt/ pkg/quic/ apps/bterm/ std/rt/` and compare findings with the base.
   - `blood test pkg/ui/` covers the root UI suites, including the host, ABI, layout, motion, clipboard, cursor and accessibility tests.
   - To rerun the r6 UI changes in isolation, use `blood test pkg/ui/slab_layout_tests.blood pkg/ui/host_quick_wins_tests.blood pkg/ui/scene_helpers_tests.blood pkg/ui/spring_book_tests.blood pkg/ui/kit/overlays_tests.blood pkg/ui/kit/select_tests.blood pkg/ui/interaction_tests.blood pkg/ui/pointer_cursor_tests.blood pkg/ui/linux_shell_tests.blood pkg/ui/mac_shell_tests.blood pkg/ui/win_shell_tests.blood pkg/ui/round21_field_tests.blood pkg/ui/round21_metal_tests.blood pkg/ui/text_context_tests.blood pkg/ui/mac_smoke_tests.blood pkg/ui/window_host_tests.blood pkg/ui/gpu_abi_tests.blood`.
   - `blood test pkg/ui/kit/ pkg/ui/desktop/ pkg/ui/app/ pkg/ui/web/ pkg/ui/motion/ pkg/ui/session/`
   - `blood test pkg/vt/ pkg/ui/terminal/ apps/bterm/`
   - Known pre-existing failures (unchanged from `r5`/`v0.0.22`): `pkg/ui/android/android_tests.blood:715` (since `896c6045` in `r4`), `pkg/vt/protocol_wiring_tests.blood:674`, and `pkg/vt/vt_tests.blood:1251` (both on `v0.0.22`).
   - `blood test pkg/quic/ pkg/http/h3/`
   - `blood test std/rt/`
   - `BLOOD_RT_SCRUB=1 blood test std/rt/buf_tests.blood std/rt/buf_realloc_tests.blood` and `BLOOD_RT_SCRUB=1 BLOOD_RT_NOCACHE=1 blood test std/rt/buf_tests.blood std/rt/buf_realloc_tests.blood`
   - `bun pkg/ui/web/js/abi_check.js && bun pkg/ui/web/js/window_render_test.js`
   - `sh pkg/ui/mac/build-metallib.sh --check`
   - `xcrun clang -std=c23 -fobjc-arc -Wall -Wextra -Werror -fsyntax-only pkg/ui/mac/*.m`
   - `sh tools/kaizen-check --strict`
5. Tag the tip of `ravine` as `ravine-v0.0.XX-r1`, push `ravine`, `pr/*`, and the tag to `origin`, and run `bump.sh ravine-v0.0.XX-r1` in `amontlabs/ravine`.
