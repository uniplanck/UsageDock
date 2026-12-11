import AppKit
import CoreServices
import Foundation

/// Identifies one sign-in target so UsageDock keeps at most one Terminal
/// login window for it.
struct TerminalLoginKey: Equatable {
    let provider: ProviderID
    /// Human-readable profile part: "default", "new", or the first 8
    /// characters of the account UUID.
    let profile: String

    static func defaultProfile(_ provider: ProviderID) -> TerminalLoginKey {
        TerminalLoginKey(provider: provider, profile: "default")
    }

    /// New-profile logins mint a fresh UUID on every press, so they share one key.
    static func newProfile(_ provider: ProviderID) -> TerminalLoginKey {
        TerminalLoginKey(provider: provider, profile: "new")
    }

    static func account(_ provider: ProviderID, id: UUID) -> TerminalLoginKey {
        TerminalLoginKey(provider: provider, profile: String(id.uuidString.prefix(8)).lowercased())
    }

    var identifier: String { "\(provider.displayName.lowercased()):\(profile)" }
}

/// Opens CLI sign-ins in Terminal, reuses a running window for the same key,
/// and lets the window close itself when the sign-in finishes.
///
/// Windows are tracked only through the tab's `custom title`, so no state is
/// stored and the matching still works after UsageDock restarts. Windows opened
/// by older UsageDock versions have no title marker and are never touched.
/// Terminal preferences and profiles are never modified.
enum TerminalLoginWindow {
    enum Outcome: Equatable {
        case opened
        /// A sign-in for the same key was still running; that window was brought to the front.
        case reused
    }

    struct Timing: Equatable {
        /// The CLI is stopped after this many seconds so abandoned windows go away.
        var loginTimeoutSeconds = 900
        var successCloseDelaySeconds = 1
        /// Long enough to read the error before the window closes.
        var failureCloseDelaySeconds = 10
        /// Lets the shell return to its prompt before Terminal closes the window.
        var closeAfterExitSeconds = 0.5

        static let standard = Timing()
    }

    enum LaunchError: Error {
        case wrapperUnavailable
        case terminalFailed
    }

    static let titleMarker = "UsageDock Login · "
    static let terminalBundleIdentifier = "com.apple.Terminal"
    private static let separator = " · "

    // MARK: - Titles

    /// Everything before the per-launch token; used to find windows for the same key.
    static func titlePrefix(for key: TerminalLoginKey) -> String {
        titleMarker + key.provider.displayName + separator + key.profile + separator
    }

    static func title(for key: TerminalLoginKey, token: String) -> String {
        titlePrefix(for: key) + token
    }

