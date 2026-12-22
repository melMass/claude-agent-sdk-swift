import Foundation

/// A saved session's metadata, read from the start and end of its transcript.
public struct SDKSessionInfo: Sendable, Hashable {
    public var sessionId: String
    /// A display title: the custom or generated title, the last prompt, a summary, or the first prompt.
    public var summary: String
    public var lastModified: Date
    public var fileSize: Int?
    /// The user-set or generated title.
    public var customTitle: String?
    public var firstPrompt: String?
    public var gitBranch: String?
    public var cwd: String?
    /// The user-set tag.
    public var tag: String?
    /// From the first entry's timestamp.
    public var createdAt: Date?
    /// Whether the session is archived (``archiveSession(_:directory:configDirectory:)``):
    /// false once it was unarchived or got another prompt, nil if it never was or comes from a ``SessionStore``.
    public var isArchived: Bool?

    /// A value made by hand, for previews and tests; ``listSessions(directory:limit:offset:includeWorktrees:configDirectory:)`` reads real ones.
    public init(
        sessionId: String, summary: String, lastModified: Date, fileSize: Int? = nil, customTitle: String? = nil,
        firstPrompt: String? = nil, gitBranch: String? = nil, cwd: String? = nil, tag: String? = nil, createdAt: Date? = nil,
        isArchived: Bool? = nil
    ) {
        self.sessionId = sessionId
        self.summary = summary
        self.lastModified = lastModified
        self.fileSize = fileSize
        self.customTitle = customTitle
        self.firstPrompt = firstPrompt
        self.gitBranch = gitBranch
        self.cwd = cwd
        self.tag = tag
        self.createdAt = createdAt
        self.isArchived = isArchived
    }
}

/// A user or assistant message read from a saved transcript.
public struct SessionMessage: Sendable {
    /// `user` or `assistant`.
    public var type: String
    public var uuid: String
    public var sessionId: String
    /// The Messages API message (`role`, `content`, …).
    public var message: JSONValue
    /// For a subagent's messages: the Agent `tool_use` that started it.
    public var parentToolUseId: String?
    /// For a nested subagent's messages: the agent that started it.
    public var parentAgentId: String?
    /// The whole transcript entry, for fields not modeled here.
    public var entry: JSONValue

    /// The message's content: a plain-text prompt is one text block.
    public var content: [ContentBlock] {
        let content = message["content"]
        if let text = content?.string { return [.text(TextBlock(text: text))] }
        return (content?.array ?? []).map(ContentBlock.init(json:))
    }

    /// The text blocks, joined.
    public var text: String { content.compactMap(\.text).joined() }

    /// When the entry was written.
    public var timestamp: Date? { entry["timestamp"]?.string.flatMap(parseDate) }

    /// The model that wrote an assistant message.
    public var model: String? { message["model"]?.string }

    /// A tool's structured result, on the user message that carries it.
    public var toolUseResult: JSONValue? { entry["toolUseResult"]?.nonNull }

    /// True for the summary that stands in for a compacted conversation.
    public var isCompactSummary: Bool { entry["isCompactSummary"]?.bool ?? false }

    /// True for a user message that holds only tool results, not a prompt.
    public var isToolResult: Bool {
        type == "user" && !content.isEmpty && content.allSatisfy { if case .toolResult = $0 { true } else { false } }
    }

    /// True for a message the person sent during a turn, which the CLI took
    /// into that turn: an `attachment` entry of type `queued_command`, read
    /// as a user message (see `includesSteers`).
    public var isSteer: Bool { entry["type"] == "attachment" }
}

/// The new session made by ``forkSession(_:directory:upToMessageId:title:configDirectory:)``.
public struct ForkSessionResult: Sendable, Hashable {
    public var sessionId: String
}

/// A timestamp as transcripts write them (ISO 8601, with or without fractional seconds).
func parseDate(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: text) { return date }
    return ISO8601DateFormatter().date(from: text)
}

