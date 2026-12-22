import Foundation
import Testing
@testable import ClaudeAgentSDK

/// A flag's value, whether given as `--flag=value` or as two arguments.
private func value(after flag: String, in arguments: [String]) -> String? {
    if let bound = arguments.first(where: { $0.hasPrefix(flag + "=") }) { return String(bound.dropFirst(flag.count + 1)) }
    return arguments.firstIndex(of: flag).map { arguments[$0 + 1] }
}

@Suite struct ArgumentTests {
    @Test func defaultsMatchThePythonSDK() throws {
        let arguments = try ClaudeAgentOptions().cliArguments()
        #expect(arguments.prefix(3) == ["--output-format", "stream-json", "--verbose"])
        #expect(arguments.suffix(2) == ["--input-format", "stream-json"])
        // No system prompt given means an empty one, not Claude Code's.
        #expect(value(after: "--system-prompt", in: arguments) == "")
        for flag in ["--tools", "--setting-sources", "--permission-prompt-tool", "--print"] {
            #expect(!arguments.contains { $0.hasPrefix(flag) })
        }
        #expect(!arguments.contains("-p"))
    }

    @Test func systemPromptForms() throws {
        func arguments(_ prompt: SystemPrompt) throws -> [String] {
            var options = ClaudeAgentOptions()
            options.systemPrompt = prompt
            return try options.cliArguments()
        }
        #expect(value(after: "--system-prompt", in: try arguments("Be terse.")) == "Be terse.")
        #expect(value(after: "--system-prompt", in: try arguments(.custom(prompt: "Custom"))) == "Custom")
        #expect(value(after: "--system-prompt-file", in: try arguments(.file(path: "/p.md"))) == "/p.md")
        let preset = try arguments(.claudeCode)
        #expect(!preset.contains { $0.contains("system-prompt") })
        #expect(value(after: "--append-system-prompt", in: try arguments(.preset(append: "Extra."))) == "Extra.")
    }

    /// Bound with `=`, a value that looks like a flag stays the value of its own flag.
    @Test func dashLeadingValuesStayWithTheirFlag() throws {
        var options = ClaudeAgentOptions()
        options.systemPrompt = "--- rules ---"
        options.allowedTools = ["-x"]
        options.addDirs = ["-dir"]
        options.mcpConfig = "-mcp.json"
        options.settings = .path("-settings.json")
        options.agent = "-agent"
        let arguments = try options.cliArguments()
        for expected in ["--system-prompt=--- rules ---", "--allowedTools=-x", "--add-dir=-dir", "--mcp-config=-mcp.json",
                         "./-settings.json", "--agent=-agent"] {
            #expect(arguments.contains(expected))
        }
        #expect(!arguments.contains { $0.hasPrefix("-") && !$0.hasPrefix("--") })
    }

