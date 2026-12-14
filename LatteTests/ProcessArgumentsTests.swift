import Foundation
import Testing
@testable import Latte

/// Lectura del bloque `KERN_PROCARGS2` sin convertir el entorno en texto.
struct ProcessArgumentsTests {
    /// Bloque como lo devuelve macOS: argc, ruta del ejecutable, relleno, argv, entorno y ceros.
    private static func block(arguments: [String], environment: [String], trailer: [String] = []) -> [UInt8] {
        var bytes = withUnsafeBytes(of: Int32(arguments.count).littleEndian, Array.init)
        bytes += Array("/opt/homebrew/bin/node".utf8) + [0, 0, 0, 0]
        for string in arguments + environment { bytes += Array(string.utf8) + [0] }
        bytes += [0]
        for string in trailer { bytes += Array(string.utf8) + [0] }
        return bytes + [0, 0, 0]
    }

    private static let cli = "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"
    private static let environment = [
        "HOME=/Users/me",
        "ANTHROPIC_API_KEY=sk-secret",
        "CLAUDE_CONFIG_DIR=~/work/.claude",
    ]

    // MARK: Argumentos

    @Test func argumentsStopBeforeTheEnvironment() {
        let block = Self.block(arguments: ["node", Self.cli, "--resume"], environment: Self.environment)
        #expect(ProcessArguments.arguments(in: block) == ["node", Self.cli, "--resume"])
    }

    @Test func emptyArgumentsKeepTheirPlace() {
        let block = Self.block(arguments: ["node", "", Self.cli], environment: Self.environment)
        #expect(ProcessArguments.arguments(in: block) == ["node", "", Self.cli])
    }

    @Test func malformedBlocksGiveNoArguments() {
        #expect(ProcessArguments.arguments(in: []) == [])
        #expect(ProcessArguments.arguments(in: [1, 0, 0]) == [])
    }

    // MARK: Entorno

    @Test func findsTheRequestedVariable() {
        let block = Self.block(arguments: ["node", Self.cli], environment: Self.environment)
        #expect(ProcessArguments.environmentValue("CLAUDE_CONFIG_DIR", in: block) == "~/work/.claude")
    }

    @Test func missingVariableIsNil() {
        let block = Self.block(arguments: ["node", Self.cli], environment: ["HOME=/Users/me"])
        #expect(ProcessArguments.environmentValue("CLAUDE_CONFIG_DIR", in: block) == nil)
    }

    @Test func onlyTheExactNameMatches() {
        let block = Self.block(
            arguments: ["node", Self.cli],
            environment: ["OLD_CLAUDE_CONFIG_DIR=/a", "CLAUDE_CONFIG_DIR_BACKUP=/b"]
        )
        #expect(ProcessArguments.environmentValue("CLAUDE_CONFIG_DIR", in: block) == nil)
    }

    @Test func argumentsAreNotTakenForTheEnvironment() {
        let block = Self.block(arguments: ["node", "CLAUDE_CONFIG_DIR=/fake"], environment: ["HOME=/Users/me"])
        #expect(ProcessArguments.environmentValue("CLAUDE_CONFIG_DIR", in: block) == nil)
    }

    @Test func nothingAfterTheEnvironmentIsRead() {
        let block = Self.block(
            arguments: ["node", Self.cli],
            environment: ["HOME=/Users/me"],
            trailer: ["CLAUDE_CONFIG_DIR=/fake"]
        )
        #expect(ProcessArguments.environmentValue("CLAUDE_CONFIG_DIR", in: block) == nil)
    }

    // MARK: Proceso real

    /// El propio proceso de pruebas: sus argumentos se leen y su entorno no aparece en ellos.
    @Test func readsTheCurrentProcess() throws {
        let block = try #require(ProcessArguments.read(pid: getpid()))
        let arguments = ProcessArguments.arguments(in: block)
        #expect(arguments == CommandLine.arguments)
        #expect(ProcessArguments.environmentValue("HOME", in: block) == ProcessInfo.processInfo.environment["HOME"])
    }
}
