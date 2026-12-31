import XCTest

/// 时段锁屏 pure-logic coverage: segment membership, the desired-value
/// decision, the helper write domain, and the version gate.
final class LockScheduleTests: XCTestCase {
    // MARK: Membership

    func testContainsIsHalfOpen() {
        let rule = LockScheduleRule(startMinute: 9 * 60, endMinute: 18 * 60, lockMinutes: 30)
        XCTAssertTrue(rule.contains(date(hour: 9, minute: 0)))
        XCTAssertTrue(rule.contains(date(hour: 17, minute: 59)))
        // 18:00 sharp belongs to the *next* side: "leave now" and "enter now"
        // must never both be true at the boundary.
        XCTAssertFalse(rule.contains(date(hour: 18, minute: 0)))
        XCTAssertFalse(rule.contains(date(hour: 8, minute: 59)))
    }

    func testCrossMidnightSegment() {
        let rule = LockScheduleRule(startMinute: 22 * 60, endMinute: 7 * 60, lockMinutes: 5)
        XCTAssertTrue(rule.contains(date(hour: 23, minute: 0)))
        XCTAssertTrue(rule.contains(date(hour: 0, minute: 30)))
        XCTAssertTrue(rule.contains(date(hour: 6, minute: 59)))
        XCTAssertFalse(rule.contains(date(hour: 7, minute: 0)))
        XCTAssertFalse(rule.contains(date(hour: 12, minute: 0)))
        XCTAssertFalse(rule.contains(date(hour: 21, minute: 59)))
    }

    func testZeroLengthSegmentNeverFires() {
        let rule = LockScheduleRule(startMinute: 600, endMinute: 600, lockMinutes: 5)
        XCTAssertTrue(rule.isEmpty)
        XCTAssertFalse(rule.contains(date(hour: 10, minute: 0)))
    }

    func testSanitizedClampsCorruptStorage() {
        let rule = LockScheduleRule(startMinute: -5, endMinute: 2000, lockMinutes: 0).sanitized
        XCTAssertEqual(rule.startMinute, 0)
        XCTAssertEqual(rule.endMinute, 1439)
        XCTAssertEqual(rule.lockMinutes, LockSchedule.minutesDomain.lowerBound)
        let high = LockScheduleRule(startMinute: 0, endMinute: 0, lockMinutes: 10_000).sanitized
        XCTAssertEqual(high.lockMinutes, LockSchedule.minutesDomain.upperBound)
    }

    // MARK: Desired value

    func testDisabledYieldsNil() {
        let rules = [LockScheduleRule.default]
        XCTAssertNil(LockSchedule.desiredLockMinutes(rules: rules, enabled: false,
                                                     now: date(hour: 12, minute: 0)))
    }

    func testOutsideEverySegmentYieldsNil() {
        let rules = [LockScheduleRule(startMinute: 9 * 60, endMinute: 18 * 60, lockMinutes: 30)]
        XCTAssertNil(LockSchedule.desiredLockMinutes(rules: rules, enabled: true,
                                                     now: date(hour: 20, minute: 0)))
    }

    func testFirstMatchingRuleWinsOnOverlap() {
        let rules = [
            LockScheduleRule(startMinute: 0, endMinute: 1439, lockMinutes: 60),
            LockScheduleRule(startMinute: 12 * 60, endMinute: 13 * 60, lockMinutes: 5),
        ]
        // Overlapping at 12:30: the earlier entry in the list wins —
        // insertion order (no reorder UI), not the narrowest or the latest.
        XCTAssertEqual(LockSchedule.desiredLockMinutes(rules: rules, enabled: true,
                                                       now: date(hour: 12, minute: 30)),
                       60)
        XCTAssertEqual(LockSchedule.desiredLockMinutes(rules: rules.reversed(), enabled: true,
                                                       now: date(hour: 12, minute: 30)),
                       5)
    }

    // MARK: Overlap detection

    func testHasOverlappingRulesDetectsTrueOverlap() {
        let rules = [
            LockScheduleRule(startMinute: 9 * 60, endMinute: 18 * 60, lockMinutes: 30),
            LockScheduleRule(startMinute: 12 * 60, endMinute: 13 * 60, lockMinutes: 5),
        ]
        XCTAssertTrue(LockSchedule.hasOverlappingRules(rules))
    }

    func testTouchingBoundariesDoNotCountAsOverlap() {
        // Half-open segments that share only a boundary minute never both
        // contain it, so they are not "overlapping" for the warning.
        let rules = [
            LockScheduleRule(startMinute: 9 * 60, endMinute: 18 * 60, lockMinutes: 30),
            LockScheduleRule(startMinute: 18 * 60, endMinute: 23 * 60, lockMinutes: 5),
        ]
        XCTAssertFalse(LockSchedule.hasOverlappingRules(rules))
    }

