import Foundation

/// The certificate the sandbox's network proxy terminates TLS with. Leave
/// both paths nil to have the sandbox generate one for the session.
public struct SandboxTLSTerminateConfig: Sendable, Hashable {
    public var caCertPath: String?
    public var caKeyPath: String?

    public init(caCertPath: String? = nil, caKeyPath: String? = nil) {
        self.caCertPath = caCertPath
        self.caKeyPath = caKeyPath
    }

    var json: JSONValue {
        var object: [String: JSONValue] = [:]
        object.set("caCertPath", caCertPath.map(JSONValue.string))
        object.set("caKeyPath", caKeyPath.map(JSONValue.string))
        return .object(object)
    }
}

/// What sandboxed commands may read and write.
public struct SandboxFilesystemConfig: Sendable, Hashable {
    /// More writable paths, besides those of Edit allow rules.
    public var allowWrite: [String]?
    /// Paths that may not be written, besides those of Edit deny rules.
    public var denyWrite: [String]?
    /// Paths that may not be read, besides those of Read deny rules.
    public var denyRead: [String]?
    /// Paths inside ``denyRead`` that may be read again.
    public var allowRead: [String]?
    /// In managed settings: uses only the managed ``allowRead`` paths.
    public var allowManagedReadPathsOnly: Bool?
    /// Turns filesystem isolation off and keeps network isolation (macOS and
    /// Linux). This also drops ``denyRead`` and the credential file entries.
    public var disabled: Bool?

    public init(
        allowWrite: [String]? = nil, denyWrite: [String]? = nil, denyRead: [String]? = nil, allowRead: [String]? = nil,
        allowManagedReadPathsOnly: Bool? = nil, disabled: Bool? = nil
    ) {
        self.allowWrite = allowWrite
        self.denyWrite = denyWrite
        self.denyRead = denyRead
        self.allowRead = allowRead
        self.allowManagedReadPathsOnly = allowManagedReadPathsOnly
        self.disabled = disabled
    }

    var json: JSONValue {
        var object: [String: JSONValue] = [:]
        object.set("allowWrite", allowWrite.map(JSONValue.init))
        object.set("denyWrite", denyWrite.map(JSONValue.init))
        object.set("denyRead", denyRead.map(JSONValue.init))
        object.set("allowRead", allowRead.map(JSONValue.init))
        object.set("allowManagedReadPathsOnly", allowManagedReadPathsOnly.map(JSONValue.bool))
        object.set("disabled", disabled.map(JSONValue.bool))
        return .object(object)
    }
}

/// How a credential is kept from sandboxed commands.
public struct SandboxCredentialProtection: Sendable, Hashable {
    /// What to do when ``extract`` matches nothing.
    public enum NoMatch: String, Sendable, Hashable {
        /// Leaves the credential readable, with a warning (the default).
        case warn
        case deny
        /// Stops at sandbox setup.
        case error
    }

    var mode: String
    /// A regex whose first group marks each value to mask, instead of the whole credential.
    var extract: String?
    var onExtractNoMatch: NoMatch?
    var decodesJWT = false
    var maskClaims: [String]?
    var maskDuplicates: Bool?
    var injectHosts: [String]?

    /// The file cannot be read, or the variable is unset.
    public static let deny = SandboxCredentialProtection(mode: "deny")

    /// Commands see a placeholder that the proxy swaps for the real value on
    /// the way out. For files on macOS this works like ``deny``.
    ///
    /// - Parameters:
    ///   - extract: A regex whose first group marks each value to mask, instead of the whole credential.
    ///   - decodesJWT: Masks JSON Web Tokens; `maskClaims` then names claims to mask instead of the whole token.
    ///   - maskDuplicates: For files: also masks copies of each value elsewhere in the file.
    ///   - injectHosts: The hosts the real value is sent to.
    public static func mask(
        extract: String? = nil, onExtractNoMatch: NoMatch? = nil, decodesJWT: Bool = false, maskClaims: [String]? = nil,
        maskDuplicates: Bool? = nil, injectHosts: [String]? = nil
    ) -> SandboxCredentialProtection {
        SandboxCredentialProtection(
            mode: "mask", extract: extract, onExtractNoMatch: onExtractNoMatch, decodesJWT: decodesJWT,
            maskClaims: maskClaims, maskDuplicates: maskDuplicates, injectHosts: injectHosts)
    }

