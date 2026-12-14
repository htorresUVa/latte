import AppKit
import Observation

/// Cerebro de Latte: decide cuándo mantener el Mac despierto y con qué aserciones.
///
/// - Modo `display`: aserción de pantalla + sistema → ni reposo ni salvapantallas.
/// - Modo `screenSaver` (OLED): solo aserción de sistema → el Mac no duerme, pero
///   el salvapantallas y el apagado de pantalla siguen funcionando. Si el usuario
///   elige un tiempo propio, Latte retiene la pantalla hasta ese momento, lanza el
///   salvapantallas y la suelta para que pueda apagarse.
@Observable
final class WakeController {
    struct Session: Equatable {
        let start: Date
        var end: Date?
        /// Minutos del preset elegido (0 = sin límite); `nil` si se eligió una hora concreta.
        var preset: Int?
    }

    /// Latte se mantiene activo por Claude: mientras trabaja y un margen después.
    struct ClaudeHold: Equatable {
        /// Cuándo termina el margen; `nil` mientras Claude sigue trabajando.
        var graceEnd: Date?
        /// Claude ha trabajado durante esta sesión (si no, el margen es la espera a que empiece).
        var sawWork = false
        /// Qué Claude trabajaba por última vez (para el nombre en la barra de menús).
        var source: ClaudeActivityMonitor.Source = .code
    }

    /// «No» a un Claude concreto (apagar Latte o «Ahora no» mientras trabaja). Caduca para
    /// que varias sesiones encadenadas no lo dejen en pie para siempre.
    struct ClaudeDecline: Equatable {
        var source: ClaudeActivityMonitor.Source
        var until: Date
    }

    enum EndReason {
        case expired
        case lowBattery(Int)
    }

    let preferences: Preferences
    let screenSaver = ScreenSaverController()
    let battery: any BatteryReading
    let triggers = AppTriggerMonitor()
    let claude: any ClaudeActivity

    /// Sesión manual en curso.
    private(set) var session: Session?
    /// Reloj interno; avanza cada segundo mientras Latte está activo.
    private(set) var now = Date()
    /// La última sesión se cortó por batería baja.
    private(set) var pausedForBattery = false
    /// Apps disparadoras que el usuario ha desactivado a mano (hasta que se cierren).
    private(set) var suppressedTriggers: Set<String> = []
    /// Segundos de inactividad tras los que macOS lanza el salvapantallas (0 = nunca).
    private(set) var systemScreenSaverDelay: Int?
    /// Mantener despierto mientras Claude trabaja (y el margen al terminar).
    private(set) var claudeHold: ClaudeHold?
    /// El usuario ha dicho que no (o ha apagado Latte) mientras trabajaba este Claude.
    private(set) var claudeDeclined: ClaudeDecline?

    /// Pregunta abierta sobre Claude (panel y notificación). Cada vez que la pregunta pasa
    /// a estar pendiente tiene un identificador nuevo: una respuesta a otra anterior no vale.
    private(set) var claudeQuestion: UUID?

    @ObservationIgnored var onSessionEnded: ((EndReason) -> Void)?

    /// Hay una cuenta atrás en pantalla (el panel abierto): el reloj avanza cada segundo.
    /// Con el panel cerrado Latte solo se despierta cuando algo cambia de verdad.
    @ObservationIgnored var showsLiveClock = false {
        didSet {
            guard showsLiveClock != oldValue else { return }
            now = clock()
            scheduleTick()
        }
    }

    /// Hora actual. En pruebas se sustituye por un reloj que avanza a voluntad.
    @ObservationIgnored private let clock: () -> Date

    @ObservationIgnored private var displayAssertion: PowerAssertion?
    @ObservationIgnored private var systemAssertion: PowerAssertion?
    @ObservationIgnored private var ticker: Timer?
    /// Evita que App Nap retrase el reloj mientras hay una sesión.
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var saverArmed = true
    @ObservationIgnored private var batteryWasLow = false
    @ObservationIgnored private var observers: [AnyObject] = []
    @ObservationIgnored private var wakeToken: NSObjectProtocol?

