import AppKit
import Darwin
import Observation
import OSLog

/// Lo que `WakeController` necesita saber de la actividad de Claude (simulable en pruebas).
protocol ClaudeActivity: AnyObject {
    /// Qué Claude está trabajando ahora mismo (`nil` = ninguno).
    var working: ClaudeActivityMonitor.Source? { get }
    /// Sondear la actividad. Al desactivarlo, `working` pasa a `nil`.
    var isMonitoring: Bool { get set }
}

extension ClaudeActivity {
    var isWorking: Bool { working != nil }
}

/// Detecta si Claude está **trabajando** (no solo abierto), sin permisos especiales.
///
/// **Claude Code** (terminal, IDE o la pestaña Code de la app) se reconoce por la ruta
/// de su ejecutable, se instale como se instale, y se considera ocupado con cualquiera
/// de estas señales:
/// - Tiene un `caffeinate` hijo: lo lanza mientras trabaja si su ajuste
///   `keepAwakeWhileWorking` está activado (lo está por defecto). Señal inmediata.
/// - Escribe en su transcript (`~/.claude/projects` o `CLAUDE_CONFIG_DIR`): cada mensaje,
///   respuesta y resultado de herramienta se guarda al momento. Cubre los modos sin
///   interfaz (IDE, SDK, app de escritorio).
/// - Gasta CPU: en el terminal anima el indicador mientras trabaja (~5 %); esperando
///   al usuario está a 0 %. Para empezar exige además actividad reciente en el transcript,
///   así escribir un mensaje largo no cuenta como trabajo.
/// - Ejecuta un comando: la herramienta Bash lanza cada comando en un shell hijo que carga
///   su instantánea del entorno (`…/shell-snapshots/snapshot-….sh`). Cubre las tareas en
///   segundo plano, durante las que Claude Code espera sin `caffeinate`, CPU ni transcript.
///   Un comando que no acaba (`npm run dev`, `tail -f`) sigue abierto aunque Claude termine:
///   como única señal cuenta solo hasta `CommandLimit.window` después de la última de otro tipo.
///
/// **App de Claude** (chat): mientras genera una respuesta sus procesos gastan CPU de
/// forma sostenida; abierta y en reposo, casi nada. Usarla (desplazarse, cambiar de chat)
/// gasta lo mismo que generar, así que solo empieza a contar sin actividad del usuario.
///
/// Para evitar falsos positivos hacen falta varias muestras seguidas para empezar y
/// para terminar. Solo sondea mientras `isMonitoring` está activado.
@Observable
final class ClaudeActivityMonitor: ClaudeActivity {
    nonisolated enum Source: Equatable, Sendable {
        case code
        case app
    }

    /// Qué Claude está trabajando ahora mismo (`nil` = ninguno).
    private(set) var working: Source?

    var isMonitoring = false {
        didSet {
            guard isMonitoring != oldValue else { return }
            isMonitoring ? start() : stop()
        }
    }

    nonisolated static let desktopBundleID = "com.anthropic.claudefordesktop"

    /// Segundos entre muestras.
    nonisolated static let interval: TimeInterval = 5
    /// CPU de todos los procesos de la app de Claude a partir de la cual está generando.
    nonisolated static let appBusyCPU = 0.12
    /// Mirar la app (desplazarse, cambiar de chat) gasta tanta CPU como generar: para
    /// empezar a contar, el usuario debe llevar este tiempo sin tocar teclado ni ratón.
    /// Si lo está usando, el Mac no se dormirá de todos modos.
    nonisolated static let appUserIdle: TimeInterval = 15

    /// Las muestras recorren la tabla de procesos y las carpetas de transcripts: se toman
    /// en una cola propia para que un disco lento no bloquee el panel ni la barra de menús.
    @ObservationIgnored private let sampler: any ClaudeActivitySampling
    @ObservationIgnored private let queue = DispatchQueue(label: "app.latte.claude-activity", qos: .utility)
    @ObservationIgnored private var timer: Timer?
    /// Muestra en curso: si la anterior aún no ha terminado, se salta el turno.
    @ObservationIgnored private var sampling = false
    /// Cambia al parar: descarta el resultado de una muestra que termine después.
    @ObservationIgnored private var generation = 0

