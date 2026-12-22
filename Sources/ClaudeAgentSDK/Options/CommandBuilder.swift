import Foundation

extension ClaudeAgentOptions {
    /// Rejects option combinations the CLI cannot honour, before anything starts.
    func validate() throws {
        if canUseTool != nil, permissionPromptToolName != nil {
            throw InvalidOptionsError(
                "canUseTool callback cannot be used with permissionPromptToolName. Please use one or the other.")
        }
        if let fallbackModel, let model, fallbackModel == model {
            throw InvalidOptionsError(
                "Fallback model cannot be the same as the main model. Please specify a different model for fallbackModel option.")
        }
        if case let .only(names)? = skills {
            for name in names { try Self.validateSkillName(name) }
        }
        if !supportedDialogKinds.isEmpty, onUserDialog == nil {
            throw InvalidOptionsError("supportedDialogKinds requires an onUserDialog callback.")
        }
        if settingsInInitialize, sandbox == nil, extraArgs.keys.contains("settings") {
            throw InvalidOptionsError("settingsDelivery .initialize cannot be combined with settings in extraArgs.")
        }
        if let sessionStore {
            if enableFileCheckpointing {
                throw InvalidOptionsError("sessionStore cannot be combined with enableFileCheckpointing: checkpoints stay on this machine.")
            }
            if !persistSession {
                throw InvalidOptionsError("sessionStore needs persistSession: it mirrors what the CLI writes locally.")
            }
            if continueConversation, resume == nil, !(sessionStore is SessionStoreListing) {
                throw InvalidOptionsError("continueConversation needs a sessionStore that conforms to SessionStoreListing.")
            }
        }
    }

    /// Whether the settings go in the `initialize` request: they do when asked
    /// to, except for a plain settings file, which goes by its path.
    var settingsInInitialize: Bool {
        guard settingsDelivery == .initialize else { return false }
        if sandbox != nil { return true }
        switch settings {
        case .inline?: return true
        case let .path(text)?: return text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{")
        case nil: return false
        }
    }

    /// The `mcpServers` that go in the `initialize` request: all but those of this process.
    var mcpServersInInitialize: [String: JSONValue] {
        guard mcpServersDelivery == .initialize else { return [:] }
        return mcpServers.filter { if case .sdk = $0.value { false } else { true } }.mapValues(\.cliJSON)
    }

    /// A skill name must ride safely inside a `Skill(name)` rule, which the CLI
    /// splits on commas and spaces outside parentheses.
    static func validateSkillName(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw InvalidOptionsError("Skill names must be non-empty strings") }
        guard trimmed == name else {
            throw InvalidOptionsError("Invalid skill name '\(name)': surrounding whitespace never matches a skill.")
        }
        let delimiters = CharacterSet(charactersIn: ",()*").union(.whitespacesAndNewlines)
        if name.unicodeScalars.contains(where: delimiters.contains) {
            throw InvalidOptionsError("Invalid skill name '\(name)': names cannot contain commas, spaces, parentheses or wildcards.")
        }
    }

    /// ``allowedTools`` plus the rules ``skills`` needs, and the setting
    /// sources it implies.
    var effectiveToolsAndSources: (allowedTools: [String], settingSources: [SettingSource]?) {
        var allowed = allowedTools
        var sources = settingSources
        guard let skills else { return (allowed, sources) }
        switch skills {
        case .all:
            if !allowed.contains("Skill") { allowed.append("Skill") }
        case let .only(names):
            for name in names where !allowed.contains("Skill(\(name))") { allowed.append("Skill(\(name))") }
        }
        if sources == nil { sources = [.user, .project] }
        return (allowed, sources)
    }

    /// The `--settings` value: the settings as given, or, with ``sandbox``,
    /// one JSON object holding both.
    ///
    /// Settings that cannot be loaded throw: launching without them would drop
    /// the caller's permission rules and hooks.
    func settingsArgument() throws -> String? {
        guard let sandbox else {
            switch settings {
            // A dash-leading value can only be a path; `./` names the same file and does not parse as a flag.
            case let .path(path)?: return path.hasPrefix("-") ? "./" + path : path
            case let .inline(value)?: return value.jsonString
            case nil: return nil
            }
        }
        var object: [String: JSONValue] = [:]
        switch settings {
        case let .inline(value)?:
            guard let given = value.object else { throw CLIConnectionError("Failed to load settings: not a JSON object") }
            object = given
        case let .path(path)?:
            object = try loadSettings(path)
        case nil:
            if let given = extraArgs["settings"] ?? nil { object = try loadSettings(given) }
        }
        object["sandbox"] = SandboxMerge.merge(settings: object["sandbox"], option: sandbox.json)
        return JSONValue.object(object).jsonString
    }

