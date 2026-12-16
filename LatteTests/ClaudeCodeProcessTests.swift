import Testing
@testable import Latte

/// Identificación de Claude Code entre los procesos de Node, Bun y los ejecutables nativos.
struct ClaudeCodeProcessTests {
    private static let cli = "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"

    /// Simula los enlaces de `bin` sin tocar el disco.
    private static func resolve(_ links: [String: String]) -> (String) -> String {
        { links[$0] ?? $0 }
    }

    // MARK: Node y Bun

    @Test func nodeRunningTheCLIIsClaudeCode() {
        #expect(ClaudeCodeProcess.isScript(arguments: ["node", Self.cli, "--resume"], resolve: Self.resolve([:])))
    }

    @Test func nodeLaunchedThroughTheBinLinkIsClaudeCode() {
        // `claude` en el PATH es un enlace a cli.js con `#!/usr/bin/env node`.
        let resolve = Self.resolve(["/opt/homebrew/bin/claude": Self.cli])
        #expect(ClaudeCodeProcess.isScript(arguments: ["node", "/opt/homebrew/bin/claude"], resolve: resolve))
    }

    @Test func nodeOptionsBeforeTheScriptAreSkipped() {
        let arguments = ["node", "--no-warnings", "--max-old-space-size=4096", Self.cli]
        #expect(ClaudeCodeProcess.isScript(arguments: arguments, resolve: Self.resolve([:])))
    }

    @Test func bunRunningTheCLIIsClaudeCode() {
        #expect(ClaudeCodeProcess.isScript(arguments: ["bun", "run", Self.cli], resolve: Self.resolve([:])))
        #expect(ClaudeCodeProcess.isScript(arguments: ["bun", Self.cli], resolve: Self.resolve([:])))
    }

    /// Caso reproducido en la revisión: una compilación cuya ruta contiene `claude-code`.
    @Test func buildScriptInAClaudeCodeFolderIsNotClaudeCode() {
        let arguments = ["node", "/tmp/sample/claude-code-examples/build.js"]
        #expect(!ClaudeCodeProcess.isScript(arguments: arguments, resolve: Self.resolve([:])))
    }

    @Test func cliPathAsAnArgumentOfAnotherScriptIsNotClaudeCode() {
        let arguments = ["node", "/tmp/build.js", Self.cli, "--name=claude-code"]
        #expect(!ClaudeCodeProcess.isScript(arguments: arguments, resolve: Self.resolve([:])))
    }

    @Test func otherFilesOfThePackageAreNotClaudeCode() {
        let wrapper = "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli-wrapper.cjs"
        #expect(!ClaudeCodeProcess.isScript(arguments: ["node", wrapper], resolve: Self.resolve([:])))
        let lookalike = "/tmp/@anthropic-ai/claude-code-examples/cli.js"
        #expect(!ClaudeCodeProcess.isScript(arguments: ["node", lookalike], resolve: Self.resolve([:])))
    }

    @Test func nodeWithoutScriptIsNotClaudeCode() {
        #expect(!ClaudeCodeProcess.isScript(arguments: ["node"], resolve: Self.resolve([:])))
        #expect(!ClaudeCodeProcess.isScript(arguments: ["node", "--inspect"], resolve: Self.resolve([:])))
        #expect(!ClaudeCodeProcess.isScript(arguments: [], resolve: Self.resolve([:])))
    }

    // MARK: Ejecutables nativos

    @Test func nativeExecutablesAreClaudeCode() {
        #expect(ClaudeCodeProcess.isExecutable(path: "/Users/me/.local/share/claude/versions/2.1.346"))
        #expect(ClaudeCodeProcess.isExecutable(path: "/opt/homebrew/Caskroom/claude-code/2.1.346/claude"))
        #expect(ClaudeCodeProcess.isExecutable(
            path: "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe"))
    }

    @Test func otherExecutablesAreNotClaudeCode() {
        #expect(!ClaudeCodeProcess.isExecutable(path: "/usr/local/bin/claude-helper"))
        #expect(!ClaudeCodeProcess.isExecutable(path: "/tmp/claude.exe"))
    }

    // MARK: Comandos de la herramienta Bash

    @Test func backgroundCommandShellCounts() {
        let arguments = [
            "/bin/zsh", "-c",
            "source /Users/me/.claude/shell-snapshots/snapshot-zsh-1797379162382-xy43hn.sh 2>/dev/null || true && eval 'python script.py'",
        ]
        #expect(ClaudeCodeProcess.isToolShell(arguments: arguments))
        #expect(ClaudeCodeProcess.isToolShell(arguments: ["bash", "-c", "source /tmp/c/shell-snapshots/snapshot-bash-1.sh && ls"]))
    }

    /// Shell que Claude Code deja abierto vigilando git con la sesión en reposo.
    @Test func gitWatcherShellDoesNotCount() {
        let arguments = ["/bin/sh", "-c", "exec 3<&0; \"$@\" & watcher=$!; wait $watcher", "sh", "/usr/bin/git", "for-each-ref"]
        #expect(!ClaudeCodeProcess.isToolShell(arguments: arguments))
    }

    @Test func nonShellMentioningASnapshotDoesNotCount() {
        #expect(!ClaudeCodeProcess.isToolShell(arguments: ["cat", "/x/shell-snapshots/snapshot-zsh-1.sh"]))
    }
}

/// La app de Claude gasta la misma CPU al mirarla que al generar: solo cuenta sin uso.
struct ClaudeAppActivityTests {
    @Test func browsingTheAppIsNotWork() {
        #expect(!ClaudeActivityMonitor.appIsBusy(cpu: 0.25, userIdle: 2, alreadyOn: false))
    }

    @Test func generatingWhileAwayIsWork() {
        #expect(ClaudeActivityMonitor.appIsBusy(cpu: 0.25, userIdle: 20, alreadyOn: false))
    }

    @Test func touchingTheMouseDoesNotStopAnAnswerInProgress() {
        #expect(ClaudeActivityMonitor.appIsBusy(cpu: 0.25, userIdle: 1, alreadyOn: true))
    }

    @Test func idleAppIsNotWork() {
        #expect(!ClaudeActivityMonitor.appIsBusy(cpu: 0.02, userIdle: 600, alreadyOn: false))
        #expect(!ClaudeActivityMonitor.appIsBusy(cpu: 0.02, userIdle: 1, alreadyOn: true))
    }
}
