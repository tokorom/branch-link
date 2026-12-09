import ArgumentParser
import BranchLinkCore
import Darwin
import Foundation

struct Show: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show the issues saved for a branch.")
    @OptionGroup var scope: ScopeOptions
    @OptionGroup var target: BranchOptions
    @OptionGroup var terminal: TerminalOptions
    @Option(help: "Output text, json, or markdown.") var format: ShowFormat?
    @Flag(help: "Show only issue URLs.") var url = false
    @Flag(help: "Show only issue titles.") var title = false
    @Flag(help: "Show only issue bodies.") var body = false
    @Flag(help: "Show only Markdown file paths.") var path = false
    @Flag(help: "Include saved issue comments.") var comments = false
    @Flag(help: "Use only locally saved issue data.") var offline = false

    func validate() throws {
        if [url, title, body, path].filter({ $0 }).count > 1 {
            throw ValidationError("--url, --title, --body, and --path are mutually exclusive.")
        }
        if comments && (url || title || body || path) { throw ValidationError("--comments requires the complete issue view.") }
    }

    func run() throws {
        let json = try selectedFormat(terminal.json, format?.rawValue)
        let console = terminal.console(command: "show", jsonFormat: json)
        let result = try BranchLink().savedIssues(scope: scope.scope, branch: target.branch)
        if url || title || body || path {
            let values = result.issues.map { saved in
                if url { return saved.issue.url.absoluteString }
                if title { return saved.issue.title }
                if body { return saved.issue.body }
                return saved.path
            }
            try console.show(values, text: values.joined(separator: "\n"))
            return
        }
        let issues = result.issues.map { saved in
            var saved = saved
            if !comments { saved.issue.comments = nil }
            return saved
        }
        let text = issues.map { saved in
            let issue = saved.issue
            let heading = format == .markdown ? "# " : ""
            var sections = [heading + issue.title, issue.url.absoluteString, issue.body]
            if comments {
                sections.append("## コメント\n\n" + (issue.comments?.joined(separator: "\n\n") ?? "未取得。"))
            }
            if !issue.notes.isEmpty { sections.append("## 開発メモ\n\n" + issue.notes) }
            return sections.joined(separator: "\n\n")
        }.joined(separator: "\n\n---\n\n")
        try console.show(IssueView(branch: result.branch, issues: issues), text: text)
    }

    private struct IssueView: Encodable { let branch: String; let issues: [SavedIssue] }
}

struct Open: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Open issue URLs or their saved Markdown, or copy the URLs.")
    @OptionGroup var options: IssueAccessOptions
    @Flag(help: "Copy URLs to the clipboard.") var copy = false
    @Flag(help: "Open saved Markdown files.") var local = false
    @Flag(help: "Allow only local or clipboard operations.") var offline = false

    func validate() throws {
        if copy && local { throw ValidationError("--copy and --local are mutually exclusive.") }
        if offline && !copy && !local { throw ValidationError("--offline requires --copy or --local.") }
    }

    func run() throws {
        if copy {
            try options.run(.copyURLs, command: "open")
        } else {
            try options.run(local ? .openMarkdown : .openURLs, command: "open")
        }
    }
}

struct Copy: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Copy linked issue URLs to the clipboard.")
    @OptionGroup var options: IssueAccessOptions
    @Flag(help: "Use only locally saved issue data.") var offline = false

    func run() throws {
        try options.run(.copyURLs, command: "copy")
    }
}

struct IssueAccessOptions: ParsableArguments, Sendable {
    enum Action { case openURLs, openMarkdown, copyURLs }

    @OptionGroup var scope: ScopeOptions
    @OptionGroup var target: BranchOptions
    @OptionGroup var terminal: TerminalOptions
    @Flag(help: "Use all issues on the branch.") var all = false

    func run(_ action: Action, command: String) throws {
        let console = terminal.console(command: command)
        let app = BranchLink()
        let saved = try app.savedIssues(scope: scope.scope, branch: target.branch).issues
        let selected = all ? saved : [try console.choose(saved, label: "Choose an issue: ", name: { $0.issue.title })]
        let values = selected.map { action == .openMarkdown ? $0.path : $0.issue.url.absoluteString }
        let output = values.joined(separator: "\n")
        switch action {
        case .copyURLs:
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/pbcopy")
            let pipe = Pipe()
            process.standardInput = pipe
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            try pipe.fileHandleForWriting.write(contentsOf: Data(output.utf8))
            try pipe.fileHandleForWriting.close()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw BranchLinkError(1, "clipboard_error", "Could not copy issue URLs.") }
        case .openURLs, .openMarkdown:
            let result = try app.commands.run("/usr/bin/open", values, in: nil, environment: [:], interactive: false)
            guard result.status == 0 else { throw BranchLinkError(1, "open_failed", "Could not open the selected issues.") }
        }
        try console.show(values, text: output)
    }
}

