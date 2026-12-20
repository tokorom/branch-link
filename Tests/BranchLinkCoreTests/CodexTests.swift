@testable import BranchLinkCLI
import BranchLinkCore
import Foundation
import Testing

private struct OpenStub: CommandRunning {
    let expected: String
    var status: Int32 = 0

    func run(_ program: String, _ arguments: [String], in directory: URL?,
             environment: [String: String], interactive: Bool) throws -> CommandResult {
        try #require(program == "/usr/bin/open")
        #expect(arguments == [expected])
        return CommandResult(status: status)
    }
}

@Test func codexOpensCurrentDirectoryAndEscapesPrompt() throws {
    let cwd = URL(filePath: "/tmp/A + B&#")
    let path = "path=/tmp/A%20%2B%20B%26%23"
    let new = "codex://threads/new?\(path)"
    let open = try Codex.Open.parse([])
    try open.run(BranchLink(cwd: cwd, commands: OpenStub(expected: "codex://threads/?\(path)")))
    let command = try Codex.New.parse([])
    try command.run(BranchLink(cwd: cwd, commands: OpenStub(expected: new)))
    let custom = try Codex.New.parse(["--prompt", "文 +&=#%\n"])
    let expected = new + "&prompt=%E6%96%87%20%2B%26%3D%23%25%0A"
    try custom.run(BranchLink(cwd: cwd, commands: OpenStub(expected: expected)))
    let failure = BranchLink(cwd: cwd, commands: OpenStub(expected: new, status: 1))
    #expect(throws: BranchLinkError.self) { try command.run(failure) }
    #expect(throws: (any Error).self) { try Codex.Open.parse(["--prompt"]) }
}

@Test func codexBarePromptUsesShowText() async throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let app = fixture.service()
    try app.configure(key: "storage.path", value: fixture.data.path, local: false, scope: Scope())
    let command = try Codex.New.parse(["--prompt"])
    #expect(throws: BranchLinkError.self) { try command.promptText(app) }
    _ = try await app.link(manual(), interaction: noPrompt)
    _ = try await app.link(manual(124), interaction: noPrompt)
    let issues = [123, 124].map { "Fix video captions\n\nhttps://github.com/example/app/issues/\($0)\n\nAirPlay の字幕を修正する。" }
    #expect(try command.promptText(app) == "Branch: main\n\n" + issues.joined(separator: "\n\n---\n\n"))
}
