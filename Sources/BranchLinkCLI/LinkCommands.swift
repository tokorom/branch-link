import ArgumentParser
import BranchLinkCore
import Foundation

struct Initialize: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "init", abstract: "Initialize or reuse a BranchLink data directory.")
    @OptionGroup var data: DataOptions
    @OptionGroup var terminal: TerminalOptions
    @Flag(help: "Initialize a Git repository in the data directory.") var git = false

    func run() throws {
        let console = terminal.console(command: "init")
        let path = try data.dataDir ?? console.prompt("Data directory: ")
        guard !path.isEmpty else { throw BranchLinkError.input("Specify a data directory with --data-dir.") }
        let saved = try BranchLink().initialize(path: path, git: git)
        try console.show(["dataDirectory": saved], text: saved)
    }
}

struct Link: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Save an issue and link it to an existing or new branch.")
    @Argument(help: "GitHub issue or Asana task HTTPS URL.") var url: String
    @OptionGroup var scope: ScopeOptions
    @OptionGroup var target: BranchOptions
    @OptionGroup var terminal: TerminalOptions
    @Flag(name: .shortAndLong, help: "Create a new local branch.") var create = false
    @Option(help: "Base ref for a new branch.") var base: String?
    @Option(help: "Prefix for generated branch names.") var prefix: String?
    @Option(help: "Number of branch name candidates.") var candidates: Int?
    @Flag(help: "Disable on-device AI naming.") var noAI = false
    @Flag(help: "Keep the current branch after creating a new one.") var noSwitch = false
    @Option(help: "Retrieval source: auto, api, manual, cache.") var source: IssueSource = .auto
    @Option(help: "Title for a manually supplied issue.") var title: String?
    @Option(help: "UTF-8 body file for a manually supplied issue.") var bodyFile: String?
    @Flag(help: "Read Issue JSON v1 from stdin.") var stdin = false
    @Flag(help: "Also fetch comments.") var comments = false
    @Flag(help: "Replace the branch's current issue links after confirmation.") var replace = false
    @Flag(help: "Accept the first candidate and confirm requested changes.") var yes = false
    @Flag(help: "Show the plan without writing data or changing Git.") var dryRun = false
    @Flag(help: "Disallow network issue retrieval.") var offline = false

    func validate() throws {
        if !create, base != nil || prefix != nil || candidates != nil || noAI || noSwitch {
            throw ValidationError("--base, --prefix, --candidates, --no-ai, and --no-switch require --create.")
        }
        if let candidates, candidates < 1 { throw ValidationError("--candidates requires a positive count.") }
        if stdin && (title != nil || bodyFile != nil) { throw ValidationError("--stdin excludes --title and --body-file.") }
        if source != .manual && (stdin || title != nil || bodyFile != nil) {
            throw ValidationError("Manual input options require --source manual.")
        }
        if source == .manual && !stdin && (title == nil || bodyFile == nil) {
            throw ValidationError("--source manual requires --stdin or both --title and --body-file.")
        }
    }

    func run() async throws {
        let console = terminal.console(command: "link")
        if create && target.branch == nil && !yes && !console.interactive {
            throw BranchLinkError.input("Non-interactive creation requires --branch or --yes.")
        }
        let reference = try IssueReference(url)
        let snapshot: IssueSnapshot?
        if stdin {
            snapshot = try ManualIssue.snapshot(from: inputData(.standardInput), for: reference)
        } else if let title, let bodyFile {
            let data: Data
            do {
                let path = (bodyFile as NSString).expandingTildeInPath
                let handle = try FileHandle(forReadingFrom: URL(filePath: path))
                defer { try? handle.close() }
                data = try inputData(handle)
            } catch let error as BranchLinkError { throw error }
            catch { throw BranchLinkError.input("Cannot read --body-file.") }
            guard let body = String(data: data, encoding: .utf8) else { throw BranchLinkError.input("The body file must be UTF-8.") }
            snapshot = try ManualIssue.snapshot(title: title, body: body, for: reference)
        } else {
            snapshot = nil
        }

        var options = LinkOptions(scope: scope.scope, reference: reference, source: source, manual: snapshot)
        if create { options.target = .create(target.branch) }
        else if let branch = target.branch { options.target = .existing(branch) }
        else if !console.interactive || yes { options.target = .current }
        options.base = base
        options.prefix = prefix
        options.count = candidates
        options.useAI = !noAI
        options.noSwitch = noSwitch
        options.comments = comments
        options.replace = replace
        options.dryRun = dryRun
        options.offline = offline

        let automatically = yes
        let interaction = LinkInteraction(chooseTarget: { current, branches in
            console.diagnostic("1. Create a branch")
            if let current { console.diagnostic("2. Link the current branch (\(current))") }
            if !branches.isEmpty { console.diagnostic("3. Link an existing branch") }
            switch try console.prompt("Choose an operation: ") {
            case "1": return .create(nil)
            case "2" where current != nil: return .current
            case "3" where !branches.isEmpty:
                return .existing(try console.choose(branches, label: "Choose a branch: ", name: { $0 }))
            default: throw BranchLinkError.input("Choose an available operation.")
            }
        }, chooseName: { names in
            if automatically, let name = names.first { return name }
            guard console.interactive else { throw BranchLinkError.input("No usable generated name. Supply --branch with an explicit name.") }
            for (index, name) in names.enumerated() { console.diagnostic("\(index + 1). \(name)") }
            let label = names.isEmpty ? "Enter a branch name: " : "Choose a number or enter a branch name: "
            let choice = try console.prompt(label)
            if let index = Int(choice), names.indices.contains(index - 1) {
                let candidate = names[index - 1]
                let edited = try console.prompt("Edit the name or press Return to use \(candidate): ")
                return edited.isEmpty ? candidate : edited
            }
            return choice
        }, confirm: { question in
            try console.confirm(question, yes: automatically)
        })
        let result = try await BranchLink().link(options, interaction: interaction)
        let operation = result.dryRun ? "Would link" : "Linked"
        let plan = result.dryRun && result.wouldCreateBranch
            ? "\nCreate from \(result.baseRef ?? "HEAD")" + (result.wouldSwitch ? " and switch to the new branch." : ".")
            : ""
        let choices = result.dryRun && !result.candidates.isEmpty ? "\nCandidates: " + result.candidates.joined(separator: ", ") : ""
        let confirmations = result.confirmations.map { "\nRequires confirmation: " + $0 }.joined()
        try console.show(result, text: "\(operation) \(result.branch) ↔ \(result.issueKey)\(plan)\(choices)\(confirmations)", flat: true)
    }
}

struct Unlink: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Remove issue links while retaining snapshots and Git branches.")
    @Argument(help: "Issue or task URL.") var url: String?
    @OptionGroup var scope: ScopeOptions
    @OptionGroup var target: BranchOptions
    @OptionGroup var terminal: TerminalOptions
    @Flag(help: "Remove all links from the branch.") var all = false
    @Flag(help: "Confirm the requested removal.") var yes = false

    func validate() throws {
        guard all != (url != nil) else { throw ValidationError("Supply one issue URL or --all.") }
    }

    func run() throws {
        let console = terminal.console(command: "unlink")
        if all && !yes && !console.interactive { throw BranchLinkError.input("Non-interactive unlink --all requires --yes.") }
        let reference = try url.map { try IssueReference($0) }
        let removed = try BranchLink().unlink(scope: scope.scope, branch: target.branch, reference: reference, all: all) {
            try console.confirm($0, yes: yes)
        }
        try console.show(["removed": removed], text: "Removed \(removed) link(s).")
    }
}
