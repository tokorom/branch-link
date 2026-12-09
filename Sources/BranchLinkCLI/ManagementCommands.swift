import ArgumentParser
import BranchLinkCore
import Darwin
import Foundation

struct Repositories: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "repo", abstract: "Manage local clones for saved repositories.",
                                                     subcommands: [Add.self, List.self, Show.self, Locate.self, Remove.self])

    struct Add: ParsableCommand {
        @Argument(help: "Path to a local Git repository or worktree.") var path: String
        @OptionGroup var scope: ScopeOptions
        @OptionGroup var terminal: TerminalOptions

        func run() throws {
            let console = terminal.console(command: "repo add")
            let result = try BranchLink().addRepository(path: path, scope: scope.scope) { try console.confirm($0) }
            try console.show(result, text: repositoryRow(result))
        }
    }

    struct List: ParsableCommand {
        @OptionGroup var data: DataOptions
        @OptionGroup var terminal: TerminalOptions

        func run() throws {
            let console = terminal.console(command: "repo list")
            let rows = try BranchLink().repositories(scope: Scope(dataDirectory: data.dataDir))
            try console.show(rows, text: rows.map(repositoryRow).joined(separator: "\n"))
        }
    }

    struct Show: ParsableCommand {
        @OptionGroup var scope: ScopeOptions
        @OptionGroup var terminal: TerminalOptions

        func run() throws {
            let console = terminal.console(command: "repo show")
            let result = try BranchLink().repository(scope: scope.scope)
            let source = result.repository.remoteURL.map { "\n" + $0 } ?? ""
            try console.show(result, text: repositoryRow(result) + source)
        }
    }

    struct Locate: ParsableCommand {
        @Argument(help: "Stored repository ID.") var id: String
        @OptionGroup var data: DataOptions
        @OptionGroup var terminal: TerminalOptions

        func run() throws {
            let console = terminal.console(command: "repo locate")
            let path = try BranchLink().locateRepository(id: id, scope: Scope(dataDirectory: data.dataDir))
            try console.show(["path": path], text: path)
        }
    }

    struct Remove: ParsableCommand {
        @Argument(help: "Repository ID whose local registrations should be removed.") var id: String
        @OptionGroup var terminal: TerminalOptions

        func run() throws {
            let console = terminal.console(command: "repo remove")
            try BranchLink().removeRepository(id: id)
            try console.show(["repositoryId": id], text: "Removed local registration for \(id).")
        }
    }
}

private func repositoryRow(_ row: RepositoryView) -> String {
    ([row.repository.id, row.repository.name] + row.paths).joined(separator: "\t")
}

struct Config: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Read and write BranchLink settings. Use config --data-dir <path> to set the persistent data directory.",
        subcommands: [List.self, Get.self, Set.self, SetDataDirectory.self],
        defaultSubcommand: SetDataDirectory.self
    )

    struct SetDataDirectory: ParsableCommand {
        static let configuration = CommandConfiguration(shouldDisplay: false)

        @Option(help: "Set the persistent data directory.")
        var dataDir: String?

        @OptionGroup var terminal: TerminalOptions

        func run() throws {
            guard let dataDir else { throw CleanExit.helpRequest(Config()) }
            let console = terminal.console(command: "config")
            try BranchLink().configure(key: "storage.path", value: dataDir, local: false, scope: Scope())
            try console.show(["key": "storage.path"], text: "Updated storage.path.")
        }
    }

    struct ConfigOptions: ParsableArguments {
        @OptionGroup var scope: ScopeOptions
        @OptionGroup var terminal: TerminalOptions
        @Flag(help: "Use repository settings.") var local = false
        @Flag(help: "Use machine settings.") var global = false

        func validateScope(setting: Bool = false) throws {
            if local && global { throw BranchLinkError.input("--local and --global are mutually exclusive.") }
            if global || (setting && !local) {
                if scope.repo != nil || scope.data.dataDir != nil {
                    throw BranchLinkError.input("Global configuration does not use --repo or --data-dir.")
                }
            }
        }

        func settings() throws -> [String: String] {
            try validateScope()
            return try BranchLink().settings(scope: scope.scope, globalOnly: global, localOnly: local)
        }
    }

    struct List: ParsableCommand {
        @OptionGroup var options: ConfigOptions

        func run() throws {
            let console = options.terminal.console(command: "config list")
            let values = try options.settings()
            try console.show(values, text: values.keys.sorted().map { "\($0) = \(values[$0] ?? "")" }.joined(separator: "\n"))
        }
    }

    struct Get: ParsableCommand {
        @Argument(help: "Configuration key.") var key: String
        @OptionGroup var options: ConfigOptions

        func run() throws {
            let console = options.terminal.console(command: "config get")
            guard Settings.defaults[key] != nil else { throw BranchLinkError.input("Unknown configuration key.") }
            guard let value = try options.settings()[key] else { throw BranchLinkError.input("The configuration key is unset.") }
            try console.show(["key": key, "value": value], text: value)
        }
    }

    struct Set: ParsableCommand {
        @Argument(help: "Configuration key.") var key: String
        @Argument(help: "New value.") var value: String
        @OptionGroup var options: ConfigOptions

        func run() throws {
            let console = options.terminal.console(command: "config set")
            try options.validateScope(setting: true)
            try BranchLink().configure(key: key, value: value, local: options.local, scope: options.scope.scope)
            try console.show(["key": key], text: "Updated \(key).")
        }
    }
}

