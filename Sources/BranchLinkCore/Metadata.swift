import Foundation

package enum MetadataChange: Sendable {
    case set(String, String)
    case unset(String)
    case clear

    var createsRecord: Bool {
        if case .set = self { return true }
        return false
    }

    func apply(to entries: inout [String: String]) throws {
        switch self {
        case let .set(key, value):
            entries[key] = value
        case let .unset(key):
            guard entries.removeValue(forKey: key) != nil else {
                throw BranchLinkError.missing("Metadata key not found.")
            }
        case .clear:
            entries.removeAll()
        }
    }
}

extension BranchLink {
    package func metadata(scope: Scope, lastBranch: Bool = false) throws -> [String: String] {
        let store = try store(scope)
        return try access(store) { store in
            let target = try metadataBranch(scope: scope, store: store, lastBranch: lastBranch)
            return target.record?.metadata ?? [:]
        }
    }

    package func changeMetadata(scope: Scope, change: MetadataChange, lastBranch: Bool = false) throws {
        let store = try store(scope)
        try access(store, create: change.createsRecord) { store in
            let (context, repo, name, mergedRef, previous) = try metadataBranch(scope: scope, store: store, lastBranch: lastBranch)
            let existing = previous?.metadata ?? [:]
            var entries = existing
            try change.apply(to: &entries)
            guard entries != existing else { return }

            let now = clock()
            var record = previous ?? BranchRecord(name: name, baseRef: nil, now: now)
            if previous == nil {
                if let mergedRef, try !git.branches(in: repo).contains(name) {
                    record.lastKnownCommit = try git.commit(mergedRef, in: repo)
                    record.missingSince = now
                } else {
                    record.lastKnownCommit = try git.commit("refs/heads/" + name, in: repo)
                    record.reflogCreation = try git.creation(of: name, in: repo)
                }
            }
            record.metadata = entries.isEmpty ? nil : entries
            record.updatedAt = now

            let id = context.record.id
            var files = [store.branchPath(id, record): try FileStore.jsonData(record)]
            let isNewRepository = try store.repository(id) == nil
            if isNewRepository {
                files[store.repositoryPath(id)] = try FileStore.jsonData(context.record)
            }
            let writes = try store.prepare(files)
            // Keep the repository UUID available for retries even if the first write fails.
            if isNewRepository { try register(repo, as: id, registryLockHeld: holdsRegistryLock(store)) }
            try store.files.commit(writes)
        }
    }

    private func metadataBranch(scope: Scope, store: IssueStore, lastBranch: Bool) throws
        -> (context: Context, repo: LocalRepository, name: String, mergedRef: String?, record: BranchRecord?) {
        let settings = try holdsRegistryLock(store) ? registry.read() : registry.load()
        let context = try resolve(scope.repository, store: store, localRequired: true,
                                  allowingRegistration: true, localSettings: settings)
        if let change = context.pendingChange {
            throw BranchLinkError.input(change + " Run branchlink repo add to confirm.")
        }
        let repo = try requireLocal(context)
        let source = try lastBranch ? git.lastMergeSource(in: repo) : nil
        let name = try source?.name ?? git.currentBranch(in: repo)
        let records = try selectedRecords(name, context: context, store: store, requiringMatch: !lastBranch)
        guard records.count <= 1 else {
            throw BranchLinkError.input("Multiple saved records match the selected branch.")
        }
        return (context, repo, name, source?.ref, records.first)
    }

    private func holdsRegistryLock(_ store: IssueStore) -> Bool {
        // The data directory can also be the local settings directory.
        !store.files.emptySnapshot && store.files.root.path == registry.files.root.resolvingSymlinksInPath().path
    }
}
