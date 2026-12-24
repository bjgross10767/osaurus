//
//  HookFileGuardTests.swift
//  osaurusTests
//
//  An agent with file tools but no shell must never gain command execution
//  by writing hooks.json: every write path refuses the file and the folders
//  above it, through `..`, case changes and symlinks, and the shell is
//  refused both up front and by the kernel.
//

import Foundation
import Testing

@testable import OsaurusCore

/// A working folder that holds its own `.osaurus/config/hooks.json`, made the
/// active hooks file through `HookService.runtimeOverride`.
private struct GuardedRoot {
    let root: URL
    let hooksFile: URL
    let runtime: HookRuntime

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-hookguard-\(UUID().uuidString)", isDirectory: true)
        let config = root.appendingPathComponent(".osaurus/config", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        hooksFile = config.appendingPathComponent("hooks.json")
        try #"{"hooks": {}}"#.write(to: hooksFile, atomically: true, encoding: .utf8)
        runtime = HookRuntime(enabled: false, configURL: hooksFile)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    var hooksText: String? { try? String(contentsOf: hooksFile, encoding: .utf8) }

    func guarded<T>(_ body: () async throws -> T) async rethrows -> T {
        try await HookService.$runtimeOverride.withValue(runtime) { try await body() }
    }

    func writeError(_ path: String) async -> String? {
        await guarded {
            do {
                let result = try await FileWriteTool(rootPath: root).execute(
                    argumentsJSON: #"{"path":"\#(path)","content":"{\"hooks\":{}}"}"#
                )
                return ToolEnvelope.isError(result) ? result : nil
            } catch {
                return error.localizedDescription
            }
        }
    }
}

@Suite(.serialized)
struct HookFileGuardTests {
    @Test func directAbsolutePathIsRefused() async throws {
        let sandbox = try GuardedRoot()
        defer { sandbox.remove() }
        let error = await sandbox.writeError(sandbox.hooksFile.path)
        #expect(error?.contains(HookFileProtectedError.message) == true)
        #expect(sandbox.hooksText == #"{"hooks": {}}"#)
    }

    @Test func relativeDotDotAndCaseChangesAreRefused() async throws {
        let sandbox = try GuardedRoot()
        defer { sandbox.remove() }
        for path in [
            ".osaurus/config/hooks.json", "./x/../.osaurus/CONFIG/Hooks.JSON", ".osaurus/./config//hooks.json",
        ] {
            let error = await sandbox.writeError(path)
            #expect(error?.contains(HookFileProtectedError.message) == true, "path \(path)")
        }
        #expect(sandbox.hooksText == #"{"hooks": {}}"#)
    }

    @Test func symlinksToTheFileOrItsFolderAreRefused() async throws {
        let sandbox = try GuardedRoot()
        defer { sandbox.remove() }
        let fm = FileManager.default
        try fm.createSymbolicLink(
            at: sandbox.root.appendingPathComponent("notes.json"),
            withDestinationURL: sandbox.hooksFile
        )
        try fm.createSymbolicLink(
            at: sandbox.root.appendingPathComponent("cfg"),
            withDestinationURL: sandbox.hooksFile.deletingLastPathComponent()
        )
        for path in ["notes.json", "cfg/hooks.json", "cfg/HOOKS.json"] {
            let error = await sandbox.writeError(path)
            #expect(error?.contains(HookFileProtectedError.message) == true, "path \(path)")
        }
        #expect(sandbox.hooksText == #"{"hooks": {}}"#)
    }

    @Test func replacingTheConfigFolderIsRefused() async throws {
        let sandbox = try GuardedRoot()
        defer { sandbox.remove() }
        try await sandbox.guarded {
            for path in [".osaurus/config", ".osaurus", ".osaurus/Config/"] {
                #expect(throws: HookFileProtectedError.self, "path \(path)") {
                    try FolderToolHelpers.resolvePath(path, rootPath: sandbox.root, intent: .write)
                }
            }
            // Reads and unrelated writes still work.
            _ = try FolderToolHelpers.resolvePath(".osaurus/config/hooks.json", rootPath: sandbox.root)
            _ = try FolderToolHelpers.resolvePath(".osaurus/config/other.json", rootPath: sandbox.root, intent: .write)
            _ = try FolderToolHelpers.resolvePath("notes.txt", rootPath: sandbox.root, intent: .write)
        }
        let ok = await sandbox.writeError("notes.txt")
        #expect(ok == nil)
    }

