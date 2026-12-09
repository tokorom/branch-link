import CryptoKit
import Foundation

public struct BranchLinkError: Error, Sendable {
    public let exitCode: Int32
    public let code: String
    public let message: String
    public let details: [String: String]?

    public init(_ exitCode: Int32, _ code: String, _ message: String, details: [String: String]? = nil) {
        self.exitCode = exitCode
        self.code = code
        self.message = message
        self.details = details
    }

    package static func input(_ message: String) -> Self { Self(2, "invalid_input", message) }
    package static func missing(_ message: String) -> Self { Self(4, "not_found", message) }
    package static func storage(_ message: String) -> Self { Self(7, "storage_error", message) }
    static func git(_ message: String) -> Self { Self(6, "git_error", message) }
}

public enum Provider: String, Codable, Sendable, CaseIterable { case github, asana }
public enum IssueStatus: String, Codable, Sendable, CaseIterable { case open, closed, unknown }
public enum IssueSource: String, Codable, Sendable, CaseIterable { case auto, api, manual, cache }

public struct IssueReference: Sendable, Equatable {
    public let provider: Provider
    public let id: String
    public let key: String
    public let url: URL

    public init(_ input: String) throws {
        guard let parts = URLComponents(string: input), parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443
        else { throw BranchLinkError.input("Supply a supported HTTPS issue URL without credentials.") }
        let path = parts.percentEncodedPath.split(separator: "/").map(String.init)
        let numbers = { (value: String) in !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) } }
        var canonical = URLComponents()
        canonical.scheme = "https"
        canonical.host = host
        switch host {
        case "github.com":
            guard path.count == 4, path[2] == "issues", numbers(path[3]),
                  path.prefix(2).allSatisfy({ $0.range(of: #"\A[A-Za-z0-9_.-]+\z"#, options: .regularExpression) != nil && $0 != "." && $0 != ".." }),
                  let number = UInt64(path[3]), number > 0
            else { throw BranchLinkError.input("Expected a GitHub issue URL with an owner, repository, and issue number.") }
            provider = .github
            id = String(number)
            key = "github:github.com/\(path[0].lowercased())/\(path[1].lowercased()):\(id)"
            canonical.path = "/\(path[0])/\(path[1])/issues/\(id)"
        case "app.asana.com":
            let task: String
            if (path.count == 3 || (path.count == 4 && path[3] == "f")), path[0] == "0",
               numbers(path[1]), numbers(path[2]) {
                task = path[2]
            } else if path.count == 6, path[0] == "1", numbers(path[1]),
                      path[2] == "project", numbers(path[3]), path[4] == "task", numbers(path[5]) {
                task = path[5]
            } else if path.count == 4, path[0] == "1", numbers(path[1]), path[2] == "task", numbers(path[3]) {
                task = path[3]
            } else {
                throw BranchLinkError.input("The Asana URL does not contain a recognized task GID.")
            }
            provider = .asana
            id = task
            key = "asana:\(task)"
            canonical.path = "/" + path.joined(separator: "/")
        default:
            throw BranchLinkError.input("Only github.com and app.asana.com issue URLs are supported.")
        }
        guard let url = canonical.url else { throw BranchLinkError.input("Invalid issue URL.") }
        self.url = url
    }
}

public struct IssueSnapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let key: String
    public let provider: Provider
    public let issueId: String
    public let url: URL
    public var title: String
    public var body: String
    public var comments: [String]?
    public var labels: [String]
    public var status: IssueStatus
    public var fetchedAt: Date
    public var source: IssueSource
    public var notes: String

    public init(reference: IssueReference, title: String, body: String, comments: [String]? = nil,
                labels: [String] = [], status: IssueStatus = .unknown, fetchedAt: Date = Date(),
                source: IssueSource = .manual, notes: String = "") {
        schemaVersion = 1
        key = reference.key
        provider = reference.provider
        issueId = reference.id
        url = reference.url
        self.title = title
        self.body = body
        self.comments = comments
        self.labels = labels
        self.status = status
        self.fetchedAt = fetchedAt
        self.source = source
        self.notes = notes
    }

    func validate() throws {
        let reference = try IssueReference(url.absoluteString)
        guard schemaVersion == 1, reference.key == key, reference.provider == provider,
              reference.id == issueId, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !title.utf8.contains(0), !body.utf8.contains(0), !notes.utf8.contains(0),
              comments?.allSatisfy({ !$0.utf8.contains(0) }) ?? true
        else { throw BranchLinkError.storage("Invalid issue snapshot metadata or content.") }
    }
}

public struct ManualIssue: Decodable, Sendable {
    private let schemaVersion: Int
    private let url: String
    private let title: String
    private let body: String
    private let comments: [String]?
    private let labels: [String]?
    private let status: IssueStatus?
    public static let sizeLimit = 8 * 1024 * 1024

    public static func snapshot(from data: Data, for reference: IssueReference) throws -> IssueSnapshot {
        guard data.count <= sizeLimit else { throw BranchLinkError.input("Issue input exceeds 8 MiB.") }
        guard let input = try? JSONDecoder().decode(Self.self, from: data), input.schemaVersion == 1 else {
            throw BranchLinkError.input("Expected Issue JSON v1 with a URL, title, and body.")
        }
        guard try IssueReference(input.url).key == reference.key else {
            throw BranchLinkError.input("The Issue JSON URL does not match the argument.")
        }
        return try snapshot(title: input.title, body: input.body, for: reference,
                            comments: input.comments, labels: input.labels ?? [], status: input.status ?? .unknown)
    }

    public static func snapshot(title: String, body: String, for reference: IssueReference,
                                comments: [String]? = nil, labels: [String] = [],
                                status: IssueStatus = .unknown) throws -> IssueSnapshot {
        let issue = IssueSnapshot(reference: reference, title: title, body: body, comments: comments,
                                  labels: labels, status: status)
        do { try issue.validate() } catch { throw BranchLinkError.input("Manual input requires a valid title and body.") }
        return issue
    }
}

public enum BranchState: String, Codable, Sendable, CaseIterable { case active, missing, unknown }

public struct BranchRecord: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let id: UUID
    public let name: String
    public let baseRef: String?
    public var lastKnownCommit: String?
    public var issueKeys: [String]
    var metadata: [String: String]?
    public let createdAt: Date
    public var updatedAt: Date
    public var missingSince: Date?
    var reflogCreation: String?

    init(name: String, baseRef: String?, now: Date) {
        schemaVersion = 1
        id = UUID()
        self.name = name
        self.baseRef = baseRef
        issueKeys = []
        createdAt = now
        updatedAt = now
    }
}

public struct RepositoryRecord: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let id: String
    public let name: String
    public let remoteURL: String?
    public var settings: [String: String]

    init(id: String, name: String, remoteURL: String?) {
        schemaVersion = 1
        self.id = id
        self.name = name
        self.remoteURL = remoteURL
        settings = [:]
    }
}

public enum WireJSON {
    public static func encoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

func digest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
}

func localFile(_ value: String, relativeTo directory: URL? = nil) -> URL {
    let path = (value as NSString).expandingTildeInPath
    let base = directory.map { URL(filePath: $0.path, directoryHint: .isDirectory) }
    return URL(filePath: path, relativeTo: base).standardizedFileURL
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var lf: String { replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
}

struct SchemaVersion: Codable { let schemaVersion: Int }
