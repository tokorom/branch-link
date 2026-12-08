@testable import BranchLinkCore
import Foundation
import Testing

private struct MockCommands: CommandRunning {
    let result: @Sendable (String, [String], [String: String]) throws -> CommandResult

    func run(_ program: String, _ arguments: [String], in directory: URL?,
             environment: [String: String], interactive: Bool) throws -> CommandResult {
        try result(program, arguments, environment)
    }
}

@Test func githubUsesGHAndClassifiesFailuresWithoutExposingOutput() async throws {
    let reference = try IssueReference("https://github.com/example/app/issues/123")
    let command = MockCommands { program, args, environment in
        #expect(program == "gh")
        #expect(args == ["issue", "view", reference.url.absoluteString, "--json", "number,title,body,labels,state,url,updatedAt,comments"])
        #expect(environment["GH_PROMPT_DISABLED"] == "1")
        return CommandResult(status: 0, stdout: Data(#"{"number":123,"title":"Caption bug","body":"本文","labels":[{"name":"bug"}],"state":"OPEN","url":"https://github.com/example/app/issues/123","comments":[]}"#.utf8))
    }
    let snapshot = try await GitHubCLIProvider(commands: command).fetch(url: reference.url, includeComments: true)
    #expect(snapshot.comments == [] && snapshot.source == .api && snapshot.status == .open)
    let failures: [(Int32, String, String)] = [
        (127, "command not found", "gh_not_installed"),
        (4, "mock-secret", "github_unauthenticated"),
        (1, "HTTP 403: mock-secret", "github_forbidden"),
        (1, "HTTP 404: mock-secret", "github_issue_not_found"),
    ]
    for (status, text, expected) in failures {
        let failure = MockCommands { _, args, _ in
            #expect(args.last?.contains("comments") == false)
            return CommandResult(status: status, stderr: Data(text.utf8))
        }
        do {
            _ = try await GitHubCLIProvider(commands: failure).fetch(url: reference.url, includeComments: false)
            Issue.record("Expected a GitHub failure.")
        } catch let error as BranchLinkError {
            #expect(error.code == expected)
            #expect(!error.message.contains("mock-secret"))
        }
    }
}

private struct MockCredentials: AsanaCredentials {
    func token() throws -> String? { "mock-token" }
    func save(_ token: String) throws {}
    func remove() throws {}
}

private actor AsanaTransport: HTTPTransport {
    var paths: [String] = []

    func get(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        #expect(url.scheme == "https" && url.host == "app.asana.com")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer mock-token")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        paths.append(url.path)
        let status: Int
        let response: String
        if paths.count == 1 {
            status = 429
            response = "{}"
        } else if !url.path.hasSuffix("/stories") {
            status = 200
            response = #"{"data":{"gid":"456","name":"Test task","notes":"本文","completed":true,"permalink_url":"https://app.asana.com/1/123/task/456","tags":[{"name":"test"}]}}"#
        } else if !query.contains(URLQueryItem(name: "offset", value: "next")) {
            status = 200
            response = #"{"data":[{"resource_subtype":"comment_added","text":"First"},{"resource_subtype":"added_to_project","text":"Ignored"}],"next_page":{"offset":"next","uri":"https://example.invalid/token-trap"}}"#
        } else {
            status = 200
            response = #"{"data":[{"resource_subtype":"comment_added","text":"Second"}],"next_page":null}"#
        }
        return (Data(response.utf8), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                               headerFields: ["Retry-After": "5"])))
    }
}

@Test func asanaRetriesAfterAndPaginatesWithoutFollowingReturnedHosts() async throws {
    let transport = AsanaTransport()
    let provider = AsanaAPIProvider(credentials: MockCredentials(), transport: transport, sleep: { delay in
        #expect(delay == 5)
    })
    let reference = try IssueReference("https://app.asana.com/0/123/456")
    let result = try await provider.fetch(url: reference.url, includeComments: true)
    #expect(await transport.paths.count == 4)
    #expect(result.comments == ["First", "Second"])
    #expect(result.status == .closed)
    #expect(result.labels == ["test"])
}
