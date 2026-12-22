import Foundation

/// Names a transcript in a ``SessionStore``: a session's own, or one of its subagents'.
public struct SessionKey: Sendable, Hashable, Codable {
    /// The scope the session is filed under: by default its directory, as
    /// ``sessionProjectKey(for:)`` writes it.
    public var projectKey: String
    public var sessionId: String
    /// Nil for the session's own transcript; `subagents/agent-<id>` and the
    /// like for others. Opaque to a store: a suffix of the storage key.
    public var subpath: String?

    public init(projectKey: String, sessionId: String, subpath: String? = nil) {
        self.projectKey = projectKey
        self.sessionId = sessionId
        self.subpath = subpath
    }
}

/// Keeps a copy of session transcripts outside this machine's disk. The CLI
/// still writes its local transcript; the store gets every line after it, and
/// a session can resume from the store where the local file is missing.
///
/// Appending and loading are all a store needs. Each further ability is a
/// protocol of its own, which the SDK looks for: ``SessionStoreListing``,
/// ``SessionStoreSummaries``, ``SessionStoreSubkeys`` and ``SessionStoreDeletion``.
/// The SDK deletes nothing by itself; retention is the store's business.
///
/// ``checkSessionStoreConformance(skipping:makeStore:)`` tests an implementation.
public protocol SessionStore: Sendable {
    /// Adds transcript entries, one per line of the local file, in order.
    ///
    /// Entries are opaque JSON. Most carry a `uuid`, to be used as an
    /// idempotency key: a batch that failed is sent again (3 attempts in all)
    /// and may overlap a partial write. Entries without one are appended as
    /// they come. A batch that keeps failing, or takes over a minute, is
    /// dropped and reported as ``SystemMessage/mirrorError``.
    func append(_ entries: [JSONValue], to key: SessionKey) async throws

    /// Every entry of a transcript, equal to what was appended (object keys
    /// may be reordered); nil for a key never written.
    func load(_ key: SessionKey) async throws -> [JSONValue]?
}

/// A store that can list a project's sessions; needed to continue the latest one.
public protocol SessionStoreListing: SessionStore {
    /// The sessions of a project, in any order, without subagent transcripts.
    func listSessions(projectKey: String) async throws -> [SessionStoreListEntry]
}

/// A store that keeps a summary beside each session, so that listing sessions
/// loads no transcripts.
public protocol SessionStoreSummaries: SessionStore {
    /// The summaries of a project's sessions, which the store keeps by
    /// calling ``foldSessionSummary(_:key:entries:)`` in `append`. Appends to
    /// one session that can race must serialize that read, fold and write.
    func listSessionSummaries(projectKey: String) async throws -> [SessionSummaryEntry]
}

/// A store that can list a session's subagent transcripts, which a resume then restores too.
public protocol SessionStoreSubkeys: SessionStore {
    /// The subpaths stored under a session.
    func listSubkeys(projectKey: String, sessionId: String) async throws -> [String]
}

/// A store that can delete.
public protocol SessionStoreDeletion: SessionStore {
    /// Deletes a transcript. Without a subpath, everything stored under the session goes with it.
    func delete(_ key: SessionKey) async throws
}

/// A session as ``SessionStoreListing`` lists it.
public struct SessionStoreListEntry: Sendable, Hashable, Codable {
    public var sessionId: String
    /// When it was last written, in milliseconds since 1970.
    public var mtime: Int

    public init(sessionId: String, mtime: Int) {
        self.sessionId = sessionId
        self.mtime = mtime
    }
}

/// A session's running summary, kept by a store that conforms to ``SessionStoreSummaries``.
public struct SessionSummaryEntry: Sendable, Hashable, Codable {
    public var sessionId: String
    /// When the summary was written, in milliseconds since 1970: set by the
    /// store after ``foldSessionSummary(_:key:entries:)``, from the clock its
    /// ``SessionStoreListEntry/mtime`` uses. A summary older than its session counts as stale.
    public var mtime: Int
    /// The SDK's own state: keep it as it is.
    public var data: JSONValue

    public init(sessionId: String, mtime: Int, data: JSONValue) {
        self.sessionId = sessionId
        self.mtime = mtime
        self.data = data
    }
}

/// When mirrored entries are written to a ``SessionStore``.
public enum SessionStoreFlushMode: Sendable, Hashable {
    /// Once a turn, before its result is delivered, or past 500 entries or 1 MiB.
    case batched
    /// As they come, in the background.
    case eager
}

/// A ``SessionStore`` failed while a session was read from it.
public struct SessionStoreError: ClaudeSDKError {
    public let message: String
    init(_ message: String) { self.message = message }
}

/// A batch of transcript entries that a ``SessionStore`` did not take. The
/// local transcript has them, and ``importSession(_:to:directory:includeSubagents:batchSize:configDirectory:)`` catches the store up.
public struct MirrorError: Sendable, Hashable {
    public var key: SessionKey?
    public var error: String

    /// The system message that reports it.
    var frame: JSONValue {
        [
            "type": "system", "subtype": "mirror_error", "error": .string(error), "session_id": .string(key?.sessionId ?? ""),
            "key": key.flatMap { try? JSONValue(encoding: $0) } ?? .null, "uuid": .string(UUID().uuidString.lowercased()),
        ]
    }
}

/// The ``SessionKey/projectKey`` of a directory: its real path as the CLI
/// names project folders, so that the store's keys match the local ones.
///
/// - Parameter directory: Nil is this process's directory.
public func sessionProjectKey(for directory: String? = nil) -> String {
    SessionFiles.sanitize(SessionFiles.canonicalize(directory ?? FileManager.default.currentDirectoryPath))
}

