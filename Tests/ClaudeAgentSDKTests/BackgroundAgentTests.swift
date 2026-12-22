import Foundation
import Testing
@testable import ClaudeAgentSDK

/// `receiveResponse()` with `waitsForBackgroundAgents`, against a transport
/// that replays one script per prompt. The scenarios are those of the Python
/// SDK's `tests/test_receive_response_background.py`.
@Suite(.timeLimit(.minutes(1))) struct BackgroundAgentTests {
    // MARK: Frames

    static func state(_ value: String, hostOnly: Bool = true) -> Step {
        var frame: JSONValue = ["type": "system", "subtype": "session_state_changed", "state": .string(value)]
        if hostOnly { frame["sdk_host_only"] = true }
        return .frame(frame)
    }

    static let start: JSONValue = ["type": "system", "subtype": "init", "session_id": "s"]

    static func says(_ text: String, parent: String? = nil) -> JSONValue {
        ["type": "assistant", "parent_tool_use_id": JSONValue(parent),
         "message": ["model": "m", "content": [["type": "text", "text": .string(text)]]]]
    }

    static func result(_ text: String, background: Bool = false) -> JSONValue {
        var frame: JSONValue = ["type": "result", "subtype": "success", "is_error": false, "session_id": "s", "result": .string(text)]
        if background { frame["origin"] = ["kind": "task-notification"] }
        return frame
    }

    /// A result that lists the prompts it answers, by the order they were written in.
    static func result(_ text: String, answering prompts: Int..., background: Bool = false) -> Step {
        .made { uuids in
            var frame = result(text, background: background)
            frame["user_message_uuids"] = JSONValue(prompts.map { uuids[$0] })
            return frame
        }
    }

    static func doneWith(_ prompt: Int, _ how: String) -> Step {
        .made { ["type": "command_lifecycle", "command_uuid": .string($0[prompt]), "state": .string(how)] }
    }

    static let agentStarted: JSONValue = ["type": "system", "subtype": "task_started", "task_id": "t1", "task_type": "local_agent"]
    static func taskDone(_ id: String = "t1", status: String = "completed") -> JSONValue {
        ["type": "system", "subtype": "task_notification", "task_id": .string(id), "status": .string(status)]
    }

    /// A turn that starts a background agent and ends while it runs.
    static let launching: [Step] = [.frame(start), .frame(says("Launching")), .frame(agentStarted)]
    static let launch: [Step] = launching + [.frame(result("LAUNCHED"))]
    /// The turn the CLI runs of its own when the agent finishes.
    static let following: [Step] = [.frame(taskDone()), .frame(start), .frame(says("Found X"))]
    static let followUp: [Step] = following + [.frame(result("FOLLOWUP", background: true))]
    static let answer2: [Step] = [.frame(start), .frame(says("Two")), .frame(result("ANSWER_2"))]

    // MARK: Helpers

    static func connected(
        ceilingMs: Int? = nil, waits: Bool = true, _ scripts: [Step]...
    ) async throws -> (client: ClaudeSDKClient, cli: ScriptedCLI) {
        var options = ClaudeAgentOptions()
        options.waitsForBackgroundAgents = waits
        if let ceilingMs { options.env = ["CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS": String(ceilingMs)] }
        let cli = ScriptedCLI(scripts)
        let client = ClaudeSDKClient(options: options, transport: cli)
        try await client.connect()
        return (client, cli)
    }

    static func describe(_ message: Message) -> String {
        switch message {
        case let .result(result): "result:\(result.result ?? "")"
        case let .assistant(reply): "assistant:\(reply.text)"
        case let .system(system): system.sessionState.map { "state:\($0)" } ?? system.subtype
        default: message.type
        }
    }

    func read(_ client: ClaudeSDKClient) async throws -> [String] {
        try await collect(client.receiveResponse()).map(Self.describe)
    }

    func results(_ client: ClaudeSDKClient) async throws -> [String] {
        try await read(client).filter { $0.hasPrefix("result:") }
    }

    /// Reads as a caller that stops at the first result.
    func readToFirstResult(_ client: ClaudeSDKClient) async throws -> [String] {
        var seen: [String] = []
        for try await message in try client.receiveResponse() {
            seen.append(Self.describe(message))
            if message.resultMessage != nil { break }
        }
        return seen
    }

    // MARK: Where a response ends

    @Test func readsThroughTheBackgroundTurnUntilIdle() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running")] + Self.launch + Self.followUp + [Self.state("idle")],
            [Self.state("running")] + Self.answer2 + [Self.state("idle")])
        try await client.query("start an agent")
        #expect(try await read(client) == [
            "init", "assistant:Launching", "task_started", "result:LAUNCHED",
            "task_notification", "init", "assistant:Found X", "result:FOLLOWUP",
        ])
        try await client.query("prompt 2")
        #expect(try await read(client) == ["init", "assistant:Two", "result:ANSWER_2"])
        await client.disconnect()
    }

    @Test func stopsAtTheFirstResultWithoutSessionStates() async throws {
        let (client, _) = try await Self.connected(Self.launch + Self.followUp)
        try await client.query("start an agent")
        #expect(try await read(client).last == "result:LAUNCHED")
        await client.disconnect()
    }

    @Test func offStopsAtTheFirstResultAndWritesPromptsUnchanged() async throws {
        let (client, cli) = try await Self.connected(
            waits: false, [Self.state("running")] + Self.launch + Self.followUp + [Self.state("idle")])
        try await client.query("start an agent")
        #expect(try await read(client) == ["init", "assistant:Launching", "task_started", "result:LAUNCHED"])
        #expect(try await read(client).last == "result:FOLLOWUP")
        #expect(cli.prompts.first?["uuid"] == nil)
        await client.disconnect()
    }

    @Test func anIdleJustBeforeTheOwedResultDoesNotEndTheResponse() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running")] + Self.launch + [.frame(Self.taskDone()), .frame(Self.start), Self.state("idle"),
                .frame(Self.taskDone("shell-1")), .frame(Self.says("Found X")), .frame(Self.result("FOLLOWUP", background: true))])
        try await client.query("start an agent")
        #expect(try await read(client).suffix(4) == ["init", "task_notification", "assistant:Found X", "result:FOLLOWUP"])
        await client.disconnect()
    }

    @Test func returnsAtTheResultWhenAlreadyIdle() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running"), .frame(Self.start), Self.state("idle"), .frame(Self.result("DONE")), .pause(2000), .frame(Self.start)])
        try await client.query("hi")
        let began = ContinuousClock.now
        #expect(try await read(client) == ["init", "result:DONE"])
        #expect(ContinuousClock.now - began < .seconds(1))
        await client.disconnect()
    }

    @Test func aSubagentsMessageDoesNotOpenATurn() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running")] + Self.launch + [.frame(Self.says("progress", parent: "toolu_1")), Self.state("idle")] + Self.answer2)
        try await client.query("start an agent")
        #expect(try await read(client).suffix(2) == ["result:LAUNCHED", "assistant:progress"])
        await client.disconnect()
    }

    @Test func sessionStatesTheCallerAskedForAreShown() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running", hostOnly: false), .frame(Self.start), .frame(Self.result("ONE")), Self.state("idle", hostOnly: false)])
        try await client.query("hi")
        #expect(try await read(client) == ["state:running", "init", "result:ONE", "state:idle"])
        await client.disconnect()
    }

    // MARK: Matching results to prompts

    @Test func backToBackPromptsEachGetTheirOwnResponse() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running"), .frame(Self.start), .frame(Self.result("A"))],
            [.frame(Self.start), .frame(Self.result("B")), Self.state("idle")])
        try await client.query("a")
        try await client.query("b")
        #expect(try await read(client) == ["init", "result:A"])
        #expect(try await read(client) == ["init", "result:B"])
        await client.disconnect()
    }

    @Test func aPromptSentFromTheLoopEndsTheWait() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running")] + Self.launch, Self.followUp + Self.answer2 + [Self.state("idle")])
        try await client.query("start an agent")
        var first: [String] = []
        for try await message in try client.receiveResponse() {
            first.append(Self.describe(message))
            if message.resultMessage != nil { try await client.query("prompt 2") }
        }
        #expect(first.last == "result:LAUNCHED")
        #expect(try await results(client) == ["result:FOLLOWUP", "result:ANSWER_2"])
        await client.disconnect()
    }

    @Test func aPromptSentFromAnotherTaskWakesTheWait() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running")] + Self.launch, [.pause(2000)] + Self.answer2 + [Self.state("idle")])
        try await client.query("start an agent")
        let reading = Task { try await results(client) }
        try await Task.sleep(for: .milliseconds(200))
        let sent = ContinuousClock.now
        try await client.query("prompt 2")
        #expect(try await reading.value == ["result:LAUNCHED"])
        #expect(ContinuousClock.now - sent < .seconds(1))
        #expect(try await results(client) == ["result:ANSWER_2"])
        await client.disconnect()
    }

    @Test func anIdleLeftFromABackgroundTurnDoesNotEndTheNextResponse() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running")] + Self.launching + [Self.result("LAUNCHED", answering: 0)] + Self.followUp + [Self.state("idle")],
            [Self.state("running"), .frame(Self.start), Self.result("ANSWER_2", answering: 1), Self.state("idle")])
        try await client.query("start an agent")
        #expect(try await readToFirstResult(client).last == "result:LAUNCHED")
        try await Task.sleep(for: .milliseconds(50))
        try await client.query("prompt 2")
        #expect(try await results(client) == ["result:FOLLOWUP", "result:ANSWER_2"])
        await client.disconnect()
    }

    @Test func aMergedBatchAnswersEveryPromptItLists() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running"), .frame(Self.start)],
            [Self.result("A+B", answering: 0, 1), Self.state("idle")],
            [Self.state("running")] + Self.launching + [Self.result("LAUNCHED", answering: 2)] + Self.followUp + [Self.state("idle")])
        try await client.query("a")
        try await client.query("b")
        #expect(try await read(client) == ["init", "result:A+B"])
        try await client.query("start an agent")
        #expect(try await results(client) == ["result:LAUNCHED", "result:FOLLOWUP"])
        await client.disconnect()
    }

    @Test func aResultNamingOtherPromptsDoesNotAnswerOurs() async throws {
        var other = Self.result("NOT_OURS")
        other["user_message_uuids"] = ["someone-else"]
        let (client, _) = try await Self.connected(
            [Self.state("running"), .frame(Self.start), .frame(other), .frame(Self.start), Self.result("OURS", answering: 0), Self.state("idle")])
        try await client.query("hi")
        #expect(try await results(client) == ["result:NOT_OURS", "result:OURS"])
        await client.disconnect()
    }

    /// No result ever names a prompt that a UserPromptSubmit hook blocked.
    @Test func aBlockedPromptDoesNotCutTheWaitShort() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running"), .frame(Self.start)],
            [Self.doneWith(1, "completed"), .frame(Self.agentStarted), Self.result("LAUNCHED", answering: 0), Self.doneWith(0, "completed")]
                + Self.followUp + [Self.state("idle")])
        try await client.query("start an agent")
        try await client.query("blocked")
        #expect(try await results(client) == ["result:LAUNCHED", "result:FOLLOWUP"])
        await client.disconnect()
    }

    @Test func promptsGetAUuidAndACallersIsKept() async throws {
        let (client, cli) = try await Self.connected([], [])
        try await client.query("hi")
        try await client.query(UserInputMessage("x", uuid: "mine"))
        #expect(cli.prompts.first?["uuid"]?.string.map(SessionFiles.isUUID) == true)
        #expect(cli.prompts.last?["uuid"] == "mine")
        await client.disconnect()
    }

    @Test func anInterruptBetweenTurnsEndsTheNextReadAtIdle() async throws {
        let (client, cli) = try await Self.connected(
            [Self.state("running")] + Self.launching + [Self.result("LAUNCHED", answering: 0)],
            [Self.state("running"), .frame(Self.start), Self.result("ANSWER_2", answering: 1)])
        try await client.query("start an agent")
        #expect(try await readToFirstResult(client).last == "result:LAUNCHED")
        try await client.interrupt()
        cli.play([.frame(Self.taskDone(status: "stopped")), Self.state("idle")])
        #expect(try await read(client) == ["task_notification"])
        try await client.query("prompt 2")
        #expect(try await readToFirstResult(client).last == "result:ANSWER_2")
        await client.disconnect()
    }

    // MARK: The ceiling

    @Test func theCeilingEndsAWaitForAnIdleThatNeverComes() async throws {
        let (client, _) = try await Self.connected(ceilingMs: 100, [Self.state("running"), .frame(Self.start), .frame(Self.result("ONE"))])
        try await client.query("one")
        let began = ContinuousClock.now
        #expect(try await read(client).last == "result:ONE")
        #expect(ContinuousClock.now - began >= .milliseconds(90))
        await client.disconnect()
    }

    @Test func aRunningAgentOutlastsTheCeiling() async throws {
        let (client, _) = try await Self.connected(
            ceilingMs: 50, [Self.state("running")] + Self.launch + [.pause(300)] + Self.followUp + [Self.state("idle")])
        try await client.query("start an agent")
        #expect(try await results(client) == ["result:LAUNCHED", "result:FOLLOWUP"])
        await client.disconnect()
    }

    @Test func theCeilingStartsOverWhenTheAgentFinishes() async throws {
        let (client, _) = try await Self.connected(
            ceilingMs: 200, [Self.state("running")] + Self.launch + [.pause(300), .frame(Self.taskDone())])
        try await client.query("start an agent")
        let began = ContinuousClock.now
        #expect(try await read(client).last == "task_notification")
        #expect(ContinuousClock.now - began >= .milliseconds(450))
        await client.disconnect()
    }

    @Test func theCeilingCountsNeitherTurnsNorPermissionRequests() async throws {
        let (client, _) = try await Self.connected(ceilingMs: 200, [
            Self.state("running"), .frame(Self.start), .frame(Self.result("ONE")), .frame(Self.start), .pause(500),
            .frame(Self.result("TWO", background: true)), Self.state("requires_action"), .pause(500), Self.state("running"),
            .frame(Self.start), .frame(Self.result("THREE", background: true)), Self.state("idle"),
        ])
        try await client.query("hi")
        #expect(try await results(client) == ["result:ONE", "result:TWO", "result:THREE"])
        await client.disconnect()
    }

    // MARK: Ends of the session

    @Test func disconnectingEndsTheWait() async throws {
        let (client, _) = try await Self.connected([Self.state("running")] + Self.launch)
        try await client.query("start an agent")
        let reading = Task { try await results(client) }
        try await Task.sleep(for: .milliseconds(100))
        await client.disconnect()
        #expect(try await reading.value == ["result:LAUNCHED"])
    }

    @Test func aFailureDuringTheWaitIsThrown() async throws {
        let (client, _) = try await Self.connected(
            [Self.state("running")] + Self.launch + [.fail(CLIConnectionError("crashed"))])
        try await client.query("start an agent")
        await #expect(throws: CLIConnectionError.self) { _ = try await read(client) }
        await client.disconnect()
    }
}

