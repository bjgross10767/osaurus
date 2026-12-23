//
//  ClaudeCodeRateLimitStore.swift
//  osaurus
//
//  Persists the latest `rate_limit_event` Claude Code reports, per harness
//  runtime and window, to `~/.osaurus/config/claude-code-rate-limits.json`.
//  Headless runs never execute Claude Code's status line, so this file is how
//  another local process (a menu-bar app) can read the account's 5-hour and
//  weekly usage. Holds no message content and no credentials.
//

import Foundation

/// One row of `claude-code-rate-limits.json`.
struct ClaudeCodeRateLimitEntry: Codable, Equatable, Sendable {
    var runtimeId: UUID
    var runtimeName: String
    /// The runtime's `CLAUDE_CONFIG_DIR`, when set. No other environment.
    var configDir: String?
    /// `five_hour`, `seven_day`, ... or `unknown` from a CLI that omits it.
    var rateLimitType: String
    var status: String
    var utilization: Double?
    var resetsAt: Date?
    var updatedAt: Date
    /// When `utilization` was reported; older than `updatedAt` once a later
    /// event for the same window left it out. nil without a utilization.
    var utilizationUpdatedAt: Date?

    init(
        runtimeId: UUID,
        runtimeName: String,
        configDir: String?,
        rateLimitType: String,
        status: String,
        utilization: Double?,
        resetsAt: Date?,
        updatedAt: Date = Date()
    ) {
        self.runtimeId = runtimeId
        self.runtimeName = runtimeName
        self.configDir = configDir
        self.rateLimitType = rateLimitType
        self.status = status
        self.utilization = utilization
        self.resetsAt = resetsAt
        self.updatedAt = updatedAt
        self.utilizationUpdatedAt = utilization == nil ? nil : updatedAt
    }

    init(
        runtime: HarnessRuntime,
        rateLimitType: String?,
        status: String,
        utilization: Double?,
        resetsAt: Date?,
        updatedAt: Date = Date()
    ) {
        let dir = runtime.environment["CLAUDE_CONFIG_DIR"]
        self.init(
            runtimeId: runtime.id,
            runtimeName: runtime.displayName,
            configDir: (dir?.isEmpty ?? true) ? nil : dir,
            rateLimitType: rateLimitType ?? "unknown",
            status: status,
            utilization: utilization,
            resetsAt: resetsAt,
            updatedAt: updatedAt
        )
    }

    /// This entry with what it left out filled in from `stored`, the row it
    /// replaces, while both describe the same window: the same reset time, or
    /// none given and the stored one still ahead.
    func fillingGaps(from stored: ClaudeCodeRateLimitEntry) -> ClaudeCodeRateLimitEntry {
        guard utilization == nil, let storedReset = stored.resetsAt, storedReset > updatedAt,
            resetsAt == nil || resetsAt == storedReset
        else { return self }
        var merged = self
        merged.resetsAt = storedReset
        merged.utilization = stored.utilization
        merged.utilizationUpdatedAt =
            stored.utilization == nil ? nil : stored.utilizationUpdatedAt ?? stored.updatedAt
        return merged
    }

    private enum CodingKeys: String, CodingKey {
        case runtimeId = "runtime_id"
        case runtimeName = "runtime_name"
        case configDir = "config_dir"
        case rateLimitType = "rate_limit_type"
        case status, utilization
        case resetsAt = "resets_at"
        case updatedAt = "updated_at"
        case utilizationUpdatedAt = "utilization_updated_at"
    }

    /// Emit explicit nulls so the row shape is stable for readers.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(runtimeId, forKey: .runtimeId)
        try c.encode(runtimeName, forKey: .runtimeName)
        try c.encode(configDir, forKey: .configDir)
        try c.encode(rateLimitType, forKey: .rateLimitType)
        try c.encode(status, forKey: .status)
        try c.encode(utilization, forKey: .utilization)
        try c.encode(resetsAt, forKey: .resetsAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(utilizationUpdatedAt, forKey: .utilizationUpdatedAt)
    }
}

/// Keeps the latest entry per (runtime id, rate-limit type) and writes the
/// file after a short quiet period, so a burst of events costs one write.
actor ClaudeCodeRateLimitStore {
    static let shared = ClaudeCodeRateLimitStore(
        fileURL: { OsaurusPaths.config().appendingPathComponent("claude-code-rate-limits.json") }
    )

    private struct FileShape: Codable {
        var version: Int
        var limits: [ClaudeCodeRateLimitEntry]
    }

    private let fileURLProvider: @Sendable () -> URL
    private let coalesceDelay: Duration
    private var entries: [ClaudeCodeRateLimitEntry] = []
    private var loaded = false
    private var flushTask: Task<Void, Never>?

    init(fileURL: @escaping @Sendable () -> URL, coalesceDelay: Duration = .seconds(1)) {
        self.fileURLProvider = fileURL
        self.coalesceDelay = coalesceDelay
    }

    /// Replaces the row for the same runtime and type, keeps the rest. A
    /// utilization the event left out is kept within the same window.
    func record(_ event: ClaudeCodeRateLimitEntry) {
        loadIfNeeded()
        let stored = entries.last { $0.runtimeId == event.runtimeId && $0.rateLimitType == event.rateLimitType }
        let entry = stored.map(event.fillingGaps(from:)) ?? event
        entries.removeAll { $0.runtimeId == entry.runtimeId && $0.rateLimitType == entry.rateLimitType }
        entries.append(entry)
        guard flushTask == nil else { return }
        flushTask = Task { [coalesceDelay] in
            try? await Task.sleep(for: coalesceDelay)
            self.flush()
        }
    }

    /// Writes pending state now. A failed write is logged and dropped; the
    /// next event retries.
    func flush() {
        flushTask?.cancel()
        flushTask = nil
        loadIfNeeded()
        let url = fileURLProvider()
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(FileShape(version: 1, limits: entries))
            try Self.writeAtomically(data, to: url)
        } catch {
            print("[ClaudeCodeRateLimitStore] write failed: \(error.localizedDescription)")
        }
    }

    /// Existing rows survive a restart; a missing or corrupt file starts empty.
    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURLProvider()) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let shape = try? decoder.decode(FileShape.self, from: data) {
            entries = shape.limits
        }
    }

    /// Temp file created at 0600, then renamed over the target.
    private static func writeAtomically(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if rename(temp.path, url.path) != 0 {
            let code = errno
            try? fm.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
