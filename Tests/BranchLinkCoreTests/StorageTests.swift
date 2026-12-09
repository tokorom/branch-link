@testable import BranchLinkCore
import Foundation
import Testing

@Test func journalRecoversAfterInterruptedMultiFileWrite() throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let broken = FileStore(root: fixture.data, beforeWrite: { path in
        if path == "second.json" { throw CocoaError(.fileWriteOutOfSpace) }
    })
    let data = try FileStore.jsonData(SchemaVersion(schemaVersion: 1))
    #expect(throws: BranchLinkError.self) {
        try broken.access(create: true) { try broken.commit(["first.json": data, "second.json": data]) }
    }
    let intact = FileStore(root: fixture.data)
    #expect(throws: BranchLinkError.self) { try intact.access(recover: false) {} }
    try intact.access {
        let first = try intact.read("first.json")
        let second = try intact.read("second.json")
        #expect(first == data)
        #expect(second == data)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.data.appending(path: ".branchlink-transaction.json").path))
}

@Test func storageRefusesUnknownSchemaAndUnmergedEntries() throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let store = FileStore(root: fixture.data, git: GitClient())
    let current = try FileStore.jsonData(SchemaVersion(schemaVersion: 1))
    let unknown = try FileStore.jsonData(SchemaVersion(schemaVersion: 2))
    try store.access(create: true) { try store.commit(["manifest.json": unknown]) }
    #expect(throws: BranchLinkError.self) {
        try store.access { try store.commit(["manifest.json": current]) }
    }
    #expect(try store.read("manifest.json") == unknown)

    let backup = fixture.root.appending(path: "backup")
    try fixture.git(["init", "--quiet", backup.path])
    let saved = backup.appending(path: "snapshot.md")
    let initial = try IssueMarkdown.encode(issue())
    try initial.write(to: saved)
    try fixture.git(["config", "user.email", "branchlink@example.invalid"], at: backup)
    try fixture.git(["config", "user.name", "Test"], at: backup)
    try fixture.git(["config", "commit.gpgsign", "false"], at: backup)
    try fixture.git(["config", "core.hooksPath", "/dev/null"], at: backup)
    try fixture.git(["add", "."], at: backup)
    try fixture.git(["commit", "--quiet", "-m", "base"], at: backup)
    let branch = try fixture.git(["branch", "--show-current"], at: backup)
    try fixture.git(["switch", "--quiet", "-c", "other"], at: backup)
    try IssueMarkdown.encode(issue(body: "other")).write(to: saved)
    try fixture.git(["commit", "--quiet", "-am", "other edit"], at: backup)
    try fixture.git(["switch", "--quiet", branch], at: backup)
    try IssueMarkdown.encode(issue(body: "current")).write(to: saved)
    try fixture.git(["commit", "--quiet", "-am", "this edit"], at: backup)
    try fixture.git(["merge", "other"], at: backup, expect: 1)
    try initial.write(to: saved) // The index remains unmerged even with clean-looking content.
    let conflicted = FileStore(root: backup, git: GitClient())
    #expect(throws: BranchLinkError.self) {
        try conflicted.access {
            try conflicted.commit(["snapshot.md": IssueMarkdown.encode(issue(body: "overwrite"))])
        }
    }
    #expect(try Data(contentsOf: saved) == initial)
}

@Test func syncPreservesDevelopmentNotesAndCommentsOnSuccessAndFailure() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let initial = fixture.service()
    try initial.configure(key: "storage.path", value: fixture.data.path, local: false, scope: Scope())
    _ = try await initial.link(manual(), interaction: noPrompt)
    let saved = try #require(initial.savedIssues(scope: Scope(), branch: "main").issues.first)
    let path = URL(filePath: saved.path)
    var edited = saved.issue
    edited.notes = "保持する開発メモ"
    try IssueMarkdown.encode(edited).write(to: path)
    let failing = fixture.service(providers: [MockIssueProvider { _, _ in
        throw BranchLinkError(5, "mock_failure", "Test network error.")
    }])
    let failed = try await failing.sync(SyncOptions(scope: Scope()))
    #expect(failed.first?.errorCode == "mock_failure")
    #expect(try IssueMarkdown.decode(Data(contentsOf: path)) == edited)
    let successful = fixture.service(providers: [MockIssueProvider { reference, comments in
        #expect(!comments)
        return IssueSnapshot(reference: reference, title: "New title", body: "新しい本文", source: .api)
    }])
    let synced = try await successful.sync(SyncOptions(scope: Scope()))
    #expect(synced.first?.status == "updated")
    let refreshed = try IssueMarkdown.decode(Data(contentsOf: path))
    #expect(refreshed.body == "新しい本文")
    #expect(refreshed.notes == edited.notes)
    #expect(refreshed.comments == edited.comments)
}

