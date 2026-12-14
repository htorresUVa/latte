import Foundation
import Observation
import Testing
@testable import Latte

/// Batería simulada: el test decide el nivel y si está conectado el cargador.
@Observable
final class FakeBattery: BatteryReading {
    var status: BatteryStatus?
    var isMonitoring = false
    func refresh() {}

    init(level: Int, onAC: Bool) {
        status = BatteryStatus(level: level, isOnAC: onAC, isCharging: onAC)
    }

    func plugIn() { status?.isOnAC = true }
}

/// Claude con batería baja: no se ofrece lo que no va a surtir efecto y, al recuperar
/// la alimentación, se reevalúa si Claude sigue trabajando.
@MainActor
struct WakeControllerBatteryTests {
    let preferences: Preferences
    let claude = FakeClaudeActivity()
    let battery = FakeBattery(level: 10, onAC: false)
    let wake: WakeController
    /// Veces que se ha pedido la notificación de «¿Mantener despierto?».
    private let asked = Counter()

    final class Counter { var value = 0 }

    init() {
        let defaults = UserDefaults(suiteName: "LatteTests.\(UUID().uuidString)")!
        preferences = Preferences(defaults: defaults)
        preferences.lowBatteryEnabled = true
        preferences.lowBatteryThreshold = 20
        preferences.claudeWatch = true
        wake = WakeController(preferences: preferences, claude: claude, battery: battery)
        wake.onClaudeNeedsAnswer = { [asked] in asked.value += 1 }
    }

    private func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    // MARK: Preguntar

    @Test func lowBatteryDoesNotOfferKeepingAwake() async {
        preferences.claudeAutoStart = false
        await settle()
        claude.working = .code
        await settle()
        #expect(wake.isBatteryLow)
        #expect(!wake.claudeNeedsAnswer)
        #expect(asked.value == 0)
    }

    @Test func pluggingInAsksIfClaudeIsStillWorking() async {
        preferences.claudeAutoStart = false
        await settle()
        claude.working = .code
        await settle()
        battery.plugIn()
        await settle()
        #expect(wake.claudeNeedsAnswer)
        #expect(asked.value == 1)
    }

    @Test func pluggingInAfterClaudeFinishedDoesNotAsk() async {
        preferences.claudeAutoStart = false
        await settle()
        claude.working = .code
        await settle()
        claude.working = nil
        await settle()
        battery.plugIn()
        await settle()
        #expect(!wake.claudeNeedsAnswer)
        #expect(asked.value == 0)
    }

    // MARK: Automático

    /// Caso de la revisión: Claude empieza con batería baja y después se conecta el cargador.
    @Test func pluggingInStartsLatteInAutomaticMode() async {
        preferences.claudeAutoStart = true
        await settle()
        claude.working = .code
        await settle()
        #expect(!wake.isActive)

        battery.plugIn()
        await settle()
        #expect(wake.isClaudeHolding)
        #expect(wake.isActive)
    }

    @Test func turningOffTheLowBatteryPauseAlsoReevaluates() async {
        preferences.claudeAutoStart = true
        await settle()
        claude.working = .code
        await settle()
        preferences.lowBatteryEnabled = false
        await settle()
        #expect(wake.isClaudeHolding)
    }
}
