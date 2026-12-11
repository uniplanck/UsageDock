import Foundation
import XCTest
@testable import UsageDock

/// Pure string checks plus a few bash runs of the wrapper. Nothing here opens
/// Terminal or runs osascript: the closer is replaced by a recording stub.
final class TerminalLoginWindowTests: XCTestCase {
    private let accountID = UUID(uuidString: "0F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9")!

    // MARK: Keys and titles

    func testKeysCoverDefaultAccountAndNewProfiles() {
        XCTAssertEqual(TerminalLoginKey.defaultProfile(.claude).identifier, "claude:default")
        XCTAssertEqual(TerminalLoginKey.account(.claude, id: accountID).identifier, "claude:0f1e2d3c")
        XCTAssertEqual(TerminalLoginKey.account(.antigravity, id: accountID).identifier, "antigravity:0f1e2d3c")
        XCTAssertEqual(TerminalLoginKey.newProfile(.codex).identifier, "codex:new")
        XCTAssertEqual(TerminalLoginKey.newProfile(.kimi).identifier, "kimi:new")
        XCTAssertEqual(TerminalLoginKey.newProfile(.grok).identifier, "grok:new")
        XCTAssertEqual(TerminalLoginKey.defaultProfile(.antigravity).identifier, "antigravity:default")
        XCTAssertNotEqual(TerminalLoginKey.newProfile(.codex), TerminalLoginKey.newProfile(.grok))
    }

    func testTitleIsPrefixPlusTokenAndPrefixesDoNotOverlap() {
        let key = TerminalLoginKey.account(.claude, id: accountID)
        let prefix = TerminalLoginWindow.titlePrefix(for: key)
        XCTAssertEqual(prefix, "UsageDock Login · Claude · 0f1e2d3c · ")
        XCTAssertEqual(TerminalLoginWindow.title(for: key, token: "ab12cd"), "UsageDock Login · Claude · 0f1e2d3c · ab12cd")
        XCTAssertTrue(prefix.hasPrefix(TerminalLoginWindow.titleMarker))
        XCTAssertEqual(TerminalLoginWindow.titlePrefix(for: .defaultProfile(.claude)), "UsageDock Login · Claude · default · ")
        XCTAssertEqual(TerminalLoginWindow.titlePrefix(for: .newProfile(.codex)), "UsageDock Login · Codex · new · ")
        XCTAssertEqual(TerminalLoginWindow.titlePrefix(for: .defaultProfile(.antigravity)), "UsageDock Login · Antigravity · default · ")
        XCTAssertFalse(TerminalLoginWindow.title(for: .newProfile(.kimi), token: "zzzzzz")
            .hasPrefix(TerminalLoginWindow.titlePrefix(for: .newProfile(.codex))))
    }

    func testTokensAreSixLowercaseAlphanumerics() {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789")
        let tokens = (0..<20).map { _ in TerminalLoginWindow.makeToken() }
        for token in tokens {
            XCTAssertEqual(token.count, 6)
            XCTAssertTrue(token.allSatisfy(allowed.contains))
        }
        XCTAssertGreaterThan(Set(tokens).count, 1)
    }

    // MARK: Wrapper script text

    func testWrapperScriptQuotesValuesAndUsesDefaultTimings() {
        let title = "UsageDock Login · Claude · default · ab12cd"
        let script = TerminalLoginWindow.wrapperScript(
            command: "HOME='/tmp/it'\\''s' claude auth login",
            scriptPath: "/tmp/it's/login-1.sh",
            closeCommand: TerminalLoginWindow.closeCommand(title: title)
        )
        XCTAssertTrue(script.hasPrefix("#!/bin/bash\n"))
        XCTAssertTrue(script.contains("/bin/rm -f -- '/tmp/it'\\''s/login-1.sh'"))
        XCTAssertTrue(script.contains("trap ':' INT"))
        XCTAssertTrue(script.contains("login_command='HOME='\\''/tmp/it'\\''\\'\\'''\\''s'\\'' claude auth login'"))
        XCTAssertTrue(script.contains("alarm shift; exec \"/bin/sh\", \"-c\", $ARGV[0]"))
        XCTAssertTrue(script.contains("' 900 \"$login_command\""))
        XCTAssertTrue(script.contains("close_delay=10\n"))
        XCTAssertTrue(script.contains("  0)\n"))
        XCTAssertTrue(script.contains("close_delay=1 ;;"))
        XCTAssertTrue(script.contains("  130)\n    close_delay=0 ;;"))
        XCTAssertTrue(script.contains("  127)\n"))
        XCTAssertTrue(script.contains("  142)\n"))
        XCTAssertTrue(script.contains("timed out after 15 minutes"))
        XCTAssertTrue(script.contains("kill -TERM 0"))
        XCTAssertTrue(script.contains("trap '' HUP"))
        XCTAssertTrue(script.contains("POSIX::setsid()"))
        XCTAssertTrue(script.contains("exec '/usr/bin/osascript' '-e' "))
        // The closer receives the full title, token included, as its own argument.
        XCTAssertTrue(script.contains("' '\(title)'\n"))
        XCTAssertTrue(script.contains(") </dev/null >/dev/null 2>&1 &\nexit 0\n"))
        // bash 3.2: no associated arrays or case-modifying expansions.
        XCTAssertFalse(script.contains("declare -A"))
        XCTAssertFalse(script.contains(",,}"))
        XCTAssertFalse(script.contains("^^}"))
    }

