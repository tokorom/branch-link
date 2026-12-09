@testable import BranchLinkCore
import Foundation
import Testing

struct Sandbox {
    let root: URL
    let repository: URL
    let data: URL
    let state: URL

    init(remote: String? = "https://github.com/example/app.git") throws {
        root = FileManager.default.temporaryDirectory.appending(path: "branchlink-tests-\(UUID())")
        repository = root.appending(path: "repo")
        data = root.appending(path: "data")
        state = root.appending(path: "state")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try git(["init", "--quiet", "--initial-branch=main"])
        try git(["config", "user.name", "BranchLink Tests"])
        try git(["config", "user.email", "branchlink@example.invalid"])
        try git(["config", "commit.gpgsign", "false"])
        try git(["config", "core.hooksPath", "/dev/null"])
        try Data("original\n".utf8).write(to: repository.appending(path: "tracked"))
        try git(["add", "tracked"])
        try git(["commit", "--quiet", "-m", "Initial"])
        if let remote { try git(["remote", "add", "origin", remote]) }
    }

    @discardableResult
    func git(_ arguments: [String], at directory: URL? = nil, expect status: Int32 = 0) throws -> String {
        let result = try SystemCommands().run("git", arguments, in: directory ?? repository, environment: [
            "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ])
        try #require(result.status == status, "\(arguments): \(String(decoding: result.stderr, as: UTF8.self))")
        return result.output.trimmed
    }

    func service(providers: [any IssueProvider]? = [], model: any BranchNameModel = MockModel()) -> BranchLink {
        BranchLink(cwd: repository, stateDirectory: state, providers: providers, model: model)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

struct MockModel: BranchNameModel {
    var names: [String] = []
    func suggest(title: String, body: String, language: String, count: Int) async throws -> [String] { names }
}

struct MockIssueProvider: IssueProvider {
    let response: @Sendable (IssueReference, Bool) throws -> IssueSnapshot

    func supports(url: URL) -> Bool { url.host == "github.com" }

    func fetch(url: URL, includeComments: Bool) async throws -> IssueSnapshot {
        try response(IssueReference(url.absoluteString), includeComments)
    }
}

let noPrompt = LinkInteraction(chooseTarget: { _, _ in .current }, chooseName: {
    guard let first = $0.first else { throw BranchLinkError.input("No candidates.") }
    return first
}, confirm: { _ in throw BranchLinkError.input("Unexpected confirmation.") })

func issue(_ number: Int = 123, title: String = "Fix video captions", body: String = "AirPlay の字幕を修正する。") throws -> IssueSnapshot {
    let reference = try IssueReference("https://github.com/example/app/issues/\(number)")
    return IssueSnapshot(reference: reference, title: title, body: body, comments: ["音声の確認"],
                         labels: ["bug"], status: .open, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))
}

func manual(_ number: Int = 123, target: LinkTarget? = .current) throws -> LinkOptions {
    let snapshot = try issue(number)
    return LinkOptions(scope: Scope(), reference: try IssueReference(snapshot.url.absoluteString),
                       source: .manual, manual: snapshot, target: target)
}

@Test func urlAndManualInputValidation() throws {
    let github = try IssueReference("https://github.com/EXAMPLE/App/issues/123?source=private#comment")
    #expect(github.key == "github:github.com/example/app:123")
    #expect(github.url.query == nil)
    let task = try IssueReference("https://app.asana.com/1/42/project/567/task/890")
    #expect(task.key == (try IssueReference("https://app.asana.com/0/567/890/f")).key)
    #expect(throws: BranchLinkError.self) { try IssueReference("https://app.asana.com/1/42/project/567") }
    #expect(throws: BranchLinkError.self) { try IssueReference("https://user:secret@github.com/example/app/issues/123") }
    #expect(throws: BranchLinkError.self) { try IssueReference("https://github.com.example.invalid/example/app/issues/123") }
    #expect(throws: BranchLinkError.self) { try IssueReference("http://github.com/example/app/issues/123") }
    let missing = Data(#"{"schemaVersion":1,"url":"https://github.com/example/app/issues/123","title":"Test","body":""}"#.utf8)
    let empty = Data(#"{"schemaVersion":1,"url":"https://github.com/example/app/issues/123","title":"Test","body":"","comments":[]}"#.utf8)
    #expect(try ManualIssue.snapshot(from: missing, for: github).comments == nil)
    #expect(try ManualIssue.snapshot(from: empty, for: github).comments == [])
    #expect(throws: BranchLinkError.self) { try ManualIssue.snapshot(from: empty, for: task) }
    #expect(throws: BranchLinkError.self) { try ManualIssue.snapshot(from: Data(count: ManualIssue.sizeLimit + 1), for: github) }
}

@Test func markdownRoundTripsAndValidatesManagedSections() throws {
    var snapshot = try issue(body: "\n## コメント\n---\n<!-- branchlink:notes -->\n\\literal\n<<<<<<< example\ntext\n=======\ntext\n>>>>>>> example\n\n")
    snapshot.title = "Issue: \"字幕\"\n二行目"
    snapshot.notes = "<!-- branchlink:body -->\n## Issue本文\n"
    for comments in [nil, [], ["", "## コメント\n<!-- branchlink:comment -->\n\\start", "\n末尾\n"]] as [[String]?] {
        snapshot.comments = comments
        let encoded = try IssueMarkdown.encode(snapshot)
        #expect(try IssueMarkdown.decode(encoded) == snapshot)
        var unknown = String(decoding: encoded, as: UTF8.self)
        unknown = unknown.replacingOccurrences(of: "schemaVersion: 1", with: "schemaVersion: 2")
        #expect(throws: BranchLinkError.self) { try IssueMarkdown.decode(Data(unknown.utf8)) }
    }
    let sample = """
    ---
    schemaVersion: 1
    key: "github:github.com/example/app:123"
    provider: github
    issueId: "123"
    url: "https://github.com/example/app/issues/123"
    title: "字幕"
    status: open
    labels: [bug, iOS]
    fetchedAt: "2026-12-08T08:00:00Z"
    source: api
    ---

    ## Issue本文

    本文

    ## コメント

    未取得。

    ## 開発メモ

    メモ
    """
    let decoded = try IssueMarkdown.decode(Data(sample.utf8))
    #expect(decoded.comments == nil)
    #expect(decoded.labels == ["bug", "iOS"])
    #expect(decoded.notes == "メモ")
    #expect(throws: BranchLinkError.self) {
        try IssueMarkdown.decode(Data(sample.replacingOccurrences(of: "status: open", with: "status: !custom").utf8))
    }
}

@Test func offlineLinksSearchSwitchAndKeepDeletedHistory() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let app = fixture.service()
    try app.configure(key: "storage.path", value: fixture.data.path, local: false, scope: Scope())
    let restarted = fixture.service()
    #expect(try restarted.settings(scope: Scope(), globalOnly: true)["storage.path"] == fixture.data.path)
    _ = try await app.link(manual(), interaction: noPrompt)
    _ = try await app.link(manual(), interaction: noPrompt)
    _ = try await app.link(manual(124), interaction: noPrompt)
    var created = try manual(target: .create(nil))
    created.useAI = false
    created.noSwitch = true
    created.dryRun = true
    created.offline = true
    let plan = try await app.link(created, interaction: noPrompt)
    #expect(plan.candidates.count == 3)
    #expect(plan.wouldCreateBranch && !plan.createdBranch)
    #expect(try fixture.git(["branch", "--list"]) == "* main")
    created.dryRun = false
    let actual = try await app.link(created, interaction: noPrompt)
    #expect(actual.branch == plan.branch && actual.createdBranch && !actual.switched)

    let selection = Selection(scope: Scope())
    #expect(try app.savedIssues(scope: Scope(), branch: nil).issues.count == 2)
    #expect(try app.linkedIssues(selection, query: "airplay 字幕").count == 3)
    #expect(try app.linkedIssues(selection, query: "見つからない").isEmpty)
    #expect(try app.switchCandidates(scope: Scope(), query: nil, reference: created.reference).count == 2)
    try app.switchBranch(scope: Scope(), branch: actual.branch)
    #expect(try fixture.git(["branch", "--show-current"]) == actual.branch)
    try app.switchBranch(scope: Scope(), branch: "main")
    try fixture.git(["branch", "-d", actual.branch])
    let archived = try app.linkedIssues(selection, query: "字幕")
    #expect(archived.first(where: { $0.branch == actual.branch })?.state == .missing)
    #expect(try app.unlink(scope: Scope(), branch: "main", reference: created.reference, all: false) { _ in } == 1)
    var cache = created
    cache.target = .existing("main")
    cache.source = .cache
    cache.manual = nil
    _ = try await app.link(cache, interaction: noPrompt)
    #expect(try app.savedIssues(scope: Scope(), branch: "main").issues.count == 2)
}

@Test func worktreeCloneBackupAndRemoteCredentials() async throws {
    let fixture = try Sandbox(remote: "https://account:fake-credential@GitHub.com/example/App.git?secret=ignored")
    defer { fixture.cleanup() }
    let app = fixture.service()
    try app.configure(key: "storage.path", value: fixture.data.path, local: false, scope: Scope())
    try fixture.git(["init", "--quiet", fixture.data.path])
    _ = try await app.link(manual(), interaction: noPrompt)
    let worktree = fixture.root.appending(path: "worktree")
    try fixture.git(["worktree", "add", "--quiet", "-b", "other", worktree.path])
    let worktreeApp = BranchLink(cwd: worktree, stateDirectory: fixture.state, providers: [])
    #expect(try worktreeApp.repository(scope: Scope()).repository.id == "github.com/example/App")
    try #require(throws: BranchLinkError.self) {
        try app.switchBranch(scope: Scope(), branch: "other")
    }
    let clone = fixture.root.appending(path: "clone")
    try fixture.git(["clone", "--quiet", fixture.repository.path, clone.path])
    try fixture.git(["remote", "set-url", "origin", "git@github.com:example/App.git"], at: clone)
    let added = try app.addRepository(path: clone.path, scope: Scope()) { _ in }
    #expect(added.paths.count == 2)
    try fixture.git(["add", "."], at: fixture.data)
    try fixture.git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
                     "-c", "core.hooksPath=/dev/null", "commit", "--quiet", "-m", "Backup"], at: fixture.data)
    let backup = fixture.root.appending(path: "backup")
    try fixture.git(["clone", "--quiet", fixture.data.path, backup.path])
    let restored = BranchLink(cwd: fixture.root, stateDirectory: fixture.root.appending(path: "other-state"), providers: [])
    let scope = Scope(repository: "github.com/example/App", dataDirectory: backup.path)
    let saved = try restored.savedIssues(scope: scope, branch: "main")
    #expect(saved.issues.count == 1)
    #expect(try restored.linkedIssues(Selection(scope: scope)).first?.state == .unknown)
    #expect(try restored.addRepository(path: clone.path, scope: scope) { _ in }.paths == [clone.path])
    let tracking = try fixture.git(["grep", "-I", "-n", "-E", "fake-credential|secret=|\(fixture.repository.path)"], at: backup, expect: 1)
    #expect(tracking.isEmpty)
}

