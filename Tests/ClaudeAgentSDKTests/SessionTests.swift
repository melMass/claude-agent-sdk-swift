import Foundation
import Testing
@testable import ClaudeAgentSDK

/// A Claude Code config directory in a temporary folder, with transcripts written by hand.
struct SessionFixture {
    let config: URL
    let projectPath = "/Users/someone/app"

    init() throws {
        config = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    var project: URL { config.appendingPathComponent("projects").appendingPathComponent(SessionFiles.sanitize(projectPath)) }

    /// Writes a transcript; each line starts with its `"type"`, as the CLI writes them.
    func write(_ id: String, _ entries: [JSONValue], modified: Date? = nil) throws {
        let file = project.appendingPathComponent("\(id).jsonl")
        let lines = entries.map { entry in
            var rest = entry
            rest["type"] = nil
            let body = rest.jsonString.dropFirst()
            return "{\"type\":\(entry["type"]?.jsonString ?? "null")" + (body == "}" ? "}" : "," + body)
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path) }
    }

    func remove() { try? FileManager.default.removeItem(at: config) }
}

private func entry(_ type: String, _ uuid: String, parent: String?, _ content: JSONValue, session: String, extra: [String: JSONValue] = [:]) -> JSONValue {
    var object: [String: JSONValue] = [
        "type": .string(type), "uuid": .string(uuid), "parentUuid": JSONValue(parent), "sessionId": .string(session),
        "timestamp": "2026-10-01T10:00:00.000Z", "cwd": "/Users/someone/app", "gitBranch": "main",
        "message": ["role": .string(type), "content": content],
    ]
    for (key, value) in extra { object[key] = value }
    return .object(object)
}

@Suite struct SessionTests {
    static let a = "11111111-1111-4111-8111-111111111111"
    static let b = "22222222-2222-4222-8222-222222222222"

