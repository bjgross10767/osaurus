//
//  HookCommandRunner.swift
//  osaurus
//
//  Runs one hook command: JSON on stdin, stdout and stderr captured, stopped
//  at its timeout. Hooks run as the user, outside any sandbox, exactly like
//  Claude Code command hooks, so only the user's own hooks.json can name them.
//

import Darwin
import Foundation

enum HookCommandRunner {
    /// Output past this many bytes per stream is dropped.
    static let outputByteCap = 1_000_000
    /// After SIGTERM at the timeout, SIGKILL follows this many seconds later.
    static let killGraceSeconds: Double = 1
    /// How long to wait for the pipes to close after the process exits. A
    /// background child that kept them open must not hold the event up.
    static let drainGraceSeconds: Double = 2

    static func run(
        _ handler: HookCommandHandler,
        input: Data,
        workingDirectory: URL,
        environment: [String: String]
    ) async -> HookProcessResult {
        await withCheckedContinuation { continuation in
            let run = HookProcessRun(
                handler: handler,
                input: input,
                workingDirectory: workingDirectory,
                environment: environment
            ) { continuation.resume(returning: $0) }
            run.start()
        }
    }
}

/// One process's lifetime. Every mutable field is guarded by `lock`, and
/// `finish` runs exactly once.
private final class HookProcessRun: @unchecked Sendable {
    private let handler: HookCommandHandler
    private let input: Data
    private let workingDirectory: URL
    private let environment: [String: String]
    private let completion: (HookProcessResult) -> Void

    private let process = Process()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let stdinPipe = Pipe()
    private let lock = NSLock()
    private var stdoutData = Data()
    private var stderrData = Data()
    private var stdoutClosed = false
    private var stderrClosed = false
    private var exited = false
    private var timedOut = false
    private var finished = false

    init(
        handler: HookCommandHandler,
        input: Data,
        workingDirectory: URL,
        environment: [String: String],
        completion: @escaping (HookProcessResult) -> Void
    ) {
        self.handler = handler
        self.input = input
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.completion = completion
    }

    func start() {
        if let args = handler.args {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [handler.command] + args
        } else {
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", handler.command]
        }
        process.currentDirectoryURL = workingDirectory
        process.environment = environment
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.receive(handle.availableData, isStdout: true)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.receive(handle.availableData, isStdout: false)
        }
        process.terminationHandler = { [weak self] _ in self?.processExited() }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            completeOnce(
                HookProcessResult(exitCode: nil, launchError: error.localizedDescription)
            )
            return
        }

        writeInput()

        let timeout = handler.effectiveTimeoutSeconds
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
            stopForTimeout()
        }
    }

    /// Feed stdin off the caller's thread. A hook that never reads stdin and
    /// exits must not raise SIGPIPE in Osaurus, so the write end ignores it.
    private func writeInput() {
        let handle = stdinPipe.fileHandleForWriting
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
        let data = input
        DispatchQueue.global().async {
            try? handle.write(contentsOf: data)
            try? handle.close()
        }
    }

    private func receive(_ data: Data, isStdout: Bool) {
        lock.lock()
        if data.isEmpty {
            if isStdout { stdoutClosed = true } else { stderrClosed = true }
        } else if isStdout {
            if stdoutData.count < HookCommandRunner.outputByteCap { stdoutData.append(data) }
        } else {
            if stderrData.count < HookCommandRunner.outputByteCap { stderrData.append(data) }
        }
        let ready = exited && stdoutClosed && stderrClosed
        lock.unlock()
        if data.isEmpty {
            (isStdout ? stdoutPipe : stderrPipe).fileHandleForReading.readabilityHandler = nil
        }
        if ready { finish() }
    }

    private func processExited() {
        lock.lock()
        exited = true
        let ready = stdoutClosed && stderrClosed
        lock.unlock()
        if ready {
            finish()
        } else {
            DispatchQueue.global().asyncAfter(deadline: .now() + HookCommandRunner.drainGraceSeconds) { [self] in
                finish()
            }
        }
    }

    private func stopForTimeout() {
        lock.lock()
        let stillRunning = !exited
        if stillRunning { timedOut = true }
        lock.unlock()
        guard stillRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + HookCommandRunner.killGraceSeconds) { [self] in
            lock.lock()
            let hung = !exited
            lock.unlock()
            if hung { kill(pid, SIGKILL) }
        }
    }

    private func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let result = HookProcessResult(
            // A signal death (SIGINT is 2) must never read as exit code 2.
            exitCode: timedOut || process.terminationReason != .exit ? nil : process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self),
            timedOut: timedOut
        )
        lock.unlock()
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        completion(result)
    }

    private func completeOnce(_ result: HookProcessResult) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        completion(result)
    }
}
