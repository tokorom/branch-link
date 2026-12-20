import Darwin
import Foundation

public struct CommandResult: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data

    public init(status: Int32, stdout: Data = Data(), stderr: Data = Data()) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }

    var output: String { String(decoding: stdout, as: UTF8.self) }
}

public protocol CommandRunning: Sendable {
    func run(_ program: String, _ arguments: [String], in directory: URL?,
             environment: [String: String], interactive: Bool) throws -> CommandResult
}

public struct SystemCommands: CommandRunning {
    public init() {}

    public func run(_ program: String, _ arguments: [String], in directory: URL?,
                    environment: [String: String] = [:], interactive: Bool = false) throws -> CommandResult {
        var env = ProcessInfo.processInfo.environment
        if program == "git" {
            for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_NAMESPACE"] {
                env.removeValue(forKey: key)
            }
        }
        env.merge(environment) { _, value in value }
        if interactive && program == "git" {
            let status = try spawnForeground("/usr/bin/env", ["git"] + arguments, in: directory,
                                             environment: env, output: STDERR_FILENO)
            return CommandResult(status: status)
        }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [program] + arguments
        process.currentDirectoryURL = directory
        process.environment = env
        if interactive {
            process.standardOutput = FileHandle.standardError
            try process.run()
            process.waitUntilExit()
            return CommandResult(status: process.terminationStatus)
        }
        // Regular files let both streams drain even when a subprocess writes more than a pipe buffer.
        let temporary = FileManager.default.temporaryDirectory.appending(path: "branchlink-\(UUID())")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        let output = temporary.appending(path: "output")
        let diagnostics = temporary.appending(path: "diagnostics")
        try Data().write(to: output)
        try Data().write(to: diagnostics)
        let stdout = try FileHandle(forWritingTo: output)
        let stderr = try FileHandle(forWritingTo: diagnostics)
        let outputReader = try FileHandle(forReadingFrom: output)
        let diagnosticReader = try FileHandle(forReadingFrom: diagnostics)
        defer {
            try? stdout.close()
            try? stderr.close()
            try? outputReader.close()
            try? diagnosticReader.close()
        }
        try FileManager.default.removeItem(at: output)
        try FileManager.default.removeItem(at: diagnostics)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        return try CommandResult(status: process.terminationStatus, stdout: outputReader.readToEnd() ?? Data(),
                                 stderr: diagnosticReader.readToEnd() ?? Data())
    }

    package func runForeground(_ executable: URL, _ arguments: [String], input: Data,
                               environment: [String: String]) throws -> CommandResult {
        // Unlinked files keep the input and output private and avoid pipe buffer limits.
        guard let inputFile = tmpfile() else { throw POSIXError(.EIO) }
        defer { fclose(inputFile) }
        guard let outputFile = tmpfile() else { throw POSIXError(.EIO) }
        defer { fclose(outputFile) }
        let stdin = FileHandle(fileDescriptor: fileno(inputFile), closeOnDealloc: false)
        let stdout = FileHandle(fileDescriptor: fileno(outputFile), closeOnDealloc: false)
        try stdin.write(contentsOf: input)
        try stdin.seek(toOffset: 0)
        let status = try spawnForeground(executable.path, arguments, in: nil, environment: environment,
                                         input: stdin.fileDescriptor, output: stdout.fileDescriptor)
        try stdout.seek(toOffset: 0)
        return CommandResult(status: status, stdout: try stdout.readToEnd() ?? Data())
    }

    private func spawnForeground(_ executable: String, _ arguments: [String], in directory: URL?,
                                 environment: [String: String], input: Int32? = nil, output: Int32) throws -> Int32 {
        // Process creates a separate process group. Terminal programs need to share
        // the caller's foreground group for terminal input and job-control signals.
        func check(_ status: Int32) throws {
            if status != 0 { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
        }
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let directory { try check(posix_spawn_file_actions_addchdir(&actions, directory.path)) }
        if let input {
            try check(posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO))
            try check(posix_spawn_file_actions_addclose(&actions, input))
        }
        try check(posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO))
        if output != STDERR_FILENO { try check(posix_spawn_file_actions_addclose(&actions, output)) }

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        // A Swift concurrency worker may have terminal signals blocked.
        var signalMask = sigset_t()
        sigemptyset(&signalMask)
        try check(posix_spawnattr_setsigmask(&attributes, &signalMask))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGMASK)))

        var argv = ([executable] + arguments).map { strdup($0) }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            for argument in argv { free(argument) }
            for entry in envp { free(entry) }
        }
        guard !argv.contains(nil), !envp.contains(nil) else { throw POSIXError(.ENOMEM) }
        argv.append(nil)
        envp.append(nil)
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp))
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            if errno != EINTR { try check(errno) }
        }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}

