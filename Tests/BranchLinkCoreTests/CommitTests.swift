@testable import BranchLinkCore
import Foundation
import Testing

private struct CommitTestModel: CommitMessageModel {
    let response: @Sendable (IssueSnapshot, String) async throws -> CommitSummary

    func summarize(issue: IssueSnapshot, diff: String) async throws -> CommitSummary {
        try await response(issue, diff)
    }

    static let unavailable = Self { _, _ in
        throw BranchLinkError(1, "model_unavailable", "No model")
    }
}

private actor CallCount {
    private(set) var value = 0
    func increment() { value += 1 }
}

@Test(arguments: [
    CommitSummary(subject: "", details: []),
    CommitSummary(subject: "One\r\nTwo", details: []),
    CommitSummary(subject: "One", details: ["Two\u{2028}Three"]),
    CommitSummary(subject: "One", details: ["1", "2", "3", "4"]),
    CommitSummary(subject: "One", details: [" "]),
]) func invalidGeneratedCommitMessagesAreRejected(summary: CommitSummary) throws {
    let snapshot = try issue()
    #expect(throws: BranchLinkError.self) { try summary.message(issueURL: snapshot.url) }
}

@Test func titleModeAddsBlankLineWithoutUsingTheModelAndKeepsFMMessageSeparate() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let app = fixture.service()
    let scope = Scope(dataDirectory: fixture.data.path)
    var link = try manual()
    link.scope = scope
    link.manual?.title = "字幕表示を修正\r\n\n  AirPlay 対応"
    let linked = try await app.link(link, interaction: noPrompt)

    try Data("staged\n".utf8).write(to: fixture.repository.appending(path: "tracked"))
    try fixture.git(["add", "tracked"])
    let fm = try await app.commitMessage(scope: scope, mode: .fm, regenerate: true, committing: false,
                                          model: CommitTestModel { _, _ in CommitSummary(subject: "AI draft", details: []) })
    try fixture.git(["config", "core.editor", ":"])
    let title = try await app.commitMessage(scope: scope, mode: .title, regenerate: false, committing: true,
                                             model: CommitTestModel.unavailable)
    #expect(title == "字幕表示を修正 AirPlay 対応\n\nhttps://github.com/example/app/issues/123\n")
    #expect(try fixture.git(["log", "-1", "--format=%B"]) == title.trimmed)
    #expect(try await app.commitMessage(scope: scope, mode: .title, regenerate: false, committing: false,
                                        model: CommitTestModel.unavailable) == title)
    #expect(try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: false,
                                        model: CommitTestModel.unavailable) == fm)

    let store = try app.store(scope)
    let record = try #require(store.branches(linked.repositoryId).first)
    let path = store.commitMessagePath(linked.repositoryId, record, mode: .title)
    let legacy = "Edited title\nhttps://github.com/example/app/issues/123\n"
    let formatted = "Edited title\n\nhttps://github.com/example/app/issues/123\n"
    try app.access(store) { try $0.files.writeText(legacy, to: path) }
    #expect(try await app.commitMessage(scope: scope, mode: .title, regenerate: false, committing: false,
                                        model: CommitTestModel.unavailable) == formatted)
    #expect(try store.files.read(path) == Data(legacy.utf8))

    try Data("next revision\n".utf8).write(to: fixture.repository.appending(path: "tracked"))
    try fixture.git(["add", "tracked"])
    #expect(try await app.commitMessage(scope: scope, mode: .title, regenerate: false, committing: true,
                                        model: CommitTestModel.unavailable) == formatted)
    #expect(try store.files.read(path) == Data(formatted.utf8))

    try Data("regenerated revision\n".utf8).write(to: fixture.repository.appending(path: "tracked"))
    try fixture.git(["add", "tracked"])
    #expect(try await app.commitMessage(scope: scope, mode: .title, regenerate: true, committing: true,
                                        branch: "main", model: CommitTestModel.unavailable) == title)
    #expect(try fixture.git(["show", "HEAD:tracked"]) == "regenerated revision")
    #expect(try store.files.read(path) == Data(title.utf8))
}

