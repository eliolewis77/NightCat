import AppKit
import SwiftUI
import Foundation
import UserNotifications

@MainActor
final class AppState: ObservableObject {
    /// The active keep-awake tier. `.screen`/`.preventIdle` run an App-layer
    /// caffeinate process; `.lidClosed` owns the privileged `disablesleep`
    /// flag. Everything below that reconciles a Bool (StateReconciler,
    /// verification, auto mode) is scoped to that flag — i.e. to this tier.
    @Published var mode: KeepAwakeMode = .off

    /// The lid tier's flag, as the app believes it.
    var isEnabled: Bool { mode == .lidClosed }

    /// Whether any tier is currently keeping the Mac awake.
    var isActive: Bool { mode != .off }

    /// Session-level mode lock (SPEC §6): while on, a mode *change* by the
    /// user — including to `off`, which is a tier change like any other — is
    /// held for confirmation instead of applied. Exists so a stray click can't
    /// interrupt a batch run mid-flight.
    ///
    /// Deliberately **not persisted**: a lock that survived a relaunch could
    /// pin a forgotten tier on, so a restart always unlocks. No `store.save`
    /// call may ever touch this.
    @Published var isModeLocked = false

    /// The mode switch the lock is currently holding, awaiting the
    /// confirmation dialog. Non-nil only while that dialog is up.
    @Published var pendingLockedSwitch: KeepAwakeMode?

    /// The battery warning banner (SPEC §8): non-nil while the user is
    /// deciding what to do about the lid tier on battery power. Set when the
    /// user asks for the lid tier on battery, or when the charger comes out
    /// from under a running lid tier — never by a silent downgrade.
    @Published var batteryWarning: BatteryWarningContext?

    /// "Don't remind again this session". Session-only by design: a persisted
    /// suppression could quietly make every future battery-lid decision for
    /// the user, which is exactly the silent downgrade SPEC §8 forbids.
    /// No `store.save` call may ever touch this.
    @Published var suppressBatteryWarningThisSession = false

    @Published var helperInstalled = false
    @Published var helperNeedsApproval = false
    @Published var batteryDescription = ""
    /// Current battery charge (0–100) and whether on AC power. Drives the
    /// popover status strip (icon + "Battery 74%").
    @Published var batteryPercent = 0
    @Published var batteryOnAC = false
    @Published var lastError: String?

    /// Explains a toggle that moved by itself. Its own channel, so an external
    /// change and a safety pause can both be on screen at once.
    @Published var externalNotice: String?

    /// Transient status of a write we haven't been able to confirm. Also its own
    /// channel, so clearing it can't disturb `lastError`.
    @Published var verificationNotice: String?

    /// True when using the privileged helper; false when on the M1 admin-prompt fallback.
    @Published var usingHelper = false

    /// User-tunable safety preferences (persisted).
    @Published var settings: SafetySettings = .default

    /// Launch-at-login state (the app itself).
    @Published var launchAtLogin = false

    /// Auto-off timer: minutes after which keep-awake turns itself off
    /// (`0` = never). Persisted.
    @Published var autoOffMinutes = 0
    /// When the active auto-off timer will fire; nil when not counting down.
    @Published var autoOffDeadline: Date?
    /// Human countdown (e.g. `1:05:09`) shown while a timer is active.
    @Published var autoOffRemaining = ""

    /// Weekly schedule: whether it drives keep-awake at window boundaries,
    /// and the window rule itself. Both persisted as domain state alongside
    /// `autoOffMinutes` — not inside `SafetySettings`, whose memberwise init
    /// and round-trip tests cover safety knobs only.
    @Published var scheduleEnabled = false
    @Published var schedule = WeeklySchedule.default
    /// One-line status for the panel's schedule row, refreshed by the tick.
    @Published var scheduleStatusText = ""

    /// System thermal pressure, refreshed with the battery sample. Shown in
    /// the panel's battery row so the overheat-pause has a visible cause.
    @Published var thermalState: ProcessInfo.ThermalState = .nominal

    /// Latest network sample (monitoring is always on); nil until the first
    /// reading arrives. Drives the panel's network row.
    @Published var networkStatus: NetworkSnapshot?
    /// Whether a keep-alive ping is alive right now — the panel's「保活中」badge.
    @Published var keepAliveRunning = false

    /// When the current lid-tier hold began (`nil` unless the lid tier is
    /// active). Resets when the tier leaves — switching away and back starts
    /// a fresh hold.
    @Published var keepAwakeStartedAt: Date?
    /// Human-readable hold duration (e.g. `已保持 3 小时 12 分钟`), refreshed
    /// by the 30-second tick.
    @Published var keepAwakeDuration = ""

    /// Whether the user has finished first-run onboarding (persisted).
    @Published var onboardingComplete = false

    /// Buyer email once a Gumroad license key has been verified, else `nil`.
    /// Cached locally after the first online activation; background
    /// re-verification only *removes* it on an explicit revoked verdict —
    /// an unreachable Gumroad (offline launch) keeps the license intact.
    @Published var licensedEmail: String?
    @Published private(set) var verifyingLicense = false
    /// Whether the in-panel support row should show. The panel is the only
    /// nudge channel — it needs no notification permission (many users deny
    /// it) and is only seen when the user actually opens the app. The row
    /// stays up until tapped or licensed; either exit rests it a week.
    @Published var panelPurchaseNudgeVisible = false

    /// In-app language override ("auto" | "zh-Hans" | "en"). Persisted via the
    /// app's `AppleLanguages` default, so it takes effect on next launch —
    /// bundle lookup tables load once at startup. The *selection* itself lives
    /// in a separate `AppLanguageOverride` key: reading `AppleLanguages` back
    /// would hit the system's global domain (always present) and masquerade as
    /// a user choice.
    @Published var appLanguage: String

    /// Online activation of a pasted Gumroad license key. Returns nil when an
    /// activation is already in flight — the alert dismisses on click, so a
    /// double-tap would otherwise fire two concurrent verifications and let a
    /// rate-limited retry overwrite a successful one.
    func activateLicense(_ key: String) async -> LicenseManager.Outcome? {
        guard !verifyingLicense else { return nil }
        verifyingLicense = true
        defer { verifyingLicense = false }
        let outcome = await LicenseManager.verifyOnline(key)
        switch outcome {
        case .licensed(let email):
            store.saveLicenseKey(key)
            store.saveLicensedEmail(email)
            licensedEmail = email
        case .revoked:
            store.removeLicense()
            licensedEmail = nil
        case .invalid, .networkFailed:
            break
        }
        return outcome
    }

    private func reverifyLicense() async {
        guard let key = store.loadLicenseKey() else { return }
        let outcome = await LicenseManager.verifyOnline(key)
        // The user may have activated a new key while this check was in
        // flight; the old key's verdict must not clear the new activation.
        guard store.loadLicenseKey() == key else { return }
        guard case .revoked = outcome else { return }
        store.removeLicense()
        licensedEmail = nil
    }

    func setAppLanguage(_ code: String) {
        appLanguage = code
        let defaults = UserDefaults.standard
        defaults.set(code, forKey: "AppLanguageOverride")
        if code == "auto" {
            defaults.removeObject(forKey: "AppleLanguages")
        } else {
            defaults.set([code], forKey: "AppleLanguages")
        }
    }

    private let helper = HelperManager()
    /// App-layer assertions for the screen / prevent-idle tiers.
    private let caffeinate = CaffeinateManager()
    /// Reads the flag on every path — `pmset -g` needs no privileges — and also
    /// writes it when the helper isn't installed.
    private let power = PowerManager()
    private let battery = BatteryMonitor()
    private let store = SettingsStore()
    private let loginItem = LoginItemManager()
    /// Network observation (always on) and the keep-alive ping (gated by the
    /// setting). The monitor's event log is the morning-after timeline that
    /// answers "why was remote unreachable last night".
    private let networkMonitor = NetworkMonitor()
    private let keepAlive = NetworkKeepAliveManager()
    private let networkLog = NetworkLogWriter()
    private lazy var onboarding = OnboardingController(state: self)

    private lazy var settingsWindow = SettingsWindowController(
        contentSize: SettingsView.preferredSize
    ) { [weak self] in
        guard let self else { return AnyView(EmptyView()) }
        return AnyView(
            SettingsView()
                .environmentObject(self)
        )
    }

