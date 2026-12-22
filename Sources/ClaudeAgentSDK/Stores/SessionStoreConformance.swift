import Foundation

/// The parts of a ``SessionStore`` beyond appending and loading.
public enum SessionStoreCapability: Sendable, Hashable {
    case listing, summaries, subkeys, deletion
}

/// Checks that a ``SessionStore`` behaves as the SDK expects, for use in its
/// tests. Returns what it got wrong, one line each; empty is a pass.
///
/// ```swift
/// @Test func conforms() async throws {
///     #expect(try await checkSessionStoreConformance { try await MyStore.empty() } == [])
/// }
/// ```
///
/// - Parameters:
///   - skipping: Abilities the store conforms to but that should not be checked.
///   - makeStore: Makes a new, empty store; called once per check.
public func checkSessionStoreConformance(
    skipping: Set<SessionStoreCapability> = [], makeStore: @Sendable () async throws -> SessionStore
) async throws -> [String] {
    var failures: [String] = []
    func check(_ passed: Bool, _ rule: String) { if !passed { failures.append(rule) } }
    func entry(_ n: Int, _ fields: [String: JSONValue] = [:]) -> JSONValue {
        .object(["type": "x", "n": .int(n)].merging(fields) { $1 })
    }
    func listing(_ store: SessionStore) -> SessionStoreListing? { skipping.contains(.listing) ? nil : store as? SessionStoreListing }
    func subkeys(_ store: SessionStore) -> SessionStoreSubkeys? { skipping.contains(.subkeys) ? nil : store as? SessionStoreSubkeys }
    func deletion(_ store: SessionStore) -> SessionStoreDeletion? { skipping.contains(.deletion) ? nil : store as? SessionStoreDeletion }
    func isMilliseconds(_ mtime: Int) -> Bool { mtime > 1_000_000_000_000 }

    let main = SessionKey(projectKey: "proj", sessionId: "sess")
    let agent1 = SessionKey(projectKey: "proj", sessionId: "sess", subpath: "subagents/agent-1")
    let agent2 = SessionKey(projectKey: "proj", sessionId: "sess", subpath: "subagents/agent-2")

    // Appending and loading.
    var store = try await makeStore()
    check(try await store.load(main) == nil, "load returns nil for a session never written")
    try await store.append([entry(1, ["uuid": "z"])], to: main)
    try await store.append([entry(2, ["uuid": "a", "nested": ["b": [1, 2.5, nil, true]]]), entry(3, ["uuid": "m"])], to: main)
    try await store.append([], to: main)
    try await store.append([entry(4)], to: main)
    check(
        try await store.load(main) == [
            entry(1, ["uuid": "z"]), entry(2, ["uuid": "a", "nested": ["b": [1, 2.5, nil, true]]]), entry(3, ["uuid": "m"]), entry(4),
        ], "load returns the entries as appended, in order")
    check(try await store.load(agent1) == nil, "load returns nil for a subpath never written")
    try await store.append([entry(9)], to: agent1)
    check(try await store.load(agent1) == [entry(9)], "a subpath has a transcript of its own")
    check(try await store.load(main)?.count == 4, "appending to a subpath leaves the session's transcript alone")
    let elsewhere = SessionKey(projectKey: "other", sessionId: "sess")
    try await store.append([entry(5)], to: elsewhere)
    check(try await store.load(elsewhere) == [entry(5)], "projects are kept apart")

    if let store = listing(store) {
        let sessions = try await store.listSessions(projectKey: "proj")
        check(sessions.map(\.sessionId) == ["sess"], "listSessions lists a project's sessions, without subpaths")
        check(sessions.allSatisfy { isMilliseconds($0.mtime) }, "listSessions gives mtime in milliseconds since 1970")
        check(try await store.listSessions(projectKey: "never").isEmpty, "listSessions is empty for an unknown project")
    }
    if let store = subkeys(store) {
        try await store.append([entry(1)], to: agent2)
        check(
            try await store.listSubkeys(projectKey: "proj", sessionId: "sess").sorted() == ["subagents/agent-1", "subagents/agent-2"],
            "listSubkeys lists a session's subpaths, without the session itself")
        check(try await store.listSubkeys(projectKey: "other", sessionId: "sess").isEmpty, "listSubkeys keeps projects apart")
    }

    // Summaries.
    store = try await makeStore()
    if !skipping.contains(.summaries), let summarizing = store as? SessionStoreSummaries {
        try await store.append([entry(1, ["timestamp": "2026-01-01T00:00:00.000Z", "customTitle": "first"])], to: main)
        try await store.append([entry(2, ["customTitle": "second"])], to: main)
        try await store.append([entry(1)], to: elsewhere)
        let summaries = try await summarizing.listSessionSummaries(projectKey: "proj")
        check(summaries.map(\.sessionId) == ["sess"], "listSessionSummaries lists a project's sessions")
        let title = summaries.first?.info(projectPath: "")?.customTitle
        check(title == "second", "listSessionSummaries returns what foldSessionSummary made of every append")
        check(summaries.allSatisfy { isMilliseconds($0.mtime) }, "a summary's mtime is its write time, in milliseconds since 1970")
        if let known = try await listing(store)?.listSessions(projectKey: "proj").first?.mtime, let mtime = summaries.first?.mtime {
            check(mtime >= known, "a summary's mtime uses the clock of listSessions")
        }
        try await store.append([entry(3, ["customTitle": "agent's"])], to: agent1)
        check(
            try await summarizing.listSessionSummaries(projectKey: "proj").first?.data == summaries.first?.data,
            "a subpath's entries stay out of its session's summary")
        if let deleting = deletion(store) {
            try await deleting.delete(main)
            check(try await summarizing.listSessionSummaries(projectKey: "proj").isEmpty, "deleting a session deletes its summary")
        }
    }

    // Deleting.
    store = try await makeStore()
    if let deleting = deletion(store) {
        try await deleting.delete(SessionKey(projectKey: "proj", sessionId: "never"))
        let sibling = SessionKey(projectKey: "proj", sessionId: "sess2")
        for key in [main, agent1, agent2, sibling, elsewhere] { try await store.append([entry(1)], to: key) }
        try await deleting.delete(agent1)
        let kept = (try await store.load(agent1) == nil, try await store.load(agent2) != nil, try await store.load(main) != nil)
        check(kept == (true, true, true), "deleting a subpath deletes only that")
        try await deleting.delete(main)
        let gone = (try await store.load(main) == nil, try await store.load(agent2) == nil)
        check(gone == (true, true), "deleting a session deletes its subpaths")
        let others = (try await store.load(sibling) != nil, try await store.load(elsewhere) != nil)
        check(others == (true, true), "deleting a session leaves other sessions and projects alone")
        if let store = listing(store) {
            check(try await store.listSessions(projectKey: "proj").map(\.sessionId) == ["sess2"], "a deleted session is no longer listed")
        }
    }
    return failures
}