    init(
        preferences: Preferences,
        claude: any ClaudeActivity = ClaudeActivityMonitor(),
        battery: any BatteryReading = BatteryMonitor(),
        clock: @escaping () -> Date = Date.init
    ) {
        self.clock = clock
        self.preferences = preferences
        self.claude = claude
        self.battery = battery
        now = clock()
        systemScreenSaverDelay = ScreenSaverController.systemDelay()
        batteryWasLow = isBatteryLow
        triggers.watched = preferences.triggerApps

        observers = [
            Observer({ [preferences] in preferences.triggerApps }) { [weak self] apps in
                self?.triggers.watched = apps
            },
            Observer({ [triggers] in triggers.running.map(\.bundleID) }) { [weak self] ids in
                guard let self else { return }
                suppressedTriggers.formIntersection(ids)
                applyPower()
            },
            // Solo se vigila con la detección activada.
            Observer({ [preferences] in preferences.claudeWatch }) { [weak self] watch in
                self?.claudeWatchChanged(watch)
            },
            Observer({ [claude] in claude.working }) { [weak self] source in
                self?.claudeWorkingChanged(source)
            },
            Observer({ [battery] in battery.status }) { [weak self] _ in
                self?.batteryChanged()
            },
            // Se decide por lo que pasa a estar pendiente, no por cuándo empieza Claude:
            // también al arrancar con Claude ya trabajando, al expirar una sesión manual
            // o al recuperar la alimentación.
            Observer({ [weak self] in self?.claudeIsUnattended ?? false }) { [weak self] unattended in
                self?.claudeUnattendedChanged(unattended)
            },
            Observer({ [preferences] in preferences.lowBatteryEnabled }) { [battery] enabled in
                battery.isMonitoring = enabled
            },
            Observer({ [screenSaver] in
                [screenSaver.isRunning, screenSaver.isScreenLocked, screenSaver.areDisplaysAsleep]
            }) { [weak self] _ in
                self?.applyPower()
            },
            Observer({ [preferences] in
                [preferences.mode.rawValue, "\(preferences.oledKeepDisplayOn)", "\(preferences.oledDelay)",
                 "\(preferences.lowBatteryEnabled)", "\(preferences.lowBatteryThreshold)",
                 "\(preferences.showTimeInMenuBar)"]
            }) { [weak self] _ in
                self?.saverArmed = true
                self?.applyPower()
            },
        ]

        wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    // MARK: - Estado derivado

    var mode: WakeMode { preferences.mode }

    /// Apps disparadoras abiertas que no han sido desactivadas a mano.
    var automaticApps: [TriggerApp] {
        triggers.running.filter { !suppressedTriggers.contains($0.bundleID) }
    }

    /// Activo porque hay una app disparadora abierta (sin sesión manual).
    var isAutomatic: Bool {
        session == nil && !automaticApps.isEmpty && !isBatteryLow
    }

    /// Activo por Claude (sin batería baja, igual que las apps disparadoras).
    var isClaudeHolding: Bool { claudeHold != nil && !isBatteryLow }

    var isActive: Bool { session != nil || isAutomatic || isClaudeHolding }

    /// «Claude Code» o «Claude» si Latte está activo por Claude (sin sesión manual).
    var claudeName: String? {
        guard session == nil, isClaudeHolding, let hold = claudeHold else { return nil }
        return hold.source == .app ? "Claude" : "Claude Code"
    }

    /// Hay una pregunta abierta sobre Claude.
    var claudeNeedsAnswer: Bool { claudeQuestion != nil }

    /// Claude trabaja, Latte está apagado y el usuario no ha dicho que no. Con batería baja
    /// no cuenta: activar Latte no tendría efecto. Contará al recuperar la alimentación.
    private var claudeIsUnattended: Bool {
        preferences.claudeWatch && claude.isWorking && claudeHold == nil && !isClaudeDeclined && !isActive
            && !isBatteryLow
    }

    /// El «no» sigue en pie: es para el Claude que trabaja ahora y no ha caducado.
    private var isClaudeDeclined: Bool {
        guard let decline = claudeDeclined, let working = claude.working else { return false }
        return decline.source == working && now < decline.until
    }

    /// Fin que se muestra: el de la sesión manual o, sin ella, el margen tras Claude.
    private var displayedEnd: (start: Date, end: Date)? {
        if let session {
            return session.end.map { (session.start, $0) }
        }
        if isClaudeHolding, let end = claudeHold?.graceEnd {
            return (end.addingTimeInterval(-Self.claudeGrace), end)
        }
        return nil
    }

    var remaining: TimeInterval? {
        guard let end = displayedEnd?.end else { return nil }
        return max(0, end.timeIntervalSince(now))
    }

    /// Fracción de tiempo que queda (1 = recién empezada).
    var progress: Double {
        guard let range = displayedEnd else { return 1 }
        let total = range.end.timeIntervalSince(range.start)
        guard total > 0 else { return 0 }
        return min(1, max(0, range.end.timeIntervalSince(now) / total))
    }

    var isBatteryLow: Bool {
        guard preferences.lowBatteryEnabled, let status = battery.status else { return false }
        return !status.isOnAC && status.level <= preferences.lowBatteryThreshold
    }

    /// Tras cuántos segundos de inactividad lanza Latte el salvapantallas (`nil` = lo hace macOS).
    var screenSaverTriggerDelay: Int? {
        guard mode == .screenSaver else { return nil }
        if preferences.oledDelay > 0 { return preferences.oledDelay }
        if preferences.oledKeepDisplayOn {
            // Con la pantalla retenida macOS no lo lanzará: lo hacemos nosotros con su mismo tiempo.
            let system = systemScreenSaverDelay ?? 0
            return system > 0 ? system : 300
        }
        return nil
    }

    /// El salvapantallas de macOS está en "Nunca" y Latte no lo va a lanzar.
    var screenSaverNeverStarts: Bool {
        mode == .screenSaver && screenSaverTriggerDelay == nil && systemScreenSaverDelay == 0
    }

    // MARK: - Acciones

    func toggle() {
        if isActive {
            deactivate()
        } else {
            start(minutes: preferences.lastDuration)
        }
    }

    /// Activa una sesión de `minutes` minutos (0 = sin límite).
    func start(minutes: Int) {
        preferences.lastDuration = minutes
        claudeHold = nil
        now = clock()
        session = Session(
            start: now,
            end: minutes > 0 ? now.addingTimeInterval(TimeInterval(minutes * 60)) : nil,
            preset: minutes
        )
        pausedForBattery = false
        applyPower()
    }

    /// Activa hasta una hora concreta (si ya ha pasado hoy, mañana).
    func start(until date: Date) {
        claudeHold = nil
        now = clock()
        var end = date
        while end <= now { end = end.addingTimeInterval(86_400) }
        session = Session(start: now, end: end, preset: nil)
        pausedForBattery = false
        applyPower()
    }

    func deactivate() {
        session = nil
        // Si Claude sigue trabajando, no volvemos a preguntar por él hasta que termine
        // (o caduque el «no»).
        declineClaude()
        claudeHold = nil
        // Si había apps disparadoras abiertas, respetamos la decisión hasta que se cierren.
        suppressedTriggers.formUnion(triggers.running.map(\.bundleID))
        applyPower()
    }

    func extend(minutes: Int) {
        if session == nil, var hold = claudeHold, let end = hold.graceEnd {
            hold.graceEnd = max(end, clock()).addingTimeInterval(TimeInterval(minutes * 60))
            claudeHold = hold
            scheduleTick()
            return
        }
        guard var session, let end = session.end else { return }
        session.end = max(end, clock()).addingTimeInterval(TimeInterval(minutes * 60))
        session.preset = nil
        self.session = session
        scheduleTick()
    }

    // MARK: - Claude

    static let claudeGrace = TimeInterval(Preferences.claudeGraceMinutes * 60)

    /// Mantiene el Mac despierto hasta que Claude termine, más el margen. Si ahora no está
    /// trabajando, espera ese margen a que empiece. Sustituye a la sesión manual.
    func keepAwakeForClaude() {
        now = clock()
        session = nil
        let working = claude.working
        claudeHold = ClaudeHold(
            graceEnd: working == nil ? now.addingTimeInterval(Self.claudeGrace) : nil,
            sawWork: working != nil,
            source: working ?? .code
        )
        claudeDeclined = nil
        pausedForBattery = false
        applyPower()
    }

    /// Respuesta «Mantener despierto» desde la notificación: solo si su pregunta sigue abierta.
    /// Así una respuesta tardía no sustituye una sesión iniciada después.
    func answerClaudeQuestion(_ question: UUID) {
        guard question == claudeQuestion else { return }
        keepAwakeForClaude()
    }

    /// «Ahora no»: no volver a preguntar por el Claude que trabaja ahora hasta que termine,
    /// como mucho durante el margen. Otro Claude que empiece sí se pregunta.
    func declineClaude() {
        now = clock()
        claudeDeclined = claude.working.map {
            ClaudeDecline(source: $0, until: now.addingTimeInterval(Self.claudeGrace))
        }
        scheduleTick()
    }

    /// Al desactivar la detección deja de sondear y, si Latte seguía activo por Claude,
    /// solo queda el margen con un fin fijo: ningún trabajo posterior lo renueva.
    private func claudeWatchChanged(_ watch: Bool) {
        claude.isMonitoring = watch
        guard !watch else { return }
        now = clock()
        if claudeHold != nil, claudeHold?.graceEnd == nil {
            claudeHold?.graceEnd = now.addingTimeInterval(Self.claudeGrace)
        }
        claudeDeclined = nil
        applyPower()
    }

    private func claudeWorkingChanged(_ source: ClaudeActivityMonitor.Source?) {
        now = clock()
        if let source {
            claudeIsWorking(source)
        } else {
            if claudeHold != nil, claudeHold?.graceEnd == nil {
                claudeHold?.graceEnd = now.addingTimeInterval(Self.claudeGrace)
            }
            claudeDeclined = nil
        }
        applyPower()
    }

    /// Claude trabaja: si Latte ya estaba activo por él, deja de contar el margen.
    private func claudeIsWorking(_ source: ClaudeActivityMonitor.Source) {
        // Un aviso tardío del monitor tras desactivar la detección no cuenta.
        guard preferences.claudeWatch, claudeHold != nil else { return }
        claudeHold?.graceEnd = nil
        claudeHold?.sawWork = true
        claudeHold?.source = source
    }

    /// Claude ha pasado a trabajar sin que Latte esté activo: en automático se activa;
    /// si no, se abre una pregunta nueva. Al dejar de estarlo, la pregunta se cierra.
    private func claudeUnattendedChanged(_ unattended: Bool) {
        guard unattended else {
            claudeQuestion = nil
            return
        }
        if preferences.claudeAutoStart {
            now = clock()
            claudeHold = ClaudeHold(graceEnd: nil, sawWork: true, source: claude.working ?? .code)
            applyPower()
        } else {
            claudeQuestion = UUID()
        }
    }

    /// Relee ajustes del sistema y batería (al abrir el panel, por ejemplo).
    func refreshEnvironment() {
        systemScreenSaverDelay = ScreenSaverController.systemDelay()
        battery.refresh()
        triggers.refresh()
        now = clock()
    }

    // MARK: - Energía

    private func applyPower() {
        let active = isActive
        let wantsDisplay = active && needsDisplayAssertion

        if active, systemAssertion == nil {
            systemAssertion = PowerAssertion(.preventSystemSleep, reason: "Latte is keeping the Mac awake")
        } else if !active {
            systemAssertion?.release()
            systemAssertion = nil
        }

        if wantsDisplay, displayAssertion == nil {
            displayAssertion = PowerAssertion(.preventDisplaySleep, reason: "Latte is keeping the display on")
        } else if !wantsDisplay {
            displayAssertion?.release()
            displayAssertion = nil
        }

        if !active { saverArmed = true }
        scheduleTick()
    }

    private var needsDisplayAssertion: Bool {
        switch mode {
        case .display:
            return true
        case .screenSaver:
            if preferences.oledKeepDisplayOn { return true }
            // Tiempo propio: retenemos la pantalla hasta lanzar el salvapantallas;
            // después la soltamos para que macOS pueda apagarla.
            if preferences.oledDelay > 0 { return !screenSaver.isRunning }
            return false
        }
    }

    private func batteryChanged() {
        let low = isBatteryLow
        defer { batteryWasLow = low }
        if low, !batteryWasLow, session != nil {
            session = nil
            pausedForBattery = true
            onSessionEnded?(.lowBattery(battery.status?.level ?? 0))
        } else if !low {
            pausedForBattery = false
        }
        applyPower()
    }

    // MARK: - Reloj

    /// Programa el siguiente despertar justo cuando hace falta: fin de la sesión, cambio
    /// del minuto en la barra de menús o momento de lanzar el salvapantallas. Sin nada
    /// pendiente no hay temporizador y App Nap puede dormir a Latte.
    private func scheduleTick() {
        ticker?.invalidate()
        ticker = nil

        guard let interval = nextTickInterval() else {
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
            return
        }

        // Evita que App Nap retrase un despertar que tiene hora (fin de sesión, salvapantallas).
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Latte session in progress"
            )
        }
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Margen amplio para que macOS agrupe el despertar con otros cuando no corre prisa.
        timer.tolerance = interval >= 10 ? min(2, interval * 0.1) : 0.1
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func nextTickInterval() -> TimeInterval? {
        var next = TimeInterval.infinity
        // Al caducar el «no» hay que volver a mirar a Claude, aunque Latte esté apagado.
        if let until = claudeDeclined?.until {
            next = max(0, until.timeIntervalSince(clock())) + 0.05
        }
        guard isActive else { return next.isFinite ? next : nil }

        if showsLiveClock { next = 1 }

        if let end = claudeHold?.graceEnd {
            next = min(next, max(0, end.timeIntervalSince(clock())) + 0.05)
        }

        if let end = displayedEnd?.end {
            let remaining = max(0, end.timeIntervalSince(clock()))
            next = min(next, remaining + 0.05)
            if preferences.showTimeInMenuBar {
                // `Format.compact` cambia al cruzar cada minuto (y cada segundo en el último).
                let toNextMinute = remaining.truncatingRemainder(dividingBy: 60)
                next = min(next, remaining <= 60 ? 1 : (toNextMinute < 0.05 ? 60 : toNextMinute) + 0.05)
            }
        }

        // Con la pantalla apagada o bloqueada no hay nada que vigilar: los avisos de
        // encendido y desbloqueo vuelven a programar el reloj.
        if let delay = screenSaverTriggerDelay, !screenSaver.isScreenLocked, !screenSaver.areDisplaysAsleep {
            if screenSaver.isRunning {
                // Respaldo por si se pierde el aviso de que el salvapantallas ha terminado.
                next = min(next, 30)
            } else {
                let idle = ScreenSaverController.userIdleTime()
                let untilTrigger = TimeInterval(delay) - idle
                // Ya lanzado y sin actividad del usuario: miramos de vez en cuando para rearmar.
                next = min(next, saverArmed ? max(1, untilTrigger) : 10)
            }
        }

        return next.isFinite ? next : nil
    }