    /// Settings given as a file path (relative to ``cwd``, as the CLI reads it) or as JSON text.
    private func loadSettings(_ given: String) throws -> [String: JSONValue] {
        let text = given.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed: JSONValue
        do {
            if text.hasPrefix("{"), text.hasSuffix("}") {
                parsed = try JSONValue.parse(text)
            } else {
                let base = URL(fileURLWithPath: cwd ?? FileManager.default.currentDirectoryPath, isDirectory: true)
                var data = try Data(contentsOf: URL(fileURLWithPath: text, relativeTo: base))
                let byteOrderMark = Data([0xEF, 0xBB, 0xBF])
                if data.starts(with: byteOrderMark) { data = Data(data.dropFirst(byteOrderMark.count)) }
                parsed = try JSONValue.parse(data)
            }
        } catch {
            // Text with a brace is probably malformed JSON, which can hold secrets: it is not quoted.
            throw CLIConnectionError(
                text.contains("{") ? "Failed to load settings: invalid JSON" : "Failed to load settings from \(text): \(errorText(error))")
        }
        guard let object = parsed.object else { throw CLIConnectionError("Failed to load settings: not a JSON object") }
        return object
    }

    /// The `--mcp-config` value, when there are servers.
    func mcpConfigArgument() -> String? {
        guard !mcpServers.isEmpty else { return mcpConfig }
        let elsewhere = mcpServersInInitialize
        let servers = mcpServers.filter { elsewhere[$0.key] == nil }.mapValues(\.cliJSON)
        return servers.isEmpty ? nil : JSONValue.object(["mcpServers": .object(servers)]).jsonString
    }

