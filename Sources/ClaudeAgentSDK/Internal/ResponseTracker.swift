import Foundation

/// What ``ClaudeAgentOptions/waitsForBackgroundAgents`` needs to know to tell
/// where a response ends: which prompts are still unanswered, and the session
/// state as of the last frame taken off the ``MessageChannel`` (the engine's
/// own view runs ahead of the reader's).
final class ResponseTracker: Sendable {
    struct State {
        /// Nil until the CLI has reported one; CLIs that predate session-state frames never do.
        var sessionState: String?
        /// The uuids of the prompts written and not yet answered, oldest
        /// first. `finished` marks one the CLI says it is done with.
        var pending: [(uuid: String, finished: Bool)] = []
        var promptsWritten = 0
        /// `promptsWritten` when the last result that answered a prompt was read.
        var writtenAtLastAnswer = 0
        /// Whether a result has listed the prompts it answered. Once one has, only those lists count.
        var resultsListPrompts = false
        var lastResultAnsweredPrompt = false
        /// Whether the turn was interrupted since the last result was read.
        var interrupted = false
        /// Whether a background agent or workflow the engine saw start is still running.
        var agentsRunning = false

        mutating func dropFinishedPrompts() { pending.removeAll(where: \.finished) }
    }

    private let state = Locked(State())
    /// How long the CLI may stay busy between turns; nil is no limit.
    let ceiling: Duration?

    init(ceilingMs: Int) {
        ceiling = ceilingMs > 0 ? .milliseconds(min(ceilingMs, Int(Int32.max))) : nil
    }

    var current: State { state.withLock { $0 } }
    var unansweredPrompts: Int { state.withLock { $0.pending.count } }

    /// Records a frame about to be written and returns what to write: a user
    /// message gets a `uuid` unless it has one.
    func track(_ frame: JSONValue) -> JSONValue {
        guard frame["type"] == "user" else { return frame }
        var frame = frame
        let uuid: String
        if let given = frame["uuid"]?.string, !given.isEmpty {
            uuid = given
        } else {
            uuid = UUID().uuidString.lowercased()
            frame["uuid"] = .string(uuid)
        }
        state.withLock {
            $0.pending.append((uuid, false))
            $0.promptsWritten += 1
        }
        return frame
    }

    func noteInterrupt() { state.withLock { $0.interrupted = true } }

    func setAgentsRunning(_ running: Bool) { state.withLock { $0.agentsRunning = running } }

    /// Accounts for a frame a reader took off the channel.
    func consumed(_ frame: JSONValue) {
        switch frame["type"]?.string {
        case "system" where frame["subtype"] == "session_state_changed":
            state.withLock { state in
                state.sessionState = frame["state"]?.string
                guard state.sessionState == "idle" else { return }
                state.dropFinishedPrompts()
                // Results that name no prompts: an idle CLI with nothing
                // written since the last answer has answered everything.
                if !state.resultsListPrompts, state.promptsWritten == state.writtenAtLastAnswer { state.pending = [] }
            }
        case "result":
            state.withLock { state in
                state.interrupted = false
                Self.account(frame, in: &state)
            }
        case "command_lifecycle":
            // No result names a prompt the CLI drops, such as one a hook
            // blocked. It goes at the next result or idle, not here: the
            // result naming a prompt taken in mid-turn comes after this frame.
            guard let uuid = frame["command_uuid"]?.string,
                  ["completed", "cancelled", "discarded"].contains(frame["state"]?.string)
            else { return }
            state.withLock { state in
                if let index = state.pending.firstIndex(where: { $0.uuid == uuid }) { state.pending[index].finished = true }
            }
        default:
            break
        }
    }

    /// Takes the prompts a result answers off the pending ones.
    private static func account(_ result: JSONValue, in state: inout State) {
        let listed = result["user_message_uuids"]?.array?.compactMap(\.string)
            ?? result["user_message_uuid"]?.string.map { [$0] }
        let answered: Bool
        if let listed {
            state.resultsListPrompts = true
            let before = state.pending.count
            state.pending.removeAll { listed.contains($0.uuid) }
            answered = state.pending.count < before
        } else if state.resultsListPrompts {
            answered = false
        } else {
            // Older CLIs name no prompts: count one per result of a turn a prompt started.
            let origin = result["origin"]?["kind"]?.string
            answered = origin == nil || origin == "human"
            if answered, !state.pending.isEmpty { state.pending.removeFirst() }
        }
        state.lastResultAnsweredPrompt = answered
        if answered { state.writtenAtLastAnswer = state.promptsWritten }
        state.dropFinishedPrompts()
    }
}

