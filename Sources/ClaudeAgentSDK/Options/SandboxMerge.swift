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

        // Traffic sent to the settings' own proxy would skip the option's domain lists.
        if let network = option["network"], network["allowedDomains"] != nil
            || network["deniedDomains"]?.array?.isEmpty == false || network["strictAllowlist"]?.bool == true
        {
            for port in ["httpProxyPort", "socksProxyPort"] where network[port] == nil { merged["network"]?[port] = nil }
        }
        return .object(merged)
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
