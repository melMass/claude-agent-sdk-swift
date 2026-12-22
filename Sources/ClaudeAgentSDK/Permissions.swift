import Foundation

/// How tool calls are approved for a session.
public struct PermissionMode: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    /// Standard behavior: dangerous operations go to ``ClaudeAgentOptions/canUseTool``.
    public static let `default`: PermissionMode = "default"
    /// File edits are accepted without asking.
    public static let acceptEdits: PermissionMode = "acceptEdits"
    /// Planning only: no tool that changes anything runs.
    public static let plan: PermissionMode = "plan"
    /// Every permission check is skipped (except explicit deny rules).
    public static let bypassPermissions: PermissionMode = "bypassPermissions"
    /// Nothing prompts; anything not pre-approved is denied.
    public static let dontAsk: PermissionMode = "dontAsk"
    /// A model classifier approves or denies each call, asking when it cannot decide.
    public static let auto: PermissionMode = "auto"
}

/// What a permission rule does to matching tool calls.
public enum PermissionBehavior: String, Sendable, Hashable, Codable {
    case allow, deny, ask
}

/// Where a permission update is saved.
public enum PermissionUpdateDestination: String, Sendable, Hashable, Codable {
    case userSettings, projectSettings, localSettings, session, cliArg
}

/// A permission rule: a tool name and, optionally, a specifier such as a
/// command pattern (`Bash` + `git status`).
public struct PermissionRuleValue: Sendable, Hashable {
    public var toolName: String
    /// What the rule matches within the tool, e.g. `npm test` for Bash. Nil covers every use of the tool.
    public var ruleContent: String?

    public init(toolName: String, ruleContent: String? = nil) {
        self.toolName = toolName
        self.ruleContent = ruleContent
    }
}

/// A change to the session's permission rules, as the CLI suggests it in a
/// permission request or as a callback returns it to apply.
public struct PermissionUpdate: Sendable, Hashable {
    /// The kind of update.
    public enum Kind: String, Sendable, Hashable {
        case addRules, replaceRules, removeRules, setMode, addDirectories, removeDirectories
    }

    public var type: Kind
    public var rules: [PermissionRuleValue]?
    public var behavior: PermissionBehavior?
    public var mode: PermissionMode?
    public var directories: [String]?
    /// Where the update applies and is kept. Nil is sent as `session`.
    public var destination: PermissionUpdateDestination?

    public init(
        type: Kind, rules: [PermissionRuleValue]? = nil, behavior: PermissionBehavior? = nil,
        mode: PermissionMode? = nil, directories: [String]? = nil, destination: PermissionUpdateDestination? = nil
    ) {
        self.type = type
        self.rules = rules
        self.behavior = behavior
        self.mode = mode
        self.directories = directories
        self.destination = destination
    }

    /// Adds rules with `behavior` at `destination`.
    public static func addRules(
        _ rules: [PermissionRuleValue], behavior: PermissionBehavior, destination: PermissionUpdateDestination = .session
    ) -> PermissionUpdate {
        PermissionUpdate(type: .addRules, rules: rules, behavior: behavior, destination: destination)
    }

    /// Switches the permission mode.
    public static func setMode(_ mode: PermissionMode, destination: PermissionUpdateDestination = .session) -> PermissionUpdate {
        PermissionUpdate(type: .setMode, mode: mode, destination: destination)
    }

    /// Grants access to more directories.
    public static func addDirectories(_ directories: [String], destination: PermissionUpdateDestination = .session) -> PermissionUpdate {
        PermissionUpdate(type: .addDirectories, directories: directories, destination: destination)
    }

    /// The name of a field this kind of update needs and lacks. The CLI
    /// rejects such an update, and with it every other one of the same response.
    var missingField: String? {
        switch type {
        case .addRules, .replaceRules, .removeRules: rules == nil ? "rules" : behavior == nil ? "behavior" : nil
        case .setMode: mode == nil ? "mode" : nil
        case .addDirectories, .removeDirectories: directories == nil ? "directories" : nil
        }
    }

    /// The wire form: only the fields that belong to this kind of update.
    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "type": .string(type.rawValue), "destination": .string((destination ?? .session).rawValue),
        ]
        switch type {
        case .addRules, .replaceRules, .removeRules:
            object.set("rules", rules.map { rules in
                .array(rules.map { rule in
                    // The CLI rejects a null `ruleContent`; a rule for the whole tool leaves it out.
                    var wire: [String: JSONValue] = ["toolName": .string(rule.toolName)]
                    wire.set("ruleContent", rule.ruleContent.map(JSONValue.string))
                    return .object(wire)
                })
            })
            object.set("behavior", behavior.map { .string($0.rawValue) })
        case .setMode:
            object.set("mode", mode.map { .string($0.rawValue) })
        case .addDirectories, .removeDirectories:
            object.set("directories", directories.map(JSONValue.init))
        }
        return .object(object)
    }

    /// Reads the wire form; nil when `type` is missing or unknown.
    public init?(json: JSONValue) {
        guard let kind = json["type"]?.string.flatMap(Kind.init(rawValue:)) else { return nil }
        self.init(
            type: kind,
            rules: json["rules"]?.array?.compactMap { rule in
                rule["toolName"]?.string.map { PermissionRuleValue(toolName: $0, ruleContent: rule["ruleContent"]?.string) }
            },
            behavior: json["behavior"]?.string.flatMap(PermissionBehavior.init(rawValue:)),
            mode: json["mode"]?.string.map(PermissionMode.init(rawValue:)),
            directories: json["directories"]?.array?.compactMap(\.string),
            destination: json["destination"]?.string.flatMap(PermissionUpdateDestination.init(rawValue:))
        )
    }
}