@Test func allSyncIncludesUnlinkedSnapshots() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let app = fixture.service(providers: [MockIssueProvider { reference, _ in
        IssueSnapshot(reference: reference, title: "Orphan refreshed", body: "更新", source: .api)
    }])
    try app.configure(key: "storage.path", value: fixture.data.path, local: false, scope: Scope())
    let request = try manual()
    _ = try await app.link(request, interaction: noPrompt)
    _ = try app.unlink(scope: Scope(), branch: "main", reference: request.reference, all: false) { _ in }
    #expect(try await app.sync(SyncOptions(scope: Scope())).isEmpty)
    var all = SyncOptions(scope: Scope())
    all.all = true
    let refreshed = try await app.sync(all)
    #expect(refreshed.first?.status == "updated")
    var cached = request
    cached.source = .cache
    cached.manual = nil
    _ = try await app.link(cached, interaction: noPrompt)
    #expect(try app.savedIssues(scope: Scope(), branch: "main").issues.first?.issue.title == "Orphan refreshed")
}

private struct EditingCommands: CommandRunning {
    let edit: @Sendable (URL) throws -> Void

    func run(_ program: String, _ arguments: [String], in directory: URL?,
             environment: [String: String], interactive: Bool) throws -> CommandResult {
        if program == "test-editor", let file = arguments.last {
            try edit(URL(filePath: file))
            return CommandResult(status: 0)
        }
        return try SystemCommands().run(program, arguments, in: directory, environment: environment, interactive: interactive)
    }
}

@Test func editCommitsValidatedChangesAndKeepsInvalidDraft() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let app = fixture.service()
    try app.configure(key: "storage.path", value: fixture.data.path, local: false, scope: Scope())
    _ = try await app.link(manual(), interaction: noPrompt)
    var saved = try #require(app.savedIssues(scope: Scope(), branch: nil).issues.first)
    let editor = EditingCommands { file in
        var issue = try IssueMarkdown.decode(Data(contentsOf: file))
        issue.notes = "残したいメモ"
        try IssueMarkdown.encode(issue).write(to: file)
    }
    let editing = BranchLink(cwd: fixture.repository, stateDirectory: fixture.state, commands: editor, providers: [])
    try editing.edit(saved, editor: ["test-editor"])
    saved = try #require(app.savedIssues(scope: Scope(), branch: nil).issues.first)
    #expect(saved.issue.notes == "残したいメモ")
    let invalid = EditingCommands { file in
        let markdown = try String(contentsOf: file, encoding: .utf8)
        try markdown.replacingOccurrences(of: "schemaVersion: 1", with: "schemaVersion: 99")
            .write(to: file, atomically: true, encoding: .utf8)
    }
    let unsafe = BranchLink(cwd: fixture.repository, stateDirectory: fixture.state, commands: invalid, providers: [])
    do {
        try unsafe.edit(saved, editor: ["test-editor"])
        Issue.record("Expected the invalid edit to be rejected.")
    } catch let error as BranchLinkError {
        let draft = URL(filePath: try #require(error.details?["draft"]))
        defer { try? FileManager.default.removeItem(at: draft.deletingLastPathComponent()) }
        #expect(try String(contentsOf: draft, encoding: .utf8).contains("schemaVersion: 99"))
        #expect(try app.savedIssues(scope: Scope(), branch: nil).issues.first?.issue == saved.issue)
    }
}
