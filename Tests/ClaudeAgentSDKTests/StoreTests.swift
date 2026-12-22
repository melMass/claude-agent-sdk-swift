import Foundation
import Testing
@testable import ClaudeAgentSDK

private let sessionA = "11111111-1111-4111-8111-111111111111"
private let sessionB = "22222222-2222-4222-8222-222222222222"
private let directory = "/Users/someone/app"
private let projectKey = "-Users-someone-app"

private func line(_ type: String, _ uuid: String, parent: String?, _ content: JSONValue, extra: [String: JSONValue] = [:]) -> JSONValue {
    .object([
        "type": .string(type), "uuid": .string(uuid), "parentUuid": JSONValue(parent), "sessionId": .string(sessionA),
        "timestamp": "2026-10-01T10:00:00.000Z", "cwd": .string(directory), "message": ["role": .string(type), "content": content],
    ].merging(extra) { $1 })
}

private let conversation: [JSONValue] = [
    line("user", "u1", parent: nil, "First question"),
    line("assistant", "u2", parent: "u1", [["type": "text", "text": "One"]]),
    line("user", "u3", parent: "u2", "Second question"),
    ["type": "ai-title", "aiTitle": "Generated"],
]

private func key(_ sessionId: String = sessionA, _ subpath: String? = nil) -> SessionKey {
    SessionKey(projectKey: projectKey, sessionId: sessionId, subpath: subpath)
}

/// Only appends and loads.
private actor MinimalStore: SessionStore {
    let inner = InMemorySessionStore()
    func append(_ entries: [JSONValue], to key: SessionKey) async throws { await inner.append(entries, to: key) }
    func load(_ key: SessionKey) async throws -> [JSONValue]? { await inner.load(key) }
}

/// Fails, or hangs, its first appends, and counts them.
private actor UnreliableStore: SessionStore {
    let inner = InMemorySessionStore()
    var failures: Int
    let hangs: Bool
    private(set) var attempts = 0
    init(failures: Int, hangs: Bool = false) {
        self.failures = failures
        self.hangs = hangs
    }
    func append(_ entries: [JSONValue], to key: SessionKey) async throws {
        attempts += 1
        if failures > 0 {
            failures -= 1
            if hangs { try await Task.sleep(for: .seconds(30)) }
            throw CLIConnectionError("storage is down")
        }
        await inner.append(entries, to: key)
    }
    func load(_ key: SessionKey) async throws -> [JSONValue]? { await inner.load(key) }
}

@Suite struct SessionStoreConformanceTests {
    @Test func theStoresOfThisPackageConform() async throws {
        #expect(try await checkSessionStoreConformance { InMemorySessionStore() } == [])
        #expect(try await checkSessionStoreConformance { MinimalStore() } == [])
    }

    /// Ignores subpaths, lists in seconds and deletes nothing.
    private actor BrokenStore: SessionStoreListing, SessionStoreDeletion {
        let inner = InMemorySessionStore()
        func append(_ entries: [JSONValue], to key: SessionKey) async throws {
            await inner.append(entries, to: SessionKey(projectKey: key.projectKey, sessionId: key.sessionId))
        }
        func load(_ key: SessionKey) async throws -> [JSONValue]? {
            await inner.load(SessionKey(projectKey: key.projectKey, sessionId: key.sessionId))
        }
        func listSessions(projectKey: String) async throws -> [SessionStoreListEntry] {
            await inner.listSessions(projectKey: projectKey).map { SessionStoreListEntry(sessionId: $0.sessionId, mtime: $0.mtime / 1000) }
        }
        func delete(_ key: SessionKey) async throws {}
    }

    @Test func faultsAreReported() async throws {
        let failures = try await checkSessionStoreConformance { BrokenStore() }
        #expect(failures.contains("a subpath has a transcript of its own"))
        #expect(failures.contains("listSessions gives mtime in milliseconds since 1970"))
        #expect(failures.contains("deleting a session deletes its subpaths"))
        let skipped = try await checkSessionStoreConformance(skipping: [.listing, .deletion]) { BrokenStore() }
        #expect(!skipped.contains { $0.contains("listSessions") || $0.contains("delet") })
    }
}

@Suite struct TranscriptMirrorTests {
    private final class Errors: Sendable {
        let all = Locked<[MirrorError]>([])
    }

    private func mirror(_ store: SessionStore, _ errors: Errors = Errors(), eager: Bool = false, timeout: Duration = .seconds(5)) -> TranscriptMirror {
        TranscriptMirror(
            store: store, projectsDirectory: "/c/projects", flushMode: eager ? .eager : .batched,
            retryDelays: [.milliseconds(5), .milliseconds(5)], sendTimeout: timeout,
            onError: { error in errors.all.withLock { $0.append(error) } })
    }