/// A session's metadata from the ends of its transcript; nil for a sidechain or one with nothing to show.
func sessionInfo(id: String, lite: SessionFiles.Lite, projectPath: String?, project: URL? = nil) -> SDKSessionInfo? {
    let firstLine = lite.head.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? lite.head
    if firstLine.contains("\"isSidechain\":true") || firstLine.contains("\"isSidechain\": true") { return nil }
    let customTitle = SessionFiles.lastStringField(lite.tail, "customTitle") ?? SessionFiles.lastStringField(lite.head, "customTitle")
        ?? SessionFiles.lastStringField(lite.tail, "aiTitle") ?? SessionFiles.lastStringField(lite.head, "aiTitle")
    let nonEmptyTitle = customTitle.flatMap { $0.isEmpty ? nil : $0 }
    let firstPrompt = SessionFiles.firstPrompt(fromHead: lite.head)
    let summary = nonEmptyTitle ?? SessionFiles.lastStringField(lite.tail, "lastPrompt")
        ?? SessionFiles.lastStringField(lite.tail, "summary") ?? (firstPrompt.isEmpty ? nil : firstPrompt)
    guard let summary, !summary.isEmpty else { return nil }
    let tagLine = lite.tail.split(separator: "\n").last { $0.hasPrefix("{\"type\":\"tag\"") }
    let tag = tagLine.flatMap { SessionFiles.lastStringField(String($0), "tag") }.flatMap { $0.isEmpty ? nil : $0 }
    return SDKSessionInfo(
        sessionId: id, summary: summary, lastModified: lite.modified, fileSize: lite.size, customTitle: nonEmptyTitle,
        firstPrompt: firstPrompt.isEmpty ? nil : firstPrompt,
        gitBranch: SessionFiles.lastStringField(lite.tail, "gitBranch") ?? SessionFiles.firstStringField(lite.head, "gitBranch"),
        cwd: SessionFiles.firstStringField(lite.head, "cwd") ?? projectPath, tag: tag,
        createdAt: SessionFiles.firstStringField(lite.head, "timestamp").flatMap(parseDate),
        isArchived: project.flatMap { SessionFiles.isArchived(id, in: $0, lite: lite) })
}

private func sessions(in project: URL, projectPath: String?) -> [SDKSessionInfo] {
    let files = (try? FileManager.default.contentsOfDirectory(at: project, includingPropertiesForKeys: nil)) ?? []
    return files.compactMap { file in
        guard file.pathExtension == "jsonl" else { return nil }
        let id = file.deletingPathExtension().lastPathComponent
        guard SessionFiles.isUUID(id), let lite = SessionFiles.readLite(file) else { return nil }
        return sessionInfo(id: id, lite: lite, projectPath: projectPath, project: project)
    }
}

/// Lists saved sessions, newest first.
///
/// - Parameters:
///   - directory: A project directory: its sessions and, with
///     `includeWorktrees`, those of its git worktrees. Nil lists every project's.
///   - limit: At most this many.
///   - offset: Skips this many first (for paging).
///   - configDirectory: Claude Code's config directory; nil is
///     `$CLAUDE_CONFIG_DIR` or `~/.claude`.
public func listSessions(
    directory: String? = nil, limit: Int? = nil, offset: Int = 0, includeWorktrees: Bool = true,
    configDirectory: String? = nil
) -> [SDKSessionInfo] {
    var all: [SDKSessionInfo] = []
    if let directory {
        let canonical = SessionFiles.canonicalize(directory)
        var projects: [(URL, String?)] = []
        if let own = SessionFiles.findProjectDirectory(for: canonical, configDirectory: configDirectory) { projects.append((own, canonical)) }
        if includeWorktrees {
            for worktree in SessionFiles.worktreePaths(canonical) where worktree != canonical {
                if let url = SessionFiles.findProjectDirectory(for: worktree, configDirectory: configDirectory),
                   !projects.contains(where: { $0.0 == url })
                {
                    projects.append((url, worktree))
                }
            }
        }
        for (url, path) in projects { all += sessions(in: url, projectPath: path) }
    } else {
        for project in SessionFiles.directories(in: SessionFiles.projectsDirectory(configDirectory)) {
            all += sessions(in: project, projectPath: nil)
        }
    }
    var newest: [String: SDKSessionInfo] = [:]
    for info in all where (newest[info.sessionId]?.lastModified ?? .distantPast) < info.lastModified {
        newest[info.sessionId] = info
    }
    let sorted = newest.values.sorted { $0.lastModified > $1.lastModified }
    return SessionFiles.page(sorted, limit: limit, offset: offset)
}

