# Upstreaming to `anomalyco/blood`

Practical rules for preparing and submitting upstream pull requests from `amontlabs/blood` to `anomalyco/blood`.

For upstream's own rules, also read [`AGENTS.md`](AGENTS.md), [`docs/blood-style.md`](docs/blood-style.md), and [`pkg/ui/AGENTS.md`](pkg/ui/AGENTS.md).

## 1. What to upstream vs. keep outside the fork

- **Upstream** general-purpose fixes and enhancements in `pkg/ui`, `pkg/ui/desktop`, `pkg/ui/app`, `pkg/ui/terminal`, `pkg/vt`, `pkg/quic`, `apps/bterm` and `std/rt`. Preserve existing wire and binary struct sizes. Additive host entrypoints and repurposed padding are allowed.
- Tern-only work, including app-specific webviews and private hybrid TLS signature schemes, lives on `tern/parity-fixes`. Never merge it into `ravine` or include it in `pr/*`.
- **Keep in Ravine's own macOS shim** anything application-specific or macOS-shell opinionated (custom `NSMenu`, `NSStatusItem`, `WKWebView` preview windows, hosted `NSSecureTextField`, `NSTextView` panes, custom Metal material shaders — while generic precompiled `.metallib` registration APIs are allowed).
- **Confront gaps from first principles before patching `pkg/ui`.** Never patch Blood to imitate another toolkit's pattern when an idiomatic Blood solution already exists with zero fork diff.
- **One coherent change per PR and per commit.** Keep diffs surgical and minimal; update matching `///` doc comments and `pkg/ui/AGENTS.md` in the same commit.

## 2. Code, ABI, and verification standards

- **Zero `unsafe`, zero `.copy()`, zero back-compat shims** (`AGENTS.md`, `tools/kaizen-check --strict`).
- **Explicit `pub` / `priv` visibility** and canonical Blood surface (`docs/blood-style.md`), zero 2-4 letter Hungarian prefixes.
- **Runtime `@budget(max_heap_allocs: 0)`** belongs on private test wrappers, not production hot functions.
- **Derived headers and shaders:** if `@derive(abi.C, abi.Metal)` types or shaders change, regenerate `ui_types.h`, `ui_types.metal.inc`, `ui_host_abi_gen.h`, and `shaders.metallib`, and pass `sh pkg/ui/mac/build-metallib.sh --check`, `gpu_abi_tests.blood`, and `window_host_tests.blood`.
- **ObjC ARC and SDK discipline:** every `pkg/ui/mac/*.m` file must compile under `xcrun clang -std=c23 -fobjc-arc -Wall -Wextra -Werror` and refuse `-fno-objc-arc`.
- **Required local gate before pushing any `pr/<topic>` branch:**
  - `BASE_REF=upstream/dev sh tools/kaizen-check --strict`
  - `blood check <touched packages>` and `blood lint <touched files>`
  - Headless `FakeShell` / `Tape` unit tests covering the fix (failing before the fix, passing after)
  - Run the affected suites, including `blood test pkg/vt/ pkg/ui/terminal/ apps/bterm/` for terminal changes and `blood test pkg/quic/ pkg/http/h3/` for QUIC changes.
  - On macOS host changes: `blood test pkg/ui/mac_smoke_tests.blood pkg/ui/window_host_tests.blood pkg/ui/gpu_abi_tests.blood`
  - On `std/rt` changes: `BLOOD_RT_SCRUB=1 blood test std/rt/buf_tests.blood std/rt/buf_realloc_tests.blood` and `BLOOD_RT_SCRUB=1 BLOOD_RT_NOCACHE=1 blood test std/rt/buf_tests.blood std/rt/buf_realloc_tests.blood`

## 3. Branch and commit hygiene

- Cut every `pr/<topic>` branch from `upstream/dev` (Blood develops on `dev`, never `ravine`). Skip upstream backports. For changes that require an unmerged commit, record the prerequisite in `RAVINE.md` and cut the branch once it lands.
- Every commit must compile and pass tests on its own. Squash review fixes back into the relevant commit instead of adding fixup commits.
- Use Conventional Commits matching `upstream/dev` (`fix(ui): ...`, `perf(ui.app): ...`, `feat(ui/mac): ...`, `fix(std/rt): ...`), subject <= 80 chars (aim <= 72, hard cap 80), body lines <= 80 chars explaining *why* in plain language.

### Files that stay on `ravine`

Never include any of these in a `pr/*` branch:

- `RAVINE.md`
- `UPSTREAMING.md`
- the fork notice at the top of `README.md`
- the "Ravine fork rules" section of `AGENTS.md`

## 4. PR descriptions

Keep PR descriptions concise, technical, and free of filler:
1. One-sentence summary of what changes.
2. **Issue:** what fails or wastes work today (with exact symbol/file behavior).
3. **Fix:** minimal summary of the change and the test proving it.
