import Foundation
import Testing
@testable import Latte

/// Reloj simulado: solo avanza cuando el test lo pide.
final class TestClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(minutes: Double) { now = now.addingTimeInterval(minutes * 60) }
}

/// Paso del tiempo con el reloj simulado: márgenes y sesiones que terminan sin esperar.
@MainActor
struct WakeControllerTimeTests {
    let preferences: Preferences
    let claude = FakeClaudeActivity()
    let clock = TestClock()
    let wake: WakeController

    init() {
        let defaults = UserDefaults(suiteName: "LatteTests.\(UUID().uuidString)")!
        preferences = Preferences(defaults: defaults)
        preferences.lowBatteryEnabled = false
        preferences.claudeWatch = true
        preferences.claudeAutoStart = true
        wake = WakeController(
            preferences: preferences, claude: claude, battery: FakeBattery(level: 100, onAC: true),
            clock: { [clock] in clock.now }
        )
    }

    private func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    /// Avanza el reloj y deja que Latte reaccione como si hubiera saltado su temporizador.
    private func pass(minutes: Double) async {
        clock.advance(minutes: minutes)
        wake.tick()
        await settle()
    }

    @Test func graceEndsFifteenMinutesAfterClaudeFinishes() async {
        await settle()
        claude.working = .code
        await settle()
        claude.working = nil
        await settle()
        #expect(abs((wake.remaining ?? 0) - 15 * 60) < 0.001)

        await pass(minutes: 14)
        #expect(wake.isClaudeHolding)
        await pass(minutes: 2)
        #expect(!wake.isActive)
    }

    @Test func newWorkDuringTheGraceKeepsLatteOn() async {
        await settle()
        claude.working = .code
        await settle()
        claude.working = nil
        await settle()
        await pass(minutes: 10)
        claude.working = .code
        await settle()

        await pass(minutes: 60)
        #expect(wake.isClaudeHolding)
        #expect(wake.remaining == nil)
    }

    /// Con la detección apagada, el margen termina a su hora aunque Claude siguiera.
    @Test func graceAfterTurningDetectionOffEndsOnTime() async {
        await settle()
        claude.working = .code
        await settle()
        preferences.claudeWatch = false
        await settle()

        await pass(minutes: 14)
        #expect(wake.isClaudeHolding)
        await pass(minutes: 2)
        #expect(!wake.isActive)
    }

    @Test func manualSessionEndsAndAnnouncesIt() async {
        preferences.claudeWatch = false
        var ended = 0
        wake.onSessionEnded = { _ in ended += 1 }
        wake.start(minutes: 30)
        await pass(minutes: 29)
        #expect(wake.session != nil)
        await pass(minutes: 2)
        #expect(wake.session == nil)
        #expect(ended == 1)
    }

    @Test func extendingTheGraceAddsTime() async {
        await settle()
        claude.working = .code
        await settle()
        claude.working = nil
        await settle()
        wake.extend(minutes: 15)
        await pass(minutes: 20)
        #expect(wake.isClaudeHolding)
        await pass(minutes: 11)
        #expect(!wake.isActive)
    }
}