/// One session's metadata; nil when it is not found, is a sidechain, or has nothing to show.
public func getSessionInfo(_ sessionId: String, directory: String? = nil, configDirectory: String? = nil) -> SDKSessionInfo? {
    guard SessionFiles.isUUID(sessionId) else { return nil }
    for (project, path) in SessionFiles.candidateProjectDirectories(directory: directory, configDirectory: configDirectory) {
        if let lite = SessionFiles.readLite(project.appendingPathComponent("\(sessionId).jsonl")) {
            return sessionInfo(id: sessionId, lite: lite, projectPath: path, project: project)
        }
    }
    return nil
}

/// A session's conversation, oldest first: user and assistant messages along
/// the transcript's main chain. Empty when the session is not found.
///
/// - Parameter includesSteers: Also the messages the person sent during a
///   turn, which the CLI took into it (``SessionMessage/isSteer``). The
///   official SDKs leave them out.
public func getSessionMessages(
    _ sessionId: String, directory: String? = nil, limit: Int? = nil, offset: Int = 0, includesSteers: Bool = false,
    configDirectory: String? = nil
) -> [SessionMessage] {
    guard SessionFiles.isUUID(sessionId),
          let (file, _) = SessionFiles.findSessionFile(sessionId, directory: directory, configDirectory: configDirectory),
          let content = try? Data(contentsOf: file, options: .mappedIfSafe)
    else { return [] }
    let chain = SessionFiles.conversationChain(SessionFiles.tailEntries(content))
    let messages = chain.filter { SessionFiles.isVisible($0, includesSteers: includesSteers) }.map { sessionMessage($0) }
    return SessionFiles.page(messages, limit: limit, offset: offset)
}

/// A transcript entry as a message; a steer (`queued_command`) as a user message of its prompt.
func sessionMessage(_ entry: JSONValue, parentToolUseId: String? = nil, parentAgentId: String? = nil) -> SessionMessage {
    if SessionFiles.isSteer(entry), let prompt = entry["attachment"]?["prompt"] {
        return SessionMessage(
            type: "user", uuid: entry["uuid"]?.string ?? "", sessionId: entry["sessionId"]?.string ?? "",
            message: ["role": "user", "content": prompt], parentToolUseId: parentToolUseId, parentAgentId: parentAgentId, entry: entry)
    }
    return SessionMessage(
        type: entry["type"] == "user" ? "user" : "assistant", uuid: entry["uuid"]?.string ?? "",
        sessionId: entry["sessionId"]?.string ?? "", message: entry["message"] ?? .null,
        parentToolUseId: parentToolUseId, parentAgentId: parentAgentId, entry: entry)
}

/// `agent-<id>.jsonl` transcripts under a session's `subagents/` folder, nested folders included.
private func agentFiles(_ sessionId: String, directory: String?, configDirectory: String?) -> [(id: String, file: URL)] {
    guard let (file, _) = SessionFiles.findSessionFile(sessionId, directory: directory, configDirectory: configDirectory) else { return [] }
    let root = file.deletingPathExtension().appendingPathComponent("subagents")
    var results: [(String, URL)] = []
    func walk(_ url: URL) {
        let entries = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for entry in entries {
            let name = entry.lastPathComponent
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                walk(entry)
            } else if name.hasPrefix("agent-"), name.hasSuffix(".jsonl") {
                results.append((String(name.dropFirst("agent-".count).dropLast(".jsonl".count)), entry))
            }
        }
    }
    walk(root)
    return results
}