    @Test func sdkServersGoInTheMCPConfigAndDashValuesUseTheEqualsForm() throws {
        var options = ClaudeAgentOptions()
        options.mcpServers = [
            "music": createSdkMcpServer(name: "music-server"),
            "files": .stdio(command: "npx", args: ["server"]),
            "remote": .http(url: "https://example.com/mcp", headers: ["X": "1"]),
        ]
        options.resume = "-abc"
        options.sessionId = "-def"
        options.canUseTool = { _, _, _ in .allow }
        let arguments = try options.cliArguments()
        let config = try JSONValue.parse(try #require(value(after: "--mcp-config", in: arguments)))
        #expect(config["mcpServers"]?["music"] == ["type": "sdk", "name": "music-server"])
        #expect(config["mcpServers"]?["files"] == ["type": "stdio", "command": "npx", "args": ["server"]])
        #expect(config["mcpServers"]?["remote"] == ["type": "http", "url": "https://example.com/mcp", "headers": ["X": "1"]])
        #expect(arguments.contains("--resume=-abc"))
        #expect(arguments.contains("--session-id=-def"))
        #expect(value(after: "--permission-prompt-tool", in: arguments) == "stdio")
    }

    @Test func toolsListPresetAndEmpty() throws {
        var options = ClaudeAgentOptions()
        options.tools = .list([])
        #expect(value(after: "--tools", in: try options.cliArguments()) == "")
        options.tools = .list(["Read", "Grep"])
        #expect(value(after: "--tools", in: try options.cliArguments()) == "Read,Grep")
        options.tools = .claudeCode
        #expect(value(after: "--tools", in: try options.cliArguments()) == "default")
    }

    @Test func skillsAllowTheSkillToolAndLoadSettings() throws {
        var options = ClaudeAgentOptions()
        options.allowedTools = ["Read"]
        options.skills = .all
        var arguments = try options.cliArguments()
        #expect(value(after: "--allowedTools", in: arguments) == "Read,Skill")
        #expect(arguments.contains("--setting-sources=user,project"))

        options.skills = .only(["pdf", "docs:export"])
        options.settingSources = []
        arguments = try options.cliArguments()
        #expect(value(after: "--allowedTools", in: arguments) == "Read,Skill(pdf),Skill(docs:export)")
        #expect(arguments.contains("--setting-sources="))
        #expect(try options.initializeFields()["skills"] == ["pdf", "docs:export"])

        options.skills = .only(["bad name"])
        #expect(throws: InvalidOptionsError.self) { try options.validate() }
    }

    @Test func modelThinkingEffortAndOutputFormat() throws {
        var options = ClaudeAgentOptions()
        options.model = "haiku"
        options.fallbackModel = "sonnet"
        options.thinking = .enabled(budgetTokens: 2048, display: .summarized)
        options.effort = .low
        options.maxTurns = 3
        options.maxBudgetUsd = 0.5
        options.outputFormat = .jsonSchema(["type": "object", "properties": ["a": ["type": "string"]]])
        let arguments = try options.cliArguments()
        #expect(value(after: "--model", in: arguments) == "haiku")
        #expect(value(after: "--fallback-model", in: arguments) == "sonnet")
        #expect(value(after: "--max-thinking-tokens", in: arguments) == "2048")
        #expect(value(after: "--thinking-display", in: arguments) == "summarized")
        #expect(value(after: "--effort", in: arguments) == "low")
        #expect(value(after: "--max-turns", in: arguments) == "3")
        #expect(value(after: "--max-budget-usd", in: arguments) == "0.5")
        #expect(value(after: "--json-schema", in: arguments) == #"{"properties":{"a":{"type":"string"}},"type":"object"}"#)

        options.thinking = .adaptive()
        #expect(value(after: "--thinking", in: try options.cliArguments()) == "adaptive")
        options.thinking = .disabled
        #expect(value(after: "--thinking", in: try options.cliArguments()) == "disabled")
    }

    @Test func extraArgsBindDashValuesWithEquals() throws {
        var options = ClaudeAgentOptions()
        options.extraArgs = ["replay-user-messages": nil, "foo": "-bar", "name": "value"]
        let arguments = try options.cliArguments()
        #expect(arguments.contains("--replay-user-messages"))
        #expect(arguments.contains("--foo=-bar"))
        #expect(value(after: "--name", in: arguments) == "value")
    }

    @Test func sandboxMergesIntoInlineSettings() throws {
        var options = ClaudeAgentOptions()
        options.settings = .inline(["model": "haiku"])
        options.sandbox = SandboxSettings(enabled: true, excludedCommands: ["git"], network: SandboxNetworkConfig(allowLocalBinding: true))
        let settings = try JSONValue.parse(try #require(value(after: "--settings", in: try options.cliArguments())))
        #expect(settings["model"] == "haiku")
        #expect(settings["sandbox"] == ["enabled": true, "excludedCommands": ["git"], "network": ["allowLocalBinding": true]])

        options.sandbox = nil
        options.settings = .path("/etc/settings.json")
        #expect(value(after: "--settings", in: try options.cliArguments()) == "/etc/settings.json")
    }

    @Test func typeScriptOnlyFlags() throws {
        var options = ClaudeAgentOptions()
        options.agent = "reviewer"
        options.persistSession = false
        options.allowDangerouslySkipPermissions = true
        options.permissionMode = .bypassPermissions
        options.addDirs = ["/a", "/b"]
        options.plugins = [.local("/p"), SdkPluginConfig(path: "/q", skipMcpDiscovery: true)]
        options.continueConversation = true
        options.forkSession = true
        options.resumeSessionAt = "u-1"
        let arguments = try options.cliArguments()
        #expect(value(after: "--agent", in: arguments) == "reviewer")
        #expect(arguments.contains("--no-session-persistence"))
        #expect(arguments.contains("--allow-dangerously-skip-permissions"))
        #expect(value(after: "--permission-mode", in: arguments) == "bypassPermissions")
        #expect(arguments.filter { $0.hasPrefix("--add-dir=") } == ["--add-dir=/a", "--add-dir=/b"])
        #expect(value(after: "--plugin-dir", in: arguments) == "/p")
        #expect(value(after: "--plugin-dir-no-mcp", in: arguments) == "/q")
        #expect(arguments.contains("--continue") && arguments.contains("--fork-session"))
        #expect(arguments.contains("--resume-session-at=u-1"))
        #expect(arguments.last == "stream-json")
    }

    @Test func canUseToolAndAPromptToolAreExclusive() {
        var options = ClaudeAgentOptions()
        options.canUseTool = { _, _, _ in .allow }
        options.permissionPromptToolName = "mcp__perm__ask"
        #expect(throws: InvalidOptionsError.self) { try options.validate() }
    }
}

@Suite struct SandboxTests {
    /// The `sandbox` block sent for a settings block and an option.
    private func merged(_ settings: JSONValue, _ option: SandboxSettings) throws -> JSONValue {
        var options = ClaudeAgentOptions()
        options.settings = .inline(["sandbox": settings])
        options.sandbox = option
        return try sent(options)["sandbox"] ?? .null
    }

    private func sent(_ options: ClaudeAgentOptions) throws -> JSONValue {
        let arguments = try options.cliArguments()
        #expect(arguments.filter { $0.hasPrefix("--settings") }.count == 1)
        return try JSONValue.parse(try #require(value(after: "--settings", in: arguments)))
    }

    @Test func restrictionsAreCombinedAndOtherValuesReplaced() throws {
        let block = try merged(
            [
                "enabled": false, "allowUnsandboxedCommands": false, "excludedCommands": ["docker"],
                "filesystem": ["denyRead": ["~/.ssh"], "allowWrite": ["/a"]],
                "network": ["deniedDomains": ["a.com"], "allowLocalBinding": true, "tlsTerminate": ["caKeyPath": "/a.key"]],
                "ripgrep": ["command": "rg", "args": ["-x"]],
            ],
            SandboxSettings(
                enabled: true, excludedCommands: ["git"],
                network: SandboxNetworkConfig(deniedDomains: ["b.com"], tlsTerminate: SandboxTLSTerminateConfig(caCertPath: "/b.pem")),
                filesystem: SandboxFilesystemConfig(allowWrite: ["/b"], denyRead: ["~/.ssh", "~/.aws"]),
                ripgrep: SandboxRipgrepConfig(command: "/usr/bin/rg")))
        #expect(block == [
            "enabled": true, "allowUnsandboxedCommands": false, "excludedCommands": ["git"],
            "filesystem": ["denyRead": ["~/.ssh", "~/.aws"], "allowWrite": ["/b"]],
            "network": ["deniedDomains": ["a.com", "b.com"], "allowLocalBinding": true, "tlsTerminate": ["caCertPath": "/b.pem"]],
            "ripgrep": ["command": "/usr/bin/rg"],
        ])
    }

    @Test func settingsThatWouldDefeatTheOptionAreDropped() throws {
        let settings: JSONValue = [
            "filesystem": ["disabled": true], "network": ["httpProxyPort": 8080, "socksProxyPort": 1080],
        ]
        let limited = try merged(settings, SandboxSettings(
            network: SandboxNetworkConfig(allowedDomains: [], socksProxyPort: 9),
            credentials: SandboxCredentialsConfig(files: ["~/.netrc": .deny])))
        #expect(limited["filesystem"] == [:])
        #expect(limited["network"] == ["allowedDomains": [], "socksProxyPort": 9])

        var untouched = settings
        untouched["enabled"] = true
        #expect(try merged(settings, SandboxSettings(enabled: true)) == untouched)
        let explicit = try merged(settings, SandboxSettings(filesystem: SandboxFilesystemConfig(disabled: true)))
        #expect(explicit["filesystem"] == ["disabled": true])
    }

    @Test func deniedPathsAndCredentialsStayDenied() throws {
        let block = try merged(
            ["filesystem": ["allowRead": ["/home/me/.ssh/known_hosts", "/home/me/.ssh", "/home/*/.config", "/home/me/.sshx", "/srv/**"]],
             "credentials": ["envVars": [["name": "TOKEN", "mode": "deny"], ["name": "OTHER", "mode": "mask"]]]],
            SandboxSettings(
                filesystem: SandboxFilesystemConfig(denyRead: ["/home/me/.ssh"]),
                credentials: SandboxCredentialsConfig(envVars: ["TOKEN": .mask()])))
        #expect(block["filesystem"]?["allowRead"] == ["/home/me/.sshx", "/srv/**"])
        #expect(block["credentials"]?["envVars"] == [["name": "TOKEN", "mode": "deny"], ["name": "OTHER", "mode": "mask"]])
    }

    /// Over the CLI's input, settings and servers with secrets stay off the command line.
    @Test func settingsAndServersCanGoInInitialize() throws {
        var options = ClaudeAgentOptions()
        options.settings = .inline(["env": ["TOKEN": "s3cret"]])
        options.sandbox = SandboxSettings(enabled: true)
        options.settingsDelivery = .initialize
        options.mcpServers = ["remote": .http(url: "https://x", headers: ["Auth": "s3cret"]), "here": createSdkMcpServer(name: "here")]
        options.mcpServersDelivery = .initialize
        let arguments = try options.cliArguments()
        #expect(!arguments.contains { $0.contains("s3cret") })
        #expect(!arguments.contains("--settings"))
        #expect(arguments.contains("--initialize-fields=settings"))
        #expect(arguments.filter { $0 == "--await-initialize" }.count == 1)
        #expect(value(after: "--mcp-config", in: arguments) == #"{"mcpServers":{"here":{"name":"here","type":"sdk"}}}"#)
        let fields = try options.initializeFields()
        #expect(fields["settings"] == ["env": ["TOKEN": "s3cret"], "sandbox": ["enabled": true]])
        #expect(fields["mcpServers"] == ["remote": ["type": "http", "url": "https://x", "headers": ["Auth": "s3cret"]]])

        // A file goes by its path.
        options.sandbox = nil
        options.mcpServers = [:]
        options.settings = .path("/etc/s.json")
        #expect(value(after: "--settings", in: try options.cliArguments()) == "/etc/s.json")
        #expect(try !options.cliArguments().contains("--await-initialize"))
    }

    @Test func settingsFilesAreReadFromTheWorkingDirectory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let json = #"{"permissions":{"deny":["Bash"]},"sandbox":{"enabled":false}}"#
        try (Data([0xEF, 0xBB, 0xBF]) + Data(json.utf8)).write(to: folder.appendingPathComponent("s.json"))

        var options = ClaudeAgentOptions()
        options.cwd = folder.path
        options.sandbox = SandboxSettings(enabled: true)
        options.settings = .path("s.json")
        let expected: JSONValue = ["permissions": ["deny": ["Bash"]], "sandbox": ["enabled": true]]
        #expect(try sent(options) == expected)
        options.settings = nil
        options.extraArgs = ["settings": "s.json"]
        #expect(try sent(options) == expected)
    }

