# Changelog

All notable changes to Spell are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.12.0] - 2026-12-31 (beta)

### Added
- **Claude Code drilldown.** Select a Claude Code session (or its group) and the inspector has a *Claude Code* card:
  - **State**: working, idle or waiting for you, and since when (the current turn's age while it works); model and effort from the last request; where it runs (Claude Code in VS Code, in a terminal, or in Claude (desktop app)).
  - **Where the CPU goes**: Claude Code itself, the programs it started and its MCP servers (found by name, never by reading settings or environment), each with CPU, memory and program count.
  - **Still running**: programs a session started that are still running while it is idle or waiting, and orphans it left behind (linked only when the start time and working folder agree and no other session shares the folder). **Quit Leftovers…** lists each program (name, age, memory), asks, sends a polite stop to the ones that belong to you and reports the result. MCP servers are never listed.
  - **Sleeping sessions**: sessions idle for a day or more that still hold memory, in the Memory page's new *Sleeping Claude Code* column and in the app's session list, each with **Quit Session…** (the conversation is saved; `claude --resume` opens it again).
  - **Tokens, no dollars**: cache read, cache written, input, output, thinking and cache-hit share, for the whole session with its subagents counted separately, plus the size of the last request and the number of compactions. A first count over a big transcript runs in the background and says "Counting…"; it is rate-limited, resumes where it stopped and is saved between runs. A context bar appears only when the window size is in the data.
  - Everything the files do not say is hidden, never guessed. Only numbers and names are taken from Claude Code's files; message text is never shown, stored or sent. See docs/PRIVACY.md.
- **VS Code and Claude Code are told apart.** A `claude` process and everything it started belong to its session even though they sit inside VS Code's process tree. VS Code's inspector and its row say how much is *VS Code itself* and how much is *Claude Code in it*; each process is counted once. In the Task view a dev server that a session started joins that session.
- Two anonymous usage words, `claudeDrilldownOpened` and `claudeLeftoversQuit`, if you share usage statistics.

## [0.11.1] - 2026-12-31 (beta)

### Added
- **"See every process?"** A one-time invitation to turn on the helper, which reads CPU, memory and energy for processes that belong to other users (such as `WindowServer` and `kernel_task`). Enable helper, Not now or Don't ask again; after an upgrade it asks once more unless you said Don't ask again.
- Anonymous usage statistics (only if you share them): whether the helper invitation was shown or declined; whether a launch was the first one after an install or update, at login, or normal; the update card and pill answers; the old-Lucid cleanup answer; and which picture stalled and for how long (in ranges). See docs/PRIVACY.md.

### Fixed
- The picture watchdog no longer counts a "stall" while the display is asleep, the screen is locked, the screen saver runs or another user is active, so it no longer rebuilds pictures nobody can see.
- README and docs/PRIVACY.md said the helper reads sensors; it reads only other users' processes.

## [0.11.0] - 2026-12-30 (beta)

### Added
- **Updates from inside Spell.** A small "Update available" pill appears in the sidebar (amber and "Important update" for a critical one); it never opens a window or a sheet by itself. Click it for Sparkle's standard window: Install and Relaunch, Remind Me Later, Skip This Version. The first check runs 10 seconds after launch, then daily, and never while a sheet is open or within a minute after one. After an update a small "What's new" sheet shows the highlights once (a release with only fixes gets a one-line "Updated to" notice instead).
- Settings › General › **Updates**: check automatically, download and install automatically (off by default), Check Now with the last-checked time, and the version. The automatic-check switch is also in Settings › Privacy, and **Check for Updates…** is in the Spell menu.
- The first-launch question has a separate, ticked-by-default "Check for updates automatically" box (no install ID is sent; see docs/PRIVACY.md). Existing users get a one-time card in the sidebar and no check is made until they answer.
- A Homebrew install only checks and shows `brew upgrade --cask bentzi259/tap/spell` with a Copy button; the app never installs it.
- The pill stays put once shown (it no longer jumps with window focus), "Remind Me Later" returns after 24 hours without a relaunch, and with automatic install on the pill becomes "Restart to update". Homebrew's sheet has Copy and Copy and Open Terminal.
- scripts/release.sh refuses to build a version that has no section in this file.

## [0.10.2] - 2026-12-29 (beta)

### Changed
- Motion **Full** now stays Full on battery; only Low Power Mode or a hot Mac switch it to Calm, and Settings › Motion says so while it happens ("Now Calm: Low Power Mode is on").

### Fixed
- Waiting usage statistics older than 7 days were judged by the wall clock instead of the engine's clock (a test failed from 12-29 on; no effect on sending).

## [0.10.1] - 2026-12-29 (beta)

### Added
- **Remove the old Lucid.** If Lucid (Spell's former name) is still installed, Spell offers once to remove it: it quits Lucid, unregisters its helper, moves the app, its settings and its cache to the Trash, and, only if the old sudo-installed helper files exist, asks for your password to remove them. "Don't ask again" is remembered. If Lucid does not answer, it is kept, so no dead Login Items entry is left.

## [0.10.0] - 2026-12-28 (beta)

### Added
- Install with Homebrew: `brew install --cask bentzi259/tap/spell`.
- **Sample** (Process menu, row menu, inspector More, ⌥⌘S): looks at what an app or process of yours is doing for 3 seconds and saves the report in `~/Library/Logs/Spell/Samples`, with Reveal in Finder. Progress shows in the window title and the window stays usable. "Sample, then Force Quit" saves the report first.
- **Quit & Reopen** (⌥⌘R, apps only): asks the app to quit, waits up to 10 seconds, then opens it again. If it does not quit, Spell says so and does not force it.
- **Send Signal** under Process › Advanced and the row menu: HUP, INT, USR1, USR2 and TERM, each with a one-line explanation; only for your own processes, with the same refusals as Quit. HUP, INT and TERM ask first.
- Usage statistics gain three feature counters (`processSample`, `processRelaunch`, `processSignal`); see docs/PRIVACY.md.
- **Quit, Force Quit and Restart service for processes that belong to root or another user.** macOS asks for your administrator password for each action (lock icon in the menu and inspector); Spell runs one fixed command and refuses macOS's own processes, `launchd`, `kernel_task`, `WindowServer`, `loginwindow`, itself and its helper. A closed password dialog does nothing. The root helper stays read-only. New anonymous feature words `adminQuit`, `adminForceQuit`, `serviceRestart` (the relay must be updated first; see docs/PRIVACY.md).
- **Don't start at login** for your own background agents (the launch agents in `~/Library/LaunchAgents` and `/Library/LaunchAgents`). The inspector says "Started at login by <app> (<label>)" and what it does; one button stops it now and keeps it from starting at login, with no password. Never offered for Apple's own jobs or Spell itself. Settings › General › **Turned off by Spell** lists them with **Turn back on** and a link to Login Items; Spell checks on launch and hourly and says in that list when an agent turned itself back on. Two new usage-statistics feature names (`loginAgentOff`, `loginAgentOn`; no labels are sent).

### Fixed
- Usage statistics: one daily ping per day (it was one per launch), no longer lost when the first-launch answer comes after 30 seconds, and the helper state is no longer reported as "unknown" just because the window was hidden. Sends no longer wait for one hourly timer: a check every 15 minutes, after wake, when the network returns, and at the end of a back-off. An unreadable event no longer empties the queue; the relay keeps the valid events of a request.
- The picture watchdog no longer counts a main-thread hang or the same stall every second; a Cosmos picture without a display link is restarted. Enabling the helper no longer logs the normal "needs approval" step as an error.

### Changed
- Lucid is now **Spell**. New bundle ID: settings start fresh and the optional helper must be installed again (the old one can be removed with scripts/uninstall.sh --legacy).
- Force Quit has no keyboard shortcut any more (it was ⇧⌥⌘Q), so it cannot be hit by accident. Quit stays ⌥⌘Q.

## [0.9.1] - 2026-12-24 (beta)

### Added
- Speed test on the Network page: download, upload and responsiveness in plain words, with the previous result. Uses Apple's `networkQuality` and Apple's servers. Runs by itself when you open Network and the last test is over an hour old, and once a day in the background. Never on a hotspot or in Low Data Mode; off switch in Settings › Network.
- Optional anonymous **usage statistics** (Mac family, chip, macOS and Spell version, pages and features used, performance buckets, error-code counts) next to the problem reports. One first-launch question ("Share anonymously" / "Don't share") covers both; each has its own switch in Settings › Privacy, which also offers **Show what is sent** and **Reset install ID**. Fixed words and numbers only, a stable random install ID, capped at ~100 events a day, nothing sent before you answer. Stored in the EU. See [docs/PRIVACY.md](docs/PRIVACY.md).
- Relay: `POST /v1/events` (D1, EU jurisdiction, 90-day retention), a private token-protected stats endpoint and a Grafana dashboard (`relay/DASHBOARD.md`).
- `SpellLog`: one typed logging wrapper over `os.Logger` (subsystem `io.github.bentzi259.spell`); failures route through it and only their codes are counted.
- After a crash, Spell offers once per crash to open a pre-filled GitHub issue.

### Changed
- Settings is a standard tabbed window (General, Network, Helper, Privacy), with **Open Spell at login**. The smarter-process-name switches moved to Privacy.
- "No analytics" in the README and privacy notes is replaced with the optional, visible statistics described above.

### Fixed
- The stalled-picture watchdog no longer counts deliberate pauses (Calm at rest, Still motion) or a suspended app as stalls.
- Newer MacBooks are recognised by battery and fans in statistics (they showed as "other").
- The build number now changes with each release, so reports can tell builds apart.
- Settings › Helper shows the helper state right away instead of "Checking…".
- Storage: the disc labels no longer sit behind the rim.

## [0.9.0] - 2026-12-23 (beta)

First public beta.

### Added
- Native macOS 26 process and system monitor for Apple silicon: processes with plain-language explanations, CPU, GPU, memory, storage, battery, fans and temperatures.
- Optional read-only privileged helper for sensors that need root. The app works without it.
- Automatic problem reports (fixed numbers and labels only; asked once on first launch; can be turned off in Settings). See [docs/PRIVACY.md](docs/PRIVACY.md).
- `--dump-capabilities` to describe your Mac's sensors for bug reports.

### Known limitations
- The first open needs *Open Anyway* in System Settings › Privacy & Security.
- Sensor names are verified on a limited set of Macs; please report wrong or missing readings.

[Unreleased]: https://github.com/bentzi259/spell-activity-monitor/compare/v0.9.1...HEAD
[0.9.1]: https://github.com/bentzi259/spell-activity-monitor/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/bentzi259/spell-activity-monitor/releases/tag/v0.9.0
