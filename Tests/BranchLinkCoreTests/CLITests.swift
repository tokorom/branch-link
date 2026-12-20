import Foundation
import Testing

private final class TestBundleAnchor: NSObject {}

private struct CLIResult {
    let code: Int32
    let output: Data
    let diagnostics: Data

    func object(stderr: Bool = false) throws -> [String: Any] {
        let data = stderr ? diagnostics : output
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

@Test func executableHonorsJSONStdinAndNonInteractiveContract() throws {
    let fixture = try Sandbox()
    defer { fixture.cleanup() }
    let home = fixture.root.appending(path: "test-home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    let executable = Bundle(for: TestBundleAnchor.self).bundleURL.deletingLastPathComponent().appending(path: "branchlink")
    try #require(FileManager.default.isExecutableFile(atPath: executable.path))

    func cli(_ arguments: [String], input: String? = nil, path: String? = nil) throws -> CLIResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = fixture.repository
        var environment = ProcessInfo.processInfo.environment
        environment["CFFIXED_USER_HOME"] = home.path
        environment["HOME"] = home.path
        if let path { environment["PATH"] = path }
        process.environment = environment
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        if let input { try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let diagnostics = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CLIResult(code: process.terminationStatus, output: output, diagnostics: diagnostics)
    }

    let defaultData = home.appending(path: ".branchlink")
    let manifest = defaultData.appending(path: "manifest.json")
    let registry = home.appending(path: "Library/Application Support/BranchLink/config.json")
    let defaultConfig = try cli(["config", "get", "storage.path"])
    #expect(defaultConfig.code == 0)
    #expect(String(decoding: defaultConfig.output, as: UTF8.self).trimmingCharacters(in: .newlines) == defaultData.path)
    #expect(try cli(["init", "--json"]).code == 2)
    let issueURL = "https://github.com/example/app/issues/123"
    let json = #"{"schemaVersion":1,"url":"https://github.com/example/app/issues/123","title":"Caption bug","body":"外部再生の字幕","comments":[]}"#
    let arguments = ["link", issueURL, "--source", "manual", "--stdin", "--offline", "--json"]
    let dryRun = try cli(arguments + ["--dry-run"], input: json)
    #expect(dryRun.code == 0)
    #expect(!FileManager.default.fileExists(atPath: defaultData.path))
    #expect(!FileManager.default.fileExists(atPath: registry.path))

    let emptyMetadata = try cli(["meta", "--json"])
    #expect(emptyMetadata.code == 0)
    #expect(try emptyMetadata.object()["result"] as? [String: String] == [:])
    #expect(!FileManager.default.fileExists(atPath: defaultData.path))
    #expect(try cli(["meta", "review.owner", "山田 太郎"]).code == 0)
    #expect(try cli(["meta", "review.owner", "佐藤 花子"]).code == 0)
    #expect(try cli(["meta", "note", ""]).code == 0)
    #expect(try cli(["meta", "note"]).output == Data("\n".utf8))
    #expect(try cli(["meta", "--list"]).output == Data("note=\nreview.owner=佐藤 花子\n".utf8))
    #expect(try cli(["meta", "--list", "--clear"]).code == 2)
    #expect(try cli(["meta", "--unset", "note"]).code == 0)
    #expect(try cli(["meta", "--unset", "note"]).code == 4)
    #expect(try cli(["meta", "note"]).code == 4)
    try fixture.git(["switch", "-c", "other"])
    #expect(try cli(["meta", "--list"]).output.isEmpty)
    #expect(try cli(["meta", "review.owner", "other branch"]).code == 0)
    try fixture.git(["switch", "main"])

    let linked = try cli(arguments, input: json)
    #expect(linked.code == 0)
    #expect(linked.diagnostics.isEmpty)
    #expect(FileManager.default.fileExists(atPath: manifest.path))
    #expect(FileManager.default.fileExists(atPath: registry.path))
    #expect(!FileManager.default.fileExists(atPath: defaultData.appending(path: ".git").path))
    let result = try linked.object()
    #expect(result["schemaVersion"] as? Int == 1)
    #expect(result["ok"] as? Bool == true)
    #expect(result["branch"] as? String == "main")
    #expect(result["createdBranch"] as? Bool == false)
    let showCurrent = try cli(["show"])
    #expect(showCurrent.code == 0)
    #expect(showCurrent.output == Data("Branch: main\n\nCaption bug\n\n\(issueURL)\n\n外部再生の字幕\n".utf8))
    #expect(try cli(["show", "--url"]).output == Data("\(issueURL)\n".utf8))
    #expect(try cli(["meta", "review.owner"]).output == Data("佐藤 花子\n".utf8))
    try #require(try cli(["meta", "note", "{{title}}"]).code == 0)
    let custom = try cli(["show", "--custom", "題名={{title}} | {{url}}{{nl}}{{nl}}{{body}}\n{{meta:review.owner}}/{{meta:note}}/{{meta:missing}}/{{unknown}}/{{title}}"])
    #expect(custom.code == 0 && custom.diagnostics.isEmpty)
    #expect(custom.output == Data("題名=Caption bug | \(issueURL)\n\n外部再生の字幕\n佐藤 花子/{{title}}//{{unknown}}/Caption bug\n".utf8))
    for option in [["--format", "text"], ["--json"], ["--title"], ["--comments"]] {
        let conflicting = try cli(["show", "--custom", "{{title}}"] + option)
        #expect(conflicting.code == 2 && conflicting.output.isEmpty)
    }
    #expect(try cli(["meta", "--clear"]).code == 0)
    #expect(try cli(["meta", "--clear"]).code == 0)
    #expect(try cli(["meta", "--json"]).object()["result"] as? [String: String] == [:])
    try fixture.git(["switch", "other"])
    #expect(try cli(["meta", "--json"]).object()["result"] as? [String: String] == ["review.owner": "other branch"])
    try fixture.git(["switch", "main"])

    let sharedStorage = ["--data-dir", registry.deletingLastPathComponent().path]
    #expect(try cli(["meta", "note", "shared storage"] + sharedStorage).code == 0)
    #expect(try cli(["meta", "note"] + sharedStorage).output == Data("shared storage\n".utf8))
    #expect(try cli(["meta", "note"]).code == 4)

    let search = try cli(["search", "字幕", "--field", "body", "--format", "json"])
    let matches = try search.object()["result"] as? [[String: Any]]
    #expect(matches?.first?["branch"] as? String == "main")
    #expect(search.code == 0 && search.diagnostics.isEmpty)
    let missing = try cli(["search", "not-found", "--format=json", "--offline"])
    #expect(try (missing.object()["result"] as? [String]) == [])
    #expect(missing.code == 0)

    let list = try cli(["list", "--json"])
    let listRows = try list.object()["result"] as? [[String: Any]]
    let verboseList = try cli(["list", "--verbose", "--json"])
    let verboseRows = try verboseList.object()["result"] as? [[String: Any]]
    #expect(listRows?.first?["body"] == nil)
    #expect(verboseRows?.first?["body"] as? String == "外部再生の字幕")
    let verboseText = try cli(["list", "--verbose"])
    #expect(String(decoding: verboseText.output, as: UTF8.self).contains("\t外部再生の字幕\n"))
    let missingFZF = try cli(["search", "--fzf"], path: home.path)
    #expect(missingFZF.code == 0 && missingFZF.output.isEmpty)
    #expect(String(decoding: missingFZF.diagnostics, as: UTF8.self).contains("warning: fzf was not found on PATH"))
    #expect(try cli(["search", "--fzf", "--json"]).code == 2)
    #expect(try cli(["search", "--fzf", "--no-interactive"]).code == 2)
    #expect(try cli(["search"]).code == 2)

    let configured = try cli(["config", "--data-dir", "../data", "--json"])
    #expect(configured.code == 0 && configured.diagnostics.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.data.path))
    let configuredPath = try cli(["config", "get", "storage.path", "--global"])
    #expect(configuredPath.code == 0)
    #expect(try cli(["show", "--json"]).code == 4)
    #expect(try cli(["show", "--data-dir", "~/.branchlink", "--json"]).code == 0)
    let overridePath = try cli(["config", "get", "storage.path", "--data-dir", "~/.branchlink"])
    #expect(overridePath.code == 0)
    #expect(overridePath.output == defaultConfig.output)
    #expect(try cli(arguments, input: json).code == 0)
    #expect(FileManager.default.fileExists(atPath: fixture.data.appending(path: "manifest.json").path))
    let actualPath = String(decoding: configuredPath.output, as: UTF8.self).trimmingCharacters(in: .newlines)
    #expect(URL(filePath: actualPath).resolvingSymlinksInPath().path == fixture.data.resolvingSymlinksInPath().path)
    #expect(try cli(["config", "set", "storage.path", defaultData.path]).code == 0)

    let insufficient = try cli(arguments + ["--create", "--no-ai"], input: json)
    #expect(insufficient.code == 2 && insufficient.output.isEmpty)
    #expect(try insufficient.object(stderr: true)["ok"] as? Bool == false)
    let invalid = try cli(["show", "--json", "--bogus"])
    #expect(invalid.code == 2 && invalid.output.isEmpty)
    let error = try invalid.object(stderr: true)["error"] as? [String: String]
    #expect(error?["code"] == "invalid_input")
    let secondIssueURL = "https://app.asana.com/0/123/456"
    let secondIssueJSON = #"{"schemaVersion":1,"url":"https://app.asana.com/0/123/456","title":"Second issue","body":"Another issue"}"#
    let secondIssue = try cli([
        "link", secondIssueURL, "--source", "manual", "--stdin", "--offline", "--json",
    ], input: secondIssueJSON)
    try #require(secondIssue.code == 0)
    let customList = try cli(["show", "--custom=- {{title}}: {{meta:version}}"])
    #expect(customList.code == 0)
    #expect(customList.output == Data("- Caption bug: \n- Second issue: \n".utf8))
    let ambiguousCopy = try cli(["copy", "--branch", "main", "--offline", "--json"])
    #expect(ambiguousCopy.code == 2 && ambiguousCopy.output.isEmpty)
    let copyError = try ambiguousCopy.object(stderr: true)["error"] as? [String: String]
    #expect(copyError?["message"] == "More than one result matched. Supply an explicit selection.")
    let unlink = try cli(["unlink", "--all", "--no-interactive", "--json"])
    #expect(unlink.code == 2 && unlink.output.isEmpty)
    let confirmed = try cli(["unlink", "--all", "--yes", "--json"])
    #expect(confirmed.code == 0)
    #expect(try cli(["show", "--json"]).code == 4)
    #expect(try cli(["copy", "--all", "--json"]).code == 4)

    let lastBranch = ["show", "--last-branch"]
    let openLastBranch = ["open", "--last-branch", "--local", "--json"]
    let switchLastBranch = ["switch", "--last-branch", "--json"]
    let lastMetadata = ["meta", "--last-branch"]
    let lastCommit = ["commit", "--show", "--last-branch"]
    #expect(try cli(lastBranch + ["--branch", "main", "--json"]).code == 2)
    #expect(try cli(lastBranch + ["--json"]).code == 4)
    #expect(try cli(openLastBranch + ["--branch", "main"]).code == 2)
    #expect(try cli(openLastBranch).code == 4)
    #expect(try cli(switchLastBranch).code == 4)
    for conflictingTarget in [["--branch", "main"], ["--url", issueURL], ["captions"]] {
        #expect(try cli(switchLastBranch + conflictingTarget).code == 2)
    }
    #expect(try cli(lastMetadata + ["version"]).code == 4)
    #expect(try cli(lastMetadata + ["version", "1.2.3"]).code == 4)
    #expect(try cli(lastCommit).code == 4)
    #expect(try cli(["commit", "--last-branch"]).code == 2)
    #expect(try cli(lastCommit + ["--regenerate"]).code == 4)
    #expect(try cli(["commit", "--last-branch", "--last-commit"]).code == 4)
    #expect(try cli(["commit", "--last-branch", "--branch", "main", "--last-commit"]).code == 2)
    #expect(try cli(["commit", "--last-commit", "--commit", "HEAD"]).code == 2)
    #expect(try cli(["commit", "--commit", "HEAD", "--regenerate"]).code == 2)

    // Introduce the PR merge via a ref update, as when fetching a merge from GitHub.
    try fixture.git(["switch", "-c", "feature/captions"])
    try fixture.git(["commit", "--allow-empty", "-m", "Fix captions"])
    try #require(try cli(arguments, input: json).code == 0)
    try #require(try cli(["meta", "version", "1.2.3"]).code == 0)
    let initialTip = try fixture.git(["rev-parse", "HEAD"])
    #expect(try cli(["commit", "--show"]).code == 4)
    #expect(try cli(["commit"]).code == 0)
    #expect(try cli(["commit", "--show"]).output == Data("Caption bug\n\n\(issueURL)\n".utf8))
    #expect(try fixture.git(["rev-parse", "HEAD"]) == initialTip)
    try Data("Fixed captions\n".utf8).write(to: fixture.repository.appending(path: "tracked"))
    try fixture.git(["add", "tracked"])
    let savedMessage = try cli(["commit", "--regenerate", "--show"])
    try #require(savedMessage.code == 0)
    #expect(savedMessage.output == Data("Caption bug\n\n\(issueURL)\n".utf8))
    try fixture.git(["commit", "-m", "Fix tracked file"])
    let featureTip = try fixture.git(["rev-parse", "HEAD"])
    try #require(try cli(["commit", "--last-commit"]).code == 0)
    let nonInteractive = try cli(["commit"], input: "y\n")
    #expect(nonInteractive.code == 2)
    #expect(String(decoding: nonInteractive.diagnostics, as: UTF8.self).contains("--regenerate"))
    #expect(try cli(["commit", "--show"]).output == Data("Fix tracked file\n".utf8))
    #expect(try cli(["commit", "--regenerate"]).code == 0)
    #expect(try cli(["commit", "--show"]).output == savedMessage.output)
    #expect(try fixture.git(["rev-parse", "HEAD"]) == featureTip)
    try Data("Unstaged captions\n".utf8).write(to: fixture.repository.appending(path: "tracked"))
    let unstagedDiff = try fixture.git(["diff", "--", "tracked"])
    try #require(try cli(["commit", "--last-commit"]).code == 0)
    #expect(try cli(["commit", "--regenerate"]).code == 0)
    #expect(try cli(["commit", "--show"]).output == savedMessage.output)
    #expect(try fixture.git(["rev-parse", "HEAD"]) == featureTip)
    #expect(try fixture.git(["diff", "--cached"]) == "")
    #expect(try fixture.git(["diff", "--", "tracked"]) == unstagedDiff)
    try fixture.git(["restore", "--", "tracked"])
    try fixture.git(["switch", "-c", "test-pr-merge", "main"])
    try fixture.git(["merge", "--no-ff", "-m", "Merge pull request #9 from fork/feature/captions", "feature/captions"])
    let prMerge = try fixture.git(["rev-parse", "HEAD"])
    try fixture.git(["update-ref", "-m", "pull: Fast-forward", "refs/heads/main", prMerge])
    try fixture.git(["switch", "main"])
    try fixture.git(["branch", "-d", "feature/captions", "test-pr-merge"])
    let deletedBranchSwitch = try cli(switchLastBranch)
    #expect(deletedBranchSwitch.code == 4 && deletedBranchSwitch.output.isEmpty)
    let switchError = try deletedBranchSwitch.object(stderr: true)["error"] as? [String: String]
    #expect(switchError?["message"] == "Local branch does not exist.")
    #expect(try fixture.git(["branch", "--show-current"]) == "main")
    let mergedMessage = try cli(lastCommit)
    #expect(mergedMessage.code == 0 && mergedMessage.output == savedMessage.output)
    #expect(try cli(lastCommit + ["--fm"]).code == 4)
    #expect(try cli(["commit", "--show"]).code == 4)
    #expect(try fixture.git(["rev-parse", "HEAD"]) == prMerge)
    let mergedVersion = try cli(lastMetadata + ["version"])
    #expect(mergedVersion.code == 0 && mergedVersion.output == Data("1.2.3\n".utf8))
    #expect(try cli(lastMetadata + ["--list"]).output == Data("version=1.2.3\n".utf8))
    #expect(try cli(lastMetadata + ["--json"]).object()["result"] as? [String: String] == ["version": "1.2.3"])
    #expect(try cli(lastMetadata + ["missing"]).code == 4)
    #expect(try cli(["meta", "version"]).code == 4)
    let showPR = try cli(lastBranch + ["--format", "json"])
    #expect(showPR.code == 0)
    #expect((try showPR.object()["result"] as? [String: Any])?["branch"] as? String == "feature/captions")
    #expect(showPR.output == (try cli(["show", "--branch", "feature/captions", "--format", "json"])).output)
    let customFormat = ["--custom", "{{branch}} {{title}} ({{meta:version}}) {{url}}"]
    for target in [lastBranch, ["show", "--branch", "feature/captions"]] {
        let markdown = try cli(target + ["--format", "markdown"])
        #expect(markdown.code == 0)
        #expect(String(decoding: markdown.output, as: UTF8.self).hasPrefix("Branch: feature/captions\n\n# Caption bug\n"))
        let rendered = try cli(target + customFormat)
        #expect(rendered.code == 0)
        #expect(rendered.output == Data("feature/captions Caption bug (1.2.3) \(issueURL)\n".utf8))
    }

    try #require(try cli(["meta", "version", "main"]).code == 0)
    let updatedVersion = try cli(["meta", "version", "1.2.4", "--last-branch"])
    #expect(updatedVersion.code == 0 && updatedVersion.output.isEmpty)
    #expect(try cli(lastMetadata + ["version"]).output == Data("1.2.4\n".utf8))
    #expect(try cli(lastMetadata + ["--list", "--clear"]).code == 2)
    #expect(try cli(lastMetadata + ["--unset", "version"]).code == 0)
    #expect(try cli(lastMetadata + ["--unset", "version"]).code == 4)
    try #require(try cli(lastMetadata + ["version", "1.2.5"]).code == 0)
    let clearedMetadata = try cli(lastMetadata + ["--clear"])
    #expect(clearedMetadata.code == 0 && clearedMetadata.output.isEmpty)
    #expect(try cli(lastMetadata + ["--clear"]).code == 0)
    #expect(try cli(lastMetadata + ["--json"]).object()["result"] as? [String: String] == [:])
    #expect(try cli(["meta", "version"]).output == Data("main\n".utf8))
    #expect(try cli(lastBranch + ["--format", "json"]).output == showPR.output)
    #expect(try cli(lastCommit).output == savedMessage.output)

    let importedMerge = try cli(["commit", "--last-branch", "--last-commit"])
    #expect(importedMerge.code == 0 && importedMerge.output.isEmpty)
    #expect(try cli(lastCommit).output == Data("Fix tracked file\n".utf8))
    #expect(try cli(["commit", "--last-branch", "--regenerate"]).code == 0)
    #expect(try cli(lastCommit).output == savedMessage.output)
    try #require(try cli(["commit", "--last-branch", "--last-commit"]).code == 0)
    #expect(try cli(["commit", "--branch", "feature/captions", "--regenerate"]).code == 0)
    #expect(try cli(lastCommit).output == savedMessage.output)
    #expect(try cli(["commit", "--show"]).code == 4)
    #expect(try fixture.git(["rev-parse", "HEAD"]) == prMerge)

    try fixture.git(["switch", "-c", "feature/second"])
    try fixture.git(["commit", "--allow-empty", "-m", "Second change", "-m", "日本語の本文\n\nSecond paragraph."])
    try #require(try cli(["link", secondIssueURL, "--source", "manual", "--stdin", "--offline", "--json"], input: secondIssueJSON).code == 0)
    try fixture.git(["switch", "main"])
    try fixture.git(["merge", "--ff-only", "feature/second"])
    try fixture.git(["commit", "--allow-empty", "-m", "Follow-up on main"])
    #expect(try cli(lastBranch + ["--title"]).output == Data("Second issue\n".utf8))
    #expect(try cli(lastCommit).code == 4)
    let recent = lastCommit + ["-n", "2"]
    #expect(try cli(recent).output == savedMessage.output)
    #expect(try cli(recent + ["--fm"]).code == 4)
    #expect(try cli(lastCommit + ["-n", "1"]).code == 4)
    #expect(try cli(lastCommit + ["-n", "0"]).code == 2)
    #expect(try cli(["commit", "--show", "-n", "2"]).code == 2)
    #expect(try cli(["commit", "--last-branch", "-n", "2"]).code == 2)
    for conflict in [["--regenerate"], ["--last-commit"], ["--commit", "HEAD"], ["--branch", "main"]] {
        #expect(try cli(recent + conflict).code == 2)
    }
    let importStorage = ["--data-dir", fixture.root.appending(path: "import-data").path]
    let secondMessage = Data("Second change\n\n日本語の本文\n\nSecond paragraph.\n".utf8)
    try #require(try cli(["commit", "--last-branch", "--last-commit"]).code == 0)
    let bothMessages = secondMessage + Data("\n".utf8) + savedMessage.output
    #expect(try cli(recent).output == bothMessages)
    #expect(try cli(lastCommit + ["--max-count", "5"]).output == bothMessages)
    #expect(try cli(lastCommit + ["-n", "1"]).output == secondMessage)
    let lastImport = try cli(["commit", "--last-branch", "--last-commit", "--show"] + importStorage)
    #expect(lastImport.code == 0 && lastImport.output == secondMessage)
    #expect(try cli(["commit", "--last-commit"] + importStorage).code == 0)
    #expect(try cli(["commit", "--show"] + importStorage).output == Data("Follow-up on main\n".utf8))
    let namedBranch = ["--branch", "feature/second"]
    let explicitImport = try cli(["commit", "--commit", "HEAD~2^2", "--fm", "--show"] + namedBranch + importStorage)
    #expect(explicitImport.code == 0, "\(String(decoding: explicitImport.diagnostics, as: UTF8.self))")
    #expect(explicitImport.output == Data("Fix tracked file\n".utf8))
    #expect(try cli(["commit", "--fm", "--show"] + namedBranch + importStorage).output == explicitImport.output)
    #expect(try cli(["commit", "--show"] + namedBranch + importStorage).output == secondMessage)
    #expect(try cli(["commit", "--commit", "unknown-ref"] + namedBranch + importStorage).code == 4)
    #expect(try cli(["commit", "--show"] + namedBranch + importStorage).output == secondMessage)
    #expect(try fixture.git(["log", "-1", "--format=%s"]) == "Follow-up on main")
    try fixture.git(["reset", "--keep", prMerge])
    #expect(try cli(lastBranch + ["--title"]).output == Data("Caption bug\n".utf8))

    try fixture.git(["merge", "--no-ff", "-m", "Custom merge subject", "feature/second"])
    #expect(try cli(lastBranch + ["--title"]).output == Data("Second issue\n".utf8))
    #expect(try cli(["show", "--json"]).code == 4)
    try #require(try cli(arguments + ["--branch", "feature/second"], input: json).code == 0)
    try fixture.git(["branch", "-d", "feature/second"])
    #expect(try cli(recent).output == bothMessages)
    let ambiguousOpen = try cli(openLastBranch)
    #expect(ambiguousOpen.code == 2 && ambiguousOpen.output.isEmpty)
    let openError = try ambiguousOpen.object(stderr: true)["error"] as? [String: String]
    #expect(openError?["message"] == "More than one result matched. Supply an explicit selection.")

    try fixture.git(["switch", "-c", "feature/metadata-only"])
    try fixture.git(["commit", "--allow-empty", "-m", "Metadata-only change"])
    try fixture.git(["switch", "main"])
    try fixture.git(["merge", "--ff-only", "feature/metadata-only"])
    let emptyStorage = fixture.root.appending(path: "switch-data")
    let switched = try cli(switchLastBranch + ["--data-dir", emptyStorage.path])
    #expect(switched.code == 0)
    #expect(try switched.object()["result"] as? [String: String] == ["branch": "feature/metadata-only"])
    #expect(try fixture.git(["branch", "--show-current"]) == "feature/metadata-only")
    #expect(!FileManager.default.fileExists(atPath: emptyStorage.path))
    try fixture.git(["switch", "main"])
    try fixture.git(["branch", "-d", "feature/metadata-only"])
    #expect(try cli(recent).output == secondMessage)
    #expect(try cli(lastCommit + ["-n", "3"]).output == bothMessages)
    let deletedBranchImport = try cli(["commit", "--last-branch", "--last-commit"] + importStorage)
    #expect(deletedBranchImport.code == 0 && deletedBranchImport.output.isEmpty)
    #expect(try cli(lastCommit + importStorage).output == Data("Metadata-only change\n".utf8))
    #expect(try cli(lastMetadata + ["version"]).code == 4)
    #expect(try cli(lastMetadata + ["--clear"]).code == 0)
    try #require(try cli(lastMetadata + ["version", "1.2.6"]).code == 0)
    let firstVersion = try cli(lastMetadata + ["version"])
    #expect(firstVersion.code == 0 && firstVersion.output == Data("1.2.6\n".utf8))
    #expect(try cli(["meta", "version"]).output == Data("main\n".utf8))
    #expect(try cli(lastBranch + ["--title"]).code == 4)
}