@Test func regenerationUsesStagedDiffAndPreservesPriorMessageOnFailure() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let app = fixture.service()
    let scope = Scope(dataDirectory: fixture.data.path)
    var link = try manual()
    link.scope = scope
    let linkSnapshot = try #require(link.manual)
    _ = try await app.link(link, interaction: noPrompt)
    let calls = CallCount()
    let model = CommitTestModel { snapshot, diff in
        await calls.increment()
        #expect(snapshot.title == linkSnapshot.title)
        #expect(snapshot.body == linkSnapshot.body)
        #expect(snapshot.url == linkSnapshot.url)
        #expect(diff.contains("+staged caption fix"))
        #expect(!diff.contains("unstaged edit"))
        return CommitSummary(subject: "字幕表示を修正", details: ["変更1", "変更2", "変更3"])
    }

    await #expect(throws: BranchLinkError.self) {
        try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: false, model: model)
    }
    await #expect(throws: BranchLinkError.self) {
        try await app.commitMessage(scope: scope, mode: .fm, regenerate: true, committing: false, model: CommitTestModel.unavailable)
    }
    #expect(await calls.value == 0)
    try Data("staged caption fix\n".utf8).write(to: fixture.repository.appending(path: "tracked"))
    try fixture.git(["add", "tracked"])
    try Data("unstaged edit\n".utf8).write(to: fixture.repository.appending(path: "tracked"))

    let head = try fixture.git(["rev-parse", "HEAD"])
    let message = try await app.commitMessage(scope: scope, mode: .fm, regenerate: true, committing: false, model: model)
    #expect(message == "字幕表示を修正\n\nhttps://github.com/example/app/issues/123\n- 変更1\n- 変更2\n- 変更3\n")
    #expect(await calls.value == 1)
    #expect(try fixture.git(["rev-parse", "HEAD"]) == head)

    await #expect(throws: BranchLinkError.self) {
        try await app.commitMessage(scope: scope, mode: .fm, regenerate: true, committing: false, model: CommitTestModel { _, _ in
            CommitSummary(subject: "Invalid\nsubject", details: [])
        })
    }
    await #expect(throws: BranchLinkError.self) {
        try await app.commitMessage(scope: scope, mode: .fm, regenerate: true, committing: false, model: CommitTestModel.unavailable)
    }
    try fixture.git(["restore", "--staged", "tracked"])
    let saved = try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: false, model: CommitTestModel.unavailable)
    #expect(saved == message)
    await #expect(throws: BranchLinkError.self) {
        try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: true, model: CommitTestModel.unavailable)
    }

    try fixture.git(["switch", "-c", "other"])
    await #expect(throws: BranchLinkError.self) {
        try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: false, model: CommitTestModel.unavailable)
    }
    try fixture.git(["switch", "main"])
    var second = try manual(124)
    second.scope = scope
    _ = try await app.link(second, interaction: noPrompt)
    await #expect(throws: BranchLinkError.self) {
        try await app.commitMessage(scope: scope, mode: .fm, regenerate: true, committing: false, model: model)
    }
    #expect(await calls.value == 1)
    #expect(try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: false, model: CommitTestModel.unavailable) == message)
}

@Test func fmRegenerationUsesTargetCommitWhenStagedChangesDoNotApply() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let app = fixture.service()
    let scope = Scope(dataDirectory: fixture.data.path)
    try fixture.git(["switch", "-c", "feature"])
    var link = try manual()
    link.scope = scope
    _ = try await app.link(link, interaction: noPrompt)
    let tracked = fixture.repository.appending(path: "tracked")
    try Data("feature change\n".utf8).write(to: tracked)
    try fixture.git(["add", "tracked"])
    try fixture.git(["commit", "-m", "Feature change"])
    let tip = try fixture.git(["rev-parse", "HEAD"])
    let model = CommitTestModel { _, diff in
        #expect(diff.contains("+feature change"))
        #expect(!diff.contains("+unrelated staged change"))
        return CommitSummary(subject: "Regenerated feature", details: [])
    }
    let initial = try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: true, model: model)
    try Data("unstaged edit\n".utf8).write(to: tracked)
    let kept = try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: true,
                                           model: CommitTestModel.unavailable) { branch in
        #expect(branch == "feature")
        return false
    }
    #expect(kept == initial)
    let confirmed = try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: true,
                                              model: CommitTestModel { _, diff in
        #expect(diff.contains("+feature change"))
        #expect(!diff.contains("unstaged edit"))
        return CommitSummary(subject: "Confirmed regeneration", details: [])
    }) { _ in true }
    #expect(confirmed.hasPrefix("Confirmed regeneration\n"))
    #expect(try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: false,
                                        model: CommitTestModel.unavailable) == confirmed)
    #expect(try fixture.git(["diff", "--", "tracked"]).contains("+unstaged edit"))
    try fixture.git(["restore", "--", "tracked"])
    let current = try await app.commitMessage(scope: scope, mode: .fm, regenerate: true, committing: true, model: model)
    #expect(try fixture.git(["rev-parse", "HEAD"]) == tip)

    try fixture.git(["switch", "main"])
    try fixture.git(["merge", "--no-ff", "feature"])
    let merge = try fixture.git(["rev-parse", "HEAD"])
    try Data("unrelated staged change\n".utf8).write(to: tracked)
    try fixture.git(["add", "tracked"])
    #expect(try await app.commitMessage(scope: scope, mode: .fm, regenerate: true, committing: true,
                                        branch: "feature", model: model) == current)
    try fixture.git(["branch", "-d", "feature"])
    #expect(try await app.commitMessage(scope: scope, mode: .fm, regenerate: true, committing: true,
                                        lastBranch: true, model: model) == current)
    #expect(try fixture.git(["rev-parse", "HEAD"]) == merge)
    #expect(try fixture.git(["show", ":tracked"]) == "unrelated staged change")
}

