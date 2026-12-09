import Foundation

public enum Settings {
    static let defaultDataDirectory = "~/.branchlink"

    public static let defaults: [String: String] = [
        "storage.path": defaultDataDirectory,
        "branch.base": "HEAD",
        "branch.language": "en",
        "branch.maxLength": "60",
        "branch.candidates": "3",
        "branch.includeIssueId": "true",
        "branch.prefixes": "feature,fix,refactor,chore",
        "branch.autoSwitch": "true",
        "issue.fetchComments": "false",
        "ai.provider": "apple",
    ]

    public static func validate(_ key: String, _ value: String, local: Bool) throws {
        let valid: Bool
        switch key {
        case "storage.path": valid = !local && !value.trimmed.isEmpty
        case "branch.maxLength", "branch.candidates": valid = Int(value).map { $0 > 0 } ?? false
        case "branch.includeIssueId", "branch.autoSwitch", "issue.fetchComments": valid = Bool(value) != nil
        case "ai.provider": valid = value == "apple"
        case "branch.base", "branch.language": valid = !value.trimmed.isEmpty
        case "branch.prefixes": valid = !value.split(separator: ",", omittingEmptySubsequences: false)
            .contains(where: { String($0).trimmed.isEmpty })
        default: throw BranchLinkError.input("Unknown configuration key.")
        }
        guard valid, !value.utf8.contains(0), !value.contains("\n"), !value.contains("\r") else {
            throw BranchLinkError.input("Invalid value or scope for \(key).")
        }
    }
}

struct LocalSettings: Codable {
    let schemaVersion = 1
    var settings: [String: String] = [:]
    var clones: [CloneEntry] = []

    enum CodingKeys: CodingKey { case schemaVersion, settings, clones }
}

struct CloneEntry: Codable, Equatable, Sendable {
    let id: String
    let commonDir: String
    var paths: [String]
}

struct LocalRegistry: Sendable {
    let files: FileStore
    private static let filename = "config.json"

    func load(recover: Bool = true) throws -> LocalSettings {
        guard FileManager.default.fileExists(atPath: files.root.path) else { return LocalSettings() }
        return try files.access(recover: recover) { try read() }
    }

    func change(lockHeld: Bool = false, _ update: (inout LocalSettings) throws -> Void) throws {
        func save() throws {
            var record = try read()
            try update(&record)
            try files.commit([Self.filename: FileStore.jsonData(record)])
        }
        if lockHeld { try save() }
        else { try files.access(create: true, save) }
    }

    func read() throws -> LocalSettings {
        if let version = try files.json(SchemaVersion.self, at: Self.filename), version.schemaVersion != 1 {
            throw BranchLinkError.storage("Unsupported local settings schema.")
        }
        return try files.json(LocalSettings.self, at: Self.filename) ?? LocalSettings()
    }
}