/// Reads one response with ``ClaudeAgentOptions/waitsForBackgroundAgents``:
/// past a result while the CLI is still busy, until it is idle. It ends
/// - at the first result, when the CLI reports no session state;
/// - at a result answering this response's prompt while another prompt is
///   unanswered or queued (that one belongs to the next response);
/// - at a result or an `idle` between turns, once the CLI is idle;
/// - shortly after an `idle` when the awaited turn or result does not follow;
/// - when a later prompt is sent after this response's own was answered;
/// - when the ceiling passes between turns. The clock is off during a turn,
///   while the CLI waits for an answer, and while a background agent runs.
struct ResponseReader {
    /// How long a result may trail an `idle`: some CLI versions send `idle` just before it.
    static let idleGrace: Duration = .seconds(5)

    private let channel: MessageChannel
    private let tracker: ResponseTracker
    private let clock = ContinuousClock()

    /// Whether a prompt was outstanding when reading began. If not, one still unanswered is a later response's.
    private var hadOwnPrompt: Bool?
    /// A result was read and the CLI is still busy.
    private var waiting = false
    /// A turn started after that result and has not ended.
    private var turnOpen = false
    /// The result of one of the app's prompts was read.
    private var answered = false
    /// The clock is off because a background agent is running.
    private var heldForAgent = false
    private var deadline: ContinuousClock.Instant?
    /// The frame returned last. It is settled on the next call, so that a
    /// prompt sent while the caller handled it counts.
    private var unsettled: JSONValue?
    private var done = false

    init(channel: MessageChannel, tracker: ResponseTracker) {
        self.channel = channel
        self.tracker = tracker
    }

    mutating func next() async throws -> Message? {
        if hadOwnPrompt == nil { hadOwnPrompt = tracker.unansweredPrompts > 0 }
        while !done {
            if let frame = unsettled {
                unsettled = nil
                if settle(frame) { break }
            }
            var stop: (@Sendable () -> Bool)?
            if waiting, answered || hadOwnPrompt == false {
                let tracker = tracker
                stop = { tracker.unansweredPrompts > 0 }
            }
            switch try await channel.next(until: deadline, stop: stop) {
            case let .message(message):
                unsettled = message.raw
                if !message.isHostOnly { return message }
            case .timedOut where tracker.current.agentsRunning:
                // An agent started as the clock ran out; the ceiling does not cut one off.
                deadline = nil
                heldForAgent = true
            case .timedOut, .stopped, .ended:
                done = true
            }
        }
        done = true
        return nil
    }

    /// Updates the wait after `frame`; true when the response is over.
    private mutating func settle(_ frame: JSONValue) -> Bool {
        let state = tracker.current
        let type = frame["type"]?.string
        let subtype = frame["subtype"]?.string

        if type == "system", subtype == "session_state_changed" {
            guard waiting else {
                // An interrupt between turns stops the background agents, and no result follows.
                return state.interrupted && state.sessionState == "idle" && state.pending.isEmpty
            }
            switch state.sessionState {
            case "idle":
                if !turnOpen, answered || state.pending.isEmpty { return true }
                deadline = grace
            case "requires_action":
                deadline = nil
            default:
                if !turnOpen { deadline = betweenTurns(state) }
            }
            return false
        }

        if type == "result" {
            answered = answered || state.lastResultAnsweredPrompt
            let more = !state.pending.isEmpty || (frame["queued_turn_count"]?.int ?? 0) > 0
            if state.sessionState == nil || (answered && more) || (state.sessionState == "idle" && !more) { return true }
            waiting = true
            turnOpen = false
            deadline = betweenTurns(state)
            if state.sessionState == "idle", !state.agentsRunning { deadline = grace }
            return false
        }

        guard waiting else { return false }
        let startsTurn = type == "system" ? subtype == "init"
            : (type == "assistant" || type == "stream_event") && frame["parent_tool_use_id"]?.nonNull == nil
        if startsTurn {
            turnOpen = true
            deadline = nil
        } else if !turnOpen, heldForAgent != state.agentsRunning {
            deadline = betweenTurns(state)
        }
        return false
    }

    private var grace: ContinuousClock.Instant { clock.now + min(tracker.ceiling ?? Self.idleGrace, Self.idleGrace) }

    private mutating func betweenTurns(_ state: ResponseTracker.State) -> ContinuousClock.Instant? {
        heldForAgent = state.agentsRunning
        if heldForAgent || state.sessionState == "requires_action" { return nil }
        return tracker.ceiling.map { clock.now + $0 }
    }
}

extension Message {
    /// A session-state frame the CLI sent only because this SDK asked for it; it is not shown to callers.
    var isHostOnly: Bool {
        guard case let .system(message) = self else { return false }
        return message.subtype == "session_state_changed" && message.data["sdk_host_only"]?.bool == true
    }
}
