import Foundation

package struct Scope: Sendable {
    package var repository: String?
    package var dataDirectory: String?
    package init(repository: String? = nil, dataDirectory: String? = nil) {
        self.repository = repository
        self.dataDirectory = dataDirectory
    }
}

package struct RepositoryView: Encodable, Sendable {
    package let repository: RepositoryRecord
    package let paths: [String]
}

package struct Context: Sendable {
    package let record: RepositoryRecord
    package let local: LocalRepository?
    let pendingChange: String?
}

package struct BranchLink: Sendable {
    package let cwd: URL
    let registry: LocalRegistry
    package let commands: any CommandRunning
    package let git: GitClient
    let providers: [any IssueProvider]
    let naming: BranchNaming
    let clock: @Sendable () -> Date

    package init(cwd: URL = URL(filePath: FileManager.default.currentDirectoryPath),
                 stateDirectory: URL = URL(filePath: NSHomeDirectory()).appending(path: "Library/Application Support/BranchLink"),
                 commands: any CommandRunning = SystemCommands(), providers: [any IssueProvider]? = nil,
                 model: any BranchNameModel = AppleBranchNameModel(), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.cwd = cwd
        registry = LocalRegistry(files: FileStore(root: stateDirectory))
        self.commands = commands
        git = GitClient(commands: commands)
        self.providers = providers ?? [GitHubCLIProvider(commands: commands), AsanaAPIProvider()]
        naming = BranchNaming(model: model)
        self.clock = clock
    }

    func store(_ scope: Scope, recover: Bool = true) throws -> IssueStore {
        let path = try scope.dataDirectory ?? registry.load(recover: recover).settings["storage.path"] ?? Settings.defaultDataDirectory
        let root = localFile(path, relativeTo: cwd).resolvingSymlinksInPath()
        return IssueStore(files: FileStore(root: root, git: git))
    }

    func access<T>(_ store: IssueStore, create: Bool = false, recover: Bool = true,
                   _ action: (IssueStore) throws -> T) throws -> T {
        try store.files.access(create: create, recover: recover, whenMissing: { root in
            // Keep reads empty even if another process creates the directory before the action completes.
            try action(IssueStore(files: FileStore(root: root, emptySnapshot: true)))
        }) {
            try store.validate()
            return try action(store)
        }
    }

    func resolve(_ selector: String?, store: IssueStore, localRequired: Bool = false,
                 allowingRegistration: Bool = false, localSettings: LocalSettings) throws -> Context {
        if let selector, let record = try store.repository(selector) {
            let checkout = try checkout(for: record, registry: localSettings, requireUnique: true)
            if localRequired, checkout == nil { throw BranchLinkError.missing("No local clone for this repository ID. Run repo add or specify a path.") }
            return Context(record: record, local: checkout, pendingChange: nil)
        }
        let location = selector.map { localFile($0, relativeTo: cwd) } ?? cwd
        let local = try git.repository(at: location)
        let existing = localSettings.clones.first { $0.commonDir == local.commonDir.path }
        if let remote = local.remote {
            let saved = try store.repository(remote.id)
            let changed = existing.map { $0.id != remote.id } ?? false
            guard !changed || allowingRegistration else {
                throw BranchLinkError.input("This clone's origin changed. Run branchlink repo add to confirm the new identity.")
            }
            let confirmation: String?
            if changed {
                confirmation = "The origin changed. Register this clone under \(remote.id)?"
            } else if existing == nil, local.remoteCount > 1, allowingRegistration {
                confirmation = "Multiple remotes are configured. Register this clone using origin (\(remote.id))?"
            } else {
                confirmation = nil
            }
            let record = saved ?? RepositoryRecord(id: remote.id, name: remote.name, remoteURL: remote.safeURL)
            return Context(record: record, local: local, pendingChange: confirmation)
        }
        if let existing, UUID(uuidString: existing.id) != nil {
            let record = try store.repository(existing.id) ??
                RepositoryRecord(id: existing.id, name: local.root.lastPathComponent, remoteURL: nil)
            return Context(record: record, local: local, pendingChange: nil)
        }
        if !allowingRegistration {
            throw BranchLinkError.missing("This remote-less repository is unregistered. Run branchlink repo add or link.")
        }
        let record = RepositoryRecord(id: UUID().uuidString.lowercased(), name: local.root.lastPathComponent, remoteURL: nil)
        let confirmation: String?
        if existing != nil {
            confirmation = "The previous origin is unavailable. Register this clone with a new repository UUID?"
        } else if local.remoteCount > 0 {
            confirmation = "There is no normalizable origin. Register the repository with a UUID?"
        } else {
            confirmation = nil
        }
        return Context(record: record, local: local, pendingChange: confirmation)
    }

    func checkout(for record: RepositoryRecord, registry: LocalSettings, requireUnique: Bool) throws -> LocalRepository? {
        func matches(_ local: LocalRepository) -> Bool {
            if let remote = local.remote { return remote.id == record.id }
            return record.remoteURL == nil && registry.clones.contains { $0.commonDir == local.commonDir.path && $0.id == record.id }
        }
        if let current = try? git.repository(at: cwd), matches(current) { return current }
        let registered = registry.clones.filter { $0.id == record.id }
        var available: [LocalRepository] = []
        for clone in registered {
            let checkout = clone.paths.lazy.compactMap { try? git.repository(at: localFile($0)) }
                .first { $0.commonDir.path == clone.commonDir && matches($0) }
            if let checkout { available.append(checkout) }
        }
        if available.count > 1 {
            if requireUnique { throw BranchLinkError.input("Multiple local clones match. Specify a clone path with --repo.") }
            return nil
        }
        return available.first
    }

    func register(_ repo: LocalRepository, as id: String, registryLockHeld: Bool = false) throws {
        try registry.change(lockHeld: registryLockHeld) { settings in
            let existing = settings.clones.first { $0.commonDir == repo.commonDir.path }
            let paths = Array(Set((existing?.paths ?? []) + [repo.root.path])).sorted()
            settings.clones.removeAll { $0.commonDir == repo.commonDir.path }
            settings.clones.append(CloneEntry(id: id, commonDir: repo.commonDir.path, paths: paths))
            settings.clones.sort { ($0.id, $0.commonDir) < ($1.id, $1.commonDir) }
        }
    }

    func holdsRegistryLock(_ store: IssueStore) -> Bool {
        // The data directory can also be the local settings directory.
        !store.files.emptySnapshot && store.files.root.path == registry.files.root.resolvingSymlinksInPath().path
    }

    func saveBranchRecord(_ record: BranchRecord, context: Context, repo: LocalRepository, store: IssueStore) throws {
        let id = context.record.id
        var files = [store.branchPath(id, record): try FileStore.jsonData(record)]
        let isNewRepository = try store.repository(id) == nil
        if isNewRepository {
            files[store.repositoryPath(id)] = try FileStore.jsonData(context.record)
        }
        let writes = try store.prepare(files)
        // Keep the repository UUID available for retries if the data write fails.
        if isNewRepository { try register(repo, as: id, registryLockHeld: holdsRegistryLock(store)) }
        try store.files.commit(writes)
    }

    package func addRepository(path: String, scope: Scope, confirm: (String) throws -> Void) throws -> RepositoryView {
        let store = try store(scope)
        let localSettings = try registry.load()
        let context = try access(store) { store in
            if let id = scope.repository {
                guard let record = try store.repository(id) else { throw BranchLinkError.missing("The repository ID is not stored.") }
                let repo = try git.repository(at: localFile(path, relativeTo: cwd))
                guard record.remoteURL == nil ? repo.remote == nil : repo.remote?.id == record.id else {
                    throw BranchLinkError.input("The clone does not match the selected repository identity.")
                }
                let entry = localSettings.clones.first { $0.commonDir == repo.commonDir.path }
                let change = entry.map { $0.id != id } ?? false
                return Context(record: record, local: repo,
                               pendingChange: change ? "Remap this clone to \(id)?" : nil)
            }
            return try resolve(path, store: store, allowingRegistration: true, localSettings: localSettings)
        }
        if let change = context.pendingChange { try confirm(change) }
        let repo = try requireLocal(context)
        let record = try access(store, create: true) { store in
            let latest = try registry.load()
            var record = context.record
            if scope.repository == nil, repo.remote == nil, context.pendingChange == nil,
               let known = latest.clones.first(where: { $0.commonDir == repo.commonDir.path }),
               UUID(uuidString: known.id) != nil {
                record = try store.repository(known.id) ??
                    RepositoryRecord(id: known.id, name: repo.root.lastPathComponent, remoteURL: nil)
            }
            if let persisted = try store.repository(record.id) {
                record = persisted
            } else {
                try store.files.commit(store.prepare([store.repositoryPath(record.id): FileStore.jsonData(record)]))
            }
            try register(repo, as: record.id)
            return record
        }
        return try repositoryView(record, local: repo)
    }

    package func repositories(scope: Scope) throws -> [RepositoryView] {
        let store = try store(scope)
        let records = try access(store) { try $0.repositories() }
        return try records.map { try repositoryView($0, local: nil) }
    }

    package func repository(scope: Scope) throws -> RepositoryView {
        let store = try store(scope)
        let settings = try registry.load()
        let context = try access(store) { try resolve(scope.repository, store: $0, localSettings: settings) }
        return try repositoryView(context.record, local: context.local)
    }

    private func repositoryView(_ record: RepositoryRecord, local: LocalRepository?) throws -> RepositoryView {
        let paths = try registry.load().clones.filter { $0.id == record.id }.flatMap(\.paths)
        return RepositoryView(repository: record, paths: Array(Set(paths + (local.map { [$0.root.path] } ?? []))).sorted())
    }

    package func locateRepository(id: String, scope: Scope) throws -> String {
        let store = try store(scope)
        let settings = try registry.load()
        return try access(store) { store in
            guard let record = try store.repository(id) else { throw BranchLinkError.missing("The repository ID is not stored.") }
            guard let repo = try checkout(for: record, registry: settings, requireUnique: true) else {
                throw BranchLinkError.missing("No available local clone for this repository ID.")
            }
            return repo.root.path
        }
    }

    package func removeRepository(id: String) throws {
        try registry.change {
            guard $0.clones.contains(where: { $0.id == id }) else { throw BranchLinkError.missing("The repository has no local registration.") }
            $0.clones.removeAll { $0.id == id }
        }
    }

    func effectiveSettings(_ local: LocalSettings, record: RepositoryRecord?) -> [String: String] {
        Settings.defaults.merging(local.settings) { _, value in value }.merging(record?.settings ?? [:]) { _, value in value }
    }

    package func settings(scope: Scope, globalOnly: Bool, localOnly: Bool = false) throws -> [String: String] {
        let settings = try registry.load()
        var record: RepositoryRecord?
        let path = scope.dataDirectory ?? settings.settings["storage.path"] ?? Settings.defaultDataDirectory
        let root = localFile(path, relativeTo: cwd).resolvingSymlinksInPath()
        if !globalOnly {
            let store = IssueStore(files: FileStore(root: root, git: git))
            record = try access(store) { store in
                if !localOnly && scope.repository == nil && store.files.emptySnapshot { return nil }
                do { return try resolve(scope.repository, store: store, localSettings: settings).record }
                catch let error as BranchLinkError where error.exitCode == 4 && scope.repository == nil && !localOnly { return nil }
            }
        }
        if localOnly { return record?.settings ?? [:] }
        var effective = effectiveSettings(settings, record: record)
        effective["storage.path"] = root.path
        return effective
    }

    package func configure(key: String, value: String, local: Bool, scope: Scope) throws {
        try Settings.validate(key, value, local: local)
        if !local {
            let setting = key == "storage.path" ? localFile(value, relativeTo: cwd).path : value
            try registry.change { $0.settings[key] = setting }
            return
        }
        let store = try store(scope)
        let settings = try registry.load()
        try access(store, create: true) { store in
            let context = try resolve(scope.repository, store: store, localSettings: settings)
            var record = try store.repository(context.record.id) ?? context.record
            record.settings[key] = value
            try store.files.commit(store.prepare([store.repositoryPath(record.id): FileStore.jsonData(record)]))
        }
    }

    func requireLocal(_ context: Context) throws -> LocalRepository {
        guard let local = context.local else { throw BranchLinkError.missing("This repository has no unambiguous local clone.") }
        return local
    }

    func fetch(_ reference: IssueReference, comments: Bool) async throws -> IssueSnapshot {
        guard let provider = providers.first(where: { $0.supports(url: reference.url) }) else {
            throw BranchLinkError.input("The issue provider is unavailable.")
        }
        let issue = try await provider.fetch(url: reference.url, includeComments: comments)
        guard issue.key == reference.key else { throw BranchLinkError(5, "provider_response", "The provider returned a different issue.") }
        try issue.validate()
        return issue
    }

    package func testAuthentication(_ reference: IssueReference) async throws {
        _ = try await fetch(reference, comments: false)
    }
}
