import AppKit

/// Punto de entrada en AppKit puro. Latte vive en la barra de menús: el ciclo de vida de
/// SwiftUI (escenas) solo ocuparía memoria desde el arranque. SwiftUI se carga para el
/// panel y los ajustes cuando se abren.
@main
enum LatteApp {
    static func main() {
        useSpaceEfficientMalloc()
        let app = NSApplication.shared
        // Como anfitriona de las pruebas, Latte no arranca: con los ajustes del usuario
        // vigilaría a Claude y enviaría notificaciones mientras corren los tests.
        let delegate = isTestHost ? nil : AppDelegate()
        app.delegate = delegate
        app.mainMenu = mainMenu()
        withExtendedLifetime(delegate) { app.run() }
    }

    private static var isTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestSessionIdentifier"] != nil
    }

    /// Malloc en modo «ahorro de memoria» (unos 3 MB menos en reposo y 9 MB menos tras usar
    /// el panel). Malloc lee la variable al arrancar el proceso, así que si no viene puesta
    /// (`LSEnvironment` de Info.plist la pone al abrir desde Finder o Spotlight, pero no
    /// desde la terminal y quizá tampoco al iniciar sesión) Latte se reemplaza a sí mismo con
    /// `execv`: mismo proceso y PID, antes de crear nada. Solo en Release, para no
    /// interferir con el depurador.
    private static func useSpaceEfficientMalloc() {
        #if !DEBUG
        let key = "MallocSpaceEfficient"
        guard getenv(key) == nil, setenv(key, "1", 1) == 0,
              let executable = Bundle.main.executablePath
        else { return }
        let arguments = [executable] + CommandLine.arguments.dropFirst()
        var argv = arguments.map { strdup($0) } + [nil]
        execv(executable, &argv)
        // Si `execv` falla, seguimos con el malloc normal.
        #endif
    }

    /// Menú mínimo para los atajos estándar (la barra no se ve: Latte es un agente).
    private static func mainMenu() -> NSMenu {
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            items.forEach(submenu.addItem)
            item.submenu = submenu
            return item
        }
        func item(_ title: String, _ action: Selector, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }

        let main = NSMenu()
        main.addItem(menu("Latte", [
            item(String(localized: "Settings…"), #selector(AppDelegate.showSettingsFromMenu(_:)), ","),
            .separator(),
            item(String(localized: "Quit Latte"), #selector(NSApplication.terminate(_:)), "q"),
        ]))
        main.addItem(menu(String(localized: "File"), [
            item(String(localized: "Close"), #selector(NSWindow.performClose(_:)), "w"),
        ]))
        main.addItem(menu(String(localized: "Edit"), [
            item(String(localized: "Undo"), Selector(("undo:")), "z"),
            item(String(localized: "Redo"), Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item(String(localized: "Cut"), #selector(NSText.cut(_:)), "x"),
            item(String(localized: "Copy"), #selector(NSText.copy(_:)), "c"),
            item(String(localized: "Paste"), #selector(NSText.paste(_:)), "v"),
            item(String(localized: "Select All"), #selector(NSText.selectAll(_:)), "a"),
        ]))
        main.addItem(menu(String(localized: "Window"), [
            item(String(localized: "Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"),
        ]))
        return main
    }
}
