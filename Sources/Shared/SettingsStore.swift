import Foundation

/// Persists SafetySettings in UserDefaults. Returns `.default` until the user
/// has saved at least once (so first launch uses sane defaults, not zeros).
public struct SettingsStore {
    private let defaults: UserDefaults

    private enum Key {
        static let lowBattery   = "lowBatteryThreshold"
        static let onlyCharging = "onlyWhileCharging"
        static let pauseThermal = "pauseOnHighThermal"
        static let thermalPolicy = "thermalPolicy"
        static let restoreLid  = "restoreLidTierOnLaunch"
        static let seeded       = "settingsSeeded"
        static let autoOff      = "autoOffMinutes"
        static let onboarded    = "onboardingComplete"
        static let resumeOnboarding = "resumeOnboarding"
        static let helperBuild  = "lastRegisteredHelperBuild"
        static let licenseKey   = "LicenseKey"
        static let licensedEmail = "LicensedEmail"
        static let keepAliveEnabled  = "networkKeepAliveEnabled"
        static let keepAliveMinutes  = "networkKeepAliveIntervalMinutes"
        static let scheduleEnabled   = "weeklyScheduleEnabled"
        static let scheduleWeekdays  = "weeklyScheduleWeekdays"
        static let scheduleStart     = "weeklyScheduleStartMinute"
        static let scheduleEnd       = "weeklyScheduleEndMinute"
        static let scheduleHandled   = "weeklyScheduleHandledWindowStart"
        static let believedWakeState = "believedRepeatingWakeState"
        static let lidDisplaySleepGrace = "lidDisplaySleepGraceMinutes"
        static let lidDimEnabled = "lidDimEnabled"
        static let lidDimBaseline = "lidDimBaselineBrightness"
        static let lockScheduleEnabled = "lockScheduleEnabled"
        static let lockScheduleRules  = "lockScheduleRules"
        static let lockBaseline       = "lockBaselineDisplaySleepMinutes"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> SafetySettings {
        guard defaults.bool(forKey: Key.seeded) else { return .default }
        // `bool(forKey:)` is false when the key is absent, so an install from
        // before a boolean setting existed falls back to off on its own.
        // Thermal policy: read the new enum key; fall back to a one-shot
        // migration from the old boolean (absent → default). The old key is
        // left in place and simply stops being consulted once the new one
        // is written by the next save.
        let thermal: ThermalPolicy
        if let raw = defaults.string(forKey: Key.thermalPolicy), let p = ThermalPolicy(rawValue: raw) {
            thermal = p
        } else if defaults.object(forKey: Key.pauseThermal) != nil {
            thermal = defaults.bool(forKey: Key.pauseThermal) ? .pause : .ignore
        } else {
            thermal = .pause
        }
        return SafetySettings(
            lowBatteryThreshold: defaults.integer(forKey: Key.lowBattery),
            onlyWhileCharging: defaults.bool(forKey: Key.onlyCharging),
            thermalPolicy: thermal,
            restoreLidTierOnLaunch: defaults.bool(forKey: Key.restoreLid),
            networkKeepAliveEnabled: defaults.bool(forKey: Key.keepAliveEnabled),
            // Absent key reads as 0, which `clampedMinutes` folds back to the
            // default — old installs upgrade to 3 without a migration.
            networkKeepAliveIntervalMinutes: NetworkKeepAlivePolicy.clampedMinutes(
                defaults.integer(forKey: Key.keepAliveMinutes))
        )
    }

    public func save(_ settings: SafetySettings) {
        defaults.set(settings.lowBatteryThreshold, forKey: Key.lowBattery)
        defaults.set(settings.onlyWhileCharging, forKey: Key.onlyCharging)
        defaults.set(settings.thermalPolicy.rawValue, forKey: Key.thermalPolicy)
        defaults.set(settings.restoreLidTierOnLaunch, forKey: Key.restoreLid)
        defaults.set(settings.networkKeepAliveEnabled, forKey: Key.keepAliveEnabled)
        defaults.set(settings.networkKeepAliveIntervalMinutes, forKey: Key.keepAliveMinutes)
        defaults.set(true, forKey: Key.seeded)
    }

    /// Auto-off duration in minutes (`0` = no auto-off). Defaults to 0.
    public func loadAutoOffMinutes() -> Int {
        defaults.integer(forKey: Key.autoOff)
    }

