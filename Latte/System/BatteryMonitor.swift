import Foundation
import IOKit.ps
import Observation

/// Lo que `WakeController` necesita saber de la batería (simulable en pruebas).
protocol BatteryReading: AnyObject {
    /// `nil` en Macs sin batería.
    var status: BatteryStatus? { get }
    /// Escuchar los cambios de batería.
    var isMonitoring: Bool { get set }
    /// Relee el estado ahora.
    func refresh()
}

/// Lee el estado de la batería y avisa cuando cambia (sin sondeo: IOKit nos notifica).
@Observable
final class BatteryMonitor: BatteryReading {
    /// `nil` en Macs sin batería.
    private(set) var status: BatteryStatus?

    /// Solo escucha los cambios de batería si la pausa por batería baja está activada;
    /// si no, el estado se lee al abrir el panel o los ajustes.
    var isMonitoring = false {
        didSet {
            guard isMonitoring != oldValue else { return }
            isMonitoring ? startListening() : stopListening()
        }
    }

    @ObservationIgnored private var runLoopSource: CFRunLoopSource?

    init() {
        refresh()
    }

    private func startListening() {
        refresh()
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            let monitor = Unmanaged<BatteryMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.refresh() }
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            runLoopSource = source
        }
    }

    private func stopListening() {
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .defaultMode) }
        runLoopSource = nil
    }

    func refresh() {
        let current = Self.read()
        if current != status { status = current }
    }

    private static func read() -> BatteryStatus? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as NSArray?
        else { return nil }

        for source in sources {
            guard let info = IOPSGetPowerSourceDescription(blob, source as CFTypeRef)?
                .takeUnretainedValue() as? [String: Any],
                  info[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
            else { continue }

            let current = info[kIOPSCurrentCapacityKey] as? Int ?? 0
            let maximum = max(1, info[kIOPSMaxCapacityKey] as? Int ?? 100)
            return BatteryStatus(
                level: Int((Double(current) / Double(maximum) * 100).rounded()),
                isOnAC: info[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue,
                isCharging: info[kIOPSIsChargingKey] as? Bool ?? false
            )
        }
        return nil
    }
}