    @Test func projectFolderIsThePathWithDashes() {
        #expect(SessionFiles.sanitize("/Users/me/.dot") == "-Users-me--dot")
        #expect(SessionFiles.sanitize("/Users/me/Library/Application Support/MTBAgentUI/Claude")
            == "-Users-me-Library-Application-Support-MTBAgentUI-Claude")
        let long = "/" + String(repeating: "x", count: 250)
        let name = SessionFiles.sanitize(long)
        #expect(name.hasPrefix("-" + String(repeating: "x", count: 199) + "-"))
        #expect(name.count > 200)
    }

    /// A folder with the same 200-character prefix belongs to a long path
    /// only if a session in it records that path.
    @Test func longPathsMatchAFolderOnlyByTheirRecordedPath() throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        let config = fixture.config.path
        let shared = "/" + String(repeating: "x", count: 220)
        let folder = fixture.config.appendingPathComponent("projects/\(SessionFiles.sanitize(shared + "/one").prefix(200))-otherhash")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcript = folder.appendingPathComponent("\(Self.a).jsonl")
        func find(_ path: String) -> String? {
            SessionFiles.findProjectDirectory(for: path, configDirectory: config)?.lastPathComponent
        }
        // The nested `cwd` is a tool payload's, not the session's.
        let lines: [JSONValue] = [
            ["type": "user", "message": ["content": [["input": ["cwd": .string(shared + "/two")]]]]],
            ["type": "user", "cwd": .string(shared + "/one")],
        ]
        try Data(lines.map(\.jsonString).joined(separator: "\n").utf8).write(to: transcript)
        #expect(find(shared + "/one") == folder.lastPathComponent)
        #expect(find(shared + "/two") == nil)

        let moved: JSONValue = ["type": "relocated", "relocatedCwd": .string(shared + "/two")]
        try Data((lines + [moved]).map(\.jsonString).joined(separator: "\n").utf8).write(to: transcript)
        #expect(find(shared + "/one") == nil)
        #expect(find(shared + "/two") == folder.lastPathComponent)
    }

    /// The CLI finds the messages a compaction kept by the uuids in its
    /// metadata; a fork gives every message a new one.
    @Test(arguments: [nil, "summary", "after"]) func forksKeepTheMessagesACompactionKept(upTo: String?) throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        let ids = ["kept", "boundary", "summary", "after"].reduce(into: [String: String]()) { $0[$1] = UUID().uuidString.lowercased() }
        func metadata(kept: String, anchor: String) -> JSONValue {
            ["trigger": "manual",
             "preservedMessages": ["anchorUuid": .string(anchor), "uuids": [.string(kept)]],
             "preservedSegment": ["headUuid": .string(kept), "anchorUuid": .string(anchor), "tailUuid": .string(kept)]]
        }
        let original = metadata(kept: ids["kept"]!, anchor: ids["summary"]!)
        try fixture.write(Self.a, [
            entry("user", ids["kept"]!, parent: nil, "Hi", session: Self.a),
            entry("system", ids["boundary"]!, parent: nil, "", session: Self.a, extra: ["compactMetadata": original]),
            entry("user", ids["summary"]!, parent: ids["boundary"], "Summary", session: Self.a),
            entry("user", ids["after"]!, parent: ids["summary"], "Next", session: Self.a),
        ])
        let fork = try forkSession(Self.a, upToMessageId: upTo.map { ids[$0]! }, configDirectory: fixture.config.path)
        let text = try String(contentsOf: fixture.project.appendingPathComponent("\(fork.sessionId).jsonl"), encoding: .utf8)
        let forked = try text.split(separator: "\n").map { try JSONValue.parse(String($0)) }
        // A fork cut at the summary has no place for the kept messages: the CLI skips a list it cannot match.
        let expected = upTo == "summary" ? original
            : metadata(kept: forked[0]["uuid"]?.string ?? "", anchor: forked[2]["uuid"]?.string ?? "")
        #expect(forked[1]["compactMetadata"] == expected)
    }

    @Test func listsSessionsNewestFirstWithTitlesAndTags() throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        try fixture.write(Self.a, [
            entry("user", "u1", parent: nil, "<command-name>/clear</command-name>", session: Self.a),
            entry("user", "u2", parent: "u1", "Plan the trip to Lisbon", session: Self.a),
            entry("assistant", "u3", parent: "u2", [["type": "text", "text": "Sure."]], session: Self.a),
        ], modified: Date(timeIntervalSince1970: 1000))
        try fixture.write(Self.b, [
            entry("user", "v1", parent: nil, "Fix the build", session: Self.b),
            ["type": "custom-title", "customTitle": "Build fix", "sessionId": .string(Self.b)],
            ["type": "tag", "tag": "work", "sessionId": .string(Self.b)],
        ], modified: Date(timeIntervalSince1970: 2000))
        try Data("{}\n".utf8).write(to: fixture.project.appendingPathComponent("not-a-uuid.jsonl"))

        let sessions = listSessions(configDirectory: fixture.config.path)
        #expect(sessions.map(\.sessionId) == [Self.b, Self.a])
        #expect(sessions[0].summary == "Build fix")
        #expect(sessions[0].customTitle == "Build fix")
        #expect(sessions[0].tag == "work")
        #expect(sessions[1].summary == "Plan the trip to Lisbon")
        #expect(sessions[1].firstPrompt == "Plan the trip to Lisbon")
        #expect(sessions[1].gitBranch == "main")
        #expect(sessions[1].createdAt != nil)
        #expect(listSessions(limit: 1, offset: 1, configDirectory: fixture.config.path).map(\.sessionId) == [Self.a])
        #expect(getSessionInfo(Self.b, configDirectory: fixture.config.path)?.tag == "work")
        #expect(getSessionInfo("not-a-uuid", configDirectory: fixture.config.path) == nil)
    }

    @Test func readsTheMainChainOfAConversation() throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        try fixture.write(Self.a, [
            entry("user", "u1", parent: nil, "Hello", session: Self.a),
            entry("assistant", "u2", parent: "u1", [["type": "text", "text": "Hi"]], session: Self.a),
            entry("assistant", "branch", parent: "u1", [["type": "text", "text": "Other reply"]], session: Self.a),
            entry("user", "m1", parent: "u2", "meta", session: Self.a, extra: ["isMeta": true]),
            entry("user", "u3", parent: "m1", "Again", session: Self.a),
            entry("assistant", "u4", parent: "u3", [["type": "text", "text": "Done"]], session: Self.a),
            entry("user", "s1", parent: nil, "side", session: Self.a, extra: ["isSidechain": true]),
        ])
        let messages = getSessionMessages(Self.a, configDirectory: fixture.config.path)
        #expect(messages.map(\.uuid) == ["u1", "u2", "u3", "u4"])
        #expect(messages.map(\.type) == ["user", "assistant", "user", "assistant"])
        #expect(getSessionMessages(Self.a, limit: 2, offset: 1, configDirectory: fixture.config.path).map(\.uuid) == ["u2", "u3"])
    }

    @Test func renamesTagsForksAndDeletes() throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        let config = fixture.config.path
        try fixture.write(Self.a, [
            entry("user", "u1", parent: nil, "First", session: Self.a),
            entry("assistant", "u2", parent: "u1", [["type": "text", "text": "One"]], session: Self.a),
            entry("user", "u3", parent: "u2", "Second", session: Self.a),
            entry("assistant", "u4", parent: "u3", [["type": "text", "text": "Two"]], session: Self.a),
        ])
        try renameSession(Self.a, title: "  Renamed  ", configDirectory: config)
        try tagSession(Self.a, tag: "ke\u{200B}ep", configDirectory: config)
        var info = try #require(getSessionInfo(Self.a, configDirectory: config))
        #expect(info.customTitle == "Renamed")
        #expect(info.tag == "keep")
        try tagSession(Self.a, tag: nil, configDirectory: config)
        info = try #require(getSessionInfo(Self.a, configDirectory: config))
        #expect(info.tag == nil)
        #expect(throws: InvalidOptionsError.self) { try renameSession(Self.a, title: " ", configDirectory: config) }
        #expect(throws: SessionNotFoundError.self) { try renameSession(Self.b, title: "x", configDirectory: config) }

        let fork = try forkSession(Self.a, upToMessageId: nil, configDirectory: config)
        let forked = getSessionMessages(fork.sessionId, configDirectory: config)
        #expect(forked.count == 4)
        #expect(Set(forked.map(\.uuid)).isDisjoint(with: ["u1", "u2", "u3", "u4"]))
        #expect(forked.allSatisfy { $0.sessionId == fork.sessionId })
        #expect(getSessionInfo(fork.sessionId, configDirectory: config)?.customTitle == "Renamed (fork)")

        try FileManager.default.createDirectory(at: fixture.project.appendingPathComponent("\(Self.a)/subagents"), withIntermediateDirectories: true)
        try deleteSession(Self.a, configDirectory: config)
        #expect(getSessionInfo(Self.a, configDirectory: config) == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent(Self.a).path))
        #expect(getSessionInfo(fork.sessionId, configDirectory: config) != nil)
    }

    @Test func archivingLastsUntilTheNextPrompt() throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        let config = fixture.config.path
        func archived() -> Bool? { listSessions(configDirectory: config).first?.isArchived }
        let first = entry("user", "u1", parent: nil, "First", session: Self.a)
        try fixture.write(Self.a, [first])
        #expect(archived() == nil)
        try archiveSession(Self.a, configDirectory: config)
        #expect(archived() == true)
        let mark = try JSONValue.parse(Data(contentsOf: fixture.project.appendingPathComponent("\(Self.a)/archived.json")))
        #expect(mark["archived"] == true && mark["at"]?.string != nil)

        // Neither a tool result nor a background report is a prompt.
        let later: JSONValue = "2099-01-01T00:00:00.000Z"
        let result = entry("user", "u2", parent: "u1", [["type": "tool_result", "content": "x"]], session: Self.a, extra: ["timestamp": later])
        let report = entry("user", "u3", parent: "u2", "Done", session: Self.a, extra: ["timestamp": later, "origin": ["kind": "task-notification"]])
        try fixture.write(Self.a, [first, result, report])
        #expect(archived() == true)
        try fixture.write(Self.a, [first, entry("user", "u4", parent: "u1", "More", session: Self.a, extra: ["timestamp": later])])
        #expect(archived() == false)

        try fixture.write(Self.a, [first])
        try unarchiveSession(Self.a, configDirectory: config)
        #expect(archived() == false)
        #expect(throws: SessionNotFoundError.self) { try archiveSession(Self.b, configDirectory: config) }
    }

    @Test func forkingUpToAMessageCutsTheCopy() throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        let messageId = "33333333-3333-4333-8333-333333333333"
        try fixture.write(Self.a, [
            entry("user", "11111111-0000-4000-8000-000000000001", parent: nil, "First", session: Self.a),
            entry("assistant", messageId, parent: "11111111-0000-4000-8000-000000000001", [["type": "text", "text": "One"]], session: Self.a),
            entry("user", "11111111-0000-4000-8000-000000000003", parent: messageId, "Second", session: Self.a),
        ])
        let fork = try forkSession(Self.a, upToMessageId: messageId, title: "Branch", configDirectory: fixture.config.path)
        #expect(getSessionMessages(fork.sessionId, configDirectory: fixture.config.path).map(\.type) == ["user", "assistant"])
        #expect(getSessionInfo(fork.sessionId, configDirectory: fixture.config.path)?.summary == "Branch")
    }

    @Test func readsSubagentTranscripts() throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        try fixture.write(Self.a, [entry("user", "u1", parent: nil, "Delegate", session: Self.a)])
        let subagents = fixture.project.appendingPathComponent("\(Self.a)/subagents/workflows/run1")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        let transcript = [
            entry("user", "a1", parent: nil, "Task", session: Self.a, extra: ["isSidechain": true]),
            entry("assistant", "a2", parent: "a1", [["type": "text", "text": "Result"]], session: Self.a, extra: ["isSidechain": true]),
        ]
        try Data((transcript.map(\.jsonString).joined(separator: "\n") + "\n").utf8).write(to: subagents.appendingPathComponent("agent-abc.jsonl"))
        // As CLI 2.1.310 writes the sidecar.
        try JSONValue.object(["toolUseId": "toolu_agent", "agentType": "Explore", "description": "Survey the config", "finished": true])
            .data().write(to: subagents.appendingPathComponent("agent-abc.meta.json"))

        #expect(listSubagents(Self.a, configDirectory: fixture.config.path) == ["abc"])
        #expect(listSubagentInfos(Self.a, configDirectory: fixture.config.path) == [
            SubagentInfo(agentId: "abc", toolUseId: "toolu_agent", agentType: "Explore", description: "Survey the config", isFinished: true),
        ])
        let messages = getSubagentMessages(Self.a, agentId: "abc", configDirectory: fixture.config.path)
        #expect(messages.map(\.uuid) == ["a1", "a2"])
        #expect(messages.allSatisfy { $0.parentToolUseId == "toolu_agent" })
    }

    @Test func unicodeSanitizingStripsInvisibleCharacters() {
        #expect(sanitizeUnicode("a\u{200B}b\u{202E}c\u{FEFF}") == "abc")
        #expect(sanitizeUnicode("ｆｕｌｌ") == "full")
    }
}