@Test func rejectsInvalidRefsDetachedHeadAndUnsafeSwitch() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let app = fixture.service()
    try app.configure(key: "storage.path", value: fixture.data.path, local: false, scope: Scope())
    await #expect(throws: BranchLinkError.self) { try await app.link(manual(target: .create("../bad")), interaction: noPrompt) }
    await #expect(throws: BranchLinkError.self) { try await app.link(manual(target: .create("main/ref")), interaction: noPrompt) }
    try fixture.git(["switch", "--quiet", "--detach"])
    await #expect(throws: BranchLinkError.self) { try await app.link(manual(), interaction: noPrompt) }
    _ = try await app.link(manual(target: .existing("main")), interaction: noPrompt)
    try fixture.git(["switch", "--quiet", "-c", "different"])
    let tracked = fixture.repository.appending(path: "tracked")
    try Data("other branch\n".utf8).write(to: tracked)
    try fixture.git(["commit", "--quiet", "-am", "Different"])
    try fixture.git(["switch", "--quiet", "main"])
    try Data("uncommitted\n".utf8).write(to: tracked)
    #expect(throws: BranchLinkError.self) { try app.switchBranch(scope: Scope(), branch: "different") }
    #expect(try fixture.git(["branch", "--show-current"]) == "main")
    #expect(try String(contentsOf: tracked, encoding: .utf8) == "uncommitted\n")
}

