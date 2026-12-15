import Foundation

package enum SearchField: String, CaseIterable, Sendable { case title, body, comments, branch }
package enum LinkSort: String, CaseIterable, Sendable { case created, updated, branch, title }

package struct SavedIssue: Encodable, Sendable {
    package var issue: IssueSnapshot
    package let path: String
    package let metadata: [String: String]

    private enum CodingKeys: String, CodingKey { case issue, path }
}

package struct LinkedIssue: Encodable, Sendable {
    package let repositoryId: String
    package let branch: String
    package let branchId: UUID
    package let state: BranchState
    package let provider: Provider
    package let title: String
    package let url: URL
    package let status: IssueStatus
    package let fetchedAt: Date
    package let createdAt: Date
    package let updatedAt: Date
    package var excerpt: String?
    package let body: String?
}

package struct Selection: Sendable {
    package var scope: Scope
    package var allRepositories = false
    package var state: BranchState?
    package var provider: Provider?
    package var status: IssueStatus?
    package var fields: [SearchField] = []
    package var sort: LinkSort = .updated
    package var limit: Int?
    package var anyTerm = false
    package var regex = false

    package init(scope: Scope) { self.scope = scope }
}

private struct IssueMatcher {
    let phrases: [String]
    let pattern: NSRegularExpression?
    let any: Bool

    init(_ query: String, regex: Bool, any: Bool) throws {
        guard !query.trimmed.isEmpty else { throw BranchLinkError.input("Search requires a non-empty query.") }
        if regex {
            do { pattern = try NSRegularExpression(pattern: query, options: [.caseInsensitive]) }
            catch { throw BranchLinkError.input("Invalid regular expression.") }
            phrases = []
        } else {
            pattern = nil
            phrases = query.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        self.any = any
    }

    func match(_ fields: [String]) -> String? {
        if let pattern {
            for field in fields {
                if let result = pattern.firstMatch(in: field, range: NSRange(field.startIndex..., in: field)),
                   let range = Range(result.range, in: field) {
                    return snippet(field, around: range)
                }
            }
            return nil
        }
        var first: String?
        for phrase in phrases {
            var found = false
            for field in fields {
                if let range = field.range(of: phrase, options: [.caseInsensitive]) {
                    let excerpt = snippet(field, around: range)
                    if any { return excerpt }
                    if first == nil { first = excerpt }
                    found = true
                    break
                }
            }
            if !found { return nil }
        }
        return first
    }

    private func snippet(_ text: String, around range: Range<String.Index>) -> String {
        let start = text.index(range.lowerBound, offsetBy: -35, limitedBy: text.startIndex) ?? text.startIndex
        let matchEnd = text.index(range.lowerBound, offsetBy: 80, limitedBy: range.upperBound) ?? range.upperBound
        let end = text.index(matchEnd, offsetBy: 45, limitedBy: text.endIndex) ?? text.endIndex
        return (start == text.startIndex ? "" : "…") +
            text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ") +
            (end == text.endIndex ? "" : "…")
    }
}

extension BranchLink {
    package func savedIssue(for result: LinkedIssue, scope: Scope) throws -> IssueSnapshot {
        let reference = try IssueReference(result.url.absoluteString)
        return try access(store(scope)) { store in
            try store.requiredIssue(result.repositoryId, reference.key)
        }
    }

    package func savedIssues(scope: Scope, branch: String?, lastBranch: Bool = false) throws -> (branch: String, issues: [SavedIssue]) {
        let localSettings = try registry.load()
        let store = try store(scope)
        return try access(store) { store in
            let context = try resolve(scope.repository, store: store, localSettings: localSettings)
            let name = try lastBranch ? git.lastMergedBranch(in: requireLocal(context)) : branchName(branch, context: context)
            let records = try selectedRecords(name, context: context, store: store)
            var seen: Set<String> = []
            let issues = try records.flatMap { record in
                try record.issueKeys.filter { seen.insert($0).inserted }.map { key in
                    try SavedIssue(issue: store.requiredIssue(context.record.id, key),
                                   path: store.files.file(store.issuePath(context.record.id, key)).path,
                                   metadata: record.metadata ?? [:])
                }
            }
            guard !issues.isEmpty else { throw BranchLinkError.missing("No saved issues for this branch.") }
            return (name, issues)
        }
    }

