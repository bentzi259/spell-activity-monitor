# Contributing to Spell

Thanks for helping. Spell is a native macOS 26 (Tahoe) app for Apple silicon, written in Swift with SwiftPM, no third-party dependencies.
By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md). Contributions are licensed under the [MIT License](LICENSE).

## The most useful contribution: tell us about your Mac

Sensor names differ between chips (M1 … M5) and Mac models, and we can only test the Macs we own. If a reading is missing or wrong on yours,
open a **"Sensor wrong or missing"** issue and paste the output of:

```sh
/Applications/Spell.app/Contents/MacOS/Spell --dump-capabilities
```

It contains only hardware identifiers and which sensors exist, no personal data. We turn these dumps into test fixtures (below).

## Build from source

Requirements: an Apple silicon Mac on macOS 26, and Xcode 26 or the Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/bentzi259/spell-activity-monitor.git
cd spell-activity-monitor
scripts/build-app.sh          # builds a signed (ad-hoc) Spell.app under builds.noindex/build/
open builds.noindex/build/*.app
```

Useful switches for `build-app.sh` are documented at the top of the script (`CONFIG=debug`, `SCRATCH=…`, `OUT=…`). Builds never touch `/Applications` unless you pass `INSTALL=1`.

The privileged helper is optional. The app works without it, with fewer sensors. To try it you must run the app from `/Applications`
and approve it in System Settings › General › Login Items. Because the app is ad-hoc signed, macOS asks for approval again after every helper change.

## Diagnostics switch

Debug and test hooks (the `SPELL_*` environment variables such as `SPELL_VIEW`, `SPELL_MACHINE`, `SPELL_SNAPSHOT`, and the probe options `--register-helper`, `--open-login-items`, `--engine-check`, `--helper-ping`, `--helper-sample`, `--helper-compare`, `--dead-sim`) work only when diagnostics are on. Turn them on with either:

```sh
SPELL_DIAGNOSTICS=1 builds.noindex/build/Spell.app/Contents/MacOS/Spell
defaults write io.github.bentzi259.spell diagnostics -bool YES     # for good; undo with: defaults delete io.github.bentzi259.spell diagnostics
```

Debug builds (`CONFIG=debug`) always have diagnostics on. In a release build without the switch, Spell removes every `SPELL_*` variable from its own environment at launch and refuses the probe options. `--dump-capabilities`, `--helper-status` and `--unregister-helper` always work. Source: `Sources/SpellShared/Diagnostics.swift`.

## Run the tests

```sh
scripts/test.sh                      # everything, including slow performance tests
scripts/test.sh --skip PageCostTests # pass any `swift test` flags
```

CI runs only the fast, deterministic unit tests. The performance and render-budget suites (names ending in `CostTests`, `PerfPolicyTests`, and the
`*ShotTests` image generators) measure frame times and CPU on a real machine and are flaky on shared runners, so run them locally before a
performance-sensitive PR. See the comment in [`.github/workflows/ci.yml`](.github/workflows/ci.yml) for the exact skip list.

The wall-clock budgets in `PageLoadCostTests` only run with `SPELL_PERF_BUDGETS=1` (they depend on the machine).

### Developer tools (built by SwiftPM, never shipped in the app)

```sh
swift run SpellShots /tmp/shots --scenes      # PNG snapshots of the three overview pictures (also --fans, --gpu, --dials; --picture, --size, --states)
swift run SpellPictureBench                   # frame time and CPU of each overview picture
swift run SpellBench                          # cost of the collectors and the page builds
swift run SpellCloudDemo                      # the process cloud on its own, no helper needed
swift run SpellProbe                          # prints what the sampler reads on this Mac
```

The problem-report relay has its own tests: `cd relay && npm install && npm test` (Node 20+).

## Adding a machine profile fixture

A fixture is a recorded `--dump-capabilities` output that tests replay at the sensor-source layer, so a Mac we do not own gets tested on every run.

1. Get the dump from whoever uses that Mac (an issue is ideal) and check it contains no serial numbers or names. Anything personal: remove it.
2. Save it as a new JSON file next to the existing machine fixtures (look for the files named after the profiles `air`, `mini`, `m1`, `studio`, `nosensors` under `Tests/`). Name it by model, for example `macbookpro-m4pro.json`.
3. Add the profile to the list the fixture-replay tests iterate over (copy the line of an existing profile). Run `scripts/test.sh` and check the app's pages render for it.
4. In the PR, say which Mac it is and link the issue.

You can also try a profile in the running app with the `SPELL_MACHINE=<profile>` environment variable when launching from Terminal.

## Code style

- Swift 6 language mode, strict concurrency: no `@unchecked Sendable` or `nonisolated(unsafe)` without a one-line comment saying why it is safe.
- Prefer small value types and pure functions that can be unit-tested; keep AppKit/SwiftUI views thin.
- Performance is a feature. Spell must stay light: no timers faster than needed, no work while the window is hidden, no allocations in per-frame drawing paths.
- Comments say *why*, not *what*. No dead code, no commented-out code, no TODOs without an issue number.
- Never log or store process names, paths or user names in anything that can leave the Mac (see [docs/PRIVACY.md](docs/PRIVACY.md)). Problem reports are fixed enums and numbers only.
- Add or update a test for every behaviour change. A bug fix starts with a test that fails.
- Keep PRs focused: one change, a clear description, screenshots for UI changes (light and dark).

## Pull requests

1. Open an issue first for anything bigger than a small fix, so we agree on the direction.
2. Branch from `main`, keep commits tidy, and fill in the PR template.
3. CI must be green (build and unit tests, secret/personal-data scan).
4. Security problems do **not** go in issues or PRs: see [SECURITY.md](SECURITY.md).