@Test func concurrentLinksDoNotLoseRecords() async throws {
    let fixture = try Sandbox(remote: nil)
    defer { fixture.cleanup() }
    let app = fixture.service()
    try app.configure(key: "storage.path", value: fixture.data.path, local: false, scope: Scope())
    try await withThrowingTaskGroup(of: Void.self) { group in
        for number in 1...8 {
            group.addTask { _ = try await app.link(manual(number), interaction: noPrompt) }
        }
        try await group.waitForAll()
    }
    #expect(try app.savedIssues(scope: Scope(), branch: nil).issues.count == 8)
    #expect(try app.repositories(scope: Scope()).count == 1)
}

@Test func onDeviceSuggestionsAreValidatedAndFallbackIsDeterministic() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let app = fixture.service(model: MockModel(names: ["Fast Playback", "Fast Playback", "字幕", "Final Captions"]))
    try app.configure(key: "storage.path", value: fixture.data.path, local: false, scope: Scope())
    try fixture.git(["branch", "fix/123-fast-playback"])
    var request = try manual(target: .create(nil))
    request.dryRun = true
    let preview = try await app.link(request, interaction: noPrompt)
    #expect(preview.candidates.count == 3)
    #expect(preview.candidates.first == "fix/123-final-captions")
    #expect(!preview.candidates.contains("fix/123-fast-playback"))
    try app.configure(key: "branch.includeIssueId", value: "false", local: true, scope: Scope())
    try app.configure(key: "branch.maxLength", value: "18", local: false, scope: Scope())
    request.useAI = false
    let ruleBased = try await app.link(request, interaction: noPrompt)
    #expect(ruleBased.branch.hasPrefix("fix/"))
    #expect(ruleBased.candidates.allSatisfy { $0.utf8.count <= 18 && !$0.contains("123") })
}

@Test func restoredRepositoryWithoutOriginKeepsItsUUID() async throws {
    let fixture = try Sandbox(remote: nil)
    defer { fixture.cleanup() }
    let source = fixture.service()
    try source.configure(key: "storage.path", value: fixture.data.path, local: false, scope: Scope())
    let result = try await source.link(manual(), interaction: noPrompt)
    #expect(UUID(uuidString: result.repositoryId) != nil)
    let state = fixture.root.appending(path: "new-device")
    let restored = BranchLink(cwd: fixture.root, stateDirectory: state, providers: [])
    let scope = Scope(repository: result.repositoryId, dataDirectory: fixture.data.path)
    #expect(try restored.addRepository(path: fixture.repository.path, scope: scope) { _ in }.repository.id == result.repositoryId)
    #expect(try restored.savedIssues(scope: scope, branch: nil).issues.first?.issue.key == result.issueKey)
}
