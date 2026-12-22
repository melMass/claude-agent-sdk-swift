import Foundation

/// Runs `operation`, giving up after `limit` with a ``DeadlineError``. An
/// operation that ignores its cancellation is left running, not waited for.
func withDeadline<T: Sendable>(_ limit: Duration, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let outcome = Promise<T>()
    let work = Task {
        do { outcome.succeed(try await operation()) } catch { outcome.fail(error) }
    }
    let timer = Task {
        try await Task.sleep(for: limit)
        outcome.fail(DeadlineError())
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    return try await outcome.value
}

struct DeadlineError: Error, CustomStringConvertible {
    let description = "timed out"
}

/// Carries the CLI's `transcript_mirror` frames to a ``SessionStore``.
///
/// Frames gather until the engine flushes at a turn's result, or until there
/// are too many. Writes happen one batch at a time, in order. A failing store
/// never disturbs the session: the local transcript has everything.
actor TranscriptMirror {
    static let maxPendingEntries = 500
    static let maxPendingBytes = 1 << 20

    private let store: SessionStore
    private let projectsDirectory: String
    private let eager: Bool
    private let retryDelays: [Duration]
    private let sendTimeout: Duration
    private let onError: @Sendable (MirrorError) -> Void

    private var pending: [(path: String, entries: [JSONValue])] = []
    private var pendingEntries = 0
    private var pendingBytes = 0
    /// The last batch handed over; each waits for the one before.
    private var writing: Task<Void, Never>?

    init(
        store: SessionStore, projectsDirectory: String, flushMode: SessionStoreFlushMode,
        retryDelays: [Duration] = [.milliseconds(200), .milliseconds(800)], sendTimeout: Duration = .seconds(60),
        onError: @escaping @Sendable (MirrorError) -> Void
    ) {
        self.store = store
        self.projectsDirectory = projectsDirectory
        eager = flushMode == .eager
        self.retryDelays = retryDelays
        self.sendTimeout = sendTimeout
        self.onError = onError
    }

    func enqueue(_ frame: JSONValue) {
        guard let path = frame["filePath"]?.string, let entries = frame["entries"]?.array, !entries.isEmpty else { return }
        pending.append((path, entries))
        pendingEntries += entries.count
        if !eager { pendingBytes += frame.jsonString.utf8.count }
        if eager || pendingEntries > Self.maxPendingEntries || pendingBytes > Self.maxPendingBytes { handOver() }
    }

    /// Returns once everything enqueued so far has been written or given up on.
    func flush() async {
        handOver()
        await writing?.value
    }

    private func handOver() {
        guard !pending.isEmpty else { return }
        // One append per file, in the order the files first appeared.
        var order: [String] = []
        var byPath: [String: [JSONValue]] = [:]
        for (path, entries) in pending {
            if byPath[path] == nil { order.append(path) }
            byPath[path, default: []] += entries
        }
        let batch = order.map { (path: $0, entries: byPath[$0] ?? []) }
        pending = []
        pendingEntries = 0
        pendingBytes = 0
        let previous = writing
        writing = Task {
            await previous?.value
            for (path, entries) in batch { await write(entries, path: path) }
        }
    }

    private func write(_ entries: [JSONValue], path: String) async {
        guard let key = Self.key(forTranscript: path, projectsDirectory: projectsDirectory) else {
            logWarning("""
                Transcript entries were not mirrored: \(path) is not under \(projectsDirectory). The CLI's \
                CLAUDE_CONFIG_DIR probably differs from this process's.
                """)
            return
        }
        var failure: Error?
        for delay in [Duration.zero] + retryDelays {
            if delay > .zero { try? await Task.sleep(for: delay) }
            do {
                let store = store
                try await withDeadline(sendTimeout) { try await store.append(entries, to: key) }
                return
            } catch {
                failure = error
                // The write may still land: sending it again could race with it.
                if error is DeadlineError { break }
            }
        }
        let text = failure.map(errorText) ?? ""
        logWarning("A SessionStore did not take \(entries.count) entries of session \(key.sessionId): \(text)")
        onError(MirrorError(key: key, error: text))
    }

    /// The key of a local transcript: `<project>/<session>.jsonl`, or a file
    /// further down, such as `<project>/<session>/subagents/agent-<id>.jsonl`.
    static func key(forTranscript path: String, projectsDirectory: String) -> SessionKey? {
        // The CLI may name a directory by its real path (`/private/var/…` for `/var/…`).
        let roots = Set([projectsDirectory, SessionFiles.canonicalize(projectsDirectory)])
        let paths = [path, SessionFiles.canonicalize(path)]
        for root in roots {
            for path in paths where path.hasPrefix(root + "/") {
                var parts = path.dropFirst(root.count + 1).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                guard !parts.contains(".."), let last = parts.last, last.hasSuffix(".jsonl") else { return nil }
                parts[parts.count - 1] = String(last.dropLast(".jsonl".count))
                if parts.count == 2 { return SessionKey(projectKey: parts[0], sessionId: parts[1]) }
                if parts.count >= 4 {
                    return SessionKey(projectKey: parts[0], sessionId: parts[1], subpath: parts[2...].joined(separator: "/"))
                }
                return nil
            }
        }
        return nil
    }
}
