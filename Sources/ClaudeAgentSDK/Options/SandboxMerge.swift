import Foundation

/// Merges ``ClaudeAgentOptions/sandbox`` over the `sandbox` block of the
/// settings: the CLI reads one `--settings` value, so both travel in it.
enum SandboxMerge {
    /// Lists, by dotted path, that hold the settings' entries and then the
    /// option's. The option replaces every other list, since combining an
    /// allow-list would allow more than the option chose.
    private static let combinedLists: Set<String> = [
        "filesystem.denyRead", "filesystem.denyWrite", "network.deniedDomains", "credentials.files", "credentials.envVars",
    ]
    /// Objects the option replaces whole: each describes one command, or one
    /// certificate and key pair, whose halves must come from the same place.
    private static let replacedWhole: Set<String> = ["ripgrep", "network.tlsTerminate"]

    static func merge(settings base: JSONValue?, option: JSONValue) -> JSONValue {
        let option = withoutNulls(option).object ?? [:]
        var merged = mergeObjects(base?.object ?? [:], option, path: "")

        // `disabled: true` from the settings would turn off filesystem
        // isolation, and with it the limits the option sets.
        let limitsFiles = option["filesystem"] != nil || option["credentials"]?["files"]?.array?.isEmpty == false
        if limitsFiles, option["filesystem"]?["disabled"] == nil, merged["filesystem"]?["disabled"]?.bool == true {
            merged["filesystem"]?["disabled"] = nil
        }

        // A path the option denies stays denied, whatever the settings read again inside it.
        if let denied = option["filesystem"]?["denyRead"]?.array?.compactMap(\.string), option["filesystem"]?["allowRead"] == nil,
           let allowed = merged["filesystem"]?["allowRead"]?.array
        {
            merged["filesystem"]?["allowRead"] = .array(allowed.filter { entry in
                entry.string.map { path in !denied.contains { reopens(path, $0) } } ?? true
            })
        }
        // Of two entries for one credential, the one that denies it counts.
        for (list, name) in [("files", "path"), ("envVars", "name")] {
            guard let entries = merged["credentials"]?[list]?.array else { continue }
            let denied = Set(entries.filter { $0["mode"] == "deny" }.compactMap { $0[name]?.string })
            merged["credentials"]?[list] = .array(entries.filter { $0["mode"] == "deny" || !denied.contains($0[name]?.string ?? "") })
        }

        // Traffic sent to the settings' own proxy would skip the option's domain lists.
        if let network = option["network"], network["allowedDomains"] != nil
            || network["deniedDomains"]?.array?.isEmpty == false || network["strictAllowlist"]?.bool == true
        {
            for port in ["httpProxyPort", "socksProxyPort"] where network[port] == nil { merged["network"]?[port] = nil }
        }
        return .object(merged)
    }

    /// Whether reading `allowed` would reach into `denied`. A path with a
    /// wildcard counts as the folder before it, which may also hold the denied path.
    private static func reopens(_ allowed: String, _ denied: String) -> Bool {
        func folder(_ path: String) -> (path: String, hasWildcard: Bool) {
            var path = path.hasSuffix("/**") ? String(path.dropLast(3)) : path
            var hasWildcard = false
            if let wildcard = path.firstIndex(where: { "*?[{".contains($0) }) {
                hasWildcard = true
                path = path[..<wildcard].lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
            }
            if path == "~" || path.hasPrefix("~/") { path = NSHomeDirectory() + path.dropFirst() }
            return (path.isEmpty ? "/" : URL(fileURLWithPath: path).standardizedFileURL.path, hasWildcard)
        }
        func contains(_ outer: String, _ inner: String) -> Bool { inner == outer || inner.hasPrefix(outer == "/" ? "/" : outer + "/") }
        let (inner, isPattern) = folder(allowed)
        let outer = folder(denied).path
        return contains(outer, inner) || (isPattern && contains(inner, outer))
    }

    private static func mergeObjects(
        _ base: [String: JSONValue], _ option: [String: JSONValue], path: String
    ) -> [String: JSONValue] {
        var merged = base
        for (key, value) in option {
            let keyPath = path.isEmpty ? key : "\(path).\(key)"
            switch (merged[key], value) {
            case let (.array(existing)?, .array(added)) where combinedLists.contains(keyPath):
                merged[key] = .array(combine(existing, added))
            case let (.object(existing)?, .object(added)) where !replacedWhole.contains(keyPath):
                merged[key] = .object(mergeObjects(existing, added, path: keyPath))
            default:
                merged[key] = value
            }
        }
        return merged
    }

    /// `base` then `added`, with repeated strings dropped; other entries are all kept.
    private static func combine(_ base: [JSONValue], _ added: [JSONValue]) -> [JSONValue] {
        var seen: Set<String> = []
        return (base + added).filter { entry in entry.string.map { seen.insert($0).inserted } ?? true }
    }

    /// Null means "not set" at any depth of the option.
    private static func withoutNulls(_ value: JSONValue) -> JSONValue {
        switch value {
        case let .object(object): .object(object.filter { !$0.value.isNull }.mapValues(withoutNulls))
        case let .array(items): .array(items.filter { !$0.isNull }.map(withoutNulls))
        default: value
        }
    }
}
