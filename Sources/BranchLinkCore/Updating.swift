import Foundation

package struct SyncOptions: Sendable {
    package var scope: Scope
    package var branch: String?
    package var all = false
    package var allRepositories = false
    package var provider: Provider?
    package var comments = false
    package var dryRun = false

    package init(scope: Scope) { self.scope = scope }
}

package struct SyncResult: Encodable, Sendable {
    package let repositoryId: String
    package let issueKey: String
    package let url: URL
    package let status: String
    package let errorCode: String?
    package let message: String?
    package let exitCode: Int32?
}

extension BranchLink {
    package func sync(_ options: SyncOptions) async throws -> [SyncResult] {
        let settings = try registry.load(recover: !options.dryRun)
        let store = try store(options.scope, recover: !options.dryRun)
        let targets = try access(store, recover: !options.dryRun) { store in
            var selection = Selection(scope: options.scope)
            selection.allRepositories = options.allRepositories
            let contexts = try contexts(selection, store: store, localSettings: settings)
            return try contexts.flatMap { context -> [(String, IssueSnapshot, Bool)] in
                let id = context.record.id
                let issues: [IssueSnapshot]
                if options.all || options.allRepositories {
                    issues = try store.allIssues(id)
                } else {
                    let name = try branchName(options.branch, context: context)
                    let records = try selectedRecords(name, context: context, store: store)
                    issues = try Set(records.flatMap(\.issueKeys)).sorted().map { try store.requiredIssue(id, $0) }
                }
                let effective = effectiveSettings(settings, record: context.record)
                let comments = options.comments || effective["issue.fetchComments"] == "true"
                return issues.compactMap { issue in
                    if let provider = options.provider, provider != issue.provider { return nil }
                    return (id, issue, comments)
                }
            }
        }
        var results: [SyncResult] = []
        for (id, previous, comments) in targets {
            var failure: BranchLinkError?
            if !options.dryRun {
                do {
                    let reference = try IssueReference(previous.url.absoluteString)
                    let fetched = try await fetch(reference, comments: comments)
                    try access(store) { store in
                        var snapshot = fetched
                        let current = try store.requiredIssue(id, previous.key)
                        var beforeFetch = previous
                        beforeFetch.notes = current.notes
                        guard beforeFetch == current else {
                            throw BranchLinkError.storage("This snapshot changed during sync. Retry to refresh it.")
                        }
                        snapshot.notes = current.notes
                        snapshot.comments = fetched.comments ?? current.comments
                        try store.files.commit([store.issuePath(id, previous.key): IssueMarkdown.encode(snapshot)])
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as BranchLinkError {
                    failure = error
                } catch {
                    failure = BranchLinkError(1, "sync_error", "Could not update the issue.")
                }
            }
            results.append(SyncResult(repositoryId: id, issueKey: previous.key, url: previous.url,
                                      status: failure == nil ? (options.dryRun ? "planned" : "updated") : "failed",
                                      errorCode: failure?.code, message: failure?.message, exitCode: failure?.exitCode))
        }
        return results
    }

    package func edit(_ selected: SavedIssue, editor: [String]) throws {
        guard let program = editor.first else { throw BranchLinkError.input("Set VISUAL or EDITOR, or pass --editor.") }
        let file = URL(filePath: selected.path)
        let storeRoot = file.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let store = IssueStore(files: FileStore(root: storeRoot, git: git))
        let relative = String(file.path.dropFirst(storeRoot.path.count + 1))
        let original = try access(store) { store in
            guard let data = try store.files.read(relative), try IssueMarkdown.decode(data) == selected.issue else {
                throw BranchLinkError.storage("The saved issue changed. Reopen it before editing.")
            }
            return data
        }

        let folder = FileManager.default.temporaryDirectory.appending(path: "branchlink-edit-\(UUID())")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw BranchLinkError.storage("Could not create a private editor directory.") }
        var keepDraft = false
        defer { if !keepDraft { try? FileManager.default.removeItem(at: folder) } }
        let draft = folder.appending(path: file.lastPathComponent)
        try original.write(to: draft, options: .withoutOverwriting)
        let result = try commands.run(program, Array(editor.dropFirst()) + [draft.path], in: cwd,
                                      environment: [:], interactive: true)
        keepDraft = true
        do {
            if result.status == 130 { throw BranchLinkError(130, "cancelled", "Editing was cancelled.") }
            guard result.status == 0 else { throw BranchLinkError(1, "editor_failed", "The editor returned an error.") }
            let updated = try IssueMarkdown.decode(Data(contentsOf: draft))
            guard updated.key == selected.issue.key, updated.url == selected.issue.url,
                  updated.fetchedAt == selected.issue.fetchedAt, updated.source == selected.issue.source else {
                throw BranchLinkError.storage("Issue identity and retrieval metadata cannot be changed in the editor.")
            }
            try access(store) { store in
                guard try store.files.read(relative) == original else {
                    throw BranchLinkError.storage("The issue changed while editing. Reopen it and edit again.")
                }
                if updated != selected.issue {
                    try store.files.commit([relative: IssueMarkdown.encode(updated)])
                }
            }
            keepDraft = false
        } catch let error as BranchLinkError {
            throw BranchLinkError(error.exitCode, error.code, error.message,
                                  details: (error.details ?? [:]).merging(["draft": draft.path]) { _, path in path })
        } catch {
            throw BranchLinkError(7, "edit_failed", "Could not read or save the edited Markdown.",
                                  details: ["draft": draft.path])
        }
    }
}
