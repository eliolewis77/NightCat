import Foundation

/// One user-defined time-of-day segment of the 时段锁屏 feature: between
/// `startMinute` and `endMinute`, the system's display-off timer
/// (`pmset displaysleep`, shown in 系统设置 as「关闭显示器时间」) is set to
/// `lockMinutes`. Pure data + pure date math — no AppKit, no state — so the
/// segment semantics can be tested directly, the way `WeeklySchedule` is.
///
/// The segment is clock-time only (no weekdays). A cross-midnight segment
/// (start > end, e.g. 22:00–07:00) runs from 22:00 to 07:00 the next morning.
/// `startMinute == endMinute` is a zero-length segment that never fires.
public struct LockScheduleRule: Equatable, Codable {
    /// Segment start, minutes since midnight (0..<1440).
    public var startMinute: Int
    /// Segment end, minutes since midnight (0..<1440).
    public var endMinute: Int
    /// The display-off timer to write while inside the segment, in minutes.
    public var lockMinutes: Int

    /// Default for a freshly added row: work-day daytime, 30 minutes.
    public static let `default` = LockScheduleRule(startMinute: 9 * 60,
                                                   endMinute: 18 * 60,
                                                   lockMinutes: 30)

    public init(startMinute: Int, endMinute: Int, lockMinutes: Int) {
        self.startMinute = startMinute
        self.endMinute = endMinute
        self.lockMinutes = lockMinutes
    }

    /// Fields forced back into their legal domains. UserDefaults/JSON
    /// integers from absent or corrupt storage read as 0 — without this a
    /// half-written rule would silently mean "00:00–00:00, 1 minute".
    public var sanitized: LockScheduleRule {
        LockScheduleRule(startMinute: min(max(startMinute, 0), 1439),
                         endMinute: min(max(endMinute, 0), 1439),
                         lockMinutes: min(max(lockMinutes, LockSchedule.minutesDomain.lowerBound),
                                          LockSchedule.minutesDomain.upperBound))
    }

    public var crossesMidnight: Bool { startMinute > endMinute }
    /// Never fires: a zero-length window.
    public var isEmpty: Bool { startMinute == endMinute }

    /// Whether `date` falls inside the segment — a half-open interval
    /// `[start, end)`, so the boundary minute belongs to exactly one side:
    /// "leave the segment now" and "enter the segment now" can never both be
    /// true at the same tick. Matches `WeeklySchedule.contains` semantics.
    public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        LockSchedule.containsMinute(WeeklySchedule.minute(of: date, calendar: calendar),
                                    in: self)
    }

    /// `22:00–07:00`-style range text for menu and hint rows.
    public var timeRangeText: String {
        String(format: "%02d:%02d–%02d:%02d",
               startMinute / 60, startMinute % 60, endMinute / 60, endMinute % 60)
    }
}

/// The 时段锁屏 feature's pure decisions: which timer value should hold right
/// now, and the pmset arguments that write it.
public enum LockSchedule {
    /// The rule value domain the UI offers, in minutes. `pmset` itself would
    /// accept more, but a closed domain is what lets the root daemon refuse
    /// everything else sight unseen — the same discipline `RepeatingWake`
    /// follows. One day is the sane ceiling; 0 ("never") is deliberately not
    /// a rule value — a lock schedule that never locks is meaningless.
    public static let minutesDomain = 1...720

    /// What the *restore path* may write: a rule value, or the system timer
    /// captured as the baseline — which legitimately includes 0
    /// (「关闭显示器时间：永不」 is a common setting) and anything up to a day.
    /// The helper accepts this union; values outside it are refused at
    /// enable time with a visible error, never silently.
    public static let baselineDomain = 0...1440

    /// The helper version that first shipped `setDisplaySleep`. Helpers below
    /// it must never receive the selector — `@objc` dispatch on a missing
    /// method crashes the daemon — so callers gate on this. Deliberately
    /// separate from `RepeatingWake.minimumHelperVersion`: raising that one
    /// would strip the repeating-wake capability from helpers that still have
    /// it. The comparison logic is shared (`NightCatHelper.isVersion` is a
    /// generic dot-version comparator).
    public static let minimumHelperVersion = "0.3.0"

    /// Rejection text the helper uses for out-of-domain parameters, so the
    /// XPC refusal and an app-side refusal render identically.
    public static let invalidArgumentsMessage = "invalid display sleep arguments"

    /// The timer value that should hold at `now`: the first matching rule's
    /// `lockMinutes`, or nil when no rule matches (and the app should restore
    /// the user's original timer). Overlapping segments resolve to whichever
    /// comes first in list order — insertion order; there is no reorder UI,
    /// and the settings warn when two rules actually overlap.
    /// `enabled == false` always yields nil.
    public static func desiredLockMinutes(rules: [LockScheduleRule],
                                          enabled: Bool,
                                          now: Date,
                                          calendar: Calendar = .current) -> Int? {
        guard enabled else { return nil }
        return rules.first { $0.contains(now, calendar: calendar) }?.lockMinutes
    }

    /// Whether a minute-of-day falls inside `rule`'s segment — the same
    /// half-open `[start, end)` semantics as `contains(_:calendar:)`,
    /// expressed directly in minutes so overlap checks need no dates.
    static func containsMinute(_ minute: Int, in rule: LockScheduleRule) -> Bool {
        guard !rule.isEmpty else { return false }
        if rule.crossesMidnight {
            return minute >= rule.startMinute || minute < rule.endMinute
        }
        return minute >= rule.startMinute && minute < rule.endMinute
    }

    /// Whether any two non-empty rules cover at least one common
    /// minute-of-day. Decided by scanning all 1440 minutes — exact under the
    /// half-open semantics, and cheap enough to run on every settings render.
    /// The UI shows a warning only when this is true, so the "first rule
    /// wins" tie-break is never silently load-bearing.
    public static func hasOverlappingRules(_ rules: [LockScheduleRule]) -> Bool {
        let active = rules.filter { !$0.isEmpty }
        guard active.count > 1 else { return false }
        for minute in 0..<1440 {
            var matched = 0
            for rule in active where containsMinute(minute, in: rule) {
                matched += 1
                if matched > 1 { return true }
            }
        }
        return false
    }

    /// The pmset argv for this request. nil means "refuse": anything outside
    /// the writable domain (rule values plus baselines) is a misbehaving
    /// client, never a command.
    public static func pmsetArguments(minutes: Int) -> [String]? {
        guard baselineDomain.contains(minutes) else { return nil }
        return ["-a", "displaysleep", String(minutes)]
    }
}