struct Auth: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Manage GitHub CLI and Asana authentication.",
                                                     subcommands: [Login.self, Logout.self, Status.self, Test.self])

    struct Login: ParsableCommand {
        @Argument(help: "github or asana.") var provider: Provider
        @OptionGroup var terminal: TerminalOptions

        func run() throws {
            let console = terminal.console(command: "auth login")
            guard console.interactive else { throw BranchLinkError.input("Authentication login requires a terminal.") }
            switch provider {
            case .github:
                try GitHubCLIProvider().login()
            case .asana:
                var buffer = [CChar](repeating: 0, count: 1_024)
                defer { buffer.withUnsafeMutableBytes { if let base = $0.baseAddress { _ = memset_s(base, $0.count, 0, $0.count) } } }
                guard readpassphrase("Asana personal access token: ", &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
                    throw BranchLinkError(130, "cancelled", "Token entry ended.")
                }
                let token = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                try KeychainAsanaCredentials().save(token)
            }
            try console.show(["provider": provider.rawValue], text: "Authentication saved for \(provider.rawValue).")
        }
    }

    struct Logout: ParsableCommand {
        @Argument(help: "github or asana.") var provider: Provider
        @OptionGroup var terminal: TerminalOptions

        func run() throws {
            let console = terminal.console(command: "auth logout")
            switch provider {
            case .github:
                try console.show(["command": "gh auth logout"], text: "Run gh auth logout to remove the GitHub CLI login.")
            case .asana:
                try KeychainAsanaCredentials().remove()
                try console.show(["provider": provider.rawValue], text: "Removed BranchLink's Asana token from Keychain.")
            }
        }
    }

    struct Status: ParsableCommand {
        @OptionGroup var terminal: TerminalOptions

        func run() throws {
            let console = terminal.console(command: "auth status")
            let github: String
            do { github = try GitHubCLIProvider().authenticationStatus() }
            catch let error as BranchLinkError where error.code == "gh_not_installed" { github = "not_installed" }
            let asana = try KeychainAsanaCredentials().token() == nil ? "not_configured" : "configured"
            try console.show(["github": github, "asana": asana], text: "GitHub: \(github)\nAsana: \(asana)")
        }
    }

    struct Test: AsyncParsableCommand {
        @Argument(help: "GitHub issue or Asana task URL to test.") var url: String
        @OptionGroup var terminal: TerminalOptions

        func run() async throws {
            let console = terminal.console(command: "auth test")
            let reference = try IssueReference(url)
            try await BranchLink().testAuthentication(reference)
            try console.show(["provider": reference.provider.rawValue, "url": reference.url.absoluteString],
                             text: "Read access confirmed for \(reference.url.absoluteString).")
        }
    }
}