struct CollectionOptions: ParsableArguments, Sendable {
    @OptionGroup var scope: ScopeOptions
    @OptionGroup var terminal: TerminalOptions
    @Flag(help: "Include all stored repositories.") var allRepos = false
    @Flag(help: "Include only existing local branches.") var active = false
    @Option(help: "Maximum number of results.") var limit: Int?
    @Option(help: "Output text or json.") var format: OutputFormat?
    @Flag(help: "Use only locally saved issue data.") var offline = false

    func selection() throws -> Selection {
        if allRepos && scope.repo != nil { throw BranchLinkError.input("--all-repos excludes --repo.") }
        if let limit, limit < 0 { throw BranchLinkError.input("--limit must be zero or greater.") }
        var selection = Selection(scope: scope.scope)
        selection.allRepositories = allRepos
        selection.state = active ? .active : nil
        selection.limit = limit
        return selection
    }

    func console(_ command: String) throws -> Console {
        let json = try selectedFormat(terminal.json, format?.rawValue)
        return terminal.console(command: command, jsonFormat: json)
    }
}

struct Search: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Search locally saved issues and branch names, then optionally switch to a matching branch."
    )
    @Argument(help: "Search terms, a regular expression, or the initial query for --fzf.") var query: String?
    @OptionGroup var options: CollectionOptions
    @Flag(help: "Interactively filter the saved links and issue bodies with fzf.") var fzf = false
    @Option(help: "Filter by github or asana.") var provider: Provider?
    @Option(name: .long, help: "Restrict to a field: title, body, comments, branch. Repeat to add fields.") var field: [SearchField] = []
    @Option(help: "Filter by open, closed, or unknown status.") var status: IssueStatus?
    @Flag(help: "Match any search term.") var or = false
    @Flag(help: "Interpret the query as one regular expression.") var regex = false

    func validate() throws {
        if or && regex { throw ValidationError("--or applies to whitespace-separated search terms.") }
        if !fzf && query == nil { throw ValidationError("Provide a query or use --fzf.") }
        if fzf && (or || regex || !field.isEmpty) {
            throw ValidationError("--fzf is incompatible with --field, --or, and --regex.")
        }
    }

    func run() throws {
        let console = try options.console("search")
        var selection = try options.selection()
        selection.provider = provider
        selection.fields = field
        selection.status = status
        selection.anyTerm = or
        selection.regex = regex
        let app = BranchLink()
        let results: [LinkedIssue]
        if fzf {
            guard !console.json && !console.noInteractive else {
                throw BranchLinkError.input("--fzf is incompatible with JSON output and --no-interactive.")
            }
            guard let executable = fzfExecutable() else {
                console.diagnostic("branchlink: warning: fzf was not found on PATH. Install fzf to use --fzf.")
                return
            }
            guard console.interactive else { throw BranchLinkError.input("--fzf requires an interactive terminal.") }
            let candidates = try app.linkedIssues(selection, includeBody: true)
            guard let selected = try selectWithFZF(executable, candidates: candidates) else { return }
            results = [selected]
        } else {
            results = try app.linkedIssues(selection, query: query)
        }
        try console.show(results, text: issueRows(results))
        guard console.interactive, !selection.allRepositories else { return }

        var seen: Set<String> = []
        let candidates = results.compactMap { row in
            row.state == .active && seen.insert(row.branch).inserted ? row.branch : nil
        }
        guard !candidates.isEmpty else { return }
        let branch = try console.choose(candidates, label: "Choose a branch: ", name: { $0 })
        guard try console.askConfirmation("Switch to \(branch)?", defaultYes: true) else { return }
        try app.switchBranch(scope: selection.scope, branch: branch)
        console.diagnostic("Switched to \(branch).")
    }

    private func fzfExecutable() -> URL? {
        let paths = ProcessInfo.processInfo.environment["PATH", default: ""]
        let files = FileManager.default
        let currentDirectory = URL(filePath: files.currentDirectoryPath, directoryHint: .isDirectory)
        for path in paths.components(separatedBy: ":") {
            let directory = path.isEmpty ? currentDirectory : URL(filePath: path, directoryHint: .isDirectory, relativeTo: currentDirectory)
            let executable = directory.appending(path: "fzf")
            var isDirectory: ObjCBool = false
            if files.fileExists(atPath: executable.path, isDirectory: &isDirectory),
               !isDirectory.boolValue, files.isExecutableFile(atPath: executable.path) {
                return executable
            }
        }
        return nil
    }

    private func selectWithFZF(_ executable: URL, candidates: [LinkedIssue]) throws -> LinkedIssue? {
        guard !candidates.isEmpty else { return nil }
        let input = candidates.enumerated().map { index, row in
            "\(index)\t" + Console.terminalSafe(issueRow(row, verbose: true)) + "\n"
        }.joined()
        var arguments = ["--delimiter=\\t", "--with-nth=2..", "--no-multi"]
        if let query { arguments.append("--query=" + query) }
        if options.terminal.noColor { arguments.append("--color=bw") }
        var environment = ProcessInfo.processInfo.environment
        // Options such as --print-query and --expect would change the selection output.
        environment.removeValue(forKey: "FZF_DEFAULT_OPTS")
        environment.removeValue(forKey: "FZF_DEFAULT_OPTS_FILE")

        let previousInterruptHandler = signal(SIGINT, { _ in })
        defer { _ = signal(SIGINT, previousInterruptHandler) }
        let result: CommandResult
        do {
            result = try SystemCommands().runForeground(executable, arguments, input: Data(input.utf8), environment: environment)
        } catch {
            throw BranchLinkError(1, "fzf_execution_failed", "Could not run fzf.")
        }
        if result.status == 1 { return nil }
        if result.status == 130 { throw CancellationError() }
        guard result.status == 0 else {
            throw BranchLinkError(1, "fzf_execution_failed", "fzf exited with status \(result.status).")
        }
        let output = String(decoding: result.stdout, as: UTF8.self)
        guard let delimiter = output.firstIndex(of: "\t"), let index = Int(output[..<delimiter]),
              candidates.indices.contains(index) else {
            throw BranchLinkError(1, "fzf_invalid_selection", "Could not read the selection from fzf.")
        }
        return candidates[index]
    }
}

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List saved branch and issue links.")
    @OptionGroup var options: CollectionOptions
    @Flag(help: "Include only branches known to be missing.") var missing = false
    @Option(help: "Sort by created, updated, branch, or title.") var sort: LinkSort = .updated

    func validate() throws {
        if missing && options.active { throw ValidationError("--missing and --active are mutually exclusive.") }
    }

    func run() throws {
        let console = try options.console("list")
        var selection = try options.selection()
        if missing { selection.state = .missing }
        selection.sort = sort
        let verbose = options.terminal.verbose
        let results = try BranchLink().linkedIssues(selection, includeBody: verbose)
        try console.show(results, text: issueRows(results, verbose: verbose))
    }
}

