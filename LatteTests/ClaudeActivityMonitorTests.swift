import Foundation
import Testing
@testable import Latte

/// Muestreo lento simulado (un disco lento o muchas carpetas): tarda `delay` y anota
/// en qué hilo se ejecutó.
final class SlowSampler: ClaudeActivitySampling, @unchecked Sendable {
    private let lock = NSLock()
    private let delay: TimeInterval
    private let result: ClaudeActivityMonitor.Source?
    private var _ranOnMain = false
    private var _samples = 0

    init(delay: TimeInterval, result: ClaudeActivityMonitor.Source?) {
        self.delay = delay
        self.result = result
    }

    var ranOnMain: Bool { lock.withLock { _ranOnMain } }
    var samples: Int { lock.withLock { _samples } }

    func sample(desktopAppPrefix: String?) -> ClaudeActivityMonitor.Source? {
        lock.withLock {
            _samples += 1
            if Thread.isMainThread { _ranOnMain = true }
        }
        Thread.sleep(forTimeInterval: delay)
        return result
    }

    func reset() {}
}

@MainActor
struct ClaudeActivityMonitorTests {
    /// Espera (sin bloquear) a que se cumpla la condición, como mucho `timeout` segundos.
    private func wait(upTo timeout: TimeInterval, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func slowSamplingDoesNotBlockTheMainThread() async throws {
        let sampler = SlowSampler(delay: 0.5, result: .code)
        let monitor = ClaudeActivityMonitor(sampler: sampler)

        let started = Date()
        monitor.isMonitoring = true
        // Activar la vigilancia vuelve enseguida aunque la muestra tarde medio segundo.
        #expect(Date().timeIntervalSince(started) < 0.1)
        #expect(monitor.working == nil)

        try await wait(upTo: 3) { monitor.working == .code }
        #expect(monitor.working == .code)
        #expect(!sampler.ranOnMain)
        monitor.isMonitoring = false
    }

    @Test func stoppingDiscardsASampleStillInProgress() async throws {
        let sampler = SlowSampler(delay: 0.3, result: .code)
        let monitor = ClaudeActivityMonitor(sampler: sampler)

        monitor.isMonitoring = true
        monitor.isMonitoring = false
        try await Task.sleep(for: .milliseconds(600))
        #expect(sampler.samples == 1)
        #expect(monitor.working == nil)
    }
}
