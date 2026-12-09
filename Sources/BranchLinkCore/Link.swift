import Foundation

package enum LinkTarget: Sendable {
    case current
    case existing(String)
    case create(String?)
}

package struct LinkOptions: Sendable {
    package var scope: Scope
    package var reference: IssueReference
    package var source: IssueSource
    package var manual: IssueSnapshot?
    package var target: LinkTarget?
    package var base: String?
    package var prefix: String?
    package var count: Int?
    package var useAI = true
    package var noSwitch = false
    package var comments = false
    package var replace = false
    package var dryRun = false
    package var offline = false

    package init(scope: Scope, reference: IssueReference, source: IssueSource,
                 manual: IssueSnapshot? = nil, target: LinkTarget? = nil) {
        self.scope = scope
        self.reference = reference
        self.source = source
        self.manual = manual
        self.target = target
    }
}

package struct LinkResult: Encodable, Sendable {
    let schemaVersion = 1
    let ok = true
    package let repositoryId: String
    package let branch: String
    package let issueKey: String
    package let createdBranch: Bool
    package let switched: Bool
    package let dryRun: Bool
    package let candidates: [String]
    package let baseRef: String?
    package let wouldCreateBranch: Bool
    package let wouldSwitch: Bool
    package let confirmations: [String]
}

package struct LinkInteraction: Sendable {
    let chooseTarget: @Sendable (String?, [String]) throws -> LinkTarget
    let chooseName: @Sendable ([String]) throws -> String
    let confirm: @Sendable (String) throws -> Void

    package init(chooseTarget: @escaping @Sendable (String?, [String]) throws -> LinkTarget,
                 chooseName: @escaping @Sendable ([String]) throws -> String,
                 confirm: @escaping @Sendable (String) throws -> Void) {
        self.chooseTarget = chooseTarget
        self.chooseName = chooseName
        self.confirm = confirm
    }
}