    /// Launching without the settings would drop their permission rules and hooks.
    @Test func settingsThatDoNotLoadFailTheConnection() async throws {
        var options = ClaudeAgentOptions()
        options.cliPath = FakeCLI.executable
        options.sandbox = SandboxSettings(enabled: true)
        let malformed = [#"{"TOKEN": "hunter2" oops}"#, #"{"TOKEN": "hunter2""#]
        for settings in malformed.map(SettingsValue.path) + [.path("/nonexistent/settings.json"), .path("[]"), .inline([])] {
            options.settings = settings
            let error = await #expect(throws: CLIConnectionError.self) { try await ClaudeSDKClient(options: options).connect() }
            #expect(error?.message.hasPrefix("Failed to load settings") == true)
            #expect(error?.message.contains("hunter2") == false)
        }
    }

    @Test func violationsAndCredentialsOnTheWire() {
        let sandbox = SandboxSettings(
            ignoreViolations: ["*": ["/etc/hosts"]], failIfUnavailable: true,
            credentials: SandboxCredentialsConfig(
                files: ["~/.netrc": .deny], envVars: ["TOKEN": .mask(decodesJWT: true, injectHosts: ["api.example.com"])],
                awsPairs: [SandboxAWSPair(accessKeyIdVar: "A", secretAccessKeyVar: "S")],
                sigv4: SandboxSigV4Config(presigned: .passthrough)))
        #expect(sandbox.json == [
            "ignoreViolations": ["*": ["/etc/hosts"]], "failIfUnavailable": true,
            "credentials": [
                "files": [["path": "~/.netrc", "mode": "deny"]],
                "envVars": [["name": "TOKEN", "mode": "mask", "decode": "jwt", "injectHosts": ["api.example.com"]]],
                "awsPairs": [["accessKeyIdVar": "A", "secretAccessKeyVar": "S"]],
                "sigv4": ["presigned": "passthrough"],
            ],
        ])
    }
}