@Test func committingUsesTheGitEditorPreservesHooksAndSavesOnlySuccessfulEdits() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let app = fixture.service()
    let scope = Scope(dataDirectory: fixture.data.path)
    var link = try manual()
    link.scope = scope
    _ = try await app.link(link, interaction: noPrompt)
    try Data("staged\n".utf8).write(to: fixture.repository.appending(path: "tracked"))
    try fixture.git(["add", "tracked"])
    try Data("unstaged\n".utf8).write(to: fixture.repository.appending(path: "tracked"))

    let editor = fixture.root.appending(path: "editor")
    func executable(_ script: String, at url: URL) throws {
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    try fixture.git(["config", "core.editor", "'\(editor.path)'"])
    try executable("#!/bin/sh\n: > \"$1\"\n", at: editor)
    let head = try fixture.git(["rev-parse", "HEAD"])
    let model = CommitTestModel { _, _ in CommitSummary(subject: "Initial draft", details: []) }
    await #expect(throws: BranchLinkError.self) {
        try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: true, model: model)
    }
    #expect(try fixture.git(["rev-parse", "HEAD"]) == head)
    let draft = "Initial draft\n\nhttps://github.com/example/app/issues/123\n"
    #expect(try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: false, model: CommitTestModel.unavailable) == draft)

    try executable("#!/bin/sh\nkill -INT \"$$\"\n", at: editor)
    do {
        _ = try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: true, model: CommitTestModel.unavailable)
        Issue.record("Expected Git to report the editor's SIGINT.")
    } catch let error as BranchLinkError {
        #expect(error.exitCode == 130)
    }
    #expect(try fixture.git(["rev-parse", "HEAD"]) == head)
    #expect(try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: false, model: CommitTestModel.unavailable) == draft)

    let hooks = fixture.root.appending(path: "hooks")
    try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: false)
    try fixture.git(["config", "core.hooksPath", hooks.path])
    try executable("#!/bin/sh\nprintf '\\nReviewed-by: Local Hook\\n' >> \"$1\"\n", at: hooks.appending(path: "commit-msg"))
    try executable("""
    #!/bin/sh
    grep -Fxq 'Initial draft' "$1" && grep -Fxq 'https://github.com/example/app/issues/123' "$1" || exit 1
    printf 'Edited subject\n\nEdited body\n' > "$1"

    """, at: editor)
    let edited = try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: true, model: CommitTestModel.unavailable)
    #expect(edited == "Edited subject\n\nEdited body\n\nReviewed-by: Local Hook\n")
    #expect(try fixture.git(["show", "HEAD:tracked"]) == "staged")
    #expect(try fixture.git(["diff", "--", "tracked"]).contains("+unstaged"))
    #expect(try await app.commitMessage(scope: scope, mode: .fm, regenerate: false, committing: false, model: CommitTestModel.unavailable) == edited)
}

@Test func recentMergeSourcesCountRepeatedBranchesOnce() throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    for branch in ["first", "second", "second"] {
        try fixture.git(["switch", "-C", branch])
        try fixture.git(["commit", "--allow-empty", "-m", branch])
        try fixture.git(["switch", "main"])
        try fixture.git(["merge", "--ff-only", branch])
    }

    let git = GitClient()
    let repo = try git.repository(at: fixture.repository)
    let sources = try git.recentMergeSources(in: repo, limit: 2)
    #expect(sources.map(\.name) == ["second", "first"])
    #expect(try sources.first?.ref == fixture.git(["rev-parse", "second"]))
}