    static func makeToken() -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<6).map { _ in characters.randomElement()! })
    }

    // MARK: - Wrapper script

    /// Bash 3.2 script typed into Terminal as `/bin/bash '<path>'`. It holds only
    /// its own path, the login command and the window title — no credentials.
    static func wrapperScript(
        command: String,
        scriptPath: String,
        timing: Timing = .standard,
        closeCommand: [String]
    ) -> String {
        let failureDelay = timing.failureCloseDelaySeconds
        let closesLater = "This window closes in \(failureDelay) seconds."
        let timeoutText = timing.loginTimeoutSeconds % 60 == 0
            ? "\(timing.loginTimeoutSeconds / 60) minutes"
            : "\(timing.loginTimeoutSeconds) seconds"
        let notFoundMessage = shellQuote("Sign-in command not found. " + closesLater)
        let timedOutMessage = shellQuote("Sign-in timed out after " + timeoutText + ". " + closesLater)
        let closer = closeCommand.map { shellQuote($0) }.joined(separator: " ")
        let closeDelay = String(timing.closeAfterExitSeconds)
        return """
        #!/bin/bash
        # UsageDock Terminal sign-in wrapper. Holds no credentials.
        # Remove this file now; bash keeps reading it from the open descriptor.
        /bin/rm -f -- \(shellQuote(scriptPath))
        # Ctrl-C stops the CLI (children get the default handler); this script continues to clean up.
        trap ':' INT
        login_command=\(shellQuote(command))
        # macOS has no timeout(1). perl keeps the tty for the CLI and exits via SIGALRM (status 142).
        # The CLI keeps the real stderr (fd 3); bash's own "Alarm clock" notice goes to /dev/null.
        exec 3>&2
        if [ -x /usr/bin/perl ]; then
          { /usr/bin/perl -e 'alarm shift; exec "/bin/sh", "-c", $ARGV[0]; exit 126' \(timing.loginTimeoutSeconds) "$login_command" 2>&3 3>&-; } 2>/dev/null
        else
          /bin/sh -c "$login_command" 3>&-
        fi
        rc=$?
        exec 3>&-
        close_delay=\(failureDelay)
        case "$rc" in
          0)
            printf '\\n%s\\n' 'Signed in. Closing this window.'
            close_delay=\(timing.successCloseDelaySeconds) ;;
          130)
            close_delay=0 ;;
          127)
            printf '\\n%s\\n' \(notFoundMessage) ;;
          142)
            # Stop the CLI left behind by the timed-out sh; this script ignores the signal.
            trap ':' TERM
            kill -TERM 0 2>/dev/null
            printf '\\n%s\\n' \(timedOutMessage) ;;
          *)
            printf '\\n%s\\n' "Sign-in failed (exit $rc). "\(shellQuote(closesLater)) ;;
        esac
        if [ "$close_delay" -gt 0 ]; then sleep "$close_delay"; fi
        # Close after this script exits so Terminal never asks about a running process.
        # The closer leaves the tty session and ignores SIGHUP.
        ( trap '' HUP
          if [ -x /usr/bin/perl ]; then
            exec /usr/bin/perl -e 'eval { require POSIX; POSIX::setsid(); }; select(undef, undef, undef, shift); exec { $ARGV[0] } @ARGV; exit 127' \(closeDelay) \(closer)
          fi
          sleep \(closeDelay)
          exec \(closer)
        ) </dev/null >/dev/null 2>&1 &
        exit 0

        """
    }

    static func closeCommand(title: String) -> [String] {
        ["/usr/bin/osascript", "-e", closeAppleScript, title]
    }

    // MARK: - AppleScript (all values arrive through argv, never by string concatenation)

    /// argv: key prefix, full title, shell command. Prints "opened" or "reused".
    static let openAppleScript = """
    on run argv
    	set keyPrefix to item 1 of argv
    	set fullTitle to item 2 of argv
    	set shellCommand to item 3 of argv
    	tell application "Terminal"
    		set keptWindow to missing value
    		set keptTab to missing value
    		set finishedWindows to {}
    		try
    			set allWindows to every window
    		on error
    			set allWindows to {}
    		end try
    		repeat with w in allWindows
    			try
    				set tabList to every tab of w
    				set tabCount to count of tabList
    				repeat with t in tabList
    					try
    						if (custom title of t) starts with keyPrefix then
    							if busy of t then
    								if keptTab is missing value then
    									set keptWindow to contents of w
    									set keptTab to contents of t
    								end if
    							else if tabCount is 1 then
    								set end of finishedWindows to contents of w
    							end if
    						end if
    					end try
    				end repeat
    			end try
    		end repeat
    		repeat with w in finishedWindows
    			try
    				close w
    			end try
    		end repeat
    		if keptTab is not missing value then
    			try
    				set index of keptWindow to 1
    				set selected of keptTab to true
    			end try
    			activate
    			return "reused"
    		end if
    		set newTab to do script shellCommand
    		set custom title of newTab to fullTitle
    		activate
    		return "opened"
    	end tell
    end run
    """

    /// argv: full title with token. Run by the wrapper after it exits; never launches Terminal.
    /// Exact match so a late close cannot hit the next window for the same key.
    static let closeAppleScript = """
    on run argv
    	set fullTitle to item 1 of argv
    	if application "Terminal" is not running then return
    	repeat 6 times
    		set found to false
    		tell application "Terminal"
    			try
    				repeat with w in (every window)
    					try
    						if (count of tabs of w) is 1 then
    							set t to tab 1 of w
    							if (custom title of t) is fullTitle then
    								set found to true
    								if not (busy of t) then
    									close w
    									return
    								end if
    							end if
    						end if
    					end try
    				end repeat
    			end try
    		end tell
    		if not found then return
    		delay 0.5
    	end repeat
    end run
    """

    /// argv: title marker. Closes finished UsageDock login windows; busy ones are left alone.
    static let cleanupAppleScript = """
    on run argv
    	set markerPrefix to item 1 of argv
    	if application "Terminal" is not running then return
    	tell application "Terminal"
    		set finishedWindows to {}
    		try
    			repeat with w in (every window)
    				try
    					if (count of tabs of w) is 1 then
    						set t to tab 1 of w
    						if (custom title of t) starts with markerPrefix then
    							if not (busy of t) then set end of finishedWindows to contents of w
    						end if
    					end if
    				end try
    			end repeat
    		end try
    		repeat with w in finishedWindows
    			try
    				close w
    			end try
    		end repeat
    	end tell
    end run
    """

    // MARK: - Launching

    @discardableResult
    static func open(key: TerminalLoginKey, command: String, timing: Timing = .standard) throws -> Outcome {
        let windowTitle = title(for: key, token: makeToken())
        let directory = try wrapperDirectory()
        let scriptURL = directory.appendingPathComponent("login-\(UUID().uuidString).sh")
        let script = wrapperScript(
            command: command, scriptPath: scriptURL.path, timing: timing,
            closeCommand: closeCommand(title: windowTitle)
        )
        guard FileManager.default.createFile(
            atPath: scriptURL.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]
        ) else { throw LaunchError.wrapperUnavailable }

        let output: String
        do {
            output = try runAppleScript(openAppleScript, arguments: [
                titlePrefix(for: key), windowTitle, "/bin/bash " + shellQuote(scriptURL.path)
            ])
        } catch {
            try? FileManager.default.removeItem(at: scriptURL)
            throw error
        }
        if output == "reused" {
            try? FileManager.default.removeItem(at: scriptURL)
            return .reused
        }
        return .opened
    }

    /// Run once at app launch. Does nothing unless Terminal is already running
    /// and UsageDock already has Automation permission, so it never launches
    /// Terminal or shows a permission prompt.
    static func cleanUpFinishedWindowsInBackground() {
        DispatchQueue.global(qos: .utility).async {
            removeStaleWrappers()
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: terminalBundleIdentifier).isEmpty,
                  automationAlreadyAllowed() else { return }
            _ = try? runAppleScript(cleanupAppleScript, arguments: [titleMarker])
        }
    }

    static func wrapperDirectory() throws -> URL {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            throw LaunchError.wrapperUnavailable
        }
        let directory = caches
            .appendingPathComponent("UsageDock", isDirectory: true)
            .appendingPathComponent("login-wrappers", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            throw LaunchError.wrapperUnavailable
        }
        return directory
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Wrappers delete themselves when they start; anything older was never run.
    private static func removeStaleWrappers() {
        guard let directory = try? wrapperDirectory(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
              ) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for file in files where file.lastPathComponent.hasPrefix("login-") && file.pathExtension == "sh" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff { try? FileManager.default.removeItem(at: file) }
        }
    }

    private static func automationAlreadyAllowed() -> Bool {
        let target = NSAppleEventDescriptor(bundleIdentifier: terminalBundleIdentifier)
        guard let address = target.aeDesc else { return false }
        let status = AEDeterminePermissionToAutomateTarget(
            address, AEEventClass(typeWildCard), AEEventID(typeWildCard), false
        )
        return status == 0
    }

    private static func runAppleScript(_ source: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw LaunchError.terminalFailed
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw LaunchError.terminalFailed }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