/// One step of a ``ScriptedCLI`` script.
enum Step: Sendable {
    case frame(JSONValue)
    /// A frame made from the uuids of the prompts written so far.
    case made(@Sendable ([String]) -> JSONValue)
    /// Milliseconds of silence.
    case pause(Int)
    case fail(Error)
}

/// A transport that answers every control request with an empty success and
/// plays the next script each time a prompt is written.
final class ScriptedCLI: Transport {
    private struct State {
        var scripts: [[Step]]
        var prompts: [JSONValue] = []
    }

    private let state: Locked<State>
    private let steps: AsyncStream<Step>
    private let continuation: AsyncStream<Step>.Continuation

    init(_ scripts: [[Step]]) {
        state = Locked(State(scripts: scripts))
        (steps, continuation) = AsyncStream.makeStream(of: Step.self)
    }

    /// The user messages written.
    var prompts: [JSONValue] { state.withLock { $0.prompts } }

    func play(_ script: [Step]) { for step in script { continuation.yield(step) } }

    func connect() async throws {}
    func endInput() async {}
    func close() async { continuation.finish() }

    func write(_ line: String) async throws {
        let frame = try JSONValue.parse(line)
        if frame["type"] == "control_request" {
            play([.frame(["type": "control_response", "response": [
                "subtype": "success", "request_id": frame["request_id"] ?? .null, "response": [:],
            ]])])
        } else if frame["type"] == "user" {
            play(state.withLock { state in
                state.prompts.append(frame)
                return state.scripts.isEmpty ? [] : state.scripts.removeFirst()
            })
        }
    }

    func readMessages() -> AsyncThrowingStream<JSONValue, Error> {
        let (frames, output) = AsyncThrowingStream.makeStream(of: JSONValue.self)
        Task {
            for await step in steps {
                switch step {
                case let .frame(frame): output.yield(frame)
                case let .made(make): output.yield(make(prompts.map { $0["uuid"]?.string ?? "" }))
                case let .pause(milliseconds): try? await Task.sleep(for: .milliseconds(milliseconds))
                case let .fail(error):
                    output.finish(throwing: error)
                    return
                }
            }
            output.finish()
        }
        return frames
    }
}
