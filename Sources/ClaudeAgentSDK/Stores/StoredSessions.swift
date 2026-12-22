import Foundation

// The session functions of Sessions.swift and SessionMutations.swift, on a
// SessionStore. `directory` gives the project key; nil is this process's directory.

// MARK: - Reading

/// Lists the sessions a store has for a directory, newest first.
///
/// With ``SessionStoreSummaries`` this loads only sessions whose summary is
/// missing or stale; otherwise it loads every one, 16 at a time. A session
/// that fails to load is listed with an empty summary. Worktrees are not included.
public func listSessions(
    in store: SessionStore, directory: String? = nil, limit: Int? = nil, offset: Int = 0
) async throws -> [SDKSessionInfo] {
    let path = SessionFiles.canonicalize(directory ?? FileManager.default.currentDirectoryPath)
    let projectKey = SessionFiles.sanitize(path)
    let listing = store as? SessionStoreListing
    let listed = try await listing?.listSessions(projectKey: projectKey)

    guard let summarizing = store as? SessionStoreSummaries else {
        guard let listed else {
            throw InvalidOptionsError("Listing sessions needs a store that conforms to SessionStoreListing or SessionStoreSummaries")
        }
        let infos = await loadInfos(listed, from: store, projectKey: projectKey, path: path)
        return SessionFiles.page(infos.values.sorted { $0.lastModified > $1.lastModified }, limit: limit, offset: offset)
    }

    // A row per session: its summary, or nothing yet when that is missing or stale.
    let known = listed.map { Dictionary($0.map { ($0.sessionId, $0.mtime) }, uniquingKeysWith: max) }
    var rows: [(entry: SessionStoreListEntry, info: SDKSessionInfo?)] = []
    var summarized: Set<String> = []
    for summary in try await summarizing.listSessionSummaries(projectKey: projectKey) {
        if let known {
            guard let mtime = known[summary.sessionId], summary.mtime >= mtime else { continue }
        }
        summarized.insert(summary.sessionId)
        if let info = summary.info(projectPath: path) {
            rows.append((SessionStoreListEntry(sessionId: summary.sessionId, mtime: summary.mtime), info))
        }
    }
    rows += (listed ?? []).filter { !summarized.contains($0.sessionId) }.map { ($0, nil) }
    // Paged before loading, so that a page loads at most its own size.
    let page = SessionFiles.page(rows.sorted { $0.entry.mtime > $1.entry.mtime }, limit: limit, offset: offset)
    let loaded = await loadInfos(page.filter { $0.info == nil }.map(\.entry), from: store, projectKey: projectKey, path: path)
    return page.compactMap { $0.info ?? loaded[$0.entry.sessionId] }
}

/// Loads sessions for their metadata, a few at a time; those with nothing to show are left out.
private func loadInfos(
    _ entries: [SessionStoreListEntry], from store: SessionStore, projectKey: String, path: String
) async -> [String: SDKSessionInfo] {
    await withTaskGroup(of: SDKSessionInfo?.self) { group in
        var waiting = entries.makeIterator()
        func startNext() {
            guard let entry = waiting.next() else { return }
            group.addTask {
                let modified = Date(milliseconds: entry.mtime)
                do {
                    let stored = try await store.load(SessionKey(projectKey: projectKey, sessionId: entry.sessionId))
                    return stored.flatMap { storedInfo(entry.sessionId, $0, modified: modified, path: path) }
                } catch {
                    return SDKSessionInfo(sessionId: entry.sessionId, summary: "", lastModified: modified)
                }
            }
        }
        for _ in 0..<16 { startNext() }
        var infos: [String: SDKSessionInfo] = [:]
        for await info in group {
            if let info { infos[info.sessionId] = info }
            startNext()
        }
        return infos
    }
}

private func storedInfo(_ sessionId: String, _ entries: [JSONValue], modified: Date, path: String) -> SDKSessionInfo? {
    guard !entries.isEmpty else { return nil }
    let data = Data(transcriptText(entries).utf8)
    let lite = SessionFiles.Lite(
        modified: modified, size: data.count, head: String(decoding: data.prefix(SessionFiles.liteReadSize), as: UTF8.self),
        tail: String(decoding: data.suffix(SessionFiles.liteReadSize), as: UTF8.self))
    return sessionInfo(id: sessionId, lite: lite, projectPath: path)
}

