import Foundation

/// Identity of the privileged helper, derived from the owning app's bundle id so
/// that Debug (`.dev`) and Release builds get fully isolated daemons/services and
/// never collide. For app bundle id `com.eliokit.nightcat` the helper id —
/// which doubles as its LaunchDaemon label, Mach service name, and the `.plist`
/// basename — is `com.eliokit.nightcat.helper`.
public enum NightCatHelper {
    /// Label / Mach service name for a given app bundle id.
    public static func label(appBundleID: String) -> String { "\(appBundleID).helper" }

    /// Env var the generated LaunchDaemon plist passes to the (bundle-less) helper
    /// executable so it knows which Mach service to listen on without relying on
    /// an embedded bundle id.
    public static let machLabelEnvKey = "NIGHTCAT_MACH_LABEL"

    /// Fallback used only if the app bundle id / env var is unavailable.
    public static let fallbackLabel = "com.eliokit.nightcat.helper"

    /// The app bundle id a helper label was derived from — the inverse of
    /// `label(appBundleID:)`.
    public static func appBundleID(fromLabel label: String) -> String {
        let suffix = ".helper"
        guard label.hasSuffix(suffix) else { return label }
        return String(label.dropLast(suffix.count))
    }

    /// The Apple Developer Team ID the app and helper are signed with.
    public static let teamID = "UAT3Y8UXCQ"

    /// Dot-version comparison used by the capability gates (`RepeatingWake
    /// .isHelperSupported`, `LockSchedule`). Components compare numerically
    /// with missing components read as 0 (`"0.2"` == `"0.2.0"`); anything
    /// unparsable — empty, garbage — fails closed, because the cost of
    /// guessing wrong is a dead daemon.
    public static func isVersion(_ version: String, atLeast minimum: String) -> Bool {
        guard let actual = components(of: version),
              let required = components(of: minimum)
        else { return false }
        for index in 0..<max(actual.count, required.count) {
            let a = index < actual.count ? actual[index] : 0
            let r = index < required.count ? required[index] : 0
            if a != r { return a > r }
        }
        return true
    }

    private static func components(of version: String) -> [Int]? {
        var parts: [Int] = []
        for token in version.split(separator: ".") {
            guard let n = Int(token) else { return nil }
            parts.append(n)
        }
        return parts.isEmpty ? nil : parts
    }

    /// What the helper's `version()` reports: the protocol generation this
    /// binary implements. Bump whenever a capability is added — the daemon
    /// self-reports this, and the app gates each new selector on its own
    /// capability-specific minimum (`RepeatingWake.minimumHelperVersion`,
    /// `LockSchedule.minimumHelperVersion`), so an old helper keeps every
    /// capability it actually has.
    public static let protocolVersion = "0.3.0"

    /// Code signing requirement the helper demands of anything connecting to it.
    ///
    /// The Mach service an `SMAppService` daemon registers is reachable by every
    /// process on the machine, and the listener used to accept all of them. So
    /// any program a user ran could ask a root daemon to hold their Mac awake
    /// indefinitely — on a laptop, in a bag, that is a heat and battery problem
    /// they'd have no way to attribute.
    ///
    /// The three clauses cover each other. `identifier` alone would admit any
    /// binary claiming the name; `anchor apple generic` alone would admit every
    /// Apple-signed app on the Mac; the team check alone would admit anything
    /// else we ever ship. Together they mean this app, signed by us.
    ///
    /// `anchor apple generic` is satisfied by Developer ID and Apple Development
    /// certificates alike, so a locally-built `.dev` app passes exactly as a
    /// released one does.
    public static func codeSigningRequirement(appBundleID: String) -> String {
        """
        identifier "\(appBundleID)" \
        and anchor apple generic \
        and certificate leaf[subject.OU] = "\(teamID)"
        """
    }
}

/// XPC interface implemented by the root helper and called by the app.
///
/// The helper runs as root (installed via `SMAppService`), so it can flip the
/// `SleepDisabled` flag without an admin prompt. A heartbeat watchdog inside the
/// helper auto-restores normal sleep if the app stops checking in — so the Mac
/// can never get stuck awake if the app crashes or is force-quit.
///
/// `setRepeatingWake` is the one deliberate exception to "nothing here
/// outlives the call": it writes a *persistent* system wake event that no
/// watchdog bounds and nothing cleans up automatically — by design, so a wake
/// survives the app not running. Deleting the app with the schedule on leaves
/// the event; removing it is one manual `pmset repeat cancel`.
@objc public protocol NightCatHelperProtocol {
    /// Enable/disable lid-close sleep prevention. reply: (success, errorMessage?).
    func setKeepAwake(_ enabled: Bool, withReply reply: @escaping (Bool, String?) -> Void)

    /// Read the current SleepDisabled flag. reply: (enabled).
    func getState(withReply reply: @escaping (Bool) -> Void)

    /// Heartbeat from the app; resets the watchdog timer.
    func heartbeat(withReply reply: @escaping (Bool) -> Void)

    /// Helper version string, for a connection sanity check.
    func version(withReply reply: @escaping (String) -> Void)

    /// Set or clear the system-wide repeating wake event (`pmset repeat wake`),
    /// so a sleeping Mac wakes when a schedule window begins. `weekdayMask` is
    /// the Calendar weekday bitmask (1 = Sunday … 7 = Saturday);
    /// `minutes` is the wake time-of-day, minutes since midnight (0..<1440);
    /// `enabled == false` cancels all repeating events. Helpers before 0.2.0 do
    /// not implement this — callers must check `version` first, because
    /// dispatching an unknown selector crashes the daemon.
    /// reply: (success, errorMessage?).
    func setRepeatingWake(_ weekdayMask: Int, minutes: Int, enabled: Bool,
                          withReply reply: @escaping (Bool, String?) -> Void)

    /// Write the system-wide display-off timer (`pmset -a displaysleep N`,
    /// 系统设置里的「关闭显示器时间」). `minutes` must be inside
    /// `LockSchedule.minutesDomain`. Helpers before 0.3.0 do not implement
    /// this — callers must check `version` first, because dispatching an
    /// unknown selector crashes the daemon.
    /// reply: (success, errorMessage?).
    func setDisplaySleep(_ minutes: Int,
                         withReply reply: @escaping (Bool, String?) -> Void)
}
