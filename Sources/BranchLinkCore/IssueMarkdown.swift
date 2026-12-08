import Foundation

public enum IssueMarkdown {
    private static let bodyMarker = "<!-- branchlink:body -->"
    private static let commentsMarker = "<!-- branchlink:comments -->"
    private static let notesMarker = "<!-- branchlink:notes -->"
    private static let commentMarker = "<!-- branchlink:comment -->"
    private static let markers = [bodyMarker, commentsMarker, notesMarker, commentMarker]

    private struct Metadata: Decodable {
        let schemaVersion: Int
        let key: String
        let provider: Provider
        let issueId: String
        let url: String
        let title: String
        let status: IssueStatus
        let labels: [String]
        let fetchedAt: Date
        let source: IssueSource
        let commentsFetched: Bool?
    }

    public static func encode(_ issue: IssueSnapshot) throws -> Data {
        try issue.validate()
        let encoder = WireJSON.encoder()
        func scalar<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        let header = try [
            "---", "schemaVersion: 1",
            "key: \(scalar(issue.key))", "provider: \(issue.provider.rawValue)",
            "issueId: \(scalar(issue.issueId))", "url: \(scalar(issue.url.absoluteString))",
            "title: \(scalar(issue.title))", "status: \(issue.status.rawValue)",
            "labels: \(scalar(issue.labels))", "fetchedAt: \(scalar(issue.fetchedAt))",
            "source: \(issue.source.rawValue)", "commentsFetched: \(issue.comments != nil)", "---",
        ].joined(separator: "\n")
        let comments = issue.comments.map { $0.map { commentMarker + "\n" + escaped($0) }.joined(separator: "\n") } ?? "未取得。"
        return Data("""
        \(header)

        ## Issue本文
        \(bodyMarker)
        \(escaped(issue.body))
        \(commentsMarker)
        ## コメント

        \(comments)
        \(notesMarker)
        ## 開発メモ

        \(escaped(issue.notes))

        """.utf8)
    }

    public static func decode(_ data: Data) throws -> IssueSnapshot {
        guard let text = String(data: data, encoding: .utf8) else {
            throw BranchLinkError.storage("Issue Markdown must be UTF-8.")
        }
        guard !containsConflictMarkers(text) else {
            throw BranchLinkError.storage("Resolve merge conflict markers in Issue Markdown.")
        }
        let lines = text.lf.components(separatedBy: "\n")
        guard lines.first == "---", let headerEnd = lines.indices.dropFirst().first(where: { lines[$0] == "---" }) else {
            throw BranchLinkError.storage("Missing Issue Markdown front matter.")
        }
        let fields = try parseFrontMatter(lines[1..<headerEnd])
        let metadata: Metadata
        do {
            let json = try JSONSerialization.data(withJSONObject: fields)
            metadata = try WireJSON.decoder().decode(Metadata.self, from: json)
        } catch {
            throw BranchLinkError.storage("Invalid Issue Markdown front matter.")
        }
        guard metadata.schemaVersion == 1 else { throw BranchLinkError.storage("Unsupported Issue Markdown schema version.") }
        let reference: IssueReference
        do { reference = try IssueReference(metadata.url) }
        catch { throw BranchLinkError.storage("Invalid issue URL in Markdown.") }
        guard reference.key == metadata.key, reference.provider == metadata.provider, reference.id == metadata.issueId else {
            throw BranchLinkError.storage("Issue Markdown contains conflicting identifiers.")
        }
        let content = Array(lines[(headerEnd + 1)...])
        let body: String
        let comments: [String]?
        let notes: String
        if content.contains(where: { markers.contains($0) }) {
            let sections = try managedSections(content)
            body = unescaped(sections.body)
            notes = unescaped(sections.notes)
            if metadata.commentsFetched == true {
                comments = try decodeComments(sections.comments)
            } else {
                guard sections.comments == ["未取得。"] || sections.comments == [""] else {
                    throw BranchLinkError.storage("Set commentsFetched to true before adding comments.")
                }
                comments = nil
            }
        } else {
            // Accept the unambiguous human-readable example in Spec.md.
            let headings = ["## Issue本文", "## コメント", "## 開発メモ"]
            let positions = try headings.map { heading -> Int in
                let matches = content.indices.filter { content[$0] == heading }
                guard matches.count == 1, let position = matches.first else {
                    throw BranchLinkError.storage("Missing or ambiguous Issue Markdown section.")
                }
                return position
            }
            guard positions == positions.sorted() else { throw BranchLinkError.storage("Unexpected Markdown section order.") }
            body = content[(positions[0] + 1)..<positions[1]].joined(separator: "\n").trimmed
            let saved = content[(positions[1] + 1)..<positions[2]].joined(separator: "\n").trimmed
            comments = saved == "未取得。" ? nil : (saved.isEmpty ? [] : [saved])
            notes = content[(positions[2] + 1)...].joined(separator: "\n").trimmed
        }
        let issue = IssueSnapshot(reference: reference, title: metadata.title, body: body, comments: comments,
                                  labels: metadata.labels, status: metadata.status, fetchedAt: metadata.fetchedAt,
                                  source: metadata.source, notes: notes)
        try issue.validate()
        return issue
    }

