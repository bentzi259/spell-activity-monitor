import Foundation

/// Small pure rules behind the statistics, kept apart from the app so tests can check them.

/// How this launch started. Only the launch-time metric differs; nothing else about the launch is sent.
public enum LaunchContext: Equatable, Sendable {
    case normal, first, login

    public var metric: Telemetry.PerfMetric {
        switch self { case .normal: .launchTime; case .first: .launchTimeFirst; case .login: .launchTimeLogin }
    }

    /// The first launch after an install or upgrade (a different version than the last run) wins over "login": it is the slow one
    /// (first-run checks, a cold cache) and the one worth telling apart. Without a stored previous version it is an install.
    public static func classify(previousVersion: String?, currentVersion: String, launchedAtLogin: Bool) -> LaunchContext {
        if previousVersion != currentVersion { return .first }
        return launchedAtLogin ? .login : .normal
    }

    /// Fallback when macOS does not say it launched Spell as a login item: the process began within `window` seconds of boot, and the
    /// "Open at login" item is on (a Mac that was just switched on and opens Spell by itself).
    public static func looksLikeLoginLaunch(secondsSinceBoot: TimeInterval, loginItemOn: Bool, window: TimeInterval = 180) -> Bool {
        loginItemOn && secondsSinceBoot >= 0 && secondsSinceBoot <= window
    }
}

/// When the root helper invitation may be shown. The helper is optional; the invitation is a single quiet sheet, never a nag:
/// the first time, and once more after an upgrade (a new version may be the moment the user is ready), never after "Don't ask again".
public enum HelperInvitePolicy {
    public static let maxInvites = 2

    public static func shouldShow(helperNotRegistered: Bool, canRegister: Bool, declinedForever: Bool,
                                  invitesShown: Int, lastInvitedVersion: String?, currentVersion: String) -> Bool {
        guard helperNotRegistered, canRegister, !declinedForever, invitesShown < maxInvites else { return false }
        if invitesShown == 0 { return true }
        return lastInvitedVersion != currentVersion   // the one re-offer: only on a version other than the last invitation's
    }
}

public extension Telemetry {
    /// Which picture a stalled host belongs to, from the host's type name (the watchdog reports a type name, never anything typed or shown).
    /// The Overview picture is one host class for all four styles, so a name that says nothing falls back to the picture now selected.
    static func picture(forOwner typeName: String, current: Picture) -> Picture {
        let n = typeName.lowercased()
        if n.contains("vitals") { return .holographicVitals }
        if n.contains("instruments") { return .glassInstruments }
        if n.contains("cloud") { return .processCloud }
        if n.contains("cosmos") { return .neuralCosmos }
        return current
    }
}