    public func saveAutoOffMinutes(_ minutes: Int) {
        defaults.set(minutes, forKey: Key.autoOff)
    }

    // MARK: Weekly schedule

    /// Whether the weekly schedule drives keep-awake at window boundaries.
    /// Defaults to false.
    public func loadScheduleEnabled() -> Bool {
        defaults.bool(forKey: Key.scheduleEnabled)
    }

    public func saveScheduleEnabled(_ on: Bool) {
        defaults.set(on, forKey: Key.scheduleEnabled)
    }

    /// The weekly window rule. Defaults to `.default` until first saved —
    /// absent keys would otherwise read as "Sunday only, 00:00–00:00", and the
    /// whole rule is written together so one absent key means none exist.
    public func loadSchedule() -> WeeklySchedule {
        guard defaults.object(forKey: Key.scheduleWeekdays) != nil else { return .default }
        return WeeklySchedule(weekdayMask: defaults.integer(forKey: Key.scheduleWeekdays),
                              startMinute: defaults.integer(forKey: Key.scheduleStart),
                              endMinute: defaults.integer(forKey: Key.scheduleEnd)).sanitized
    }

    public func saveSchedule(_ schedule: WeeklySchedule) {
        let clean = schedule.sanitized
        defaults.set(clean.weekdayMask, forKey: Key.scheduleWeekdays)
        defaults.set(clean.startMinute, forKey: Key.scheduleStart)
        defaults.set(clean.endMinute, forKey: Key.scheduleEnd)
    }

    /// Start of the last window instance the schedule already acted on, so a
    /// relaunch inside the same window doesn't replay its edge (and resurrect
    /// a hold the user manually cancelled). nil until the first window.
    public func loadHandledWindowStart() -> Date? {
        defaults.object(forKey: Key.scheduleHandled) as? Date
    }

    public func saveHandledWindowStart(_ date: Date?) {
        if let date {
            defaults.set(date, forKey: Key.scheduleHandled)
        } else {
            defaults.removeObject(forKey: Key.scheduleHandled)
        }
    }

    /// The wake event the app last *successfully* wrote (`RepeatingWake
    /// .Decision`, JSON-encoded) — the cross-session belief of what the system
    /// holds. nil = nothing believed armed. Persisted so a schedule toggled
    /// off in a later session still learns that a previous session armed the
    /// event and its cancel must actually run.
    public func loadBelievedWakeState() -> RepeatingWake.Decision? {
        guard let data = defaults.data(forKey: Key.believedWakeState) else { return nil }
        return try? JSONDecoder().decode(RepeatingWake.Decision.self, from: data)
    }

    public func saveBelievedWakeState(_ decision: RepeatingWake.Decision?) {
        if let decision {
            defaults.set(try? JSONEncoder().encode(decision), forKey: Key.believedWakeState)
        } else {
            defaults.removeObject(forKey: Key.believedWakeState)
        }
    }

    /// Grace period (minutes) before re-sleeping the display after something
    /// (a remote session) re-lit it under the lid tier. Defaults to 10.
    public func loadLidDisplaySleepGraceMinutes() -> Int {
        let minutes = defaults.integer(forKey: Key.lidDisplaySleepGrace)
        return (5...15).contains(minutes) ? minutes : 10
    }

    public func saveLidDisplaySleepGraceMinutes(_ minutes: Int) {
        defaults.set(minutes, forKey: Key.lidDisplaySleepGrace)
    }

    // MARK: Lid dim (合盖压暗)

    /// Whether the closed-lid dim (backlight to zero under the lid tier) is on.
    /// Defaults to false — opt-in, like the other lid-tier companions.
    public func loadLidDimEnabled() -> Bool {
        defaults.bool(forKey: Key.lidDimEnabled)
    }

    public func saveLidDimEnabled(_ on: Bool) {
        defaults.set(on, forKey: Key.lidDimEnabled)
    }

    /// The brightness the dim is holding hostage. Persisted so a crash while
    /// dimmed is repaired at the next launch: the app died without running its
    /// restore, and the system's own lid-open wake would re-apply the dimmed
    /// (zero) user brightness. nil = nothing dimmed. A non-optional stored
    /// value outside 0…1 is dropped on read as corrupt.
    public func loadLidDimBaseline() -> Float? {
        guard defaults.object(forKey: Key.lidDimBaseline) != nil else { return nil }
        let value = defaults.float(forKey: Key.lidDimBaseline)
        return (0...1).contains(value) ? value : nil
    }

