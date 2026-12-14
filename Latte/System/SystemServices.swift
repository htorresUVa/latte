import AppKit
import ServiceManagement
import UserNotifications

/// Abrir Latte al iniciar sesión (SMAppService).
enum LaunchAtLogin {
    static var status: SMAppService.Status { SMAppService.mainApp.status }
    static var isEnabled: Bool { status == .enabled }
    static var requiresApproval: Bool { status == .requiresApproval }

    static func set(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Notificaciones locales (fin de sesión, pausa por batería…).
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    /// Se conecta al centro de notificaciones la primera vez que hace falta, no al arrancar.
    private lazy var center: UNUserNotificationCenter = {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let keepAwake = UNNotificationAction(
            identifier: Self.keepAwakeAction,
            title: String(localized: "Keep awake"),
            options: []
        )
        let claude = UNNotificationCategory(
            identifier: Self.claudeCategory, actions: [keepAwake], intentIdentifiers: []
        )
        center.setNotificationCategories([claude])
        return center
    }()

    nonisolated private static let claudeCategory = "claude"
    nonisolated private static let claudeRequest = "claude-working"
    nonisolated private static let keepAwakeAction = "keep-awake"
    nonisolated private static let questionKey = "question"

    /// Se pulsó «Mantener despierto» en el aviso de Claude (con el identificador de su pregunta).
    var onKeepAwakeForClaude: ((UUID) -> Void)?
    /// Se pulsó el cuerpo del aviso de Claude.
    var onOpenClaudeQuestion: (() -> Void)?

    /// Pregunta si mantener despierto el Mac mientras Claude trabaja.
    func askAboutClaude(_ question: UUID) {
        let content = UNMutableNotificationContent()
        content.userInfo = [Self.questionKey: question.uuidString]
        content.title = String(localized: "Claude is working")
        content.body = String(localized: "Keep your Mac awake until it finishes, plus \(Preferences.claudeGraceMinutes) minutes?")
        content.categoryIdentifier = Self.claudeCategory
        content.sound = .default
        center.add(UNNotificationRequest(identifier: Self.claudeRequest, content: content, trigger: nil))
        claudeQuestionPosted = true
    }

    private var claudeQuestionPosted = false

    func withdrawClaudeQuestion() {
        guard claudeQuestionPosted else { return }
        claudeQuestionPosted = false
        center.removeDeliveredNotifications(withIdentifiers: [Self.claudeRequest])
    }

    @discardableResult
    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        guard content.categoryIdentifier == Self.claudeCategory else { return }
        let action = response.actionIdentifier
        let question = (content.userInfo[Self.questionKey] as? String).flatMap(UUID.init(uuidString:))
        await MainActor.run {
            switch action {
            case Self.keepAwakeAction: if let question { onKeepAwakeForClaude?(question) }
            case UNNotificationDefaultActionIdentifier: onOpenClaudeQuestion?()
            default: break
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

/// Enlaces a los paneles de Ajustes del Sistema.
enum SystemSettings {
    static func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openLockScreen() { open("com.apple.Lock-Screen-Settings.extension") }
    static func openScreenSaver() { open("com.apple.ScreenSaver-Settings.extension") }
}