/// The ids of a session's subagents.
public func listSubagents(_ sessionId: String, directory: String? = nil, configDirectory: String? = nil) -> [String] {
    guard SessionFiles.isUUID(sessionId) else { return [] }
    return agentFiles(sessionId, directory: directory, configDirectory: configDirectory).map(\.id)
}

/// A subagent as its `.meta.json` sidecar describes it: the Agent call that
/// started it, known without reading its transcript.
public struct SubagentInfo: Sendable, Hashable {
    public var agentId: String
    /// The Agent `tool_use` that started it.
    public var toolUseId: String?
    /// `general-purpose`, `Explore`, a plugin's agent, …
    public var agentType: String?
    public var description: String?
    /// Set once the subagent has answered; older sidecars leave it out.
    public var isFinished: Bool

    public init(agentId: String, toolUseId: String? = nil, agentType: String? = nil, description: String? = nil, isFinished: Bool = false) {
        self.agentId = agentId
        self.toolUseId = toolUseId
        self.agentType = agentType
        self.description = description
        self.isFinished = isFinished
    }
}

/// A session's subagents and the calls that started them, from their sidecars only.
public func listSubagentInfos(_ sessionId: String, directory: String? = nil, configDirectory: String? = nil) -> [SubagentInfo] {
    guard SessionFiles.isUUID(sessionId) else { return [] }
    return agentFiles(sessionId, directory: directory, configDirectory: configDirectory).map { agent in
        let meta = readAgentMetadata(besides: agent.file)
        return SubagentInfo(agentId: agent.id, toolUseId: meta?["toolUseId"]?.string, agentType: meta?["agentType"]?.string,
                            description: meta?["description"]?.string, isFinished: meta?["finished"]?.bool ?? false)
    }
}

/// A subagent's conversation, oldest first. Each message carries the Agent
/// `tool_use` that started the subagent, from its `.meta.json` sidecar.
public func getSubagentMessages(
    _ sessionId: String, agentId: String, directory: String? = nil, limit: Int? = nil, offset: Int = 0,
    configDirectory: String? = nil
) -> [SessionMessage] {
    guard SessionFiles.isUUID(sessionId), !agentId.isEmpty,
          let match = agentFiles(sessionId, directory: directory, configDirectory: configDirectory).first(where: { $0.id == agentId }),
          let content = try? Data(contentsOf: match.file, options: .mappedIfSafe)
    else { return [] }
    return subagentMessages(
        SessionFiles.transcriptEntries(content), metadata: readAgentMetadata(besides: match.file), limit: limit, offset: offset)
}

/// Where a subagent transcript's metadata is: `agent-<id>.meta.json` beside `agent-<id>.jsonl`.
func agentMetadataFile(besides transcript: URL) -> URL {
    transcript.deletingLastPathComponent()
        .appendingPathComponent(String(transcript.lastPathComponent.dropLast(".jsonl".count)) + ".meta.json")
}

func readAgentMetadata(besides transcript: URL) -> JSONValue? {
    (try? Data(contentsOf: agentMetadataFile(besides: transcript))).flatMap { try? JSONValue.parse($0) }
}

/// A subagent's conversation from the chain entries of its transcript.
func subagentMessages(_ entries: [JSONValue], metadata meta: JSONValue?, limit: Int?, offset: Int) -> [SessionMessage] {
    var byUUID: [String: JSONValue] = [:]
    for entry in entries { byUUID[entry["uuid"]?.string ?? ""] = entry }
    var chain: [JSONValue] = []
    var seen: Set<String> = []
    var current = entries.last { $0["type"] == "user" || $0["type"] == "assistant" }
    while let entry = current, let uuid = entry["uuid"]?.string, seen.insert(uuid).inserted {
        chain.append(entry)
        current = entry["parentUuid"]?.string.flatMap { byUUID[$0] }
    }
    let messages = chain.reversed().filter { $0["type"] == "user" || $0["type"] == "assistant" }.map {
        sessionMessage($0, parentToolUseId: meta?["toolUseId"]?.string, parentAgentId: meta?["parentAgentId"]?.string)
    }
    return SessionFiles.page(messages, limit: limit, offset: offset)
}