// MARK: - Summaries

/// Fields whose latest value counts, and their names in ``SessionSummaryEntry/data``.
private let latestFields = [
    "customTitle": "custom_title", "aiTitle": "ai_title", "lastPrompt": "last_prompt", "summary": "summary_hint",
    "gitBranch": "git_branch",
]

/// Adds newly appended entries to a session's running summary, for a store
/// that conforms to ``SessionStoreSummaries``. Leave out keys with a
/// ``SessionKey/subpath``: a subagent's entries are not part of its session's summary.
///
/// - Parameter previous: The stored summary, nil for a new session.
/// - Returns: The summary to store, once its ``SessionSummaryEntry/mtime`` is set to the time of the write.
public func foldSessionSummary(_ previous: SessionSummaryEntry?, key: SessionKey, entries: [JSONValue]) -> SessionSummaryEntry {
    var data = previous?.data.object ?? [:]
    for entry in entries {
        if data["is_sidechain"] == nil { data["is_sidechain"] = .bool(entry["isSidechain"]?.bool == true) }
        if data["created_at"] == nil, let date = entry["timestamp"]?.string.flatMap(parseDate) {
            data["created_at"] = .int(Int((date.timeIntervalSince1970 * 1000).rounded()))
        }
        if data["cwd"] == nil, let cwd = entry["cwd"]?.string, !cwd.isEmpty { data["cwd"] = .string(cwd) }
        if data["first_prompt"] == nil {
            switch SessionFiles.promptText(entry) {
            case let .prompt(text)?: data["first_prompt"] = .string(text)
            case let .command(name)?: if data["command_fallback"] == nil { data["command_fallback"] = .string(name) }
            case nil: break
            }
        }
        for (field, name) in latestFields { if let value = entry[field]?.string { data[name] = .string(value) } }
        if entry["type"] == "tag" {
            // An empty tag clears it.
            data["tag"] = entry["tag"]?.string.flatMap { $0.isEmpty ? nil : .string($0) }
        }
    }
    return SessionSummaryEntry(sessionId: previous?.sessionId ?? key.sessionId, mtime: previous?.mtime ?? 0, data: .object(data))
}

extension SessionSummaryEntry {
    /// The session's metadata; nil for a sidechain or a session with nothing to show.
    func info(projectPath: String) -> SDKSessionInfo? {
        guard data["is_sidechain"]?.bool != true else { return nil }
        func text(_ name: String) -> String? { data[name]?.string.flatMap { $0.isEmpty ? nil : $0 } }
        let firstPrompt = text("first_prompt") ?? text("command_fallback")
        let title = text("custom_title") ?? text("ai_title")
        guard let summary = title ?? text("last_prompt") ?? text("summary_hint") ?? firstPrompt else { return nil }
        return SDKSessionInfo(
            sessionId: sessionId, summary: summary, lastModified: Date(milliseconds: mtime), customTitle: title,
            firstPrompt: firstPrompt, gitBranch: text("git_branch"), cwd: text("cwd") ?? projectPath, tag: text("tag"),
            createdAt: data["created_at"]?.int.map(Date.init(milliseconds:)))
    }
}

extension Date {
    init(milliseconds: Int) { self.init(timeIntervalSince1970: Double(milliseconds) / 1000) }
}

// MARK: - In memory

/// A ``SessionStore`` that lives in this process, for tests and development.
public actor InMemorySessionStore: SessionStoreListing, SessionStoreSummaries, SessionStoreSubkeys, SessionStoreDeletion {
    private var transcripts: [SessionKey: [JSONValue]] = [:]
    private var mtimes: [SessionKey: Int] = [:]
    private var summaries: [SessionKey: SessionSummaryEntry] = [:]
    private var lastMtime = 0

    public init() {}

    public func append(_ entries: [JSONValue], to key: SessionKey) {
        transcripts[key, default: []] += entries
        // Strictly increasing, so that no two writes look simultaneous.
        lastMtime = max(Int(Date().timeIntervalSince1970 * 1000), lastMtime + 1)
        mtimes[key] = lastMtime
        if key.subpath == nil {
            summaries[key] = foldSessionSummary(summaries[key], key: key, entries: entries)
            summaries[key]?.mtime = lastMtime
        }
    }

    public func load(_ key: SessionKey) -> [JSONValue]? { transcripts[key] }

    public func listSessions(projectKey: String) -> [SessionStoreListEntry] {
        transcripts.keys.filter { $0.projectKey == projectKey && $0.subpath == nil }
            .map { SessionStoreListEntry(sessionId: $0.sessionId, mtime: mtimes[$0] ?? 0) }
    }

    public func listSessionSummaries(projectKey: String) -> [SessionSummaryEntry] {
        summaries.filter { $0.key.projectKey == projectKey }.map(\.value)
    }

    public func listSubkeys(projectKey: String, sessionId: String) -> [String] {
        transcripts.keys.filter { $0.projectKey == projectKey && $0.sessionId == sessionId }.compactMap(\.subpath)
    }

    public func delete(_ key: SessionKey) {
        let doomed = transcripts.keys.filter {
            $0 == key || (key.subpath == nil && $0.projectKey == key.projectKey && $0.sessionId == key.sessionId)
        }
        for key in doomed {
            transcripts[key] = nil
            mtimes[key] = nil
            summaries[key] = nil
        }
    }
}
