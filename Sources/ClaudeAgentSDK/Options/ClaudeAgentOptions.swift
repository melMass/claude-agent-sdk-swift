import Foundation

/// Everything that configures a session: how the `claude` process is started,
/// what the model may do, and the callbacks that answer the CLI.
///
/// Mirrors the Python SDK's `ClaudeAgentOptions` and the TypeScript SDK's
/// `Options`, with Swift names. Defaults match the Python SDK: in particular
/// a nil ``systemPrompt`` sends an empty system prompt (use
/// ``SystemPrompt/claudeCode`` for Claude Code's own), and a nil
/// ``settingSources`` loads all of the user's settings files.
public struct ClaudeAgentOptions: Sendable {
    // MARK: Tools and permissions

    /// The built-in tools offered: a list, or Claude Code's default set. Nil
    /// leaves the CLI's default. To approve tools without asking, use ``allowedTools``.
    public var tools: ToolsOption?
    /// Tools that run without asking (permission rules such as `Read`,
    /// `Bash(git status:*)` or `mcp__calc__add`). This approves; it neither offers nor hides a tool.
    public var allowedTools: [String] = []
    /// Tools removed from the model's context.
    public var disallowedTools: [String] = []
    /// The session's permission mode. Nil leaves the CLI's choice (which may be `auto`).
    public var permissionMode: PermissionMode?
    /// Required alongside ``PermissionMode/bypassPermissions`` by newer CLIs.
    public var allowDangerouslySkipPermissions = false
    /// An MCP tool that answers permission prompts. Not combinable with ``canUseTool``.
    public var permissionPromptToolName: String?
    /// Who answers permission prompts: `host` (the default) or `none`, which
    /// denies anything that would prompt.
    public var permissionPrompts: String?
    /// Decides tool calls the permission rules would prompt for. Not called
    /// for calls already allowed by ``allowedTools``, the permission mode or
    /// settings rules; a PreToolUse hook sees every call.
    public var canUseTool: CanUseTool?
    /// Sends ``canUseTool`` the tool calls that auto mode cannot check, with
    /// ``ToolPermissionContext/autoModeUnchecked`` set, instead of refusing
    /// them. This happens where auto mode's safety check is unavailable, such
    /// as behind a gateway that drops it.
    ///
    /// Only for a ``canUseTool`` that a person answers: one that allows
    /// everything would run those calls with no check. Needs Claude Code
    /// 2.1.339 or later; older versions keep refusing the calls.
    public var asksWhenAutoModeCannotCheck = false
    /// Hooks by event; each event's matchers run concurrently.
    public var hooks: [HookEvent: [HookMatcher]] = [:]
    /// Maps a tool name the model may emit to another tool (`["Bash": "mcp__workspace__bash"]`).
    public var toolAliases: [String: String] = [:]

    // MARK: Prompt and model

    /// The system prompt. Nil sends an empty one; ``SystemPrompt/claudeCode`` keeps Claude Code's.
    public var systemPrompt: SystemPrompt?
    /// `opus`, `sonnet`, `haiku`, or a full model id. Nil is the CLI's default.
    public var model: String?
    /// Model(s) to fall back to when the primary is unavailable (comma-separated).
    public var fallbackModel: String?
    /// Beta features, e.g. `context-1m-2025-08-07`.
    public var betas: [String] = []
    public var thinking: ThinkingConfig?
    /// Deprecated: use ``thinking``.
    public var maxThinkingTokens: Int?
    public var effort: EffortLevel?
    /// Makes the final result's `structured_output` conform to a JSON Schema.
    public var outputFormat: OutputFormat?
    /// Runs the main thread as this agent (from ``agents`` or settings).
    public var agent: String?
    /// Subagents the model can start with the Agent tool, by name.
    public var agents: [String: AgentDefinition] = [:]
    /// Custom plan-mode workflow instructions.
    public var planModeInstructions: String?

    // MARK: Limits