@Suite struct EnvironmentTests {
    @Test func clientAppWinsAndAnInheritedDerivedLabelIsDropped() {
        var options = ClaudeAgentOptions()
        options.env = ["CLAUDE_AGENT_SDK_CLIENT_APP": "from-env"]
        let base = ["CLAUDE_AGENT_SDK_DERIVED_CLIENT_APP": "outer/1.0"]
        #expect(options.processEnvironment(base: base)["CLAUDE_AGENT_SDK_CLIENT_APP"] == "from-env")
        options.clientApp = "my-app/1.0.0"
        let environment = options.processEnvironment(base: base)
        #expect(environment["CLAUDE_AGENT_SDK_CLIENT_APP"] == "my-app/1.0.0")
        #expect(environment["CLAUDE_AGENT_SDK_DERIVED_CLIENT_APP"] == nil)
    }

    @Test func childEnvironmentMarksTheSDKAndDropsCLAUDECODE() {
        var options = ClaudeAgentOptions()
        options.env = ["CUSTOM": "1", "CLAUDE_CODE_ENTRYPOINT": "my-app"]
        options.cwd = "/work"
        options.enableFileCheckpointing = true
        let environment = options.processEnvironment(base: ["CLAUDECODE": "1", "HOME": "/h", "ANTHROPIC_API_KEY": "k"])
        #expect(environment["CLAUDECODE"] == nil)
        #expect(environment["HOME"] == "/h")
        // Inherited by default, as in the Python SDK.
        #expect(environment["ANTHROPIC_API_KEY"] == "k")
        #expect(environment["CUSTOM"] == "1")
        #expect(environment["CLAUDE_CODE_ENTRYPOINT"] == "my-app")
        #expect(environment["CLAUDE_AGENT_SDK_VERSION"] == claudeAgentSDKVersion)
        #expect(environment["CLAUDE_CODE_SDK_READS_SESSION_STATE"] == "1")
        #expect(environment["CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"] == "true")
        #expect(environment["PWD"] == "/work")
    }