    init(sampler: any ClaudeActivitySampling = ClaudeActivitySampler()) {
        self.sampler = sampler
    }

    private func start() {
        requestSample()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestSample() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        generation += 1
        sampling = false
        queue.async { [sampler] in sampler.reset() }
        if working != nil { working = nil }
    }

    private func requestSample() {
        guard !sampling else { return }
        sampling = true
        let generation = generation
        // AppKit se consulta aquí, en el hilo principal; el resto, en la cola.
        let desktopAppPrefix = Self.desktopAppPrefix()
        queue.async { [sampler, weak self] in
            let result = sampler.sample(desktopAppPrefix: desktopAppPrefix)
            Task { @MainActor [weak self] in
                guard let self, generation == self.generation else { return }
                sampling = false
                if result != working { working = result }
            }
        }
    }

    /// Ruta (con `/` final) de la app de Claude si está abierta.
    private static func desktopAppPrefix() -> String? {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: desktopBundleID).isEmpty,
              let bundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: desktopBundleID)
        else { return nil }
        return bundle.path + "/"
    }
}

/// Toma una muestra de la actividad de Claude. Se llama siempre desde la misma cola,
/// nunca desde el hilo principal (simulable en pruebas).
nonisolated protocol ClaudeActivitySampling: Sendable {
    /// `desktopAppPrefix`: ruta de la app de Claude si está abierta.
    func sample(desktopAppPrefix: String?) -> ClaudeActivityMonitor.Source?
    func reset()
}