/// One stored session's metadata; nil when it is not found, is a sidechain, or has nothing to show.
public func getSessionInfo(_ sessionId: String, in store: SessionStore, directory: String? = nil) async throws -> SDKSessionInfo? {
    guard SessionFiles.isUUID(sessionId), let entries = try await store.load(storeKey(sessionId, directory)) else { return nil }
    let modified = entries.last?["timestamp"]?.string.flatMap(parseDate) ?? Date()
    return storedInfo(
        sessionId, entries, modified: modified,
        path: SessionFiles.canonicalize(directory ?? FileManager.default.currentDirectoryPath))
}

/// A stored session's conversation, oldest first; empty when it is not found.
///
/// - Parameter includesSteers: Also the messages sent during a turn (``SessionMessage/isSteer``).
public func getSessionMessages(
    _ sessionId: String, in store: SessionStore, directory: String? = nil, limit: Int? = nil, offset: Int = 0,
    includesSteers: Bool = false
) async throws -> [SessionMessage] {
    guard SessionFiles.isUUID(sessionId), let entries = try await store.load(storeKey(sessionId, directory)) else { return [] }
    let messages = SessionFiles.conversationChain(entries.filter(SessionFiles.isChainEntry))
        .filter { SessionFiles.isVisible($0, includesSteers: includesSteers) }.map { sessionMessage($0) }
    return SessionFiles.page(messages, limit: limit, offset: offset)
}

/// The ids of a stored session's subagents. The store has to conform to ``SessionStoreSubkeys``.
public func listSubagents(_ sessionId: String, in store: SessionStore, directory: String? = nil) async throws -> [String] {
    guard SessionFiles.isUUID(sessionId) else { return [] }
    guard let store = store as? SessionStoreSubkeys else {
        throw InvalidOptionsError("Listing subagents needs a store that conforms to SessionStoreSubkeys")
    }
    var seen: Set<String> = []
    return try await store.listSubkeys(projectKey: sessionProjectKey(for: directory), sessionId: sessionId)
        .compactMap(agentId).filter { seen.insert($0).inserted }
}

/// A stored subagent's conversation, oldest first; empty when it is not found.
public func getSubagentMessages(
    _ sessionId: String, agentId id: String, in store: SessionStore, directory: String? = nil, limit: Int? = nil, offset: Int = 0
) async throws -> [SessionMessage] {
    guard SessionFiles.isUUID(sessionId), !id.isEmpty else { return [] }
    var key = storeKey(sessionId, directory)
    key.subpath = "subagents/agent-\(id)"
    if let store = store as? SessionStoreSubkeys {
        // It may be nested, e.g. under `subagents/workflows/<run>/`.
        let subpaths = try await store.listSubkeys(projectKey: key.projectKey, sessionId: sessionId)
        guard let match = subpaths.first(where: { agentId($0) == id }) else { return [] }
        key.subpath = match
    }
    guard let entries = try await store.load(key) else { return [] }
    let (metadata, transcript) = splitAgentMetadata(entries)
    return subagentMessages(transcript.filter(SessionFiles.isChainEntry), metadata: metadata, limit: limit, offset: offset)
}

private func storeKey(_ sessionId: String, _ directory: String?) -> SessionKey {
    SessionKey(projectKey: sessionProjectKey(for: directory), sessionId: sessionId)
}

/// The agent a `subagents/…/agent-<id>` subpath belongs to.
private func agentId(_ subpath: String) -> String? {
    guard subpath.hasPrefix("subagents/"), let name = subpath.split(separator: "/").last, name.hasPrefix("agent-") else { return nil }
    return String(name.dropFirst("agent-".count))
}

/// A subagent's `.meta.json` travels in its stored transcript as an
/// `agent_metadata` entry, the last of which counts.
func splitAgentMetadata(_ entries: [JSONValue]) -> (metadata: JSONValue?, transcript: [JSONValue]) {
    (entries.last { $0["type"] == "agent_metadata" }, entries.filter { $0["type"] != "agent_metadata" })
}

// MARK: - Changing

/// Renames a stored session; the latest title wins.
public func renameSession(_ sessionId: String, title: String, in store: SessionStore, directory: String? = nil) async throws {
    try requireUUID(sessionId)
    try await store.append([storeEntry(["type": "custom-title", "customTitle": .string(validTitle(title))], sessionId)],
                           to: storeKey(sessionId, directory))
}

/// Tags a stored session; nil clears the tag.
public func tagSession(_ sessionId: String, tag: String?, in store: SessionStore, directory: String? = nil) async throws {
    try requireUUID(sessionId)
    try await store.append([storeEntry(["type": "tag", "tag": .string(validTag(tag))], sessionId)], to: storeKey(sessionId, directory))
}