    private func frame(_ path: String, _ numbers: Int...) -> JSONValue {
        ["type": "transcript_mirror", "filePath": .string("/c/projects/\(path)"), "entries": .array(numbers.map { ["type": "x", "n": .int($0)] })]
    }

    @Test func transcriptPathsBecomeKeys() {
        func key(_ path: String) -> SessionKey? { TranscriptMirror.key(forTranscript: path, projectsDirectory: "/c/projects") }
        #expect(key("/c/projects/p/s.jsonl") == SessionKey(projectKey: "p", sessionId: "s"))
        #expect(key("/c/projects/p/s/subagents/workflows/r/agent-1.jsonl")
            == SessionKey(projectKey: "p", sessionId: "s", subpath: "subagents/workflows/r/agent-1"))
        for path in ["/elsewhere/p/s.jsonl", "/c/projects/s.jsonl", "/c/projects/p/s.txt", "/c/projects/p/../../x/s.jsonl", "/c/projectsx/p/s.jsonl"] {
            #expect(key(path) == nil)
        }
    }

    @Test func framesWaitForAFlushAndKeepTheirOrder() async throws {
        let store = UnreliableStore(failures: 0)
        let mirror = mirror(store)
        await mirror.enqueue(frame("p/s.jsonl", 1, 2))
        await mirror.enqueue(frame("p/s/subagents/agent-1.jsonl", 9))
        await mirror.enqueue(frame("p/s.jsonl", 3))
        #expect(await store.attempts == 0)
        await mirror.flush()
        // One append per file.
        #expect(await store.attempts == 2)
        let entries = await store.inner.load(SessionKey(projectKey: "p", sessionId: "s"))
        #expect(entries?.map { $0["n"]?.int } == [1, 2, 3])
    }

    @Test func manyEntriesAndEagerModeWriteWithoutAFlush() async throws {
        for eager in [false, true] {
            let store = UnreliableStore(failures: 0)
            let mirror = mirror(store, eager: eager)
            for number in 0..<(eager ? 1 : 501) { await mirror.enqueue(frame("p/s.jsonl", number)) }
            let deadline = ContinuousClock.now + .seconds(5)
            while await store.attempts == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await store.attempts == 1)
        }
    }

    @Test func aFailedAppendIsRetriedThenReported() async throws {
        let recovering = UnreliableStore(failures: 2)
        let errors = Errors()
        var mirror = mirror(recovering, errors)
        await mirror.enqueue(frame("p/s.jsonl", 1))
        await mirror.flush()
        #expect(await recovering.attempts == 3)
        #expect(await recovering.inner.load(SessionKey(projectKey: "p", sessionId: "s"))?.count == 1)
        #expect(errors.all.withLock { $0 }.isEmpty)

        let down = UnreliableStore(failures: 3)
        mirror = self.mirror(down, errors)
        await mirror.enqueue(frame("p/s.jsonl", 1))
        await mirror.flush()
        #expect(errors.all.withLock { $0 } == [MirrorError(key: SessionKey(projectKey: "p", sessionId: "s"), error: "storage is down")])
        // The next batch goes on without the lost one.
        await mirror.enqueue(frame("p/s.jsonl", 2))
        await mirror.flush()
        #expect(await down.inner.load(SessionKey(projectKey: "p", sessionId: "s"))?.map { $0["n"]?.int } == [2])
    }

    /// The write may still land, so it is not sent again.
    @Test func anAppendThatTimesOutIsNotRetried() async throws {
        let store = UnreliableStore(failures: 1, hangs: true)
        let errors = Errors()
        let mirror = mirror(store, errors, timeout: .milliseconds(50))
        await mirror.enqueue(frame("p/s.jsonl", 1))
        await mirror.flush()
        #expect(await store.attempts == 1)
        #expect(errors.all.withLock { $0.map(\.error) } == ["timed out"])
    }
}

@Suite struct StoredSessionTests {
    /// The same transcript reads the same from disk, from a summary and from a full load.
    @Test func listingAgreesWithTheLocalTranscript() async throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        let entries = conversation + [["type": "tag", "tag": "work", "sessionId": .string(sessionA)]]
        try fixture.write(sessionA, entries)
        let summarizing = InMemorySessionStore()
        let minimal = MinimalStore()
        await summarizing.append(entries, to: key())
        try await minimal.append(entries, to: key())