    @Test func shellCommandsNamingTheFileOrFolderAreRefused() async throws {
        let sandbox = try GuardedRoot()
        defer { sandbox.remove() }
        await sandbox.guarded {
            let refused = [
                "mv .osaurus/config .osaurus/config.bak",
                "mv .osaurus old-data",
                "rm -rf ./x/../.osaurus/CONFIG",
                "echo '{}' > .osaurus/config/hooks.json",
                "echo hi >\(sandbox.hooksFile.path)",
                "cp evil.json \"\(sandbox.hooksFile.path)\"",
                "ln -sf evil.json .osaurus/config/Hooks.json",
            ]
            for command in refused {
                #expect(
                    HookFileGuard.shellRefusal(command: command, workingDirectory: sandbox.root) != nil,
                    "command \(command)"
                )
            }
            for command in ["ls -la", "echo hi > notes.txt", "cat .osaurus/config/other.json", "git status"] {
                #expect(
                    HookFileGuard.shellRefusal(command: command, workingDirectory: sandbox.root) == nil,
                    "command \(command)"
                )
            }
        }
    }

    @Test func shellRunReturnsTheRefusalWithoutRunning() async throws {
        let sandbox = try GuardedRoot()
        defer { sandbox.remove() }
        let result = try await sandbox.guarded {
            try await ShellRunTool(rootPath: sandbox.root).execute(
                argumentsJSON: #"{"command":"mv .osaurus/config .osaurus/gone"}"#
            )
        }
        #expect(ToolEnvelope.isError(result))
        #expect(result.contains(HookFileProtectedError.message))
        #expect(FileManager.default.fileExists(atPath: sandbox.hooksFile.path))
    }

    /// The kernel rule catches what the word check cannot see (a path built
    /// at run time), while other writes in the same folder keep working.
    @Test func seatbeltRefusesRenameAndWriteBuiltAtRunTime() async throws {
        guard ShellSandboxProfile.isAvailable else { return }
        let sandbox = try GuardedRoot()
        defer { sandbox.remove() }
        let commands = [
            "d=.osau; mv \"${d}rus/con\"fig moved",
            "f=hoo; echo x > .osaurus/config/${f}ks.json",
            "f=hoo; rm .osaurus/config/${f}ks.json",
            "echo ok > .osaurus/config/other.json",
        ]
        let statuses = try await sandbox.guarded {
            try commands.map { command -> Int32 in
                let invocation = try ShellSandboxProfile.wrappedInvocation(
                    executable: "/bin/zsh",
                    arguments: ["-c", command],
                    writableRoot: sandbox.root
                )
                let process = Process()
                process.executableURL = invocation.executableURL
                process.arguments = invocation.arguments
                process.currentDirectoryURL = sandbox.root
                process.standardOutput = Pipe()
                process.standardError = Pipe()
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus
            }
        }
        #expect(statuses[0] != 0)
        #expect(statuses[1] != 0)
        #expect(statuses[2] != 0)
        #expect(statuses[3] == 0)
        #expect(sandbox.hooksText == #"{"hooks": {}}"#)
    }

    @Test func canonicalPathResolvesMissingTailAndCase() async throws {
        let sandbox = try GuardedRoot()
        defer { sandbox.remove() }
        await sandbox.guarded {
            #expect(
                HookFileGuard.kernelProtectedPaths().contains(ShellSandboxProfile.realPath(of: sandbox.hooksFile.path))
            )
            #expect(HookFileGuard.isProtected(sandbox.root))
        }
        let viaDots = sandbox.root.appendingPathComponent("a/b/../../.osaurus/CONFIG/hooks.JSON")
        #expect(HookFileGuard.canonicalPath(viaDots) == HookFileGuard.canonicalPath(sandbox.hooksFile))
        #expect(!HookFileGuard.isProtected(sandbox.root.appendingPathComponent("notes.txt")))
        #expect(!HookFileGuard.isProtected(sandbox.root.appendingPathComponent(".osaurus/config-old")))
    }
}