public struct LocalRepository: Sendable, Equatable {
    public let root: URL
    public let commonDir: URL
    public let remote: GitRemote?
    public let remoteCount: Int
}

public struct GitRemote: Sendable, Equatable {
    public let id: String
    public let safeURL: String
    public let name: String

    public init?(_ raw: String) {
        let value = raw.trimmed
        let parsed: URLComponents?
        if value.contains("://") {
            parsed = URLComponents(string: value)
        } else if let separator = value.firstIndex(of: ":"), !value[..<separator].contains("/") {
            let host = value[..<separator].split(separator: "@").last ?? ""
            parsed = URLComponents(string: "ssh://\(host)/\(value[value.index(after: separator)...])")
        } else {
            return nil
        }
        guard let parts = parsed, let host = parts.host?.lowercased(), !host.isEmpty,
              let scheme = parts.scheme?.lowercased(), ["https", "http", "ssh", "git"].contains(scheme)
        else { return nil }
        var components = parts.path.split(separator: "/").map(String.init)
        guard let last = components.popLast() else { return nil }
        components.append(last.hasSuffix(".git") ? String(last.dropLast(4)) : last)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        name = components.last ?? ""
        let port = parts.port.flatMap { (scheme == "ssh" && $0 == 22) || (scheme == "https" && $0 == 443) || (scheme == "http" && $0 == 80) ? nil : $0 }
        var sanitized = URLComponents()
        sanitized.scheme = scheme
        sanitized.host = host
        sanitized.port = port
        sanitized.path = "/" + components.joined(separator: "/") + ".git"
        guard let path = sanitized.url?.absoluteString else { return nil }
        id = host + (port.map { ":\($0)" } ?? "") + "/" + components.joined(separator: "/")
        safeURL = path
    }
}

public struct GitClient: Sendable {
    let commands: any CommandRunning

    public init(commands: any CommandRunning = SystemCommands()) { self.commands = commands }

    @discardableResult
    func run(_ arguments: [String], at directory: URL) throws -> CommandResult {
        do {
            return try commands.run("git", arguments, in: directory,
                                    environment: ["LC_ALL": "C", "GIT_TERMINAL_PROMPT": "0"], interactive: false)
        } catch {
            throw BranchLinkError.git("Could not run Git in \(directory.path).")
        }
    }

    public func repository(at path: URL) throws -> LocalRepository {
        let rootResult = try run(["rev-parse", "--show-toplevel"], at: path)
        guard rootResult.status == 0 else { throw BranchLinkError.missing("No Git working tree at \(path.path).") }
        let root = localFile(rootResult.output.trimmingCharacters(in: .newlines)).resolvingSymlinksInPath()
        let commonResult = try run(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: root)
        guard commonResult.status == 0 else { throw BranchLinkError.git("Could not resolve the Git common directory.") }
        let common = localFile(commonResult.output.trimmingCharacters(in: .newlines)).resolvingSymlinksInPath()
        let remotes = try run(["remote"], at: root)
        guard remotes.status == 0 else { throw BranchLinkError.git("Could not read Git remotes.") }
        let origin = try run(["remote", "get-url", "origin"], at: root)
        return LocalRepository(root: root, commonDir: common,
                               remote: origin.status == 0 ? GitRemote(origin.output.trimmingCharacters(in: .newlines)) : nil,
                               remoteCount: remotes.output.split(separator: "\n").count)
    }

    public func initialize(at directory: URL) throws {
        guard try run(["init", "--quiet"], at: directory).status == 0 else {
            throw BranchLinkError.git("Could not initialize Git in the data directory.")
        }
    }

    public func currentBranch(in repo: LocalRepository) throws -> String {
        let result = try run(["symbolic-ref", "--quiet", "HEAD"], at: repo.root)
        let ref = result.output.trimmingCharacters(in: .newlines)
        let prefix = "refs/heads/"
        guard result.status == 0, ref.hasPrefix(prefix), ref.count > prefix.count else {
            throw BranchLinkError.input("HEAD is detached. Specify a branch or create one.")
        }
        return String(ref.dropFirst(prefix.count))
    }