/// What the CLI says about a tool call it asks permission for.
public struct ToolPermissionContext: Sendable {
    /// Rule changes that would stop the CLI asking again, e.g. for an
    /// "always allow" button; return them as `updatedPermissions` to apply.
    public var suggestions: [PermissionUpdate]
    /// The `tool_use` block's id; always present on current CLIs.
    public var toolUseId: String?
    /// Set when the call comes from inside a subagent.
    public var agentId: String?
    /// The path that triggered the request, e.g. a command reaching outside the allowed directories.
    public var blockedPath: String?
    /// Why the request was raised, e.g. a PreToolUse hook's `ask` reason.
    public var decisionReason: String?
    /// The full prompt sentence, e.g. "Claude wants to read foo.txt".
    public var title: String?
    /// A short noun phrase for the action, e.g. "Read file".
    public var displayName: String?
    /// A subtitle for the permission UI.
    public var description: String?
    /// For `mcp__*` tools: the server's name and where it was configured (`sdk` for in-process servers).
    public var mcpServer: (name: String, source: String)?
    /// Auto mode's safety check did not run for this call: show it to a
    /// person, with ``decisionReason`` and the fact that nothing checked it.
    /// Allowing it covers this call only; the CLI drops any `updatedPermissions`.
    /// See ``ClaudeAgentOptions/asksWhenAutoModeCannotCheck``.
    public var autoModeUnchecked: Bool
    /// One stray keystroke must not approve this call: do not preselect the approving choice.
    public var defaultsToNo: Bool
    /// Claude does not wait for the answer.
    public var isNonBlocking: Bool
    /// The control request's id.
    public var requestId: String
    /// The whole request as the CLI sent it.
    public var raw: JSONValue

    init(request: JSONValue, requestId: String) {
        suggestions = request["permission_suggestions"]?.array?.compactMap(PermissionUpdate.init(json:)) ?? []
        toolUseId = request["tool_use_id"]?.string
        agentId = request["agent_id"]?.string
        blockedPath = request["blocked_path"]?.string
        decisionReason = request["decision_reason"]?.string
        title = request["title"]?.string
        displayName = request["display_name"]?.string
        description = request["description"]?.string
        if let server = request["mcp_server"], let name = server["name"]?.string {
            mcpServer = (name, server["source"]?.string ?? "")
        }
        autoModeUnchecked = request["auto_mode_unchecked"]?.bool == true
        defaultsToNo = request["default_to_no"]?.bool == true
        isNonBlocking = request["non_blocking"]?.bool == true
        self.requestId = requestId
        raw = request
    }
}

/// The answer to a permission request.
public enum PermissionResult: Sendable, Hashable {
    /// Runs the tool, with `updatedInput` in place of the model's input when
    /// given, and applies `updatedPermissions` when given. If one of the
    /// updates lacks a field its type needs, none are sent and a warning is logged.
    case allow(updatedInput: JSONValue? = nil, updatedPermissions: [PermissionUpdate]? = nil)
    /// Refuses the call; the model reads `message`, or a sentence naming the
    /// tool when it is blank. `interrupt` also ends the turn.
    case deny(message: String = "", interrupt: Bool = false)

    /// Allows the call unchanged.
    public static var allow: PermissionResult { .allow() }

    func json(toolName: String, originalInput: JSONValue) -> JSONValue {
        switch self {
        case let .allow(updatedInput, updatedPermissions):
            var object: [String: JSONValue] = ["behavior": "allow", "updatedInput": updatedInput ?? originalInput]
            // All together or not at all: the incomplete one may be a restriction the others were meant to come with.
            if let incomplete = updatedPermissions?.first(where: { $0.missingField != nil }), let field = incomplete.missingField {
                logWarning("""
                    canUseTool allowed \(toolName), but none of its permission updates were applied: \
                    a \(incomplete.type.rawValue) update has no \(field).
                    """)
            } else {
                object.set("updatedPermissions", updatedPermissions.map { .array($0.map(\.json)) })
            }
            return .object(object)
        case let .deny(message, interrupt):
            // The message can become an error tool result, and the API refuses one with empty content.
            let blank = message.allSatisfy(\.isWhitespace)
            var object: [String: JSONValue] = [
                "behavior": "deny", "message": .string(blank ? "Permission to use \(toolName) has been denied." : message),
            ]
            if interrupt { object["interrupt"] = true }
            return .object(object)
        }
    }
}

/// Decides whether a tool call may run: called with the tool's name, its
/// input and the CLI's context whenever the permission rules would prompt.
public typealias CanUseTool = @Sendable (_ toolName: String, _ input: JSONValue, _ context: ToolPermissionContext) async throws
    -> PermissionResult