private func storeEntry(_ fields: [String: JSONValue], _ sessionId: String) -> JSONValue {
    .object(fields.merging([
        "sessionId": .string(sessionId), "uuid": .string(UUID().uuidString.lowercased()), "timestamp": .string(nowStamp()),
    ]) { given, _ in given })
}

/// Deletes a session from a store. Does nothing when the store does not
/// conform to ``SessionStoreDeletion``, as an append-only one would not.
public func deleteSession(_ sessionId: String, in store: SessionStore, directory: String? = nil) async throws {
    try requireUUID(sessionId)
    try await (store as? SessionStoreDeletion)?.delete(storeKey(sessionId, directory))
}

/// Copies a stored session into a new one in the same store, with fresh
/// message uuids, optionally only up to a message.
///
/// - Parameter title: The copy's title; nil derives one from the original plus " (fork)".
public func forkSession(
    _ sessionId: String, in store: SessionStore, directory: String? = nil, upToMessageId: String? = nil, title: String? = nil
) async throws -> ForkSessionResult {
    try requireUUID(sessionId)
    guard let entries = try await store.load(storeKey(sessionId, directory)), !entries.isEmpty else {
        throw SessionNotFoundError(message: "Session \(sessionId) not found")
    }
    let fork = try forkEntries(entries, sessionId: sessionId, upToMessageId: upToMessageId, title: title) {
        func latest(_ field: String) -> String? { entries.last { $0[field]?.string?.isEmpty == false }?[field]?.string }
        return latest("customTitle") ?? latest("aiTitle") ?? SessionFiles.firstPrompt(entries)
    }
    try await store.append(fork.entries, to: storeKey(fork.sessionId, directory))
    return ForkSessionResult(sessionId: fork.sessionId)
}

// MARK: - Importing

/// Copies a local session into a store, to move it there or to fill the gap
/// after a ``MirrorError``. It is filed as a mirrored session would be, so it
/// can resume from the store. Importing again is safe with a store that
/// drops entries whose `uuid` it has.
///
/// - Parameters:
///   - directory: The session's directory; nil looks in every project.
///   - batchSize: The most entries per `append`; a batch also ends at 1 MiB.
public func importSession(
    _ sessionId: String, to store: SessionStore, directory: String? = nil, includeSubagents: Bool = true, batchSize: Int = 500,
    configDirectory: String? = nil
) async throws {
    try requireUUID(sessionId)
    guard let (file, project) = SessionFiles.findSessionFile(sessionId, directory: directory, configDirectory: configDirectory) else {
        throw SessionNotFoundError(message: "Session \(sessionId) not found")
    }
    let key = SessionKey(projectKey: project.lastPathComponent, sessionId: sessionId)
    try await importTranscript(file, to: key, in: store, batchSize: batchSize)
    guard includeSubagents else { return }

    let folder = file.deletingPathExtension()
    for path in FileManager.default.subpaths(atPath: folder.appendingPathComponent("subagents").path)?.sorted() ?? []
    where path.hasSuffix(".jsonl") {
        let transcript = folder.appendingPathComponent("subagents/\(path)")
        var agentKey = key
        agentKey.subpath = "subagents/" + path.dropLast(".jsonl".count)
        try await importTranscript(transcript, to: agentKey, in: store, batchSize: batchSize)
        if var metadata = readAgentMetadata(besides: transcript)?.object {
            metadata["type"] = "agent_metadata"
            try await store.append([.object(metadata)], to: agentKey)
        }
    }
}

private func importTranscript(_ file: URL, to key: SessionKey, in store: SessionStore, batchSize: Int) async throws {
    let data = try Data(contentsOf: file, options: .mappedIfSafe)
    var batch: [JSONValue] = []
    var bytes = 0
    var start = data.startIndex
    while start < data.endIndex {
        let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
        let line = data[start..<end]
        start = end < data.endIndex ? data.index(after: end) : end
        guard !line.isEmpty else { continue }
        do {
            batch.append(try JSONValue.parse(Data(line)))
        } catch {
            throw SessionStoreError("\(file.path) has a line that is not JSON; \(key.sessionId) was imported up to it at most")
        }
        bytes += line.count
        if batch.count >= max(batchSize, 1) || bytes >= TranscriptMirror.maxPendingBytes {
            try await store.append(batch, to: key)
            batch = []
            bytes = 0
        }
    }
    if !batch.isEmpty { try await store.append(batch, to: key) }
}
