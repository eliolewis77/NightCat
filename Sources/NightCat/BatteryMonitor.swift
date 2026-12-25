import Foundation

/// Reads battery level + power source by parsing `pmset -g batt`.
/// TODO (M2): switch to IOPowerSources for live notifications.
struct BatteryMonitor {
    func read() -> BatteryInfo {
        let out = Shell.capture("/usr/bin/pmset", ["-g", "batt"]) ?? ""
        return BatteryParsers.parse(pmsetBatt: out)
    }

    /// `read()` off the main thread — one `pmset -g batt` spawn per call,
    /// which has no business sitting on the main actor. Serial queue: two
    /// overlapping samples must land in issue order, or the charger-out edge
    /// check on an older sample can re-trigger the battery banner. Delivered
    /// on that queue; callers hop back themselves.
    private static let readQueue = DispatchQueue(label: "com.eliokit.nightcat.battery.reads",
                                                 qos: .utility)
    func readAsync(completion: @escaping (BatteryInfo) -> Void) {
        Self.readQueue.async {
            completion(self.read())
        }
    }
}
