import Foundation
import Security

public protocol IssueProvider: Sendable {
    func supports(url: URL) -> Bool
    func fetch(url: URL, includeComments: Bool) async throws -> IssueSnapshot
}

public struct GitHubCLIProvider: IssueProvider {
    public let commands: any CommandRunning

    public init(commands: any CommandRunning = SystemCommands()) { self.commands = commands }

    public func supports(url: URL) -> Bool { (try? IssueReference(url.absoluteString).provider) == .github }

    public func fetch(url: URL, includeComments: Bool) async throws -> IssueSnapshot {
        let reference = try IssueReference(url.absoluteString)
        guard reference.provider == .github else { throw BranchLinkError.input("Expected a GitHub issue URL.") }
        let fields = "number,title,body,labels,state,url,updatedAt" + (includeComments ? ",comments" : "")
        let result = try gh(["issue", "view", reference.url.absoluteString, "--json", fields])
        guard result.status == 0 else { throw GitHubCLIProvider.failure(result) }
        guard let issue = try? JSONDecoder().decode(Issue.self, from: result.stdout),
              String(issue.number) == reference.id, let returned = try? IssueReference(issue.url),
              returned.key == reference.key, !includeComments || issue.comments != nil else {
            throw BranchLinkError(5, "github_response", "GitHub CLI returned an invalid or unexpected issue.")
        }
        let status: IssueStatus = issue.state == "OPEN" ? .open : (issue.state == "CLOSED" ? .closed : .unknown)
        return IssueSnapshot(reference: returned, title: issue.title, body: issue.body,
                             comments: includeComments ? issue.comments?.map(\.body) : nil,
                             labels: issue.labels.map(\.name), status: status, source: .api)
    }

    public func login() throws {
        let result = try gh(["auth", "login", "--hostname", "github.com"], interactive: true)
        if result.status == 130 || result.status == 2 { throw BranchLinkError(130, "cancelled", "GitHub login was cancelled.") }
        guard result.status == 0 else { throw Self.failure(result) }
    }

    public func authenticationStatus() throws -> String {
        let result = try gh(["auth", "status", "--hostname", "github.com"])
        if result.status == 0 { return "authenticated" }
        let failure = Self.failure(result)
        if failure.exitCode == 3 { return "unauthenticated" }
        return "unavailable"
    }

    private func gh(_ arguments: [String], interactive: Bool = false) throws -> CommandResult {
        // GH_DEBUG can include HTTP details. Never relay gh's raw captured diagnostics.
        var environment = ["GH_DEBUG": "", "GH_NO_UPDATE_NOTIFIER": "1", "GH_NO_EXTENSION_UPDATE_NOTIFIER": "1", "LC_ALL": "C"]
        if !interactive { environment["GH_PROMPT_DISABLED"] = "1" }
        let result: CommandResult
        do {
            result = try commands.run("gh", arguments, in: nil, environment: environment, interactive: interactive)
        } catch {
            throw BranchLinkError(1, "gh_unavailable", "GitHub CLI could not be executed.")
        }
        if result.status == 127 { throw BranchLinkError(1, "gh_not_installed", "Install GitHub CLI (gh) and make it available on PATH.") }
        return result
    }

    private static func failure(_ result: CommandResult) -> BranchLinkError {
        let detail = String(decoding: result.stderr, as: UTF8.self).lowercased()
        if result.status == 4 || detail.contains("gh auth login") || detail.contains("not logged") ||
            detail.contains("bad credentials") || detail.contains("http 401") || detail.contains("token") && detail.contains("invalid") {
            return BranchLinkError(3, "github_unauthenticated", "Authenticate with gh auth login before accessing this issue.")
        }
        if detail.contains("http 429") || detail.contains("rate limit") {
            return BranchLinkError(5, "github_rate_limited", "GitHub API rate limit reached.")
        }
        if detail.contains("forbidden") || detail.contains("http 403") || detail.contains("resource not accessible") {
            return BranchLinkError(3, "github_forbidden", "The authenticated GitHub account cannot read this issue.")
        }
        if detail.contains("could not resolve host") || detail.contains("no such host") || detail.contains("dial tcp") ||
            detail.contains("timed out") {
            return BranchLinkError(5, "github_network", "GitHub CLI could not reach the GitHub API.")
        }
        if detail.contains("could not resolve") || detail.contains("not found") || detail.contains("http 404") {
            return BranchLinkError(4, "github_issue_not_found", "GitHub could not find this issue with the current credentials.")
        }
        return BranchLinkError(5, "github_api_error", "GitHub CLI could not retrieve the issue. Check connectivity and access.")
    }

    private struct Issue: Decodable {
        struct Label: Decodable { let name: String }
        struct Comment: Decodable { let body: String }
        let number: Int
        let title: String
        let body: String
        let labels: [Label]
        let state: String
        let url: String
        let comments: [Comment]?
    }
}

public protocol AsanaCredentials: Sendable {
    func token() throws -> String?
    func save(_ token: String) throws
    func remove() throws
}

public struct KeychainAsanaCredentials: AsanaCredentials {
    public init() {}

    private var selector: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "BranchLink.Asana",
         kSecAttrAccount as String: "personal-access-token"]
    }

    public func token() throws -> String? {
        var query = selector
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { throw failure(status) }
        return value
    }

    public func save(_ token: String) throws {
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw BranchLinkError.input("Enter a valid Asana personal access token.")
        }
        let data = Data(token.utf8)
        let status = SecItemUpdate(selector as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw failure(status) }
        var query = selector
        query[kSecValueData as String] = data
        let added = SecItemAdd(query as CFDictionary, nil)
        if added == errSecDuplicateItem {
            let retry = SecItemUpdate(selector as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard retry == errSecSuccess else { throw failure(retry) }
        } else if added != errSecSuccess {
            throw failure(added)
        }
    }

    public func remove() throws {
        let status = SecItemDelete(selector as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }

    private func failure(_ status: OSStatus) -> BranchLinkError {
        BranchLinkError(3, "keychain_error", "Cannot access the BranchLink Keychain item.",
                        details: ["systemStatus": String(status)])
    }
}

