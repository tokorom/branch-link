import ArgumentParser
import BranchLinkCore
import BranchLinkLineEditor
import Darwin
import Foundation

public struct BranchLinkCommand: AsyncParsableCommand {
    private static let version: String = {
        let settings = String(decoding: PackageResources.Version_xcconfig, as: UTF8.self)
        for line in settings.split(whereSeparator: \.isNewline) {
            let assignment = line.split(separator: "=", maxSplits: 1)
            guard assignment.count == 2,
                  assignment[0].trimmingCharacters(in: .whitespaces) == "APP_VERSION" else { continue }
            let value = assignment[1].components(separatedBy: "//")[0].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
        return "unknown"
    }()

    public static let configuration = CommandConfiguration(
        commandName: "branchlink",
        abstract: "Link Git branches to GitHub issues and Asana tasks.",
        version: version,
        subcommands: [Link.self, Unlink.self, Show.self, Open.self, Copy.self,
                      Search.self, List.self, Switch.self, Sync.self, Edit.self,
                      Repositories.self, Config.self, Auth.self, Commit.self, Meta.self, Codex.self]
    )

    public init() {}

    public static func runCLI() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let options = args.prefix { $0 != "--" }
        let wantsJSON = options.contains("--json") || options.contains("--format=json") ||
            zip(options, options.dropFirst()).contains { $0 == "--format" && $1 == "json" }
        do {
            var command = try parseAsRoot(args)
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch let error as BranchLinkError {
            Console.fail(error, json: wantsJSON)
        } catch is CancellationError {
            Console.fail(BranchLinkError(130, "cancelled", "Operation cancelled."), json: wantsJSON)
        } catch let error as ExitCode {
            Darwin.exit(error.rawValue)
        } catch {
            if exitCode(for: error) == .success { exit(withError: error) }
            let message = args.first == "auth"
                ? "Invalid auth arguments. Use branchlink auth --help. Enter the Asana token at the prompt."
                : Self.message(for: error)
            if error is ValidationError {
                Console.fail(.input(message), json: wantsJSON)
            }
            // Argument Parser wraps parse failures with its command context.
            if exitCode(for: error) == .validationFailure {
                Console.fail(.input(message), json: wantsJSON)
            }
            Console.fail(BranchLinkError(1, "execution_error", "The command could not be completed."), json: wantsJSON)
        }
    }
}

struct TerminalOptions: ParsableArguments, Sendable {
    @Flag(help: "Output a JSON object and disable prompts.") var json = false
    @Flag(help: "Disable prompts.") var noInteractive = false
    @Flag(name: .shortAndLong, help: "Suppress supplemental messages.") var quiet = false
    @Flag(name: .shortAndLong, help: "Show additional details (including issue bodies in list).") var verbose = false
    @Flag(help: "Disable color.") var noColor = false

    func console(command: String, jsonFormat: Bool = false) -> Console {
        let console = Console(json: json || jsonFormat, noInteractive: noInteractive)
        if verbose && !quiet && !console.json { console.diagnostic("branchlink \(command)") }
        return console
    }
}

struct DataOptions: ParsableArguments, Sendable {
    @Option(help: "Use this data directory for the command.") var dataDir: String?
}

struct ScopeOptions: ParsableArguments, Sendable {
    @Option(help: "Git repository ID or local path.") var repo: String?
    @OptionGroup var data: DataOptions

    var scope: Scope { Scope(repository: repo, dataDirectory: data.dataDir) }
}

struct BranchOptions: ParsableArguments, Sendable {
    @Option(name: .shortAndLong, help: "Target local branch name.") var branch: String?
}

enum OutputFormat: String, ExpressibleByArgument { case text, json }
enum ShowFormat: String, ExpressibleByArgument { case text, json, markdown }

extension Provider: ExpressibleByArgument {}
extension IssueStatus: ExpressibleByArgument {}
extension IssueSource: ExpressibleByArgument {}
extension SearchField: ExpressibleByArgument {}
extension LinkSort: ExpressibleByArgument {}

struct Console: Sendable {
    let json: Bool
    let noInteractive: Bool

    var interactive: Bool { !json && !noInteractive && isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1 }

    private struct Success<Value: Encodable>: Encodable {
        let schemaVersion = 1
        let ok = true
        let result: Value
    }