    package func linkedIssues(_ selection: Selection, query: String? = nil, includeBody: Bool = false) throws -> [LinkedIssue] {
        guard selection.limit.map({ $0 >= 0 }) ?? true else { throw BranchLinkError.input("Limit must be zero or greater.") }
        let matcher = try query.map { try IssueMatcher($0, regex: selection.regex, any: selection.anyTerm) }
        let settings = try registry.load()
        let store = try store(selection.scope)
        return try access(store) { store in
            let contexts = try contexts(selection, store: store, localSettings: settings)
            var results: [LinkedIssue] = []
            for context in contexts {
                let id = context.record.id
                let refs = try context.local.map { try git.branches(in: $0) }
                var snapshots: [String: IssueSnapshot] = [:]
                for branch in try store.branches(id) where !branch.issueKeys.isEmpty {
                    let state = try state(of: branch, refs: refs, local: context.local)
                    if let requested = selection.state, state != requested { continue }
                    for key in branch.issueKeys {
                        let issue = try snapshots[key] ?? store.requiredIssue(id, key)
                        snapshots[key] = issue
                        if let provider = selection.provider, provider != issue.provider { continue }
                        if let status = selection.status, status != issue.status { continue }
                        let excerpt: String?
                        if let matcher {
                            let fields = selection.fields.isEmpty ? SearchField.allCases : selection.fields
                            let values = fields.flatMap { field -> [String] in
                                switch field {
                                case .title: [issue.title]
                                case .body: [issue.body]
                                case .comments: issue.comments ?? []
                                case .branch: [branch.name]
                                }
                            }
                            guard let match = matcher.match(values) else { continue }
                            excerpt = match
                        } else {
                            excerpt = nil
                        }
                        results.append(LinkedIssue(repositoryId: id, branch: branch.name, branchId: branch.id,
                                                   state: state, provider: issue.provider, title: issue.title,
                                                   url: issue.url, status: issue.status, fetchedAt: issue.fetchedAt,
                                                   createdAt: branch.createdAt, updatedAt: branch.updatedAt,
                                                   excerpt: excerpt, body: includeBody ? issue.body : nil))
                    }
                }
            }
            results.sort { first, second in
                switch selection.sort {
                case .created where first.createdAt != second.createdAt: return first.createdAt > second.createdAt
                case .updated where first.updatedAt != second.updatedAt: return first.updatedAt > second.updatedAt
                case .branch where first.branch != second.branch: return first.branch < second.branch
                case .title where first.title != second.title: return first.title.localizedStandardCompare(second.title) == .orderedAscending
                default:
                    return (first.repositoryId, first.branch, first.branchId.uuidString, first.url.absoluteString) <
                        (second.repositoryId, second.branch, second.branchId.uuidString, second.url.absoluteString)
                }
            }
            return Array(results.prefix(selection.limit ?? results.count))
        }
    }

    func contexts(_ selection: Selection, store: IssueStore, localSettings: LocalSettings) throws -> [Context] {
        if selection.allRepositories {
            guard selection.scope.repository == nil else { throw BranchLinkError.input("--repo and --all-repos are mutually exclusive.") }
            return try store.repositories().map { repo in
                try Context(record: repo, local: checkout(for: repo, registry: localSettings, requireUnique: false), pendingChange: nil)
            }
        }
        return [try resolve(selection.scope.repository, store: store, localSettings: localSettings)]
    }

    private func state(of branch: BranchRecord, refs: Set<String>?, local: LocalRepository?) throws -> BranchState {
        guard let refs, let local else { return .unknown }
        guard refs.contains(branch.name) else { return .missing }
        let commit = try git.commit("refs/heads/" + branch.name, in: local)
        let birth = try git.creation(of: branch.name, in: local)
        return try matches(branch, commit: commit, birth: birth, in: local) ? .active : .missing
    }

    package func switchCandidates(scope: Scope, query: String?, reference: IssueReference?) throws -> [String] {
        var selection = Selection(scope: scope)
        selection.state = .active
        let issues = try linkedIssues(selection, query: query)
        return Set(issues.filter { issue in
            guard let reference else { return true }
            return (try? IssueReference(issue.url.absoluteString).key) == reference.key
        }.map(\.branch)).sorted()
    }

    package func switchBranch(scope: Scope, branch: String) throws {
        try git.switchBranch(branch, in: switchRepository(scope: scope))
    }

    package func switchToLastMergedBranch(scope: Scope) throws -> String {
        let local = try switchRepository(scope: scope)
        let branch = try git.lastMergedBranch(in: local)
        try git.switchBranch(branch, in: local)
        return branch
    }

    private func switchRepository(scope: Scope) throws -> LocalRepository {
        let settings = try registry.load()
        // An explicit local path or the current checkout can be switched without
        // initializing storage when the user does not need a saved link.
        if scope.repository == nil || scope.repository.map({ FileManager.default.fileExists(atPath: localFile($0, relativeTo: cwd).path) }) == true {
            return try git.repository(at: scope.repository.map { localFile($0, relativeTo: cwd) } ?? cwd)
        }
        let store = try store(scope)
        return try access(store) { store in
            try requireLocal(resolve(scope.repository, store: store, localRequired: true, localSettings: settings))
        }
    }
}