    public var maxTurns: Int?
    /// Stops the run with an `error_max_budget_usd` result past this cost.
    public var maxBudgetUsd: Double?
    /// An API-side token budget the model paces itself against.
    public var taskBudget: Int?

    // MARK: Sessions

    /// Continues the most recent conversation in ``cwd``.
    public var continueConversation = false
    /// A session id to resume.
    ///
    /// When a hook deferred the session's last tool call, the CLI reruns that
    /// call on resume. Set `extraArgs["await-initialize"] = .some(nil)` (Claude
    /// Code 2.1.261 or later; older versions exit on it) so that the CLI
    /// registers this session's hooks before the rerun.
    public var resume: String?
    /// The new session's id (a UUID).
    public var sessionId: String?
    /// With ``resume``: continues in a new session instead of the original.
    public var forkSession = false
    /// With ``resume``: loads the conversation only up to this message uuid.
    public var resumeSessionAt: String?
    /// With ``resumeSessionAt``: the prompt uuid of the turn the resume
    /// discards; the CLI refuses the resume if anything else would be lost.
    public var resumeDropsTurn: String?
    /// False keeps the session off disk: it cannot be resumed afterwards.
    public var persistSession = true
    /// Keeps a copy of the session's transcripts in a store of yours, and
    /// resumes from it: ``resume`` and ``continueConversation`` read the
    /// session from the store into a temporary config directory, for machines
    /// that do not have the local file. With ``continueConversation`` the
    /// store decides which session is the latest, and has to conform to
    /// ``SessionStoreListing``.
    ///
    /// Not combinable with ``enableFileCheckpointing``, whose backups stay on
    /// this machine, nor with ``persistSession`` off. With a transport of your
    /// own, transcripts are mirrored but nothing is restored.
    public var sessionStore: SessionStore?
    public var sessionStoreFlush: SessionStoreFlushMode = .batched
    /// The longest each read of ``sessionStore`` may take when resuming.
    public var sessionStoreLoadTimeout: Duration = .seconds(60)
    /// A title for a new session.
    public var title: String?
    /// Backs up files before edits so ``Query/rewindFiles(userMessageId:dryRun:)`` can restore them.
    public var enableFileCheckpointing = false

    // MARK: MCP

    /// MCP servers by key; the model sees their tools as `mcp__<key>__<tool>`.
    public var mcpServers: [String: McpServerConfig] = [:]
    /// How the ``mcpServers`` that the CLI runs or connects to reach it.
    /// ``OptionDelivery/initialize`` keeps their `env` and `headers` off the
    /// command line, and needs Claude Code 2.1.326 or later.
    public var mcpServersDelivery: OptionDelivery = .commandLine
    /// An MCP config file path or JSON string, passed to `--mcp-config` as
    /// given when ``mcpServers`` is empty.
    public var mcpConfig: String?
    /// Uses only the MCP servers given here, ignoring `.mcp.json`, settings and plugins.
    public var strictMcpConfig = false
    /// Answers MCP elicitation requests; without it they are declined.
    public var onElicitation: OnElicitation?

    // MARK: Environment