private func issueRows(_ results: [LinkedIssue], verbose: Bool = false) -> String {
    results.map { issueRow($0, verbose: verbose) }.joined(separator: "\n")
}

private func issueRow(_ row: LinkedIssue, verbose: Bool) -> String {
    let title = verbose ? row.title.split(whereSeparator: \.isWhitespace).joined(separator: " ") : row.title
    let date = row.fetchedAt.formatted(.iso8601)
    let line = "\(row.repositoryId)\t\(row.branch)\t\(row.state.rawValue)\t\(title)\t\(row.url.absoluteString)\t\(date)"
    if verbose, let body = row.body {
        return line + "\t" + body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    if let excerpt = row.excerpt { return line + "\t" + excerpt }
    return line
}

struct Switch: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Switch safely to an existing branch in one repository.")
    @Argument(help: "Search saved issue content for a local branch.") var query: String?
    @OptionGroup var scope: ScopeOptions
    @OptionGroup var target: BranchOptions
    @OptionGroup var terminal: TerminalOptions
    @Option(help: "Choose the local branch linked to this issue URL.") var url: String?
    @Flag(help: "Automatically choose a unique result.") var yes = false
    @Flag(help: "Use only existing local Git refs and saved issue data.") var offline = false

    func validate() throws {
        if [query, target.branch, url].compactMap({ $0 }).count > 1 {
            throw ValidationError("Use one of a search term, --branch, or --url.")
        }
    }

    func run() throws {
        let console = terminal.console(command: "switch")
        let app = BranchLink()
        let branch: String
        if let explicit = target.branch {
            branch = explicit
        } else {
            if !console.interactive && !yes && url == nil {
                throw BranchLinkError.input("Non-interactive switch requires --branch, an unambiguous --url, or --yes.")
            }
            let reference = try url.map { try IssueReference($0) }
            let candidates = try app.switchCandidates(scope: scope.scope, query: query, reference: reference)
            if yes && candidates.count > 1 {
                throw BranchLinkError.input("--yes requires exactly one matching local branch.")
            }
            branch = try console.choose(candidates, label: "Choose a branch: ", name: { $0 })
            if candidates.count == 1 && console.interactive && !yes && url == nil {
                try console.confirm("Switch to \(branch)?")
            }
        }
        try app.switchBranch(scope: scope.scope, branch: branch)
        try console.show(["branch": branch], text: branch)
    }
}