    public func saveLidDimBaseline(_ value: Float?) {
        if let value {
            defaults.set(value, forKey: Key.lidDimBaseline)
        } else {
            defaults.removeObject(forKey: Key.lidDimBaseline)
        }
    }

    // MARK: Lock schedule (时段锁屏)

    /// Whether the time-of-day lock schedule drives the system display-off
    /// timer. Defaults to false.
    public func loadLockScheduleEnabled() -> Bool {
        defaults.bool(forKey: Key.lockScheduleEnabled)
    }

    public func saveLockScheduleEnabled(_ on: Bool) {
        defaults.set(on, forKey: Key.lockScheduleEnabled)
    }

    /// The user-defined segments. Defaults to empty until first saved; each
    /// rule is re-sanitized on read so corrupt storage degrades to a legal
    /// rule rather than an illegal one.
    public func loadLockRules() -> [LockScheduleRule] {
        guard let data = defaults.data(forKey: Key.lockScheduleRules),
              let rules = try? JSONDecoder().decode([LockScheduleRule].self, from: data)
        else { return [] }
        return rules.map(\.sanitized)
    }

    public func saveLockRules(_ rules: [LockScheduleRule]) {
        let clean = rules.map(\.sanitized)
        defaults.set(try? JSONEncoder().encode(clean), forKey: Key.lockScheduleRules)
    }

    /// The display-off timer the system held before the lock schedule first
    /// wrote it — what「时段结束/功能关闭」restores to. Persisted so a relaunch
    /// mid-segment still knows the original value. 0 is a legal baseline
    /// (「永不」); anything outside the helper's writable domain is dropped.
    public func loadLockBaselineMinutes() -> Int? {
        guard defaults.object(forKey: Key.lockBaseline) != nil else { return nil }
        let minutes = defaults.integer(forKey: Key.lockBaseline)
        return LockSchedule.baselineDomain.contains(minutes) ? minutes : nil
    }

    public func saveLockBaselineMinutes(_ minutes: Int?) {
        if let minutes {
            defaults.set(minutes, forKey: Key.lockBaseline)
        } else {
            defaults.removeObject(forKey: Key.lockBaseline)
        }
    }

    /// Whether the user has been through first-run onboarding. Defaults to false.
    public func loadOnboardingComplete() -> Bool {
        defaults.bool(forKey: Key.onboarded)
    }

    public func saveOnboardingComplete(_ complete: Bool) {
        defaults.set(complete, forKey: Key.onboarded)
    }

    /// Whether onboarding should be re-shown on the next launch — set when the app
    /// relaunches itself mid-onboarding (after the helper is enabled) so the flow
    /// resumes instead of being lost. Defaults to false.
    public func loadResumeOnboarding() -> Bool {
        defaults.bool(forKey: Key.resumeOnboarding)
    }

    public func saveResumeOnboarding(_ resume: Bool) {
        defaults.set(resume, forKey: Key.resumeOnboarding)
    }

    /// The app build (`CFBundleVersion`) for which the privileged helper was last
    /// (re-)registered. Used to refresh the launchd registration after an update,
    /// so the daemon keeps launching with the new binary's requirement. Empty
    /// until the first registration.
    public func loadLastHelperBuild() -> String {
        defaults.string(forKey: Key.helperBuild) ?? ""
    }

    public func saveLastHelperBuild(_ build: String) {
        defaults.set(build, forKey: Key.helperBuild)
    }

    // MARK: License cache

    /// The pasted Gumroad license key, persisted only after a verified
    /// activation; nil until then and after a revoked verdict.
    public func loadLicenseKey() -> String? {
        defaults.string(forKey: Key.licenseKey)
    }

    public func saveLicenseKey(_ key: String) {
        defaults.set(key, forKey: Key.licenseKey)
    }

    /// Buyer email shown on the About row; only meaningful alongside a key.
    public func loadLicensedEmail() -> String? {
        defaults.string(forKey: Key.licensedEmail)
    }

    public func saveLicensedEmail(_ email: String) {
        defaults.set(email, forKey: Key.licensedEmail)
    }

    /// Clears both halves of the license cache together — leaving a dead key
    /// behind would re-verify it against Gumroad on every launch.
    public func removeLicense() {
        defaults.removeObject(forKey: Key.licenseKey)
        defaults.removeObject(forKey: Key.licensedEmail)
    }
}