/// Muestreo real: procesos, CPU, `caffeinate` y transcripts. Guarda estado entre muestras
/// (tiempos de CPU, histéresis), así que solo debe usarse desde una única cola.
nonisolated final class ClaudeActivitySampler: ClaudeActivitySampling, @unchecked Sendable {
    /// `log stream --level debug --predicate 'subsystem == "app.latte.Latte" && category == "claude"'`
    private static let log = Logger(subsystem: "app.latte.Latte", category: "claude")

    /// Muestras ocupadas seguidas para darlo por trabajando (≈10 s).
    private static let startSamples = 2
    /// Muestras en reposo seguidas para darlo por terminado (≈20 s): pausas entre pasos.
    private static let stopSamples = 4
    /// CPU (1 = un núcleo) de **una** sesión de Claude Code a partir de la cual está ocupada.
    /// Medido: trabajando ~5 %; esperando al usuario 0–1,1 %. Se mira cada sesión por
    /// separado: sumarlas haría que varias sesiones en reposo pareciesen una trabajando.
    private static let codeBusyCPU = 0.03
    /// Una escritura en el transcript más reciente que esto es trabajo en curso.
    private static let transcriptFresh: TimeInterval = ClaudeActivityMonitor.interval + 1
    /// Actividad reciente que valida la CPU al empezar (el usuario envió algo).
    private static let transcriptRecent: TimeInterval = 120

    private var cpuTimes: [pid_t: UInt64] = [:]
    private var lastSampleAt: UInt64 = 0
    private var code = Hysteresis()
    private var commandLimit = CommandLimit()
    private var app = Hysteresis()
    private let transcripts = TranscriptWatcher()

    init() {}

    func reset() {
        cpuTimes = [:]
        lastSampleAt = 0
        code = Hysteresis()
        commandLimit = CommandLimit()
        app = Hysteresis()
        transcripts.reset()
    }

    func sample(desktopAppPrefix: String?) -> ClaudeActivityMonitor.Source? {
        let table = ProcessTable.snapshot()
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let elapsed = lastSampleAt == 0 ? 0 : now - lastSampleAt
        lastSampleAt = now

        var newTimes: [pid_t: UInt64] = [:]
        /// Uso de CPU de cada proceso desde la muestra anterior (sin referencia previa, no aparece).
        func usages(_ pids: [pid_t]) -> [Double] {
            pids.compactMap { pid in
                let time = ProcessTable.cpuTime(of: pid)
                newTimes[pid] = time
                guard let old = cpuTimes[pid], time >= old, elapsed > 0 else { return nil }
                return Double(time - old) / Double(elapsed)
            }
        }

        // Claude Code
        let codePIDs = table.claudeCodePIDs()
        let codeOn: Bool
        if codePIDs.isEmpty {
            code = Hysteresis()
            codeOn = false
        } else {
            let caffeinated = table.hasCaffeinate(under: Set(codePIDs))
            let toolShell = !caffeinated && table.hasToolShell(under: Set(codePIDs))
            let busyCPU = usages(codePIDs).contains { $0 >= Self.codeBusyCPU }
            let sinceWrite = caffeinated ? nil : transcripts.secondsSinceLastWrite(in: table.configDirectories(of: codePIDs))
            let fresh = sinceWrite.map { $0 <= Self.transcriptFresh } ?? false
            // Sin transcripts que mirar (ruta desconocida), la CPU basta.
            let cpuCounts = code.isOn || sinceWrite.map { $0 <= Self.transcriptRecent } ?? true
            let otherSignal = caffeinated || fresh || (busyCPU && cpuCounts)
            let runningCommand = commandLimit.counts(
                command: toolShell, otherSignal: otherSignal, at: TimeInterval(now) / 1e9)
            let busy = otherSignal || runningCommand
            Self.log.debug("code pids=\(codePIDs.count) caffeinate=\(caffeinated) command=\(runningCommand) cpu=\(busyCPU) sinceWrite=\(sinceWrite ?? -1, format: .fixed(precision: 0)) busy=\(busy)")
            codeOn = code.feed(busy, immediately: caffeinated, start: Self.startSamples, stop: Self.stopSamples)
        }

        // App de Claude (sus procesos, sin contar el Claude Code que lleve dentro)
        let appPIDs = desktopAppPrefix.map { table.pids(under: $0, excluding: Set(codePIDs)) } ?? []
        let appOn: Bool
        if appPIDs.isEmpty {
            app = Hysteresis()
            appOn = false
        } else {
            // La app es un único programa repartido en varios procesos: aquí sí se suman.
            let appUsage = usages(appPIDs).reduce(0, +)
            let userIdle = ScreenSaverController.userIdleTime()
            let busy = ClaudeActivityMonitor.appIsBusy(cpu: appUsage, userIdle: userIdle, alreadyOn: app.isOn)
            Self.log.debug("app pids=\(appPIDs.count) cpu=\(appUsage * 100, format: .fixed(precision: 1))% idle=\(userIdle, format: .fixed(precision: 0))s busy=\(busy)")
            appOn = app.feed(busy, start: Self.startSamples, stop: Self.stopSamples)
        }

        cpuTimes = newTimes
        return codeOn ? .code : (appOn ? .app : nil)
    }
}

extension ClaudeActivityMonitor {
    /// Una muestra de la app de Claude cuenta como trabajo si gasta CPU y el usuario no la
    /// está usando. Ya en marcha, basta la CPU: tocar el ratón no corta una respuesta.
    nonisolated static func appIsBusy(cpu: Double, userIdle: TimeInterval, alreadyOn: Bool) -> Bool {
        cpu >= appBusyCPU && (alreadyOn || userIdle >= appUserIdle)
    }
}

/// Un comando en marcha (shell de la herramienta Bash) como única señal de trabajo cuenta
/// como mucho `window` segundos desde la última señal de otro tipo (`caffeinate`, transcript
/// o CPU). Cubre una descarga larga sin que un servidor olvidado retenga el Mac para siempre.
nonisolated struct CommandLimit {
    static let window: TimeInterval = 60 * 60

    /// Última señal de otro tipo; `nil` hasta la primera muestra.
    private var lastOtherSignal: TimeInterval?

    /// `now`: segundos de un reloj monótono.
    mutating func counts(command: Bool, otherSignal: Bool, at now: TimeInterval) -> Bool {
        // Sin referencia (Latte arranca con el comando ya en marcha), se empieza a contar ahora.
        if otherSignal || lastOtherSignal == nil { lastOtherSignal = now }
        guard command, let last = lastOtherSignal else { return false }
        return now - last <= Self.window
    }
}

