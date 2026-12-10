import AppKit
import ArgumentParser
import BranchLinkCore
import Foundation

struct Commit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Generate or reuse a commit message for the current branch.")

    @OptionGroup var scope: ScopeOptions
    @Flag(help: "Use the issue title, a blank line, and the URL (default).") var title = false
    @Flag(help: "Generate a message with Apple Foundation Models.") var fm = false
    @Flag(help: "Replace the saved message for the selected mode.") var regenerate = false
    @Flag(help: "Show the message without committing.") var show = false
    @Flag(help: "Copy the message to the clipboard without committing.") var copy = false
    @Flag(help: "Use the last merged branch's saved message with --show or --copy.") var lastBranch = false

    func validate() throws {
        if title && fm { throw ValidationError("--title and --fm are mutually exclusive.") }
    }

    func run() async throws {
        let message = try await BranchLink().commitMessage(scope: scope.scope, mode: fm ? .fm : .title,
                                                           regenerate: regenerate, committing: !show && !copy,
                                                           lastBranch: lastBranch)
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