    /// The CLI's arguments after the executable, in the Python SDK's order,
    /// with `--input-format stream-json` last. With ``canUseTool`` set,
    /// permission prompts come back over the control protocol (`stdio`).
    ///
    /// Values are bound to their flag as `--flag=value`, so that a value
    /// starting with a dash cannot parse as a flag of its own. `--settings`,
    /// `--mcp-config`, `--managed-settings` and ``extraArgs`` use two
    /// arguments: older CLIs ignore `--settings=…`, and the CLI refuses the
    /// `=` form for flags declared without a value.
    func cliArguments() throws -> [String] {
        var arguments = ["--output-format", "stream-json", "--verbose"]

        switch systemPrompt {
        case nil: arguments.append("--system-prompt=")
        case let .text(text)?: arguments.append("--system-prompt=\(text)")
        case let .file(path)?: arguments.append("--system-prompt-file=\(path)")
        case let .custom(prompt, _)?: arguments.append("--system-prompt=\(prompt)")
        case let .preset(append, _, _)?: if let append { arguments.append("--append-system-prompt=\(append)") }
        }

        switch tools {
        case let .list(names)?: arguments.append("--tools=\(names.joined(separator: ","))")
        case .claudeCode?: arguments.append("--tools=default")
        case nil: break
        }

        let (allowed, sources) = effectiveToolsAndSources
        if !allowed.isEmpty { arguments.append("--allowedTools=\(allowed.joined(separator: ","))") }
        if let maxTurns, maxTurns != 0 { arguments.append("--max-turns=\(maxTurns)") }
        if let maxBudgetUsd { arguments.append("--max-budget-usd=\(Self.number(maxBudgetUsd))") }
        if !disallowedTools.isEmpty { arguments.append("--disallowedTools=\(disallowedTools.joined(separator: ","))") }
        if let taskBudget { arguments.append("--task-budget=\(taskBudget)") }
        if let model { arguments.append("--model=\(model)") }
        if let fallbackModel { arguments.append("--fallback-model=\(fallbackModel)") }
        if !betas.isEmpty { arguments.append("--betas=\(betas.joined(separator: ","))") }
        if canUseTool != nil {
            arguments.append("--permission-prompt-tool=stdio")
        } else if let permissionPromptToolName {
            arguments.append("--permission-prompt-tool=\(permissionPromptToolName)")
        }
        if let permissionMode { arguments.append("--permission-mode=\(permissionMode.rawValue)") }
        // A store decides what to continue: by now that is ``resume``, or a new
        // session rather than a local one the store never saw.
        if continueConversation, sessionStore == nil { arguments.append("--continue") }
        if sessionStore != nil { arguments.append("--session-mirror") }
        if let resume { arguments.append("--resume=\(resume)") }
        if let sessionId { arguments.append("--session-id=\(sessionId)") }
        // Built either way, so that settings that do not load fail before the CLI starts.
        let settings = try settingsArgument()
        if settingsInInitialize { arguments.append("--initialize-fields=settings") } else if let settings { arguments += ["--settings", settings] }
        if settingsInInitialize || !mcpServersInInitialize.isEmpty, !extraArgs.keys.contains("await-initialize") {
            arguments.append("--await-initialize")
        }
        for directory in addDirs { arguments.append("--add-dir=\(directory)") }
        if let mcpConfig = mcpConfigArgument() { arguments += Self.flagAndValue("--mcp-config", mcpConfig) }
        if includePartialMessages { arguments.append("--include-partial-messages") }
        if includeHookEvents { arguments.append("--include-hook-events") }
        if strictMcpConfig { arguments.append("--strict-mcp-config") }
        if forkSession { arguments.append("--fork-session") }
        if let resumeSessionAt { arguments.append("--resume-session-at=\(resumeSessionAt)") }
        if let resumeDropsTurn { arguments.append("--resume-drops-turn=\(resumeDropsTurn)") }
        if let sources { arguments.append("--setting-sources=\(sources.map(\.rawValue).joined(separator: ","))") }
        for plugin in plugins {
            arguments.append("\(plugin.skipMcpDiscovery ? "--plugin-dir-no-mcp" : "--plugin-dir")=\(plugin.path)")
        }
        for (flag, value) in extraArgs.sorted(by: { $0.key < $1.key }) {
            // Already merged by settingsArgument(); the CLI reads only the last `--settings`.
            if flag == "settings", sandbox != nil { continue }
            if let value { arguments += Self.flagAndValue("--\(flag)", value) } else { arguments.append("--\(flag)") }
        }

        if let thinking {
            switch thinking {
            case let .adaptive(display):
                arguments.append("--thinking=adaptive")
                if let display { arguments.append("--thinking-display=\(display.rawValue)") }
            case let .enabled(budget, display):
                arguments.append("--max-thinking-tokens=\(budget)")
                if let display { arguments.append("--thinking-display=\(display.rawValue)") }
            case .disabled:
                arguments.append("--thinking=disabled")
            }
        } else if let maxThinkingTokens {
            arguments.append("--max-thinking-tokens=\(maxThinkingTokens)")
        }
        if let effort { arguments.append("--effort=\(effort.rawValue)") }
        if case let .jsonSchema(schema)? = outputFormat { arguments.append("--json-schema=\(schema.jsonString)") }

        // Options the TypeScript SDK has and the Python SDK lacks.
        if let agent { arguments += Self.flagAndValue("--agent", agent) }
        if allowDangerouslySkipPermissions { arguments.append("--allow-dangerously-skip-permissions") }
        if let permissionPrompts { arguments += Self.flagAndValue("--permission-prompts", permissionPrompts) }
        if !persistSession { arguments.append("--no-session-persistence") }
        if let debugFile {
            arguments += Self.flagAndValue("--debug-file", debugFile)
        } else if debug {
            arguments.append("--debug")
        }
        if let projectConfigRoot { arguments += Self.flagAndValue("--project-config-root", projectConfigRoot) }
        if let managedSettings { arguments += ["--managed-settings", managedSettings.jsonString] }

        arguments += ["--input-format", "stream-json"]
        return arguments
    }

    /// Two arguments, or `--flag=value` when the value starts with a dash and would parse as a flag.
    private static func flagAndValue(_ flag: String, _ value: String) -> [String] {
        value.hasPrefix("-") ? ["\(flag)=\(value)"] : [flag, value]
    }