    func json(_ key: String, _ value: String) -> JSONValue {
        var object: [String: JSONValue] = [key: .string(value), "mode": .string(mode)]
        object.set("extract", extract.map(JSONValue.string))
        object.set("onExtractNoMatch", onExtractNoMatch.map { .string($0.rawValue) })
        if decodesJWT { object["decode"] = "jwt" }
        object.set("maskClaims", maskClaims.map(JSONValue.init))
        object.set("maskDuplicates", maskDuplicates.map(JSONValue.bool))
        object.set("injectHosts", injectHosts.map(JSONValue.init))
        return .object(object)
    }
}

/// Masked environment variables that together hold one AWS credential.
public struct SandboxAWSPair: Sendable, Hashable {
    public var accessKeyIdVar: String
    public var secretAccessKeyVar: String
    public var sessionTokenVar: String?

    public init(accessKeyIdVar: String, secretAccessKeyVar: String, sessionTokenVar: String? = nil) {
        self.accessKeyIdVar = accessKeyIdVar
        self.secretAccessKeyVar = secretAccessKeyVar
        self.sessionTokenVar = sessionTokenVar
    }

    var json: JSONValue {
        var object: [String: JSONValue] = [
            "accessKeyIdVar": .string(accessKeyIdVar), "secretAccessKeyVar": .string(secretAccessKeyVar),
        ]
        object.set("sessionTokenVar", sessionTokenVar.map(JSONValue.string))
        return .object(object)
    }
}

/// What happens to AWS requests the proxy cannot sign again. Each is refused by default.
public struct SandboxSigV4Config: Sendable, Hashable {
    public enum Handling: String, Sendable, Hashable {
        case deny
        /// Forwards the request without signing it again.
        case passthrough
    }

    /// Streaming uploads with per-chunk signatures.
    public var streaming: Handling?
    public var presigned: Handling?
    /// SigV4A asymmetric signatures.
    public var sigv4a: Handling?

    public init(streaming: Handling? = nil, presigned: Handling? = nil, sigv4a: Handling? = nil) {
        self.streaming = streaming
        self.presigned = presigned
        self.sigv4a = sigv4a
    }

    var json: JSONValue {
        var object: [String: JSONValue] = [:]
        object.set("streaming", streaming.map { .string($0.rawValue) })
        object.set("presigned", presigned.map { .string($0.rawValue) })
        object.set("sigv4a", sigv4a.map { .string($0.rawValue) })
        return .object(object)
    }
}

/// Credentials to hide from sandboxed commands.
public struct SandboxCredentialsConfig: Sendable, Hashable {
    /// Credential files or directories, by path.
    public var files: [String: SandboxCredentialProtection]?
    /// Environment variables, by name.
    public var envVars: [String: SandboxCredentialProtection]?
    /// Allows the real value to be sent over plain HTTP.
    public var allowPlaintextInject: Bool?
    /// AWS credentials held in variables other than the standard ones.
    public var awsPairs: [SandboxAWSPair]?
    public var sigv4: SandboxSigV4Config?

    public init(
        files: [String: SandboxCredentialProtection]? = nil, envVars: [String: SandboxCredentialProtection]? = nil,
        allowPlaintextInject: Bool? = nil, awsPairs: [SandboxAWSPair]? = nil, sigv4: SandboxSigV4Config? = nil
    ) {
        self.files = files
        self.envVars = envVars
        self.allowPlaintextInject = allowPlaintextInject
        self.awsPairs = awsPairs
        self.sigv4 = sigv4
    }

    var json: JSONValue {
        func entries(_ protections: [String: SandboxCredentialProtection], _ key: String) -> JSONValue {
            .array(protections.sorted { $0.key < $1.key }.map { $0.value.json(key, $0.key) })
        }
        var object: [String: JSONValue] = [:]
        object.set("files", files.map { entries($0, "path") })
        object.set("envVars", envVars.map { entries($0, "name") })
        object.set("allowPlaintextInject", allowPlaintextInject.map(JSONValue.bool))
        object.set("awsPairs", awsPairs.map { .array($0.map(\.json)) })
        object.set("sigv4", sigv4?.json)
        return .object(object)
    }
}

/// A ripgrep command to use in place of the CLI's own.
public struct SandboxRipgrepConfig: Sendable, Hashable {
    public var command: String
    public var args: [String]?

    public init(command: String, args: [String]? = nil) {
        self.command = command
        self.args = args
    }

    var json: JSONValue {
        var object: [String: JSONValue] = ["command": .string(command)]
        object.set("args", args.map(JSONValue.init))
        return .object(object)
    }
}