    /// The session's working directory. Nil is this process's.
    public var cwd: String?
    /// More directories the session may access.
    public var addDirs: [String] = []
    /// The `claude` executable; nil looks for it (see ``ClaudeCLI/locate(environment:)``).
    public var cliPath: String?
    /// Variables set in the CLI's environment, over the inherited ones.
    public var env: [String: String] = [:]
    /// Your app's identifier (e.g. `my-app/1.0.0`), sent on requests to the
    /// API. Sets `CLAUDE_AGENT_SDK_CLIENT_APP`, over a value in ``env``. It
    /// must be valid in an HTTP header: a character above U+00FF stops every request.
    public var clientApp: String?
    /// Drops inherited `CLAUDE*` and `ANTHROPIC_*` variables (except
    /// `CLAUDE_CONFIG_DIR`) before ``env`` is applied. A process started from
    /// inside a Claude Code session inherits that session's variables, which
    /// reach past the flags (its plugins, an API key instead of the login).
    public var stripsClaudeCodeEnvironment = false
    /// Settings files to load. Nil loads all (the CLI's default); `[]` loads none.
    public var settingSources: [SettingSource]?
    /// Extra settings layered over the files.
    public var settings: SettingsValue?
    /// How inline ``settings``, merged with ``sandbox``, reach the CLI. A
    /// settings file without ``sandbox`` always goes by its path.
    /// ``OptionDelivery/initialize`` needs Claude Code 2.1.327 or later.
    public var settingsDelivery: OptionDelivery = .commandLine
    /// Policy-tier settings from the host application.
    public var managedSettings: JSONValue?
    /// The trusted checkout ``cwd`` is a worktree of.
    public var projectConfigRoot: String?
    /// Bash sandboxing, merged key by key over the `sandbox` block of
    /// ``settings`` (or of `extraArgs["settings"]` when ``settings`` is nil).
    ///
    /// A value set here replaces the settings' one, except that the lists
    /// `filesystem.denyRead`, `filesystem.denyWrite`, `network.deniedDomains`,
    /// `credentials.files` and `credentials.envVars` are combined. The
    /// settings' `filesystem.disabled`, proxy ports, and `filesystem.allowRead`
    /// paths inside a `denyRead` set here are dropped where they would defeat
    /// limits set here. A settings file is read on this machine,
    /// relative to ``cwd``; one that cannot be loaded fails the connection
    /// with a ``CLIConnectionError``.
    public var sandbox: SandboxSettings?
    public var plugins: [SdkPluginConfig] = []
    /// Skills for the main session; also allows the Skill tool and, when
    /// ``settingSources`` is nil, loads user and project settings so skills are found.
    public var skills: SkillsOption?
    /// Flags passed to the CLI as `--key value` (`--key` for nil values).
    public var extraArgs: [String: String?] = [:]

    // MARK: Output

    /// Streams partial output as ``Message/streamEvent(_:)`` messages.
    public var includePartialMessages = false
    /// Emits hook lifecycle events as system messages.
    public var includeHookEvents = false
    /// Forwards subagents' text and thinking, not only their tool calls.
    public var forwardSubagentText = false
    /// Delivers prompts as written: no `@path` expansion, no slash commands.
    public var verbatimPrompts = false
    /// Emits a predicted next prompt after each turn.
    public var promptSuggestions = false
    /// Makes ``ClaudeSDKClient/receiveResponse()`` read past a result while
    /// background subagents are still running, through the turns Claude runs
    /// when they finish, until the CLI reports that it is idle. Such a
    /// response can hold several ``ResultMessage``s. Without this it stops at
    /// the first one, and disconnecting then loses the subagents' work.
    ///
    /// The wait also ends when you send another prompt after the answer to
    /// yours has arrived. It has no time limit while a background subagent or
    /// workflow runs; anything else that keeps the CLI busy between turns
    /// ends it after `CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS` (from ``env`` or
    /// the process environment; 10 minutes by default, 0 for no limit).
    /// Background shell commands are not waited for.
    ///
    /// Every prompt is then sent with a `uuid`, to match results to prompts.
    /// Needs Claude Code 2.1.284 or later; ``query(prompt:options:transport:)`` ignores it.
    public var waitsForBackgroundAgents = false
    /// Periodic progress summaries for running subagents.
    public var agentProgressSummaries = false
    /// Declares a per-task stop control, so an interrupt spares background tasks.
    public var perTaskStopAffordance = false
    /// Renders `request_user_dialog` dialogs; only kinds in ``supportedDialogKinds`` are sent.
    public var onUserDialog: OnUserDialog?
    public var supportedDialogKinds: [String] = []
    /// Called with each line the CLI writes to stderr.
    public var stderr: (@Sendable (String) -> Void)?
    /// Enables the CLI's debug logging.
    public var debug = false
    /// Writes the CLI's debug log to this file.
    public var debugFile: String?
    /// The longest stdout line accepted, in bytes; nil is unlimited.
    public var maxBufferSize: Int?

    public init() {}
}
