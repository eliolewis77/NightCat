import Foundation
import CoreGraphics

/// Internal-panel user brightness via CoreDisplay's private
/// `CoreDisplay_Display_SetUserBrightness` / brightness-getter entry points,
/// resolved with `dlopen`/`dlsym` so a missing symbol degrades to a
/// self-reported-unavailable controller instead of a crash.
///
/// Why not display *sleep*: sleeping the display pipeline is what the lid tier
/// already does at lid close — and exactly what a remote-control tool undoes,
/// because its capture needs live frames and several re-light the panel on
/// their own (assertion names like "UURemote Disable Display Sleep"). Panel
/// *brightness* is different: the framebuffer keeps rendering while the
/// backlight drops to zero, so the local panel reads as dark while remote
/// capture stays perfect. That is the state this controller provides.
///
/// The getter's name drifted across macOS releases — it shipped as
/// `…CopyUserBrightness` and answers to `…GetUserBrightness` on current
/// systems — so both are probed and either satisfies `isAvailable`.
/// Distributed notarized (not App Store), so private-framework use is
/// acceptable; if Apple renames everything, availability flips false and
/// callers skip the dim — nothing else in the lid tier depends on it.
final class DisplayBrightness {

    private let setUserBrightness: (@convention(c) (CGDirectDisplayID, Float) -> Void)?
    private let getUserBrightness: (@convention(c) (CGDirectDisplayID) -> Double)?

    init() {
        // CFBundleCreate on the framework directory returns nil outside a
        // full app session; dlopen of the binary works everywhere.
        let handle = dlopen("/System/Library/PrivateFrameworks/CoreDisplay.framework/CoreDisplay",
                            RTLD_LAZY)
        func symbol<T>(_ name: String, as _: T.Type) -> T? {
            guard let pointer = handle.flatMap({ dlsym($0, name) }) else { return nil }
            return unsafeBitCast(pointer, to: T.self)
        }
        setUserBrightness = symbol("CoreDisplay_Display_SetUserBrightness",
                                   as: (@convention(c) (CGDirectDisplayID, Float) -> Void).self)
        getUserBrightness = symbol("CoreDisplay_Display_CopyUserBrightness",
                                   as: (@convention(c) (CGDirectDisplayID) -> Double).self)
            ?? symbol("CoreDisplay_Display_GetUserBrightness",
                      as: (@convention(c) (CGDirectDisplayID) -> Double).self)
    }

    /// Both entry points are needed (capture a baseline *and* dim); with only
    /// one we could not restore what we changed, so that counts as absent.
    var isAvailable: Bool { setUserBrightness != nil && getUserBrightness != nil }

    /// The built-in panel, or nil on desktops / when no active display is
    /// builtin. The dim must only ever touch the internal panel — an external
    /// monitor's brightness is not ours to change.
    func builtinDisplay() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else { return nil }
        for id in ids[..<Int(count)] where CGDisplayIsBuiltin(id) != 0 {
            return id
        }
        return nil
    }

    /// The user brightness (the value the brightness keys control) of the
    /// built-in panel, 0…1. nil when unavailable.
    func userBrightness() -> Float? {
        guard let get = getUserBrightness, let display = builtinDisplay() else { return nil }
        return Float(get(display))
    }

    /// Write the user brightness of the built-in panel. Returns false when the
    /// controller is unavailable or no builtin panel exists — callers treat a
    /// false return as "nothing was written". A true return is a delivery,
    /// not a hardware confirmation: the C entry point returns void, so once
    /// the symbol resolves the call itself cannot be checked. Callers whose
    /// safety depends on the write (the dim's baseline) still pair it with
    /// rollback-on-false and a persisted baseline for the next launch.
    @discardableResult
    func setUserBrightness(_ value: Float) -> Bool {
        guard let set = setUserBrightness, let display = builtinDisplay() else { return false }
        set(display, value)
        return true
    }
}
