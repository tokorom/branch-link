import ArgumentParser
import BranchLinkCore
import Foundation

struct Codex: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Open the current directory in Codex.",
        subcommands: [Open.self, New.self]
    )

    struct Open: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Open Codex threads for the current directory.")

        func run() throws { try run(BranchLink()) }

        func run(_ app: BranchLink) throws {
            try Codex.launch(app, path: "/")
        }
    }

    struct New: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Start a new Codex thread for the current directory.")

        enum Prompt: ExpressibleByArgument {
            case show
            case text(String)

            init(argument: String) { self = .text(argument) }
        }

        @Option(defaultAsFlag: .show, parsing: .next,
                help: "Use the supplied text, or the output of branchlink show when no text is given.")
        var prompt: Prompt? = nil

        func run() throws { try run(BranchLink()) }

        func run(_ app: BranchLink) throws {
            try Codex.launch(app, path: "/new", prompt: promptText(app))
        }

        func promptText(_ app: BranchLink) throws -> String? {
            switch prompt {
            case nil: return nil
            case .text(let text): return text
            case .show:
                let result = try app.savedIssues(scope: Scope(), branch: nil)
                return Show.text(branch: result.branch, issues: result.issues)
            }
        }
    }

    private static func launch(_ app: BranchLink, path: String, prompt: String? = nil) throws {
        var components = URLComponents()
        components.scheme = "codex"
        components.host = "threads"
        components.path = path
        var items = [URLQueryItem(name: "path", value: app.cwd.path)]
        if let prompt { items.append(URLQueryItem(name: "prompt", value: prompt)) }
        components.queryItems = items
        // Form-style query decoders interpret a literal plus as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.string else { throw BranchLinkError.input("Invalid Codex URL.") }
        let result = try app.commands.run("/usr/bin/open", [url], in: nil, environment: [:], interactive: false)
        guard result.status == 0 else { throw BranchLinkError(1, "open_failed", "Could not open Codex.") }
    }
}