    /// Lo llama el temporizador al llegar la hora prevista; las pruebas, tras avanzar el reloj.
    func tick() {
        now = clock()
        if let decline = claudeDeclined, now >= decline.until { claudeDeclined = nil }
        var expired = false
        if let end = claudeHold?.graceEnd, now >= end {
            claudeHold = nil
            expired = true
        }
        if let end = session?.end, now >= end {
            session = nil
            expired = true
        }
        if expired {
            // En automático, si Claude sigue trabajando, Latte pasa a estar activo por él
            // ahora mismo: así no se avisa de que el Mac puede dormir para reactivarse después.
            if claudeIsUnattended, preferences.claudeAutoStart {
                claudeUnattendedChanged(true)
            }
            applyPower()
            // Solo avisamos si de verdad el Mac ya puede dormir.
            if !isActive { onSessionEnded?(.expired) }
            return
        }
        checkScreenSaverTrigger()
        scheduleTick()
    }

    private func checkScreenSaverTrigger() {
        guard isActive, mode == .screenSaver else { return }
        if preferences.oledKeepDisplayOn, preferences.oledDelay == 0 {
            let delay = ScreenSaverController.systemDelay()
            if delay != systemScreenSaverDelay { systemScreenSaverDelay = delay }
        }
        guard let delay = screenSaverTriggerDelay else { return }

        if screenSaver.isRunning {
            // Corrige el estado si nos perdimos el aviso de fin.
            screenSaver.sync()
            return
        }
        guard !screenSaver.isScreenLocked, !screenSaver.areDisplaysAsleep else { return }

        let idle = ScreenSaverController.userIdleTime()
        if idle < TimeInterval(delay) - 0.5 {
            saverArmed = true
        } else if saverArmed {
            saverArmed = false
            screenSaver.sync()
            if !screenSaver.isRunning { screenSaver.start() }
        }
    }
}
