import Darwin
import Foundation

struct FileStore: Sendable {
    let root: URL
    var git: GitClient? = nil
    var emptySnapshot = false
    var beforeWrite: (@Sendable (String) throws -> Void)? = nil
    private static let journalName = ".branchlink-transaction.json"

    func access<T>(
        create: Bool = false, recover: Bool = true,
        whenMissing: (URL) throws -> T = { throw BranchLinkError.storage("Storage directory does not exist at \($0.path).") },
        _ action: () throws -> T
    ) throws -> T {
        do {
            if create {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else {
                if !create, errno == ENOENT { return try whenMissing(root) }
                throw BranchLinkError.storage("Cannot open the storage directory at \(root.path).")
            }
            defer { Darwin.close(fd) }
            guard flock(fd, LOCK_EX) == 0 else { throw BranchLinkError.storage("Cannot lock the storage directory.") }
            defer { flock(fd, LOCK_UN) }
            if let data = try read(Self.journalName) {
                guard recover else {
                    throw BranchLinkError.storage("A storage transaction is pending. Run a regular command to recover it.")
                }
                try checkConflicts([Self.journalName])
                let journal = try decode(Journal.self, from: data, named: Self.journalName)
                guard journal.schemaVersion == 1 else { throw BranchLinkError.storage("Unsupported storage journal version.") }
                try replay(journal.writes)
            }
            return try action()
        } catch let error as BranchLinkError {
            throw error
        } catch {
            throw BranchLinkError.storage("Cannot access or update storage at \(root.path).")
        }
    }

    func file(_ relative: String) throws -> URL {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" && !$0.utf8.contains(0) }) else {
            throw BranchLinkError.storage("Invalid storage file path.")
        }
        var url = root
        for component in components {
            url.append(path: String(component))
            var info = stat()
            if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
                throw BranchLinkError.storage("Storage paths cannot contain symlinks below the data directory.")
            }
        }
        return url
    }

    func read(_ relative: String) throws -> Data? {
        if emptySnapshot { return nil }
        let url = try file(relative)
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw BranchLinkError.storage("Cannot inspect \(relative).")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw BranchLinkError.storage("Expected a regular file at \(relative).") }
        let data = try Data(contentsOf: url)
        if let text = String(data: data, encoding: .utf8), containsConflictMarkers(text) {
            throw BranchLinkError.storage("Resolve merge conflict markers in \(relative).")
        }
        return data
    }

    func json<T: Decodable>(_ type: T.Type, at path: String) throws -> T? {
        try read(path).map { try decode(type, from: $0, named: path) }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data, named path: String) throws -> T {
        do { return try WireJSON.decoder().decode(type, from: data) }
        catch { throw BranchLinkError.storage("Invalid JSON in \(path).") }
    }

    func children(_ directory: String) throws -> [String] {
        if emptySnapshot { return [] }
        let url = try file(directory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }
        guard isDirectory.boolValue else { throw BranchLinkError.storage("Expected a directory at \(directory).") }
        return try FileManager.default.contentsOfDirectory(atPath: url.path).filter { !$0.hasPrefix(".") }.sorted()
    }

    static func jsonData<T: Encodable>(_ value: T) throws -> Data {
        try WireJSON.encoder(pretty: true).encode(value) + Data([10])
    }

    private struct Journal: Codable {
        let schemaVersion: Int
        let writes: [Write]
    }

    struct Write: Codable {
        let path: String
        let previous: Data?
        let next: Data
    }

    func prepare(_ files: [String: Data]) throws -> [Write] {
        try checkConflicts(Array(files.keys) + [Self.journalName])
        return try files.keys.sorted().compactMap { path in
            let previous = try read(path)
            guard let next = files[path], previous != next else { return nil }
            if let previous {
                if path.hasSuffix(".md") {
                    _ = try IssueMarkdown.decode(previous)
                } else if path.hasSuffix(".json") {
                    let schema = try decode(SchemaVersion.self, from: previous, named: path)
                    guard schema.schemaVersion == 1 else { throw BranchLinkError.storage("Unsupported schema version in \(path).") }
                }
            }
            return Write(path: path, previous: previous, next: next)
        }
    }

    func commit(_ files: [String: Data]) throws { try commit(prepare(files)) }

    func writeText(_ text: String, to path: String) throws {
        guard !emptySnapshot else { throw BranchLinkError.storage("Cannot write without opening the storage directory.") }
        guard !containsConflictMarkers(text) else { throw BranchLinkError.storage("The text contains unresolved merge conflict markers.") }
        try checkConflicts([path])
        _ = try read(path)
        try atomicWrite(Data(text.utf8), to: path)
    }

    func commit(_ writes: [Write]) throws {
        guard !writes.isEmpty else { return }
        guard !emptySnapshot else { throw BranchLinkError.storage("Cannot write without opening the storage directory.") }
        do {
            try verify(writes)
            try atomicWrite(try WireJSON.encoder().encode(Journal(schemaVersion: 1, writes: writes)), to: Self.journalName)
            try replay(writes)
        } catch let error as BranchLinkError { throw error }
        catch { throw BranchLinkError.storage("Storage write failed. Retry to recover any pending transaction.") }
    }

    private func verify(_ writes: [Write]) throws {
        let paths = writes.map(\.path)
        guard Set(paths).count == paths.count, paths.allSatisfy({ !$0.hasPrefix(".") && ($0.hasSuffix(".json") || $0.hasSuffix(".md")) }) else {
            throw BranchLinkError.storage("Invalid storage journal.")
        }
        try checkConflicts(paths + [Self.journalName])
        for write in writes {
            let current = try read(write.path)
            guard current == write.previous || current == write.next else {
                throw BranchLinkError.storage("Storage changed during a transaction. Restore or reconcile \(write.path) before retrying.")
            }
        }
    }

    private func replay(_ writes: [Write]) throws {
        try verify(writes)
        for write in writes where try read(write.path) != write.next {
            try atomicWrite(write.next, to: write.path)
        }
        try FileManager.default.removeItem(at: file(Self.journalName))
    }

    private func checkConflicts(_ paths: [String]) throws {
        guard let git else { return }
        let workingTree = try git.run(["rev-parse", "--show-toplevel"], at: root)
        guard workingTree.status == 0 else { return }
        let gitRoot = localFile(workingTree.output.trimmingCharacters(in: .newlines)).resolvingSymlinksInPath()
        let storage = root.resolvingSymlinksInPath().path
        let gitPrefix = gitRoot.path.hasSuffix("/") ? gitRoot.path : gitRoot.path + "/"
        guard storage == gitRoot.path || storage.hasPrefix(gitPrefix) else { return }
        let prefix = storage == gitRoot.path ? "" : String(storage.dropFirst(gitPrefix.count)) + "/"
        let result = try git.run(["--literal-pathspecs", "ls-files", "--unmerged", "-z", "--"] + paths.map { prefix + $0 }, at: gitRoot)
        guard result.status == 0 else { throw BranchLinkError.storage("Cannot check storage Git conflicts.") }
        guard result.stdout.isEmpty else { throw BranchLinkError.storage("Resolve the Git merge conflicts in the data directory before writing.") }
    }

    private func atomicWrite(_ data: Data, to relative: String) throws {
        try beforeWrite?(relative)
        let target = try file(relative)
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temporary = parent.appending(path: ".branchlink-\(UUID()).tmp")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BranchLinkError.storage("Cannot stage \(relative).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, target.path) == 0 else { throw BranchLinkError.storage("Cannot replace \(relative).") }
        let parentFD = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if parentFD >= 0 {
            _ = fsync(parentFD)
            Darwin.close(parentFD)
        }
    }
}

