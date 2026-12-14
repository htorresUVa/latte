import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let preferences = Preferences()
    private lazy var wake = WakeController(preferences: preferences)
    private var statusBar: StatusBarController?
    private lazy var settingsWindow = SettingsWindowController(wake: wake, preferences: preferences)
    private let hud = HUDController()
    private var observers: [AnyObject] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusBar = StatusBarController(wake: wake, preferences: preferences) { [weak self] in
            self?.showSettings()
        }

        HotKeyCenter.shared.onPress = { [weak self] in self?.hotKeyPressed() }
        observers.append(Observer({ [preferences] in preferences.hotKey }) { combo in
            HotKeyCenter.shared.register(combo)
        })

        wake.onSessionEnded = { [weak self] reason in self?.sessionEnded(reason) }
        Notifier.shared.onKeepAwakeForClaude = { [weak self] question in
            self?.wake.answerClaudeQuestion(question)
        }
        Notifier.shared.onOpenClaudeQuestion = { [weak self] in self?.statusBar?.showPanel() }
        // Un aviso por cada pregunta nueva; si ya no está abierta (respondida desde el panel,
        // Claude ha terminado…), el aviso sobra.
        observers.append(Observer({ [wake] in wake.claudeQuestion }) { question in
            if let question {
                Notifier.shared.askAboutClaude(question)
            } else {
                Notifier.shared.withdrawClaudeQuestion()
            }
        })

        if preferences.activateOnLaunch {
            wake.start(minutes: preferences.lastDuration)
        }

        // `make install` lo usa para dejar Latte como ítem de inicio de sesión.
        if ProcessInfo.processInfo.arguments.contains("--launch-at-login"), !LaunchAtLogin.isEnabled {
            try? LaunchAtLogin.set(true)
        }

        #if DEBUG
        handleDebugArguments()
        #endif
    }

    /// Menú «Ajustes…» (⌘,).
    @objc func showSettingsFromMenu(_ sender: Any?) {
        showSettings()
    }

    func showSettings(pane: SettingsPane? = nil) {
        statusBar?.closePanel()
        settingsWindow.show(pane: pane)
    }

    private func hotKeyPressed() {
        wake.toggle()
        guard preferences.showHUD else { return }
        hud.show(isActive: wake.isActive, mode: wake.mode, detail: hudDetail)
    }

    private var hudDetail: String {
        guard wake.isActive else { return String(localized: "Your Mac can sleep") }
        if let remaining = wake.remaining {
            return "\(wake.mode.title) · \(Format.compact(remaining))"
        }
        return String(localized: "\(wake.mode.title) · no limit")
    }

    private func sessionEnded(_ reason: WakeController.EndReason) {
        switch reason {
        case .expired:
            guard preferences.notifyOnEnd else { return }
            Notifier.shared.post(
                title: String(localized: "Latte session ended"),
                body: String(localized: "Your Mac can sleep normally again.")
            )
        case .lowBattery(let level):
            Notifier.shared.post(
                title: String(localized: "Latte paused"),
                body: String(localized: "Battery is down to \(level.formatted(.percent)). Your Mac can sleep again.")
            )
        }
    }

    #if DEBUG
    /// Argumentos para capturas y pruebas: --activate, --claude, --show-panel, --show-settings=<pane>, --show-hud, --close-after=<s>
    private func handleDebugArguments() {
        let arguments = ProcessInfo.processInfo.arguments
        func value(_ key: String) -> String? {
            arguments.first { $0.hasPrefix("--\(key)=") }.map { String($0.dropFirst(key.count + 3)) }
        }
        if let mode = value("mode").flatMap(WakeMode.init(rawValue:)) { preferences.mode = mode }
        if let minutes = value("activate").flatMap(Int.init) { wake.start(minutes: minutes) }
        else if arguments.contains("--activate") { wake.start(minutes: 0) }
        if arguments.contains("--claude") { wake.keepAwakeForClaude() }
        if arguments.contains("--show-panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.statusBar?.showPanel() }
        }
        if let pane = value("show-settings") {
            showSettings(pane: SettingsPane(rawValue: pane))
        }
        if let seconds = value("close-after").flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                self.statusBar?.closePanel()
                NSApp.windows.filter(\.isVisible).forEach { $0.performClose(nil) }
            }
        }
        if arguments.contains("--show-hud") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                self.hud.show(isActive: self.wake.isActive, mode: self.wake.mode, detail: self.hudDetail, duration: 30)
            }
        }
    }
    #endif
}