    private struct Failure: Encodable {
        struct Payload: Encodable {
            let code: String
            let message: String
            let details: [String: String]?
        }
        let schemaVersion = 1
        let ok = false
        let error: Payload
    }

    func show<T: Encodable>(_ result: T, text: @autoclosure () -> String, flat: Bool = false) throws {
        if json {
            let encoder = WireJSON.encoder()
            let data = flat ? try encoder.encode(result) : try encoder.encode(Success(result: result))
            FileHandle.standardOutput.write(data + Data([10]))
        } else {
            print(Self.terminalSafe(text()))
        }
    }

    static func fail(_ error: BranchLinkError, json: Bool) -> Never {
        if json {
            let response = Failure(error: .init(code: error.code, message: error.message, details: error.details))
            if let data = try? WireJSON.encoder().encode(response) {
                FileHandle.standardError.write(data + Data([10]))
            }
        } else {
            var text = "branchlink: " + error.message
            if let details = error.details {
                for key in details.keys.sorted() { text += "\n\(key): \(details[key] ?? "")" }
            }
            FileHandle.standardError.write(Data((terminalSafe(text) + "\n").utf8))
        }
        Darwin.exit(error.exitCode)
    }

    func diagnostic(_ value: String) {
        FileHandle.standardError.write(Data((Self.terminalSafe(value) + "\n").utf8))
    }

    func prompt(_ label: String, initialValue: String? = nil) throws -> String {
        guard interactive else { throw BranchLinkError.input("Interactive input is unavailable. Supply an explicit option.") }
        let safeLabel = Self.terminalSafe(label)
        let value: String?
        if let initialValue {
            var line: UnsafeMutablePointer<CChar>?
            let status = branchlink_read_edited_line(safeLabel, initialValue, &line)
            defer { free(line) }
            guard status != BRANCHLINK_EDITOR_FAILED else {
                throw BranchLinkError.input("Cannot open the terminal line editor.")
            }
            value = line.flatMap { String(validatingCString: $0) }
        } else {
            FileHandle.standardError.write(Data(safeLabel.utf8))
            value = readLine()
        }
        guard let value else { throw BranchLinkError(130, "cancelled", "Input ended.") }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func choose<T>(_ choices: [T], label: String, defaultChoice: T? = nil, name: (T) -> String) throws -> T {
        guard !choices.isEmpty else { throw BranchLinkError.missing("There are no choices for this operation.") }
        if choices.count == 1 { return choices[0] }
        guard interactive else { throw BranchLinkError.input("More than one result matched. Supply an explicit selection.") }
        for (index, choice) in choices.enumerated() { diagnostic("\(index + 1). \(name(choice))") }
        let response = try prompt(label)
        if response.isEmpty, let defaultChoice { return defaultChoice }
        guard let selected = Int(response), (1...choices.count).contains(selected) else {
            throw BranchLinkError.input("Enter a number from the list.")
        }
        return choices[selected - 1]
    }

    func confirm(_ question: String, yes: Bool = false) throws {
        if yes { return }
        guard interactive else { throw BranchLinkError.input(question + " Confirmation requires a terminal or --yes where supported.") }
        guard try askConfirmation(question, defaultYes: false) else {
            throw BranchLinkError(130, "cancelled", "Operation cancelled.")
        }
    }

    func askConfirmation(_ question: String, defaultYes: Bool) throws -> Bool {
        let hint = defaultYes ? " [Y/n] " : " [y/N] "
        let response = try prompt(question + hint).lowercased()
        return (response.isEmpty && defaultYes) || ["y", "yes"].contains(response)
    }

    static func terminalSafe(_ value: String) -> String {
        String(value.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar)
        })
    }
}

func selectedFormat(_ isJSON: Bool, _ explicit: String?) throws -> Bool {
    if isJSON, let explicit, explicit != "json" {
        throw BranchLinkError.input("--json is only compatible with --format json.")
    }
    return isJSON || explicit == "json"
}

func inputData(_ handle: FileHandle) throws -> Data {
    var data = Data()
    while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
        guard data.count + chunk.count <= ManualIssue.sizeLimit else {
            throw BranchLinkError.input("Issue input exceeds 8 MiB.")
        }
        data.append(chunk)
    }
    return data
}
