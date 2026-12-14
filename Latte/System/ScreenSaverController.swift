import AppKit
import IOKit
import Observation

/// Arranca el salvapantallas de macOS y sigue su estado, el de las pantallas y el bloqueo.
@Observable
final class ScreenSaverController {
    private(set) var isRunning = false
    private(set) var isScreenLocked = false
    private(set) var areDisplaysAsleep = false

    @ObservationIgnored private var tokens: [NSObjectProtocol] = []
    /// Última señal de arranque: durante unos segundos no la contradecimos
    /// (las ventanas del salvapantallas tardan un poco en aparecer).
    @ObservationIgnored private var lastStartSignal = Date.distantPast

    private static let engineBundleID = "com.apple.ScreenSaver.Engine"
    private static let engineURL = URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app")

    init() {
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, "com.apple.screensaver.didstart") { $0.markStarted() }
        observe(distributed, "com.apple.screensaver.didstop") { $0.isRunning = false }
        observe(distributed, "com.apple.screenIsLocked") { $0.isScreenLocked = true }
        observe(distributed, "com.apple.screenIsUnlocked") { $0.isScreenLocked = false }

        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.screensDidSleepNotification.rawValue) { $0.areDisplaysAsleep = true }
        observe(workspace, NSWorkspace.screensDidWakeNotification.rawValue) { $0.areDisplaysAsleep = false }

        sync()
    }

    /// Inicia el salvapantallas ahora mismo.
    func start() {
        markStarted()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: Self.engineURL, configuration: configuration) { _, error in
            if let error { NSLog("Latte: couldn't start the screen saver: \(error)") }
        }
    }

    /// Comprueba si el salvapantallas está realmente en pantalla. El proceso
    /// `ScreenSaverEngine` puede seguir vivo después de cerrarse, así que miramos sus ventanas.
    func sync() {
        guard Date().timeIntervalSince(lastStartSignal) > 4 else { return }
        let visible = Self.engineHasVisibleWindows()
        if visible != isRunning { isRunning = visible }
    }

    /// Segundos de inactividad tras los que macOS inicia el salvapantallas (0 = nunca).
    static func systemDelay() -> Int? {
        let domain = "com.apple.screensaver" as CFString
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        let value = CFPreferencesCopyValue("idleTime" as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        return (value as? NSNumber)?.intValue
    }

    /// Segundos de inactividad del usuario, con el mismo contador que usa macOS para
    /// el salvapantallas y el apagado de pantalla (`HIDIdleTime`, que también respeta
    /// la actividad declarada por otras apps, como las de vídeo).
    nonisolated static func userIdleTime() -> TimeInterval {
        if let nanoseconds = hidIdleTime() { return TimeInterval(nanoseconds) / 1_000_000_000 }
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 } // kCGAnyInputEventType
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    // MARK: - Privado

    private func markStarted() {
        lastStartSignal = Date()
        isRunning = true
    }

    nonisolated private static func hidIdleTime() -> UInt64? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (value as? NSNumber)?.uint64Value
    }

    private static func engineHasVisibleWindows() -> Bool {
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: engineBundleID).map(\.processIdentifier))
        guard !pids.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return false }
        return windows.contains { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t else { return false }
            return pids.contains(pid)
        }
    }

    private func observe(_ center: NotificationCenter, _ name: String, _ apply: @escaping @MainActor (ScreenSaverController) -> Void) {
        let token = center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                apply(self)
            }
        }
        tokens.append(token)
    }
}