/// Encendido tras `start` muestras ocupadas seguidas; apagado tras `stop` en reposo.
nonisolated private struct Hysteresis {
    private(set) var isOn = false
    private var busy = 0
    private var idle = 0

    mutating func feed(_ sample: Bool, immediately: Bool = false, start: Int, stop: Int) -> Bool {
        if sample {
            busy += 1
            idle = 0
            if immediately || busy >= start { isOn = true }
        } else {
            idle += 1
            busy = 0
            if idle >= stop { isOn = false }
        }
        return isOn
    }
}

/// Vigila cuándo se escribió por última vez algún transcript de Claude Code.
/// Repasa las carpetas entera cada 30 s y, entre medias, solo los archivos recientes.
nonisolated private final class TranscriptWatcher {
    private var directories: Set<String> = []
    private var hot: [String] = []
    private var lastScan = Date.distantPast

    func reset() {
        directories = []
        hot = []
        lastScan = .distantPast
    }

    /// Segundos desde la última escritura (`nil` si no hay transcripts que mirar).
    func secondsSinceLastWrite(in configDirectories: Set<String>) -> TimeInterval? {
        let now = Date()
        if configDirectories != directories || now.timeIntervalSince(lastScan) > 30 {
            directories = configDirectories
            lastScan = now
            hot = Self.scan(configDirectories, newerThan: now.addingTimeInterval(-6 * 3600))
        }
        guard !hot.isEmpty else { return nil }
        let newest = hot.compactMap(Self.modificationDate).max()
        return newest.map { max(0, now.timeIntervalSince($0)) }
    }

    /// `<config>/projects/<proyecto>/<sesión>.jsonl` modificados después de `date`.
    private static func scan(_ configDirectories: Set<String>, newerThan date: Date) -> [String] {
        let files = FileManager.default
        var result: [String] = []
        for config in configDirectories {
            let projects = (config as NSString).appendingPathComponent("projects")
            guard let folders = try? files.contentsOfDirectory(atPath: projects) else { continue }
            for folder in folders {
                let path = (projects as NSString).appendingPathComponent(folder)
                guard let names = try? files.contentsOfDirectory(atPath: path) else { continue }
                for name in names where name.hasSuffix(".jsonl") {
                    let file = (path as NSString).appendingPathComponent(name)
                    if let modified = modificationDate(file), modified > date { result.append(file) }
                }
            }
        }
        return result
    }

    private static func modificationDate(_ path: String) -> Date? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        let time = info.st_mtimespec
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9)
    }
}

/// Reconoce Claude Code por su ejecutable o por el script que ejecuta Node o Bun.
nonisolated enum ClaudeCodeProcess {
    /// Script de la CLI en el paquete de npm (versiones que se ejecutan con Node o Bun).
    static let scriptSuffix = "/@anthropic-ai/claude-code/cli.js"
    /// Binario nativo que el paquete de npm copia sobre su `bin/claude.exe` al instalarse.
    static let npmBinarySuffix = "/@anthropic-ai/claude-code/bin/claude.exe"

    /// Ejecutable de Claude Code: un binario llamado `claude`, una versión del instalador
    /// nativo (`…/claude/versions/<versión>`) o el binario del paquete de npm.
    static func isExecutable(path: String) -> Bool {
        (path as NSString).lastPathComponent == "claude"
            || path.contains("/claude/versions/")
            || path.hasSuffix(npmBinarySuffix)
    }

    /// `arguments` (con `argv[0]`) de un proceso de Node o Bun que ejecuta la CLI.
    /// Solo cuenta el script que se ejecuta, no cualquier argumento: `node build.js
    /// …/claude-code-examples` no es Claude Code. Al lanzarse con `claude`, el script
    /// llega como el enlace de `bin` (`/opt/homebrew/bin/claude`), así que se resuelve.
    static func isScript(arguments: [String], resolve: (String) -> String = resolvingSymlinks) -> Bool {
        var rest = arguments.dropFirst().drop { $0.hasPrefix("-") }
        if rest.first == "run" { rest = rest.dropFirst().drop { $0.hasPrefix("-") } }
        guard let script = rest.first, !script.isEmpty else { return false }
        return resolve(script).hasSuffix(scriptSuffix)
    }

    /// Instantánea del entorno que carga el shell de cada comando de la herramienta Bash.
    static let shellSnapshotMarker = "/shell-snapshots/snapshot-"
    static let shellNames: Set<String> = ["zsh", "bash", "sh", "fish"]

    /// `arguments` de un shell hijo de Claude Code que ejecuta un comando de la herramienta
    /// Bash (en primer plano o en segundo). Otros shells hijos, como los que vigilan git,
    /// siguen abiertos con la sesión en reposo y no cuentan.
    static func isToolShell(arguments: [String]) -> Bool {
        guard let shell = arguments.first,
              shellNames.contains((shell as NSString).lastPathComponent)
        else { return false }
        return arguments.dropFirst().contains { $0.contains(shellSnapshotMarker) }
    }

    /// Ruta real de `path` si es absoluta; si es relativa (al directorio del proceso), tal cual.
    static func resolvingSymlinks(_ path: String) -> String {
        guard path.hasPrefix("/"), let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }
}