    // Restricted YAML mapping: unique keys, plain scalars and JSON-quoted values.
    // No YAML tags, aliases, implicit scalar conversions, or nested mappings.
    private static func parseFrontMatter(_ lines: ArraySlice<String>) throws -> [String: Any] {
        var fields: [String: Any] = [:]
        for line in lines where !line.trimmed.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw BranchLinkError.storage("Invalid Markdown metadata line.") }
            let key = String(line[..<colon])
            let token = String(line[line.index(after: colon)...]).trimmed
            guard key.range(of: #"\A[A-Za-z][A-Za-z0-9]*\z"#, options: .regularExpression) != nil,
                  fields[key] == nil, !token.isEmpty else {
                throw BranchLinkError.storage("Invalid or duplicate Markdown metadata key.")
            }
            if key == "schemaVersion" {
                guard let version = Int(token) else { throw BranchLinkError.storage("Invalid Markdown schema version.") }
                fields[key] = version
            } else if key == "commentsFetched" {
                guard let fetched = Bool(token) else { throw BranchLinkError.storage("Invalid commentsFetched value.") }
                fields[key] = fetched
            } else if key == "labels" {
                if let labels = try? JSONDecoder().decode([String].self, from: Data(token.utf8)) {
                    fields[key] = labels
                } else if token.hasPrefix("["), token.hasSuffix("]") {
                    let labels = token.dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false).map { String($0).trimmed }
                    guard labels.allSatisfy({ $0.range(of: #"\A[\p{L}\p{N}_ .-]+\z"#, options: .regularExpression) != nil }) else {
                        throw BranchLinkError.storage("Invalid Markdown labels.")
                    }
                    fields[key] = labels
                } else {
                    throw BranchLinkError.storage("Invalid Markdown labels.")
                }
            } else if token.hasPrefix("\"") {
                guard let value = try? JSONDecoder().decode(String.self, from: Data(token.utf8)) else {
                    throw BranchLinkError.storage("Invalid quoted Markdown metadata value.")
                }
                fields[key] = value
            } else {
                guard !token.contains(where: { "[]{}&*!|>\"'".contains($0) }) else {
                    throw BranchLinkError.storage("Unsupported Markdown metadata value. Use a JSON-quoted string.")
                }
                fields[key] = token
            }
        }
        return fields
    }

    private static func managedSections(_ lines: [String]) throws -> (body: [String], comments: [String], notes: [String]) {
        let positions = try [bodyMarker, commentsMarker, notesMarker].map { marker -> Int in
            let matches = lines.indices.filter { lines[$0] == marker }
            guard matches.count == 1, let position = matches.first else {
                throw BranchLinkError.storage("Missing or duplicate managed Markdown section.")
            }
            return position
        }
        let bodyStart = positions[0]
        let commentStart = positions[1]
        let notesStart = positions[2]
        guard bodyStart >= 1, commentStart > bodyStart, notesStart >= commentStart + 3,
              lines.count >= notesStart + 4, lines[bodyStart - 1] == "## Issue本文",
              lines[commentStart + 1] == "## コメント", lines[commentStart + 2].isEmpty,
              lines[notesStart + 1] == "## 開発メモ", lines[notesStart + 2].isEmpty
        else { throw BranchLinkError.storage("Invalid managed Markdown section boundaries.") }
        let end = lines.last == "" ? lines.count - 1 : lines.count
        return (Array(lines[(bodyStart + 1)..<commentStart]),
                Array(lines[(commentStart + 3)..<notesStart]), Array(lines[(notesStart + 3)..<end]))
    }

    private static func decodeComments(_ lines: [String]) throws -> [String] {
        if lines == [""] { return [] }
        guard lines.first == commentMarker else { throw BranchLinkError.storage("Invalid Markdown comment boundary.") }
        var comments: [String] = []
        var current: [String] = []
        for line in lines.dropFirst() {
            if line == commentMarker {
                comments.append(unescaped(current))
                current = []
            } else {
                current.append(line)
            }
        }
        comments.append(unescaped(current))
        return comments
    }

    private static func escaped(_ value: String) -> String {
        value.lf.components(separatedBy: "\n").map { line in
            markers.contains(line) || isConflictBoundary(line) || line.hasPrefix("\\") ? "\\" + line : line
        }.joined(separator: "\n")
    }

    private static func isConflictBoundary(_ line: String) -> Bool {
        line.hasPrefix("<<<<<<<") || line.hasPrefix(">>>>>>>")
    }

    private static func unescaped(_ lines: [String]) -> String {
        lines.map { line in
            guard line.hasPrefix("\\") else { return line }
            let rest = String(line.dropFirst())
            return markers.contains(rest) || isConflictBoundary(rest) || rest.hasPrefix("\\") ? rest : line
        }.joined(separator: "\n")
    }
}

func containsConflictMarkers(_ text: String) -> Bool {
    text.lf.range(of: #"(?m)^<{7,}(?: |$)[\s\S]*^={7,}$[\s\S]*^>{7,}(?: |$)"#,
                  options: .regularExpression) != nil
}