    /// The CLI's environment: `base` without `CLAUDECODE` (so the child does
    /// not think it runs inside Claude Code), then the SDK's markers, then ``env``.
    func processEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = base.filter { $0.key != "CLAUDECODE" }
        if stripsClaudeCodeEnvironment {
            environment = environment.filter { key, _ in
                key == "CLAUDE_CONFIG_DIR" || !(key.hasPrefix("CLAUDE") || key.hasPrefix("ANTHROPIC_"))
            }
        }
        environment["CLAUDE_CODE_ENTRYPOINT"] = "sdk-swift"
        environment.merge(env) { _, given in given }
        // A label an outer SDK session derived names that session's app, not this one.
        environment["CLAUDE_AGENT_SDK_DERIVED_CLIENT_APP"] = nil
        if let clientApp { environment["CLAUDE_AGENT_SDK_CLIENT_APP"] = clientApp }
        environment["CLAUDE_AGENT_SDK_VERSION"] = claudeAgentSDKVersion
        // Session-state frames tell the SDK when a run is over (see QueryEngine);
        // they are marked `sdk_host_only` and hidden from callers.
        if !environment.keys.contains(where: { $0.uppercased() == "CLAUDE_CODE_SDK_READS_SESSION_STATE" }) {
            environment["CLAUDE_CODE_SDK_READS_SESSION_STATE"] = "1"
        }
        if enableFileCheckpointing { environment["CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"] = "true" }
        if let cwd { environment["PWD"] = cwd }
        return environment
    }

    /// The fields of the `initialize` control request other than hooks.
    func initializeFields() throws -> [String: JSONValue] {
        var fields: [String: JSONValue] = [:]
        if settingsInInitialize, let settings = try settingsArgument() { fields["settings"] = try JSONValue.parse(settings) }
        if !mcpServersInInitialize.isEmpty { fields["mcpServers"] = .object(mcpServersInInitialize) }
        let policies = mcpServers.compactMapValues { config -> JSONValue? in
            guard case let .sdk(server) = config else { return nil }
            return server.policyJSON.map { ["tools": $0] }
        }
        if !policies.isEmpty {
            fields["sdkMcpServers"] = JSONValue(policies.keys.sorted())
            fields["sdkMcpServerConfigs"] = .object(policies)
        }
        if !agents.isEmpty { fields["agents"] = .object(agents.mapValues(\.json)) }
        switch systemPrompt {
        case let .preset(_, excludeDynamicSections, snapshot)?:
            fields.set("excludeDynamicSections", excludeDynamicSections.map(JSONValue.bool))
            fields.set("systemPromptSnapshot", snapshot.map(JSONValue.bool))
        case let .custom(_, snapshot)?:
            fields.set("systemPromptSnapshot", snapshot.map(JSONValue.bool))
        default:
            break
        }
        // `all` and no option are the same on the wire: no filter.
        if case let .only(names)? = skills { fields["skills"] = JSONValue(names) }
        if forwardSubagentText { fields["forwardSubagentText"] = true }
        if asksWhenAutoModeCannotCheck { fields["askWhenAutoModeCannotCheck"] = true }
        fields.set("title", title.map(JSONValue.string))
        fields.set("planModeInstructions", planModeInstructions.map(JSONValue.string))
        if !toolAliases.isEmpty { fields["toolAliases"] = .object(toolAliases.mapValues(JSONValue.string)) }
        if promptSuggestions { fields["promptSuggestions"] = true }
        if agentProgressSummaries { fields["agentProgressSummaries"] = true }
        if perTaskStopAffordance { fields["perTaskStopAffordance"] = true }
        if !supportedDialogKinds.isEmpty { fields["supportedDialogKinds"] = JSONValue(supportedDialogKinds) }
        return fields
    }

    /// Whether the CLI may send requests that need an answer, so its input
    /// must stay open until the run is over.
    var hasBidirectionalNeeds: Bool {
        canUseTool != nil || !hooks.isEmpty || onElicitation != nil || onUserDialog != nil
            || mcpServers.values.contains { if case .sdk = $0 { true } else { false } }
    }

    /// A number as the CLI reads it: no trailing `.0` for whole values.
    private static func number(_ value: Double) -> String {
        value.rounded() == value && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }
}
