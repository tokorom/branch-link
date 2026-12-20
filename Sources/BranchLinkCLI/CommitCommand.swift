import AppKit
import ArgumentParser
import BranchLinkCore
import Foundation

struct Commit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Generate, reuse, or register a commit message for a branch.")

    @OptionGroup var scope: ScopeOptions
    @OptionGroup var target: BranchOptions
    @Flag(help: "Use the issue title, a blank line, and the URL (default).") var title = false
    @Flag(help: "Generate a message with Apple Foundation Models.") var fm = false
    @Flag(help: "Regenerate and save the target branch's message without confirmation.") var regenerate = false
    @Flag(help: "Show the message without committing.") var show = false
    @Flag(help: "Copy the message to the clipboard without committing.") var copy = false
    @Flag(help: "Target the last branch merged into the current branch.") var lastBranch = false
    @Option(name: [.customShort("n"), .long], help: ArgumentHelp(
        "Show saved messages from up to N distinct recently merged branches (--show --last-branch).",
        valueName: "N"))
    var maxCount: Int?
    @Flag(help: "Register the message from the target branch's latest commit.") var lastCommit = false
    @Option(help: ArgumentHelp("Register the message from an existing commit.", valueName: "ref")) var commit: String?

    func validate() throws {
        if title && fm { throw ValidationError("--title and --fm are mutually exclusive.") }
        if lastBranch && target.branch != nil { throw ValidationError("--last-branch and --branch are mutually exclusive.") }
        if let maxCount {
            guard maxCount > 0 else { throw ValidationError("--max-count must be positive.") }
            guard show && lastBranch && !regenerate && !lastCommit && commit == nil else {
                throw ValidationError("--max-count requires --show --last-branch without regeneration or registration.")
            }
        }
        if lastCommit && commit != nil { throw ValidationError("--last-commit and --commit are mutually exclusive.") }
        if regenerate && (lastCommit || commit != nil) {
            throw ValidationError("--regenerate cannot be used with --last-commit or --commit.")
        }
    }

    func run() async throws {
        let app = BranchLink()
        let mode: CommitMessageMode = fm ? .fm : .title
        let message: String
        if let maxCount, maxCount > 1 {
            message = try app.recentCommitMessages(scope: scope.scope, mode: mode, limit: maxCount)
        } else if lastCommit || commit != nil {
            message = try app.registerCommitMessage(scope: scope.scope, mode: mode, branch: target.branch,
                                                    lastBranch: lastBranch, commit: commit)
        } else {
            message = try await app.commitMessage(scope: scope.scope, mode: mode, regenerate: regenerate,
                                                  committing: !show && !copy, lastBranch: lastBranch, branch: target.branch) { branch in
                let console = Console(json: false, noInteractive: false)
                guard console.interactive else {
                    throw BranchLinkError.input("A commit message is already saved. Use --regenerate to overwrite it.")
                }
                return try console.askConfirmation("Regenerate the saved commit message for \(branch)?", defaultYes: true)
            }
        }
        if copy { try await Self.copyToClipboard(message) }
        if show { try FileHandle.standardOutput.write(contentsOf: Data(message.utf8)) }
    }

    @MainActor private static func copyToClipboard(_ message: String) throws {
        let clipboard = NSPasteboard.general
        clipboard.prepareForNewContents(with: .currentHostOnly)
        guard clipboard.setString(message, forType: .string) else {
            throw BranchLinkError(1, "clipboard_error", "Could not copy the commit message to the clipboard.")
        }
    }
}
