import ArgumentParser
import BranchLinkCore
import Darwin
import Foundation

struct Meta: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Store and retrieve branch metadata.")

    @OptionGroup var scope: ScopeOptions
    @Flag(help: "Read metadata for the last branch merged into the current branch.") var lastBranch = false
    @Argument(help: "Metadata key.") var key: String?
    @Argument(help: "Value to store.") var value: String?
    @Flag(help: "List all entries as key=value.") var list = false
    @Flag(help: "List all entries in JSON format.") var json = false
    @Option(help: "Remove the given key.") var unset: String?
    @Flag(help: "Remove all metadata entries.") var clear = false

    func validate() throws {
        let operations = [key != nil, list, json, unset != nil, clear]
        guard operations.filter({ $0 }).count == 1, key != nil || value == nil else {
            throw ValidationError("Specify a key and optional value, or one of --list, --json, --unset <key>, and --clear.")
        }
        if lastBranch && (value != nil || unset != nil || clear) {
            throw ValidationError("--last-branch can only be used to read metadata.")
        }
        if let key = key ?? unset {
            let disallowed = CharacterSet(charactersIn: "=").union(.controlCharacters).union(.newlines)
            guard !key.isEmpty, key.rangeOfCharacter(from: disallowed) == nil else {
                throw ValidationError("A metadata key must be non-empty and cannot contain '=', newlines, or control characters.")
            }
        }
    }

    func run() throws {
        let branchlink = BranchLink()
        if let key, let value {
            try branchlink.changeMetadata(scope: scope.scope, change: .set(key, value))
        } else if let unset {
            try branchlink.changeMetadata(scope: scope.scope, change: .unset(unset))
        } else if clear {
            try branchlink.changeMetadata(scope: scope.scope, change: .clear)
        } else {
            let entries = try branchlink.metadata(scope: scope.scope, lastBranch: lastBranch)
            if let key {
                guard let value = entries[key] else { throw BranchLinkError.missing("Metadata key not found.") }
                try write(value + "\n")
            } else if json {
                try Console(json: true, noInteractive: true).show(entries, text: "")
            } else {
                let lines = entries.keys.sorted().map { "\($0)=\(entries[$0, default: ""])\n" }
                try write(lines.joined())
            }
        }
    }

    private func write(_ text: String) throws {
        let output = isatty(STDOUT_FILENO) == 1 ? Console.terminalSafe(text) : text
        try FileHandle.standardOutput.write(contentsOf: Data(output.utf8))
    }
}
