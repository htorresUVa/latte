import Foundation
import Testing
@testable import Latte

/// La pregunta sobre Claude se abre cada vez que pasa a estar pendiente y solo se acepta
/// la respuesta a la pregunta abierta.
@MainActor
struct WakeControllerQuestionTests {
    let preferences: Preferences
    let claude = FakeClaudeActivity()
    let clock = TestClock()

    init() {
        let defaults = UserDefaults(suiteName: "LatteTests.\(UUID().uuidString)")!
        preferences = Preferences(defaults: defaults)
        preferences.lowBatteryEnabled = false
        preferences.claudeWatch = true
        preferences.claudeAutoStart = false
    }

    private func makeWake() -> WakeController {
        WakeController(
            preferences: preferences, claude: claude, battery: FakeBattery(level: 100, onAC: true),
            clock: { [clock] in clock.now }
        )
    }

    private func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    /// Sesión manual de 15 minutos que termina adelantando el reloj, sin esperar.
    private func runShortSession(_ wake: WakeController) async throws {
        wake.start(minutes: 15)
        await settle()
        #expect(wake.session != nil)
        clock.advance(minutes: 15)
        wake.tick()
        await settle()
        #expect(wake.session == nil)
    }

    // MARK: Cuándo se pregunta

    @Test func asksWhenClaudeIsAlreadyWorkingAtLaunch() async {
        claude.working = .code
        let wake = makeWake()
        await settle()
        #expect(wake.claudeQuestion != nil)
    }

    @Test func asksAgainWhenAManualSessionExpiresWhileClaudeWorks() async throws {
        let wake = makeWake()
        await settle()
        claude.working = .code
        await settle()
        let first = try #require(wake.claudeQuestion)

        try await runShortSession(wake)
        let second = try #require(wake.claudeQuestion)
        #expect(second != first)
    }

    @Test func automaticModeStartsWhenAManualSessionExpiresWhileClaudeWorks() async throws {
        preferences.claudeAutoStart = true
        let wake = makeWake()
        await settle()
        claude.working = .code
        await settle()
        wake.start(minutes: 30)
        #expect(!wake.isClaudeHolding)

        wake.deactivate()
        await settle()
        // Apagar a mano con Claude trabajando es un «no»: no se reactiva.
        #expect(!wake.isActive)

        claude.working = nil
        await settle()
        claude.working = .code
        await settle()
        try await runShortSession(wake)
        #expect(wake.isClaudeHolding)
    }

    /// En automático, si la sesión expira con Claude trabajando, Latte sigue activo por él
    /// sin avisar antes de que el Mac puede dormir.
    @Test func automaticModeDoesNotAnnounceTheEndWhileClaudeWorks() async throws {
        preferences.claudeAutoStart = true
        let wake = makeWake()
        var ended = 0
        wake.onSessionEnded = { _ in ended += 1 }
        await settle()
        claude.working = .code
        await settle()
        try await runShortSession(wake)
        #expect(wake.isClaudeHolding)
        #expect(ended == 0)
    }

    // MARK: El «no»

    @Test func notNowSilencesThatClaude() async {
        let wake = makeWake()
        await settle()
        claude.working = .code
        await settle()
        wake.declineClaude()
        await settle()
        #expect(wake.claudeQuestion == nil)
    }

    /// Caso encontrado al probar: apagar Latte con Claude Code trabajando y que después
    /// empiece la app de Claude sin que haya un momento sin ningún Claude.
    @Test func declineDoesNotCoverAnotherClaude() async {
        let wake = makeWake()
        await settle()
        claude.working = .code
        await settle()
        wake.start(minutes: 0)
        wake.deactivate()
        await settle()
        #expect(wake.claudeQuestion == nil)

        claude.working = .app
        await settle()
        #expect(wake.claudeQuestion != nil)
    }

    @Test func declineExpiresAfterTheGrace() async {
        let wake = makeWake()
        await settle()
        claude.working = .code
        await settle()
        wake.declineClaude()
        await settle()

        clock.advance(minutes: 14)
        wake.tick()
        await settle()
        #expect(wake.claudeQuestion == nil)

        clock.advance(minutes: 2)
        wake.tick()
        await settle()
        #expect(wake.claudeQuestion != nil)
    }

    @Test func closesTheQuestionWhenClaudeFinishes() async {
        let wake = makeWake()
        await settle()
        claude.working = .code
        await settle()
        claude.working = nil
        await settle()
        #expect(wake.claudeQuestion == nil)
    }

    // MARK: Respuestas

    @Test func answerToTheOpenQuestionKeepsAwake() async throws {
        let wake = makeWake()
        await settle()
        claude.working = .code
        await settle()
        wake.answerClaudeQuestion(try #require(wake.claudeQuestion))
        await settle()
        #expect(wake.isClaudeHolding)
        #expect(wake.claudeQuestion == nil)
    }

    /// Caso de la revisión: una respuesta tardía no sustituye una sesión manual posterior.
    @Test func lateAnswerDoesNotReplaceALaterManualSession() async throws {
        let wake = makeWake()
        await settle()
        claude.working = .code
        await settle()
        let question = try #require(wake.claudeQuestion)

        wake.start(minutes: 30)
        await settle()
        wake.answerClaudeQuestion(question)
        await settle()
        #expect(wake.session?.preset == 30)
        #expect(wake.claudeHold == nil)
        wake.deactivate()
    }

    @Test func answerToAnOlderQuestionIsIgnored() async throws {
        let wake = makeWake()
        await settle()
        claude.working = .code
        await settle()
        let old = try #require(wake.claudeQuestion)
        try await runShortSession(wake)
        let current = try #require(wake.claudeQuestion)

        wake.answerClaudeQuestion(old)
        await settle()
        #expect(wake.claudeHold == nil)
        #expect(wake.claudeQuestion == current)
    }
}