public protocol HTTPTransport: Sendable {
    func get(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct AsanaURLSession: HTTPTransport {
    public init() {}

    public func get(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

public struct AsanaAPIProvider: IssueProvider {
    let credentials: any AsanaCredentials
    let transport: any HTTPTransport
    let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(credentials: any AsanaCredentials = KeychainAsanaCredentials(),
                transport: any HTTPTransport = AsanaURLSession(),
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.credentials = credentials
        self.transport = transport
        self.sleep = sleep
    }

    public func supports(url: URL) -> Bool { (try? IssueReference(url.absoluteString).provider) == .asana }

    public func fetch(url: URL, includeComments: Bool) async throws -> IssueSnapshot {
        let reference = try IssueReference(url.absoluteString)
        guard reference.provider == .asana else { throw BranchLinkError.input("Expected an Asana task URL.") }
        guard let token = try credentials.token() else {
            throw BranchLinkError(3, "asana_unauthenticated", "Run branchlink auth login asana to store a personal access token.")
        }
        let endpoint = "/api/1.0/tasks/" + reference.id
        let task: Envelope<TaskRecord> = try await get(endpoint, fields: "gid,name,notes,completed,permalink_url,modified_at,tags.name", token: token)
        guard task.data.gid == reference.id, let returned = try? IssueReference(task.data.permalink_url),
              returned.key == reference.key else {
            throw BranchLinkError(5, "asana_response", "Asana returned an unexpected task.")
        }
        let comments = includeComments ? try await fetchComments(endpoint, token: token) : nil
        return IssueSnapshot(reference: returned, title: task.data.name, body: task.data.notes,
                             comments: comments, labels: task.data.tags?.map(\.name) ?? [],
                             status: task.data.completed ? .closed : .open, source: .api)
    }

    private func fetchComments(_ endpoint: String, token: String) async throws -> [String] {
        var comments: [String] = []
        var offset: String?
        var seen: Set<String> = []
        repeat {
            var query = [URLQueryItem(name: "limit", value: "100")]
            if let offset { query.append(URLQueryItem(name: "offset", value: offset)) }
            let page: Envelope<[Story]> = try await get(endpoint + "/stories", fields: "resource_subtype,text", query: query, token: token)
            comments += page.data.filter { $0.resource_subtype == "comment_added" }.compactMap(\.text)
            offset = page.next_page?.offset
            if let offset, !seen.insert(offset).inserted {
                throw BranchLinkError(5, "asana_pagination", "Asana repeated a comments page offset.")
            }
        } while offset != nil
        return comments
    }

    private func get<T: Decodable>(_ path: String, fields: String, query: [URLQueryItem] = [],
                                   token: String) async throws -> T {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "app.asana.com"
        parts.path = path
        parts.queryItems = [URLQueryItem(name: "opt_fields", value: fields)] + query
        guard let url = parts.url else { throw BranchLinkError(5, "asana_request", "Cannot build an Asana API request.") }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for attempt in 0...1 {
            let data: Data
            let response: HTTPURLResponse
            do { (data, response) = try await transport.get(request) }
            catch is CancellationError { throw CancellationError() }
            catch { throw BranchLinkError(5, "asana_network", "Could not connect to the Asana API.") }
            switch response.statusCode {
            case 200:
                guard let value = try? JSONDecoder().decode(T.self, from: data) else {
                    throw BranchLinkError(5, "asana_response", "Asana returned an invalid response.")
                }
                return value
            case 401: throw BranchLinkError(3, "asana_unauthenticated", "The Asana personal access token is invalid.")
            case 403: throw BranchLinkError(3, "asana_forbidden", "The Asana account cannot read this task.")
            case 404: throw BranchLinkError(4, "asana_task_not_found", "Asana could not find this task with the current credentials.")
            case 429:
                let delay = retryDelay(response.value(forHTTPHeaderField: "Retry-After"))
                if attempt == 0, delay <= 60 {
                    try await sleep(delay)
                    continue
                }
                throw BranchLinkError(5, "asana_rate_limited", "Asana rate limit reached. Retry after the indicated delay.",
                                      details: ["retryAfterSeconds": String(Int(delay.rounded(.up)))])
            default:
                throw BranchLinkError(5, "asana_api_error", "Asana returned HTTP \(response.statusCode).")
            }
        }
        throw BranchLinkError(5, "asana_api_error", "Asana API request failed.")
    }

    private func retryDelay(_ header: String?) -> TimeInterval {
        guard let header else { return 1 }
        if let seconds = Int(header.trimmed), seconds >= 0 { return min(Double(seconds), Double(Int32.max)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: header).map { max(0, $0.timeIntervalSinceNow) } ?? 1
    }

    private struct Envelope<T: Decodable>: Decodable {
        struct Page: Decodable { let offset: String }
        let data: T
        let next_page: Page?
    }
    private struct TaskRecord: Decodable {
        struct Tag: Decodable { let name: String }
        let gid: String
        let name: String
        let notes: String
        let completed: Bool
        let permalink_url: String
        let tags: [Tag]?
    }
    private struct Story: Decodable { let resource_subtype: String; let text: String? }
}
