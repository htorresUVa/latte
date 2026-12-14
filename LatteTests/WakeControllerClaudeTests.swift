import Foundation
import Observation
import Testing
@testable import Latte

/// Actividad de Claude simulada: sin procesos reales ni instalación de Claude.
@Observable
final class FakeClaudeActivity: ClaudeActivity {
    var working: ClaudeActivityMonitor.Source?
    var isMonitoring = false {
        didSet { if !isMonitoring { working = nil } }
    }
}

@MainActor
struct WakeControllerClaudeTests {
    let preferences: Preferences
    let claude = FakeClaudeActivity()
    let wake: WakeController

    init() {
        let defaults = UserDefaults(suiteName: "LatteTests.\(UUID().uuidString)")!
        preferences = Preferences(defaults: defaults)
        preferences.lowBatteryEnabled = false
        preferences.claudeWatch = true
        preferences.claudeAutoStart = true
        wake = WakeController(preferences: preferences, claude: claude)
    }

    /// Deja que los observadores (que reaccionan en el siguiente ciclo) procesen los cambios.
    private func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    @Test func watchesOnlyWithDetectionOn() async {
        await settle()
        #expect(claude.isMonitoring)
        preferences.claudeWatch = false
        await settle()
        #expect(!claude.isMonitoring)
    }

    /// Caso de la revisión: Claude empieza, se desactiva la detección y termina el trabajo.
    /// Una actividad nueva durante el margen no debe renovar la sesión.
    @Test func turningDetectionOffLeavesAFixedGrace() async throws {
        await settle()
        claude.working = .code
        await settle()
        #expect(wake.isClaudeHolding)
        #expect(wake.claudeHold?.graceEnd == nil)

        preferences.claudeWatch = false
        await settle()
        #expect(!claude.isMonitoring)
        let end = try #require(wake.claudeHold?.graceEnd)
        #expect(end > Date())

        // Aunque llegara actividad (no debería: el sondeo está parado), el fin no cambia.
        claude.working = .code
        await settle()
        #expect(wake.claudeHold?.graceEnd == end)
    }

    @Test func detectionOffDoesNotStartLatte() async {
        preferences.claudeWatch = false
        await settle()
        claude.working = .code
        await settle()
        #expect(!wake.isActive)
    }

    @Test func manualSessionReplacesTheGrace() async {
        await settle()
        claude.working = .code
        await settle()
        preferences.claudeWatch = false
        await settle()
        wake.start(minutes: 30)
        #expect(wake.claudeHold == nil)
        #expect(wake.session != nil)
        wake.deactivate()
    }
}