extension BranchLink {
    package func link(_ options: LinkOptions, interaction: LinkInteraction) async throws -> LinkResult {
        if options.offline && options.source != .manual && options.source != .cache {
            throw BranchLinkError.input("--offline requires --source manual or --source cache.")
        }
        let store = try store(options.scope, recover: !options.dryRun)
        let localSettings = try registry.load(recover: !options.dryRun)
        let context = try access(store, recover: !options.dryRun) { store in
            try resolve(options.scope.repository, store: store, localRequired: true,
                        allowingRegistration: true, localSettings: localSettings)
        }
        let local = try requireLocal(context)
        var confirmations: [String] = []
        func confirm(_ question: String) throws {
            if options.dryRun { confirmations.append(question) }
            else { try interaction.confirm(question) }
        }
        if let change = context.pendingChange { try confirm(change) }
        let settings = effectiveSettings(localSettings, record: context.record)
        let issue: IssueSnapshot
        switch options.source {
        case .manual:
            guard let manual = options.manual, manual.key == options.reference.key else {
                throw BranchLinkError.input("Manual retrieval requires a title and body or Issue JSON on stdin.")
            }
            issue = manual
        case .cache:
            issue = try access(store, recover: !options.dryRun) { store in
                guard let cached = try store.issue(context.record.id, options.reference.key) else {
                    throw BranchLinkError.missing("No saved snapshot for this issue in the selected repository.")
                }
                return cached
            }
        case .auto, .api:
            issue = try await fetch(options.reference, comments: options.comments || settings["issue.fetchComments"] == "true")
        }
        let existing = try git.branches(in: local)
        let target = try options.target ?? interaction.chooseTarget(try? git.currentBranch(in: local), existing.sorted())
        let branch: String
        let base: String?
        let candidates: [String]
        let switchTo: Bool
        switch target {
        case .current:
            branch = try git.currentBranch(in: local)
            base = nil
            candidates = []
            switchTo = false
        case .existing(let name):
            branch = name
            base = nil
            candidates = []
            switchTo = false
        case .create(let name):
            base = options.base ?? settings["branch.base"] ?? "HEAD"
            switchTo = !options.noSwitch && settings["branch.autoSwitch"] != "false"
            if let name {
                candidates = []
                branch = name
            } else {
                let count = options.count ?? Int(settings["branch.candidates"] ?? "") ?? 3
                let maxLength = Int(settings["branch.maxLength"] ?? "") ?? 60
                candidates = try await naming.names(
                    for: issue, prefix: options.prefix, count: count, maxLength: maxLength,
                    language: settings["branch.language"] ?? "en",
                    includeID: settings["branch.includeIssueId"] != "false",
                    prefixes: (settings["branch.prefixes"] ?? "").split(separator: ",").map { String($0).trimmed },
                    useAI: options.useAI && settings["ai.provider"] == "apple"
                ) { try git.validBranch($0, in: local) && git.available($0, among: existing) }
                branch = try interaction.chooseName(candidates)
            }
        }
        try git.validateBranch(branch, in: local)
        let commit: String
        if let base {
            guard git.available(branch, among: existing) else { throw BranchLinkError.input("A local ref conflicts with the new branch name.") }
            commit = try git.commit(base, in: local)
            if switchTo { try git.validateWorkingTree(in: local) }
        } else {
            guard existing.contains(branch) else { throw BranchLinkError.missing("The local branch does not exist.") }
            commit = try git.commit("refs/heads/" + branch, in: local)
        }

        return try access(store, create: !options.dryRun, recover: !options.dryRun) { store in
            let latest = try registry.load(recover: !options.dryRun)
            let registeredID = latest.clones.first { $0.commonDir == local.commonDir.path }?.id
            var repository = context.record
            if local.remote == nil, let registeredID, registeredID != context.record.id, context.pendingChange == nil {
                guard options.scope.repository != context.record.id else {
                    throw BranchLinkError.input("The local clone registration changed. Select the repository again.")
                }
                if UUID(uuidString: registeredID) != nil {
                    repository = try store.repository(registeredID) ??
                        RepositoryRecord(id: registeredID, name: local.root.lastPathComponent, remoteURL: nil)
                } else {
                    throw BranchLinkError.input("The local clone registration changed. Confirm its identity with repo add.")
                }
            }
            let branches = try git.branches(in: local)
            let gitIdentity = try git.repository(at: local.root)
            guard gitIdentity.commonDir.path == local.commonDir.path, gitIdentity.remote?.id == local.remote?.id else {
                throw BranchLinkError.git("Git repository identity changed while planning the link.")
            }
            let records = try store.branches(repository.id)
            let prior = records.filter { $0.name == branch }
            let birth = base == nil ? try git.creation(of: branch, in: local) : nil
            let current = base == nil ? try git.commit("refs/heads/" + branch, in: local) : commit
            var matching: [BranchRecord] = []
            if base == nil {
                guard branches.contains(branch) else { throw BranchLinkError.missing("The branch was deleted while planning the link.") }
                for entry in prior where try matches(entry, commit: current, birth: birth, in: local) {
                    matching.append(entry)
                }
                if matching.count > 1 || (matching.isEmpty && !prior.isEmpty) {
                    try confirm("Existing history for \(branch) cannot be matched safely. Create a separate record for this branch?")
                    matching = []
                }
            } else {
                guard git.available(branch, among: branches) else { throw BranchLinkError.input("A local ref conflicts with the new branch name.") }
                if !prior.isEmpty {
                    try confirm("A historical record uses \(branch). Keep it and create a separate record?")
                }
            }
            let previous = matching.first
            let now = clock()
            var record = previous ?? BranchRecord(name: branch, baseRef: base, now: now)
            if options.replace && record.issueKeys.contains(where: { $0 != issue.key }) {
                try confirm("Replace the existing issue links for \(branch)?")
                record.issueKeys = []
            }
            if !record.issueKeys.contains(issue.key) { record.issueKeys.append(issue.key) }
            record.lastKnownCommit = current
            if let birth { record.reflogCreation = birth }
            if record != previous { record.updatedAt = now }

            var snapshot = issue
            let saved = try store.issue(repository.id, issue.key)
            if let saved {
                if options.source == .cache || (issue.source == .api && saved.fetchedAt > issue.fetchedAt) {
                    snapshot = saved
                    if snapshot.comments == nil { snapshot.comments = issue.comments }
                } else {
                    snapshot.notes = saved.notes
                    if snapshot.comments == nil { snapshot.comments = saved.comments }
                }
            }
            var files: [String: Data] = [
                store.branchPath(repository.id, record): try FileStore.jsonData(record),
                store.issuePath(repository.id, issue.key): try IssueMarkdown.encode(snapshot),
            ]
            if try store.repository(repository.id) == nil {
                files[store.repositoryPath(repository.id)] = try FileStore.jsonData(repository)
            }
            for var gone in records where gone.name != branch && !branches.contains(gone.name) && gone.missingSince == nil {
                gone.missingSince = now
                files[store.branchPath(repository.id, gone)] = try FileStore.jsonData(gone)
            }
            var writes = try store.prepare(files)
            if !options.dryRun {
                if base != nil {
                    try git.create(branch, at: commit, switchTo: switchTo, in: local)
                }
                do {
                    if base != nil, let birth = try git.creation(of: branch, in: local) {
                        record.reflogCreation = birth
                        let path = store.branchPath(repository.id, record)
                        files[path] = try FileStore.jsonData(record)
                        writes = try store.prepare(files)
                    }
                    try store.files.commit(writes)
                    try register(local, as: repository.id)
                } catch {
                    let stored = (try? store.issue(repository.id, issue.key)) != nil
                    if base != nil || stored {
                        let help = "Check git status in the repository. Retry link with --branch \(branch) and without --create to finish registration."
                        throw BranchLinkError(8, "link_partial", "Git or storage changes were made before registration failed.",
                                              details: ["branch": branch, "recovery": help])
                    }
                    throw error
                }
            }
            return LinkResult(repositoryId: repository.id, branch: branch, issueKey: issue.key,
                              createdBranch: base != nil && !options.dryRun, switched: switchTo && !options.dryRun,
                              dryRun: options.dryRun, candidates: candidates, baseRef: base,
                              wouldCreateBranch: base != nil, wouldSwitch: switchTo, confirmations: confirmations)
        }
    }

