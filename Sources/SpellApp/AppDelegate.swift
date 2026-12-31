import AppKit
import SpellDesign
import SpellCore
import SpellInsight
import SpellPanels
import SpellHelperKit
import SpellShared
import SpellReports

/// The only place that builds the privileged (root helper) data source: the helper client when this
/// is the installed app bundle (the helper answers only that path), else nil.
func makePrivilegedSource() -> (any PrivilegedSource)? {
    if MachineProfile.active?.helperAvailable == false { return nil }   // SPELL_MACHINE=nohelper: a Mac where the helper is not installed
    let source = PrivilegedSourceFactory.make()
    // At a 2 s tick every tick asks the helper (prefetch at age 1.5 s). Wait up to freshWait for that
    // answer instead of showing the previous one: else root processes would lag the others by one tick.
    if let c = source as? HelperClient, Cadence.tickSeconds >= 1.5 { c.reuseAge = c.prefetchAge }
    return source
}

/// main.swift creates this with `AppDelegate()`.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private var shell: ShellController?
    private var liveCheck: UpdateLiveCheck?
    private var sampler: Sampler?
    private var loop: Task<Void, Never>?
    private let env = ProcessInfo.processInfo.environment
    /// Test hooks keep sampling even when macOS reports the window as occluded (display off, other Space).
    /// SPELL_ALWAYS_SAMPLE=1 (long-run test) samples even when the window is hidden, without other test behaviour.
    private var testHooks: Bool { env["SPELL_EXPAND_ALL"] != nil || env["SPELL_SNAPSHOT"] != nil || env["SPELL_ALWAYS_SAMPLE"] == "1" }

    override init() { super.init() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        TelemetryController.shared.captureLaunchContext()
        PerfLog.start()
        ProcessActionUI.onEvent = { event in
            switch event {
            case .sampled: TelemetryController.shared.feature(.processSample)
            case .relaunched: TelemetryController.shared.feature(.processRelaunch)
            case .signalled: TelemetryController.shared.feature(.processSignal)
            case .failed(let what): SpellLog.warning(.processActionFailed, in: .app, what)
            case .claudeOpened: TelemetryController.shared.feature(.claudeDrilldownOpened)
            case .leftoversQuit: TelemetryController.shared.feature(.claudeLeftoversQuit)
            }
        }
        GPUHold.startMonitoring()
        HeroPrewarm.start()
        ProcessTableController.heroFactory = { $0 == .energy ? EnergyTableHero() : MNHeroes.pane($0) ?? APHeroes.pane($0) }
        // View > Appearance (System by default); SPELL_APPEARANCE=system|dark|light overrides it for test runs.
        AppearanceSetting.apply()
        MotionSetting.watchSystemOptions()

        // Measurement hooks (off by default): SPELL_SOURCES_OFF=network,power,... drops sampler sources;
        // SPELL_NO_HELPER=1 samples without the root helper.
        var sources = SamplerSources.all
        let named: [String: SamplerSources] = ["gpu": .gpu, "network": .network, "details": .details, "cpuHost": .cpuHost,
                                               "power": .power, "smc": .smc, "hid": .hid, "history": .history, "battery": .battery, "fans": .fans]
        for k in (env["SPELL_SOURCES_OFF"] ?? "").split(separator: ",") { if let o = named[String(k)] { sources.remove(o) } }
        let sampler = Sampler(privileged: env["SPELL_NO_HELPER"] == "1" ? nil : makePrivilegedSource(), sources: sources)
        self.sampler = sampler
        let series: any SeriesSource = sampler
        let shell = ShellController(expandAll: env["SPELL_EXPAND_ALL"] == "1", series: series)
        self.shell = shell
        // Chip watts (IOReport) and the hottest sensor are on the Overview only: read them only there.
        let demand: @MainActor (ViewKind) -> Void = { kind in
            let d = PageDemand.sources(for: kind)
            Task { await sampler.setDemand(d) }
            // docker stats and code --status run only while a page that can show them is open
            IdentityStore.shared.setHeavyPageVisible(kind == .memory || kind == .apps || kind == .processes)
        }
        // SPELL_IDENTITY=off: no identity providers (A/B cost measurements).
        if env["SPELL_IDENTITY"] != "off" { IdentityStore.shared.start() }
        shell.onViewChange = demand
        shell.onFocusChange = { pids in Task { await sampler.setFocus(pids) } }
        demand(shell.currentKind)
        buildMenu()
        LoginAgentWatcher.shared.start()
        if let v = env["SPELL_VIEW"], let kind = ViewKind(rawValue: v) { shell.show(kind) }
        // Test hook: SPELL_SIZE=WxH sets the window size (page-height shots).
        if env["SPELL_SIZE"] == "min" {
            // SPELL_SIZE=min: the smallest window the user can drag to (window.minSize is a frame size).
            shell.window.setContentSize(shell.window.contentRect(forFrameRect: NSRect(origin: .zero, size: shell.window.minSize)).size)
        } else if let z = env["SPELL_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), z.count == 2 {
            shell.window.setContentSize(NSSize(width: z[0], height: z[1]))
        }
        // Measurement hook: SPELL_VIEW_THEN=<view>@<seconds>[,<view>@<seconds>...] switches page at those times.
        for step in (env["SPELL_VIEW_THEN"] ?? "").split(separator: ",") {
            let t = step.split(separator: "@")
            if t.count == 2, let k = ViewKind(rawValue: String(t[0])), let d = Double(t[1]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak shell] in shell?.show(k) }
            }
        }
        if let c = env["SPELL_COLLAPSE"] { shell.collapse(c) }
        shell.window.center()
        // Test hook: SPELL_FRONT=<n> (SPELL_SNAPSHOT implies 0) floats the window on the current Space, also
        // over a full-screen app, shifted n x 60 pt so parallel runs stay partly visible. A window on another
        // Space is not drawn: its snapshot comes out blank and the sampler pauses. The window never becomes
        // key and lets clicks through, so it does not take keystrokes or clicks from the app in use.
        if let f = env["SPELL_FRONT"] ?? (env["SPELL_SNAPSHOT"] != nil ? "0" : nil), let n = Double(f) {
            // Only an accessory app (no Dock icon) may put a window on another app's full-screen Space.
            NSApp.setActivationPolicy(.accessory)
            let w = shell.window
            w.collectionBehavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary])
            w.level = .floating
            w.ignoresMouseEvents = env["SPELL_PERF_MOUSE"] != "1"   // SPELL_PERF_MOUSE=1: measurement runs move the pointer over the picture
            var o = w.frame.origin; o.x += n * 60; o.y -= n * 40; w.setFrameOrigin(o)
            if env["SPELL_INVISIBLE"] == "1" { w.alphaValue = 0 } else if env["SPELL_INVISIBLE"] == "3" { w.orderFrontRegardless(); var f = w.frame; f.origin = NSPoint(x: 9000, y: 9000); w.setFrame(f, display: true)
                // ordering front clamped the window to this Mac's screen; off every screen it can be any size again (SPELL_SIZE=WxH larger than the display)
                if let z = env["SPELL_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), z.count == 2 { w.setContentSize(NSSize(width: z[0], height: z[1])) } }  // 3: fully drawn but far off every screen
            else if env["SPELL_INVISIBLE"] == "2" { w.alphaValue = 0.004 }  // 2: near-invisible but still captured   // measurement: on screen for the system (not occluded) but never seen
            w.orderFrontRegardless()
            if env["SPELL_PERF_MOUSE"] == "1" { NSApp.activate(); w.makeKey() }   // hover tracking needs a key window
        } else {
            shell.window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        // Hidden window: its heroes release their GPU state after a few seconds; hand the freed heap pages back too.
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: shell.window, queue: .main) { n in
            if let w = n.object as? NSWindow, !w.occlusionState.contains(.visible) { MemoryRelief.trimSoon(); DispatchQueue.main.asyncAfter(deadline: .now() + 4) { MemoryRelief.trimSoon() } }
        }
        if Diagnostics.enabled, let f = env["SPELL_SPEED_FAKE"], !f.isEmpty {
            if f == "1" || f == "testing" || f == "failed" { SpeedTestController.shared.useSampleResults() }
            if f != "1" { SpeedTestController.shared.useSampleState(f) }
        }   // test hook: sample results, no test
        SpeedTestController.shared.start()   // the daily test: never in diagnostics runs
        startSampling(sampler)
        // A Mac that cannot report sensors (a VM): say so once. Not in test-hook runs (no sheet over a snapshot).
        if !testHooks && env["SPELL_FRONT"] == nil && env["SPELL_SNAP_DIR"] == nil { LaunchCheck.showIfNeeded(on: shell.window) }

        // Anonymous problem reports: crash-file scan, own events, and the one-click first-launch question (a sheet on the window).
        ReportsController.shared.start(window: shell.window, forceSheet: env["SPELL_SHOW_CONSENT"] == "1")
        // One-time offer to remove the old Lucid (after the consent sheet; never in diagnostics or test-hook runs).
        if !Diagnostics.enabled && !testHooks && env["SPELL_FRONT"] == nil && env["SPELL_SNAP_DIR"] == nil { LegacyLucidOffer.showAfterConsent(on: shell.window) }
        // One quiet question about the optional helper (first time, and once after an upgrade); same quiet-run rule.
        if !Diagnostics.enabled && !testHooks && env["SPELL_FRONT"] == nil && env["SPELL_SNAP_DIR"] == nil { HelperInvite.scheduleWhenQuiet(window: shell.window, health: { [weak self] in self?.shell?.helperHealth ?? .unknown }) }
        // In-app updates: the first check runs 10 s after launch and only with consent; never in diagnostics or test-hook runs, and a
        // Homebrew install is only told, never updated by the app. The sidebar pill, the sheets and the quiet rules are in Update/.
        // SPELL_UPDATE_LIVE=1 (diagnostics): the real update flow runs in a test copy (see UpdateLiveCheck.swift).
        let live = Diagnostics.enabled && env["SPELL_UPDATE_LIVE"] == "1"
        let quietRun = !live && (testHooks || env["SPELL_FRONT"] != nil || env["SPELL_SNAP_DIR"] != nil)
        Updater.shared.configure(diagnostics: Diagnostics.enabled && !live, testHooks: quietRun)
        Updater.shared.scheduleLaunchChecks()
        UpdateCoordinator.shared.helperHealth = { [weak self] in self?.shell?.helperHealth ?? .unknown }
        UpdateCoordinator.shared.start(window: shell.window, banner: shell.updateBanner, quietRun: (Diagnostics.enabled && !live) || quietRun, keyOverride: live)
        if live { let c = UpdateLiveCheck(logPath: env["SPELL_UPDATE_LOG"], banner: shell.updateBanner, main: shell.window); liveCheck = c; c.start() }
        if Diagnostics.enabled, let ui = env["SPELL_UPDATE_UI"], !ui.isEmpty {   // test hook: force one update UI state (pill, critical, brew, whatsnew, notice, card)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { UpdateCoordinator.shared.applyHook(ui) }
        }
        Updater.shared.runDebugCheckIfRequested(env: env, diagnostics: Diagnostics.enabled)   // hidden: SPELL_UPDATE_CHECK=1 with the diagnostics switch
        if let o = env["SPELL_OPEN_SETTINGS"], !o.isEmpty { openSettings(tab: SettingsTab(rawValue: o)) }   // test hook (diagnostics only)

        if let q = env["SPELL_FILTER"] { shell.setSearch(q) }
        // Measurement hook: SPELL_ORDER=out@<s>,front@<s>... hides / shows the window (occlusion: the heroes pause, then release after 30 s).
        for step in (env["SPELL_ORDER"] ?? "").split(separator: ",") {
            let t = step.split(separator: "@")
            if t.count == 2, let d = Double(t[1]) {
                let out = t[0] == "out"
                DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                    guard let w = self?.shell?.window else { return }
                    if out { self?.savedOrigin = w.frame.origin; w.setFrameOrigin(NSPoint(x: 9000, y: 9000)) } else { w.setFrameOrigin(self?.savedOrigin ?? NSPoint(x: 100, y: 100)); w.orderFrontRegardless() }
                }
            }
        }
        // Measurement hook: SPELL_SNAP_SERIES=<seconds>[,<seconds>...] with SPELL_SNAP_DIR writes <dir>/<n>.png at those times (return-render checks).
        if let rawDir = env["SPELL_SNAP_DIR"], let dir = SafeOutput.checked(rawDir + "/x", for: "SPELL_SNAP_DIR").map({ ($0 as NSString).deletingLastPathComponent }) {
            for (i, d) in (env["SPELL_SNAP_SERIES"] ?? "").split(separator: ",").compactMap({ Double($0) }).enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.writeSnapshot(to: "\(dir)/\(i).png") }
            }
        }
        if let raw = env["SPELL_SNAPSHOT"], let path = SafeOutput.checked(raw, for: "SPELL_SNAPSHOT") {
            Task { [weak self] in
                let delay = Double(self?.env["SPELL_SNAPSHOT_DELAY"] ?? "") ?? 5
                try? await Task.sleep(for: .seconds(delay))
                if let name = self?.env["SPELL_SELECT"] {
                    self?.shell?.selectByName(name)
                    try? await Task.sleep(for: .seconds(Double(self?.env["SPELL_SELECT_WAIT"] ?? "") ?? 1.5))
                }
                if let which = self?.env["SPELL_CLAUDE_SHEET"], ClaudeFixture.enabled {
                    self?.shell?.openClaudeSheet(which)
                    try? await Task.sleep(for: .seconds(1))
                }
                if self?.env["SPELL_DIAGNOSE"] == "1" {
                    self?.shell?.diagnoseClicked(nil)
                    try? await Task.sleep(for: .seconds(1))
                }
                self?.writeSnapshot(to: path)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { BatteryModel.shared.save(); TelemetryController.shared.flushAtQuit() }

    private func startSampling(_ sampler: Sampler) {
        let hooks = testHooks
        // Measurement hook: SPELL_NO_APPLY=1 samples but never touches the UI (cost of the sampler alone).
        let noApply = env["SPELL_NO_APPLY"] == "1"
        loop = Task(priority: .utility) { [weak self] in
            _ = await sampler.sample()                       // primer: fills caches, no rates yet
            try? await Task.sleep(for: .milliseconds(300))
            let clock = ContinuousClock()
            var tick = 0
            let diagnoseEvery = Cadence.ticks(every: 3)
            // While the window is hidden only the battery is read (about 0.07 ms): history, events and chargers go on.
            let hiddenBattery = BatterySource()
            while !Task.isCancelled {
                let started = clock.now
                guard let self else { return }
                // A hidden window needs no updates; deltas just span a longer interval.
                if hooks || (self.shell?.window.occlusionState.contains(.visible) ?? true) {
                    let p0 = Prof.on ? Prof.procNs() : 0
                    let snap = await sampler.sample()
                    ReportsController.shared.observe(snap.system)
                    if Prof.on { Prof.add("sample(process cpu)", Prof.procNs() &- p0) }
                    if !noApply { self.shell?.apply(snap) }
                    if tick % diagnoseEvery == 0 {
                        // Diagnosis about every 3 s (every 2nd tick at 2 s), off the main thread.
                        let found = await Task.detached(priority: .utility) { () -> [Finding] in
                            let t = Prof.threadNs(); let f = Diagnosis.run(snap)
                            if Prof.on { let d = Prof.threadNs() &- t; Task { @MainActor in Prof.add("diagnosis", d) } }
                            return f
                        }.value
                        if !Self.skipCard {
                            Prof.time("setFindings") { self.shell?.setFindings(found) }
                        }
                    }
                    Prof.tick()
                    tick += 1
                } else if let hiddenBattery {
                    var b = hiddenBattery.read()
                    b?.healthPercent = BatteryHealthReader.shared.current()
                    BatteryModel.shared.ingestBatteryOnly(b)
                }
                try? await Task.sleep(until: started + .seconds(Cadence.tickSeconds), tolerance: .seconds(Cadence.tickSeconds * 0.1), clock: clock)
            }
        }
    }

    /// SPELL_SKIP=card (measuring only): findings are not shown. Read once.
    private static let skipCard = (ProcessInfo.processInfo.environment["SPELL_SKIP"] ?? "").contains("card")
    private var savedOrigin: NSPoint?
    private func writeSnapshot(to path: String) {
        shell?.refreshVisible()
        // Real capture of our own window (glass included); SPELL_SNAPSHOT_METHOD=cache forces the old cacheDisplay path.
        var png: Data? = nil
        if env["SPELL_SNAPSHOT_METHOD"] != "cache", let w = shell?.window { png = WindowCapture.png(of: w) }
        // SPELL_SNAPSHOT_WINDOW=sheet|settings captures the sheet on the main window or the Settings window instead (diagnostics only).
        if let which = env["SPELL_SNAPSHOT_WINDOW"], let target = which == "sheet" ? shell?.window.attachedSheet : which == "settings" ? settingsWindow?.window : nil {
            png = WindowCapture.png(of: target)
            // A locked screen composites nothing (the capture comes back all transparent): draw the content view instead (no glass).
            if env["SPELL_SNAPSHOT_METHOD"] == "cache", let v = target.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep); png = rep.representation(using: .png, properties: [:])
            }
        }
        if png == nil { png = shell?.snapshotPNG() }
        let ok = (try? png?.write(to: URL(fileURLWithPath: path))) != nil
        print("SPELL_SNAPSHOT written=\(ok) path=\(path) \(shell?.statsLine ?? "")")
        fflush(stdout)
    }

    // MARK: menu

    private func buildMenu() {
        guard let shell else { return }
        let main = NSMenu()

        func item(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) {
            let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
            it.keyEquivalentModifierMask = key.isEmpty ? [] : mods
            it.target = target
            menu.addItem(it)
        }
        func submenu(_ title: String) -> NSMenu {
            let host = NSMenuItem(); main.addItem(host)
            let m = NSMenu(title: title); host.submenu = m
            return m
        }

        let app = submenu("Spell")
        item(app, "About Spell", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        item(app, UpdateCopy.menuCheck, #selector(checkForUpdates(_:)), target: self)   // no shortcut: like the system apps
        app.addItem(.separator())
        item(app, "Settings\u{2026}", #selector(openSettings(_:)), ",", target: self)
        app.addItem(.separator())
        item(app, "Hide Spell", #selector(NSApplication.hide(_:)), "h")
        item(app, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        app.addItem(.separator())
        item(app, "Quit Spell", #selector(NSApplication.terminate(_:)), "q")

        // ⌘W closes the front window (Settings or the main window; closing the main window quits, see applicationShouldTerminateAfterLastWindowClosed)
        let file = submenu("File")
        item(file, "Close", #selector(NSWindow.performClose(_:)), "w")

        let edit = submenu("Edit")
        item(edit, "Copy", #selector(NSText.copy(_:)), "c")
        item(edit, "Select All", #selector(NSText.selectAll(_:)), "a")
        edit.addItem(.separator())
        item(edit, "Find", #selector(ShellController.focusSearch(_:)), "f", target: shell)

        let view = submenu("View")
        for (i, k) in ViewKind.allCases.enumerated() {
            if !k.isAvailable(hasBattery: BatteryModel.machineHasBattery, hasFans: FanProbe.machineHasFans) { continue }
            let it = NSMenuItem(title: k.title, action: #selector(goToPage(_:)), keyEquivalent: k.shortcut)
            it.target = self
            it.tag = i
            view.addItem(it)
        }
        view.addItem(.separator())
        let motionItem = NSMenuItem(title: "Motion", action: nil, keyEquivalent: "")
        let motionMenu = NSMenu(title: "Motion")
        motionMenu.delegate = self
        for m in MotionSetting.allCases {
            let it = NSMenuItem(title: m.title, action: #selector(setMotion(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = m.rawValue
            motionMenu.addItem(it)
        }
        motionItem.submenu = motionMenu
        view.addItem(motionItem)
        let picItem = NSMenuItem(title: "Overview Picture", action: nil, keyEquivalent: "")
        let picMenu = NSMenu(title: "Overview Picture")
        for p in OverviewPicture.allCases {
            let it = NSMenuItem(title: p.title, action: #selector(setPicture(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = p.rawValue
            picMenu.addItem(it)
        }
        picItem.submenu = picMenu
        view.addItem(picItem)
        let lookItem = NSMenuItem(title: "Appearance", action: nil, keyEquivalent: "")
        let lookMenu = NSMenu(title: "Appearance")
        for a in AppearanceSetting.allCases {
            let it = NSMenuItem(title: a.title, action: #selector(setAppearance(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = a.rawValue
            lookMenu.addItem(it)
        }
        lookItem.submenu = lookMenu
        view.addItem(lookItem)
        view.addItem(.separator())
        item(view, "Show/Hide Sidebar", #selector(ShellController.toggleSidebar(_:)), "s", [.command, .control], target: shell)
        item(view, "Show/Hide Inspector", #selector(ShellController.toggleInspector(_:)), "i", [.command, .option], target: shell)
        view.addItem(.separator())
        item(view, "Why Is My Mac Slow?", #selector(ShellController.diagnoseClicked(_:)), "d", [.command, .shift], target: shell)

        let go = submenu("Go")
        item(go, "Back", #selector(ShellController.goBack(_:)), "[", target: shell)
        item(go, "Forward", #selector(ShellController.goForward(_:)), "]", target: shell)

        let proc = submenu("Process")
        item(proc, "Quit Process", #selector(ShellController.quitSelected(_:)), "q", [.command, .option], target: shell)
        item(proc, "Quit & Reopen", #selector(ShellController.relaunchSelected(_:)), "r", [.command, .option], target: shell)
        item(proc, "Force Quit Process", #selector(ShellController.forceQuitSelected(_:)), target: shell)   // no shortcut on purpose
        proc.addItem(.separator())
        item(proc, "Sample Process", #selector(ShellController.sampleSelected(_:)), "s", [.command, .option], target: shell)
        item(proc, "Sample, then Force Quit\u{2026}", #selector(ShellController.sampleThenForceQuitSelected(_:)), target: shell)
        proc.addItem(.separator())
        let advanced = NSMenuItem(title: "Advanced", action: nil, keyEquivalent: "")
        let advancedMenu = NSMenu(title: "Advanced")
        let signalItem = NSMenuItem(title: "Send Signal", action: nil, keyEquivalent: "")
        signalItem.submenu = ProcessActionUI.signalMenu(target: shell, action: #selector(ShellController.sendSignalSelected(_:)), enabled: true, reason: nil)
        advancedMenu.addItem(signalItem)
        advanced.submenu = advancedMenu
        proc.addItem(advanced)

        let win = submenu("Window")
        item(win, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        item(win, "Zoom", #selector(NSWindow.performZoom(_:)))
        NSApp.windowsMenu = win

        let help = submenu("Help")
        item(help, "Report a Problem\u{2026}", #selector(reportAProblem(_:)), target: self)
        item(help, "Copy Diagnostics", #selector(copyDiagnostics(_:)), target: self)
        NSApp.helpMenu = help

        NSApp.mainMenu = main
    }

    @objc private func reportAProblem(_ sender: Any?) { ReportsController.shared.reportAProblem() }
    @objc private func copyDiagnostics(_ sender: Any?) { ReportsController.shared.copyDiagnostics() }

    private var settingsWindow: SettingsWindow?
    @objc private func openSettings(_ sender: Any?) { openSettings(tab: nil) }
    @objc private func checkForUpdates(_ sender: Any?) { UpdateCoordinator.shared.checkNow(from: NSApp.keyWindow) }
    private func openSettings(tab: SettingsTab?) {
        TelemetryController.shared.settingsOpened()
        if settingsWindow == nil { settingsWindow = SettingsWindow(helperHealth: { [weak self] in self?.shell?.helperHealth ?? .unknown }) }
        // SPELL_SNAPSHOT_WINDOW=settings (diagnostics): the window is drawn far off every screen so a shot never covers the user's work.
        settingsWindow?.show(tab: tab, offscreen: env["SPELL_SNAPSHOT_WINDOW"] == "settings")
    }

    @objc private func setMotion(_ sender: NSMenuItem) {
        if let r = sender.representedObject as? String, let m = MotionSetting(rawValue: r) { MotionSetting.current = m }
    }

    /// The Motion menu says why its choices are off while Reduce Motion is on.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Motion" else { return }
        while let first = menu.items.first, first.tag == 999 { menu.removeItem(first) }
        guard MotionSetting.reduceMotion else { return }
        let note = NSMenuItem(title: "Reduce Motion is on (System Settings): Still", action: nil, keyEquivalent: "")
        note.tag = 999
        let sep = NSMenuItem.separator(); sep.tag = 999
        menu.insertItem(sep, at: 0); menu.insertItem(note, at: 0)
    }

    @objc private func setPicture(_ sender: NSMenuItem) {
        OverviewPicture.current = OverviewPicture.resolve(sender.representedObject as? String)
    }

    @objc private func setAppearance(_ sender: NSMenuItem) {
        if let r = sender.representedObject as? String, let a = AppearanceSetting(rawValue: r) { AppearanceSetting.current = a }
    }

    @objc private func goToPage(_ sender: NSMenuItem) {
        guard sender.tag < ViewKind.allCases.count else { return }
        shell?.show(ViewKind.allCases[sender.tag])
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let shell else { return true }
        if item.action == #selector(checkForUpdates(_:)) {
            let can = Updater.shared.canCheck
            item.title = can ? UpdateCopy.menuCheck : UpdateCopy.menuChecking
            return can
        }
        if item.action == #selector(setMotion(_:)) {
            // Reduce Motion (System Settings > Accessibility > Display) forces Still: the choices are disabled and say so.
            let reduce = MotionSetting.reduceMotion
            item.state = (item.representedObject as? String) == MotionSetting.effective.rawValue ? .on : .off
            item.toolTip = reduce ? "Reduce Motion is on in System Settings, so the app stays Still." : nil
            return !reduce
        }
        if item.action == #selector(setPicture(_:)) {
            item.state = (item.representedObject as? String) == OverviewPicture.current.rawValue ? .on : .off
            return true
        }
        if item.action == #selector(setAppearance(_:)) {
            item.state = (item.representedObject as? String) == AppearanceSetting.current.rawValue ? .on : .off
            return true
        }
        return true
    }
}