    func lastMergedBranch(in repo: LocalRepository) throws -> String {
        try lastMergeSource(in: repo).name
    }

    func lastMergeSource(in repo: LocalRepository) throws -> (name: String, ref: String) {
        guard let source = try recentMergeSources(in: repo, limit: 1).first else {
            throw BranchLinkError.missing("Could not identify the last merged branch.")
        }
        return source
    }

    func recentMergeSources(in repo: LocalRepository, limit: Int) throws -> [(name: String, ref: String)] {
        let prefix = "refs/heads/"
        let ref = try prefix + currentBranch(in: repo)
        var cursor: String? = try commit(ref, in: repo)
        let reflog = try run(["reflog", "show", "--grep-reflog=^merge ", "--no-notes", "--no-show-signature",
                              "--encoding=UTF-8", "--format=%H%x00%gs", ref, "--"], at: repo.root)
        guard reflog.status == 0 else { throw BranchLinkError.git("Could not read the current branch's reflog.") }
        var sources: [Substring: (name: Substring, fastForward: Bool)] = [:]
        for line in reflog.output.split(separator: "\n") {
            let fields = line.split(separator: "\0", maxSplits: 1)
            guard fields.count == 2, sources[fields[0]] == nil,
                  let colon = fields[1].firstIndex(of: ":") else { continue }
            let name = fields[1].dropFirst("merge ".count)[..<colon]
            let fastForward = fields[1][colon...].hasPrefix(": Fast-forward")
            sources[fields[0]] = (name, fastForward)
        }

        // Walk in first-parent order so resets cannot reintroduce discarded reflog entries.
        var result: [(name: String, ref: String)] = []
        var seen = Set<String>()
        while let tip = cursor {
            let history = try run(["log", "--first-parent", "-n", "256", "--no-notes", "--no-show-signature",
                                   "--encoding=UTF-8", "--format=%H%x00%P%x00%s", tip, "--"], at: repo.root)
            guard history.status == 0 else { throw BranchLinkError.git("Could not read Git merge history.") }
            cursor = nil
            for line in history.output.split(separator: "\n") {
                let fields = line.split(separator: "\0", maxSplits: 2, omittingEmptySubsequences: false)
                guard fields.count == 3 else { throw BranchLinkError.git("Invalid Git merge history.") }
                let hash = fields[0]
                let parents = fields[1].split(separator: " ")
                cursor = parents.first.map(String.init)
                let name: Substring?
                let sourceRef: String
                if let source = sources[hash] {
                    name = source.name.hasPrefix(prefix) ? source.name.dropFirst(prefix.count) : source.name
                    // A fast-forward can itself point at a merge commit.
                    sourceRef = parents.count > 1 && !source.fastForward ? "\(hash)^2" : String(hash)
                } else if parents.count > 1 {
                    let subject = fields[2]
                    name = subject.wholeMatch(of: /Merge branch '(\S+)'(?: into \S+)?/)?.1
                        ?? subject.wholeMatch(of: /Merge pull request #[0-9]+ from [^\/\s]+\/(\S+)/)?.1
                    sourceRef = "\(hash)^2"
                } else {
                    continue
                }
                guard let name, try validBranch(String(name), in: repo) else {
                    // A single-target operation must never silently select an older merge.
                    if limit == 1 { return [] }
                    continue
                }
                if seen.insert(String(name)).inserted {
                    result.append((String(name), sourceRef))
                    if result.count == limit { return result }
                }
            }
        }
        return result
    }

    public func branches(in repo: LocalRepository) throws -> Set<String> {
        let result = try run(["for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads/"], at: repo.root)
        guard result.status == 0 else { throw BranchLinkError.git("Could not list local branches.") }
        return Set(result.output.split(separator: "\n").map(String.init))
    }

    public func validBranch(_ name: String, in repo: LocalRepository) throws -> Bool {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.utf8.contains(0), !name.contains("@{") else { return false }
        let result = try run(["check-ref-format", "--branch", name], at: repo.root)
        return result.status == 0 && result.output.trimmingCharacters(in: .newlines) == name
    }

    public func validateBranch(_ name: String, in repo: LocalRepository) throws {
        guard try validBranch(name, in: repo) else { throw BranchLinkError.input("Invalid Git branch name.") }
    }

    func available(_ name: String, among branches: Set<String>) -> Bool {
        !branches.contains { $0 == name || $0.hasPrefix(name + "/") || name.hasPrefix($0 + "/") }
    }

    public func commit(_ ref: String, in repo: LocalRepository) throws -> String {
        guard !ref.isEmpty, !ref.utf8.contains(0) else { throw BranchLinkError.input("Invalid base ref.") }
        let result = try run(["rev-parse", "--verify", "--end-of-options", ref + "^{commit}"], at: repo.root)
        guard result.status == 0 else { throw BranchLinkError.missing("The specified Git ref does not identify a commit.") }
        return result.output.trimmed
    }

    func stagedDiff(in repo: LocalRepository) throws -> String {
        let result = try run(["diff", "--cached", "--patch", "--no-color", "--no-ext-diff", "--no-textconv",
                              "--ignore-submodules=none", "--"], at: repo.root)
        guard result.status == 0 else { throw BranchLinkError.git("Could not read the staged Git changes.") }
        guard !result.stdout.isEmpty else { throw BranchLinkError.git("No staged changes. Stage the files you want to commit first.") }
        return result.output
    }

    func commitDiff(at ref: String, in repo: LocalRepository) throws -> String {
        let hash = try commit(ref, in: repo)
        let result = try run(["show", "--format=", "--patch", "--diff-merges=first-parent", "--no-notes",
                              "--no-show-signature", "--no-color", "--no-ext-diff", "--no-textconv",
                              "--ignore-submodules=none", hash, "--"], at: repo.root)
        guard result.status == 0 else { throw BranchLinkError.git("Could not read the target Git commit's changes.") }
        return result.output
    }

    func hasStagedChanges(in repo: LocalRepository) throws -> Bool {
        let staged = try run(["diff", "--cached", "--quiet", "--ignore-submodules=none", "--"], at: repo.root)
        guard staged.status == 0 || staged.status == 1 else {
            throw BranchLinkError.git("Could not inspect staged Git changes.")
        }
        return staged.status == 1
    }

    func requireStagedChanges(in repo: LocalRepository) throws {
        guard try hasStagedChanges(in: repo) else {
            throw BranchLinkError.git("No staged changes. Stage the files you want to commit first.")
        }
    }

    func createCommit(message: String, on branch: String, in repo: LocalRepository,
                      skipIfUnstaged: Bool) throws -> String? {
        if skipIfUnstaged {
            guard try hasStagedChanges(in: repo) else { return nil }
        } else {
            try requireStagedChanges(in: repo)
        }

        // The terminal sends Ctrl-C to Git and its editor as well as to branchlink.
        // A caught signal resets to its default action in Git after exec.
        let previousInterruptHandler = signal(SIGINT, { _ in })
        defer { _ = signal(SIGINT, previousInterruptHandler) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "branchlink-commit-\(UUID())")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw BranchLinkError.storage("Could not create a private directory for the Git commit message.")
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = folder.appending(path: "message.txt")
        do { try Data(message.utf8).write(to: draft, options: .withoutOverwriting) }
        catch { throw BranchLinkError.storage("Could not write the temporary Git commit message.") }

        guard try currentBranch(in: repo) == branch else {
            throw BranchLinkError.git("The current branch changed. Run branchlink commit again on the intended branch.")
        }
        let result: CommandResult
        do {
            result = try commands.run("git", ["commit", "--edit", "--file", draft.path], in: repo.root,
                                      environment: [:], interactive: true)
        } catch {
            throw BranchLinkError.git("Could not launch git commit.")
        }
        if result.status == 130 {
            throw BranchLinkError(130, "cancelled", "Git commit was interrupted.")
        }
        guard result.status == 0 else { throw BranchLinkError.git("git commit exited with status \(result.status).") }

        // Read the committed message, including Git cleanup and any hook edits.
        do {
            return try readCommitMessage(at: "refs/heads/" + branch, in: repo)
        } catch {
            throw BranchLinkError(8, "commit_message_read_failed", "Git committed successfully, but the final message could not be read.")
        }
    }

    func readCommitMessage(at ref: String, in repo: LocalRepository) throws -> String {
        let saved = try run(["log", "-1", "--no-notes", "--no-show-signature", "--encoding=UTF-8",
                             "--format=format:%B", ref, "--"], at: repo.root)
        guard saved.status == 0, let text = String(data: saved.stdout, encoding: .utf8) else {
            throw BranchLinkError.git("Could not read the Git commit message as UTF-8.")
        }
        return text
    }

    func isAncestor(_ old: String, of new: String, in repo: LocalRepository) throws -> Bool {
        guard old.allSatisfy(\.isHexDigit), new.allSatisfy(\.isHexDigit) else { return false }
        return try run(["merge-base", "--is-ancestor", old, new], at: repo.root).status == 0
    }

    func creation(of branch: String, in repo: LocalRepository) throws -> String? {
        let result = try run(["reflog", "show", "--date=raw", "--format=%H%x00%gD%x00%gs", "refs/heads/" + branch], at: repo.root)
        guard result.status == 0, let oldest = result.output.split(separator: "\n").last else { return nil }
        let parts = oldest.split(separator: "\0", maxSplits: 2)
        guard parts.count == 3, parts[2].lowercased().hasPrefix("branch: created from "),
              let selector = parts[1].range(of: "@{", options: .backwards) else { return nil }
        // Hash the reflog entry so free-form reflog messages never enter shared metadata.
        return digest(String(parts[0]) + parts[1][selector.lowerBound...])
    }

    func checkedOutElsewhere(_ name: String, in repo: LocalRepository) throws -> URL? {
        let result = try run(["worktree", "list", "--porcelain", "-z"], at: repo.root)
        guard result.status == 0 else { throw BranchLinkError.git("Could not inspect Git worktrees.") }
        var path: URL?
        for field in result.output.components(separatedBy: "\0") {
            if field.hasPrefix("worktree ") {
                path = localFile(String(field.dropFirst("worktree ".count))).resolvingSymlinksInPath()
            }
            if field == "branch refs/heads/" + name, let path, path.path != repo.root.path { return path }
        }
        return nil
    }

    public func validateWorkingTree(in repo: LocalRepository) throws {
        let result = try run(["status", "--porcelain=v1", "--untracked-files=no"], at: repo.root)
        guard result.status == 0 else { throw BranchLinkError.git("Could not inspect the working tree.") }
        let conflicted = try run(["ls-files", "--unmerged", "-z"], at: repo.root)
        guard conflicted.status == 0, conflicted.stdout.isEmpty else {
            throw BranchLinkError.git("Resolve the Git merge conflicts before switching.")
        }
    }

    public func create(_ name: String, at commit: String, switchTo: Bool, in repo: LocalRepository) throws {
        try validateBranch(name, in: repo)
        let result: CommandResult
        if switchTo {
            try validateWorkingTree(in: repo)
            result = try run(["switch", "--no-guess", "--create", name, commit], at: repo.root)
        } else {
            result = try run(["branch", "--", name, commit], at: repo.root)
        }
        guard result.status == 0 else {
            if (try? branches(in: repo).contains(name)) == true {
                throw BranchLinkError(8, "git_create_partial",
                                      "Git reported a failure and the requested branch now exists.",
                                      details: ["branch": name, "recovery": "Run git status. Retry link with --branch and without --create if this is the intended branch."])
            }
            throw BranchLinkError.git("Git could not create the branch. Check existing refs and uncommitted changes with git status.")
        }
    }

    public func switchBranch(_ name: String, in repo: LocalRepository) throws {
        try validateBranch(name, in: repo)
        guard try branches(in: repo).contains(name) else { throw BranchLinkError.missing("Local branch does not exist.") }
        if let path = try checkedOutElsewhere(name, in: repo) {
            throw BranchLinkError(6, "branch_in_worktree", "The branch is checked out at \(path.path).",
                                  details: ["worktree": path.path])
        }
        try validateWorkingTree(in: repo)
        let previous = try? currentBranch(in: repo)
        guard try run(["switch", "--no-guess", "--", name], at: repo.root).status == 0 else {
            if previous != name, (try? currentBranch(in: repo)) == name {
                throw BranchLinkError(8, "git_switch_partial", "Git switched branches but reported a failure. Check git status.",
                                      details: ["branch": name])
            }
            throw BranchLinkError.git("Git could not switch branches. Check uncommitted changes with git status.")
        }
    }
}