    /// Marketing version shown in the menu.
    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }
    private var batteryTimer: Timer?
    private var heartbeatTimer: Timer?
    private var autoOffTimer: Timer?
    private let launchTime = Date()

    /// Last-known "helper is usable" value, so we can detect it flipping on at
    /// runtime (right after the user approves it) and prompt a restart.
    private var helperWasUsable = false
    /// True once the system flag has been read successfully this session. Set
    /// only by a read — a write's success reply is a claim, not a reading, and
    /// treating it as one would let an unconfirmed write masquerade as drift.
    private var hasConfirmedState = false
    /// The write currently awaiting confirmation, if any.
    private var pendingVerification: PendingVerification?
    /// Rejects async replies that have been superseded.
    private var sync = StateSync()
    /// True while the onboarding window is open and not yet completed.
    private var onboardingActive = false
    private var didBecomeActiveObserver: NSObjectProtocol?
    /// The value the `SleepDisabled` flag had before our most recent takeover
    /// (SPEC §9). Non-nil means we turned a 0 into a 1 and owe a restore on a
    /// normal exit; nil means the flag was (or was read as) already held, so
    /// restoring is not ours to do.
    private var exitBaseline: ExitRestore.Baseline?
    /// The previous sample's power source, for detecting the charger coming
    /// out — the event that triggers the battery warning under a running lid
    /// tier. Level-triggered checks can't: re-asking every 30-second tick
    /// would nag the user about a decision they just made.
    private var lastBatteryOnAC: Bool?
    /// Whether the display has already been put to sleep for the current
    /// lid-close under the lid tier — edge-triggered, so a remote session
    /// waking the display afterwards stays lit (that's the user's choice),
    /// and reopening the lid or dropping the tier re-arms it.
    private var displaySleepServedForLidClose = false
    /// Fast lid-state poll (2s) while the lid tier holds and the close hasn't
    /// been served yet. Uses an in-process IOKit property read; stopped once
    /// the close is served or the tier drops.
    private var lidPollTimer: Timer?
    /// Panel brightness controller for the closed-lid dim (合盖压暗). Cheap to
    /// construct; self-reports unavailable on machines where CoreDisplay's
    /// symbols are missing.
    private let brightness = DisplayBrightness()
    /// The brightness the dim displaced (not persisted — the persisted copy in
    /// `SettingsStore` covers the crash path). nil = nothing dimmed, so the
    /// dim is idempotent across the repeated closed-lid polls.
    private var lidDimBaseline: Float?
    /// Whether the closed-lid dim is enabled (persisted). Opt-in.
    @Published var lidDimEnabled = false
    /// Grace period before re-sleeping a display that a remote session
    /// re-lit (persisted). While the session is active — pauses included —
    /// the screen stays lit; this many minutes of input silence ends it.
    @Published var lidDisplaySleepGraceMinutes = 10
    /// Whether input idle time has already crossed the grace threshold for
    /// the current idle stretch — so the re-sleep fires once per stretch,
    /// not on every 30-second poll.
    private var displayIdleCrossedGrace = false

    /// Process holding the display awake (from `pmset -g`'s displaysleep
    /// line), or empty when the screen is free to sleep. Published so the
    /// panel can name it — the usual answer to「合盖了怎么还亮着」.
    @Published var displaySleepBlocker = ""

    /// The schedule's runtime half: window edges + hold ownership. Session-
    /// scoped except `lastHandledWindowStart`, which is persisted and restored
    /// in `init` so a relaunch can't replay a window it already handled.
    private var scheduleDirector = ScheduleDirector()
    /// Mirror of the marker as last written to UserDefaults, so the write only
    /// happens when the director's marker actually moves.
    private var persistedHandledWindowStart: Date?

    /// Whether the helper is known to understand `setRepeatingWake`. Probed
    /// via `version` on the first sync. A NEGATIVE verdict is deliberately
    /// never cached — the next sync re-probes — so a cold daemon, a transient
    /// timeout, or a mid-session helper upgrade self-heals instead of
    /// poisoning the whole session into the admin-password path. Only a
    /// positive verdict is cached: it can only come from a capable daemon.
    private enum WakeCapability { case unprobed, supported }
    private var wakeCapability: WakeCapability = .unprobed
    /// Bumped whenever the daemon may have been replaced, invalidating any
    /// version probe still in flight — its verdict describes a daemon that
    /// may no longer exist.
    private var wakeProbeGeneration = 0
    /// The decision last dispatched this session, success or not: the dedup
    /// that keeps a cancelled admin prompt from re-firing on every edit.
    private var lastAttemptedWake: RepeatingWake.Decision?
    /// The decision last successfully written, persisted — the cross-session
    /// belief of what the system holds. A schedule toggled off in a later
    /// session must still learn that an earlier session armed the event.
    private var believedWakeState: RepeatingWake.Decision?
    /// Single-flight for wake syncs: one pmset write at a time; a change
    /// landing mid-flight replays once the current write settles, so the
    /// DatePicker's rapid-fire edits converge on the final rule and the
    /// admin-prompt fallback can never stack dialogs.
    private var wakeSyncInFlight = false
    private var wakeSyncPending = false

    // MARK: Lock schedule (时段锁屏)

    /// Whether the time-of-day lock schedule drives the system display-off
    /// timer (persisted).
    @Published var lockScheduleEnabled = false
    /// The user-defined segments (persisted), in the order the user arranged
    /// — the first match wins on overlap.
    @Published var lockScheduleRules: [LockScheduleRule] = []
    /// One-line status for the panel's lock-schedule row, refreshed by the tick.
    @Published var lockSchedulePanelText = ""
    /// The last lock-schedule write failure, for the settings hint row. Kept
    /// off `lastError`: a tick-driven retry would otherwise churn the panel's
    /// error row every 30 seconds.
    @Published var lockScheduleError: String?
    /// The helper version that first shipped `setDisplaySleep`, and whether
    /// the registered daemon is known to understand it. Same discipline as
    /// `wakeCapability`: a negative verdict is never cached, so an upgrade
    /// self-heals; only a positive one is.
    private enum LockCapability { case unprobed, supported }
    private var lockCapability: LockCapability = .unprobed
    /// Bumped whenever the daemon may have been replaced, invalidating any
    /// lock-capability probe still in flight.
    private var lockProbeGeneration = 0
    /// The timer value we last successfully commanded (rule minutes or the
    /// baseline) — the dedup that keeps the tick from rewriting every 30
    /// seconds and from fighting a timer the user changed by hand.
    private var lockAppliedMinutes: Int?
    /// Single-flight for lock writes: one `pmset` write at a time; a change
    /// landing mid-flight replays once the current write settles, so a
    /// DatePicker drag converges on the final value instead of spawning a
    /// root `pmset` per step.
    private var lockWriteInFlight = false
    private var lockWritePendingMinutes: Int?
    /// Bumped on every feature-toggle flip, invalidating any baseline
    /// capture still in flight — a capture from before an off→on cycle must
    /// never land as the new baseline.
    private var lockCaptureGeneration = 0
    /// The timer the system held before the lock schedule first wrote it
    /// (persisted): what「时段结束/功能关闭」restores to.
    private var lockBaselineMinutes: Int?
    /// The system's current display-off timer as last read (`pmset -g`), so
    /// the tick can backfill a still-missing baseline. nil = unknown.
    private var observedDisplaySleepMinutes: Int?

    init() {
        settings = store.load()
        autoOffMinutes = store.loadAutoOffMinutes()
        scheduleEnabled = store.loadScheduleEnabled()
        schedule = store.loadSchedule()
        scheduleDirector = ScheduleDirector(lastHandledWindowStart: store.loadHandledWindowStart())
        persistedHandledWindowStart = scheduleDirector.lastHandledWindowStart
        believedWakeState = store.loadBelievedWakeState()
        lockScheduleEnabled = store.loadLockScheduleEnabled()
        lockScheduleRules = store.loadLockRules()
        lockBaselineMinutes = store.loadLockBaselineMinutes()
        lidDisplaySleepGraceMinutes = store.loadLidDisplaySleepGraceMinutes()
        lidDimEnabled = store.loadLidDimEnabled()
        // Crash repair for the dim: a previous session died while the panel
        // was dimmed and never ran its restore. But the user may already have
        // fixed it themselves — lid open, keys up — between crash and this
        // relaunch, and force-writing the stale baseline would stomp *their*
        // value. Only repair a panel that still looks dimmed: current
        // brightness below the baseline means nobody has restored yet.
        if let crashedBaseline = store.loadLidDimBaseline() {
            store.saveLidDimBaseline(nil)
            if let now = brightness.userBrightness(), now < crashedBaseline {
                brightness.setUserBrightness(crashedBaseline)
            }
        }
        onboardingComplete = store.loadOnboardingComplete()
        appLanguage = UserDefaults.standard.string(forKey: "AppLanguageOverride") ?? "auto"
        licensedEmail = store.loadLicensedEmail()
        // Quiet background re-verification of the cached license; tolerance
        // for network failure is the point — an offline launch keeps working.
        if store.loadLicenseKey() != nil {
            Task { await reverifyLicense() }
        }
        launchAtLogin = loginItem.isEnabled
        ExitRestoreBridge.appState = self
        caffeinate.onError = { [weak self] message in self?.lastError = message }
        keepAlive.onError = { [weak self] message in
            self?.lastError = String(
                format: NSLocalizedString("网络保活无法启动:%@",
                                          comment: "keep-alive spawn error"),
                message)
        }
        keepAlive.onRunningChanged = { [weak self] running in self?.keepAliveRunning = running }
        networkMonitor.onEvent = { [weak self] events, snapshot in
            self?.handleNetworkEvents(events, snapshot: snapshot)
        }
        networkMonitor.start()
        syncKeepAlive()
        AppNotifier.install()
        AppNotifier.requestAuthorizationIfNeeded()
        refreshHelperStatus()
        refreshHelperRegistrationIfUpdated()
        helperWasUsable = usingHelper
        refreshState()
        refreshBattery()
        batteryTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        // Re-check the helper whenever the app comes forward — e.g. when the user
        // returns from approving it in System Settings — so we notice it being
        // enabled without requiring a manual restart.
        didBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recheckHelper()
                // Also re-read the flag: it may have been changed from a Terminal
                // the user was just in. `recheckHelper` only refreshes on the rare
                // helper unusable→usable transition.
                self?.refreshState()
            }
        }
        // First launch shows onboarding once (persisted so closing it early won't
        // re-nag). A relaunch triggered mid-onboarding resumes the flow instead.
        if store.loadResumeOnboarding() {
            store.saveResumeOnboarding(false)
            DispatchQueue.main.async { [weak self] in self?.showOnboarding() }
        } else if !onboardingComplete {
            onboardingComplete = true
            store.saveOnboardingComplete(true)
            DispatchQueue.main.async { [weak self] in self?.showOnboarding() }
        }
        // Chain self-check: the launch restore only works if the login item
        // brings the app back after a reboot. Warn once when the user armed
        // the restore but disconnected its first link.
        if settings.restoreLidTierOnLaunch && !launchAtLogin {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                AppNotifier.post(NSLocalizedString(
                    "启动恢复合盖档已开启，但「登录时启动」已关闭——重启后 NightCat 不会自启，合盖机器将无法远程唤醒。",
                    comment: "login item chain warning"))
            }
        }
        // Opt-in launch restore: a restarted Mac with the lid closed would
        // otherwise sit unreachable on the Off tier (disablesleep is cleared by
        // the reboot itself) until someone physically opens the lid. Deferred
        // to the next runloop tick so the UI (and any pending onboarding work)
        // settles before the helper round trip starts.
        if settings.restoreLidTierOnLaunch, mode == .off {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.mode == .off else { return }
                self.setMode(.lidClosed, origin: .user)
            }
        }
    }

    deinit {
        if let didBecomeActiveObserver {
            NotificationCenter.default.removeObserver(didBecomeActiveObserver)
        }
    }

    // MARK: Onboarding

    /// Present the first-run setup window (also reachable from Settings).
    func showOnboarding() {
        onboardingActive = true
        onboarding.show()
    }

    /// Mark onboarding done, persist it, and close the window.
    func completeOnboarding() {
        onboardingActive = false
        onboardingComplete = true
        store.saveOnboardingComplete(true)
        store.saveResumeOnboarding(false)
        onboarding.close()
    }

    // MARK: Settings

    /// Present the Settings window from the menu-bar popover. The focus and
    /// ordering mechanics live in `SettingsWindowController.show()` and the
    /// settings button.
    func showSettings() {
        settingsWindow.show()
    }

    func updateSettings(_ new: SafetySettings) {
        settings = new
        store.save(new)
        // Outside every other concern on purpose: keep-alive is orthogonal
        // to tiers and must react to its own switch, nothing else.
        syncKeepAlive()
        evaluateSafety()
    }

    /// The mode picker's set action.
    ///
    /// Guarded by the session lock: when locked, any selection other than the
    /// currently displayed mode — off included — is parked on
    /// `pendingLockedSwitch` for the confirmation dialog instead of applied.
    /// Background transitions (the timer, safety, adopted external changes)
    /// don't come through here and are never blocked: the lock protects
    /// against *user* mis-clicks, not against the app's own machinery.
    func setControlMode(_ newMode: KeepAwakeMode) {
        if isModeLocked, newMode != mode {
            pendingLockedSwitch = newMode
            return
        }
        setMode(newMode, origin: .user)
    }

    /// Toggle the session lock from the panel's lock button. Unlocking also
    /// drops any switch still awaiting confirmation — with the lock gone there
    /// is nothing left to confirm it against.
    func setModeLocked(_ locked: Bool) {
        isModeLocked = locked
        if !locked { pendingLockedSwitch = nil }
    }

    /// The confirmation dialog's "Switch & Unlock": release the lock and
    /// perform the switch that was held.
    func confirmLockedSwitch() {
        guard let target = pendingLockedSwitch else { return }
        pendingLockedSwitch = nil
        isModeLocked = false
        setControlMode(target)
    }

    /// The confirmation dialog's "Cancel": drop the held switch. The mode —
    /// and the lock — stay exactly as they were.
    func cancelLockedSwitch() {
        pendingLockedSwitch = nil
    }

    /// The last-sampled battery state, refreshed by `refreshBattery()`.
    private var currentBattery: BatteryInfo {
        BatteryInfo(percent: batteryPercent, onAC: batteryOnAC)
    }

    /// "Keep awake for N minutes" — the whole gesture, in one call.
    ///
    /// Turns keep-awake on when it isn't already, because that is plainly what
    /// asking for fifteen minutes of it means. Making someone flip the switch
    /// first and *then* set a duration is making them do the bookkeeping.
    ///
    /// Note the ordering when it has to enable: the duration is persisted first,
    /// then the write goes out, and the countdown is armed from the write's
    /// confirmation (via `updateAutoOff(for:)`). So if the safety policy refuses
    /// — flat battery, running hot — no timer is left counting down for a state
    /// the Mac never entered.
    func keepAwakeFor(minutes: Int) {
        // Timed runs apply to whatever tier is active; from `off`, the gesture
        // enables the lid tier (the upstream "keep awake" meaning).
        let request = AutoOff.request(minutes: minutes, anyTierActive: isActive)
        autoOffMinutes = minutes
        store.saveAutoOffMinutes(minutes)
        switch request {
        case .cancelTimer:
            cancelAutoOff()
        case .armTimer:
            armAutoOff()
        case .enableThenArmTimer:
            setMode(.lidClosed, origin: .user)
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        if let err = loginItem.setEnabled(enabled) {
            lastError = err
            launchAtLogin = loginItem.isEnabled
        } else {
            // status can lag right after register/unregister; trust the action.
            launchAtLogin = enabled
        }
    }

    private func thermalSerious() -> Bool {
        let state = ProcessInfo.processInfo.thermalState
        return state == .serious || state == .critical
    }

    /// Auto-disable keep-awake if current conditions violate the safety policy.
    /// Applies to every tier: a hot Mac or a dying battery is a reason to stop
    /// holding the machine awake however the holding is done.
    ///
    /// The reading is async — one `pmset -g batt` spawn off the main thread —
    /// and lands in `evaluateSafety(battery:)`, which the tick also calls
    /// directly with the sample `applyBatterySample` already took.
    func evaluateSafety() {
        guard isActive else { return }
        battery.readAsync { [weak self] info in
            Task { @MainActor [weak self] in
                self?.evaluateSafety(battery: info)
            }
        }
    }

    /// The decision half, decoupled from the reading so a tick can feed it the
    /// sample it already has instead of spawning a second `pmset`.
    private func evaluateSafety(battery info: BatteryInfo) {
        guard isActive else { return }
        if let reason = SafetyEvaluator.reasonToDisable(battery: info,
                                                        thermalSerious: thermalSerious(),
                                                        settings: settings) {
            // Pass the message through so it survives the async helper callback
            // (which would otherwise clear lastError on success).
            setMode(.off, note: reason.localizedMessage(), origin: .safety)
            AppNotifier.post(reason.localizedMessage())
        }
    }

    // MARK: Battery warning (SPEC §8: no silent downgrade on battery)

    /// Whether the lid tier on battery should ask first. Only true for the
    /// case the safety policy *permits*: at/below the low-battery cutoff, hot,
    /// or under "Only while charging", `setEnabled` refuses outright (and
    /// SPEC §8 says there is no "Continue" to offer there) — so this gate
    /// never fires on a case that would be refused two lines later anyway.
    private func shouldWarnOnBattery() -> Bool {
        guard !suppressBatteryWarningThisSession, !currentBattery.onAC else { return false }
        return SafetyEvaluator.reasonToDisable(battery: currentBattery,
                                               thermalSerious: thermalSerious(),
                                               settings: settings) == nil
    }

    /// One of the banner's buttons. See `BatteryWarningChoice` for what each
    /// choice means per context; the banner closes first so a re-trigger
    /// during the switch (e.g. the safety check re-firing) starts clean.
    func resolveBatteryWarning(_ choice: BatteryWarningChoice) {
        let context = batteryWarning
        batteryWarning = nil
        switch choice {
        case .keepLid:
            // Enabling: proceed for real, past this gate only. Power lost:
            // the tier never stopped — confirming is the whole action.
            if context == .enabling {
                setMode(.lidClosed, origin: .user, bypassBatteryWarning: true)
            }
        case .useIdle:
            setMode(.preventIdle, origin: .user)
        case .cancel:
            // Enabling: nothing was turned on; off is where it stays. Power
            // lost: "cancel" is the user declining the battery run, so the
            // tier comes off rather than sitting on until the cutoff.
            if context == .powerLost {
                setMode(.off, note: NSLocalizedString("已关闭——正在使用电池。", comment: "battery cancel"), origin: .safety)
            }
        }
    }

    /// The charger came out from under a running lid tier. Hard policy
    /// violations (cutoff, thermal, "Only while charging") are handled by
    /// `evaluateSafety` on the same tick — those are decisions the user
    /// already made in Settings. Everything else asks (SPEC §8), keeping the
    /// tier running while the banner is up: stopping or downgrading without
    /// asking is precisely what the spec forbids.
    private func handlePowerDisconnected() {
        guard mode == .lidClosed, batteryWarning == nil,
              shouldWarnOnBattery() else { return }
        batteryWarning = .powerLost
    }

    // MARK: Network monitoring + keep-alive

    /// The monitor hands over diffed events. Every event is logged — the
    /// morning-after timeline is half the feature — and an IP move is announced,
    /// but only while keep-alive is enabled: that's the setting that says this
    /// Mac is expected to be reached, and without the gate every DHCP renewal
    /// in the fleet would chirp.
    private func handleNetworkEvents(_ events: [NetworkEvent], snapshot: NetworkSnapshot) {
        networkStatus = snapshot
        for event in events {
            networkLog.append(NetworkLog.line(for: event, at: Date(), snapshot: snapshot))
            if case .ipv4Changed(let old, let new) = event, settings.networkKeepAliveEnabled {
                AppNotifier.post(String(
                    format: NSLocalizedString("本机 IP 已变化：%1$@ → %2$@",
                                              comment: "ip change notification"),
                    old ?? "-", new ?? "-"))
            }
        }
        // Any event may carry a new gateway (coming online, interface switch…).
        // `apply` is idempotent, so re-offering the intent is always safe.
        syncKeepAlive()
    }

    /// The single place keep-alive intent becomes process state. Called from
    /// init, `updateSettings`, and network events; idempotent inside the
    /// manager. A nil gateway (offline, or not yet sampled) simply holds off.
    private func syncKeepAlive() {
        keepAlive.apply(enabled: settings.networkKeepAliveEnabled,
                        intervalMinutes: settings.networkKeepAliveIntervalMinutes,
                        gateway: networkStatus?.gatewayIPv4)
    }

    // MARK: Helper lifecycle

    func refreshHelperStatus() {
        helperInstalled = helper.isEnabled
        helperNeedsApproval = helper.requiresApproval
        usingHelper = helperInstalled
    }

    /// The app's current build number (`CFBundleVersion`).
    private var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    private func storeCurrentHelperBuild() {
        store.saveLastHelperBuild(currentBuild)
    }

    /// After an app update the helper binary is re-signed and its launchd job can
    /// keep a stale launch record, so the daemon fails to start (EX_CONFIG) and
    /// XPC calls hang — the toggle then silently does nothing. On the first launch
    /// of a new build, probe the registered daemon; only if it's unreachable do we
    /// rebuild its registration (which may require re-approval). Healthy updates
    /// are left untouched, so they don't needlessly prompt for approval.
    private func refreshHelperRegistrationIfUpdated() {
        guard !currentBuild.isEmpty else { return }
        guard store.loadLastHelperBuild() != currentBuild else { return }
        storeCurrentHelperBuild()
        guard helper.isEnabled else { return }
        helper.checkReachable { [weak self] reachable in
            guard let self, !reachable else { return }
            self.repairHelper()
        }
    }

    /// Re-read helper status; if it just became usable (the user approved it while
    /// the app was running), pick up its keep-awake state and prompt a restart so
    /// the app fully switches onto the privileged helper.
    func recheckHelper() {
        let wasUsable = helperWasUsable
        refreshHelperStatus()
        helperWasUsable = usingHelper
        guard !wasUsable, usingHelper else { return }
        refreshState()
        // The daemon may be a different generation than the last probe —
        // re-check its capabilities and bring the wake event along.
        resetWakeCapability()
        syncRepeatingWake()
        promptRestartAfterHelperEnabled()
    }

    /// Tell the user the helper is now active and offer to relaunch. The privileged
    /// XPC connection is most reliable from a fresh launch, so a restart is the
    /// simplest way to finish setup.
    private func promptRestartAfterHelperEnabled() {
        // If this happened mid-onboarding, resume the flow after the relaunch.
        if onboardingActive { store.saveResumeOnboarding(true) }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("后台 Helper 已启用", comment: "alert title")
        alert.informativeText = NSLocalizedString("重启 NightCat 以完成与后台 Helper 的连接。", comment: "alert body")
        alert.addButton(withTitle: NSLocalizedString("立即重启", comment: "button"))
        alert.addButton(withTitle: NSLocalizedString("稍后", comment: "button"))
        if alert.runModal() == .alertFirstButtonReturn {
            relaunch()
        }
    }

    /// Spawn a fresh instance of the app, then terminate this one.
    func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSApp.terminate(nil)
        }
    }

    func installHelper() {
        // If the daemon is already registered and just awaiting approval, don't
        // re-register (that throws once pending and would swallow the open) —
        // just take the user to Login Items.
        if helper.requiresApproval {
            openLoginItems()
            return
        }
        do {
            try helper.register()
            let wasUsable = helperWasUsable
            refreshHelperStatus()
            helperWasUsable = usingHelper
            if helper.requiresApproval {
                lastError = NSLocalizedString("请在 系统设置 ▸ 登录项 中批准 NightCat。", comment: "helper approval")
                helper.openLoginItemsSettings()
            } else {
                lastError = nil
                // Rare: registered and immediately usable (already approved). Treat
                // it as the same enable transition the approval path would hit.
                if !wasUsable, usingHelper {
                    refreshState()
                    resetWakeCapability()
                    syncRepeatingWake()
                    promptRestartAfterHelperEnabled()
                }
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Open System Settings ▸ Login Items so the user can approve the helper.
    /// Kept separate from `installHelper()` so re-registration can never swallow
    /// the open.
    func openLoginItems() {
        lastError = NSLocalizedString("请在 系统设置 ▸ 登录项 中批准 NightCat。", comment: "helper approval")
        helper.openLoginItemsSettings()
        refreshHelperStatus()
    }

    // MARK: State

    /// Read the real `SleepDisabled` flag and bring the UI into step with it.
    ///
    /// Always read directly rather than asking the helper: the XPC reply is a
    /// plain `Bool`, so a `pmset` failure inside the daemon would arrive as a
    /// confident "off". Reading needs no privileges, so there's nothing to gain
    /// by routing it through root — and an unknown stays an unknown.
    func refreshState() {
        let token = sync.beginRead()
        power.readPowerStateAsync { [weak self] observed, schedOutput in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyObserved(observed, token)
                // 熄屏阻止者透明化:同一份 pmset -g 里顺带解析,不新增进程。
                // 合盖期我们自己持有的断言也会被点名——那不是第三方,过滤掉。
                let own = ProcessInfo.processInfo.processName
                let blocker = PowerParsers.displaySleepPreventer(pmsetG: schedOutput)
                    .map { raw in
                        raw.components(separatedBy: ", ")
                            .filter { $0.caseInsensitiveCompare(own) != .orderedSame }
                            .joined(separator: ", ")
                    } ?? ""
                // Same-value @Published writes still fire objectWillChange, and this
                // runs on every 30-second tick — only write on an actual flip.
                if self.displaySleepBlocker != blocker {
                    self.displaySleepBlocker = blocker
                }
                // The same read also carries the configured display-off timer —
                // the lock schedule's "what did the system hold" reference point.
                self.observedDisplaySleepMinutes =
                    PowerParsers.displaySleepMinutes(pmsetG: schedOutput)
            }
        }
    }

    /// The 30-second `pmset -g` poll doubles as the wake event's reality
    /// check: if the event we believe is armed has vanished (a manual
    /// `pmset repeat cancel`, NVRAM reset, another tool's overwrite), forget
    /// the belief so the next schedule change re-arms — and re-arm right now
    /// when the helper can do it silently. A tick must never surface the
    /// admin-prompt fallback, so with no capable helper the divergence is
    /// left for the next user action to heal.
    private func reconcileWakeBelief(with schedOutput: String) {
        guard believedWakeState != nil else { return }
        // An empty capture is a failed read, not an unarmed system — unknown
        // must never clear the belief.
        guard !schedOutput.isEmpty else { return }
        guard !RepeatingWake.isArmed(inSchedOutput: schedOutput) else { return }
        believedWakeState = nil
        store.saveBelievedWakeState(nil)
        // The attempt marker must go too, or the dedup guard would swallow the
        // immediate re-arm this function's doc promises.
        lastAttemptedWake = nil
        if wakeCapability == .supported {
            syncRepeatingWake()
        }
    }

    private func applyObserved(_ observed: Bool?, _ token: StateSync.ReadToken) {
        guard sync.shouldApply(token) else { return }   // superseded by a newer read or a write

        // A write we haven't confirmed owns the interpretation until it resolves:
        // a disagreement here is our own write failing to hold, not somebody
        // else's doing, and mustn't be reported as an external change.
        if let pending = pendingVerification {
            switch StateReconciler.resolve(pending, observed: observed) {
            case .stillUnverified:
                break
            case .confirmed:
                pendingVerification = nil
                verificationNotice = nil
                hasConfirmedState = true
            case .writeMismatch(let actual):
                pendingVerification = nil
                verificationNotice = StateReconciler.writeMismatchMessage(actual: actual)
                hasConfirmedState = true
                adoptSystemState(actual)
            }
            return
        }

        switch StateReconciler.reconcile(shown: isEnabled,
                                         hasBaseline: hasConfirmedState,
                                         observed: observed) {
        case .unknown:
            break                                       // keep the last-known state
        case .inSync:
            hasConfirmedState = true                    // no side effects, by construction
        case .adopt(let enabled):
            hasConfirmedState = true
            adoptSystemState(enabled)
        case .drift(let change):
            hasConfirmedState = true
            // The lid tier owns the flag, so a clear underneath an active lid
            // tier is a stolen choice, not a takeover to adopt: session
            // teardown in some remote-desktop tools (UU远程) resets
            // `disablesleep` when the viewer disconnects. Write it back —
            // rate-limited, so a determined writer surfaces as a visible
            // conflict instead of an endless 30-second rewrite loop. A user
            // who wants the tier off clicks the panel (origin .user), which
            // never reaches this path.
            if !change.nowEnabled, mode == .lidClosed {
                restoreClearedFlag()
            } else {
                externalNotice = change.nowEnabled
                    ? StateReconciler.externalTakeoverMessage(holders: externalSleepAssertionHolders())
                    : change.message
                adoptSystemState(change.nowEnabled)
            }
        }
    }

    /// Rate limiting for `restoreClearedFlag`: more than 3 clears inside
    /// 10 minutes means something is actively fighting us, and hammering the
    /// helper every poll would just churn XPC and pmset. Past the threshold the
    /// tier folds to off with an explicit notice — the user must resolve the
    /// conflict (or re-pick the tier) themselves.
    private var externalClearTimes: [Date] = []

    private func restoreClearedFlag() {
        let now = Date()
        externalClearTimes = externalClearTimes.filter { now.timeIntervalSince($0) < 600 }
        externalClearTimes.append(now)
        guard externalClearTimes.count <= 3, helperInstalled else {
            externalNotice = NSLocalizedString("保持唤醒被其他程序反复关闭，已停止自动恢复。请检查远程软件等工具的电源设置。", comment: "restore gave up")
            mode = .off
            caffeinate.apply(mode)
            manageHeartbeat()
            updateAutoOff(for: false)
            scheduleDirector.noteAdopted(active: false)
            AppNotifier.post(NSLocalizedString("保持唤醒被其他程序反复关闭，已停止自动恢复。", comment: "restore gave up"))
            return
        }
        let token = sync.beginMutation()
        helper.setKeepAwake(true) { [weak self] ok, err in
            guard let self, self.sync.shouldApply(token) else { return }
            if ok {
                self.externalNotice = NSLocalizedString("检测到保持唤醒被其他程序关闭，已自动恢复。", comment: "restored")
                self.pendingVerification = PendingVerification(target: true)
                self.verifySetApplied(target: true)
                // The restore itself runs every time; the *notification* is
                // throttled to once per 24h — against a periodic clearer
                // (e.g. UU远程's 10-minute sync) this is the difference
                // between informed and spammed. The panel notice stays live.
                // The quota is spent only when the system accepts the banner
                // (pending/denied authorization makes `add` fail), so a
                // not-yet-granted permission doesn't burn the window on
                // notifications that never showed.
                let defaults = UserDefaults.standard
                let last = defaults.object(forKey: "LastRestoreNotifiedAt") as? Date ?? .distantPast
                let now = Date()
                if now.timeIntervalSince(last) >= 24 * 3600 {
                    Task { @MainActor in
                        let body = NSLocalizedString("检测到保持唤醒被其他程序关闭，已自动恢复。", comment: "restored")
                        if await AppNotifier.postDelivered(body) {
                            defaults.set(now, forKey: "LastRestoreNotifiedAt")
                        }
                    }
                }
            } else {
                self.externalNotice = String(format: NSLocalizedString("保持唤醒被其他程序关闭，自动恢复失败：%@", comment: "restore failed"), err ?? NSLocalizedString("未知错误", comment: "unknown error"))
                self.mode = .off
                self.caffeinate.apply(self.mode)
                self.manageHeartbeat()
                self.updateAutoOff(for: false)
                self.scheduleDirector.noteAdopted(active: false)
                AppNotifier.post(NSLocalizedString("保持唤醒被其他程序关闭，自动恢复失败。", comment: "restore failed"))
            }
        }
    }

    /// Sleep-assertion holders other than ourselves, for attributing an
    /// externally-enabled flag (SPEC §9). Our own `caffeinate` shows up in
    /// `pmset -g assertions` holding `PreventUserIdleSystemSleep`, so the
    /// live pid is filtered out before attribution.
    private func externalSleepAssertionHolders() -> [String] {
        guard let out = Shell.capture("/usr/bin/pmset", ["-g", "assertions"]) else { return [] }
        var ownPids: Set<Int32> = []
        if let pid = caffeinate.runningPID { ownPids.insert(pid) }
        return PowerParsers.sleepAssertionHolders(pmsetAssertions: out)
            .filter { !ownPids.contains($0.pid) }
            .map { $0.processName }
    }

    /// Bring `mode` in line with reality *without* touching the flag, running
    /// the side effects `setEnabled` would have run for this state.
    ///
    /// Only ever reached for a real transition — `reconcile` returns `.inSync`
    /// when the values already agree — so the 30-second poll can't re-arm the
    /// auto-off timer or restart the heartbeat on every pass.
    private func adoptSystemState(_ enabled: Bool) {
        // An observed flag *is* the lid tier (ours, adopted; or someone else's,
        // which M4's external-takeover work will attribute). An observed-off
        // while a caffeinate tier is showing must keep that tier — it never
        // owned the flag, so there's nothing to turn off.
        if enabled {
            mode = .lidClosed
            if keepAwakeStartedAt == nil { keepAwakeStartedAt = Date() }
            // This 1 wasn't written by us, so the exit restore isn't ours to
            // issue either (SPEC §9): void any stale baseline rather than
            // clear someone else's session on quit. The crash-path watchdog
            // still covers the case where nobody restores at all.
            exitBaseline = nil
        } else if mode == .lidClosed {
            mode = .off
            keepAwakeStartedAt = nil
        }
        caffeinate.apply(mode)
        sync.beginMutation()            // supersede every read and write still in flight
        manageHeartbeat()
        updateAutoOff(for: mode != .off)
        // An adopted state wasn't written through `setEnabled`, so the
        // schedule's ownership bookkeeping needs this side door: an observed
        // off clears its claim (see `ScheduleDirector.noteAdopted`).
        scheduleDirector.noteAdopted(active: enabled)
        refreshScheduleStatus()
        if enabled {
            evaluateSafety()
        }
    }

    /// Switch the keep-awake tier. `.screen`/`.preventIdle` run or stop the
    /// App-layer caffeinate process; entering or leaving `.lidClosed` routes a
    /// write through the flag machinery, so auto mode's claim, read-back
    /// verification, and the heartbeat all stay consistent. A tier change that
    /// doesn't touch the flag lands immediately.
    ///
    /// SPEC §8: a *user* request for the lid tier on battery (with enough
    /// charge — the hard refusals stay inside `setEnabled`) parks on the
    /// battery warning banner instead of switching. `bypassBatteryWarning` is
    /// set only by the banner's own "Continue", which is the user confirming.
    func setMode(_ newMode: KeepAwakeMode,
                 note: String? = nil,
                 origin: SetOrigin = .user,
                 conditions: SafetySnapshot? = nil,
                 bypassBatteryWarning: Bool = false) {
        guard newMode != mode else { return }
        if newMode == .lidClosed, origin == .user,
           !bypassBatteryWarning, shouldWarnOnBattery() {
            batteryWarning = .enabling
            return
        }
        caffeinate.apply(newMode)
        let target = newMode == .lidClosed
        if target != isEnabled {
            // The flag has to move; the write's success lands the new mode.
            setEnabled(target, note: note, origin: origin,
                       conditions: conditions, landingMode: newMode)
        } else {
            mode = newMode
            lastError = note
        }
    }

    /// Write the `disablesleep` flag (the lid tier's channel). `note` is shown
    /// to the user on a successful change (used when an auto-pause or the
    /// auto-off timer disables it); nil clears any prior message. When `origin`
    /// is `.user` (the user acted on a control), a failure or policy refusal
    /// also pops a blocking alert so it can't go unnoticed; background callers
    /// pass their own origin to stay quiet.
    ///
    /// `landingMode` is the tier the UI lands on when the write concludes —
    /// callers switching tiers pass the tier they're switching *to*, since e.g.
    /// leaving the lid tier writes `false` but must land on that tier, not on
    /// `off`. Defaults to the flag's own Bool semantics (auto mode, the timer,
    /// safety — all of which operate the lid tier).
    ///
    /// `conditions` is the sample a caller already made its decision from. The
    /// safety check below still runs — this is not a bypass — but it runs against
    /// those conditions rather than a fresh reading, so a decision and the write
    /// it authorises can't be judged against different worlds. Callers that have
    /// no decision to be consistent with (the user flipping a control) omit it
    /// and get the fresh reading, which is what they want.
    func setEnabled(_ target: Bool,
                    note: String? = nil,
                    origin: SetOrigin = .user,
                    conditions: SafetySnapshot? = nil,
                    landingMode: KeepAwakeMode? = nil) {
        let land = landingMode ?? (target ? .lidClosed : .off)
        if StateReconciler.clearsExternalNotice(origin) { externalNotice = nil }
        let generation = sync.mutationGeneration
        guard target else {
            performWrite(target: false, note: note, origin: origin, landingMode: land)
            return
        }
        beginEnable(target: target, note: note, origin: origin,
                    conditions: conditions, landingMode: land, generation: generation)
    }

    /// The enable gate's reading half, split out of `setEnabled` so the fresh
    /// samples the safety policy needs are taken off the main thread. A user
    /// click used to sit through two synchronous `pmset` spawns here (battery
    /// + flag); the decision itself is unchanged.
    ///
    /// `generation` is the mutation count at entry, re-checked at every async
    /// step: the pipeline spans several background reads, and if anything else
    /// claimed a mutation meanwhile (a newer click, safety, the schedule), the
    /// stale enable must abandon silently — the last user action wins.
    private func beginEnable(target: Bool, note: String?, origin: SetOrigin,
                             conditions: SafetySnapshot?, landingMode: KeepAwakeMode,
                             generation: UInt64) {
        if let checked = conditions {
            concludeEnable(checked, target: target, note: note,
                           origin: origin, landingMode: landingMode, generation: generation)
            return
        }
        battery.readAsync { [weak self] info in
            Task { @MainActor [weak self] in
                guard let self, generation == self.sync.mutationGeneration else { return }
                let checked = SafetySnapshot(battery: info, thermalSerious: self.thermalSerious())
                self.concludeEnable(checked, target: target, note: note,
                                    origin: origin, landingMode: landingMode,
                                    generation: generation)
            }
        }
    }

    /// The enable gate's decision half. Refuses to enable if it would
    /// immediately violate the safety policy — returns before claiming a
    /// mutation, so nothing in flight is disturbed, which is exactly why a
    /// caller correcting an outstanding write must pass the conditions it
    /// decided from: a refusal here supersedes nothing.
    private func concludeEnable(_ checked: SafetySnapshot, target: Bool, note: String?,
                                origin: SetOrigin, landingMode: KeepAwakeMode,
                                generation: UInt64) {
        guard generation == sync.mutationGeneration else { return }
        if let blocker = SafetyEvaluator.reasonToDisable(battery: checked.battery,
                                                         thermalSerious: checked.thermalSerious,
                                                         settings: settings) {
            lastError = blocker.localizedMessage()
            if origin == .user {
                presentFailureAlert(target: target, message: blocker.localizedBlockedMessage())
            }
            return
        }
        // About to write 1: snapshot the flag for the exit restore (SPEC
        // §9). `capture` returns nil when it already reads 1 — someone
        // else's session — which also voids any earlier baseline of ours.
        // A failed read captures as false: same value the crash-path
        // watchdog would restore anyway, so it errs no harder than the
        // safety net already does. The read is async like every other
        // `pmset` spawn — the write only starts once it lands.
        power.readPowerStateAsync { [weak self] observed, _ in
            Task { @MainActor [weak self] in
                guard let self, generation == self.sync.mutationGeneration else { return }
                self.exitBaseline = ExitRestore.capture(current: observed ?? false)
                self.performWrite(target: target, note: note,
                                  origin: origin, landingMode: landingMode)
            }
        }
    }

    /// The write itself. A new write supersedes any older one, along with its
    /// pending verification.
    private func performWrite(target: Bool, note: String?, origin: SetOrigin,
                              landingMode: KeepAwakeMode) {
        let resultMessage = note
        pendingVerification = nil
        verificationNotice = nil
        let token = sync.beginMutation()

        if helperInstalled {
            helper.setKeepAwake(target) { [weak self] ok, err in
                guard let self, self.sync.shouldApply(token) else { return }   // superseded write
                if ok {
                    self.mode = landingMode
                    self.lastError = resultMessage
                    self.keepAwakeStartedAt = landingMode == .lidClosed ? Date() : nil
                    self.manageHeartbeat()
                    self.updateAutoOff(for: landingMode != .off)
                    self.scheduleDirector.noteWrite(origin: origin, landedActive: landingMode != .off)
                    self.refreshScheduleStatus()
                    if landingMode == .lidClosed { self.updateLidDisplaySleepPolling() }
                    // Deliberately not `hasConfirmedState`: the helper's success
                    // reply is a claim about the flag, not a reading of it.
                    self.pendingVerification = PendingVerification(target: target)
                    self.verifySetApplied(target: target)
                } else {
                    // Report it, then — for a user click — try the password path
                    // rather than leaving the click with no effect at all. A
                    // background origin (timer, safety, schedule) must NOT: its
                    // failures happen unattended, and an osascript password prompt
                    // nobody is there to answer is exactly the hazard, not a
                    // fallback. Those land as a visible error instead.
                    let message = err ?? NSLocalizedString("后台 Helper 未响应。", comment: "helper timeout")
                    self.lastError = message
                    if origin == .user {
                        self.writeViaAdminPrompt(target: target, note: resultMessage,
                                                 landingMode: landingMode, origin: origin, token: token)
                    } else {
                        self.recoverStateAfterFailedWrite()
                    }
                }
            }
        } else {
            writeViaAdminPrompt(target: target, note: resultMessage,
                                landingMode: landingMode, origin: origin, token: token)
        }
    }

    /// The password path: `pmset -a disablesleep` through `osascript` with
    /// administrator privileges.
    ///
    /// Used when no helper is installed — and as the fallback for a helper that
    /// is registered but not answering. A registered daemon can go unreachable
    /// without the app's own build number changing: its launchd record keeps
    /// pointing at whatever binary it was registered from, and a locally rebuilt
    /// bundle (hand-signed, same `CFBundleVersion`) leaves that record stale.
    /// `refreshHelperRegistrationIfUpdated` only probes when the build number
    /// changes, so nothing repairs it — and an XPC timeout reported as an error
    /// makes the toggle look broken rather than merely unprivileged. Falling
    /// through to here costs a password, but it moves the flag.
    ///
    /// Asynchronous (see `PowerManager.setSleepDisabled`), so the same
    /// superseded-write token the XPC path honours applies here too: a second
    /// click while the admin prompt is up wins, and this stale completion is
    /// dropped.
    private func writeViaAdminPrompt(target: Bool,
                                     note: String?,
                                     landingMode: KeepAwakeMode,
                                     origin: SetOrigin,
                                     token: StateSync.MutationToken) {
        // The completion arrives on a background thread (see PowerManager); the
        // state updates below are MainActor, so hop before touching them.
        power.setSleepDisabled(target) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.sync.shouldApply(token) else { return }
                if let error {
                    self.lastError = error.localizedDescription
                    if origin == .user { self.presentFailureAlert(target: target, message: error.localizedDescription) }
                    self.recoverStateAfterFailedWrite()
                } else {
                    self.mode = landingMode
                    self.lastError = note
                    self.keepAwakeStartedAt = landingMode == .lidClosed ? Date() : nil
                    self.updateAutoOff(for: landingMode != .off)
                    self.scheduleDirector.noteWrite(origin: origin, landedActive: landingMode != .off)
                    self.refreshScheduleStatus()
                    if landingMode == .lidClosed { self.updateLidDisplaySleepPolling() }
                    self.pendingVerification = PendingVerification(target: target)
                    self.verifySetApplied(target: target)
                }
            }
        }
    }

    /// After a write that reported failure we know nothing reliable about the
    /// flag — the write may still have landed. Go re-read it through the normal
    /// reconcile path rather than assigning `isEnabled` directly, so the token,
    /// baseline, and side effects all stay consistent.
    ///
    /// The baseline is dropped first so that read re-establishes it silently: if
    /// the flag did move, that was our own failed write, and blaming an external
    /// actor for it would be plainly wrong.
    private func recoverStateAfterFailedWrite() {
        hasConfirmedState = false
        refreshState()
    }

    /// The write reported success — read the flag back to see whether it landed.
    /// The read is async: this sits directly on the user's click path (the write
    /// completion), and a synchronous `pmset -g` spawn here froze the popover on
    /// every tier switch, worst on a long-running, loaded machine.
    private func verifySetApplied(target: Bool) {
        let token = sync.beginRead()
        power.readPowerStateAsync { [weak self] observed, _ in
            Task { @MainActor [weak self] in
                guard let self, self.sync.shouldApply(token) else { return }
                self.applyVerification(StateReconciler.verifyAfterSet(target: target, observed: observed),
                                       target: target)
            }
        }
    }

    /// Verification never writes to `lastError`: it keeps its own channel so
    /// clearing a caveat can't wipe a safety note or a helper error.
    private func applyVerification(_ outcome: StateReconciler.VerifyOutcome, target: Bool) {
        switch outcome {
        case .verified:
            pendingVerification = nil
            verificationNotice = nil
            hasConfirmedState = true
        case .unverified:
            // Keep `pendingVerification` — the next poll resolves it, and until
            // then the UI says plainly that the state isn't confirmed.
            verificationNotice = StateReconciler.unverifiedMessage(target: target)
        case .mismatch(let actual):
            pendingVerification = nil
            verificationNotice = StateReconciler.writeMismatchMessage(actual: actual)
            hasConfirmedState = true
            adoptSystemState(actual)
        }
    }

    /// Pop a blocking alert when a user-initiated toggle can't be applied, so the
    /// reason is impossible to miss. The inline `lastError` note still persists in
    /// the popover after the alert is dismissed.
    private func presentFailureAlert(target: Bool, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = target ? NSLocalizedString("无法保持 Mac 唤醒", comment: "alert title") : NSLocalizedString("无法关闭保持唤醒", comment: "alert title")
        alert.informativeText = message
        alert.addButton(withTitle: NSLocalizedString("好", comment: "button"))
        alert.runModal()
    }

    /// Re-register the privileged helper to refresh launchd's record, then report
    /// the outcome. Used both automatically (after a detected app update) and from
    /// the failure alert's "Reinstall Helper" action.
    func repairHelper() {
        helper.reregister { [weak self] error in
            guard let self else { return }
            self.refreshHelperStatus()
            self.storeCurrentHelperBuild()
            if let error {
                self.lastError = error.localizedDescription
            } else if self.helper.requiresApproval {
                self.lastError = NSLocalizedString("请在 系统设置 ▸ 登录项 中批准 NightCat，然后重试切换。", comment: "helper approval")
                self.helper.openLoginItemsSettings()
            } else {
                self.lastError = NSLocalizedString("后台 Helper 已重新安装——请重试切换。", comment: "helper reinstalled")
                // Fresh binary: forget the old capability verdict so the next
                // sync re-probes. Deliberately no sync here — this completion
                // runs on the launch-time auto-repair path too, and a wake
                // sync must never surface an admin prompt at launch.
                self.resetWakeCapability()
            }
        }
    }

    // MARK: Heartbeat (keeps the helper watchdog satisfied)

    private func manageHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        guard isEnabled, helperInstalled else { return }
        helper.heartbeat()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.helper.heartbeat() }
        }
    }

    // MARK: Auto-off timer

    /// Arm when keep-awake turns on, cancel when it turns off. A countdown
    /// already running isn't reset: switching between tiers keeps counting the
    /// same keep-awake session.
    private func updateAutoOff(for active: Bool) {
        if active {
            if autoOffTimer == nil { armAutoOff() }
        } else {
            cancelAutoOff()
        }
    }

    private func armAutoOff() {
        cancelAutoOff()
        // A hold the schedule started runs for the schedule's window, not for
        // a countdown: arming the persisted auto-off inside a window would
        // kill the scheduled hold mid-flight on every occurrence. A timer the
        // user explicitly picks during a window still arms (their call).
        guard isActive, autoOffMinutes > 0, !scheduleDirector.ownsActivation else { return }
        let deadline = AutoOff.deadline(from: Date(), minutes: autoOffMinutes)
        autoOffDeadline = deadline
        refreshAutoOffRemaining()
        // One repeating timer drives both the countdown label and the firing,
        // and only runs while a timer is actually armed.
        autoOffTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.autoOffTick() }
        }
    }

    private func cancelAutoOff() {
        autoOffTimer?.invalidate()
        autoOffTimer = nil
        autoOffDeadline = nil
        autoOffRemaining = ""
    }

    private func autoOffTick() {
        guard let deadline = autoOffDeadline else { return }
        if AutoOff.isExpired(deadline: deadline, now: Date()) {
            let minutes = autoOffMinutes
            cancelAutoOff()
            // SPEC §7: expiry releases every tier at once — straight to `off`
            // from wherever the countdown ran, never stepping down.
            let landed = AutoOff.modeOnExpiry(from: mode)
            // The run the lock was protecting is over; leave it on and the
            // picker would sit disabled at Off, demanding a confirmation whose
            // "may interrupt running tasks" caveat is no longer true.
            setModeLocked(false)
            setMode(landed,
                    note: String(format: NSLocalizedString("定时已到：已按 %@ 自动关闭。", comment: "timer expiry; duration"), AutoOff.optionLabel(minutes: minutes)),
                    origin: .autoOff)
            AppNotifier.post(NSLocalizedString("定时已到，保持唤醒已关闭。", comment: "timer expiry"))
        } else {
            refreshAutoOffRemaining()
        }
    }

    private func refreshAutoOffRemaining() {
        guard let deadline = autoOffDeadline else { autoOffRemaining = ""; return }
        autoOffRemaining = AutoOff.formatCountdown(AutoOff.remaining(deadline: deadline, now: Date()))
    }

    // MARK: Weekly schedule

    /// One scheduling beat, folded into the 30-second tick. Window-boundary
    /// precision is minutes, not seconds, so the shared tick is enough — and
    /// the first beat lands ~30s after launch, clear of the launch restore's
    /// asynchronous write (both intents say "on", but they must not race).
    ///
    /// Auto mode suspends the director entirely: two states deciding the same
    /// tier would fight, exactly why the auto-off countdown is inert there.
    private func scheduleTick() {
        defer { refreshScheduleStatus() }
        guard scheduleEnabled else { return }
        let directive = scheduleDirector.tick(now: .now,
                                              schedule: schedule,
                                              tierActive: isActive,
                                              autoModeOn: false)
        persistHandledWindowStartIfNeeded()
        switch directive {
        case .none:
            break
        case .enableLid:
            // Without the helper the write falls through to an admin password
            // prompt — pointless with nobody at the machine, which is exactly
            // when a schedule runs. The edge stays recorded; the window stays
            // dark until the next one.
            guard helperInstalled else { break }
            // Activation gate first: on a refused window (battery, heat) the
            // user gets the real reason, not a success notification for a
            // write that never happened. Reading async like every other pmset
            // sample; the gate only fires on window edges, but it still has
            // no business on the main thread, and a user action landing
            // during the read supersedes this enable via the generation
            // check below.
            let generation = sync.mutationGeneration
            battery.readAsync { [weak self] info in
                Task { @MainActor [weak self] in
                    guard let self, generation == self.sync.mutationGeneration else { return }
                    self.concludeScheduleWindowStart(SafetySnapshot(
                        battery: info, thermalSerious: self.thermalSerious()))
                }
            }
        case .disableLid:
            guard mode == .lidClosed else { break }
            setMode(.off,
                    note: NSLocalizedString("日程窗口结束，已自动关闭。", comment: "schedule end"),
                    origin: .schedule)
            AppNotifier.post(NSLocalizedString("日程窗口结束，保持唤醒已关闭。",
                                              comment: "schedule end"))
        }
    }

    /// The activation gate's decision half, fed the async battery sample.
    private func concludeScheduleWindowStart(_ conditions: SafetySnapshot) {
        if let blocker = SafetyEvaluator.reasonToBlockActivation(
            battery: conditions.battery,
            thermalSerious: conditions.thermalSerious,
            settings: settings) {
            lastError = blocker.localizedBlockedMessage()
            return
        }
        setMode(.lidClosed, origin: .schedule, conditions: conditions)
        AppNotifier.post(NSLocalizedString("日程窗口开始，合盖保持唤醒已开启。",
                                          comment: "schedule enable"))
    }

    private func persistHandledWindowStartIfNeeded() {
        guard scheduleDirector.lastHandledWindowStart != persistedHandledWindowStart else { return }
        persistedHandledWindowStart = scheduleDirector.lastHandledWindowStart
        store.saveHandledWindowStart(persistedHandledWindowStart)
    }

    /// The panel's schedule row, in three states: holding inside the window
    /// (ours), inside the window (someone else's hold), or waiting for the
    /// next one. Empty while the feature is off or auto mode owns the state.
    private func refreshScheduleStatus() {
        // Same-value @Published writes still fire objectWillChange, and this
        // runs on every 30-second tick — build first, assign only on change.
        func set(_ text: String) {
            if scheduleStatusText != text { scheduleStatusText = text }
        }
        guard scheduleEnabled else {
            set("")
            return
        }
        let now = Date()
        if schedule.contains(now) {
            if scheduleDirector.ownsActivation {
                let end = WeeklySchedule.date(fromMinute: schedule.endMinute)
                set(String(format: NSLocalizedString("日程保持中 · %@ 结束", comment: "schedule row; end time"),
                           end.formatted(date: .omitted, time: .shortened)))
            } else {
                set(NSLocalizedString("日程窗口内 · 手动控制优先",
                                      comment: "schedule row; a manual hold wins"))
            }
        } else if let next = schedule.nextStart(after: now) {
            set(String(format: NSLocalizedString("下次日程：%@", comment: "schedule row; next window"),
                       next.formatted(.dateTime.weekday(.abbreviated).hour().minute())))
        } else {
            set("")
        }
    }

    /// The schedule's switch. Turning it on evaluates immediately — enabling
    /// mid-window *is* the request; turning it off only gives up any hold
    /// claim, it never touches the running tier.
    func setScheduleEnabled(_ on: Bool) {
        guard on != scheduleEnabled else { return }
        scheduleEnabled = on
        store.saveScheduleEnabled(on)
        if on {
            // Flipping the master switch back on is a fresh authorization:
            // clear the attempt marker so a rule whose earlier write failed
            // (cancelled password, stale helper) gets a real retry instead of
            // being swallowed by the dedup.
            lastAttemptedWake = nil
            scheduleTick()
        } else {
            scheduleDirector.relinquish()
            refreshScheduleStatus()
        }
        syncRepeatingWake()
    }

    /// A new window rule. Evaluated right away, so the panel's schedule row
    /// and the tier agree with what the user just set rather than a beat later.
    func setSchedule(_ newSchedule: WeeklySchedule) {
        let clean = newSchedule.sanitized
        guard clean != schedule else { return }
        schedule = clean
        store.saveSchedule(clean)
        if scheduleEnabled { scheduleTick() }
        syncRepeatingWake()
    }

    // MARK: Repeating wake (system-level, survives sleep)

    /// Keep the system repeating wake event (`pmset repeat wake`) in step with
    /// the schedule, so a Mac that is already asleep when a window begins is
    /// woken by the system and the tier then follows on the next tick. Called
    /// from every schedule change and auto-mode flip; idempotent — an
    /// unchanged decision never touches pmset.
    ///
    /// Deliberately *not* called at launch: with the helper absent the
    /// fallback would pop an admin prompt out of nowhere, and an event armed
    /// by a previous session is still exactly as valid as the persisted
    /// schedule it was built from. Deliberately not cleaned up on quit either —
    /// the event must outlive the app to be worth anything.
    func syncRepeatingWake() {
        let decision = RepeatingWake.decision(enabled: scheduleEnabled,
                                              schedule: schedule)
        // Whatever is in flight may no longer match the latest state — checked
        // BEFORE any dedup, so a schedule turned off mid-register still queues
        // the cancel instead of letting the stale rule land unopposed. A replay
        // on landing re-dedups, so this costs nothing when it was already right.
        guard !wakeSyncInFlight else {
            wakeSyncPending = true
            return
        }
        // Nothing believed armed (never armed, or the poll saw it gone): a
        // .cancel would be a no-op write at best, and via the fallback an
        // admin prompt for it — never worth it. (Also keeps helper (re)install
        // transitions from wiping repeating events the user set themselves.)
        if case .cancel = decision, believedWakeState == nil {
            return
        }
        guard decision != lastAttemptedWake, decision != believedWakeState else { return }
        runWakeSync(decision)
    }

    private func runWakeSync(_ decision: RepeatingWake.Decision) {
        wakeSyncInFlight = true
        // One bookkeeping site for both write paths: the attempt marker (only
        // registers — a failed cancel must stay retryable) and the wire params.
        if case .register = decision { lastAttemptedWake = decision }
        let params = wakeParameters(for: decision)
        switch wakeCapability {
        case .unprobed:
            let generation = wakeProbeGeneration
            helper.fetchVersion { [weak self] version in
                guard let self else { return }
                // A reinstall may have swapped the daemon while this probe
                // was in flight; its verdict then describes a daemon that no
                // longer exists — discard it and re-evaluate from scratch.
                guard generation == self.wakeProbeGeneration else {
                    self.concludeWakeStep()
                    return
                }
                if RepeatingWake.isHelperSupported(version: version ?? "") {
                    self.wakeCapability = .supported
                    self.writeWake(decision, params: params)
                } else if version != nil {
                    // A definite old verdict is deliberately not cached: the
                    // next sync re-probes, so a later helper upgrade
                    // self-heals. THIS decision is written now through the
                    // admin-prompt fallback (the user is mid-edit, present).
                    self.writeWakeFallback(decision, params: params)
                } else if helperInstalled {
                    // Helper present but the probe got nothing (cold daemon,
                    // timeout): falling back would pop an admin password out
                    // of nowhere despite a helper that should work — surface
                    // it instead; the next sync re-probes.
                    self.finishWakeSync(decision, error: NSLocalizedString(
                        "无法探测后台 Helper 版本，定时唤醒未设置。", comment: "version probe failed"))
                } else {
                    // No helper at all: the wake event is still registrable,
                    // via the same admin prompt a lid-tier click would show.
                    self.writeWakeFallback(decision, params: params)
                }
            }
        case .supported:
            writeWake(decision, params: params)
        }
    }

    private func writeWake(_ decision: RepeatingWake.Decision, params: (mask: Int, minutes: Int, enabled: Bool)) {
        helper.setRepeatingWake(params.mask, minutes: params.minutes, enabled: params.enabled) { [weak self] ok, err in
            guard let self else { return }
            if ok {
                self.finishWakeSync(decision, error: nil)
            } else {
                // The daemon may have gone away or been swapped — forget the
                // capability so the next sync re-probes.
                self.resetWakeCapability()
                // Failure to CANCEL is the dangerous direction: a stale event
                // keeps waking the Mac with the schedule off, and the user
                // just acted on it — fall through to the admin-prompt path
                // rather than leave it armed. A failed register changes
                // nothing on the system, so it stays an error the next edit
                // can retry.
                if case .cancel = decision {
                    self.writeWakeFallback(decision, params: params)
                } else {
                    self.finishWakeSync(decision, error: err ?? NSLocalizedString("后台 Helper 未响应。", comment: "helper error"))
                }
            }
        }
    }

    private func writeWakeFallback(_ decision: RepeatingWake.Decision,
                                   params: (mask: Int, minutes: Int, enabled: Bool)) {
        power.setRepeatingWake(weekdayMask: params.mask, minutes: params.minutes, enabled: params.enabled) { [weak self] error in
            let message = error?.localizedDescription
            DispatchQueue.main.async {
                self?.finishWakeSync(decision, error: message)
            }
        }
    }

    private func finishWakeSync(_ decision: RepeatingWake.Decision, error: String?) {
        wakeSyncInFlight = false
        if let error {
            lastError = String(
                format: NSLocalizedString("定时唤醒设置失败：%@", comment: "repeating wake error"),
                error)
        } else {
            believedWakeState = decision
            store.saveBelievedWakeState(decision)
        }
        if wakeSyncPending {
            wakeSyncPending = false
            syncRepeatingWake()
        }
    }

    /// The daemon may have been replaced: forget the capability verdict and
    /// invalidate any probe in flight. The lock-schedule gate rides along —
    /// every site that invalidates the wake verdict has the same reason.
    private func resetWakeCapability() {
        wakeCapability = .unprobed
        wakeProbeGeneration += 1
        resetLockCapability()
    }

    private func resetLockCapability() {
        lockCapability = .unprobed
        lockProbeGeneration += 1
    }

    /// One async step of the sync (probe or write) concluded: re-evaluate the
    /// latest state from scratch.
    private func concludeWakeStep() {
        wakeSyncInFlight = false
        wakeSyncPending = false
        syncRepeatingWake()
    }

    /// `.cancel` carries no rule — pmset's cancel form ignores the parameters,
    /// and both write paths re-validate anyway.
    private func wakeParameters(for decision: RepeatingWake.Decision) -> (mask: Int, minutes: Int, enabled: Bool) {
        switch decision {
        case .register(let mask, let minutes): return (mask, minutes, true)
        case .cancel: return (0, 0, false)
        }
    }

    // MARK: Lock schedule (时段锁屏)

    /// The feature's switch. Turning it on captures the current system timer
    /// as the restore baseline (「按计划改锁屏」本身就意味着「结束后还回去」),
    /// then syncs right away; turning it off restores the baseline
    /// immediately — the switch-off is the request to hand the original
    /// timer back.
    func setLockScheduleEnabled(_ on: Bool) {
        guard on != lockScheduleEnabled else { return }
        lockScheduleEnabled = on
        store.saveLockScheduleEnabled(on)
        lockCaptureGeneration += 1
        if on {
            captureLockBaseline()
        } else {
            syncLockSchedule()
        }
    }

    /// A new set of segments. Evaluated right away, so the panel row and the
    /// system timer agree with what the user just set rather than a tick later.
    func setLockRules(_ rules: [LockScheduleRule]) {
        let clean = rules.map(\.sanitized)
        guard clean != lockScheduleRules else { return }
        lockScheduleRules = clean
        store.saveLockRules(clean)
        if lockScheduleEnabled { syncLockSchedule() }
    }

    func addLockRule() {
        setLockRules(lockScheduleRules + [.default])
    }

    /// Delete one row. By index, not by value: two identical rows are legal
    /// (add twice), and a value filter would delete them together.
    func removeLockRule(at index: Int) {
        var rules = lockScheduleRules
        guard rules.indices.contains(index) else { return }
        rules.remove(at: index)
        setLockRules(rules)
    }

    /// One lock-schedule beat (the tick calls this; so do the setters).
    ///
    /// Event-driven, not reconciling: the desired value is computed from the
    /// rules alone and written only when it differs from what we last
    /// commanded. A timer the user changes by hand mid-segment is therefore
    /// left alone until the next boundary — reconciling would overwrite
    /// their edit every 30 seconds. Outside every segment (or with the
    /// feature off) the target is the captured baseline.
    private func syncLockSchedule() {
        backfillLockBaselineIfPossible()
        let desired = LockSchedule.desiredLockMinutes(rules: lockScheduleRules,
                                                      enabled: lockScheduleEnabled,
                                                      now: Date())
        refreshLockPanelText()
        guard let target = desired ?? lockBaselineMinutes else { return }
        guard target != lockAppliedMinutes else { return }
        writeLockMinutes(target)
    }

    /// Baseline backfill: while the feature is on but no baseline exists
    /// (the enable-time read failed, or was superseded by a mutation), the
    /// tick stores the latest observed timer. `lockAppliedMinutes == nil` is
    /// the anti-poisoning key — once we have written a lock value, the
    /// cached reading no longer represents the user's original timer, so
    /// backfilling must never run past that point.
    private func backfillLockBaselineIfPossible() {
        guard lockScheduleEnabled,
              lockBaselineMinutes == nil,
              lockAppliedMinutes == nil,
              !lockWriteInFlight,
              let observed = observedDisplaySleepMinutes,
              LockSchedule.baselineDomain.contains(observed)
        else { return }
        storeLockBaseline(observed)
    }

    /// Enable must read the timer *fresh* from the system, never from the
    /// cached `observedDisplaySleepMinutes`: the off-path restore write is
    /// async, so for up to one tick after a disable the cache still holds
    /// the lock value — a cache-based fast path would store that as the
    /// baseline and the user's original value would be unrecoverable. The
    /// capture generation discards a read that outlives its enable (an
    /// off→on cycle between issue and landing).
    private func captureLockBaseline() {
        let generation = lockCaptureGeneration
        power.readPowerStateAsync { [weak self] _, schedOutput in
            Task { @MainActor [weak self] in
                guard let self, generation == self.lockCaptureGeneration else { return }
                self.concludeBaselineCapture(
                    PowerParsers.displaySleepMinutes(pmsetG: schedOutput))
            }
        }
    }

    private func concludeBaselineCapture(_ minutes: Int?) {
        guard lockScheduleEnabled else { return }
        guard let minutes else {
            // The read failed; the tick's backfill retries once a read lands.
            setLockScheduleError(NSLocalizedString(
                "无法读取系统关闭显示器时间，稍后自动重试。",
                comment: "lock schedule: baseline read failed"))
            return
        }
        guard LockSchedule.baselineDomain.contains(minutes) else {
            // Refusing loudly beats capturing an unrestorable baseline: the
            // restore path is the feature's core promise.
            lockScheduleEnabled = false
            store.saveLockScheduleEnabled(false)
            setLockScheduleError(String(
                format: NSLocalizedString("系统的关闭显示器时间为 %lld 分钟，超出时段锁屏可恢复的范围（0–1440），未开启。",
                                          comment: "lock schedule: baseline out of domain"),
                minutes))
            return
        }
        setLockScheduleError(nil)
        storeLockBaseline(minutes)
        syncLockSchedule()
    }

    private func storeLockBaseline(_ minutes: Int) {
        lockBaselineMinutes = minutes
        store.saveLockBaselineMinutes(minutes)
    }

    /// The panel's one-liner: only has something to say while the feature is
    /// on and a segment is active. Same-value guard — this runs every tick.
    private func refreshLockPanelText() {
        let text: String
        if let rule = lockScheduleRules.first(where: { $0.contains(Date()) }),
           lockScheduleEnabled {
            text = String(
                format: NSLocalizedString("锁屏 %@ · %@", comment: "lock schedule panel"),
                rule.timeRangeText, AutoOff.optionLabel(minutes: rule.lockMinutes))
        } else {
            text = ""
        }
        if lockSchedulePanelText != text {
            lockSchedulePanelText = text
        }
    }

    /// The one write path. Without a capable helper it stops at the version
    /// probe — a tick must never surface an admin prompt, so there is no
    /// fallback for this feature. A negative verdict is deliberately not
    /// cached: the next sync re-probes, so a later helper upgrade self-heals.
    private func writeLockMinutes(_ minutes: Int) {
        switch lockCapability {
        case .unprobed:
            let generation = lockProbeGeneration
            helper.fetchVersion { [weak self] version in
                guard let self else { return }
                // A reinstall may have swapped the daemon while this probe
                // was in flight — its verdict then describes a daemon that
                // no longer exists; drop it and let the next sync re-probe.
                guard generation == self.lockProbeGeneration else { return }
                if NightCatHelper.isVersion(version ?? "",
                                            atLeast: LockSchedule.minimumHelperVersion) {
                    self.lockCapability = .supported
                    self.writeLockMinutes(minutes)
                } else {
                    self.setLockScheduleError(version != nil
                        ? NSLocalizedString("后台 Helper 版本过旧，时段锁屏不可用。",
                                            comment: "lock schedule: helper too old")
                        : NSLocalizedString("无法连接后台 Helper，时段锁屏未设置。",
                                            comment: "lock schedule: helper unreachable"))
                }
            }
        case .supported:
            // Single-flight: a mid-flight change is remembered and replayed
            // once the current write settles — a DatePicker drag then costs
            // at most one root `pmset` per step beyond the first.
            if lockWriteInFlight {
                lockWritePendingMinutes = minutes
                return
            }
            lockWriteInFlight = true
            helper.setDisplaySleep(minutes) { [weak self] ok, err in
                guard let self else { return }
                self.lockWriteInFlight = false
                if ok {
                    self.lockAppliedMinutes = minutes
                    self.setLockScheduleError(nil)
                } else {
                    // The daemon may have gone away or been swapped — forget
                    // the capability so the next sync re-probes, and leave
                    // the applied marker unset so the next tick retries.
                    self.resetLockCapability()
                    self.lockAppliedMinutes = nil
                    self.setLockScheduleError(self.lockWriteFailureMessage(err))
                }
                // Replay the latest change, whatever the outcome: a failed
                // write left the applied marker unset, so the replay (through
                // the version probe) is the retry.
                if let pending = self.lockWritePendingMinutes {
                    self.lockWritePendingMinutes = nil
                    self.writeLockMinutes(pending)
                }
            }
        }
    }

    /// The daemon's rejection text is wire English ("invalid display sleep
    /// arguments"); surface it as something a user can act on.
    private func lockWriteFailureMessage(_ error: String?) -> String {
        if error == LockSchedule.invalidArgumentsMessage {
            return NSLocalizedString("锁屏时间超出支持范围，写入被拒绝。",
                                     comment: "lock schedule: rejected domain")
        }
        return error ?? NSLocalizedString("后台 Helper 未响应。", comment: "helper error")
    }

    private func setLockScheduleError(_ message: String?) {
        if lockScheduleError != message { lockScheduleError = message }
    }

    // MARK: Display sleep on closed lid

    /// `disablesleep` suppresses the lid-close path that normally turns the
    /// internal display off, so a Mac running the lid tier keeps its panel lit
    /// indefinitely. While the tier holds, poll the lid on a fast cadence —
    /// an in-process IOKit property read, cheap enough for seconds — and ask
    /// the display to sleep the moment the lid closes, so closing reads as
    /// instantly as it does without the tier. One sleep per close: a remote
    /// session that wakes the panel afterwards keeps it lit deliberately.
    private func updateLidDisplaySleepPolling() {
        guard mode == .lidClosed else {
            power.setDisplayWakeAssertion(false)
            stopLidPolling()
            displaySleepServedForLidClose = false
            restoreLidDim()
            return
        }
        guard let lidClosed = power.isLidClosed() else {
            // No lid (desktop) or unreadable: nothing to watch for.
            power.setDisplayWakeAssertion(false)
            stopLidPolling()
            restoreLidDim()
            return
        }
        if lidClosed {
            // 合盖期:熄屏策略归本 App。断言压住系统熄屏定时器——否则它
            // 每隔设定时长熄屏一次并把会话锁掉,和远程使用正面冲突;熄屏
            // 时点改由合盖边缘与宽限重熄决定。
            power.setDisplayWakeAssertion(true)
            // 压暗先于熄屏:亮度基线要在面板还亮着时采集——熄屏进行中
            // getter 读到的可能已是 0,拿 0 当基线会把每条恢复路径都变成
            // 「恢复到黑屏」。压暗先落袋,再熄屏,用户侧无感知差别。
            dimForClosedLid()
            if !displaySleepServedForLidClose {
                displaySleepServedForLidClose = true
                _ = power.sleepDisplayNow()
            }
            if lidDimEnabled && brightness.isAvailable {
                // 压暗生效期间保持快轮询:开盖后要在 2 秒内把亮度还回去,
                // 不能等 30 秒的 tick——用户会盯着一块黑屏。
                startLidPolling()
            } else {
                stopLidPolling()
            }
        } else {
            // 盖子开着:空闲熄屏归系统定时器,不持断言;快轮询守着合盖边缘。
            power.setDisplayWakeAssertion(false)
            displaySleepServedForLidClose = false
            restoreLidDim()
            startLidPolling()
        }
    }

    // MARK: Closed-lid dim (合盖压暗)

    /// Darken the built-in panel for the current closed lid: capture the user
    /// brightness once per dim (the nil-baseline guard makes repeated calls
    /// from the poll a no-op) and drive the backlight to zero. The framebuffer
    /// keeps rendering, so remote capture is untouched — that is the whole
    /// point where plain display sleep loses to remote tools that re-light
    /// the panel for their own frame grab. Safe to call when the feature is
    /// off or unavailable: every guard short-circuits to "nothing written".
    private func dimForClosedLid() {
        guard lidDimEnabled, lidDimBaseline == nil, brightness.isAvailable else { return }
        guard let current = brightness.userBrightness(), current > 0 else { return }
        lidDimBaseline = current
        store.saveLidDimBaseline(current)
        // 持久化在前,写入在后——但写入失败必须回滚:基线只在我们真的
        // 把亮度压下去时才成立。留着没兑现的基线,等于让崩溃修复去
        // 强写一个从未被我们动过的用户亮度。
        guard brightness.setUserBrightness(0) else {
            lidDimBaseline = nil
            store.saveLidDimBaseline(nil)
            return
        }
    }

    /// Give the displaced brightness back and retire the baseline — both the
    /// in-memory copy and the persisted crash-repair one. No-op when nothing
    /// is dimmed. Called on lid open, tier drop, feature toggle-off and quit.
    ///
    /// Order matters: the brightness write lands **before** either baseline
    /// copy is cleared. Clearing first opens a crash window where the panel
    /// sits at 0 with no persisted baseline — the one state the launch repair
    /// cannot fix. Writing first means a crash there leaves a redundant
    /// baseline, and the next launch harmlessly re-restores the same value.
    private func restoreLidDim() {
        guard let baseline = lidDimBaseline else { return }
        brightness.setUserBrightness(baseline)
        lidDimBaseline = nil
        store.saveLidDimBaseline(nil)
    }

    /// User toggle for the closed-lid dim. Toggling off while a dim is live
    /// (lid closed, tier running) restores immediately; toggling on mid-close
    /// is covered by the next poll's `dimForClosedLid`.
    func setLidDimEnabled(_ on: Bool) {
        guard on != lidDimEnabled else { return }
        lidDimEnabled = on
        store.saveLidDimEnabled(on)
        if !on { restoreLidDim() }
        updateLidDisplaySleepPolling()
    }

    private func stopLidPolling() {
        lidPollTimer?.invalidate()
        lidPollTimer = nil
    }

    private func startLidPolling() {
        guard lidPollTimer == nil else { return }
        lidPollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateLidDisplaySleepPolling() }
        }
    }

    /// The re-sleep half of the closed-lid story: the immediate sleep on lid
    /// close gets undone the moment a remote session lights the panel (its
    /// capture needs frames), and while that session is in use — pauses
    /// included — the panel must stay lit. This re-sleeps it only after
    /// `lidDisplaySleepGraceMinutes` of input silence. Remote-injected input
    /// resets the same idle clock, so an actively driven screen never sleeps;
    /// `pmset displaysleepnow` on an already-dark panel is a harmless no-op,
    /// and the crossed flag keeps the poll from re-firing it every 30 s.
    private func checkLidDisplaySleepInactivity() {
        guard mode == .lidClosed, displaySleepServedForLidClose else {
            displayIdleCrossedGrace = false
            return
        }
        let idle = CGEventSource.secondsSinceLastEventType(
            .combinedSessionState,
            eventType: CGEventType(rawValue: ~0)!)   // every input kind
        if idle >= TimeInterval(lidDisplaySleepGraceMinutes * 60) {
            guard !displayIdleCrossedGrace else { return }
            displayIdleCrossedGrace = true
            _ = power.sleepDisplayNow()
        } else {
            displayIdleCrossedGrace = false
        }
    }

    func setLidDisplaySleepGraceMinutes(_ minutes: Int) {
        guard (5...15).contains(minutes), minutes != lidDisplaySleepGraceMinutes else { return }
        lidDisplaySleepGraceMinutes = minutes
        store.saveLidDisplaySleepGraceMinutes(minutes)
    }

    // MARK: Battery + safety guard

    func tick() {
        // Backstop for the didBecomeActive observer: catch a helper approval even
        // if the app never lost/regained active state.
        recheckHelper()
        // Reconcile with the real flag every tick, not only while enabled:
        // polling only when we think it's on would structurally miss the case
        // where it was turned on behind our back.
        scheduleTick()
        updateLidDisplaySleepPolling()
        checkLidDisplaySleepInactivity()
        updateThermalNotification()
        refreshKeepAwakeDuration()
        updatePurchaseNudge()
        // Fallback resample: DHCP renewals that keep the same route don't move
        // the path and would otherwise never re-trigger a sample.
        networkMonitor.refreshNow()
        // Every pmset read below runs off the main thread (a synchronous spawn
        // here froze the popover once per tick, worst on a loaded machine);
        // results land back on the actor through the token discipline. One
        // battery sample feeds both the panel rows and the safety check.
        battery.readAsync { [weak self] info in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyBatterySample(info)
                self.evaluateSafety(battery: info)
            }
        }
        refreshState()
        // Keep the 时段锁屏 timer in step — event-driven: it writes only when
        // the desired value changed, so it never fights a manual edit.
        syncLockSchedule()
        // A wake register/cancel landing while this read is out supersedes it:
        // reconciling against the older sched output would wipe a belief the
        // write just established and re-arm redundantly. The next tick
        // re-reads.
        let wakeGeneration = sync.mutationGeneration
        power.readSchedAsync { [weak self] sched in
            Task { @MainActor [weak self] in
                guard let self, wakeGeneration == self.sync.mutationGeneration else { return }
                self.reconcileWakeBelief(with: sched)
            }
        }
    }

    /// Both exits rest a week: × says "not now", 购买 says "on it" — either
    /// way, licensed silences everything permanently.
    private static let purchaseNudgeRest: TimeInterval = 7 * 86400

    /// The in-panel support row: shows while due, and goes quiet on the
    /// user's terms — disappearing forever once a license is verified.
    func updatePurchaseNudge() {
        let now = Date()
        var due = licensedEmail == nil && now.timeIntervalSince(launchTime) >= 120
        if due, let snoozed = UserDefaults.standard.object(forKey: "PurchaseNudgeSnoozedAt") as? Date {
            due = now.timeIntervalSince(snoozed) >= Self.purchaseNudgeRest
        }
        // Same-value @Published writes still fire objectWillChange, and this
        // runs on every 30-second tick — only write on an actual flip.
        if panelPurchaseNudgeVisible != due {
            panelPurchaseNudgeVisible = due
        }
    }

    /// × on the support row: not interested right now — a week of quiet.
    func dismissPurchaseNudge() {
        UserDefaults.standard.set(Date(), forKey: "PurchaseNudgeSnoozedAt")
        panelPurchaseNudgeVisible = false
    }

    /// The panel row was tapped: record the contact (same week of quiet) and
    /// open Gumroad.
    func purchaseNudgeTapped() {
        UserDefaults.standard.set(Date(), forKey: "PurchaseNudgeSnoozedAt")
        panelPurchaseNudgeVisible = false
        LicenseManager.openPurchasePage()
    }

    /// Minute-granularity hold duration for the panel. Only the lid tier
    /// counts: screen/idle tiers don't write system state, so "how long has
    /// this been held" doesn't apply to them the same way.
    private func refreshKeepAwakeDuration() {
        guard let start = keepAwakeStartedAt else {
            keepAwakeDuration = ""
            return
        }
        let minutes = max(1, Int(Date().timeIntervalSince(start) / 60))
        keepAwakeDuration = minutes < 60
            ? String(format: NSLocalizedString("已保持 %lld 分钟", comment: "hold duration"),
                     minutes)
            : String(format: NSLocalizedString("已保持 %lld 小时 %lld 分钟", comment: "hold duration"),
                     minutes / 60, minutes % 60)
    }

    /// One-shot hot Mac notification under the notify-only policy: fires on the
    /// transition into serious and re-arms once the Mac cools down, so a
    /// sustained hot spell produces exactly one banner, not one every 30s.
    private var thermalNotifyShown = false
    private func updateThermalNotification() {
        let hot = thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        if hot {
            if settings.thermalPolicy == .notify, !thermalNotifyShown {
                thermalNotifyShown = true
                AppNotifier.post(NSLocalizedString("Mac 正在过热，请留意散热。", comment: "notify-only thermal"))
            }
        } else {
            thermalNotifyShown = false
        }
    }

    func refreshBattery() {
        battery.readAsync { [weak self] info in
            Task { @MainActor [weak self] in
                self?.applyBatterySample(info)
            }
        }
    }

    /// Publish one battery sample and run the charger-out edge check. Split
    /// from the reading so the tick can take one `pmset -g batt` spawn and
    /// feed both this and the safety check.
    private func applyBatterySample(_ info: BatteryInfo) {
        let wasOnAC = lastBatteryOnAC
        batteryPercent = info.percent
        batteryOnAC = info.onAC
        batteryDescription = "\(info.source) · \(info.percent)%"
        lastBatteryOnAC = info.onAC
        thermalState = ProcessInfo.processInfo.thermalState
        if let wasOnAC, wasOnAC, !info.onAC {
            handlePowerDisconnected()
        }
    }

    // MARK: Exit restoration (SPEC §9)

    /// Called from `applicationShouldTerminate` on a normal quit. Puts the
    /// flag back to the pre-takeover baseline — only when the lid tier is
    /// live *and* we own the takeover (a baseline exists). An externally-held
    /// flag (baseline nil) is left alone, and an off flag needs no write.
    ///
    /// Crash paths never reach this: the helper's 90-second watchdog writes 0
    /// there, and that unconditional net is deliberately untouched.
    func restoreOnExit() -> NSApplication.TerminateReply {
        // Dies with us anyway via `-w <pid>`; stopping it first keeps the exit
        // tidy and keeps it out of any last assertion listing.
        caffeinate.stop()
        keepAlive.stop()
        // The dim's ownership is unambiguous — a baseline exists only when we
        // wrote the zero — so it restores before the tier's guard below, which
        // can return early on tiers we don't own.
        restoreLidDim()
        guard isEnabled, exitBaseline != nil else { return .terminateNow }
        let value = ExitRestore.restoreValue(of: exitBaseline)
        if helperInstalled {
            helper.setKeepAwake(value) { _, _ in
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        // Fallback path: the admin prompt may appear (same as every other
        // write without the helper); cancelling it just leaves the flag as-is,
        // and the worst case equals the crash path's delayed 0.
        //
        // This one *waits*: the process is mid-terminate, and returning before
        // the write lands would let macOS finish quitting underneath it. The
        // completion comes back on a background thread, so a plain semaphore is
        // safe — no main-queue dispatch to deadlock against.
        let written = DispatchSemaphore(value: 0)
        power.setSleepDisabled(value) { _ in written.signal() }
        written.wait()
        return .terminateNow
    }
}