    func testCrossMidnightOverlapIsDetected() {
        // 22:00–07:00 wraps past midnight and covers 00:00–07:00.
        let rules = [
            LockScheduleRule(startMinute: 22 * 60, endMinute: 7 * 60, lockMinutes: 30),
            LockScheduleRule(startMinute: 0, endMinute: 6 * 60, lockMinutes: 5),
        ]
        XCTAssertTrue(LockSchedule.hasOverlappingRules(rules))
    }

    func testEmptyAndSingletonRuleListsNeverOverlap() {
        XCTAssertFalse(LockSchedule.hasOverlappingRules([]))
        XCTAssertFalse(LockSchedule.hasOverlappingRules([LockScheduleRule.default]))
        // Zero-length segments never fire, so they can't overlap anything —
        // even two of them at the same time of day.
        let empty = LockScheduleRule(startMinute: 600, endMinute: 600, lockMinutes: 5)
        XCTAssertFalse(LockSchedule.hasOverlappingRules([empty, empty]))
    }

    // MARK: Helper write domain

    func testPmsetArgumentsAcceptRuleValues() {
        XCTAssertEqual(LockSchedule.pmsetArguments(minutes: 5), ["-a", "displaysleep", "5"])
        XCTAssertEqual(LockSchedule.pmsetArguments(minutes: 720), ["-a", "displaysleep", "720"])
    }

    func testPmsetArgumentsAcceptBaselineValues() {
        // The restore path may legitimately write 0 (「关闭显示器时间：永不」
        // is a common setting) — a baseline value, never a rule value.
        XCTAssertEqual(LockSchedule.pmsetArguments(minutes: 0), ["-a", "displaysleep", "0"])
        XCTAssertEqual(LockSchedule.pmsetArguments(minutes: 1440),
                       ["-a", "displaysleep", "1440"])
    }

    func testPmsetArgumentsRejectOutsideDomain() {
        XCTAssertNil(LockSchedule.pmsetArguments(minutes: 1441))
        XCTAssertNil(LockSchedule.pmsetArguments(minutes: -1))
    }

    func testRuleDomainStaysInsideBaselineDomain() {
        // Every rule value must be writable through the same helper call.
        for minutes in LockSchedule.minutesDomain {
            XCTAssertTrue(LockSchedule.baselineDomain.contains(minutes))
        }
    }

    // MARK: Helper version gate

    func testVersionGateFailsClosedForOldHelpers() {
        XCTAssertFalse(isLockSupported("0.2.0"))
        XCTAssertFalse(isLockSupported("0.2.9"))
        XCTAssertFalse(isLockSupported(""))
        XCTAssertFalse(isLockSupported("garbage"))
    }

    func testVersionGateAcceptsCurrentAndFutureHelpers() {
        XCTAssertTrue(isLockSupported("0.3.0"))
        XCTAssertTrue(isLockSupported("0.3"))
        XCTAssertTrue(isLockSupported("0.4.0"))
        XCTAssertTrue(isLockSupported("1.0.0"))
    }

    private func isLockSupported(_ version: String) -> Bool {
        NightCatHelper.isVersion(version, atLeast: LockSchedule.minimumHelperVersion)
    }

    // MARK: pmset -g parsing

    func testDisplaySleepMinutesParsesPlainLine() {
        let output = """
         PowerAssertions 0
         sleep           0
         displaysleep 10
         disksleep 0
        """
        XCTAssertEqual(PowerParsers.displaySleepMinutes(pmsetG: output), 10)
    }

    func testDisplaySleepMinutesParsesPreventedLine() {
        // The prevented-by suffix shares the prefix with the plain line; the
        // minutes precede it, so both shapes parse.
        let output = " displaysleep 5 (display sleep prevented by UURemoteServer)"
        XCTAssertEqual(PowerParsers.displaySleepMinutes(pmsetG: output), 5)
    }

    func testDisplaySleepMinutesReturnsNilForAbsentOrGarbledLine() {
        XCTAssertNil(PowerParsers.displaySleepMinutes(pmsetG: " sleep 10\n disksleep 0"))
        XCTAssertNil(PowerParsers.displaySleepMinutes(pmsetG: " displaysleep never"))
        XCTAssertNil(PowerParsers.displaySleepMinutes(pmsetG: ""))
    }

    // MARK: Fixtures

    private func date(hour: Int, minute: Int) -> Date {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 28
        components.hour = hour
        components.minute = minute
        return Calendar(identifier: .gregorian).date(from: components)!
    }
}