        func fields(_ info: SDKSessionInfo?) -> [String?] {
            [info?.summary, info?.customTitle, info?.firstPrompt, info?.cwd, info?.tag, info?.createdAt.map { "\($0.timeIntervalSince1970)" }]
        }
        let local = fields(getSessionInfo(sessionA, configDirectory: fixture.config.path))
        #expect(local == ["Generated", "Generated", "First question", directory, "work", "1790848800.0"])
        #expect(fields(try await listSessions(in: summarizing, directory: directory).first) == local)
        #expect(fields(try await getSessionInfo(sessionA, in: minimal, directory: directory)) == local)
        await #expect(throws: InvalidOptionsError.self) { _ = try await listSessions(in: minimal, directory: directory) }
    }

    /// Lists sessions, with summaries that can be missing or stale, and counts loads.
    private actor PartialStore: SessionStoreListing, SessionStoreSummaries {
        let inner = InMemorySessionStore()
        var hidden: Set<String> = []
        var stale: Set<String> = []
        private(set) var loads = 0
        func set(hidden: Set<String>, stale: Set<String>) {
            self.hidden = hidden
            self.stale = stale
        }
        func append(_ entries: [JSONValue], to key: SessionKey) async throws { await inner.append(entries, to: key) }
        func load(_ key: SessionKey) async throws -> [JSONValue]? {
            loads += 1
            return await inner.load(key)
        }
        func listSessions(projectKey: String) async throws -> [SessionStoreListEntry] { await inner.listSessions(projectKey: projectKey) }
        func listSessionSummaries(projectKey: String) async throws -> [SessionSummaryEntry] {
            await inner.listSessionSummaries(projectKey: projectKey).filter { !hidden.contains($0.sessionId) }.map {
                var summary = $0
                if stale.contains($0.sessionId) {
                    summary.mtime -= 1
                    summary.data = ["custom_title": "outdated"]
                }
                return summary
            }
        }
    }

    @Test func onlySessionsWithoutAFreshSummaryAreLoaded() async throws {
        let store = PartialStore()
        let ids = (0..<4).map { "0000000\($0)-0000-4000-8000-000000000000" }
        for id in ids { try await store.append([line("user", "u", parent: nil, .string("prompt \(id.prefix(8))"))], to: key(id)) }
        #expect(try await listSessions(in: store, directory: directory).map(\.sessionId) == ids.reversed())
        #expect(await store.loads == 0)

        await store.set(hidden: [ids[3], ids[0]], stale: [ids[2]])
        let page = try await listSessions(in: store, directory: directory, limit: 2)
        #expect(page.map(\.summary) == ["prompt 00000003", "prompt 00000002"])
        // Not the missing one of the next page.
        #expect(await store.loads == 2)
    }

    @Test func readsRenamesTagsForksAndDeletes() async throws {
        let store = InMemorySessionStore()
        await store.append(conversation, to: key())
        #expect(try await getSessionMessages(sessionA, in: store, directory: directory).map(\.uuid) == ["u1", "u2", "u3"])
        #expect(try await getSessionMessages(sessionB, in: store, directory: directory).isEmpty)

        try await renameSession(sessionA, title: " Mine ", in: store, directory: directory)
        try await tagSession(sessionA, tag: "keep", in: store, directory: directory)
        var info = try #require(try await getSessionInfo(sessionA, in: store, directory: directory))
        #expect(info.customTitle == "Mine" && info.tag == "keep")
        try await tagSession(sessionA, tag: nil, in: store, directory: directory)
        info = try #require(try await listSessions(in: store, directory: directory).first)
        #expect(info.tag == nil)
        await #expect(throws: InvalidOptionsError.self) { try await renameSession("nope", title: "x", in: store) }

        let fork = try await forkSession(sessionA, in: store, directory: directory)
        let forked = try await getSessionMessages(fork.sessionId, in: store, directory: directory)
        #expect(forked.map(\.text) == ["First question", "One", "Second question"])
        #expect(Set(forked.map(\.uuid)).isDisjoint(with: ["u1", "u2", "u3"]))
        #expect(try await getSessionInfo(fork.sessionId, in: store, directory: directory)?.customTitle == "Mine (fork)")
        await #expect(throws: SessionNotFoundError.self) { _ = try await forkSession(sessionB, in: store, directory: directory) }

        try await deleteSession(sessionA, in: store, directory: directory)
        #expect(try await listSessions(in: store, directory: directory).map(\.sessionId) == [fork.sessionId])
        try await deleteSession(sessionA, in: MinimalStore(), directory: directory)
    }

    @Test func importsASessionWithItsSubagents() async throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        try fixture.write(sessionA, conversation)
        let agents = fixture.project.appendingPathComponent("\(sessionA)/subagents/workflows/run")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let agentLines = [line("user", "a1", parent: nil, "Look"), line("assistant", "a2", parent: "a1", [["type": "text", "text": "Found"]])]
        try Data(transcriptText(agentLines).utf8).write(to: agents.appendingPathComponent("agent-x.jsonl"))
        try Data(#"{"toolUseId":"toolu_1","agentType":"Explore"}"#.utf8).write(to: agents.appendingPathComponent("agent-x.meta.json"))

        let store = InMemorySessionStore()
        try await importSession(sessionA, to: store, batchSize: 2, configDirectory: fixture.config.path)
        #expect(await store.load(key()) == conversation)
        #expect(try await listSubagents(sessionA, in: store, directory: directory) == ["x"])
        let messages = try await getSubagentMessages(sessionA, agentId: "x", in: store, directory: directory)
        #expect(messages.map(\.text) == ["Look", "Found"])
        #expect(messages.allSatisfy { $0.parentToolUseId == "toolu_1" })
        await #expect(throws: SessionNotFoundError.self) {
            try await importSession(sessionB, to: store, configDirectory: fixture.config.path)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct StoreResumeTests {
    /// A config directory with a login and settings, so that nothing of the machine's own is read.
    private func options(_ store: SessionStore, _ fixture: SessionFixture) throws -> ClaudeAgentOptions {
        let credentials = #"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r"}}"#
        try Data(credentials.utf8).write(to: fixture.config.appendingPathComponent(".credentials.json"))
        let settings = #"{"model":"haiku","enabledPlugins":{"p":true},"env":{"CLAUDE_CONFIG_DIR":"/x","A":"1"}}"#
        try Data(settings.utf8).write(to: fixture.config.appendingPathComponent("settings.json"))
        var options = ClaudeAgentOptions()
        options.sessionStore = store
        options.cwd = directory
        options.env = ["CLAUDE_CONFIG_DIR": fixture.config.path]
        return options
    }

    private func mode(_ file: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    }

    @Test func restoresASessionWithItsSubagentsAndTheLogin() async throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        let store = InMemorySessionStore()
        await store.append(conversation, to: key())
        await store.append([
            ["type": "agent_metadata", "toolUseId": "old"], line("user", "a1", parent: nil, "Look"),
            ["type": "agent_metadata", "toolUseId": "toolu_1"],
        ], to: key(sessionA, "subagents/agent-x"))
        for unsafe in ["../../evil", "/etc/evil", "subagents/../../../evil", "a\\..\\evil"] {
            await store.append([line("user", "e", parent: nil, "x")], to: key(sessionA, unsafe))
        }
        var options = try options(store, fixture)
        options.resume = sessionA
        let restored = try #require(try await options.restoreSession())
        defer { restored.remove() }
        let root = restored.configDirectory

        #expect(getSessionMessages(sessionA, configDirectory: root.path).map(\.uuid) == ["u1", "u2", "u3"])
        #expect(getSubagentMessages(sessionA, agentId: "x", configDirectory: root.path).map(\.parentToolUseId) == ["toolu_1"])
        let files = try #require(FileManager.default.subpaths(atPath: root.path))
        #expect(!files.contains { $0.contains("evil") })
        let credentials = root.appendingPathComponent(".credentials.json")
        #expect(try JSONValue.parse(Data(contentsOf: credentials)) == ["claudeAiOauth": ["accessToken": "a"]])
        #expect(try mode(credentials) == 0o600)
        #expect(try mode(root) == 0o700)
        #expect(try JSONValue.parse(Data(contentsOf: root.appendingPathComponent("settings.json"))) == ["model": "haiku", "env": ["A": "1"]])

        let resumed = options.resuming(restored)
        #expect(resumed.env["CLAUDE_CONFIG_DIR"] == root.path)
        #expect(resumed.env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] == fixture.config.path)
        restored.remove()
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func continuesTheLatestSessionThatIsNotASubagents() async throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        let store = InMemorySessionStore()
        var options = try options(store, fixture)
        options.continueConversation = true
        #expect(try await options.restoreSession() == nil)
        await store.append(conversation, to: key())
        await store.append([line("user", "s", parent: nil, "x", extra: ["isSidechain": true])], to: key(sessionB))
        await store.append(conversation, to: key("not-a-uuid"))
        let restored = try #require(try await options.restoreSession())
        defer { restored.remove() }
        #expect(restored.sessionId == sessionA)
        // A store with nothing to continue starts a new session, not a local one's.
        #expect(try !options.cliArguments().contains("--continue"))
        #expect(try options.cliArguments().contains("--session-mirror"))
    }

    @Test func aStoreThatFailsOrHangsFailsTheConnection() async throws {
        struct DeadStore: SessionStore {
            let hangs: Bool
            func append(_ entries: [JSONValue], to key: SessionKey) async throws {}
            func load(_ key: SessionKey) async throws -> [JSONValue]? {
                if hangs { try await Task.sleep(for: .seconds(30)) }
                throw CLIConnectionError("no route")
            }
        }
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        for hangs in [false, true] {
            var options = try options(DeadStore(hangs: hangs), fixture)
            options.resume = sessionA
            options.sessionStoreLoadTimeout = .milliseconds(50)
            let error = await #expect(throws: SessionStoreError.self) { try await ClaudeSDKClient(options: options).connect() }
            #expect(error?.message.hasSuffix(hangs ? "timed out" : "no route") == true)
        }
    }

    @Test func optionsAStoreCannotHonourAreRefused() {
        func refused(_ store: SessionStore, _ change: (inout ClaudeAgentOptions) -> Void) -> Bool {
            var options = ClaudeAgentOptions()
            options.sessionStore = store
            change(&options)
            do { try options.validate() } catch { return error is InvalidOptionsError }
            return false
        }
        #expect(refused(InMemorySessionStore()) { $0.enableFileCheckpointing = true })
        #expect(refused(InMemorySessionStore()) { $0.persistSession = false })
        #expect(refused(MinimalStore()) { $0.continueConversation = true })
        #expect(!refused(InMemorySessionStore()) { $0.continueConversation = true })
        #expect(!refused(MinimalStore()) { $0.resume = sessionA })
    }

    /// The turn is in the store when its result arrives; what the CLI writes
    /// on its way out follows, and failed writes show up as messages.
    @Test func mirrorsASessionAndRemovesTheRestoredCopy() async throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        let store = InMemorySessionStore()
        await store.append(conversation, to: key())
        func mirrored(_ n: Int) -> JSONValue {
            ["send": ["type": "transcript_mirror", "filePath": .string(fixture.project.appendingPathComponent("\(sessionB).jsonl").path),
                      "entries": [["type": "x", "n": .int(n)]]]]
        }
        let fake = try FakeCLI(Steps.initialize() + [
            Steps.expectUser("Hi", sessionId: "default"), mirrored(1), Steps.assistant("Hello"), mirrored(2), Steps.result(),
            ["expectEOF": true], mirrored(3),
        ])
        var options = try options(store, fixture)
        options.cliPath = fake.options.cliPath
        options.cwd = nil
        options.env.merge(fake.options.env) { $1 }
        let client = ClaudeSDKClient(options: options)
        try await client.connect(prompt: "Hi")
        let messages = try await collect(client.receiveResponse())
        #expect(messages.map(\.type) == ["assistant", "result"])
        #expect(await store.load(key(sessionB))?.count == 2)
        await client.disconnect()
        let deadline = ContinuousClock.now + .seconds(5)
        while await store.load(key(sessionB))?.count != 3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await store.load(key(sessionB))?.count == 3)
    }

    @Test func theCLIRunsInTheRestoredDirectoryWhichThenGoes() async throws {
        let fixture = try SessionFixture()
        defer { fixture.remove() }
        let store = InMemorySessionStore()
        let here = sessionProjectKey()
        await store.append(conversation, to: SessionKey(projectKey: here, sessionId: sessionA))
        let fake = try FakeCLI(Steps.initialize() + [Steps.expectUser("Hi"), Steps.result(), ["expectEOF": true]])
        var options = try options(store, fixture)
        options.cliPath = fake.options.cliPath
        options.cwd = nil
        options.env.merge(fake.options.env) { $1 }
        options.resume = sessionA
        let session = query(prompt: "Hi", options: options)
        _ = try await collect(session)
        await session.close()
        let record = try fake.recorded()
        let used = try #require(record["env"]?["CLAUDE_CONFIG_DIR"]?.string)
        #expect(used.contains("claude-resume-"))
        #expect(record["args"]?.array?.contains(.string("--resume=\(sessionA)")) == true)
        #expect(!FileManager.default.fileExists(atPath: used))
    }

    @Test func aMirrorErrorReadsBackAsOne() {
        let error = MirrorError(key: key(sessionA, "subagents/agent-1"), error: "down")
        guard case let .system(message) = Message(json: error.frame) else { return #expect(Bool(false)) }
        #expect(message.mirrorError == error)
        #expect(message.sessionId == sessionA)
    }
}