/// Foto de la tabla de procesos.
nonisolated private struct ProcessTable {
    let pids: [pid_t]
    private var names: [pid_t: String] = [:]
    private var parents: [pid_t: pid_t] = [:]

    static func snapshot() -> ProcessTable {
        var buffer = [pid_t](repeating: 0, count: 8192)
        let count = max(0, Int(proc_listallpids(&buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))))
        var table = ProcessTable(pids: Array(buffer.prefix(count)).filter { $0 > 0 })
        for pid in table.pids {
            var info = proc_bsdshortinfo()
            let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { continue }
            table.parents[pid] = pid_t(info.pbsi_ppid)
            table.names[pid] = withUnsafeBytes(of: info.pbsi_comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        return table
    }

    private init(pids: [pid_t]) {
        self.pids = pids
    }

    // MARK: Claude Code

    /// Procesos de Claude Code, se instale como se instale:
    /// - Instalador nativo: `~/.local/share/claude/versions/<versión>` (el proceso se llama como la versión).
    /// - Homebrew, extensiones de IDE, app de escritorio: un ejecutable llamado `claude`.
    /// - npm: el binario nativo en `…/@anthropic-ai/claude-code/bin/claude.exe` o, en
    ///   versiones antiguas, `node …/@anthropic-ai/claude-code/cli.js`.
    func claudeCodePIDs() -> [pid_t] {
        pids.filter { pid in
            guard let name = names[pid] else { return false }
            if name == "node" || name == "bun" {
                guard let block = ProcessArguments.read(pid: pid) else { return false }
                return ClaudeCodeProcess.isScript(arguments: ProcessArguments.arguments(in: block))
            }
            let isVersion = name.contains(".") && name.allSatisfy { $0.isNumber || $0 == "." }
            guard isVersion || name.lowercased().hasPrefix("claude") else { return false }
            guard let path = Self.path(of: pid) else { return false }
            return ClaudeCodeProcess.isExecutable(path: path)
        }
    }

    /// Algún `caffeinate` cuelga (hasta 3 niveles) de uno de `owners`.
    func hasCaffeinate(under owners: Set<pid_t>) -> Bool {
        names.contains { pid, name in
            guard name == "caffeinate" else { return false }
            var ancestor = parents[pid]
            for _ in 0..<3 {
                guard let current = ancestor, current > 1 else { return false }
                if owners.contains(current) { return true }
                ancestor = parents[current]
            }
            return false
        }
    }

    /// Algún hijo directo de `owners` es un shell ejecutando un comando de Claude Code.
    func hasToolShell(under owners: Set<pid_t>) -> Bool {
        names.contains { pid, name in
            guard ClaudeCodeProcess.shellNames.contains(name),
                  let parent = parents[pid], owners.contains(parent),
                  let block = ProcessArguments.read(pid: pid)
            else { return false }
            return ClaudeCodeProcess.isToolShell(arguments: ProcessArguments.arguments(in: block))
        }
    }

    /// Carpetas de configuración de esos procesos, ya confirmados como Claude Code
    /// (`CLAUDE_CONFIG_DIR` o `~/.claude`).
    func configDirectories(of owners: [pid_t]) -> Set<String> {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var result: Set<String> = []
        for pid in owners {
            let custom = ProcessArguments.read(pid: pid)
                .flatMap { ProcessArguments.environmentValue("CLAUDE_CONFIG_DIR", in: $0) }
            if let custom, !custom.isEmpty {
                result.insert((custom as NSString).expandingTildeInPath)
            } else {
                result.insert((home as NSString).appendingPathComponent(".claude"))
            }
        }
        return result
    }

    // MARK: App de Claude

    /// Procesos cuyo ejecutable está dentro de `prefix` (la app de Claude).
    func pids(under prefix: String, excluding excluded: Set<pid_t>) -> [pid_t] {
        pids.filter { !excluded.contains($0) && Self.path(of: $0)?.hasPrefix(prefix) == true }
    }

    // MARK: Utilidades

    static func path(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    /// Tiempo de CPU consumido (ns). `ri_*_time` viene en unidades de `mach_absolute_time`.
    static func cpuTime(of pid: pid_t) -> UInt64 {
        var usage = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard result == 0 else { return 0 }
        return (usage.ri_user_time &+ usage.ri_system_time) * timebase.numer / timebase.denom
    }

    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(info.numer), UInt64(max(1, info.denom)))
    }()
}

