import Foundation

final class HelperListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let service = HelperService()

    /// The app this helper belongs to, recovered from the label launchd started
    /// us with. The Debug and Release builds run separate daemons under separate
    /// labels, so each ends up demanding its own app and not the other's.
    private let appBundleID = NightCatHelper.appBundleID(
        fromLabel: ProcessInfo.processInfo.environment[NightCatHelper.machLabelEnvKey]
            ?? NightCatHelper.fallbackLabel
    )

    func listener(_ listener: NSXPCListener,
                  shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        // Require the peer be our app before handing it an object that runs as
        // root. Without this, the check amounts to "did something on this Mac
        // connect", which every process passes.
        //
        // `setCodeSigningRequirement` validates against the peer's audit token
        // on each message, so it has none of the PID-reuse race that inspecting
        // `processIdentifier` would. It must be set before `resume()`, and it is
        // an XPC error to set it twice — hence here, once, on a fresh connection.
        newConnection.setCodeSigningRequirement(
            NightCatHelper.codeSigningRequirement(appBundleID: appBundleID)
        )
        newConnection.exportedInterface = NSXPCInterface(with: NightCatHelperProtocol.self)
        newConnection.exportedObject = service
        newConnection.resume()
        return true
    }
}

/// The actual privileged work. Runs as root, so it can call `pmset` directly
/// with no admin prompt. Guards against a stuck-awake state with a watchdog.
final class HelperService: NSObject, NightCatHelperProtocol {
    private let queue = DispatchQueue(label: "com.eliokit.nightcat.helper.state")
    private var lastHeartbeat = Date()
    private var keepAwake = false
    private let watchdogTimeout: TimeInterval = 90
    private var watchdogTimer: DispatchSourceTimer?

    override init() {
        super.init()
        startWatchdog()
    }

    // MARK: NightCatHelperProtocol

    func setKeepAwake(_ enabled: Bool, withReply reply: @escaping (Bool, String?) -> Void) {
        queue.async {
            let result = self.runPmset(arguments: ["-a", "disablesleep", enabled ? "1" : "0"])
            if result.ok {
                self.keepAwake = enabled
                self.lastHeartbeat = Date()
            }
            reply(result.ok, result.error)
        }
    }

    func getState(withReply reply: @escaping (Bool) -> Void) {
        let out = Self.capture("/usr/bin/pmset", ["-g"]) ?? ""
        reply(PowerParsers.isSleepDisabled(pmsetG: out))
    }

    func heartbeat(withReply reply: @escaping (Bool) -> Void) {
        queue.async {
            self.lastHeartbeat = Date()
            reply(true)
        }
    }

    func version(withReply reply: @escaping (String) -> Void) {
        // The daemon is bundle-less, so a Shared constant is the only single
        // source of truth for "what does this helper implement". Bump when a
        // capability is added; each capability's caller gates on its own
        // minimum (`RepeatingWake` / `LockSchedule`), so older helpers keep
        // working for what they do implement.
        reply(NightCatHelper.protocolVersion)
    }

    func setRepeatingWake(_ weekdayMask: Int, minutes: Int, enabled: Bool,
                          withReply reply: @escaping (Bool, String?) -> Void) {
        queue.async {
            // Refuse anything outside the parameter domain before touching
            // pmset. The app normally pre-validates through the same Shared
            // constructor, so a rejection here means a misbehaving client —
            // it gets a failure, never a command.
            guard let args = RepeatingWake.pmsetArguments(
                weekdayMask: weekdayMask, minutes: minutes, enabled: enabled)
            else {
                reply(false, RepeatingWake.invalidArgumentsMessage)
                return
            }
            let result = self.runPmset(arguments: args)
            reply(result.ok, result.error)
        }
    }

    func setDisplaySleep(_ minutes: Int,
                         withReply reply: @escaping (Bool, String?) -> Void) {
        queue.async {
            // Refuse anything outside the parameter domain before touching
            // pmset — same discipline as `setRepeatingWake`: the app normally
            // pre-validates through the same Shared constructor, so a
            // rejection here means a misbehaving client.
            guard let args = LockSchedule.pmsetArguments(minutes: minutes) else {
                reply(false, LockSchedule.invalidArgumentsMessage)
                return
            }
            let result = self.runPmset(arguments: args)
            reply(result.ok, result.error)
        }
    }

    // MARK: Watchdog

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.keepAwake else { return }
            if Watchdog.shouldAutoRestore(lastHeartbeat: self.lastHeartbeat,
                                          now: Date(),
                                          timeout: self.watchdogTimeout) {
                _ = self.runPmset(arguments: ["-a", "disablesleep", "0"])
                self.keepAwake = false
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    // MARK: Shell

    @discardableResult
    private func runPmset(arguments: [String]) -> (ok: Bool, error: String?) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        proc.arguments = arguments
        let errPipe = Pipe()
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return (false, error.localizedDescription)
        }
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            let msg = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (false, msg.isEmpty ? "pmset exited \(proc.terminationStatus)" : msg)
        }
        return (true, nil)
    }

    private static func capture(_ path: String, _ args: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
        } catch {
            return nil
        }
        proc.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    }
}
