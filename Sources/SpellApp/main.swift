import AppKit
import SpellHelperKit
import SpellShared
import SpellCore

// Debug and test hooks (SPELL_* environment variables, probe options) work only with the diagnostics switch
// (see SpellShared/Diagnostics.swift). Without it every SPELL_* variable is removed here, before any other code
// reads the environment, so no hook anywhere in the app can be reached from the outside.
let diagnosticsOn = Diagnostics.enabled
if !diagnosticsOn { Diagnostics.scrubEnvironment() }
// Diagnostics only: hook variables kept in the `diagnosticsEnv` default (a dictionary) are added to the environment, so a copy that Sparkle
// relaunches (no environment of its own) keeps the same hooks. The end-to-end update test uses it in its own bundle-ID domain.
if diagnosticsOn, let extra = UserDefaults.standard.dictionary(forKey: "diagnosticsEnv") as? [String: String] {
    for (k, v) in extra where k.hasPrefix("SPELL_") { setenv(k, v, 0) }
}

// Command-line options: --dump-capabilities, --helper-status and --unregister-helper are public;
// the rest need diagnostics. They run inside the app binary because SMAppService needs the bundle
// and the helper accepts only the installed app.
let arguments = CommandLine.arguments
let refused = Diagnostics.refusedOptions(in: arguments, enabled: diagnosticsOn)
if !refused.isEmpty {
    FileHandle.standardError.write(Data("Spell: \(refused.joined(separator: " ")) needs diagnostics: set SPELL_DIAGNOSTICS=1.\n".utf8))
    exit(2)
}
if arguments.contains("--helper-status") {
    print(HelperInstaller.statusText())
    exit(0)
}
if arguments.contains("--register-helper") {
    do {
        try HelperInstaller.register()
        print("register: ok")
    } catch {
        print("register: \(error)")
    }
    print("status: \(HelperInstaller.statusText())")
    exit(0)
}

if arguments.contains("--unregister-helper") {
    do { try HelperInstaller.unregister(); print("unregister: ok") } catch { print("unregister: \(error)") }
    print("status: \(HelperInstaller.statusText())")
    exit(0)
}
if arguments.contains("--open-login-items") {
    HelperInstaller.openSystemSettings()
    exit(0)
}
// Read-only: prints what this Mac offers the app (see SpellCore/Capabilities.swift). SPELL_MACHINE=<profile> shows a test profile.
if arguments.contains("--dump-capabilities") {
    print(Capabilities.current().json())
    exit(0)
}
if arguments.contains("--engine-check") {
    Task {
        await runEngineCheck()
        exit(0)
    }
    dispatchMain()
}
if arguments.contains("--helper-ping") || arguments.contains("--helper-sample") || arguments.contains("--helper-compare") {
    Task {
        await runHelperHook(arguments)
        exit(0)
    }
    dispatchMain()
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