    /// A process started from inside Claude Code inherits its variables, which
    /// reach past the flags (plugins, an API key instead of the login).
    @Test func strippingKeepsOnlyTheConfigDirectory() {
        var options = ClaudeAgentOptions()
        options.stripsClaudeCodeEnvironment = true
        let environment = options.processEnvironment(base: [
            "ANTHROPIC_API_KEY": "k", "CLAUDECODE": "1", "CLAUDE_CODE_PLUGIN_DIRS": "~/plugins", "CLAUDE_CODE_SESSION_ID": "s",
            "CLAUDE_CONFIG_DIR": "/c", "HOME": "/h",
        ])
        #expect(environment.keys.sorted() == [
            "CLAUDE_AGENT_SDK_VERSION", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SDK_READS_SESSION_STATE", "CLAUDE_CONFIG_DIR", "HOME",
        ])
    }

    @Test func aCallersSessionStateChoiceWins() {
        var options = ClaudeAgentOptions()
        options.env = ["claude_code_sdk_reads_session_state": "0"]
        let environment = options.processEnvironment(base: [:])
        #expect(environment["CLAUDE_CODE_SDK_READS_SESSION_STATE"] == nil)
        #expect(environment["claude_code_sdk_reads_session_state"] == "0")
    }
}

@Suite struct InitializeFieldTests {
    @Test func agentsPromptFlagsAndTypeScriptFields() throws {
        var options = ClaudeAgentOptions()
        options.agents = ["reviewer": AgentDefinition(description: "Reviews", prompt: "Review.", tools: ["Read"], model: "sonnet")]
        options.systemPrompt = .preset(append: "x", excludeDynamicSections: true, snapshot: false)
        options.forwardSubagentText = true
        #expect(try options.initializeFields()["askWhenAutoModeCannotCheck"] == nil)
        options.asksWhenAutoModeCannotCheck = true
        #expect(try options.initializeFields()["askWhenAutoModeCannotCheck"] == true)
        options.title = "My session"
        options.toolAliases = ["Bash": "mcp__ws__bash"]
        let fields = try options.initializeFields()
        #expect(fields["agents"] == ["reviewer": ["description": "Reviews", "prompt": "Review.", "tools": ["Read"], "model": "sonnet"]])
        #expect(fields["excludeDynamicSections"] == true)
        #expect(fields["systemPromptSnapshot"] == false)
        #expect(fields["forwardSubagentText"] == true)
        #expect(fields["title"] == "My session")
        #expect(fields["toolAliases"] == ["Bash": "mcp__ws__bash"])
        #expect(fields["skills"] == nil)
    }
}

@Suite struct CLILocateTests {
    @Test func findsOnPathAndSkipsMiseShims() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("locate-\(UUID().uuidString)")
        let shims = folder.appendingPathComponent("mise/shims")
        let bin = folder.appendingPathComponent("bin")
        for directory in [shims, bin] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("claude")
            FileManager.default.createFile(atPath: file.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let found = ClaudeCLI.locate(environment: ["PATH": "\(shims.path):\(bin.path)", "HOME": folder.path])
        #expect(found == bin.appendingPathComponent("claude").path)
    }
}