struct IssueStore: Sendable {
    let files: FileStore

    static func directory(_ id: String) -> String {
        let prefix = String(id.replacingOccurrences(of: "/", with: "--")
            .replacingOccurrences(of: #"[^A-Za-z0-9_.-]+"#, with: "-", options: .regularExpression).prefix(100))
        let readable = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return "repositories/" + (readable.isEmpty ? "repo" : readable) + "--" + digest(id)
    }

    func validate() throws {
        guard let manifest = try files.json(SchemaVersion.self, at: "manifest.json") else { return }
        guard manifest.schemaVersion == 1 else { throw BranchLinkError.storage("Unsupported data directory schema version.") }
    }

    func prepare(_ changes: [String: Data]) throws -> [FileStore.Write] {
        var changes = changes
        if try files.read("manifest.json") == nil {
            changes["manifest.json"] = try FileStore.jsonData(SchemaVersion(schemaVersion: 1))
        }
        return try files.prepare(changes)
    }

    func repositoryPath(_ id: String) -> String { Self.directory(id) + "/repository.json" }
    func branchPath(_ id: String, _ branch: BranchRecord) -> String {
        Self.directory(id) + "/branches/" + branch.id.uuidString.lowercased() + ".json"
    }
    func commitMessagePath(_ id: String, _ branch: BranchRecord, mode: CommitMessageMode) -> String {
        let suffix = mode == .title ? ".commit-title.txt" : ".commit.txt"
        return Self.directory(id) + "/branches/" + branch.id.uuidString.lowercased() + suffix
    }
    func issuePath(_ id: String, _ key: String) -> String { Self.directory(id) + "/issues/" + digest(key) + ".md" }

    func repository(_ id: String) throws -> RepositoryRecord? {
        guard let repo = try files.json(RepositoryRecord.self, at: repositoryPath(id)) else { return nil }
        guard repo.schemaVersion == 1, repo.id == id else {
            throw BranchLinkError.storage("Invalid repository record.")
        }
        return repo
    }

    func repositories() throws -> [RepositoryRecord] {
        try files.children("repositories").compactMap { dir in
            guard let repo = try files.json(RepositoryRecord.self, at: "repositories/\(dir)/repository.json") else { return nil }
            guard repo.schemaVersion == 1, Self.directory(repo.id) == "repositories/\(dir)" else {
                throw BranchLinkError.storage("Invalid repository record in \(dir).")
            }
            return repo
        }
    }

    func branches(_ id: String) throws -> [BranchRecord] {
        let directory = Self.directory(id) + "/branches"
        return try files.children(directory).filter { $0.hasSuffix(".json") }.map { name in
            guard let branch = try files.json(BranchRecord.self, at: directory + "/" + name),
                  branch.schemaVersion == 1, branch.id.uuidString.lowercased() + ".json" == name else {
                throw BranchLinkError.storage("Invalid branch record.")
            }
            return branch
        }
    }

    func issue(_ id: String, _ key: String) throws -> IssueSnapshot? {
        guard let data = try files.read(issuePath(id, key)) else { return nil }
        let snapshot = try IssueMarkdown.decode(data)
        guard snapshot.key == key else { throw BranchLinkError.storage("The issue key does not match its filename.") }
        return snapshot
    }

    func allIssues(_ id: String) throws -> [IssueSnapshot] {
        let directory = Self.directory(id) + "/issues"
        return try files.children(directory).filter { $0.hasSuffix(".md") }.map { name in
            guard let data = try files.read(directory + "/" + name) else {
                throw BranchLinkError.storage("An issue snapshot disappeared during enumeration.")
            }
            let issue = try IssueMarkdown.decode(data)
            guard digest(issue.key) + ".md" == name else {
                throw BranchLinkError.storage("The issue key does not match its filename.")
            }
            return issue
        }
    }

    func requiredIssue(_ id: String, _ key: String) throws -> IssueSnapshot {
        guard let issue = try issue(id, key) else { throw BranchLinkError.storage("A linked Issue snapshot is missing.") }
        return issue
    }
}
