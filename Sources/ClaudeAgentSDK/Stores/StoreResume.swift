import Foundation

/// A session read from a ``SessionStore`` into a temporary config directory
/// laid out like `~/.claude`: the CLI resumes only from local files.
struct RestoredSession {
    let configDirectory: URL
    let sessionId: String

    func remove() { try? FileManager.default.removeItem(at: configDirectory) }
}

extension ClaudeAgentOptions {
    /// A variable as the CLI will see it.
    private func effectiveEnvironment(_ name: String) -> String? {
        processEnvironment()[name].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The `projects` folder the CLI writes transcripts in.
    var projectsDirectory: String {
        SessionFiles.projectsDirectory(effectiveEnvironment("CLAUDE_CONFIG_DIR")).path
    }

    /// Reads the session to resume from ``sessionStore``. Nil when there is
    /// nothing to restore: no store, no resume asked for, or a session the
    /// store does not have, which the CLI then looks for itself.
    func restoreSession() async throws -> RestoredSession? {
        guard let store = sessionStore, resume != nil || continueConversation else { return nil }
        let projectKey = sessionProjectKey(for: cwd)
        guard let (sessionId, entries) = try await storedSession(store, projectKey: projectKey) else { return nil }

        // The real path, as the CLI will name the files under it.
        let root = URL(fileURLWithPath: SessionFiles.canonicalize(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("claude-resume-\(UUID().uuidString)")
        let restored = RestoredSession(configDirectory: root, sessionId: sessionId)
        do {
            // Private to this user from the start: it gets a copy of the login.
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let project = root.appendingPathComponent("projects").appendingPathComponent(projectKey)
            try writeTranscript(entries, to: project.appendingPathComponent("\(sessionId).jsonl"))
            copyUserConfiguration(to: root)
            if let store = store as? SessionStoreSubkeys {
                try await restoreSubagents(store, projectKey: projectKey, sessionId: sessionId, to: project.appendingPathComponent(sessionId))
            }
        } catch {
            restored.remove()
            throw error
        }
        return restored
    }

    /// These options pointed at a restored session.
    func resuming(_ restored: RestoredSession) -> ClaudeAgentOptions {
        var options = self
        options.resume = restored.sessionId
        options.continueConversation = false
        options.env["CLAUDE_CONFIG_DIR"] = restored.configDirectory.path
        // The login in the OS credential store is filed under the config
        // directory: keep it on the original one ("" is the default's).
        if env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] == nil {
            if let given = env["CLAUDE_CONFIG_DIR"] {
                options.env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = given
            } else {
                let inherited = processEnvironment()
                if inherited["CLAUDE_SECURESTORAGE_CONFIG_DIR"] == nil {
                    options.env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = inherited["CLAUDE_CONFIG_DIR"] ?? ""
                }
            }
        }
        return options
    }

    // MARK: Reading the store

    private func storedSession(_ store: SessionStore, projectKey: String) async throws -> (String, [JSONValue])? {
        func load(_ sessionId: String) async throws -> (String, [JSONValue])? {
            // The id becomes a file name.
            guard SessionFiles.isUUID(sessionId) else { return nil }
            let key = SessionKey(projectKey: projectKey, sessionId: sessionId)
            let entries = try await reading("session \(sessionId)") { try await store.load(key) }
            return entries.flatMap { $0.isEmpty ? nil : (sessionId, $0) }
        }
        if let resume { return try await load(resume) }
        guard let listing = store as? SessionStoreListing else { return nil }
        let sessions = try await reading("the sessions of \(projectKey)") { try await listing.listSessions(projectKey: projectKey) }
        for session in sessions.sorted(by: { $0.mtime > $1.mtime }) {
            // A subagent's transcript filed as a session is not one to continue.
            if let loaded = try await load(session.sessionId), loaded.1.first?["isSidechain"]?.bool != true { return loaded }
        }
        return nil
    }

    private func reading<T: Sendable>(_ what: String, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        do {
            return try await withDeadline(sessionStoreLoadTimeout, operation)
        } catch {
            throw SessionStoreError("The SessionStore could not read \(what) for the resume: \(errorText(error))")
        }
    }

    private func restoreSubagents(_ store: SessionStoreSubkeys, projectKey: String, sessionId: String, to folder: URL) async throws {
        let subpaths = try await reading("the subagents of session \(sessionId)") {
            try await store.listSubkeys(projectKey: projectKey, sessionId: sessionId)
        }
        for subpath in subpaths {
            guard isSafeSubpath(subpath) else {
                logWarning("Skipped a SessionStore subpath that is not a plain relative path: \(subpath)")
                continue
            }
            let key = SessionKey(projectKey: projectKey, sessionId: sessionId, subpath: subpath)
            guard let entries = try await reading("\(subpath) of session \(sessionId)", { try await store.load(key) }) else { continue }
            let (metadata, transcript) = splitAgentMetadata(entries)
            let file = folder.appendingPathComponent("\(subpath).jsonl")
            if !transcript.isEmpty { try writeTranscript(transcript, to: file) }
            if var metadata = metadata?.object {
                metadata["type"] = nil
                try writePrivately(JSONValue.object(metadata).data(), to: agentMetadataFile(besides: file))
            }
        }
    }

    private func writeTranscript(_ entries: [JSONValue], to file: URL) throws {
        try writePrivately(Data(transcriptText(entries).utf8), to: file)
    }

    private func writePrivately(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw SessionStoreError("Could not write \(file.path)")
        }
    }

    // MARK: The user's configuration

    /// Copies what the CLI needs to sign in and behave as it would in the
    /// caller's config directory. Each file is optional.
    private func copyUserConfiguration(to root: URL) {
        let given = effectiveEnvironment("CLAUDE_CONFIG_DIR")
        let source = SessionFiles.configDirectory(given)
        func copy(_ file: URL, _ transform: (Data) -> Data = { $0 }) {
            guard (try? FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path))?[.type] as? FileAttributeType
                == .typeRegular, let data = try? Data(contentsOf: file) else { return }
            do {
                try writePrivately(transform(data), to: root.appendingPathComponent(file.lastPathComponent))
            } catch {
                logWarning("Resuming without \(file.path): \(errorText(error))")
            }
        }
        // Without a config directory the file is `~/.claude.json`, not `~/.claude/.claude.json`.
        copy((given == nil ? URL(fileURLWithPath: NSHomeDirectory()) : source).appendingPathComponent(".claude.json"))
        copy(source.appendingPathComponent("settings.json"), Self.settingsForResume)
        copy(source.appendingPathComponent("cowork_settings.json"), Self.settingsForResume)
        copy(source.appendingPathComponent(".credentials.json"), Self.withoutRefreshToken)
        // CLIs that predate CLAUDE_SECURESTORAGE_CONFIG_DIR miss the Keychain
        // login under another config directory, and read this file instead.
        if given == nil, effectiveEnvironment("ANTHROPIC_API_KEY") == nil, effectiveEnvironment("CLAUDE_CODE_OAUTH_TOKEN") == nil,
           let login = Self.keychainLogin()
        {
            try? writePrivately(Self.withoutRefreshToken(login), to: root.appendingPathComponent(".credentials.json"))
        }
    }