/// Lee los argumentos y una variable de entorno de un proceso del mismo usuario
/// (`KERN_PROCARGS2`). El bloque trae también el entorno completo, que puede contener
/// credenciales: solo se convierte en texto lo que se busca, nunca el resto.
///
/// Formato: `argc` (Int32), ruta del ejecutable, ceros de relleno, `argv[argc]`,
/// entorno y, tras un texto vacío, los parámetros de arranque de macOS.
nonisolated enum ProcessArguments {
    static func read(pid: pid_t) -> [UInt8]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var block = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &block, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        block.removeSubrange(size...)
        return block
    }

    /// `argv`, con `argv[0]`. No llega a leer el entorno.
    static func arguments(in block: [UInt8]) -> [String] {
        guard let (argc, start) = header(of: block) else { return [] }
        var result: [String] = []
        var index = start
        while result.count < argc, index < block.count {
            let end = block[index...].firstIndex(of: 0) ?? block.count
            result.append(String(decoding: block[index..<end], as: UTF8.self))
            index = end + 1
        }
        return result
    }

    /// Valor de la variable `name`. Recorre el entorno como bytes y solo convierte ese valor.
    static func environmentValue(_ name: String, in block: [UInt8]) -> String? {
        guard let (argc, start) = header(of: block) else { return nil }
        var index = start
        for _ in 0..<argc {
            guard index < block.count, let end = block[index...].firstIndex(of: 0) else { return nil }
            index = end + 1
        }
        let prefix = Array("\(name)=".utf8)
        while index < block.count {
            let end = block[index...].firstIndex(of: 0) ?? block.count
            // Un texto vacío cierra el entorno; lo que sigue son parámetros de macOS.
            guard end > index else { return nil }
            let entry = block[index..<end]
            if entry.starts(with: prefix) {
                return String(decoding: entry.dropFirst(prefix.count), as: UTF8.self)
            }
            index = end + 1
        }
        return nil
    }

    /// `argc` y dónde empieza `argv[0]` (tras la ruta del ejecutable y su relleno).
    private static func header(of block: [UInt8]) -> (argc: Int, start: Int)? {
        let size = MemoryLayout<Int32>.size
        guard block.count > size else { return nil }
        let argc = Int(block.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc >= 0, var index = block[size...].firstIndex(of: 0) else { return nil }
        while index < block.count, block[index] == 0 { index += 1 }
        return (argc, index)
    }
}
