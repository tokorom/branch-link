import ArgumentParser
import BranchLinkCore
import Foundation

struct Sync: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Refresh saved snapshots using their issue providers.")
    @OptionGroup var scope: ScopeOptions
    @OptionGroup var target: BranchOptions
    @OptionGroup var terminal: TerminalOptions
    @Flag(help: "Refresh all saved issues in the repository.") var all = false
    @Flag(help: "Refresh all saved issues across stored repositories.") var allRepos = false
    @Flag(help: "Fetch comments along with issue bodies.") var comments = false
    @Flag(help: "List the snapshots that would be refreshed.") var dryRun = false
    @Option(help: "Filter by github or asana.") var provider: Provider?
    @Flag(help: "Disable API access. Requires --dry-run.") var offline = false

    func validate() throws {
        if [target.branch != nil, all, allRepos].filter({ $0 }).count > 1 {
            throw ValidationError("--branch, --all, and --all-repos are mutually exclusive.")
        }
        if allRepos && scope.repo != nil { throw ValidationError("--all-repos excludes --repo.") }
        if offline && !dryRun { throw ValidationError("Offline sync requires --dry-run.") }
    }

    func run() async throws {
        let console = terminal.console(command: "sync")
        var options = SyncOptions(scope: scope.scope)
        options.branch = target.branch
        options.all = all
        options.allRepositories = allRepos
        options.comments = comments
        options.provider = provider
        options.dryRun = dryRun
        let result = try await BranchLink().sync(options)
        let failures = result.filter { $0.exitCode != nil }
        if !failures.isEmpty {
            var details: [String: String] = [:]
            for failure in failures {
                details["\(failure.repositoryId) \(failure.issueKey)"] = failure.message
            }
            let successes = result.count - failures.count
            details["updated"] = String(successes)
            let codes = Set(failures.compactMap(\.exitCode))
            let exit: Int32 = successes > 0 ? 8 : (codes.count == 1 ? codes.first ?? 1 : 1)
            throw BranchLinkError(exit, "sync_failed", "Updated \(successes) issue(s). \(failures.count) failed.",
                                  details: details)
        }
        try console.show(result, text: result.map { "\($0.status)\t\($0.repositoryId)\t\($0.url.absoluteString)" }.joined(separator: "\n"))
    }
}

struct Edit: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Edit a saved Markdown snapshot with a local editor.")
    @OptionGroup var scope: ScopeOptions
    @OptionGroup var target: BranchOptions
    @OptionGroup var terminal: TerminalOptions
    @Option(help: "Editor executable and arguments. Defaults to VISUAL or EDITOR.") var editor: String?

    func run() throws {
        let console = terminal.console(command: "edit")
        let environment = ProcessInfo.processInfo.environment
        guard let command = editor ?? environment["VISUAL"].flatMap({ $0.isEmpty ? nil : $0 }) ?? environment["EDITOR"] else {
            throw BranchLinkError.input("Set VISUAL or EDITOR, or pass --editor.")
        }
        let arguments = try editorArguments(command)
        let app = BranchLink()
        let saved = try app.savedIssues(scope: scope.scope, branch: target.branch).issues
        let selected = try console.choose(saved, label: "Choose an issue to edit: ", name: { $0.issue.title })
        try app.edit(selected, editor: arguments)
        try console.show(["path": selected.path], text: selected.path)
    }
}

// Interpret quoting and whitespace only. Arguments are never passed through a shell.
private func editorArguments(_ command: String) throws -> [String] {
    var arguments: [String] = []
    var argument = ""
    var quote: Character?
    var escaped = false
    var started = false
    for character in command {
        if escaped {
            argument.append(character)
            escaped = false
        } else if character == "\\" && quote != "'" {
            escaped = true
            started = true
        } else if let active = quote {
            if character == active { quote = nil }
            else { argument.append(character) }
        } else if character == "'" || character == "\"" {
            quote = character
            started = true
        } else if character.isWhitespace {
            if started {
                arguments.append(argument)
                argument = ""
                started = false
            }
        } else {
            argument.append(character)
            started = true
        }
    }
    guard quote == nil, !escaped else { throw BranchLinkError.input("Invalid editor quoting.") }
    if started { arguments.append(argument) }
    guard let executable = arguments.first, !executable.isEmpty, !executable.hasPrefix("-"),
          arguments.allSatisfy({ !$0.utf8.contains(0) }) else {
        throw BranchLinkError.input("Specify an editor executable.")
    }
    return arguments
}
