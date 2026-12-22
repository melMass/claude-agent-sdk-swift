import Foundation

/// The queue between the frame reader and the code reading messages. Unlike
/// an `AsyncStream`, it can be read by one iterator after another (each
/// `receiveMessages()` / `receiveResponse()` call picks up where the last
/// stopped), as the Python SDK's shared message stream can.
final class MessageChannel: @unchecked Sendable {
    /// What a read with a deadline or a stop condition came back with.
    enum Received {
        case message(Message)
        case ended
        case timedOut
        case stopped
    }

    /// What resumes a waiting reader; `wake` makes it look again.
    private enum Signal {
        case message(Message)
        case ended
        case wake
    }

    private typealias Waiter = CheckedContinuation<Signal, Error>

    private struct State {
        var buffer: [Message] = []
        var ended = false
        var failure: Error?
        var waiter: (id: UInt64, continuation: Waiter)?
        var nextWaiter: UInt64 = 0
        /// Counts ``wake()`` calls, so a reader about to wait notices one it missed.
        var wakes: UInt64 = 0

        mutating func takeWaiter() -> Waiter? {
            defer { waiter = nil }
            return waiter?.continuation
        }
    }

    private let state = Locked(State())
    /// Told of every message read, when responses wait for background agents.
    let tracker: ResponseTracker?

    init(tracker: ResponseTracker? = nil) { self.tracker = tracker }

    func push(_ message: Message) {
        let waiter = state.withLock { state -> Waiter? in
            guard !state.ended else { return nil }
            if let waiter = state.takeWaiter() { return waiter }
            state.buffer.append(message)
            return nil
        }
        waiter?.resume(returning: .message(message))
    }

    /// Ends the channel; readers get the buffered messages, then `error` (or the end).
    func finish(throwing error: Error? = nil) {
        let waiter = state.withLock { state -> Waiter? in
            guard !state.ended else { return nil }
            state.ended = true
            state.failure = error
            return state.takeWaiter()
        }
        if let error { waiter?.resume(throwing: error) } else { waiter?.resume(returning: .ended) }
    }

    /// Makes a waiting reader check its stop condition again.
    func wake() {
        let waiter = state.withLock { state -> Waiter? in
            state.wakes += 1
            return state.takeWaiter()
        }
        waiter?.resume(returning: .wake)
    }

    var isFinished: Bool { state.withLock { $0.ended && $0.buffer.isEmpty } }

    /// The next message, or nil at the end. The error that ended the channel
    /// is thrown once, to the first reader that reaches it.
    func next() async throws -> Message? {
        if case let .message(message) = try await next(until: nil, stop: nil) { return message }
        return nil
    }

    /// The next message, unless `stop` is true first or nothing is buffered
    /// when `deadline` passes. No message is lost to either: they only end the wait.
    func next(until deadline: ContinuousClock.Instant?, stop: (@Sendable () -> Bool)?) async throws -> Received {
        while true {
            let wakes = state.withLock { $0.wakes }
            if let stop, stop() { return .stopped }
            switch try await receive(until: deadline, wakes: wakes) {
            case let .message(message):
                tracker?.consumed(message.raw)
                return .message(message)
            case .ended:
                return .ended
            case .wake:
                if let deadline, ContinuousClock.now >= deadline, state.withLock({ $0.buffer.isEmpty && !$0.ended }) { return .timedOut }
            }
        }
    }

    private func receive(until deadline: ContinuousClock.Instant?, wakes: UInt64) async throws -> Signal {
        let id = state.withLock { state -> UInt64 in
            state.nextWaiter += 1
            return state.nextWaiter
        }
        let timer = deadline.map { deadline in
            Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                if !Task.isCancelled { self?.release(id, .success(.wake)) }
            }
        }
        defer { timer?.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: Waiter) in
                let outcome = state.withLock { state -> Result<Signal, Error>? in
                    if !state.buffer.isEmpty { return .success(.message(state.buffer.removeFirst())) }
                    if state.ended {
                        defer { state.failure = nil }
                        return state.failure.map { .failure($0) } ?? .success(.ended)
                    }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if state.waiter != nil { return .failure(CLIConnectionError("Messages are already being read by another task")) }
                    if state.wakes != wakes { return .success(.wake) }
                    if let deadline, ContinuousClock.now >= deadline { return .success(.wake) }
                    state.waiter = (id, continuation)
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            release(id, .failure(CancellationError()))
        }
    }

    /// Resumes the reader waiting as `id`, if it still is.
    private func release(_ id: UInt64, _ result: Result<Signal, Error>) {
        let waiter = state.withLock { state -> Waiter? in
            guard state.waiter?.id == id else { return nil }
            return state.takeWaiter()
        }
        waiter?.resume(with: result)
    }
}

/// Messages from a session, read in order. Iterating again continues where
/// the previous iteration stopped.
public struct MessageStream: AsyncSequence, Sendable {
    public typealias Element = Message

    enum End {
        /// At the end of the session.
        case session
        /// After the first ``ResultMessage``.
        case result
        /// Once the CLI is idle (see ``ResponseReader``).
        case idle(ResponseTracker)
    }

    let channel: MessageChannel
    let end: End

    public struct AsyncIterator: AsyncIteratorProtocol {
        let channel: MessageChannel
        let stopsAtResult: Bool
        var reader: ResponseReader?
        var done = false

        public mutating func next() async throws -> Message? {
            if reader != nil { return try await reader?.next() }
            while !done, let message = try await channel.next() {
                if message.isHostOnly { continue }
                if stopsAtResult, case .result = message { done = true }
                return message
            }
            return nil
        }
    }

    public func makeAsyncIterator() -> AsyncIterator {
        switch end {
        case .session: AsyncIterator(channel: channel, stopsAtResult: false)
        case .result: AsyncIterator(channel: channel, stopsAtResult: true)
        case let .idle(tracker):
            AsyncIterator(channel: channel, stopsAtResult: false, reader: ResponseReader(channel: channel, tracker: tracker))
        }
    }
}