    func matches(_ record: BranchRecord, commit: String, birth: String?, in repo: LocalRepository) throws -> Bool {
        if record.missingSince != nil { return false }
        if let known = record.reflogCreation, let birth { return known == birth }
        guard let old = record.lastKnownCommit, old != commit else { return true }
        return try git.isAncestor(old, of: commit, in: repo)
    }

    package func unlink(scope: Scope, branch: String?, reference: IssueReference?, all: Bool,
                        confirm: (String) throws -> Void) throws -> Int {
        let store = try store(scope)
        let localSettings = try registry.load()
        return try access(store) { store in
            let context = try resolve(scope.repository, store: store, localSettings: localSettings)
            let name = try branchName(branch, context: context)
            let candidates = try selectedRecords(name, context: context, store: store, requiringMatch: true)
            guard !candidates.isEmpty else { throw BranchLinkError.missing("No links for this branch.") }
            guard candidates.count == 1, var record = candidates.first else {
                throw BranchLinkError.input("Multiple historical records match this branch.")
            }
            let removed: Int
            if all {
                removed = record.issueKeys.count
                if removed > 0 { try confirm("Remove all \(removed) issue links from \(name)?") }
                record.issueKeys = []
            } else if let reference, let index = record.issueKeys.firstIndex(of: reference.key) {
                record.issueKeys.remove(at: index)
                removed = 1
            } else {
                throw BranchLinkError.missing("This issue is not linked to the branch.")
            }
            if removed > 0 {
                record.updatedAt = clock()
                try store.files.commit([store.branchPath(context.record.id, record): FileStore.jsonData(record)])
            }
            return removed
        }
    }

    func branchName(_ explicit: String?, context: Context) throws -> String {
        if let explicit {
            if let repo = context.local { try git.validateBranch(explicit, in: repo) }
            return explicit
        }
        return try git.currentBranch(in: requireLocal(context))
    }

    func selectedRecords(_ name: String, context: Context, store: IssueStore, requiringMatch: Bool = false) throws -> [BranchRecord] {
        let records = try store.branches(context.record.id).filter { $0.name == name }
        guard let repo = context.local, try git.branches(in: repo).contains(name), !records.isEmpty else { return records }
        let commit = try git.commit("refs/heads/" + name, in: repo)
        let birth = try git.creation(of: name, in: repo)
        let state = try records.filter { try matches($0, commit: commit, birth: birth, in: repo) }
        if requiringMatch && state.isEmpty {
            throw BranchLinkError.input("The saved records do not match this branch's current history. Link the current branch first.")
        }
        // Archived issues remain available even if no record describes the current incarnation.
        return state.isEmpty ? records : state
    }
}