    func testWrapperScriptPassesBashSyntaxCheck() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("login-check.sh")
        let script = TerminalLoginWindow.wrapperScript(
            command: "echo \"$HOME\" 'a b'", scriptPath: url.path,
            closeCommand: TerminalLoginWindow.closeCommand(title: "UsageDock Login · Grok · new · 000000")
        )
        try script.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(try runProcess("/bin/bash", ["-n", url.path]).status, 0)
    }

    // MARK: AppleScript text

    func testOpenScriptMatchesPrefixReusesBusyAndClosesFinishedWindows() {
        let script = TerminalLoginWindow.openAppleScript
        XCTAssertTrue(script.hasPrefix("on run argv"))
        XCTAssertTrue(script.contains("set keyPrefix to item 1 of argv"))
        XCTAssertTrue(script.contains("set fullTitle to item 2 of argv"))
        XCTAssertTrue(script.contains("set shellCommand to item 3 of argv"))
        XCTAssertTrue(script.contains("(custom title of t) starts with keyPrefix"))
        XCTAssertTrue(script.contains("if busy of t then"))
        XCTAssertTrue(script.contains("else if tabCount is 1 then"))
        XCTAssertTrue(script.contains("close w"))
        XCTAssertTrue(script.contains("set index of keptWindow to 1"))
        XCTAssertTrue(script.contains("set selected of keptTab to true"))
        XCTAssertTrue(script.contains("return \"reused\""))
        XCTAssertTrue(script.contains("set newTab to do script shellCommand"))
        XCTAssertTrue(script.contains("set custom title of newTab to fullTitle"))
        XCTAssertTrue(script.contains("return \"opened\""))
        XCTAssertTrue(script.contains("on error\n"))
        // The reuse check runs before a new window is created.
        let reuse = script.range(of: "return \"reused\"")!.lowerBound
        let create = script.range(of: "do script shellCommand")!.lowerBound
        XCTAssertLessThan(reuse, create)
    }

    func testCloseScriptUsesExactTitleAndNeverLaunchesTerminal() {
        let script = TerminalLoginWindow.closeAppleScript
        XCTAssertTrue(script.contains("if application \"Terminal\" is not running then return"))
        XCTAssertTrue(script.contains("(custom title of t) is fullTitle"))
        XCTAssertFalse(script.contains("starts with"))
        XCTAssertTrue(script.contains("if not (busy of t) then"))
        XCTAssertTrue(script.contains("(count of tabs of w) is 1"))
        XCTAssertFalse(script.contains("do script"))
        XCTAssertFalse(script.contains("activate"))
        let guardRange = script.range(of: "is not running then return")!
        let tellRange = script.range(of: "tell application \"Terminal\"")!
        XCTAssertLessThan(guardRange.lowerBound, tellRange.lowerBound)
    }

    func testStartupCleanupOnlyClosesIdleMarkedWindowsWhenTerminalIsRunning() {
        let script = TerminalLoginWindow.cleanupAppleScript
        let guardRange = script.range(of: "if application \"Terminal\" is not running then return")!
        let tellRange = script.range(of: "tell application \"Terminal\"")!
        XCTAssertLessThan(guardRange.lowerBound, tellRange.lowerBound)
        XCTAssertTrue(script.contains("(custom title of t) starts with markerPrefix"))
        XCTAssertTrue(script.contains("if not (busy of t) then"))
        XCTAssertFalse(script.contains("do script"))
        XCTAssertFalse(script.contains("activate"))
        XCTAssertEqual(TerminalLoginWindow.titleMarker, "UsageDock Login · ")
    }

    func testCloseCommandPassesTitleAsArgument() {
        let title = "UsageDock Login · Kimi · new · q1w2e3"
        XCTAssertEqual(
            TerminalLoginWindow.closeCommand(title: title),
            ["/usr/bin/osascript", "-e", TerminalLoginWindow.closeAppleScript, title]
        )
    }

    // MARK: Running the wrapper with bash (stub closer, short delays)

    func testSuccessPrintsMessageClosesQuicklyAndRemovesItself() throws {
        let result = try runWrapper(command: "true")
        XCTAssertEqual(result.closerArguments, [Self.stubTitle])
        XCTAssertTrue(result.output.contains("Signed in. Closing this window."))
        XCTAssertLessThan(result.elapsed, 1)
        XCTAssertFalse(result.scriptStillExists)
    }

    func testCancelClosesImmediatelyWithoutError() throws {
        let result = try runWrapper(command: "exit 130")
        XCTAssertEqual(result.closerArguments, [Self.stubTitle])
        XCTAssertFalse(result.output.contains("failed"))
        XCTAssertLessThan(result.elapsed, 1)
    }

    func testFailureShowsErrorAndWaitsBeforeClosing() throws {
        let result = try runWrapper(command: "false")
        XCTAssertEqual(result.closerArguments, [Self.stubTitle])
        XCTAssertTrue(result.output.contains("Sign-in failed (exit 1). This window closes in 1 seconds."))
        XCTAssertGreaterThanOrEqual(result.elapsed, 1)
    }

    func testMissingCLIShowsNotFound() throws {
        let result = try runWrapper(command: "printf 'X CLI not found.\\n'; exit 127")
        XCTAssertTrue(result.output.contains("X CLI not found."))
        XCTAssertTrue(result.output.contains("Sign-in command not found."))
        XCTAssertEqual(result.closerArguments, [Self.stubTitle])
        XCTAssertGreaterThanOrEqual(result.elapsed, 1)
    }

    func testTimeoutStopsTheCommandAndReportsIt() throws {
        let result = try runWrapper(command: "/bin/sleep 20; echo finished-anyway", loginTimeout: 1)
        XCTAssertTrue(result.output.contains("Sign-in timed out after 1 seconds."))
        XCTAssertFalse(result.output.contains("finished-anyway"))
        XCTAssertFalse(result.output.contains("Alarm clock"))
        XCTAssertEqual(result.closerArguments, [Self.stubTitle])
        XCTAssertLessThan(result.elapsed, 10)
    }

    func testEnvironmentAssignmentsAndQuotesReachTheCommandIntact() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("seen")
        let home = root.appendingPathComponent("home 'quoted' $(x)").path
        let command = "HOME=\(TerminalLoginWindow.shellQuote(home)) /bin/sh -c 'printf %s \"$HOME\"' > "
            + TerminalLoginWindow.shellQuote(output.path)
        let result = try runWrapper(command: command)
        XCTAssertEqual(result.closerArguments, [Self.stubTitle])
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), home)
    }

    // MARK: Helpers

    private static let stubTitle = "UsageDock Login · Claude · default · ab12cd"

    private struct WrapperRun {
        var output: String
        var elapsed: TimeInterval
        var closerArguments: [String]?
        var scriptStillExists: Bool
    }

    private func runWrapper(command: String, loginTimeout: Int = 900) throws -> WrapperRun {
        let root = try temporaryDirectory(name: "wrap 'q' \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("closer-args")
        let stub = root.appendingPathComponent("closer.sh")
        let quotedMarker = TerminalLoginWindow.shellQuote(marker.path)
        try "#!/bin/bash\nprintf '%s\\n' \"$@\" > \(quotedMarker).tmp && /bin/mv \(quotedMarker).tmp \(quotedMarker)\n"
            .write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)

        let scriptURL = root.appendingPathComponent("login-test.sh")
        let timing = TerminalLoginWindow.Timing(
            loginTimeoutSeconds: loginTimeout, successCloseDelaySeconds: 0,
            failureCloseDelaySeconds: 1, closeAfterExitSeconds: 0
        )
        try TerminalLoginWindow.wrapperScript(
            command: command, scriptPath: scriptURL.path, timing: timing,
            closeCommand: [stub.path, Self.stubTitle]
        ).write(to: scriptURL, atomically: true, encoding: .utf8)

        // Own process group: the timeout branch signals its group, never the test host.
        let start = Date()
        let result = try runProcess("/usr/bin/perl", ["-e", "setpgrp(0, 0); exec @ARGV", "/bin/bash", scriptURL.path])
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result.status, 0)

        var closerArguments: [String]?
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let text = try? String(contentsOf: marker, encoding: .utf8) {
                closerArguments = text.split(separator: "\n").map(String.init)
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return WrapperRun(
            output: result.output, elapsed: elapsed, closerArguments: closerArguments,
            scriptStillExists: FileManager.default.fileExists(atPath: scriptURL.path)
        )
    }

    private func runProcess(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func temporaryDirectory(name: String = UUID().uuidString) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