    /// User settings without what misbehaves in a temporary config directory:
    /// plugins would be installed again on every resume, and a
    /// `CLAUDE_CONFIG_DIR` would lead away from it.
    static func settingsForResume(_ data: Data) -> Data {
        let byteOrderMark = Data([0xEF, 0xBB, 0xBF])
        let text = data.starts(with: byteOrderMark) ? Data(data.dropFirst(byteOrderMark.count)) : data
        guard var settings = (try? JSONValue.parse(text))?.object else { return data }
        settings["enabledPlugins"] = nil
        settings["extraKnownMarketplaces"] = nil
        settings["env"]?["CLAUDE_CONFIG_DIR"] = nil
        return (try? JSONValue.object(settings).data()) ?? data
    }

    /// Credentials the CLI can use but not refresh: a refresh token works
    /// once, and spending it here would sign the user out everywhere else.
    static func withoutRefreshToken(_ data: Data) -> Data {
        guard var credentials = try? JSONValue.parse(data), credentials["claudeAiOauth"]?["refreshToken"] != nil else { return data }
        credentials["claudeAiOauth"]?["refreshToken"] = nil
        return (try? credentials.data()) ?? Data()
    }

    /// The login the CLI keeps in the macOS Keychain; nil elsewhere, or without one.
    private static func keychainLogin() -> Data? {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-a", NSUserName(), "-w", "-s", "Claude Code-credentials"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return process.terminationStatus == 0 && !text.isEmpty ? Data(text.utf8) : nil
        #else
        return nil
        #endif
    }
}

/// Whether a subpath from a store stays inside its session's folder.
func isSafeSubpath(_ subpath: String) -> Bool {
    let parts = subpath.split(omittingEmptySubsequences: false) { $0 == "/" || $0 == "\\" }
    return !subpath.contains("\0") && !subpath.contains(":")
        && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
}

/// The local CLI, resuming a session kept in ``ClaudeAgentOptions/sessionStore``:
/// connecting restores it first, closing removes the temporary copy.
final class StoreResumingTransport: Transport {
    private struct State {
        var transport: SubprocessCLITransport?
        var restored: RestoredSession?
    }

    private let options: ClaudeAgentOptions
    private let state = Locked(State())

    init(options: ClaudeAgentOptions) { self.options = options }

    /// Where the running CLI writes its transcripts.
    var projectsDirectory: String {
        state.withLock { $0.restored }?.configDirectory.appendingPathComponent("projects").path ?? options.projectsDirectory
    }

    private var transport: SubprocessCLITransport? { state.withLock { $0.transport } }

    func connect() async throws {
        let restored = try await options.restoreSession()
        let transport = SubprocessCLITransport(options: restored.map(options.resuming) ?? options)
        state.withLock {
            $0.restored = restored
            $0.transport = transport
        }
        do {
            try await transport.connect()
        } catch {
            await close()
            throw error
        }
    }

    func write(_ line: String) async throws {
        guard let transport else { throw CLIConnectionError("Claude Code is not running or its input is closed") }
        try await transport.write(line)
    }

    func readMessages() -> AsyncThrowingStream<JSONValue, Error> {
        transport?.readMessages() ?? AsyncThrowingStream { $0.finish() }
    }

    func endInput() async { await transport?.endInput() }

    func close() async {
        await transport?.close()
        state.withLock { $0.restored }?.remove()
    }
}
