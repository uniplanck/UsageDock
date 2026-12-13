import Foundation
import Security
import SwiftUI
import WebKit
import XCTest
@testable import UsageDock

final class UsageDockDistributionPolicyTests: XCTestCase {
    func testLoginSourceAllowlistAcceptsOnlyAuthenticatedSources() {
        XCTAssertTrue(UsageDockDistributionPolicy.isPublicLoginSource(.currentSession))
        XCTAssertTrue(UsageDockDistributionPolicy.isPublicLoginSource(.profile))
        XCTAssertFalse(UsageDockDistributionPolicy.isPublicLoginSource(.legacyUnsupported))
        XCTAssertFalse(UsageDockDistributionPolicy.isPublicLoginSource(nil))
    }

    @MainActor
    func testFreshStoreStartsWithoutAccounts() {
        let suiteName = "UsageDockTests.LoginOnly.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(UsageStore(defaults: defaults).accounts.isEmpty)
    }
}

@MainActor
final class UsageStoreRefreshPolicyTests: XCTestCase {
    @MainActor
    private final class Harness {
        let suite = "UsageDockTests.RefreshPolicy.\(UUID().uuidString)"
        let defaults: UserDefaults
        var date = Date(timeIntervalSince1970: 1_000_000)
        var calls: [UUID: Int] = [:]
        var error: Error?
        lazy var store = UsageStore(defaults: defaults, now: { [unowned self] in date }, usageFetcher: { [unowned self] account in
            calls[account.id, default: 0] += 1
            if let error { throw error }
            return account
        })

        init(providers: [ProviderID] = [.claude]) {
            defaults = UserDefaults(suiteName: suite)!
            store.accounts = providers.map { provider in
                UsageAccount(provider: provider, name: provider.displayName, source: .profile, buckets: [
                    UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly, percentUsed: 0.4,
                                resetsAt: date.addingTimeInterval(86_400), isEnabled: false)
                ])
            }
        }

        deinit { defaults.removePersistentDomain(forName: suite) }

        var account: UsageAccount { store.accounts[0] }
        var count: Int { calls[account.id, default: 0] }
        var state: AccountRefreshState { store.accountRefreshState(for: account.id) }
        var target: RailDisplayTarget { .account(id: account.id, provider: account.provider) }
        func advance(_ seconds: TimeInterval) { date.addTimeInterval(seconds) }
        func refresh(manual: Bool = false) async { await store.refreshProvider(account.provider, manual: manual) }
        func limit(retryAfter: TimeInterval? = nil) { error = UsageAdapterError.rateLimited(provider: .claude, retryAfter: retryAfter) }
    }

    func testClaudeAutomaticFetchesAreFiveMinutesApartAndSkippedPollKeepsTimestamp() async {
        let h = Harness()
        let start = h.date
        await h.refresh()
        for _ in 1...4 {
            h.advance(60)
            await h.refresh()
            XCTAssertEqual(h.count, 1)
            XCTAssertEqual(h.state, .live(start))
            XCTAssertEqual(h.store.refreshState(for: .claude), .live(start, accountCount: 1))
        }
        h.advance(59.999)
        await h.refresh()
        XCTAssertEqual(h.count, 1)
        h.advance(0.001)
        await h.refresh()
        XCTAssertEqual(h.count, 2)
        XCTAssertEqual(h.state, .live(h.date))
    }

    func testManualClaudeRefreshRequiresMoreThanSixtySecondsAndResetsAutomaticInterval() async {
        let h = Harness()
        await h.refresh()
        await h.refresh(manual: true)
        h.advance(60)
        await h.refresh(manual: true)
        XCTAssertEqual(h.count, 1)
        h.advance(0.001)
        await h.refresh(manual: true)
        XCTAssertEqual(h.count, 2)
        h.advance(299.999)
        await h.refresh()
        XCTAssertEqual(h.count, 2)
        h.advance(0.001)
        await h.refresh()
        XCTAssertEqual(h.count, 3)
    }

    func testOtherProvidersKeepSixtySecondInterval() async {
        let h = Harness(providers: [.codex, .kimi, .grok])
        for provider in [.codex, .kimi, .grok] as [ProviderID] {
            await h.store.refreshProvider(provider)
        }
        h.advance(59)
        for account in h.store.accounts {
            await h.store.refreshProvider(account.provider)
            XCTAssertEqual(h.calls[account.id], 1)
        }
        h.advance(1)
        for account in h.store.accounts {
            await h.store.refreshProvider(account.provider)
            XCTAssertEqual(h.calls[account.id], 2)
        }
    }

    func testAntigravityAutomaticFetchesAreFiveMinutesApartButManualRefreshFetches() async {
        let h = Harness(providers: [.antigravity])
        await h.refresh()
        XCTAssertEqual(h.count, 1)
        h.advance(60)
        await h.refresh()
        XCTAssertEqual(h.count, 1)
        await h.refresh(manual: true)
        XCTAssertEqual(h.count, 2)
        h.advance(60)
        await h.refresh()
        XCTAssertEqual(h.count, 2)
        h.advance(239.999)
        await h.refresh()
        XCTAssertEqual(h.count, 2)
        h.advance(0.001)
        await h.refresh()
        XCTAssertEqual(h.count, 3)
    }

    func testIntervalsAndBackoffArePerAccount() async {
        let h = Harness()
        await h.refresh()
        let firstID = h.account.id
        h.advance(100)
        var second = h.account
        second.id = UUID()
        h.store.accounts.append(second)
        h.limit()
        await h.refresh()
        XCTAssertEqual(h.calls[firstID], 1)
        XCTAssertEqual(h.calls[second.id], 1)
        h.advance(200)
        h.error = nil
        await h.refresh()
        XCTAssertEqual(h.calls[firstID], 2)
        XCTAssertEqual(h.calls[second.id], 1)
    }

    func test429BackoffDoublesAndCapsAtThirtyMinutesAndManualCannotBypass() async {
        let h = Harness()
        h.limit()
        for (index, delay) in [300.0, 600, 1200, 1800, 1800].enumerated() {
            let attempt = h.date
            await h.refresh()
            XCTAssertEqual(h.count, index + 1)
            XCTAssertEqual(h.store.accountRefreshStates[h.account.id], .rateLimited(lastSuccess: nil, retryAt: attempt.addingTimeInterval(delay)))
            h.advance(delay - 0.001)
            await h.refresh()
            await h.refresh(manual: true)
            XCTAssertEqual(h.count, index + 1)
            h.advance(0.001)
        }
        await h.refresh()
        XCTAssertEqual(h.count, 6)
    }

    func testSuccessResetsExponentialBackoff() async {
        let h = Harness()
        h.limit()
        await h.refresh()
        h.advance(300)
        await h.refresh()
        h.advance(600)
        h.error = nil
        await h.refresh()
        XCTAssertEqual(h.state, .live(h.date))
        h.advance(300)
        let lastSuccess = h.date.addingTimeInterval(-300)
        h.limit()
        await h.refresh()
        XCTAssertEqual(h.state, .rateLimited(lastSuccess: lastSuccess, retryAt: h.date.addingTimeInterval(300)))
        XCTAssertEqual(h.count, 4)
    }

    func testRetryAfterOverridesFallbackWithoutThirtyMinuteCap() async {
        let h = Harness()
        h.limit(retryAfter: 3600)
        await h.refresh()
        XCTAssertEqual(h.state, .rateLimited(lastSuccess: nil, retryAt: h.date.addingTimeInterval(3600)))
        h.advance(3599)
        await h.refresh(manual: true)
        XCTAssertEqual(h.count, 1)
        h.advance(1)
        h.error = nil
        await h.refresh(manual: true)
        XCTAssertEqual(h.count, 2)
        XCTAssertEqual(h.state, .live(h.date))
    }

    func testShortRetryAfterIsUsedInsteadOfFiveMinuteFallback() async {
        let h = Harness()
        h.limit(retryAfter: 90)
        await h.refresh()
        h.advance(89)
        await h.refresh()
        XCTAssertEqual(h.count, 1)
        h.advance(1)
        await h.refresh()
        XCTAssertEqual(h.count, 2)
    }

    func test429KeepsBucketsPersistenceAndAllFailureBadgesClear() async throws {
        let h = Harness()
        h.store.appLanguage = .japanese
        await h.refresh()
        let lastSuccess = h.date
        let accounts = h.store.accounts
        let saved = try XCTUnwrap(h.defaults.data(forKey: "UsageDock.accounts.v3"))
        h.store.menuBarUsageEnabled = true
        h.store.setMenuBarAccountSelected(h.account.id, enabled: true)
        h.advance(300)
        h.limit()
        await h.refresh()
        XCTAssertEqual(h.state, .rateLimited(lastSuccess: lastSuccess, retryAt: h.date.addingTimeInterval(300)))
        XCTAssertEqual(h.store.accounts, accounts)
        XCTAssertEqual(h.defaults.data(forKey: "UsageDock.accounts.v3"), saved)
        XCTAssertFalse(h.state.isStale)
        XCTAssertNil(h.state.failureLabel)
        XCTAssertNil(h.store.refreshFailureLabel(for: h.target))
        XCTAssertNil(h.store.refreshFailureLabel(for: .provider(.claude)))
        XCTAssertEqual(h.store.displayAuthenticationState(for: h.account), .valid)
        XCTAssertEqual(h.store.accountStatusText(for: h.account), "レート制限中・前回値を表示")
        XCTAssertEqual(h.store.refreshState(for: .claude), .live(lastSuccess, accountCount: 1))
        let menuItem = try XCTUnwrap(h.store.menuBarUsageItems(now: h.date).first)
        XCTAssertFalse(menuItem.isStale)
        XCTAssertNil(menuItem.failureLabel)
        XCTAssertEqual(menuItem.authenticationState, .valid)
    }

    func testFirst429WithoutSuccessfulFetchHasNoFailureBadge() async {
        let h = Harness()
        h.limit()
        await h.refresh()
        XCTAssertFalse(h.state.isStale)
        XCTAssertNil(h.store.refreshFailureLabel(for: h.target))
        XCTAssertEqual(h.store.displayAuthenticationState(for: h.account), .valid)
        if case .failed = h.store.refreshState(for: .claude) { XCTFail("429 must not fail the provider") }
    }

    func test429OnlyBadgesOnceDataIsOlderThanThirtyMinutesEvenWhileBackedOff() async {
        let h = Harness()
        await h.refresh()
        h.advance(300)
        h.limit(retryAfter: 3600)
        await h.refresh()
        h.advance(1500)
        XCTAssertFalse(h.state.isStale)
        h.advance(0.001)
        await h.refresh(manual: true)
        XCTAssertEqual(h.count, 2)
        XCTAssertTrue(h.state.isStale)
        XCTAssertEqual(h.state.failureLabel, "Refresh failed")
        h.store.appLanguage = .english
        XCTAssertEqual(h.store.refreshFailureLabel(for: h.target), "Refresh failed")
        if case .failed = h.store.refreshState(for: .claude) {} else { XCTFail("Stale failing data should fail the provider") }
    }

    func testFirstTimeoutKeepsDataAndSecondConsecutiveNetworkFailureBadges() async {
        let h = Harness()
        await h.refresh()
        let accounts = h.store.accounts
        h.advance(300)
        h.error = URLError(.timedOut)
        await h.refresh()
        XCTAssertFalse(h.state.isStale)
        XCTAssertNil(h.store.refreshFailureLabel(for: h.target))
        await h.refresh(manual: true)
        XCTAssertEqual(h.count, 2)
        h.advance(60)
        h.error = URLError(.networkConnectionLost)
        await h.refresh()
        XCTAssertTrue(h.state.isStale)
        XCTAssertEqual(h.state.failureLabel, "Refresh failed")
        XCTAssertEqual(h.store.accounts, accounts)
    }

    func testSingleFailureBadgesIfLastSuccessIsOlderThanThirtyMinutes() async {
        let h = Harness()
        await h.refresh()
        h.advance(1800.001)
        h.error = URLError(.timedOut)
        await h.refresh()
        XCTAssertTrue(h.state.isStale)
        XCTAssertEqual(h.state.failureLabel, "Refresh failed")
    }

    func testOldSuccessfulDataAloneDoesNotBadgeWithoutFailure() async {
        let h = Harness()
        await h.refresh()
        h.advance(3600)
        XCTAssertFalse(h.state.isStale)
        XCTAssertNil(h.store.refreshFailureLabel(for: h.target))
    }

    func testSuccessResetsConsecutiveTransientFailureCountAndClearsBadge() async {
        let h = Harness()
        await h.refresh()
        h.advance(300)
        h.error = URLError(.timedOut)
        await h.refresh()
        h.advance(60)
        await h.refresh()
        XCTAssertTrue(h.state.isStale)
        h.advance(60)
        h.error = nil
        await h.refresh()
        XCTAssertFalse(h.state.isStale)
        h.advance(300)
        h.error = URLError(.cannotConnectToHost)
        await h.refresh()
        XCTAssertFalse(h.state.isStale)
    }

    func test429DoesNotCountTowardConsecutiveTransientFailures() async {
        let h = Harness()
        h.error = URLError(.timedOut)
        await h.refresh()
        h.advance(60)
        h.limit()
        await h.refresh()
        h.advance(300)
        h.error = URLError(.timedOut)
        await h.refresh()
        XCTAssertFalse(h.state.isStale)
    }

    func testAuthenticationErrorsBadgeImmediatelyAndKeepBuckets() async {
        for error in [UsageAdapterError.authenticationExpired("expired"), .credentialsUnavailable("missing")] {
            let h = Harness()
            let accounts = h.store.accounts
            h.error = error
            await h.refresh()
            XCTAssertTrue(h.state.isStale)
            XCTAssertEqual(h.state.failureLabel, "Refresh failed – sign in again")
            XCTAssertEqual(h.store.displayAuthenticationState(for: h.account), .required)
            XCTAssertEqual(h.store.accounts, accounts)
        }
    }
}

final class HTTPUsageResponseValidatorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func response(_ status: Int, retryAfter: String? = nil) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!, statusCode: status,
                        httpVersion: nil, headerFields: retryAfter.map { ["Retry-After": $0] })!
    }

    private func rateLimit(_ header: String? = nil) throws -> TimeInterval? {
        do {
            try HTTPUsageResponseValidator.validate(response: response(429, retryAfter: header),
                data: Data(#"{"type":"rate_limit_error"}"#.utf8), provider: .claude, now: now)
            XCTFail("429 must throw a rate-limited error")
        } catch UsageAdapterError.rateLimited(let provider, let retryAfter) {
            XCTAssertEqual(provider, .claude)
            return retryAfter
        }
        return nil
    }

    func test429WithoutHeaderUsesDedicatedErrorWithNoRetryAfter() throws {
        XCTAssertNil(try rateLimit())
    }

    func testNumericRetryAfter() throws {
        XCTAssertEqual(try rateLimit(" 900 "), 900)
        XCTAssertEqual(try rateLimit("0"), 0)
    }

    func testHTTPDateRetryAfterUsesInjectedClock() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        XCTAssertEqual(try rateLimit(formatter.string(from: now.addingTimeInterval(900))), 900)
        XCTAssertEqual(try rateLimit(formatter.string(from: now.addingTimeInterval(-60))), 0)
    }

    func testInvalidRetryAfterFallsBackToExponentialPolicy() throws {
        for header in ["invalid", "", "-1", "NaN", "inf"] {
            XCTAssertNil(try rateLimit(header))
        }
    }

    func testAuthenticationStatusCodesStillRequireSignIn() {
        for status in [401, 403] {
            XCTAssertThrowsError(try HTTPUsageResponseValidator.validate(response: response(status), data: Data(), provider: .claude)) { error in
                XCTAssertEqual(AccountRefreshState.failure(error).failureLabel, "Refresh failed – sign in again")
            }
        }
    }

    func testSuccessfulAndOtherHTTPResponsesKeepExistingBehavior() throws {
        try HTTPUsageResponseValidator.validate(response: response(200), data: Data(), provider: .claude)
        XCTAssertThrowsError(try HTTPUsageResponseValidator.validate(response: response(503), data: Data(), provider: .claude)) { error in
            guard case UsageAdapterError.httpFailure(let provider, let status, _) = error else { return XCTFail("Expected HTTP failure") }
            XCTAssertEqual(provider, .claude)
            XCTAssertEqual(status, 503)
        }
    }
}

final class ClaudeCredentialStoreTests: XCTestCase {
    func testSourceReadMayReenterTheCacheWithoutDeadlock() async {
        let completed = expectation(description: "Reentrant source read returns")
        DispatchQueue.global().async {
            let cache = ClaudeCredentialCache(readOwned: { _ in nil })
            let record = cache.record(sourceID: "keychain:fixture") {
                XCTAssertNil(cache.cachedRecord(sourceID: "keychain:fixture"))
                XCTAssertNil(cache.record(sourceID: "keychain:fixture", reload: true) {
                    XCTFail("A recursive read must share the in-flight read")
                    return nil
                })
                return Data("fixture".utf8)
            }
            XCTAssertEqual(record?.data, Data("fixture".utf8))
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
    }

    @MainActor
    func testConcurrentReadsCoalesceAndMainThreadNeverWaitsForAnInFlightRead() async {
        let started = expectation(description: "Source read started")
        let completed = expectation(description: "Concurrent readers completed")
        completed.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        let cache = ClaudeCredentialCache(readOwned: { _ in nil })
        DispatchQueue.global().async {
            let record = cache.record(sourceID: "keychain:fixture") {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
                return Data("fixture".utf8)
            }
            XCTAssertEqual(record?.data, Data("fixture".utf8))
            completed.fulfill()
        }
        await fulfillment(of: [started], timeout: 2)
        DispatchQueue.global().async {
            let record = cache.record(sourceID: "keychain:fixture") {
                XCTFail("Concurrent callers must coalesce source reads")
                return nil
            }
            XCTAssertEqual(record?.data, Data("fixture".utf8))
            completed.fulfill()
        }
        XCTAssertNil(cache.record(sourceID: "keychain:fixture") {
            XCTFail("The main thread must not enter a concurrent source read")
            return nil
        })
        release.signal()
        await fulfillment(of: [completed], timeout: 3)
    }

    func testCredentialFileIsPreferredWithoutReadingProviderKeychain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(".credentials.json")
        let data = Data(#"{"claudeAiOauth":{"accessToken":"file-fixture"}}"#.utf8)
        try data.write(to: file)
        let records = await Task.detached {
            let cache = ClaudeCredentialCache(readOwned: { _ in nil })
            return ClaudeCredentialStore.credentialRecords(fileURL: file, cache: cache, service: "fixture") { _ in
                XCTFail("A present provider file must take precedence"); return .unavailable
            }
        }.value
        XCTAssertEqual(records.map(\.data), [data])
        XCTAssertEqual(records.first?.target.account, "file:\(file.standardizedFileURL.path)")
    }

    func testMissingCredentialFileUsesCLIAndCachesOnlyInMemory() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(#"{"claudeAiOauth":{"accessToken":"synthetic","expiresAt":4000000000000,"refreshToken":"synthetic-refresh"}}"#.utf8)
        let records = await Task.detached {
            let cache = ClaudeCredentialCache(readOwned: { _ in nil }, writeOwned: { _, _ in
                XCTFail("Keychain output must not be persisted")
            })
            return ClaudeCredentialStore.credentialRecords(fileURL: file, cache: cache, service: "fixture") { service in
                ClaudeKeychainProbe.check(service: service) { executable, arguments, timeout in
                    XCTAssertEqual(executable.path, "/usr/bin/security")
                    XCTAssertEqual(arguments, ["find-generic-password", "-s", "fixture", "-w"])
                    XCTAssertEqual(timeout, 5)
                    return .exited(status: 0, data: data)
                }
            }
        }.value
        XCTAssertEqual(records.map(\.data), [data])
        XCTAssertEqual(records.first?.target.account, "keychain:fixture")
    }

    func testMalformedKeychainOutputIsUnavailable() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let records = await Task.detached {
            ClaudeCredentialStore.credentialRecords(fileURL: file, cache: ClaudeCredentialCache(readOwned: { _ in nil }),
                                                     service: "fixture", readKeychain: { _ in .success(Data("not-json".utf8)) })
        }.value
        XCTAssertTrue(records.isEmpty)
    }

    func testBackgroundCLIJSONResolvesAnAccessToken() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(#"{"claudeAiOauth":{"accessToken":"synthetic-access","expiresAt":4000000000000,"refreshToken":"synthetic-refresh"}}"#.utf8)
        let cache = ClaudeCredentialCache(readOwned: { _ in nil })
        let resolver = ClaudeCredentialResolver(records: { _, reload in
            ClaudeCredentialStore.credentialRecords(fileURL: file, cache: cache, reload: reload, service: "fixture") { service in
                ClaudeKeychainProbe.check(service: service) { _, _, _ in .exited(status: 0, data: data) }
            }
        })
        let token = try await resolver.accessToken(credentialPath: file.path)
        XCTAssertEqual(token, "synthetic-access")
    }

    func testMalformedCredentialFileDoesNotReadProviderKeychain() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("malformed fixture".utf8).write(to: file)
        let records = await Task.detached {
            let cache = ClaudeCredentialCache(readOwned: { _ in nil })
            return ClaudeCredentialStore.credentialRecords(fileURL: file, cache: cache, service: "fixture") { _ in
                XCTFail("A malformed provider file is still authoritative"); return .unavailable
            }
        }.value
        XCTAssertTrue(records.isEmpty)
    }

    @MainActor
    func testMainThreadCredentialChecksOnlyObserveCacheAndFileExistence() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let cache = ClaudeCredentialCache(readOwned: { _ in
            XCTFail("UI checks must not read UsageDock's Keychain")
            return nil
        })
        func records() -> [ClaudeCredentialStore.CredentialRecord] {
            ClaudeCredentialStore.credentialRecords(fileURL: file, cache: cache, reload: true, service: "fixture") { _ in
                XCTFail("UI checks must not run the credential subprocess"); return .unavailable
            }
        }
        XCTAssertFalse(ClaudeCredentialStore.hasCurrentSession(fileURL: file, cache: cache))
        XCTAssertTrue(records().isEmpty)
        try Data("file-exists".utf8).write(to: file)
        XCTAssertTrue(ClaudeCredentialStore.hasCurrentSession(fileURL: file, cache: cache))
        XCTAssertTrue(records().isEmpty) // Existence checks do not load file contents either.
        try FileManager.default.removeItem(at: file)

        let seeded = ClaudeCredentialCache(readOwned: { _ in nil })
        _ = seeded.record(sourceID: "keychain:fixture") { Data("cached".utf8) }
        XCTAssertFalse(ClaudeCredentialStore.hasCurrentSession(fileURL: file, cache: seeded))
        XCTAssertTrue(ClaudeCredentialStore.credentialRecords(fileURL: file, cache: seeded).isEmpty)
    }

    @MainActor
    func testSecurityRunnerRefusesToLaunchOnMainThread() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertNil(ProviderKeychainReader.runSecurity(URL(fileURLWithPath: "/usr/bin/touch"), [file.path]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testSecurityRunnerDrainsOutputLargerThanPipeCapacity() async throws {
        let result = await Task.detached {
            ProviderKeychainReader.runSecurity(
                URL(fileURLWithPath: "/usr/bin/head"), ["-c", "262144", "/dev/zero"], timeout: 3
            )
        }.value
        XCTAssertEqual(result?.status, 0)
        XCTAssertEqual(result?.data, Data(repeating: 0, count: 262_144))
    }

    func testSecurityRunnerUsesNullInputAndDiscardsStderr() async {
        let result = await Task.detached {
            ProviderKeychainReader.run(URL(fileURLWithPath: "/bin/sh"),
                ["-c", "if IFS= read -r line; then exit 9; fi; printf fixture; printf discarded >&2"], timeout: 3)
        }.value
        guard case let .exited(status, data) = result else { return XCTFail("Expected process exit") }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(data, Data("fixture".utf8))
    }

    func testHostedTestsCannotLaunchTheRealSecurityBinary() async {
        guard ProcessInfo.processInfo.environment["USAGEDOCK_TESTING"] == "1" else {
            return XCTFail("The test scheme must install the security subprocess guard")
        }
        let result = await Task.detached {
            ProviderKeychainReader.run(URL(fileURLWithPath: "/usr/bin/security"),
                                       ["find-generic-password", "-s", "fixture", "-w"], timeout: 5)
        }.value
        guard case .unavailable = result else { return XCTFail("The test host must block the real binary") }
    }

    func testSecurityRunnerTimesOutAndStopsAnUnresponsiveProcess() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let start = Date()
        let result = await Task.detached {
            ProviderKeychainReader.run(
                URL(fileURLWithPath: "/bin/sh"),
                ["-c", "trap '' TERM; echo $$ > \"$1\"; exec /bin/sleep 30", "fixture", file.path],
                timeout: 0.3
            )
        }.value
        guard case .timedOut = result else { return XCTFail("Expected timeout") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        let pidText = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(Int32(pidText))
        for _ in 0..<100 where kill(pid, 0) == 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(kill(pid, 0), -1, "Timed-out processes must not survive the read")
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    func testProfileKeychainServiceUsesNormalizedConfigDirectoryHashPrefix() {
        XCTAssertEqual(ClaudeCredentialStore.providerKeychainService(
            credentialPath: ClaudeConfiguration.defaultDirectory.appendingPathComponent(".credentials.json").path
        ), "Claude Code-credentials")
        XCTAssertEqual(
            ClaudeCredentialStore.keychainServiceName(
                configDirectory: "/tmp/UsageDock/Profiles/claude/test/.claude"
            ),
            "Claude Code-credentials-fb1ebbbb"
        )
        XCTAssertEqual(ClaudeCredentialStore.providerKeychainService(
            credentialPath: "/tmp/UsageDock/Profiles/claude/test/.claude/.credentials.json"
        ), "Claude Code-credentials-fb1ebbbb")
    }

    func testForcedReloadBypassesCacheAndTracksSourceFingerprint() throws {
        var now = Date(timeIntervalSince1970: 1_000)
        var source = Data("source-one".utf8)
        var reads = 0
        let cache = ClaudeCredentialCache(now: { now }, readOwned: { _ in nil })
        func read(_ reload: Bool = false) -> ClaudeCredentialStore.CredentialRecord? {
            cache.record(sourceID: "keychain:fixture", reload: reload) { reads += 1; return source }
        }
        let first = try XCTUnwrap(read())
        source = Data("source-two".utf8)
        XCTAssertEqual(read()?.data, first.data)
        let second = try XCTUnwrap(read(true))
        XCTAssertEqual(second.data, source)
        XCTAssertNotEqual(second.target.sourceFingerprint, first.target.sourceFingerprint)
        XCTAssertEqual(reads, 2)
        now += 1
        XCTAssertEqual(read()?.data, source)
    }

    func testLegacyRotatedPrivateCacheIsNeverPreferredOverSource() throws {
        let source = Data("source-credential".utf8)
        let seed = ClaudeCredentialCache(readOwned: { _ in nil })
        let fingerprint = try XCTUnwrap(seed.record(sourceID: "keychain:fixture") { source }).target.sourceFingerprint
        let legacyEnvelope = try JSONSerialization.data(withJSONObject: [
            "sourceFingerprint": fingerprint,
            "data": Data("privately-rotated-credential".utf8).base64EncodedString()
        ])
        let cache = ClaudeCredentialCache(readOwned: { _ in legacyEnvelope })
        XCTAssertEqual(cache.record(sourceID: "keychain:fixture") { source }?.data, source)
    }

    func testBlankFileDoesNotFallBackToPossiblyStaleKeychain() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let source = Data(#"{"claudeAiOauth":{"accessToken":"","refreshToken":""}}"#.utf8)
        try source.write(to: file)
        let records = await Task.detached {
            ClaudeCredentialStore.credentialRecords(fileURL: file, cache: ClaudeCredentialCache(readOwned: { _ in nil }))
        }.value
        XCTAssertEqual(records.first?.data, source)
    }

}

final class ClaudeCredentialResolverTests: XCTestCase {
    private func credential(access: String, expiry: Double, refresh: String = "fixture-refresh") throws -> ClaudeCredentialStore.CredentialRecord {
        let data = try JSONSerialization.data(withJSONObject: [
            "claudeAiOauth": ["accessToken": access, "refreshToken": refresh, "expiresAt": expiry]
        ])
        return .init(data: data, target: .init(account: "fixture", sourceFingerprint: UUID().uuidString))
    }

    func testSourceBecomingUnavailableDuringExpiredTokenRecoveryShowsKeychainWarning() async throws {
        let expired = try credential(access: "expired-fixture", expiry: 1)
        var reads = 0
        let resolver = ClaudeCredentialResolver(records: { _, _ in
            reads += 1
            return reads == 1 ? [expired] : []
        }, runCLI: { _ in XCTFail("Unavailable source must not start recovery"); return .unavailable },
        now: { Date(timeIntervalSince1970: 10_000) })
        do {
            _ = try await resolver.accessToken()
            XCTFail("An unavailable fresh source must fail")
        } catch UsageAdapterError.keychainAccessRequired {
        } catch {
            XCTFail("Expected a Keychain warning")
        }
    }

    func testExpiredTokenRereadsThenRunsClaudeCLIAndUsesItsSource() async throws {
        let date = Date(timeIntervalSince1970: 10_000)
        var source = try credential(access: "old", expiry: 9_000)
        var reads: [Bool] = []
        var runs: [String] = []
        let resolver = ClaudeCredentialResolver(records: { _, reload in
            reads.append(reload)
            return [source]
        }, runCLI: { directory in
            runs.append(directory.path)
            source = try! self.credential(access: "new-from-cli", expiry: 20_000)
            return .loggedIn
        }, now: { date })
        let result = try await resolver.accessToken(credentialPath: "/tmp/profile with space/.credentials.json")
        XCTAssertEqual(result, "new-from-cli")
        XCTAssertEqual(reads, [false, true, true])
        XCTAssertEqual(runs, ["/tmp/profile with space"])
    }

    func testUnauthorizedReloadUsesNewProviderTokenWithoutRunningCLI() async throws {
        let record = try credential(access: "new-source", expiry: 20_000)
        let resolver = ClaudeCredentialResolver(records: { _, reload in
            XCTAssertTrue(reload)
            return [record]
        }, runCLI: { _ in XCTFail("New source token needs no CLI"); return .unavailable },
        now: { Date(timeIntervalSince1970: 10_000) })
        let token = try await resolver.accessToken(forceRefresh: true, rejectedAccessToken: "rejected")
        XCTAssertEqual(token, "new-source")
    }

    func testExpiredTokenWithChangedExpiryButSameValueDoesNotBypassCLI() async throws {
        let expired = try credential(access: "same", expiry: 1)
        let revised = try credential(access: "same", expiry: 20_000)
        let refreshed = try credential(access: "new", expiry: 20_000)
        var reads = 0
        var runs = 0
        let resolver = ClaudeCredentialResolver(records: { _, _ in
            reads += 1
            return [reads == 1 ? expired : runs == 0 ? revised : refreshed]
        }, runCLI: { _ in runs += 1; return .loggedIn }, now: { Date(timeIntervalSince1970: 10_000) })
        let token = try await resolver.accessToken()
        XCTAssertEqual(token, "new")
        XCTAssertEqual(runs, 1)
    }

    func testTokenWithMissingExpiryIsNotAssumedValid() async throws {
        let data = Data(#"{"claudeAiOauth":{"accessToken":"unknown-expiry","refreshToken":"fixture"}}"#.utf8)
        let record = ClaudeCredentialStore.CredentialRecord(data: data, target: .init(account: "fixture", sourceFingerprint: "same"))
        var runs = 0
        let resolver = ClaudeCredentialResolver(records: { _, _ in [record] }, runCLI: { _ in runs += 1; return .unavailable },
                                                now: { Date(timeIntervalSince1970: 10_000) })
        do { _ = try await resolver.accessToken(); XCTFail("Unknown expiry must not be treated as current") }
        catch UsageAdapterError.authenticationExpired {} catch { XCTFail("Unexpected error") }
        XCTAssertEqual(runs, 1)
    }

    func testLoggedOutAndBlankSourceAreAuthExpiredAndRecoverAfterPolling() async throws {
        var date = Date(timeIntervalSince1970: 10_000)
        var source = try credential(access: "", expiry: 0, refresh: "")
        var reads = 0
        var runs = 0
        let resolver = ClaudeCredentialResolver(records: { _, _ in reads += 1; return [source] }, runCLI: { _ in
            runs += 1
            return .loggedOut
        }, now: { date })
        do { _ = try await resolver.accessToken(); XCTFail("Logged out must fail") }
        catch UsageAdapterError.authenticationExpired {} catch { XCTFail("Unexpected error: \(error)") }
        source = try credential(access: "logged-in", expiry: 20_000)
        date += 29
        do { _ = try await resolver.accessToken(); XCTFail("Polling is limited to 30 seconds") }
        catch UsageAdapterError.authenticationExpired {} catch { XCTFail("Unexpected error") }
        XCTAssertEqual(reads, 3)
        date += 1
        let result = try await resolver.accessToken()
        XCTAssertEqual(result, "logged-in")
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(runs, 1)
    }

    func testLoggedOutStatusDoesNotAcceptStaleNonemptySource() async throws {
        let source = try credential(access: "rejected", expiry: 20_000)
        let resolver = ClaudeCredentialResolver(records: { _, _ in [source] }, runCLI: { _ in .loggedOut },
                                                now: { Date(timeIntervalSince1970: 10_000) })
        do { _ = try await resolver.accessToken(forceRefresh: true, rejectedAccessToken: "rejected"); XCTFail("Expected auth expiry") }
        catch UsageAdapterError.authenticationExpired {} catch { XCTFail("Unexpected error") }
    }

    func testLoggedOutStatusRequiresSourceToChangeBeforeRecovery() async throws {
        var date = Date(timeIntervalSince1970: 10_000)
        var source = try credential(access: "expired", expiry: 1)
        let stale = try credential(access: "apparently-valid", expiry: 20_000)
        let resolver = ClaudeCredentialResolver(records: { _, _ in [source] }, runCLI: { _ in
            source = stale
            return .loggedOut
        }, now: { date })
        do { _ = try await resolver.accessToken(); XCTFail("Logged-out CLI must fail") }
        catch UsageAdapterError.authenticationExpired {} catch { XCTFail("Unexpected error") }
        date += 30
        do { _ = try await resolver.accessToken(); XCTFail("Unchanged source must remain logged out") }
        catch UsageAdapterError.authenticationExpired {} catch { XCTFail("Unexpected error") }
        source = try credential(access: "after-login", expiry: 20_000)
        date += 30
        let token = try await resolver.accessToken()
        XCTAssertEqual(token, "after-login")
    }

    func testChangedCredentialFileIsRereadAfterLogin() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(".credentials.json")
        let blank = try credential(access: "", expiry: 0, refresh: "")
        let loggedIn = try credential(access: "file-login", expiry: 20_000)
        try blank.data.write(to: file)
        var date = Date(timeIntervalSince1970: 10_000)
        let cache = ClaudeCredentialCache(now: { date }, readOwned: { _ in nil })
        let resolver = ClaudeCredentialResolver(records: { _, reload in
            ClaudeCredentialStore.credentialRecords(fileURL: file, cache: cache, reload: reload)
        }, runCLI: { _ in .loggedOut }, now: { date })
        do { _ = try await resolver.accessToken(credentialPath: file.path); XCTFail("Expected auth expiry") }
        catch UsageAdapterError.authenticationExpired {} catch { XCTFail("Unexpected error") }
        try loggedIn.data.write(to: file, options: .atomic)
        date += 30
        let token = try await resolver.accessToken(credentialPath: file.path)
        XCTAssertEqual(token, "file-login")
        XCTAssertEqual(try Data(contentsOf: file), loggedIn.data)
    }

    func testCLIAttemptsAreThrottledForFiveMinutesPerAccount() async throws {
        var date = Date(timeIntervalSince1970: 10_000)
        let source = try credential(access: "expired", expiry: 1)
        var runs: [String] = []
        let resolver = ClaudeCredentialResolver(records: { _, _ in [source] }, runCLI: { directory in
            runs.append(directory.path)
            return .unavailable
        }, now: { date })
        for (path, delta) in [("/tmp/a/.credentials.json", 0.0), ("/tmp/b/.credentials.json", 0),
                              ("/tmp/a/.credentials.json", 299), ("/tmp/a/.credentials.json", 1)] {
            date += delta
            do { _ = try await resolver.accessToken(credentialPath: path, forceRefresh: true, rejectedAccessToken: "expired"); XCTFail("Expected failure") }
            catch UsageAdapterError.authenticationExpired {} catch { XCTFail("Unexpected error") }
        }
        XCTAssertEqual(runs, ["/tmp/a", "/tmp/b", "/tmp/a"])
    }

    func testCLIThrottleSurvivesResolverRestart() async throws {
        let suite = "UsageDockTests.CLIThrottleRestart.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var date = Date(timeIntervalSince1970: 10_000)
        let source = try credential(access: "expired", expiry: 1)
        var runs = 0
        func resolver() -> ClaudeCredentialResolver {
            ClaudeCredentialResolver(records: { _, _ in [source] }, runCLI: { _ in runs += 1; return .unavailable },
                                     now: { date }, attemptDefaults: defaults)
        }
        for advance in [0.0, 299, 1] {
            date += advance
            do { _ = try await resolver().accessToken(credentialPath: "/tmp/account/.credentials.json"); XCTFail("Expected auth expiry") }
            catch UsageAdapterError.authenticationExpired {} catch { XCTFail("Unexpected error") }
        }
        XCTAssertEqual(runs, 2)
    }

    func testConcurrentRecoverySharesOneCLIRequest() async throws {
        var source = try credential(access: "expired", expiry: 1)
        var calls = 0
        let resolver = ClaudeCredentialResolver(records: { _, _ in [source] }, runCLI: { _ in
            calls += 1
            try? await Task.sleep(nanoseconds: 30_000_000)
            source = try! self.credential(access: "new", expiry: 20_000)
            return .loggedIn
        }, now: { Date(timeIntervalSince1970: 10_000) })
        async let first = resolver.accessToken()
        async let second = resolver.accessToken()
        let results = try await [first, second]
        XCTAssertEqual(results, ["new", "new"])
        XCTAssertEqual(calls, 1)
    }

    func testSecondUnauthorizedSourceTokenAlsoGetsSilentRecovery() async throws {
        var source = try credential(access: "first", expiry: 20_000)
        let second = try credential(access: "second", expiry: 20_000)
        let third = try credential(access: "third", expiry: 20_000)
        var requests: [String] = []
        var runs = 0
        let resolver = ClaudeCredentialResolver(records: { _, _ in [source] }, runCLI: { _ in
            runs += 1
            source = third
            return .loggedIn
        }, now: { Date(timeIntervalSince1970: 10_000) })
        let endpoint = URL(string: "https://fixture.invalid/usage")!
        let adapter = ClaudeUsageAdapter(resolver: resolver, requestUsage: { token in
            requests.append(token)
            if token == "first" { source = second }
            let code = token == "third" ? 200 : 401
            let body = code == 200 ? Data(#"{"five_hour":{"utilization":40}}"#.utf8) : Data()
            return (body, HTTPURLResponse(url: endpoint, statusCode: code, httpVersion: nil, headerFields: nil)!)
        })
        let accounts = try await adapter.fetchAccounts()
        XCTAssertEqual(requests, ["first", "second", "third"])
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(accounts.first?.buckets.first?.percentUsed, 0.4)
    }

    func testClaude429DoesNotTriggerCredentialRecovery() async throws {
        let source = try credential(access: "valid", expiry: 20_000)
        var runs = 0
        let resolver = ClaudeCredentialResolver(records: { _, _ in [source] }, runCLI: { _ in runs += 1; return .unavailable },
                                                now: { Date(timeIntervalSince1970: 10_000) })
        let response = HTTPURLResponse(url: URL(string: "https://fixture.invalid")!, statusCode: 429, httpVersion: nil,
                                       headerFields: ["Retry-After": "900"])!
        let adapter = ClaudeUsageAdapter(resolver: resolver, requestUsage: { _ in (Data(), response) })
        do { _ = try await adapter.fetchAccounts(); XCTFail("Expected rate limit") }
        catch UsageAdapterError.rateLimited(let provider, let delay) {
            XCTAssertEqual(provider, .claude)
            XCTAssertEqual(delay, 900)
        } catch { XCTFail("Unexpected error") }
        XCTAssertEqual(runs, 0)
    }

    func testCLIRunnerUsesLoginShellAndScopedEnvironment() async {
        var calls = 0
        let runner = ClaudeCLIRefreshRunner(run: { url, args, timeout, environment in
            calls += 1
            XCTAssertGreaterThan(timeout, 0)
            XCTAssertLessThanOrEqual(timeout, 20)
            if calls == 1 {
                XCTAssertEqual(url.path, "/bin/zsh")
                XCTAssertEqual(args, ["-lc", "command -v claude"])
                XCTAssertNil(environment)
                return (0, Data("/fixture/bin/claude\n".utf8))
            }
            XCTAssertEqual(url.path, "/bin/zsh")
            XCTAssertEqual(args.prefix(1), ["-lc"])
            XCTAssertTrue(args[1].contains("exec \"$1\" auth status"))
            XCTAssertEqual(Array(args.suffix(3)), ["UsageDock", "/fixture/bin/claude", "/tmp/claude profile"])
            XCTAssertEqual(environment?["CLAUDE_CONFIG_DIR"], "/tmp/claude profile")
            return (0, Data(#"{"loggedIn":false}"#.utf8))
        })
        let result = await runner.refresh(configDirectory: URL(fileURLWithPath: "/tmp/claude profile"))
        XCTAssertEqual(result, .loggedOut)
        XCTAssertEqual(calls, 2)
    }

    func testCLIRunnerRemovesCustomEnvironmentForDefaultAccount() async {
        var calls = 0
        let runner = ClaudeCLIRefreshRunner(run: { _, _, _, environment in
            calls += 1
            if calls == 1 { return (0, Data("/fixture/claude\n".utf8)) }
            XCTAssertNil(environment?["CLAUDE_CONFIG_DIR"])
            XCTAssertNil(environment?["CLAUDE_SECURESTORAGE_CONFIG_DIR"])
            return (0, Data(#"{"loggedIn":true}"#.utf8))
        })
        let status = await runner.refresh(configDirectory: ClaudeConfiguration.defaultDirectory)
        XCTAssertEqual(status, .loggedIn)
    }

    func testCLIRunnerParsesStatusDespiteLoginShellOutput() async {
        var calls = 0
        let runner = ClaudeCLIRefreshRunner(run: { _, _, _, _ in
            calls += 1
            if calls == 1 { return (0, Data("shell greeting\n/fixture/claude\n".utf8)) }
            return (1, Data("shell greeting\n{\n  \"loggedIn\": false\n}\n".utf8))
        })
        let status = await runner.refresh(configDirectory: ClaudeConfiguration.defaultDirectory)
        XCTAssertEqual(status, .loggedOut)
    }

    func testCLIRunnerPassesProfileToRealLoginShellWithoutInterpolation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("fake-claude")
        let fixture = """
        #!/bin/sh
        if [ "$CLAUDE_CONFIG_DIR" = "$EXPECTED_DIRECTORY" ] && [ "$1" = auth ] && [ "$2" = status ]; then
          printf '%s' '{"loggedIn":true}'
        else
          printf '%s' '{"loggedIn":false}'
        fi
        """
        try Data(fixture.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let config = URL(fileURLWithPath: "/tmp/a 'quote' $(touch ignored)")
        let runner = ClaudeCLIRefreshRunner(run: { url, arguments, timeout, environment in
            if arguments == ["-lc", "command -v claude"] {
                return (0, Data((executable.path + "\n").utf8))
            }
            var environment = environment ?? [:]
            environment["ZDOTDIR"] = directory.path
            environment["EXPECTED_DIRECTORY"] = config.path
            return ProviderKeychainReader.runSecurity(url, arguments, timeout: timeout, environment: environment)
        })
        let status = await runner.refresh(configDirectory: config)
        XCTAssertEqual(status, .loggedIn)
    }
}

@MainActor
private final class RecordingClaudeLoginOpener: ClaudeLoginOpening {
    var directories: [URL] = []
    func openLogin(configDirectory: URL, accountID: UUID) throws { directories.append(configDirectory) }
}

@MainActor
final class ClaudeAutoLoginTests: XCTestCase {
    func testBackgroundRefreshNeverOpensLoginAndPollsUntilRecovery() async throws {
        let suite = "UsageDockTests.AutoLogin.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // A preference saved by an older build must not bring the automatic login back.
        defaults.set(true, forKey: "UsageDock.autoOpenClaudeLogin.v1")
        var date = Date(timeIntervalSince1970: 1_000_000)
        var shouldFail = true
        var fetches = 0
        let opener = RecordingClaudeLoginOpener()
        let store = UsageStore(defaults: defaults, claudeLoginOpener: opener, now: { date }, usageFetcher: { account in
            fetches += 1
            if shouldFail { throw UsageAdapterError.authenticationExpired("fixture") }
            return account
        })
        let account = UsageAccount(provider: .claude, name: "Profile", source: .profile,
                                   credentialPath: "/tmp/profile/.credentials.json", buckets: [
                                    UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly, percentUsed: 1)
                                   ])
        store.accounts = [account]
        let target = RailDisplayTarget.account(id: account.id, provider: .claude)
        await store.refreshProvider(.claude)
        XCTAssertTrue(opener.directories.isEmpty)
        XCTAssertTrue(store.accountRefreshState(for: account.id).requiresSignIn)
        XCTAssertTrue(store.isClaudeAuthenticationFailed(store.accounts[0]))
        XCTAssertNil(store.railDisplayPercent(for: target, source: .automatic, now: date))
        date += 29
        await store.refreshProvider(.claude)
        XCTAssertEqual(fetches, 1)
        date += 1
        await store.refreshProvider(.claude)
        XCTAssertEqual(fetches, 2)
        XCTAssertTrue(opener.directories.isEmpty)
        shouldFail = false
        date += 30
        await store.refreshProvider(.claude)
        XCTAssertEqual(store.railDisplayPercent(for: target, source: .automatic, now: date), 1)
        shouldFail = true
        date += 3_600
        await store.refreshProvider(.claude)
        XCTAssertEqual(fetches, 4)
        XCTAssertTrue(store.accountRefreshState(for: account.id).requiresSignIn)
        XCTAssertTrue(opener.directories.isEmpty)
    }

    func testExplicitClickStillOpensLoginAfterBackgroundFailure() async {
        let suite = "UsageDockTests.AutoLoginClick.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let opener = RecordingClaudeLoginOpener()
        let store = UsageStore(defaults: defaults, claudeLoginOpener: opener, usageFetcher: { _ in
            throw UsageAdapterError.authenticationExpired("fixture")
        })
        let account = UsageAccount(provider: .claude, name: "Profile", source: .profile,
                                   credentialPath: "/tmp/profile/.credentials.json", buckets: [])
        store.accounts = [account]
        await store.refreshProvider(.claude)
        XCTAssertTrue(opener.directories.isEmpty)
        let opened = await store.openTarget(for: .account(id: account.id, provider: .claude))
        XCTAssertTrue(opened)
        XCTAssertEqual(opener.directories.map(\.path), ["/tmp/profile"])
    }

    func testProfileWithoutDirectoryFailsBeforeUsingDefaultCredentials() async {
        let suite = "UsageDockTests.MissingProfileDirectory.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let opener = RecordingClaudeLoginOpener()
        let store = UsageStore(defaults: defaults, claudeLoginOpener: opener)
        let account = UsageAccount(provider: .claude, name: "Profile", source: .profile, buckets: [])
        store.accounts = [account]
        await store.refreshProvider(.claude)
        XCTAssertTrue(store.accountRefreshState(for: account.id).requiresSignIn)
        XCTAssertTrue(opener.directories.isEmpty)
    }
}

final class UsageAggregatorTests: XCTestCase {
    func testExactAggregationUsesCapacityWeighting() throws {
        let accounts = [
            account(name: "A", bucket: UsageBucket(quotaID: "five-hour", label: "5h", kind: .fiveHour, used: 80, limit: 100, unit: "requests")),
            account(name: "B", bucket: UsageBucket(quotaID: "five-hour", label: "5h", kind: .fiveHour, used: 100, limit: 500, unit: "requests"))
        ]

        let aggregate = try XCTUnwrap(UsageAggregator.aggregates(for: .claude, accounts: accounts).first)
        XCTAssertEqual(aggregate.quality, .exact)
        XCTAssertEqual(aggregate.percentUsed ?? -1, 0.3, accuracy: 0.0001)
        XCTAssertEqual(aggregate.accountCount, 2)
    }

    func testPercentageOnlyAggregationIsExplicitFallback() throws {
        let accounts = [
            account(name: "A", bucket: UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly, percentUsed: 0.8)),
            account(name: "B", bucket: UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly, percentUsed: 0.2))
        ]

        let aggregate = try XCTUnwrap(UsageAggregator.aggregates(for: .claude, accounts: accounts).first)
        XCTAssertEqual(aggregate.quality, .unweightedAverage)
        XCTAssertEqual(aggregate.percentUsed ?? -1, 0.5, accuracy: 0.0001)
    }

    func testIncompatibleUnitsNeverClaimExactTotal() throws {
        let accounts = [
            account(name: "A", bucket: UsageBucket(quotaID: "five-hour", label: "5h", kind: .fiveHour, used: 80, limit: 100, unit: "requests")),
            account(name: "B", bucket: UsageBucket(quotaID: "five-hour", label: "5h", kind: .fiveHour, used: 100, limit: 500, unit: "tokens"))
        ]

        let aggregate = try XCTUnwrap(UsageAggregator.aggregates(for: .claude, accounts: accounts).first)
        XCTAssertEqual(aggregate.quality, .unweightedAverage)
        XCTAssertEqual(aggregate.percentUsed ?? -1, 0.5, accuracy: 0.0001)
    }

    func testMissingUsageBecomesUnavailable() throws {
        let accounts = [
            account(name: "A", bucket: UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly, percentUsed: 0.4)),
            account(name: "B", bucket: UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly))
        ]

        let aggregate = try XCTUnwrap(UsageAggregator.aggregates(for: .claude, accounts: accounts).first)
        XCTAssertEqual(aggregate.quality, .unavailable)
        XCTAssertNil(aggregate.percentUsed)
    }

    private func account(name: String, bucket: UsageBucket) -> UsageAccount {
        UsageAccount(provider: .claude, name: name, buckets: [bucket])
    }
}

final class UsageDisplayRegressionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testPastResetDisplaysZeroWithoutMutatingBucketMetadataOrInput() throws {
        let id = UUID()
        let original = UsageBucket(
            id: id,
            quotaID: "claude-five-hour",
            label: "5h",
            kind: .fiveHour,
            model: "claude-sonnet",
            used: 80,
            limit: 100,
            unit: "requests",
            percentUsed: 0.8,
            resetsAt: now.addingTimeInterval(-1),
            isEnabled: false
        )
        let inputSnapshot = original

        let displayed = original.forDisplay(at: now)

        XCTAssertEqual(displayed.id, id)
        XCTAssertEqual(displayed.quotaID, original.quotaID)
        XCTAssertEqual(displayed.label, original.label)
        XCTAssertEqual(displayed.kind, original.kind)
        XCTAssertEqual(displayed.model, original.model)
        XCTAssertEqual(displayed.used ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(displayed.limit ?? -1, original.limit ?? -2, accuracy: 0.0001)
        XCTAssertEqual(displayed.unit, original.unit)
        XCTAssertEqual(displayed.percentUsed ?? -1, 0, accuracy: 0.0001)
        XCTAssertNil(displayed.resetsAt)
        XCTAssertEqual(displayed.isEnabled, original.isEnabled)
        XCTAssertEqual(original, inputSnapshot)
    }

    func testPastResetWithUnavailableUsageStillDisplaysZero() {
        let original = UsageBucket(
            quotaID: "claude-unavailable",
            label: "Unavailable",
            kind: .custom,
            resetsAt: now.addingTimeInterval(-1)
        )

        let displayed = original.forDisplay(at: now)

        XCTAssertNil(displayed.used)
        XCTAssertEqual(displayed.percentUsed ?? -1, 0, accuracy: 0.0001)
        XCTAssertNil(displayed.resetsAt)
        XCTAssertEqual(original.resetsAt, now.addingTimeInterval(-1))
    }

    func testResetAtBoundaryIsConsideredExpired() {
        let original = UsageBucket(
            quotaID: "boundary",
            label: "Boundary",
            kind: .weekly,
            used: 3,
            limit: 10,
            percentUsed: 0.3,
            resetsAt: now
        )

        let displayed = original.forDisplay(at: now)

        XCTAssertEqual(displayed.used ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(displayed.percentUsed ?? -1, 0, accuracy: 0.0001)
        XCTAssertNil(displayed.resetsAt)
        XCTAssertEqual(original.resetsAt, now)
    }

    func testFutureAndNilResetBucketsRemainUnchanged() {
        let future = UsageBucket(
            quotaID: "future",
            label: "Future",
            kind: .weekly,
            used: 3,
            limit: 10,
            percentUsed: 0.3,
            resetsAt: now.addingTimeInterval(60)
        )
        let noReset = UsageBucket(
            quotaID: "no-reset",
            label: "No reset",
            kind: .custom,
            used: 3,
            limit: 10,
            percentUsed: 0.3
        )

        XCTAssertEqual(future.forDisplay(at: now), future)
        XCTAssertEqual(noReset.forDisplay(at: now), noReset)
    }

    func testExactAggregationDisplaysExpiredCapacityAsZeroBeforeWeighting() throws {
        let expired = UsageBucket(
            quotaID: "five-hour",
            label: "5h",
            kind: .fiveHour,
            used: 80,
            limit: 100,
            unit: "requests",
            percentUsed: 0.8,
            resetsAt: now.addingTimeInterval(-1)
        )
        let futureReset = now.addingTimeInterval(3_600)
        let future = UsageBucket(
            quotaID: "five-hour",
            label: "5h",
            kind: .fiveHour,
            used: 100,
            limit: 500,
            unit: "requests",
            percentUsed: 0.2,
            resetsAt: futureReset
        )
        let accounts = [account(name: "Expired", bucket: expired), account(name: "Future", bucket: future)]
        let inputSnapshot = accounts
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let persistedSnapshot = try encoder.encode(accounts)

        let aggregate = try XCTUnwrap(
            UsageAggregator.aggregates(for: .claude, accounts: accounts, now: now).first
        )

        XCTAssertEqual(aggregate.quality, .exact)
        XCTAssertEqual(aggregate.percentUsed ?? -1, 100.0 / 600.0, accuracy: 0.0001)
        XCTAssertEqual(aggregate.resetsAt, futureReset)
        XCTAssertEqual(accounts, inputSnapshot)
        XCTAssertEqual(try encoder.encode(accounts), persistedSnapshot)
    }

    func testPercentageAggregationDisplaysExpiredBucketAsZero() throws {
        let expired = UsageBucket(
            quotaID: "weekly",
            label: "1w",
            kind: .weekly,
            percentUsed: 0.8,
            resetsAt: now.addingTimeInterval(-1)
        )
        let futureReset = now.addingTimeInterval(3_600)
        let future = UsageBucket(
            quotaID: "weekly",
            label: "1w",
            kind: .weekly,
            percentUsed: 0.2,
            resetsAt: futureReset
        )
        let accounts = [account(name: "Expired", bucket: expired), account(name: "Future", bucket: future)]

        let aggregate = try XCTUnwrap(
            UsageAggregator.aggregates(for: .claude, accounts: accounts, now: now).first
        )

        XCTAssertEqual(aggregate.quality, .unweightedAverage)
        XCTAssertEqual(aggregate.percentUsed ?? -1, 0.1, accuracy: 0.0001)
        XCTAssertEqual(aggregate.resetsAt, futureReset)
    }

    func testSummaryAndSummariesReturnZeroPressureAndNoPastResetWhenAllBucketsExpired() throws {
        let expiredReset = now.addingTimeInterval(-1)
        let accounts = [
            account(
                name: "Unavailable",
                bucket: UsageBucket(
                    quotaID: "expired-unavailable",
                    label: "Unavailable",
                    kind: .custom,
                    resetsAt: expiredReset
                )
            ),
            account(
                name: "Exact",
                bucket: UsageBucket(
                    quotaID: "expired-exact",
                    label: "Expired",
                    kind: .weekly,
                    used: 50,
                    limit: 100,
                    unit: "requests",
                    resetsAt: expiredReset
                )
            )
        ]

        let summary = UsageAggregator.summary(for: .claude, accounts: accounts, now: now)
        let claudeSummary = try XCTUnwrap(
            UsageAggregator.summaries(accounts: accounts, now: now).first(where: { $0.provider == .claude })
        )

        XCTAssertEqual(summary.pressurePercent ?? -1, 0, accuracy: 0.0001)
        XCTAssertTrue(summary.aggregates.allSatisfy { ($0.percentUsed ?? -1) == 0 })
        XCTAssertTrue(summary.aggregates.allSatisfy { $0.resetsAt == nil })
        XCTAssertEqual(claudeSummary, summary)
    }

    private func account(name: String, bucket: UsageBucket) -> UsageAccount {
        UsageAccount(provider: .claude, name: name, buckets: [bucket])
    }
}

final class RailLoginPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let bucket = UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly, percentUsed: 0.4)

    func testAuthenticationErrorsAllowLoginEvenWithCachedUsage() {
        for provider in ProviderID.allCases where provider.supportsProfileLogin {
            let account = UsageAccount(provider: provider, name: "Fixture", source: .profile, buckets: [bucket])
            for error in [UsageAdapterError.authenticationExpired("expired"), .credentialsUnavailable("missing")] {
                XCTAssertTrue(RailLoginPolicy.requiresLogin(account: account, refreshState: .failure(error)), provider.rawValue)
            }
        }
    }

    func testUnrefreshedEmptyLoginsAllowLoginButRestoredUsageDoesNot() {
        for source in [UsageAccountSource.profile, .currentSession] {
            var account = UsageAccount(provider: .grok, name: "Fixture", source: source, buckets: [])
            XCTAssertTrue(RailLoginPolicy.requiresLogin(account: account, refreshState: .idle))
            account.buckets = [bucket]
            XCTAssertFalse(RailLoginPolicy.requiresLogin(account: account, refreshState: .idle))
        }
    }

    func testHealthyRefreshingRateLimitedAndNetworkFailureStatesDoNotAllowLogin() {
        let states: [AccountRefreshState] = [
            .refreshing, .live(now),
            .rateLimited(lastSuccess: nil, retryAt: now.addingTimeInterval(300)),
            .degraded(now, "temporary network failure"),
            .failure(UsageAdapterError.invalidResponse("network failure"))
        ]
        for buckets in [[], [bucket]] {
            let account = UsageAccount(provider: .grok, name: "Fixture", source: .profile, buckets: buckets)
            for state in states {
                XCTAssertFalse(RailLoginPolicy.requiresLogin(account: account, refreshState: state), "\(state)")
            }
        }
    }

    func testGrokWebLoginExpiryAllowsLoginWhileCLIBillingRemainsAvailable() {
        let account = UsageAccount(provider: .grok, name: "Fixture", source: .currentSession, buckets: [bucket])
        let state = AccountRefreshState.degraded(now, "Web login expired; showing CLI billing", requiresSignIn: true)
        XCTAssertTrue(state.requiresSignIn)
        XCTAssertTrue(RailLoginPolicy.requiresLogin(account: account, refreshState: state))
        XCTAssertFalse(state.isStale)
    }

    func testDisabledCloudAndUnsupportedAccountsDoNotAllowLocalLogin() {
        let accounts = [
            UsageAccount(provider: .claude, name: "Disabled", isEnabled: false, source: .profile, buckets: []),
            UsageAccount(provider: .kimi, name: "Cloud", source: .cloudSnapshot, buckets: []),
            UsageAccount(provider: .cursor, name: "Unsupported", source: .currentSession, buckets: [])
        ]
        for account in accounts {
            for state in [AccountRefreshState.idle, .failure(UsageAdapterError.authenticationExpired("expired"))] {
                XCTAssertFalse(RailLoginPolicy.requiresLogin(account: account, refreshState: state))
            }
        }
    }
}

@MainActor
final class RailLoginAccountTests: XCTestCase {
    func testSelectsOnlyThePressedGrokAccountAndFailedFusionContributor() async {
        let suite = "UsageDockTests.RailLogin.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = UsageAccount(provider: .grok, name: "First", source: .profile, buckets: [])
        let second = UsageAccount(provider: .grok, name: "Second", source: .profile, buckets: [])
        let store = UsageStore(defaults: defaults, usageFetcher: { account in
            if account.id == second.id { throw UsageAdapterError.authenticationExpired("expired web login") }
            return account
        })
        store.accounts = [first, second]
        await store.refreshProvider(.grok)

        XCTAssertNil(store.railLoginAccount(for: .account(id: first.id, provider: .grok)))
        XCTAssertEqual(store.railLoginAccount(for: .account(id: second.id, provider: .grok))?.id, second.id)
        XCTAssertNil(store.railLoginAccount(for: .account(id: second.id, provider: .claude)))
        XCTAssertNil(store.railLoginAccount(for: .account(id: UUID(), provider: .grok)))
        store.setFusionEnabled(true, for: .grok)
        XCTAssertEqual(store.railTargets(), [.provider(.grok)])
        XCTAssertEqual(store.railLoginAccount(for: .provider(.grok))?.id, second.id)
        store.accounts[1].isEnabled = false
        XCTAssertNil(store.railLoginAccount(for: .provider(.grok)))
    }

    func testSuccessfulRefreshStopsOfferingLogin() async {
        let suite = "UsageDockTests.RailLoginRecovery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var now = Date(timeIntervalSince1970: 1_000_000)
        var requiresLogin = true
        let account = UsageAccount(provider: .codex, name: "Fixture", source: .profile, buckets: [])
        let store = UsageStore(defaults: defaults, now: { now }, usageFetcher: { account in
            if requiresLogin { throw UsageAdapterError.credentialsUnavailable("missing") }
            return account
        })
        store.accounts = [account]
        let target = RailDisplayTarget.account(id: account.id, provider: .codex)
        await store.refreshProvider(.codex)
        XCTAssertEqual(store.railLoginAccount(for: target)?.id, account.id)

        requiresLogin = false
        now.addTimeInterval(61)
        await store.refreshProvider(.codex)
        XCTAssertNil(store.railLoginAccount(for: target))
    }
}

final class AccountRefreshStateDisplayTests: XCTestCase {
    func testAuthenticationFailuresAreMarkedStaleAndRequireSignIn() {
        let errors: [Error] = [
            UsageAdapterError.authenticationExpired("expired"),
            UsageAdapterError.credentialsUnavailable("missing")
        ]

        for error in errors {
            let state = AccountRefreshState.failure(error)
            XCTAssertTrue(state.isStale)
            XCTAssertEqual(state.failureLabel, "Refresh failed – sign in again")
        }
    }

    func testGenericFailuresUseGenericLabel() {
        let state = AccountRefreshState.failure(UsageAdapterError.invalidResponse("fixture"))

        XCTAssertTrue(state.isStale)
        XCTAssertEqual(state.failureLabel, "Refresh failed")
    }

    func testNonFailedRefreshStatesAreNotStaleAndHaveNoFailureLabel() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let states: [AccountRefreshState] = [
            .idle,
            .refreshing,
            .live(now),
            .rateLimited(lastSuccess: now, retryAt: now.addingTimeInterval(300)),
            .degraded(now, "fixture")
        ]

        for state in states {
            XCTAssertFalse(state.isStale)
            XCTAssertNil(state.failureLabel)
        }
    }
}

@MainActor
final class UsageStoreRefreshDisplayTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testRefreshFailureRetainsF17BucketsAndPersistedAccountBytes() throws {
        let suiteName = "UsageDockTests.RefreshFailureRetention.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let account = UsageAccount(
            provider: .claude,
            name: "Claude Profile",
            source: .profile,
            buckets: [
                UsageBucket(
                    id: UUID(),
                    quotaID: "claude-five-hour",
                    label: "5h",
                    kind: .fiveHour,
                    percentUsed: 0.8,
                    resetsAt: now.addingTimeInterval(-1),
                    isEnabled: false
                ),
                UsageBucket(
                    id: UUID(),
                    quotaID: "claude-weekly",
                    label: "1w",
                    kind: .weekly,
                    percentUsed: 0.4,
                    resetsAt: now.addingTimeInterval(3_600),
                    isEnabled: true
                )
            ]
        )
        let store = UsageStore(defaults: defaults)
        store.accounts = [account]
        let accountsBeforeFailure = store.accounts
        let persistedBeforeFailure = try XCTUnwrap(defaults.data(forKey: "UsageDock.accounts.v3"))

        store.recordRefreshFailure(
            UsageAdapterError.authenticationExpired("expired"),
            for: account.id
        )

        XCTAssertEqual(store.accounts, accountsBeforeFailure)
        XCTAssertEqual(store.accounts.first?.buckets.map(\.id), account.buckets.map(\.id))
        XCTAssertEqual(store.accounts.first?.buckets.map(\.isEnabled), account.buckets.map(\.isEnabled))
        XCTAssertEqual(defaults.data(forKey: "UsageDock.accounts.v3"), persistedBeforeFailure)
        XCTAssertTrue(store.accountRefreshState(for: account.id).isStale)
    }

    func testFailedActiveAccountKeepsRailVisibleButHidesUsage() throws {
        let suiteName = "UsageDockTests.RefreshFailureRail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let account = UsageAccount(
            provider: .claude,
            name: "Claude Profile",
            source: .profile,
            buckets: [
                UsageBucket(
                    quotaID: "claude-five-hour",
                    label: "5h",
                    kind: .fiveHour,
                    percentUsed: 0.8,
                    resetsAt: now.addingTimeInterval(-1)
                ),
                UsageBucket(
                    quotaID: "claude-weekly",
                    label: "1w",
                    kind: .weekly,
                    percentUsed: 0.4,
                    resetsAt: now.addingTimeInterval(-1)
                )
            ]
        )
        defaults.set(try JSONEncoder().encode([account]), forKey: "UsageDock.accounts.v3")
        defaults.set([account.id.uuidString], forKey: "UsageDock.displayAccountIDs.v1")
        defaults.set(account.id.uuidString, forKey: "UsageDock.activeDisplayAccountID.v1")

        let store = UsageStore(defaults: defaults)
        store.recordRefreshFailure(UsageAdapterError.authenticationExpired("expired"), for: account.id)
        let target = RailDisplayTarget.account(id: account.id, provider: .claude)
        let sources: [RailQuotaSource] = [
            .automatic,
            .fiveHour,
            .weekly,
            .bucket(quotaID: "claude-five-hour"),
            .bucket(quotaID: "claude-weekly")
        ]

        XCTAssertEqual(store.railTargets(), [target])
        for source in sources {
            XCTAssertNil(store.railDisplayPercent(for: target, source: source, now: now))
            XCTAssertNil(store.railResetDate(for: target, source: source, now: now))
            if source != .automatic {
                let aggregate = try XCTUnwrap(store.railAggregate(for: target, source: source, now: now))
                XCTAssertNil(aggregate.percentUsed)
                XCTAssertNil(aggregate.resetsAt)
            }
        }

        store.presentationMode = .remaining
        for source in sources {
            XCTAssertNil(store.railDisplayPercent(for: target, source: source, now: now))
        }
    }

    func testFailedMenuBarAccountHidesItsPercentageAndIsMarkedStale() throws {
        let suiteName = "UsageDockTests.RefreshFailureMenuBar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let account = UsageAccount(
            provider: .claude,
            name: "Claude Profile",
            source: .profile,
            buckets: [
                UsageBucket(
                    quotaID: "claude-weekly",
                    label: "1w",
                    kind: .weekly,
                    percentUsed: 0.44,
                    resetsAt: now.addingTimeInterval(3_600)
                )
            ]
        )
        defaults.set(try JSONEncoder().encode([account]), forKey: "UsageDock.accounts.v3")
        defaults.set([account.id.uuidString], forKey: "UsageDock.menuBarAccountIDs.v1")

        let store = UsageStore(defaults: defaults)
        store.appLanguage = .english
        store.recordRefreshFailure(UsageAdapterError.authenticationExpired("expired"), for: account.id)

        let item = try XCTUnwrap(store.menuBarUsageItems(now: now).first)
        XCTAssertEqual(item.id, account.id)
        XCTAssertNil(item.percent)
        XCTAssertTrue(item.isStale)
        XCTAssertEqual(item.failureLabel, "Refresh failed – sign in again")
        XCTAssertEqual(item.authenticationState, .required)
    }

    func testRailRemainingTimeHidesPastAndBoundaryResetsButKeepsFutureText() {
        let suiteName = "UsageDockTests.RefreshFailureTimer.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        XCTAssertNil(store.railRemainingTimeText(until: now.addingTimeInterval(-1), now: now))
        XCTAssertNil(store.railRemainingTimeText(until: now, now: now))
        XCTAssertEqual(store.railRemainingTimeText(until: now.addingTimeInterval(3_600), now: now), "1h 00m")
    }

    func testFusionFailureLabelLocalizesAndIgnoresDisabledFailedAccounts() throws {
        let suiteName = "UsageDockTests.RefreshFailureFusion.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let disabledID = UUID()
        let genericID = UUID()
        let authID = UUID()
        let accounts = [
            UsageAccount(
                id: disabledID,
                provider: .claude,
                name: "Disabled Claude",
                isEnabled: false,
                source: .profile,
                buckets: [UsageBucket(quotaID: "claude-weekly", label: "1w", kind: .weekly, percentUsed: 0.2)]
            ),
            UsageAccount(
                id: genericID,
                provider: .claude,
                name: "Generic Claude",
                source: .profile,
                buckets: [UsageBucket(quotaID: "claude-weekly", label: "1w", kind: .weekly, percentUsed: 0.3)]
            ),
            UsageAccount(
                id: authID,
                provider: .claude,
                name: "Auth Claude",
                source: .profile,
                buckets: [UsageBucket(quotaID: "claude-weekly", label: "1w", kind: .weekly, percentUsed: 0.4)]
            )
        ]
        defaults.set(try JSONEncoder().encode(accounts), forKey: "UsageDock.accounts.v3")

        let store = UsageStore(defaults: defaults)
        store.setFusionEnabled(true, for: .claude)
        let target = RailDisplayTarget.provider(.claude)
        store.appLanguage = .english
        store.recordRefreshFailure(UsageAdapterError.authenticationExpired("disabled"), for: disabledID)
        XCTAssertNil(store.refreshFailureLabel(for: target))

        store.recordRefreshFailure(UsageAdapterError.invalidResponse("fixture"), for: genericID)
        XCTAssertNil(store.refreshFailureLabel(for: target))
        store.recordRefreshFailure(UsageAdapterError.invalidResponse("fixture"), for: genericID)
        XCTAssertEqual(store.refreshFailureLabel(for: target), "Refresh failed")

        store.recordRefreshFailure(UsageAdapterError.credentialsUnavailable("missing"), for: authID)
        XCTAssertEqual(store.refreshFailureLabel(for: target), "Refresh failed – sign in again")
        XCTAssertEqual(store.summary(for: .claude, now: now).aggregates.first?.accountCount, 2)

        store.appLanguage = .japanese
        XCTAssertEqual(store.refreshFailureLabel(for: target), "更新失敗・再ログインが必要")
    }

    func testFailedRailAndMenuBarRenderAtNativeSizes() throws {
        let suiteName = "UsageDockTests.RefreshFailureCompactRendering.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let account = UsageAccount(provider: .claude, name: "Claude Profile", source: .profile, buckets: [
            UsageBucket(quotaID: "five-hour", label: "5h", kind: .fiveHour, percentUsed: 0.8, resetsAt: .distantPast),
            UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly, percentUsed: 0.2, resetsAt: .distantFuture)
        ])
        defaults.set(try JSONEncoder().encode([account]), forKey: "UsageDock.accounts.v3")
        defaults.set([account.id.uuidString], forKey: "UsageDock.menuBarAccountIDs.v1")
        let store = UsageStore(defaults: defaults)
        let placement = PlacementStore(defaults: defaults)
        store.recordRefreshFailure(UsageAdapterError.authenticationExpired("fixture"), for: account.id)
        store.railPercentSource = .fiveHour
        store.railOuterRingSource = .weekly
        store.railInnerRingSource = .fiveHour
        store.railTimeSource = .fiveHour

        func capture<V: View>(_ content: V, name: String) throws {
            let view = NSHostingView(rootView: content
                .environment(\.locale, store.appLanguage.locale)
                .environment(\.colorScheme, .light)
                .padding(16)
                .background(Color(nsColor: .windowBackgroundColor)))
            view.appearance = NSAppearance(named: .aqua)
            let size = view.fittingSize
            XCTAssertGreaterThan(size.width, 32)
            XCTAssertGreaterThan(size.height, 32)
            view.frame = NSRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        let width = RailMetrics.width(
            scale: store.railScale, showRing: store.railShowRing, showMultiplier: store.railShowMultiplier,
            screenInnerPadding: store.railScreenInnerPadding, windowInnerPadding: store.railWindowInnerPadding,
            iconSize: store.railIconSize, titleWidth: store.railTitleWidth, timeWidth: store.railTimeWidth
        )
        let height = RailMetrics.contentHeight(
            entryCount: 1, scale: store.railScale, itemSpacing: store.railItemSpacing,
            innerPaddingY: store.railInnerPaddingY, showRing: store.railShowRing,
            showPercent: store.railShowPercent, showRemainingTime: store.railShowRemainingTime,
            remainingTimeFontSize: store.railRemainingTimeFontSize, iconSize: store.railIconSize,
            percentFontSize: store.railPercentFontSize, showTitle: store.railShowTitle,
            titleFontSize: store.railAccountLabelFontSize
        )
        for language in [UsageDockLanguage.english, .japanese] {
            store.appLanguage = language
            try capture(RailView(
                usageStore: store, placement: placement, onTargetHover: { _, _ in },
                onDragCanvasWidthChange: { _, _ in }, onDragVerticalPositionChange: { _ in },
                onOpenSettings: {}
            ).frame(width: width, height: height), name: "Rail-failed-\(language.rawValue)")
            try capture(MenuBarStatusLabel(items: store.menuBarUsageItems(), showRing: true, showPercentage: true),
                        name: "MenuBar-failed-\(language.rawValue)")
            try capture(MenuBarPopoverContent(usageStore: store, placement: placement, onOpenSettings: {}),
                        name: "MenuPopover-failed-\(language.rawValue)")
        }
    }

    func testFailedClaudeDetailAndAccountEditorRenderAtNativeWidths() throws {
        let suiteName = "UsageDockTests.RefreshFailureRendering.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let account = UsageAccount(
            provider: .claude,
            name: "Claude Profile",
            source: .profile,
            buckets: [
                UsageBucket(
                    quotaID: "claude-five-hour",
                    label: "5h",
                    kind: .fiveHour,
                    percentUsed: 0.8,
                    resetsAt: Date().addingTimeInterval(-3_600)
                ),
                UsageBucket(
                    quotaID: "claude-weekly",
                    label: "1w",
                    kind: .weekly,
                    percentUsed: 0.2,
                    resetsAt: Date().addingTimeInterval(3_600)
                )
            ]
        )
        defaults.set(try JSONEncoder().encode([account]), forKey: "UsageDock.accounts.v3")
        defaults.set([account.id.uuidString], forKey: "UsageDock.displayAccountIDs.v1")
        defaults.set(account.id.uuidString, forKey: "UsageDock.activeDisplayAccountID.v1")

        let store = UsageStore(defaults: defaults)
        store.recordRefreshFailure(UsageAdapterError.authenticationExpired("expired"), for: account.id)
        let target = RailDisplayTarget.account(id: account.id, provider: .claude)
        let expectedLabels = [
            (language: "en", appLanguage: UsageDockLanguage.english, label: "Refresh failed – sign in again"),
            (language: "ja", appLanguage: UsageDockLanguage.japanese, label: "更新失敗・再ログインが必要")
        ]

        for item in expectedLabels {
            store.appLanguage = item.appLanguage
            XCTAssertEqual(store.refreshFailureLabel(for: target), item.label)

            store.resetTimeDisplayMode = .relative
            let detailWidth: CGFloat = 346
            let detailHeight: CGFloat = 230
            let detail = NSHostingView(
                rootView: ProviderDetailView(target: target, edge: .right, usageStore: store)
                    .environment(\.locale, Locale(identifier: item.language))
                    .environment(\.colorScheme, .light)
                    .frame(width: detailWidth, height: detailHeight)
                    .padding(16)
                    .background(Color(nsColor: .windowBackgroundColor))
            )
            let detailSize = detail.fittingSize
            XCTAssertEqual(detailSize.width, detailWidth + 32, accuracy: 1)
            XCTAssertGreaterThan(detailSize.height, 180)
            detail.appearance = NSAppearance(named: .aqua)
            detail.frame = NSRect(origin: .zero, size: detailSize)
            detail.layoutSubtreeIfNeeded()
            let detailBitmap = try XCTUnwrap(detail.bitmapImageRepForCachingDisplay(in: detail.bounds))
            detail.cacheDisplay(in: detail.bounds, to: detailBitmap)
            let detailPNG = try XCTUnwrap(detailBitmap.representation(using: .png, properties: [:]))
            let detailAttachment = XCTAttachment(data: detailPNG, uniformTypeIdentifier: "public.png")
            detailAttachment.name = "ProviderDetail-\(item.language)-detail"
            detailAttachment.lifetime = .keepAlways
            add(detailAttachment)

            for width in [630.0, 670.0] {
                let editor = NSHostingView(
                    rootView: AccountEditor(
                        account: .constant(account),
                        statusText: item.label,
                        presentationMode: .used,
                        canMoveUp: false,
                        canMoveDown: false,
                        supportsMultiplier: false,
                        multiplierDetectionText: nil,
                        onMoveUp: {},
                        onMoveDown: {},
                        onAutoDetectMultiplier: {},
                        onDelete: {},
                        isStale: true
                    )
                        .environment(\.locale, Locale(identifier: item.language))
                        .environment(\.colorScheme, .light)
                        .frame(width: width)
                        .padding(16)
                        .background(Color(nsColor: .windowBackgroundColor))
                )
                let editorSize = editor.fittingSize
                XCTAssertEqual(editorSize.width, width + 32, accuracy: 1)
                XCTAssertGreaterThan(editorSize.height, 300)
                editor.appearance = NSAppearance(named: .aqua)
                editor.frame = NSRect(origin: .zero, size: editorSize)
                editor.layoutSubtreeIfNeeded()
                let editorBitmap = try XCTUnwrap(editor.bitmapImageRepForCachingDisplay(in: editor.bounds))
                editor.cacheDisplay(in: editor.bounds, to: editorBitmap)
                let editorPNG = try XCTUnwrap(editorBitmap.representation(using: .png, properties: [:]))
                let editorAttachment = XCTAttachment(data: editorPNG, uniformTypeIdentifier: "public.png")
                editorAttachment.name = "AccountEditor-\(item.language)-\(Int(width))"
                editorAttachment.lifetime = .keepAlways
                add(editorAttachment)
            }
        }
    }
}

@MainActor
final class AntigravityRailQuotaTests: XCTestCase {
    private let fixtureText = """
    Gemini Models\t5 hour\t80%\t2026-10-22T17:00:00Z
    Gemini Models\tweekly\t60%\t2026-10-29T17:00:00Z
    Claude and GPT models\t5 hour\t45%\t2026-10-22T18:00:00Z
    Claude and GPT models\tweekly\t25%\t2026-10-29T18:00:00Z
    """

    private func fixtureBuckets() throws -> [UsageBucket] {
        try AntigravityUsageAdapter.parseUsage(text: fixtureText)
    }

    private func date(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: value)!
    }

    private var fixtureNow: Date {
        date("2026-10-21T00:00:00Z")
    }

    private func bucket(_ quotaID: String, in buckets: [UsageBucket]) throws -> UsageBucket {
        try XCTUnwrap(buckets.first(where: { $0.quotaID == quotaID }))
    }

    func testAntigravityFixtureParsesAllBucketsWithActualValuesAndResets() throws {
        let buckets = try fixtureBuckets()
        let expected: [(id: String, label: String, kind: UsageWindowKind, percent: Double, reset: String)] = [
            ("antigravity-gemini-models-fiveHour", "Gemini Models · 5h", .fiveHour, 0.20, "2026-10-22T17:00:00Z"),
            ("antigravity-gemini-models-weekly", "Gemini Models · 1w", .weekly, 0.40, "2026-10-29T17:00:00Z"),
            ("antigravity-claude-and-gpt-models-fiveHour", "Claude and GPT models · 5h", .fiveHour, 0.55, "2026-10-22T18:00:00Z"),
            ("antigravity-claude-and-gpt-models-weekly", "Claude and GPT models · 1w", .weekly, 0.75, "2026-10-29T18:00:00Z")
        ]

        XCTAssertEqual(buckets.count, expected.count)
        for item in expected {
            let parsed = try bucket(item.id, in: buckets)
            XCTAssertEqual(parsed.label, item.label)
            XCTAssertEqual(parsed.kind, item.kind)
            XCTAssertEqual(parsed.percentUsed ?? -1, item.percent, accuracy: 0.0001)
            XCTAssertEqual(parsed.resetsAt, date(item.reset))
        }
    }

    @MainActor
    func testAntigravityOrdersTheFourQuotasInCLIOutputAndDisplay() throws {
        let expected = [
            "Gemini Models · 5h", "Gemini Models · 1w",
            "Claude and GPT models · 5h", "Claude and GPT models · 1w"
        ]
        let otherRows = ["Gemini App", "Flow", "Colab"].map {
            "\($0)\tweekly\t10%\t2026-10-29T17:00:00Z"
        }
        let shuffled = Array(fixtureText.components(separatedBy: "\n").reversed()) + otherRows
        let parsed = try AntigravityUsageAdapter.parseUsage(text: shuffled.joined(separator: "\n"))
        XCTAssertEqual(parsed.map(\.label), expected)

        let suite = "UsageDockTests.AntigravityQuotaOrder.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(defaults: defaults)
        let native = UsageAccount(provider: .antigravity, name: "Local Login", source: .currentSession,
                                  buckets: Array(parsed.dropFirst()))
        let profile = UsageAccount(provider: .antigravity, name: "Antigravity 2", source: .profile,
                                   buckets: Array(parsed.reversed()))
        store.accounts = [native, profile]

        XCTAssertEqual(store.summary(for: .account(id: profile.id, provider: .antigravity), now: fixtureNow)
            .aggregates.map(\.label), expected)
        XCTAssertEqual(store.summary(for: .antigravity, now: fixtureNow).aggregates.map(\.label), expected)
    }

    func testAntigravityRailBucketSourcesReturnSelectedValuesAndResetDates() throws {
        let buckets = try fixtureBuckets()
        let accountID = UUID()
        let account = UsageAccount(
            id: accountID,
            provider: .antigravity,
            name: "Antigravity Session",
            source: .currentSession,
            buckets: buckets
        )
        let suiteName = "UsageDockTests.AntigravityRailValues.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        store.accounts = [account]
        let target = RailDisplayTarget.account(id: accountID, provider: .antigravity)
        let expected: [(id: String, percent: Double, reset: String)] = [
            ("antigravity-gemini-models-fiveHour", 0.20, "2026-10-22T17:00:00Z"),
            ("antigravity-gemini-models-weekly", 0.40, "2026-10-29T17:00:00Z"),
            ("antigravity-claude-and-gpt-models-fiveHour", 0.55, "2026-10-22T18:00:00Z"),
            ("antigravity-claude-and-gpt-models-weekly", 0.75, "2026-10-29T18:00:00Z")
        ]

        for item in expected {
            let source = RailQuotaSource.bucket(quotaID: item.id)
            let aggregate = try XCTUnwrap(store.railAggregate(for: target, source: source, now: fixtureNow))
            XCTAssertEqual(aggregate.quotaID, item.id)
            XCTAssertEqual(aggregate.percentUsed ?? -1, item.percent, accuracy: 0.0001)
            XCTAssertEqual(store.railDisplayPercent(for: target, source: source, now: fixtureNow) ?? -1, item.percent, accuracy: 0.0001)
            XCTAssertEqual(store.railResetDate(for: target, source: source, now: fixtureNow), date(item.reset))
            store.presentationMode = .remaining
            XCTAssertEqual(store.railDisplayPercent(for: target, source: source, now: fixtureNow) ?? -1, 1 - item.percent, accuracy: 0.0001)
            store.presentationMode = .used
        }
    }

    func testAntigravityDefaultsAndLegacyWindowSelectionStayUnchanged() throws {
        let suiteName = "UsageDockTests.AntigravityRailDefaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        let buckets = try fixtureBuckets()
        let account = UsageAccount(provider: .antigravity, name: "Antigravity", source: .currentSession, buckets: buckets)
        store.accounts = [account]
        let target = RailDisplayTarget.account(id: account.id, provider: .antigravity)

        XCTAssertEqual(store.railPercentSource(for: target), .automatic)
        XCTAssertEqual(store.railOuterRingSource(for: target), .automatic)
        XCTAssertEqual(store.railInnerRingSource(for: target), .none)
        XCTAssertEqual(store.railTimeSource(for: target), .weekly)
        XCTAssertEqual(store.railAggregate(for: target, source: .fiveHour, now: fixtureNow)?.quotaID, buckets[0].quotaID)
        XCTAssertEqual(store.railAggregate(for: target, source: .weekly, now: fixtureNow)?.quotaID, buckets[1].quotaID)
        XCTAssertEqual(store.railDisplayPercent(for: target, source: .automatic, now: fixtureNow) ?? -1, 0.75, accuracy: 0.0001)
        XCTAssertEqual(store.railResetDate(for: target, source: .automatic, now: fixtureNow), buckets[3].resetsAt)
        XCTAssertNil(store.railDisplayPercent(for: target, source: .none))
        XCTAssertNil(store.railResetDate(for: target, source: .none))
    }

    func testAntigravityRailOverridesPersistIndependentlyByAccountAndProvider() throws {
        let buckets = try fixtureBuckets()
        let firstID = UUID()
        let secondID = UUID()
        let claudeID = UUID()
        var first = UsageAccount(
            id: firstID,
            provider: .antigravity,
            name: "Antigravity A",
            source: .currentSession,
            buckets: buckets
        )
        first.railPercentSource = .bucket(quotaID: "antigravity-gemini-models-fiveHour")
        first.railOuterRingSource = .bucket(quotaID: "antigravity-gemini-models-weekly")
        first.railInnerRingSource = .bucket(quotaID: "antigravity-claude-and-gpt-models-fiveHour")
        first.railTimeSource = .bucket(quotaID: "antigravity-claude-and-gpt-models-weekly")
        let second = UsageAccount(
            id: secondID,
            provider: .antigravity,
            name: "Antigravity B",
            source: .currentSession,
            buckets: buckets
        )
        let otherProvider = UsageAccount(
            id: claudeID,
            provider: .claude,
            name: "Claude",
            source: .currentSession,
            buckets: [UsageBucket(quotaID: "claude-weekly", label: "1w", kind: .weekly, percentUsed: 0.3)]
        )
        let suiteName = "UsageDockTests.AntigravityRailOverrides.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        store.railPercentSource = .automatic
        store.railOuterRingSource = .weekly
        store.railInnerRingSource = .none
        store.railTimeSource = .fiveHour
        store.accounts = [first, second, otherProvider]

        let restored = UsageStore(defaults: defaults)
        let firstTarget = RailDisplayTarget.account(id: firstID, provider: .antigravity)
        let secondTarget = RailDisplayTarget.account(id: secondID, provider: .antigravity)
        let providerTarget = RailDisplayTarget.provider(.claude)
        XCTAssertEqual(restored.railPercentSource(for: firstTarget), .bucket(quotaID: "antigravity-gemini-models-fiveHour"))
        XCTAssertEqual(restored.railOuterRingSource(for: firstTarget), .bucket(quotaID: "antigravity-gemini-models-weekly"))
        XCTAssertEqual(restored.railInnerRingSource(for: firstTarget), .bucket(quotaID: "antigravity-claude-and-gpt-models-fiveHour"))
        XCTAssertEqual(restored.railTimeSource(for: firstTarget), .bucket(quotaID: "antigravity-claude-and-gpt-models-weekly"))
        XCTAssertEqual(restored.railPercentSource(for: secondTarget), .automatic)
        XCTAssertEqual(restored.railOuterRingSource(for: secondTarget), .weekly)
        XCTAssertEqual(restored.railInnerRingSource(for: secondTarget), .none)
        XCTAssertEqual(restored.railTimeSource(for: secondTarget), .fiveHour)
        XCTAssertEqual(restored.railPercentSource(for: providerTarget), .automatic)
        XCTAssertEqual(restored.railOuterRingSource(for: providerTarget), .weekly)
        XCTAssertEqual(restored.railInnerRingSource(for: providerTarget), .none)
        XCTAssertEqual(restored.railTimeSource(for: providerTarget), .fiveHour)
    }

    func testRailQuotaSourceKeepsLegacyRawValuesAndBucketEncoding() throws {
        let expected: [(source: RailQuotaSource, raw: String)] = [
            (.none, "none"),
            (.automatic, "automatic"),
            (.fiveHour, "fiveHour"),
            (.weekly, "weekly"),
            (.bucket(quotaID: "antigravity-claude-and-gpt-models-weekly"), "bucket:antigravity-claude-and-gpt-models-weekly")
        ]

        for item in expected {
            XCTAssertEqual(item.source.rawValue, item.raw)
            let encoded = try JSONEncoder().encode(item.source)
            XCTAssertEqual(String(data: encoded, encoding: .utf8), "\"\(item.raw)\"")
            XCTAssertEqual(try JSONDecoder().decode(RailQuotaSource.self, from: encoded), item.source)
        }
    }

    func testAntigravityOldSettingsAndAccountsWithoutOverridesRemainReadable() throws {
        let accountID = UUID()
        let legacyAccount = UsageAccount(
            id: accountID,
            provider: .antigravity,
            name: "Legacy Antigravity",
            source: .currentSession,
            buckets: [UsageBucket(quotaID: "legacy-weekly", label: "1w", kind: .weekly, percentUsed: 0.4)]
        )
        var legacyObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyAccount)) as? [String: Any]
        )
        for key in ["railPercentSource", "railOuterRingSource", "railInnerRingSource", "railTimeSource"] {
            legacyObject.removeValue(forKey: key)
        }
        let suiteName = "UsageDockTests.AntigravityLegacySettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(
            try JSONSerialization.data(withJSONObject: [legacyObject]),
            forKey: "UsageDock.accounts.v3"
        )
        defaults.set("fiveHour", forKey: "UsageDock.railPercentSource.v1")
        defaults.set("weekly", forKey: "UsageDock.railOuterRingSource.v1")
        defaults.set("none", forKey: "UsageDock.railInnerRingSource.v1")
        defaults.set("fiveHour", forKey: "UsageDock.railTimeSource.v1")

        let store = UsageStore(defaults: defaults)
        let account = try XCTUnwrap(store.accounts.first)
        XCTAssertEqual(account.id, accountID)
        XCTAssertNil(account.railPercentSource)
        XCTAssertNil(account.railOuterRingSource)
        XCTAssertNil(account.railInnerRingSource)
        XCTAssertNil(account.railTimeSource)
        let target = RailDisplayTarget.account(id: accountID, provider: .antigravity)
        XCTAssertEqual(store.railPercentSource(for: target), .fiveHour)
        XCTAssertEqual(store.railOuterRingSource(for: target), .weekly)
        XCTAssertEqual(store.railInnerRingSource(for: target), .none)
        XCTAssertEqual(store.railTimeSource(for: target), .fiveHour)
    }

    func testAntigravityBucketSelectionSurvivesRefreshUUIDRenameAndReorder() throws {
        let original = try fixtureBuckets().enumerated().map { index, bucket in
            var bucket = bucket
            bucket.id = UUID(uuidString: "00000000-0000-0000-0000-00000000000\(index + 1)")!
            return bucket
        }
        let fetched = original.reversed().map { bucket -> UsageBucket in
            var refreshed = bucket
            refreshed.id = UUID()
            refreshed.label = "Renamed \(bucket.label)"
            refreshed.percentUsed = min((bucket.percentUsed ?? 0) + 0.1, 1)
            return refreshed
        }
        let merged = UsageStore.mergeRefreshedBuckets(existing: original, fetched: fetched)
        XCTAssertEqual(merged.map(\.quotaID), original.map(\.quotaID))
        for saved in original {
            let refreshed = try XCTUnwrap(merged.first(where: { $0.quotaID == saved.quotaID }))
            XCTAssertEqual(refreshed.id, saved.id)
            XCTAssertTrue(refreshed.label.hasPrefix("Renamed "))
        }

        let selectedID = "antigravity-claude-and-gpt-models-weekly"
        let accountID = UUID()
        var account = UsageAccount(
            id: accountID,
            provider: .antigravity,
            name: "Antigravity",
            source: .currentSession,
            railPercentSource: .bucket(quotaID: selectedID),
            buckets: original
        )
        let suiteName = "UsageDockTests.AntigravityRefreshSelection.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        store.accounts = [account]
        account.buckets = merged
        store.accounts = [account]
        let target = RailDisplayTarget.account(id: accountID, provider: .antigravity)
        let aggregate = try XCTUnwrap(store.railAggregate(for: target, source: .bucket(quotaID: selectedID), now: fixtureNow))
        let selectedFetched = try XCTUnwrap(fetched.first(where: { $0.quotaID == selectedID }))
        XCTAssertEqual(store.railPercentSource(for: target), .bucket(quotaID: selectedID))
        XCTAssertEqual(aggregate.label, selectedFetched.label)
        XCTAssertEqual(aggregate.percentUsed ?? -1, selectedFetched.percentUsed ?? -1, accuracy: 0.0001)
    }

    func testAntigravityHiddenOrMissingSelectedBucketDoesNotFallbackAndRecovers() throws {
        let allBuckets = try fixtureBuckets()
        let selectedID = "antigravity-gemini-models-fiveHour"
        let weeklyID = "antigravity-gemini-models-weekly"
        let accountID = UUID()
        var account = UsageAccount(
            id: accountID,
            provider: .antigravity,
            name: "Antigravity",
            source: .currentSession,
            railPercentSource: .bucket(quotaID: selectedID),
            buckets: allBuckets
        )
        let suiteName = "UsageDockTests.AntigravityMissingSelection.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        let target = RailDisplayTarget.account(id: accountID, provider: .antigravity)

        account.buckets[account.buckets.firstIndex(where: { $0.quotaID == selectedID })!].isEnabled = false
        store.accounts = [account]
        XCTAssertNil(store.railAggregate(for: target, source: .bucket(quotaID: selectedID), now: fixtureNow))
        XCTAssertNil(store.railDisplayPercent(for: target, source: .bucket(quotaID: selectedID), now: fixtureNow))
        XCTAssertNil(store.railResetDate(for: target, source: .bucket(quotaID: selectedID), now: fixtureNow))
        XCTAssertEqual(store.railAggregate(for: target, source: .bucket(quotaID: weeklyID), now: fixtureNow)?.quotaID, weeklyID)

        account.buckets[account.buckets.firstIndex(where: { $0.quotaID == selectedID })!].isEnabled = true
        store.accounts = [account]
        XCTAssertEqual(store.railAggregate(for: target, source: .bucket(quotaID: selectedID), now: fixtureNow)?.quotaID, selectedID)

        account.buckets.removeAll(where: { $0.quotaID == selectedID })
        store.accounts = [account]
        XCTAssertNil(store.railAggregate(for: target, source: .bucket(quotaID: selectedID), now: fixtureNow))
        XCTAssertNil(store.railDisplayPercent(for: target, source: .bucket(quotaID: selectedID), now: fixtureNow))
        XCTAssertNil(store.railResetDate(for: target, source: .bucket(quotaID: selectedID), now: fixtureNow))
        let missingSelection = RailQuotaSource.bucket(quotaID: selectedID)
        XCTAssertTrue(RailQuotaSource.options(buckets: account.buckets, selection: missingSelection, allowNone: false).contains(missingSelection))

        account.buckets = allBuckets
        store.accounts = [account]
        XCTAssertEqual(store.railAggregate(for: target, source: missingSelection, now: fixtureNow)?.quotaID, selectedID)
    }

    func testAntigravityQuotaOptionsIncludeHiddenMissingAndNoDuplicates() throws {
        var buckets = try fixtureBuckets()
        var hidden = try bucket("antigravity-claude-and-gpt-models-weekly", in: buckets)
        hidden.id = UUID()
        hidden.isEnabled = false
        hidden.label = "Hidden renamed Claude and GPT models · 1w"
        buckets.append(hidden)
        let uniqueHiddenID = "antigravity-hidden-model-weekly"
        buckets.append(UsageBucket(quotaID: uniqueHiddenID, label: "Hidden model · 1w", kind: .weekly, isEnabled: false))
        let missing = RailQuotaSource.bucket(quotaID: "antigravity-removed-model-weekly")

        let options = RailQuotaSource.options(buckets: buckets, selection: missing, allowNone: false)
        let bucketIDs = options.compactMap { source -> String? in
            guard case .bucket(let quotaID) = source else { return nil }
            return quotaID
        }
        XCTAssertFalse(options.contains(.none))
        XCTAssertTrue(bucketIDs.contains(hidden.quotaID))
        XCTAssertTrue(bucketIDs.contains(uniqueHiddenID))
        XCTAssertTrue(bucketIDs.contains("antigravity-removed-model-weekly"))
        XCTAssertEqual(bucketIDs.filter { $0 == hidden.quotaID }.count, 1)
        XCTAssertEqual(Set(options).count, options.count)
        XCTAssertTrue(RailQuotaSource.options(buckets: buckets, selection: missing, allowNone: true).contains(.none))
        XCTAssertFalse(RailQuotaSource.options(buckets: buckets, selection: .some(.none), allowNone: false).contains(.none))
    }

    func testNamedQuotaSelectionAlsoWorksForOtherProvidersAndWindowKinds() throws {
        let buckets = [
            UsageBucket(quotaID: "included-credits", label: "Included credits", kind: .credits, percentUsed: 0.2),
            UsageBucket(quotaID: "extra-credits", label: "Additional credits", kind: .credits, percentUsed: 0.6)
        ]
        let selected = RailQuotaSource.bucket(quotaID: "extra-credits")
        let account = UsageAccount(
            provider: .codex,
            name: "Codex",
            source: .currentSession,
            railPercentSource: selected,
            buckets: buckets
        )
        let suiteName = "UsageDockTests.OtherProviderRailQuota.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        store.accounts = [account]
        let target = RailDisplayTarget.account(id: account.id, provider: .codex)
        XCTAssertTrue(RailQuotaSource.options(buckets: buckets, selection: nil, allowNone: false).contains(selected))
        XCTAssertEqual(store.railPercentSource(for: target), selected)
        XCTAssertEqual(store.railDisplayPercent(for: target, source: selected, now: fixtureNow) ?? -1, 0.6, accuracy: 0.0001)
    }

    func testQuotaNameWrapsInsteadOfTruncatingAtNarrowWidths() {
        func height(_ name: String, width: CGFloat) -> CGFloat {
            let view = NSHostingView(rootView: QuotaNameLabel(name: name)
                .font(.caption.weight(.medium))
                .frame(width: width))
            return view.fittingSize.height
        }

        let name = "Claude and GPT models · 1w"
        let singleLineHeight = height("5h", width: 100)
        XCTAssertGreaterThan(height(name, width: 100), singleLineHeight * 1.5)
        XCTAssertEqual(height(name, width: 400), singleLineHeight, accuracy: 1)
    }

    func testAccountEditorRendersNamedQuotasInEnglishAndJapanese() throws {
        let account = UsageAccount(
            provider: .antigravity,
            name: "Antigravity",
            source: .currentSession,
            railPercentSource: .bucket(quotaID: "antigravity-claude-and-gpt-models-fiveHour"),
            railOuterRingSource: .bucket(quotaID: "antigravity-gemini-models-weekly"),
            railInnerRingSource: .bucket(quotaID: "antigravity-claude-and-gpt-models-weekly"),
            railTimeSource: .bucket(quotaID: "antigravity-claude-and-gpt-models-weekly"),
            buckets: try fixtureBuckets()
        )

        // Match the account content area at the minimum and default settings
        // window widths, including native macOS pickers in the render.
        for width: CGFloat in [630, 670] {
            for language in ["en", "ja"] {
                let editor = AccountEditor(
                    account: .constant(account),
                    statusText: "Live",
                    presentationMode: .used,
                    canMoveUp: false,
                    canMoveDown: false,
                    supportsMultiplier: false,
                    multiplierDetectionText: nil,
                    onMoveUp: {},
                    onMoveDown: {},
                    onAutoDetectMultiplier: {},
                    onDelete: {}
                )
                let view = NSHostingView(rootView: editor
                    .environment(\.locale, Locale(identifier: language))
                    .environment(\.colorScheme, .light)
                    .frame(width: width)
                    .padding(16)
                    .background(Color(nsColor: .windowBackgroundColor)))
                view.appearance = NSAppearance(named: .aqua)
                let size = view.fittingSize
                XCTAssertEqual(size.width, width + 32, accuracy: 1)
                XCTAssertGreaterThan(size.height, 300)
                view.frame = NSRect(origin: .zero, size: size)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "AccountEditor-\(language)-\(Int(width))"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }
}

@MainActor
final class PersistenceTests: XCTestCase {
    private func loginAccount(
        provider: ProviderID,
        name: String,
        multiplier: Int? = nil,
        percent: Double = 0.4
    ) -> UsageAccount {
        UsageAccount(
            provider: provider,
            name: name,
            source: .profile,
            planMultiplier: multiplier,
            multiplierMode: multiplier == nil ? nil : .manual,
            buckets: [
                UsageBucket(
                    quotaID: "weekly",
                    label: "1w",
                    kind: .weekly,
                    percentUsed: percent,
                    resetsAt: Date().addingTimeInterval(3 * 24 * 60 * 60)
                )
            ]
        )
    }

    private func seedLoginAccounts(_ store: UsageStore) {
        store.accounts = [
            loginAccount(provider: .claude, name: "Claude Profile", multiplier: 20, percent: 0.42),
            loginAccount(provider: .codex, name: "Codex Profile", multiplier: 20, percent: 0.35)
        ]
    }

    func testSettingsWindowControllerShowMakesWindowVisible() {
        let suiteName = "UsageDockTests.SettingsWindow.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = SettingsWindowController(
            usageStore: UsageStore(defaults: defaults),
            placement: PlacementStore(defaults: defaults),
            contentView: NSView() // Window visibility is independent of settings rendering.
        )
        controller.show()
        XCTAssertTrue(controller.window?.isVisible == true)
        XCTAssertGreaterThanOrEqual(controller.window?.contentLayoutRect.width ?? 0, 1000)
        XCTAssertGreaterThanOrEqual(controller.window?.minSize.width ?? 0, 1000)
        controller.close()
    }

    func testF1725LiquidCategoryIsMergedIntoAppearance() {
        XCTAssertFalse(SettingsCategory.allCases.contains { $0.label == "Liquid" })
        XCTAssertTrue(SettingsCategory.allCases.contains { $0 == .appearance })
    }

    func testF1725BubblePreviewPolicyTracksOnlyExpandedShape() {
        XCTAssertTrue(SettingsHoverPreviewPolicy.shouldShow(category: .shape, bubbleExpanded: true))
        XCTAssertFalse(SettingsHoverPreviewPolicy.shouldShow(category: .shape, bubbleExpanded: false))
        XCTAssertFalse(SettingsHoverPreviewPolicy.shouldShow(category: .appearance, bubbleExpanded: true))
    }

    func testF1725DockBubblePreviewSelectsTopTarget() throws {
        let suiteName = "UsageDockTests.DockBubblePreview.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        seedLoginAccounts(store)
        let expected = try XCTUnwrap(store.railTargets().first)

        XCTAssertEqual(
            DockPanelController.settingsPreviewTarget(from: store.railTargets()),
            expected
        )
    }

    func testF1725SettingsCloseStopsBubblePreview() {
        let suiteName = "UsageDockTests.SettingsPreviewClose.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        store.settingsBubblePreviewRequested = true
        let controller = SettingsWindowController(
            usageStore: store,
            placement: PlacementStore(defaults: defaults),
            contentView: NSView() // This test exercises the close event, without rendering SwiftUI.
        )

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertFalse(store.settingsBubblePreviewRequested)
        controller.close()
    }

    func testPlacementPersistsLeftAndRight() {
        let suiteName = "UsageDockTests.Placement.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = PlacementStore(defaults: defaults)
        XCTAssertEqual(first.edge, .right)
        first.edge = .left
        XCTAssertEqual(PlacementStore(defaults: defaults).edge, .left)
        first.edge = .right
        XCTAssertEqual(PlacementStore(defaults: defaults).edge, .right)
    }

    func testRailDisplayPreferencesPersistAndClamp() {
        let suiteName = "UsageDockTests.RailDisplay.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        store.railScale = 0.1
        store.railItemSpacing = 17
        store.railVerticalPosition = 0.64
        store.railShowPercent = false
        store.railShowRing = false
        store.railShowMultiplier = false
        store.railHoverEnabled = false

        XCTAssertEqual(store.railScale, 0.45, accuracy: 0.0001)
        let restored = UsageStore(defaults: defaults)
        XCTAssertEqual(restored.railScale, 0.45, accuracy: 0.0001)
        XCTAssertEqual(restored.railItemSpacing, 17, accuracy: 0.0001)
        XCTAssertEqual(restored.railVerticalPosition, 0.64, accuracy: 0.0001)
        XCTAssertFalse(restored.railShowPercent)
        XCTAssertFalse(restored.railShowRing)
        XCTAssertFalse(restored.railShowMultiplier)
        XCTAssertFalse(restored.railHoverEnabled)
    }

    func testF1718HorizontalSafeInsetAllowsNearEdgePlacement() {
        XCTAssertEqual(RailMetrics.minimumSafeHorizontalInset(showRing: true, iconSize: 24), 2, accuracy: 0.0001)
        XCTAssertEqual(RailMetrics.minimumSafeHorizontalInset(showRing: false, iconSize: 24), 1, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(RailMetrics.minimumSafeHorizontalInset(showRing: true, iconSize: 44), 4)

        let narrow = RailMetrics.clampedHorizontalLayout(
            availableWidth: 78,
            scale: 1,
            showRing: true,
            showMultiplier: false,
            iconSize: 24,
            titleWidth: 66,
            timeWidth: 72,
            desiredScreenInset: 0,
            desiredWindowInset: 0,
            screenEdgeAmount: 0,
            stretch: 0,
            neck: 0,
            detach: 0
        )
        XCTAssertGreaterThanOrEqual(narrow.screenInset, 2)
        XCTAssertGreaterThanOrEqual(narrow.windowInset, 2)
    }

    func testAccountSpecificAccentPersistsForSameProvider() {
        let suiteName = "UsageDockTests.AccountAccent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        store.accounts = [
            loginAccount(provider: .codex, name: "Codex A", multiplier: 20, percent: 0.3),
            loginAccount(provider: .codex, name: "Codex B", multiplier: 20, percent: 0.6)
        ]
        let ids = store.accounts.filter { $0.provider == .codex }.map(\.id)
        XCTAssertGreaterThanOrEqual(ids.count, 2)
        store.setAccountAccent("#FF0000", accountID: ids[0])
        store.setAccountAccent("#00FF00", accountID: ids[1])

        let restored = UsageStore(defaults: defaults)
        XCTAssertEqual(restored.accounts.first(where: { $0.id == ids[0] })?.accentHex, "#FF0000")
        XCTAssertEqual(restored.accounts.first(where: { $0.id == ids[1] })?.accentHex, "#00FF00")
    }

    func testLoginAccountRemovePersists() {
        let suiteName = "UsageDockTests.Accounts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        XCTAssertTrue(store.accounts.isEmpty)

        let added = loginAccount(provider: .codex, name: "Codex Profile", multiplier: 20)
        store.accounts.append(added)
        XCTAssertTrue(UsageStore(defaults: defaults).accounts.contains { $0.id == added.id })

        store.removeAccount(id: added.id)
        XCTAssertFalse(UsageStore(defaults: defaults).accounts.contains { $0.id == added.id })
    }

    func testMultiplierNormalAndFusionModes() {
        let suiteName = "UsageDockTests.Multiplier.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        store.accounts = [
            loginAccount(provider: .codex, name: "Codex A", multiplier: 20, percent: 0.3),
            loginAccount(provider: .codex, name: "Codex B", multiplier: 20, percent: 0.5)
        ]
        XCTAssertEqual(store.displayMultiplier(for: .codex), 20)

        store.setFusionEnabled(true, for: .codex)
        XCTAssertEqual(store.displayMultiplier(for: .codex), 40)
        XCTAssertTrue(UsageStore(defaults: defaults).fusionEnabled(for: .codex))
    }

    func testMigrationPreservesPersistedAccountsWithoutInjectingDefaults() throws {
        let suiteName = "UsageDockTests.Migration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let current = UsageAccount(provider: .codex, name: "Current Session", source: .currentSession, buckets: [])
        let unsupported = UsageAccount(provider: .kimi, name: "Old Record", source: .legacyUnsupported, buckets: [])
        defaults.set(try JSONEncoder().encode([current, unsupported]), forKey: "UsageDock.accounts.v3")

        let store = UsageStore(defaults: defaults)
        XCTAssertEqual(store.accounts, [current])
        XCTAssertEqual(store.accounts.count, 1)
    }

    func testF17RefreshPreservesDisabledBucketByQuotaIDAndOrder() throws {
        let sparkID = UUID()
        let existing = [
            UsageBucket(id: sparkID, quotaID: "codex-spark-18000", label: "Spark 5h", kind: .fiveHour, percentUsed: 0.9, isEnabled: false),
            UsageBucket(quotaID: "codex-general-604800", label: "1w", kind: .weekly, percentUsed: 0.4, isEnabled: true)
        ]
        let fetched = [
            UsageBucket(quotaID: "codex-general-604800", label: "1w", kind: .weekly, percentUsed: 0.12),
            UsageBucket(quotaID: "codex-spark-18000", label: "Spark 5h", kind: .fiveHour, percentUsed: 0.21),
            UsageBucket(quotaID: "codex-spark-604800", label: "Spark 1w", kind: .weekly, percentUsed: 0.33)
        ]

        let merged = UsageStore.mergeRefreshedBuckets(existing: existing, fetched: fetched)
        XCTAssertEqual(merged.map(\.quotaID), ["codex-spark-18000", "codex-general-604800", "codex-spark-604800"])
        let spark = try XCTUnwrap(merged.first(where: { $0.quotaID == "codex-spark-18000" }))
        XCTAssertFalse(spark.isEnabled)
        XCTAssertEqual(spark.id, sparkID)
        XCTAssertEqual(spark.resolvedPercentUsed ?? -1, 0.21, accuracy: 0.0001)
        XCTAssertTrue(merged.last?.isEnabled == true)
    }

    func testF1718RailSettingsPersistWithoutChangingAccountPayload() throws {
        let suiteName = "UsageDockTests.F1718Settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        let originalAccounts = store.accounts
        store.railScreenEdgeShape = 0.6
        store.railScreenEdgeCurvature = -0.72
        store.railInnerShape = -0.25
        store.railInnerPaddingY = 13
        store.railScreenInnerPadding = 11
        store.railWindowInnerPadding = 17
        store.railMaterialMode = .waterdrop
        store.railEdgeStyle = .soft
        store.railEdgeWidth = 1.5
        store.railGlowRadius = 14
        store.railBorderColorMode = .custom
        store.railBorderCustomHex = "#ABCDEF"
        store.railIconSize = 29
        store.railPercentFontSize = 13.5
        store.railTitleWidth = 92
        store.railTimeWidth = 84
        store.railShowTitle = false

        let restored = UsageStore(defaults: defaults)
        XCTAssertEqual(restored.accounts, originalAccounts)
        XCTAssertEqual(restored.railScreenEdgeShape, 0.6, accuracy: 0.0001)
        XCTAssertEqual(restored.railScreenEdgeCurvature, -0.72, accuracy: 0.0001)
        XCTAssertEqual(restored.railInnerShape, -0.25, accuracy: 0.0001)
        XCTAssertEqual(restored.railInnerPaddingY, 13, accuracy: 0.0001)
        XCTAssertEqual(restored.railScreenInnerPadding, 11, accuracy: 0.0001)
        XCTAssertEqual(restored.railWindowInnerPadding, 17, accuracy: 0.0001)
        XCTAssertEqual(restored.railMaterialMode, .waterdrop)
        XCTAssertEqual(restored.railEdgeStyle, .soft)
        XCTAssertEqual(restored.railEdgeWidth, 1.5, accuracy: 0.0001)
        XCTAssertEqual(restored.railGlowRadius, 14, accuracy: 0.0001)
        XCTAssertEqual(restored.railBorderColorMode, .custom)
        XCTAssertEqual(restored.railBorderCustomHex, "#ABCDEF")
        XCTAssertEqual(restored.railIconSize, 29, accuracy: 0.0001)
        XCTAssertEqual(restored.railPercentFontSize, 13.5, accuracy: 0.0001)
        XCTAssertEqual(restored.railTitleWidth, 92, accuracy: 0.0001)
        XCTAssertEqual(restored.railTimeWidth, 84, accuracy: 0.0001)
        XCTAssertFalse(restored.railShowTitle)
    }

    func testF1724DropletsDefaultOnAndPersistWithoutChangingAccounts() {
        let suiteName = "UsageDockTests.F1724Droplets.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        let originalAccounts = store.accounts
        XCTAssertTrue(store.railDropletsEnabled)

        store.railDropletsEnabled = false
        let restored = UsageStore(defaults: defaults)
        XCTAssertFalse(restored.railDropletsEnabled)
        XCTAssertEqual(restored.accounts, originalAccounts)
    }

    func testF1724DisplayAccountReferencesClampToThreeAndCleanDeletedAccount() throws {
        let suiteName = "UsageDockTests.F1724DisplayAccounts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let persisted = (0..<4).map { index in
            UsageAccount(
                provider: index.isMultiple(of: 2) ? .codex : .claude,
                name: "Profile \(index + 1)",
                source: .profile,
                buckets: [UsageBucket(quotaID: "weekly-\(index)", label: "1w", kind: .weekly, percentUsed: 0.2)]
            )
        }
        defaults.set(try JSONEncoder().encode(persisted), forKey: "UsageDock.accounts.v3")
        defaults.set(
            persisted.map { $0.id.uuidString } + [persisted[0].id.uuidString],
            forKey: "UsageDock.displayAccountIDs.v1"
        )
        defaults.set(persisted[1].id.uuidString, forKey: "UsageDock.activeDisplayAccountID.v1")

        let store = UsageStore(defaults: defaults)
        XCTAssertEqual(store.accounts, persisted)
        XCTAssertEqual(store.displayAccountIDs, Array(persisted.prefix(3).map(\.id)))
        XCTAssertEqual(store.activeDisplayAccountID, persisted[1].id)
        XCTAssertEqual(store.displayAccountCandidates().map(\.id), Array(persisted.prefix(3).map(\.id)))

        store.removeAccount(id: persisted[1].id)
        let restored = UsageStore(defaults: defaults)
        XCTAssertFalse(restored.displayAccountIDs.contains(persisted[1].id))
        XCTAssertEqual(restored.activeDisplayAccountID, persisted[0].id)
        XCTAssertFalse(restored.accounts.contains { $0.id == persisted[1].id })
    }

    func testF1727MenuBarSelectionPersistsIndependentlyFromRailDisplaySelection() throws {
        let suiteName = "UsageDockTests.F1727MenuBarIndependent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let railAccount = UsageAccount(
            provider: .claude,
            name: "Rail Profile",
            source: .profile,
            buckets: [UsageBucket(quotaID: "weekly-rail", label: "1w", kind: .weekly, percentUsed: 0.31)]
        )
        let menuAccount = UsageAccount(
            provider: .codex,
            name: "Menu Profile",
            source: .profile,
            buckets: [UsageBucket(quotaID: "weekly-menu", label: "1w", kind: .weekly, percentUsed: 0.72)]
        )
        defaults.set(try JSONEncoder().encode([railAccount, menuAccount]), forKey: "UsageDock.accounts.v3")
        defaults.set([railAccount.id.uuidString], forKey: "UsageDock.displayAccountIDs.v1")
        defaults.set([menuAccount.id.uuidString], forKey: "UsageDock.menuBarAccountIDs.v1")

        let store = UsageStore(defaults: defaults)
        XCTAssertEqual(store.displayAccountIDs, [railAccount.id])
        XCTAssertEqual(store.menuBarAccountIDs, [menuAccount.id])

        store.setMenuBarAccountSelected(railAccount.id, enabled: true)
        store.menuBarShowRing = false
        store.menuBarShowPercentage = true
        let restored = UsageStore(defaults: defaults)
        XCTAssertEqual(restored.displayAccountIDs, [railAccount.id])
        XCTAssertEqual(restored.menuBarAccountIDs, [menuAccount.id, railAccount.id])
        XCTAssertFalse(restored.menuBarShowRing)
        XCTAssertTrue(restored.menuBarShowPercentage)
    }

    func testF1727MenuBarSelectionCleansDeletedAccount() throws {
        let suiteName = "UsageDockTests.F1727MenuBarDelete.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let account = UsageAccount(
            provider: .claude,
            name: "Menu Profile",
            source: .profile,
            buckets: [UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly, percentUsed: 0.44)]
        )
        defaults.set(try JSONEncoder().encode([account]), forKey: "UsageDock.accounts.v3")
        defaults.set([account.id.uuidString], forKey: "UsageDock.menuBarAccountIDs.v1")

        let store = UsageStore(defaults: defaults)
        XCTAssertEqual(store.menuBarAccountIDs, [account.id])
        store.removeAccount(id: account.id)

        let restored = UsageStore(defaults: defaults)
        XCTAssertTrue(restored.menuBarAccountIDs.isEmpty)
        XCTAssertTrue(restored.menuBarUsageItems().isEmpty)
    }

    func testF1727MenuBarUnavailableUsageFallsBackWithoutStalePercent() throws {
        let suiteName = "UsageDockTests.F1727MenuBarUnavailable.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let account = UsageAccount(
            provider: .codex,
            name: "Expired Later",
            source: .profile,
            accentHex: "#22AAFF",
            buckets: [UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly, percentUsed: 0.92)]
        )
        defaults.set(try JSONEncoder().encode([account]), forKey: "UsageDock.accounts.v3")
        defaults.set([account.id.uuidString], forKey: "UsageDock.menuBarAccountIDs.v1")

        let store = UsageStore(defaults: defaults)
        let item = try XCTUnwrap(store.menuBarUsageItems().first)
        XCTAssertEqual(item.id, account.id)
        XCTAssertEqual(item.authenticationState, .checking)
        XCTAssertNil(item.percent)
        XCTAssertEqual(item.accentHex, "#22AAFF")
    }

    func testF1724AuthInvalidDisplayAccountNeverUsesPersistedStaleUsage() throws {
        let suiteName = "UsageDockTests.F1724AuthInvalid.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let account = UsageAccount(
            provider: .codex,
            name: "Saved Profile",
            source: .profile,
            buckets: [UsageBucket(quotaID: "weekly", label: "1w", kind: .weekly, percentUsed: 0.92)]
        )
        defaults.set(try JSONEncoder().encode([account]), forKey: "UsageDock.accounts.v3")
        defaults.set([account.id.uuidString], forKey: "UsageDock.displayAccountIDs.v1")
        defaults.set(account.id.uuidString, forKey: "UsageDock.activeDisplayAccountID.v1")

        let store = UsageStore(defaults: defaults)
        XCTAssertEqual(store.displayAuthenticationState(for: account), .checking)
        XCTAssertTrue(store.railTargets().isEmpty)
        XCTAssertEqual(DisplayAccountPolicy.authenticationState(account: account, refreshState: .live(Date())), .valid)
        XCTAssertEqual(DisplayAccountPolicy.authenticationState(account: account, refreshState: .failed("expired")), .required)
        XCTAssertEqual(
            DisplayAccountPolicy.authenticationState(
                account: UsageAccount(provider: .codex, name: "Old Record", source: .legacyUnsupported, buckets: account.buckets),
                refreshState: .live(Date())
            ),
            .required
        )
    }

    func testF1718LegacyPaddingMigratesWithoutRewritingLegacyKeys() {
        let suiteName = "UsageDockTests.F1718Migration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(7.0, forKey: "UsageDock.railTopPadding.v1")
        defaults.set(19.0, forKey: "UsageDock.railBottomPadding.v1")
        defaults.set(11.0, forKey: "UsageDock.railIconEdgeInset.v1")

        let store = UsageStore(defaults: defaults)
        XCTAssertEqual(store.railInnerPaddingY, 13, accuracy: 0.0001)
        XCTAssertEqual(store.railScreenInnerPadding, 11, accuracy: 0.0001)
        XCTAssertEqual(store.railWindowInnerPadding, 0, accuracy: 0.0001)
        XCTAssertEqual(defaults.double(forKey: "UsageDock.railTopPadding.v1"), 7, accuracy: 0.0001)
        XCTAssertEqual(defaults.double(forKey: "UsageDock.railBottomPadding.v1"), 19, accuracy: 0.0001)
        XCTAssertEqual(defaults.double(forKey: "UsageDock.railIconEdgeInset.v1"), 11, accuracy: 0.0001)
    }

    func testF1718SharedVerticalPaddingChangesBothEndsEqually() {
        let compact = RailMetrics.contentHeight(
            entryCount: 3,
            scale: 1,
            itemSpacing: 8,
            innerPaddingY: 0,
            showRing: true,
            showPercent: true
        )
        let padded = RailMetrics.contentHeight(
            entryCount: 3,
            scale: 1,
            itemSpacing: 8,
            innerPaddingY: 12,
            showRing: true,
            showPercent: true
        )
        XCTAssertEqual(padded - compact, 24, accuracy: 0.0001)
        XCTAssertGreaterThan(RailMetrics.borderRenderPadding(scale: 1, edgeStyle: .glass, edgeWidth: 2.6), 3)
        XCTAssertGreaterThan(
            RailMetrics.borderRenderPadding(scale: 1, edgeStyle: .neon, edgeWidth: 2.6, glowRadius: 12),
            RailMetrics.borderRenderPadding(scale: 1, edgeStyle: .neon, edgeWidth: 2.6, glowRadius: 0)
        )
        XCTAssertLessThanOrEqual(
            RailMetrics.borderRenderPadding(scale: 1, edgeStyle: .neon, edgeWidth: 2.6, glowRadius: 24),
            16
        )
    }

    func testF1718HorizontalInsetsClampInsideAvailableRailWidth() {
        let availableWidth: CGFloat = 90
        let layout = RailMetrics.clampedHorizontalLayout(
            availableWidth: availableWidth,
            scale: 1,
            showRing: true,
            showMultiplier: true,
            iconSize: 24,
            titleWidth: 66,
            timeWidth: 72,
            desiredScreenInset: 40,
            desiredWindowInset: 40,
            screenEdgeAmount: 1,
            stretch: 1.2,
            neck: 1,
            detach: 1
        )
        let contentWidth = RailMetrics.contentWidth(
            showRing: true,
            showMultiplier: true,
            iconSize: 24,
            titleWidth: 66,
            timeWidth: 72
        ) * layout.contentScaleX
        XCTAssertGreaterThanOrEqual(layout.screenInset, 0)
        XCTAssertGreaterThanOrEqual(layout.windowInset, 0)
        XCTAssertGreaterThanOrEqual(layout.contentScaleX, 0.50)
        XCTAssertLessThanOrEqual(layout.contentScaleX, 1)
        XCTAssertLessThanOrEqual(layout.screenInset + contentWidth + layout.windowInset, availableWidth + 0.001)
    }

    func testF17TimerFallsBackToMinutesUnderOneHour() {
        let suiteName = "UsageDockTests.F17Timer.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        store.railShowHours = false
        store.railShowMinutes = false
        store.railAutoHideZeroDays = true
        store.railAutoHideZeroHours = true
        store.railMinuteDigits = .one

        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(store.railRemainingTimeText(until: now.addingTimeInterval(23 * 60), now: now), "23m")
    }

    func testF16PerAccountRailSourcesPersistAndOverrideGlobal() throws {
        let suiteName = "UsageDockTests.F16RailSources.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        store.accounts = [
            loginAccount(provider: .codex, name: "Codex Profile", multiplier: 20, percent: 0.35),
            loginAccount(provider: .kimi, name: "Kimi Profile", percent: 0.55)
        ]
        let codexID = try XCTUnwrap(store.accounts.first(where: { $0.provider == .codex })?.id)
        let kimiID = try XCTUnwrap(store.accounts.first(where: { $0.provider == .kimi })?.id)
        let codexIndex = try XCTUnwrap(store.accounts.firstIndex(where: { $0.id == codexID }))
        let kimiIndex = try XCTUnwrap(store.accounts.firstIndex(where: { $0.id == kimiID }))
        store.accounts[codexIndex].railPercentSource = .weekly
        store.accounts[codexIndex].railOuterRingSource = .weekly
        store.accounts[kimiIndex].railPercentSource = .fiveHour
        store.accounts[kimiIndex].railOuterRingSource = .fiveHour
        store.railPercentSource = .automatic

        let restored = UsageStore(defaults: defaults)
        XCTAssertEqual(restored.railPercentSource(for: .account(id: codexID, provider: .codex)), .weekly)
        XCTAssertEqual(restored.railOuterRingSource(for: .account(id: codexID, provider: .codex)), .weekly)
        XCTAssertEqual(restored.railPercentSource(for: .account(id: kimiID, provider: .kimi)), .fiveHour)
        XCTAssertEqual(restored.railOuterRingSource(for: .account(id: kimiID, provider: .kimi)), .fiveHour)
    }

    func testF15EmptyProvidersAreNotRailTargets() {
        let suiteName = "UsageDockTests.F15Empty.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        seedLoginAccounts(store)
        let providers = Set(store.railTargets().map(\.provider))
        XCTAssertEqual(providers, Set([.claude, .codex]))
        XCTAssertFalse(providers.contains(.antigravity))
        XCTAssertFalse(providers.contains(.cursor))
        XCTAssertFalse(providers.contains(.grok))
    }

    func testF15AppearancePersists() {
        let suiteName = "UsageDockTests.F15Appearance.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        store.theme = .transparentFloating
        store.resetTimeDisplayMode = .both
        store.railBackgroundOpacity = 0
        store.railCornerRadius = 36
        store.railScallopDepth = 30
        let restored = UsageStore(defaults: defaults)
        XCTAssertEqual(restored.theme, .transparentFloating)
        XCTAssertEqual(restored.resetTimeDisplayMode, .both)
        XCTAssertEqual(restored.railBackgroundOpacity, 0, accuracy: 0.0001)
        XCTAssertEqual(restored.railCornerRadius, 36, accuracy: 0.0001)
        XCTAssertEqual(restored.railScallopDepth, 30, accuracy: 0.0001)
    }

    func testF15ProviderAndAccountWebURLResolution() {
        let suiteName = "UsageDockTests.F15URL.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UsageStore(defaults: defaults)
        seedLoginAccounts(store)
        store.setProviderWebURL("https://chatgpt.com/", for: .codex)
        let codex = try! XCTUnwrap(store.accounts.first(where: { $0.provider == .codex }))
        XCTAssertEqual(store.webURL(for: .account(id: codex.id, provider: .codex))?.host, "chatgpt.com")

        let index = store.accounts.firstIndex(where: { $0.id == codex.id })!
        store.accounts[index].webURL = "https://example.com/custom"
        XCTAssertEqual(store.webURL(for: .account(id: codex.id, provider: .codex))?.absoluteString, "https://example.com/custom")
        XCTAssertEqual(UsageStore(defaults: defaults).providerWebURL(for: .codex), "https://chatgpt.com/")
    }
}

final class LiveUsageAdapterParsingTests: XCTestCase {
    func testF16AntigravityCLIUsageParsesWeeklyAndFiveHourGroups() throws {
        let text = """
        Gemini Models\tWeekly Limit Remaining\t70%\t2026-09-05T16:51:26Z
        Gemini Models\tFive Hour Limit Remaining\t40%\t2026-08-29T21:51:26Z
        Claude and GPT models\tWeekly Limit Remaining\t80%\t2026-09-05T16:51:26Z
        Claude and GPT models\tFive Hour Limit Remaining\t55%\t2026-08-29T21:51:26Z
        """

        let buckets = try AntigravityUsageAdapter.parseUsage(text: text)
        XCTAssertEqual(buckets.count, 4)
        let geminiWeekly = try XCTUnwrap(buckets.first(where: { $0.model == "Gemini Models" && $0.kind == .weekly }))
        let geminiFiveHour = try XCTUnwrap(buckets.first(where: { $0.model == "Gemini Models" && $0.kind == .fiveHour }))
        XCTAssertEqual(geminiWeekly.resolvedPercentUsed ?? -1, 0.30, accuracy: 0.0001)
        XCTAssertEqual(geminiFiveHour.resolvedPercentUsed ?? -1, 0.60, accuracy: 0.0001)
        XCTAssertNotNil(geminiWeekly.resetsAt)
        XCTAssertNotNil(geminiFiveHour.resetsAt)
    }

    func testClaudeLegacyUsageParsesSessionWeeklyAndModelWindow() throws {
        let data = try jsonData([
            "five_hour": ["utilization": 53.0, "resets_at": "2026-08-29T01:00:00Z"],
            "seven_day": ["utilization": 21.0, "resets_at": "2026-09-02T01:00:00Z"],
            "seven_day_fable": ["utilization": 7.0, "resets_at": "2026-09-02T01:00:00Z"]
        ])

        let buckets = try ClaudeUsageAdapter.parseUsage(data: data)
        XCTAssertEqual(buckets.count, 3)
        XCTAssertEqual(buckets.first(where: { $0.kind == .fiveHour })?.resolvedPercentUsed ?? -1, 0.53, accuracy: 0.0001)
        XCTAssertEqual(buckets.first(where: { $0.kind == .weekly })?.resolvedPercentUsed ?? -1, 0.21, accuracy: 0.0001)
        let fable = try XCTUnwrap(buckets.first(where: { $0.model == "Fable" }))
        XCTAssertEqual(fable.kind, .modelSpecific)
        XCTAssertEqual(fable.resolvedPercentUsed ?? -1, 0.07, accuracy: 0.0001)
    }

    func testClaudeLimitsArrayParsesScopedModel() throws {
        let data = try jsonData([
            "limits": [
                ["kind": "session", "group": "session", "percent": 44.0, "resets_at": "2026-08-29T01:00:00Z"],
                ["kind": "weekly_all", "group": "weekly", "percent": 12.0, "resets_at": "2026-09-02T01:00:00Z"],
                [
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "percent": 28.0,
                    "resets_at": "2026-09-02T01:00:00Z",
                    "scope": ["model": ["display_name": "Fable"]]
                ]
            ]
        ])

        let buckets = try ClaudeUsageAdapter.parseUsage(data: data)
        XCTAssertEqual(buckets.count, 3)
        XCTAssertEqual(buckets.first(where: { $0.kind == .fiveHour })?.label, "5h")
        XCTAssertEqual(buckets.first(where: { $0.kind == .weekly })?.label, "1w")
        XCTAssertEqual(buckets.first(where: { $0.kind == .fiveHour })?.resolvedPercentUsed ?? -1, 0.44, accuracy: 0.0001)
        XCTAssertEqual(buckets.first(where: { $0.kind == .weekly })?.resolvedPercentUsed ?? -1, 0.12, accuracy: 0.0001)
        XCTAssertEqual(buckets.first(where: { $0.model == "Fable" })?.resolvedPercentUsed ?? -1, 0.28, accuracy: 0.0001)
    }

    func testClaudeUltraLegacyUsageParsesWeeklyAndFableWithoutFiveHour() throws {
        let payloads: [[String: Any]] = [
            [
                "seven_day": ["utilization": 21.0, "resets_at": "2026-11-18T01:00:00Z"],
                "seven_day_fable": ["utilization": 7.0, "resets_at": "2026-11-17T01:00:00Z"]
            ],
            // Ultra may report the windows it does not have as null.
            [
                "five_hour": NSNull(),
                "seven_day": ["utilization": 21.0, "resets_at": "2026-11-18T01:00:00Z"],
                "seven_day_fable": ["utilization": 7.0, "resets_at": "2026-11-17T01:00:00Z"],
                "seven_day_opus": NSNull()
            ]
        ]

        for payload in payloads {
            let buckets = try ClaudeUsageAdapter.parseUsage(data: jsonData(payload))
            XCTAssertEqual(buckets.count, 2)
            XCTAssertFalse(buckets.contains { $0.kind == .fiveHour })

            let weekly = try XCTUnwrap(buckets.first(where: { $0.kind == .weekly }))
            XCTAssertEqual(weekly.label, "1w")
            XCTAssertEqual(weekly.resolvedPercentUsed ?? -1, 0.21, accuracy: 0.0001)
            XCTAssertEqual(weekly.resetsAt, ISO8601DateFormatter().date(from: "2026-11-18T01:00:00Z"))

            let fable = try XCTUnwrap(buckets.first(where: { $0.model == "Fable" }))
            XCTAssertEqual(fable.kind, .modelSpecific)
            XCTAssertEqual(fable.label, "Fable")
            XCTAssertEqual(fable.resolvedPercentUsed ?? -1, 0.07, accuracy: 0.0001)
            XCTAssertEqual(fable.resetsAt, ISO8601DateFormatter().date(from: "2026-11-17T01:00:00Z"))
        }
    }

    func testClaudeUltraLimitsArrayParsesWeeklyAndScopedFableWithoutSession() throws {
        let data = try jsonData([
            "limits": [
                ["kind": "weekly", "group": "weekly", "percent": 21.0, "resets_at": "2026-11-18T01:00:00Z"],
                [
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "percent": 7.0,
                    "resets_at": "2026-11-17T01:00:00Z",
                    "scope": ["model": ["display_name": "Fable"]]
                ]
            ]
        ])

        let buckets = try ClaudeUsageAdapter.parseUsage(data: data)
        XCTAssertEqual(buckets.count, 2)
        XCTAssertFalse(buckets.contains { $0.kind == .fiveHour })

        let weekly = try XCTUnwrap(buckets.first(where: { $0.kind == .weekly }))
        XCTAssertEqual(weekly.label, "1w")
        XCTAssertEqual(weekly.resolvedPercentUsed ?? -1, 0.21, accuracy: 0.0001)

        let fable = try XCTUnwrap(buckets.first(where: { $0.model == "Fable" }))
        XCTAssertEqual(fable.kind, .modelSpecific)
        XCTAssertEqual(fable.resolvedPercentUsed ?? -1, 0.07, accuracy: 0.0001)
        XCTAssertNotEqual(fable.quotaID, weekly.quotaID)
    }

    func testClaudeLimitsPercentAlwaysUsesZeroToHundredScale() throws {
        let cases: [(raw: Double, expected: Double)] = [
            (1, 0.01), (0, 0), (13, 0.13), (100, 1), (0.5, 0.005), (150, 1), (-1, 0)
        ]
        for (raw, expected) in cases {
            for value in [raw, String(raw)] as [Any] {
                let data = try jsonData(["limits": [["kind": "session", "percent": value]]])
                let buckets = try ClaudeUsageAdapter.parseUsage(data: data)
                XCTAssertEqual(buckets.count, 1)
                XCTAssertEqual(try XCTUnwrap(buckets.first?.percentUsed), expected, accuracy: 0.000001,
                               "limits percent \(value)")
            }
        }
    }

    func testClaudeLegacyUtilizationAlwaysUsesZeroToHundredScale() throws {
        let cases: [(raw: Double, expected: Double)] = [
            (1, 0.01), (0, 0), (13, 0.13), (100, 1), (0.5, 0.005), (150, 1), (-1, 0)
        ]
        for key in ["five_hour", "seven_day", "seven_day_fable"] {
            for (raw, expected) in cases {
                for value in [raw, String(raw)] as [Any] {
                    let data = try jsonData([key: ["utilization": value]])
                    let buckets = try ClaudeUsageAdapter.parseUsage(data: data)
                    XCTAssertEqual(buckets.count, 1)
                    XCTAssertEqual(try XCTUnwrap(buckets.first?.percentUsed), expected, accuracy: 0.000001,
                                   "\(key) utilization \(value)")
                }
            }
        }
    }

    func testKimiUsageParsesWeeklyFiveHourAndExtraUsage() throws {
        let data = try jsonData([
            "usage": [
                "used": "25",
                "limit": "100",
                "resetTime": "2026-09-01T00:00:00Z"
            ],
            "limits": [
                [
                    "name": "rolling-five-hour",
                    "used": "20",
                    "limit": "100",
                    "reset_at": "2026-08-29T18:00:00Z",
                    "window": [
                        "duration": 300,
                        "timeUnit": "TIME_UNIT_MINUTE"
                    ]
                ]
            ],
            "usages": [
                "limit_5h": [
                    "used_ratio": 0.12,
                    "reset_time": "2026-08-29T18:00:00Z"
                ],
                "limit_7d": [
                    "used_ratio": 0.0001,
                    "reset_time": "2026-09-05T00:00:00Z"
                ]
            ],
            "extra_usage": [
                "monthly_used_cents": 150,
                "monthly_charge_limit_cents": 1000,
                "currency": "USD"
            ]
        ])

        let buckets = try KimiUsageAdapter.parseUsage(data: data)
        let weekly = try XCTUnwrap(buckets.first(where: { $0.kind == .weekly }))
        XCTAssertEqual(weekly.quotaID, "kimi-weekly")
        XCTAssertEqual(weekly.label, "1w Code")
        XCTAssertEqual(weekly.resolvedPercentUsed ?? -1, 0.0001, accuracy: 0.000001)
        XCTAssertEqual(weekly.resetsAt?.timeIntervalSince1970 ?? -1, 1_788_566_400, accuracy: 0.001)

        let fiveHour = try XCTUnwrap(buckets.first(where: { $0.kind == .fiveHour }))
        XCTAssertEqual(fiveHour.quotaID, "kimi-300")
        XCTAssertEqual(fiveHour.label, "5h Code")
        XCTAssertEqual(fiveHour.resolvedPercentUsed ?? -1, 0.12, accuracy: 0.0001)
        XCTAssertEqual(fiveHour.resetsAt?.timeIntervalSince1970 ?? -1, 1_788_026_400, accuracy: 0.001)

        let extra = try XCTUnwrap(buckets.first(where: { $0.kind == .credits }))
        XCTAssertEqual(extra.resolvedPercentUsed ?? -1, 0.15, accuracy: 0.0001)
    }

    func testKimiUsageLegacyRowsKeepStableCodeQuotaIDsAndLabels() throws {
        let data = try jsonData([
            "usage": [
                "used": "25",
                "limit": "100",
                "resetTime": "2026-09-01T00:00:00Z"
            ],
            "limits": [[
                "name": "rolling-five-hour",
                "used": "20",
                "limit": "100",
                "reset_at": "2026-08-29T18:00:00Z",
                "window": [
                    "duration": 300,
                    "timeUnit": "TIME_UNIT_MINUTE"
                ]
            ]]
        ])

        let buckets = try KimiUsageAdapter.parseUsage(data: data)
        let weekly = try XCTUnwrap(buckets.first(where: { $0.kind == .weekly }))
        XCTAssertEqual(weekly.quotaID, "kimi-weekly")
        XCTAssertEqual(weekly.label, "1w Code")
        XCTAssertEqual(weekly.resolvedPercentUsed ?? -1, 0.25, accuracy: 0.0001)

        let fiveHour = try XCTUnwrap(buckets.first(where: { $0.kind == .fiveHour }))
        XCTAssertEqual(fiveHour.quotaID, "kimi-300")
        XCTAssertEqual(fiveHour.label, "5h Code")
        XCTAssertEqual(fiveHour.resolvedPercentUsed ?? -1, 0.20, accuracy: 0.0001)
    }

    func testKimiSubscriptionParsesPlanWideTotalRatiosAndFractionalReset() throws {
        let reset = "2026-11-07T15:51:00.685263Z"
        for ratio in [0.0289, 0.029, 0.0] {
            let data = try jsonData([
                "balances": [[
                    "feature": "FEATURE_OMNI",
                    "unit": "UNIT_CREDIT",
                    "type": "SUBSCRIPTION",
                    "amountUsedRatio": ratio,
                    "expireTime": reset
                ]]
            ])

            let bucket = try KimiUsageAdapter.parseSubscription(data: data)
            XCTAssertEqual(bucket.quotaID, "kimi-total")
            XCTAssertEqual(bucket.label, "Total")
            XCTAssertEqual(bucket.kind, .custom)
            XCTAssertEqual(bucket.resolvedPercentUsed ?? -1, ratio, accuracy: 0.000001)
            XCTAssertEqual(bucket.resetsAt?.timeIntervalSince1970 ?? -1, 1_794_066_660.685263, accuracy: 0.001)
        }
    }

    func testKimiSubscriptionRejectsMissingMalformedAndAmbiguousTotalRows() throws {
        let validRow: [String: Any] = [
            "feature": "FEATURE_OMNI",
            "unit": "UNIT_CREDIT",
            "type": "SUBSCRIPTION",
            "amountUsedRatio": 0.0289,
            "expireTime": "2026-11-07T15:51:00.685263Z"
        ]
        var missingRatio = validRow
        missingRatio.removeValue(forKey: "amountUsedRatio")
        var missingReset = validRow
        missingReset.removeValue(forKey: "expireTime")

        let malformedValues: [Any] = [
            "not-a-number",
            true,
            -0.001,
            1.001
        ]
        var invalidRows = [missingRatio, missingReset]
        invalidRows.append(contentsOf: malformedValues.map { value in
            var row = validRow
            row["amountUsedRatio"] = value
            return row
        })
        invalidRows.append(contentsOf: ["feature", "unit", "type"].map { key in
            var row = validRow
            row[key] = "WRONG"
            return row
        })

        for row in invalidRows {
            XCTAssertThrowsError(try KimiUsageAdapter.parseSubscription(data: jsonData(["balances": [row]])))
        }

        XCTAssertThrowsError(
            try KimiUsageAdapter.parseSubscription(
                data: jsonData(["balances": [validRow, validRow]])
            )
        )
    }

    func testKimiDesktopCredentialResolverRequiresMatchingUnexpiredWebJWT() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let codeToken = try syntheticJWT(subject: "kimi-user", expiration: now.timeIntervalSince1970 + 3_600)
        let webToken = try syntheticJWT(subject: "kimi-user", expiration: now.timeIntervalSince1970 + 7_200)
        let data = try jsonData([
            "credentials": [
                "kimiWeb": ["accessToken": webToken]
            ]
        ])

        XCTAssertEqual(
            try KimiDesktopCredentialResolver.parseAccessToken(data: data, codeAccessToken: codeToken, now: now),
            webToken
        )
    }

    func testKimiDesktopCredentialResolverRejectsMismatchedMissingAndExpiredCredentialsWithoutSecrets() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let codeToken = try syntheticJWT(subject: "kimi-user", expiration: now.timeIntervalSince1970 + 3_600)
        let webToken = try syntheticJWT(subject: "other-user", expiration: now.timeIntervalSince1970 + 7_200)
        let expiredToken = try syntheticJWT(subject: "kimi-user", expiration: now.timeIntervalSince1970 - 1)
        let mismatched = try jsonData([
            "credentials": ["kimiWeb": ["accessToken": webToken]]
        ])
        let expired = try jsonData([
            "credentials": ["kimiWeb": ["accessToken": expiredToken]]
        ])
        let missing = try jsonData(["credentials": [:]])

        for data in [mismatched, expired, missing] {
            XCTAssertThrowsError(
                try KimiDesktopCredentialResolver.parseAccessToken(data: data, codeAccessToken: codeToken, now: now)
            ) { error in
                let message = error.localizedDescription
                XCTAssertFalse(message.contains(codeToken))
                XCTAssertFalse(message.contains(webToken))
                XCTAssertFalse(message.contains(expiredToken))
            }
        }
    }

    func testCodexUsageParsesDynamicGeneralAndAdditionalWindows() throws {
        let data = try jsonData([
            "rate_limit": [
                "primary_window": [
                    "used_percent": 11,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788452749
                ]
            ],
            "additional_rate_limits": [
                [
                    "limit_name": "GPT-5.3-Codex-Spark",
                    "metered_feature": "codex_bengalfox",
                    "rate_limit": [
                        "primary_window": [
                            "used_percent": 4,
                            "limit_window_seconds": 18000,
                            "reset_at": 1787942049
                        ],
                        "secondary_window": [
                            "used_percent": 18,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788528849
                        ]
                    ]
                ]
            ]
        ])

        let buckets = try CodexUsageAdapter.parseUsage(data: data)
        XCTAssertEqual(buckets.count, 3)

        let general = try XCTUnwrap(buckets.first(where: { $0.model == nil }))
        XCTAssertEqual(general.label, "1w")
        XCTAssertEqual(general.resolvedPercentUsed ?? -1, 0.11, accuracy: 0.0001)

        let sparkFiveHour = try XCTUnwrap(buckets.first(where: { $0.model == "GPT-5.3-Codex-Spark" && $0.label.hasSuffix("5h") }))
        XCTAssertEqual(sparkFiveHour.kind, .modelSpecific)
        XCTAssertEqual(sparkFiveHour.resolvedPercentUsed ?? -1, 0.04, accuracy: 0.0001)

        let sparkWeekly = try XCTUnwrap(buckets.first(where: { $0.model == "GPT-5.3-Codex-Spark" && $0.label.hasSuffix("1w") }))
        XCTAssertEqual(sparkWeekly.resolvedPercentUsed ?? -1, 0.18, accuracy: 0.0001)
    }

    func testGrokProviderAcceptsLoginBackedUsage() {
        XCTAssertTrue(ProviderID.grok.supportsLiveUsage)
        XCTAssertTrue(ProviderID.grok.supportsProfileLogin)
        XCTAssertFalse(ProviderID.cursor.supportsLiveUsage)
        XCTAssertFalse(ProviderID.cursor.supportsProfileLogin)
        XCTAssertEqual(ProviderBrand.assetName(for: .grok), "Grok")
    }

    func testGrokBillingParsesWeeklyPoolResetAndExtraUsage() throws {
        let data = try jsonData([
            "config": [
                "currentPeriod": [
                    "type": "USAGE_PERIOD_TYPE_WEEKLY",
                    "start": "2026-08-08T01:53:09.930537+00:00",
                    "end": "2026-08-15T01:53:09.930537+00:00"
                ],
                "creditUsagePercent": 42.5,
                "onDemandCap": ["val": 5000],
                "onDemandUsed": ["val": "300"],
                "prepaidBalance": ["val": 1250],
                "isUnifiedBillingUser": true,
                "productUsage": [
                    ["product": "GrokBuild", "usagePercent": 30.0],
                    ["product": "GrokChat"]
                ],
                "billingPeriodEnd": "2026-08-15T01:53:09.930537+00:00"
            ]
        ])

        let buckets = try GrokUsageAdapter.parseUsage(data: data)
        XCTAssertEqual(buckets.count, 2)

        let weekly = try XCTUnwrap(buckets.first(where: { $0.kind == .weekly }))
        XCTAssertEqual(weekly.quotaID, "grok-weekly")
        XCTAssertEqual(weekly.label, "1w")
        XCTAssertEqual(weekly.resolvedPercentUsed ?? -1, 0.425, accuracy: 0.0001)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let reset = try XCTUnwrap(weekly.resetsAt)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: reset)
        XCTAssertEqual(parts.year, 2026)
        XCTAssertEqual(parts.month, 8)
        XCTAssertEqual(parts.day, 15)
        XCTAssertEqual(parts.hour, 1)
        XCTAssertEqual(parts.minute, 53)

        let extra = try XCTUnwrap(buckets.first(where: { $0.kind == .credits }))
        XCTAssertEqual(extra.label, "Extra")
        XCTAssertEqual(extra.used ?? -1, 300, accuracy: 0.0001)
        XCTAssertEqual(extra.limit ?? -1, 5000, accuracy: 0.0001)
        XCTAssertEqual(extra.resolvedPercentUsed ?? -1, 0.06, accuracy: 0.0001)
        XCTAssertNil(buckets.first(where: { $0.model == "GrokChat" || $0.label == "GrokChat" }))
    }

    func testGrokBillingReadsOmittedWeeklyPercentAsZeroLikeTheCLI() throws {
        // Live SuperGrok credits body: proto3 dropped creditUsagePercent, and
        // every zero money field is still present as {"val":0}.
        let omitted = try jsonData([
            "config": [
                "currentPeriod": [
                    "type": "USAGE_PERIOD_TYPE_WEEKLY",
                    "start": "2026-10-08T12:29:30.534268+00:00",
                    "end": "2026-10-15T12:29:30.534268+00:00"
                ],
                "onDemandCap": ["val": 0],
                "onDemandUsed": ["val": 0],
                "isUnifiedBillingUser": true,
                "prepaidBalance": ["val": 0],
                "topUpMethod": "TOP_UP_METHOD_SAVED_PAYMENT_METHOD",
                "billingPeriodStart": "2026-10-08T12:29:30.534268+00:00",
                "billingPeriodEnd": "2026-10-15T12:29:30.534268+00:00"
            ]
        ])

        let buckets = try GrokUsageAdapter.parseUsage(data: omitted)
        XCTAssertEqual(buckets.count, 1)
        let weekly = try XCTUnwrap(buckets.first)
        XCTAssertEqual(weekly.quotaID, "grok-weekly")
        XCTAssertEqual(weekly.label, "1w")
        XCTAssertEqual(weekly.kind, .weekly)
        XCTAssertEqual(weekly.resolvedPercentUsed ?? -1, 0, accuracy: 0.0001)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let reset = try XCTUnwrap(weekly.resetsAt)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: reset)
        XCTAssertEqual(parts.year, 2026)
        XCTAssertEqual(parts.month, 10)
        XCTAssertEqual(parts.day, 15)
        XCTAssertEqual(parts.hour, 12)
        XCTAssertEqual(parts.minute, 29)

        let extraAndZero = try jsonData([
            "config": [
                "currentPeriod": [
                    "type": "USAGE_PERIOD_TYPE_WEEKLY",
                    "start": "2026-08-16T12:54:39.515635+00:00",
                    "end": "2026-08-23T12:54:39.515635+00:00"
                ],
                "onDemandCap": ["val": 100],
                "onDemandUsed": ["val": 0]
            ]
        ])
        let withExtra = try GrokUsageAdapter.parseUsage(data: extraAndZero)
        XCTAssertEqual(withExtra.count, 2)
        let included = try XCTUnwrap(withExtra.first(where: { $0.kind == .weekly }))
        XCTAssertEqual(included.resolvedPercentUsed ?? -1, 0, accuracy: 0.0001)
        XCTAssertNotNil(withExtra.first(where: { $0.kind == .credits }))
    }

    func testGrokBillingDoesNotInventZeroFromTheUnformattedLedger() throws {
        // GET /v1/billing without format=credits. monthlyLimit is 0, so used
        // cannot be a percentage, and there is no credits currentPeriod.
        let ledger = try jsonData([
            "config": [
                "monthlyLimit": ["val": 0],
                "used": ["val": 190],
                "onDemandCap": ["val": 0],
                "billingPeriodStart": "2026-10-01T00:00:00+00:00",
                "billingPeriodEnd": "2026-11-01T00:00:00+00:00",
                "history": []
            ]
        ])
        XCTAssertThrowsError(try GrokUsageAdapter.parseUsage(data: ledger)) { error in
            XCTAssertTrue(error.localizedDescription.contains("will not invent 0%"))
        }

        XCTAssertThrowsError(try GrokUsageAdapter.parseUsage(data: try jsonData(["config": [:]]))) { error in
            XCTAssertTrue(error.localizedDescription.contains("will not invent 0%"))
        }
    }

    func testGrokBillingParsesLegacyMonthlyAllowance() throws {
        let data = try jsonData([
            "config": [
                "monthlyLimit": ["val": 2000],
                "used": ["val": 1234],
                "onDemandCap": ["val": 0],
                "billingPeriodEnd": "2026-05-01T00:00:00Z"
            ]
        ])

        let buckets = try GrokUsageAdapter.parseUsage(data: data)
        XCTAssertEqual(buckets.count, 1)
        let monthly = try XCTUnwrap(buckets.first)
        XCTAssertEqual(monthly.quotaID, "grok-monthly")
        XCTAssertEqual(monthly.label, "Month")
        XCTAssertEqual(monthly.resolvedPercentUsed ?? -1, 0.617, accuracy: 0.0001)
        XCTAssertNotNil(monthly.resetsAt)
    }

    func testGrokAuthFileRecognizesLoginSessionAndRejectsAPIKey() throws {
        let session = try jsonData([
            "https://accounts.x.ai/sign-in": [
                "key": "session-token",
                "auth_mode": "oidc",
                "user_id": "user-1"
            ],
            "xai::api_key": [
                "key": "xai-secret",
                "auth_mode": "api_key"
            ]
        ])
        XCTAssertTrue(GrokCredentialStore.containsSession(data: session))
        let parsed = try GrokCredentialStore.session(in: session)
        XCTAssertEqual(parsed.session.scope, "https://accounts.x.ai/sign-in")
        XCTAssertEqual(parsed.session.userID, "user-1")

        let apiKeyOnly = try jsonData([
            "xai::api_key": [
                "key": "xai-secret",
                "auth_mode": "api_key"
            ]
        ])
        XCTAssertFalse(GrokCredentialStore.containsSession(data: apiKeyOnly))
        XCTAssertThrowsError(try GrokCredentialStore.session(in: apiKeyOnly)) { error in
            XCTAssertTrue(error.localizedDescription.contains("API key"))
        }

        let deprecated = try jsonData([
            "https://accounts.x.ai/sign-in": [
                "key": "old-web-token",
                "auth_mode": "web_login"
            ]
        ])
        XCTAssertFalse(GrokCredentialStore.containsSession(data: deprecated))
    }

    func testGrokAuthFileReadsOIDCKeyUnderAuthXAIScope() throws {
        let session = try jsonData([
            "https://auth.x.ai::6f1c2a40-1111-2222-3333-444455556666": [
                "key": "oidc-access-key",
                "refresh_token": "refresh-token",
                "expires_at": "2026-10-15T12:29:30Z",
                "auth_mode": "oidc",
                "oidc_issuer": "https://auth.x.ai",
                "oidc_client_id": "client",
                "user_id": "user-oidc"
            ],
            "xai::api_key": [
                "key": "xai-secret",
                "auth_mode": "api_key"
            ]
        ])

        let parsed = try GrokCredentialStore.session(in: session)
        XCTAssertEqual(parsed.session.scope, "https://auth.x.ai::6f1c2a40-1111-2222-3333-444455556666")
        XCTAssertEqual(parsed.session.accessToken, "oidc-access-key")
        XCTAssertEqual(parsed.session.refreshToken, "refresh-token")
        XCTAssertEqual(parsed.session.userID, "user-oidc")
        XCTAssertEqual(parsed.session.issuer, "https://auth.x.ai")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let expiry = try XCTUnwrap(parsed.session.expiresAt)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: expiry)
        XCTAssertEqual(parts.year, 2026)
        XCTAssertEqual(parts.month, 10)
        XCTAssertEqual(parts.day, 15)
        XCTAssertEqual(parts.hour, 12)
        XCTAssertEqual(parts.minute, 29)
    }

    func testGrokWebCreditsReadsWeeklyPercentResetAndProducts() throws {
        let config = protoDouble(1, 6)
            + protoString(4, "2026-10-14T15:27:00Z")
            + protoString(5, "2026-10-21T15:27:00Z")
            + protoMessage(7, protoVarintField(1, 9) + protoDouble(2, 4))
            + protoMessage(7, protoVarintField(1, 3) + protoDouble(2, 2))
        let body = grpcFrame(protoMessage(1, config)) + grpcFrame(Data("grpc-status: 0\r\n".utf8), trailer: true)

        let verdict = GrokWebCredits.interpret(body: body, httpStatus: 200, contentType: "application/grpc-web+proto")
        guard case .usage(let reading) = verdict.interpretation else {
            return XCTFail(verdict.diagnostic)
        }
        XCTAssertEqual(reading.percentUsed, 0.06, accuracy: 0.0001)
        XCTAssertEqual(reading.products.map(\.name), ["Product 9", "Other"])
        XCTAssertEqual(reading.products[0].percentUsed, 0.04, accuracy: 0.0001)
        XCTAssertEqual(reading.products[1].percentUsed, 0.02, accuracy: 0.0001)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let reset = try XCTUnwrap(reading.resetsAt)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: reset)
        XCTAssertEqual(parts.year, 2026)
        XCTAssertEqual(parts.month, 10)
        XCTAssertEqual(parts.day, 21)
        XCTAssertEqual(parts.hour, 15)
        XCTAssertEqual(parts.minute, 27)
        XCTAssertTrue(verdict.diagnostic.contains("1.1"))
        XCTAssertFalse(verdict.diagnostic.localizedCaseInsensitiveContains("cookie"))
        XCTAssertFalse(verdict.diagnostic.contains("sso="))

        let buckets = GrokWebCredits.buckets(from: reading)
        let weekly = try XCTUnwrap(buckets.first(where: { $0.kind == .weekly }))
        XCTAssertEqual(weekly.quotaID, "grok-weekly")
        XCTAssertEqual(weekly.label, "1w")
        XCTAssertEqual(weekly.resolvedPercentUsed ?? -1, 0.06, accuracy: 0.0001)
        XCTAssertEqual(buckets.first(where: { $0.label == "Other" })?.resolvedPercentUsed ?? -1, 0.02, accuracy: 0.0001)
    }

    func testGrokWebCreditsReadsVarintPercentAndTimestampMessage() throws {
        let reset = protoMessage(5, protoVarintField(1, 1_792_596_420))
        let config = protoVarintField(1, 6) + reset
        let verdict = GrokWebCredits.interpret(body: grpcFrame(protoMessage(1, config)), httpStatus: 200)
        guard case .usage(let reading) = verdict.interpretation else {
            return XCTFail(verdict.diagnostic)
        }
        XCTAssertEqual(reading.percentUsed, 0.06, accuracy: 0.0001)
        let date = try XCTUnwrap(reading.resetsAt)
        XCTAssertEqual(date.timeIntervalSince1970, 1_792_596_420, accuracy: 0.5)
    }

    func testGrokWebCreditsDoesNotInventZeroOrShiftOmittedProductPercents() {
        let missing = protoMessage(1, protoString(5, "2026-10-21T15:27:00Z") + protoMessage(7, protoVarintField(1, 3) + protoDouble(2, 2)))
        let omitted = GrokWebCredits.interpret(body: grpcFrame(missing), httpStatus: 200)
        guard case .undecodable(let message) = omitted.interpretation else {
            return XCTFail("missing percent was accepted")
        }
        XCTAssertTrue(message.contains("will not invent 0%"))

        let shifted = protoMessage(1, protoDouble(1, 21) + protoMessage(7, protoVarintField(1, 6)) + protoMessage(7, protoVarintField(1, 4) + protoDouble(2, 21)))
        let parsed = GrokWebCredits.interpret(body: grpcFrame(shifted), httpStatus: 200)
        guard case .usage(let reading) = parsed.interpretation else {
            return XCTFail(parsed.diagnostic)
        }
        XCTAssertEqual(reading.products.map(\.name), ["Chat"])
        XCTAssertEqual(reading.products.first?.percentUsed ?? -1, 0.21, accuracy: 0.0001)

        let explicitZero = GrokWebCredits.interpret(body: grpcFrame(protoMessage(1, protoDouble(1, 0))), httpStatus: 200)
        guard case .usage(let zero) = explicitZero.interpretation else {
            return XCTFail(explicitZero.diagnostic)
        }
        XCTAssertEqual(zero.percentUsed, 0, accuracy: 0.0001)
    }

    func testGrokWebCreditsTreatsAuthFailuresAsReLogin() {
        let html = GrokWebCredits.interpret(body: Data("<!DOCTYPE html><html>".utf8), httpStatus: 200, contentType: "text/html")
        guard case .needsReLogin = html.interpretation else {
            return XCTFail("HTML was not treated as a signed-out page")
        }
        let denied = GrokWebCredits.interpret(body: Data(), httpStatus: 403)
        guard case .needsReLogin = denied.interpretation else {
            return XCTFail("HTTP 403 was not treated as a signed-out session")
        }
        let trailer = grpcFrame(Data()) + grpcFrame(Data("grpc-status: 16\r\n".utf8), trailer: true)
        let unauthenticated = GrokWebCredits.interpret(body: trailer, httpStatus: 200)
        guard case .needsReLogin = unauthenticated.interpretation else {
            return XCTFail("grpc-status 16 was not treated as a signed-out session")
        }
        let compressed = Data([0x01, 0, 0, 0, 1, 0])
        let compressedVerdict = GrokWebCredits.interpret(body: compressed, httpStatus: 200)
        guard case .undecodable(let message) = compressedVerdict.interpretation else {
            return XCTFail("compressed frame was accepted")
        }
        XCTAssertTrue(message.contains("will not invent 0%"))
    }

    func testGrokWebSessionIDSurvivesAccountDecoding() throws {
        let account = UsageAccount(
            provider: .grok,
            name: "Grok Web",
            source: .currentSession,
            grokWebSessionID: "6f1c2a40-1111-2222-3333-444455556666",
            buckets: []
        )
        let data = try JSONEncoder().encode(account)
        let decoded = try JSONDecoder().decode(UsageAccount.self, from: data)
        XCTAssertEqual(decoded.grokWebSessionID, account.grokWebSessionID)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "grokWebSessionID")
        let legacy = try JSONDecoder().decode(UsageAccount.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(legacy.grokWebSessionID)
        XCTAssertEqual(
            DisplayAccountPolicy.authenticationState(
                account: account,
                refreshState: .degraded(Date(), "Grok web login expired. Sign in again on grok.com.")
            ),
            .valid
        )
    }

    private func jsonData(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private func syntheticJWT(subject: String, expiration: TimeInterval) throws -> String {
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        }

        let header = try jsonData(["alg": "none", "typ": "JWT"])
        let payload = try jsonData(["sub": subject, "exp": expiration])
        return "\(base64URL(header)).\(base64URL(payload)).synthetic-signature"
    }

    private func protoVarint(_ value: UInt64) -> Data {
        var rest = value
        var data = Data()
        while true {
            var byte = UInt8(rest & 0x7F)
            rest >>= 7
            if rest != 0 { byte |= 0x80 }
            data.append(byte)
            if rest == 0 { break }
        }
        return data
    }

    private func protoKey(_ field: Int, wire: Int) -> Data {
        protoVarint(UInt64((field << 3) | wire))
    }

    private func protoVarintField(_ field: Int, _ value: UInt64) -> Data {
        protoKey(field, wire: 0) + protoVarint(value)
    }

    private func protoDouble(_ field: Int, _ value: Double) -> Data {
        var data = protoKey(field, wire: 1)
        let bits = value.bitPattern
        for offset in 0..<8 {
            data.append(UInt8((bits >> UInt64(offset * 8)) & 0xFF))
        }
        return data
    }

    private func protoMessage(_ field: Int, _ payload: Data) -> Data {
        protoKey(field, wire: 2) + protoVarint(UInt64(payload.count)) + payload
    }

    private func protoString(_ field: Int, _ value: String) -> Data {
        protoMessage(field, Data(value.utf8))
    }

    private func grpcFrame(_ payload: Data, trailer: Bool = false) -> Data {
        var data = Data([trailer ? 0x80 : 0x00])
        let length = UInt32(payload.count)
        data.append(UInt8((length >> 24) & 0xFF))
        data.append(UInt8((length >> 16) & 0xFF))
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(payload)
        return data
    }
}

private struct KimiStubResponse {
    let statusCode: Int
    let data: Data
}

private final class KimiURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> KimiStubResponse)?
    private static var recordedRequests: [URLRequest] = []

    static func configure(handler: @escaping (URLRequest) -> KimiStubResponse) {
        lock.lock()
        defer { lock.unlock() }
        self.handler = handler
        recordedRequests = []
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        handler = nil
        recordedRequests = []
    }

    static func requests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        var request = self.request
        if request.httpBody == nil, let stream = request.httpBodyStream {
            request.httpBody = Self.read(stream)
        }
        Self.lock.lock()
        Self.recordedRequests.append(request)
        let responseHandler = Self.handler
        Self.lock.unlock()

        guard let responseHandler else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "KimiURLProtocol", code: 1))
            return
        }

        let result = responseHandler(request)
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: result.statusCode,
                  httpVersion: nil,
                  headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "KimiURLProtocol", code: 2))
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data? {
        stream.open()
        defer { stream.close() }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4_096)
        defer { buffer.deallocate() }
        var data = Data()
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 4_096)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private struct KimiCredentialFixture {
    let root: URL
    let codeCredentialPath: String
    let desktopCredentialPath: String
    let codeToken: String
    let webToken: String
}

final class KimiUsageAdapterFetchTests: XCTestCase {
    @MainActor
    func testTwoProfilesRefreshAndDisplayIndependently() async throws {
        let vivace = try makeCredentialFixture(codeSubject: "fixture-vivace", webSubject: "fixture-vivace")
        let allegro = try makeCredentialFixture(codeSubject: "fixture-allegro", webSubject: "fixture-allegro")
        defer {
            try? FileManager.default.removeItem(at: vivace.root)
            try? FileManager.default.removeItem(at: allegro.root)
        }
        let suiteName = "UsageDockTests.KimiTwoProfiles.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        for (fixture, refresh) in [(vivace, "synthetic-refresh-v"), (allegro, "synthetic-refresh-a")] {
            let object: [String: Any] = ["access_token": fixture.codeToken, "refresh_token": refresh, "expires_at": 1]
            try jsonData(object).write(to: URL(fileURLWithPath: fixture.codeCredentialPath))
            // The configured file must win even when another JSON file is present.
            try jsonData(["access_token": "synthetic-decoy"]).write(
                to: URL(fileURLWithPath: fixture.codeCredentialPath).deletingLastPathComponent().appendingPathComponent("other.json")
            )
        }
        let refreshedV = try syntheticJWT(subject: "fixture-vivace", expiration: 4_000_000_000, marker: "new-v")
        let refreshedA = try syntheticJWT(subject: "fixture-allegro", expiration: 4_000_000_000, marker: "new-a")
        let oauthV = try jsonData(["access_token": refreshedV, "expires_in": 3600])
        let oauthA = try jsonData(["access_token": refreshedA, "expires_in": 3600])
        let codeV = try jsonData(["usages": ["limit_5h": ["used_ratio": 0.1], "limit_7d": ["used_ratio": 0.2]]])
        let codeA = try jsonData(["usages": ["limit_5h": ["used_ratio": 0.6], "limit_7d": ["used_ratio": 0.8]]])
        let total = try jsonData(["balances": [[
            "feature": "FEATURE_OMNI", "unit": "UNIT_CREDIT", "type": "SUBSCRIPTION",
            "amountUsedRatio": 0.3, "expireTime": "2090-11-07T15:51:00Z"
        ]]])
        KimiURLProtocol.configure { request in
            if request.url?.host == "auth.kimi.com" {
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if body.contains("synthetic-refresh-v") { return KimiStubResponse(statusCode: 200, data: oauthV) }
                if body.contains("synthetic-refresh-a") { return KimiStubResponse(statusCode: 200, data: oauthA) }
            } else if request.url?.path == "/coding/v1/usages" {
                let authorization = request.value(forHTTPHeaderField: "Authorization")
                if authorization == "Bearer \(refreshedV)" { return KimiStubResponse(statusCode: 200, data: codeV) }
                if authorization == "Bearer \(refreshedA)" { return KimiStubResponse(statusCode: 200, data: codeA) }
            } else if request.url?.path.contains("GetSubscription") == true {
                return KimiStubResponse(statusCode: 200, data: total)
            }
            return KimiStubResponse(statusCode: 500, data: Data("{}".utf8))
        }
        defer { KimiURLProtocol.reset() }
        let session = makeSession()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = UsageStore(defaults: defaults, now: { clock }, kimiUsageFetcher: { path in
            try await KimiUsageAdapter(credentialPath: path, desktopCredentialPath: vivace.desktopCredentialPath, session: session).fetchOutcome()
        }, kimiIdentityReader: { KimiCredentialResolver().identity(credentialPath: $0) })
        let first = UsageAccount(provider: .kimi, name: "Vivace", source: .profile,
                                 profileHomePath: vivace.root.path, buckets: [])
        let second = UsageAccount(provider: .kimi, name: "Allegro", source: .profile,
                                  credentialPath: URL(fileURLWithPath: allegro.codeCredentialPath).deletingLastPathComponent().path,
                                  profileHomePath: allegro.root.path, buckets: [])
        store.accounts = [first, second]
        await store.refreshProvider(.kimi)

        let firstTarget = RailDisplayTarget.account(id: first.id, provider: .kimi)
        let secondTarget = RailDisplayTarget.account(id: second.id, provider: .kimi)
        XCTAssertEqual(store.railTargets(), [firstTarget, secondTarget])
        XCTAssertEqual(store.displayName(for: firstTarget), "Vivace")
        XCTAssertEqual(store.displayName(for: secondTarget), "Allegro")
        let firstSummary = store.summary(for: firstTarget)
        let secondSummary = store.summary(for: secondTarget)
        XCTAssertEqual(firstSummary.aggregates.first(where: { $0.quotaID == "kimi-300" })?.percentUsed ?? -1, 0.1, accuracy: 0.0001)
        XCTAssertEqual(firstSummary.aggregates.first(where: { $0.quotaID == "kimi-weekly" })?.percentUsed ?? -1, 0.2, accuracy: 0.0001)
        XCTAssertEqual(secondSummary.aggregates.first(where: { $0.quotaID == "kimi-300" })?.percentUsed ?? -1, 0.6, accuracy: 0.0001)
        XCTAssertEqual(secondSummary.aggregates.first(where: { $0.quotaID == "kimi-weekly" })?.percentUsed ?? -1, 0.8, accuracy: 0.0001)
        XCTAssertTrue(firstSummary.aggregates.contains { $0.quotaID == "kimi-total" })
        XCTAssertFalse(secondSummary.aggregates.contains { $0.quotaID == "kimi-total" })
        XCTAssertNil(store.kimiDuplicateWarning(for: first.id))
        XCTAssertNil(store.kimiDuplicateWarning(for: second.id))
        store.setMenuBarAccountSelected(first.id, enabled: true)
        store.setMenuBarAccountSelected(second.id, enabled: true)
        let menuItems = store.menuBarUsageItems()
        XCTAssertEqual(menuItems.map(\.accountName), ["Vivace", "Allegro"])
        XCTAssertEqual(menuItems[0].percent ?? -1, 0.3, accuracy: 0.0001)
        XCTAssertEqual(menuItems[1].percent ?? -1, 0.8, accuracy: 0.0001)
        XCTAssertEqual(KimiURLProtocol.requests().filter { $0.url?.host == "auth.kimi.com" }.count, 2)
        XCTAssertTrue(try String(contentsOfFile: vivace.codeCredentialPath, encoding: .utf8).contains(refreshedV))
        XCTAssertTrue(try String(contentsOfFile: allegro.codeCredentialPath, encoding: .utf8).contains(refreshedA))

        // A failure in one profile must not contaminate the other's refresh state.
        clock.addTimeInterval(61)
        KimiURLProtocol.configure { request in
            if request.url?.path == "/coding/v1/usages",
               request.value(forHTTPHeaderField: "Authorization") == "Bearer \(refreshedV)" {
                return KimiStubResponse(statusCode: 200, data: codeV)
            }
            if request.url?.path.contains("GetSubscription") == true {
                return KimiStubResponse(statusCode: 200, data: total)
            }
            return KimiStubResponse(statusCode: 500, data: Data("{}".utf8))
        }
        await store.refreshProvider(.kimi)
        XCTAssertFalse(store.accountRefreshState(for: first.id).isStale)
        XCTAssertFalse(store.accountRefreshState(for: second.id).isStale)
        clock.addTimeInterval(61)
        await store.refreshProvider(.kimi)
        XCTAssertFalse(store.accountRefreshState(for: first.id).isStale)
        XCTAssertTrue(store.accountRefreshState(for: second.id).isStale)
        XCTAssertEqual(ProviderDetailView(target: firstTarget, edge: .left, usageStore: store).statusColor, .green)
        XCTAssertEqual(ProviderDetailView(target: secondTarget, edge: .left, usageStore: store).statusColor, .orange)
        XCTAssertEqual(store.summary(for: secondTarget).aggregates.first(where: { $0.quotaID == "kimi-weekly" })?.percentUsed ?? -1, 0.8, accuracy: 0.0001)
    }

    @MainActor
    func testDuplicateLoginWarningUsesSubjectOrUserIDAndClearsAfterRelogin() async throws {
        let existing = try makeCredentialFixture(codeSubject: "fixture-same")
        let added = try makeCredentialFixture(codeSubject: "fixture-same")
        defer {
            try? FileManager.default.removeItem(at: existing.root)
            try? FileManager.default.removeItem(at: added.root)
        }
        let payload = try jsonData(["user_id": "fixture-same"])
        let encoded = payload.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: CharacterSet(charactersIn: "="))
        try jsonData(["access_token": "header.\(encoded).signature"]).write(to: URL(fileURLWithPath: added.codeCredentialPath))
        let suiteName = "UsageDockTests.KimiDuplicate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults, kimiUsageFetcher: { _ in
            throw UsageAdapterError.invalidResponse("synthetic network failure")
        }, kimiIdentityReader: { KimiCredentialResolver().identity(credentialPath: $0) })
        let first = UsageAccount(provider: .kimi, name: "Allegro", isEnabled: false, source: .profile,
                                 credentialPath: existing.codeCredentialPath, buckets: [])
        let second = UsageAccount(provider: .kimi, name: "Vivace", source: .profile,
                                  credentialPath: added.codeCredentialPath, buckets: [])
        store.accounts = [first, second]
        store.appLanguage = .english
        await store.refreshProvider(.kimi)
        XCTAssertEqual(store.kimiDuplicateWarning(for: second.id), "Same Kimi account as Allegro. Log in with a different account.")
        store.appLanguage = .japanese
        XCTAssertEqual(store.kimiDuplicateWarning(for: second.id), "Allegro と同じ Kimi アカウントです。別のアカウントでログインしてください。")
        XCTAssertEqual(store.accounts.count, 2)
        let saved = try XCTUnwrap(defaults.data(forKey: "UsageDock.accounts.v3"))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("fixture-same"))

        let different = try syntheticJWT(subject: "fixture-different", expiration: 4_000_000_000, marker: "relogin")
        try jsonData(["access_token": different]).write(to: URL(fileURLWithPath: added.codeCredentialPath))
        await store.refreshProvider(.kimi)
        XCTAssertNil(store.kimiDuplicateWarning(for: second.id))
        XCTAssertNil(store.kimiDuplicateWarning(for: first.id))
    }

    @MainActor
    func testKimiProfileWithoutPathNeverFallsBackToCurrentSession() async {
        let suiteName = "UsageDockTests.KimiMissingPath.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults, kimiUsageFetcher: { _ in
            XCTFail("A missing profile path must not fetch current-session credentials")
            throw UsageAdapterError.credentialsUnavailable("synthetic")
        }, kimiIdentityReader: { _ in
            XCTFail("A missing profile path must not read current-session credentials")
            return nil
        })
        let account = UsageAccount(provider: .kimi, name: "Missing", source: .profile, buckets: [])
        store.accounts = [account]
        await store.refreshProvider(.kimi)
        XCTAssertTrue(store.accountRefreshState(for: account.id).requiresSignIn)
    }

    func testAmbiguousKimiCredentialsAreNotSelectedArbitrarily() async throws {
        let fixture = try makeCredentialFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let directory = URL(fileURLWithPath: fixture.codeCredentialPath).deletingLastPathComponent()
        try "".write(to: directory.deletingLastPathComponent().appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        try jsonData(["access_token": "synthetic-other"]).write(to: directory.appendingPathComponent("other.json"))
        XCTAssertNil(KimiCredentialResolver().identity(credentialPath: directory.path))
        do {
            _ = try await KimiCredentialResolver().credentials(credentialPath: directory.path)
            XCTFail("Multiple credentials without a configured key must be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("ambiguous"))
        }
    }

    func testKimiFetchCombinesCodeAndPlanWideUsageWithCorrectEndpointTokens() async throws {
        let fixture = try makeCredentialFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let codeData = try jsonData([
            "usages": [
                "limit_5h": ["used_ratio": 0.12, "reset_time": "2026-10-22T18:00:00Z"],
                "limit_7d": ["used_ratio": 0.0001, "reset_time": "2026-10-29T00:00:00Z"]
            ]
        ])
        let totalData = try jsonData([
            "balances": [[
                "feature": "FEATURE_OMNI",
                "unit": "UNIT_CREDIT",
                "type": "SUBSCRIPTION",
                "amountUsedRatio": 0.0289,
                "expireTime": "2026-11-07T15:51:00.685263Z"
            ]]
        ])
        KimiURLProtocol.configure { request in
            if request.url?.path == "/coding/v1/usages" {
                return KimiStubResponse(statusCode: 200, data: codeData)
            }
            return KimiStubResponse(statusCode: 200, data: totalData)
        }
        defer { KimiURLProtocol.reset() }

        let outcome = try await KimiUsageAdapter(
            credentialPath: fixture.codeCredentialPath,
            desktopCredentialPath: fixture.desktopCredentialPath,
            session: makeSession()
        ).fetchOutcome()

        XCTAssertNil(outcome.notice)
        XCTAssertEqual(outcome.buckets.map(\.quotaID), ["kimi-total", "kimi-300", "kimi-weekly"])
        let total = try XCTUnwrap(outcome.buckets.first(where: { $0.quotaID == "kimi-total" }))
        XCTAssertEqual(total.label, "Total")
        XCTAssertEqual(total.resolvedPercentUsed ?? -1, 0.0289, accuracy: 0.000001)
        XCTAssertEqual(total.resetsAt?.timeIntervalSince1970 ?? -1, 1_794_066_660.685263, accuracy: 0.001)

        let requests = KimiURLProtocol.requests()
        XCTAssertEqual(requests.count, 2)
        let codeRequest = try XCTUnwrap(requests.first(where: { $0.url?.path == "/coding/v1/usages" }))
        XCTAssertEqual(codeRequest.httpMethod, "GET")
        XCTAssertEqual(codeRequest.value(forHTTPHeaderField: "Authorization"), "Bearer \(fixture.codeToken)")
        let membershipRequest = try XCTUnwrap(requests.first(where: { $0.url?.path.contains("GetSubscription") == true }))
        XCTAssertEqual(membershipRequest.httpMethod, "POST")
        XCTAssertEqual(membershipRequest.value(forHTTPHeaderField: "Authorization"), "Bearer \(fixture.webToken)")
        XCTAssertNotEqual(membershipRequest.value(forHTTPHeaderField: "Authorization"), "Bearer \(fixture.codeToken)")
        XCTAssertEqual(membershipRequest.value(forHTTPHeaderField: "Connect-Protocol-Version"), "1")
        XCTAssertEqual(membershipRequest.httpBody, Data("{}".utf8))
    }

    func testKimiFetchWithMismatchedDesktopCredentialSkipsMembershipAndReportsCodeOnly() async throws {
        let fixture = try makeCredentialFixture(webSubject: "different-user")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let codeData = try jsonData([
            "usages": ["limit_5h": ["used_ratio": 0.12]]
        ])
        KimiURLProtocol.configure { _ in KimiStubResponse(statusCode: 200, data: codeData) }
        defer { KimiURLProtocol.reset() }

        let outcome = try await KimiUsageAdapter(
            credentialPath: fixture.codeCredentialPath,
            desktopCredentialPath: fixture.desktopCredentialPath,
            session: makeSession()
        ).fetchOutcome()

        XCTAssertEqual(outcome.notice, KimiUsageAdapter.totalUnavailableNotice)
        XCTAssertFalse(outcome.buckets.contains { $0.quotaID == "kimi-total" })
        XCTAssertEqual(KimiURLProtocol.requests().count, 1)
    }

    func testKimiFetchWithMembershipHTTPFailureReturnsCodeBucketsAndNotice() async throws {
        let fixture = try makeCredentialFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let codeData = try jsonData([
            "usages": ["limit_7d": ["used_ratio": 0.0001]]
        ])
        KimiURLProtocol.configure { request in
            if request.url?.path == "/coding/v1/usages" {
                return KimiStubResponse(statusCode: 200, data: codeData)
            }
            return KimiStubResponse(statusCode: 500, data: Data("{}".utf8))
        }
        defer { KimiURLProtocol.reset() }

        let outcome = try await KimiUsageAdapter(
            credentialPath: fixture.codeCredentialPath,
            desktopCredentialPath: fixture.desktopCredentialPath,
            session: makeSession()
        ).fetchOutcome()

        XCTAssertEqual(outcome.notice, KimiUsageAdapter.totalUnavailableNotice)
        XCTAssertEqual(outcome.buckets.map(\.quotaID), ["kimi-weekly"])
        XCTAssertEqual(KimiURLProtocol.requests().count, 2)
    }

    func testKimiFetchWithCodeHTTPFailureReturnsTotalBucketAndNotice() async throws {
        let fixture = try makeCredentialFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let totalData = try jsonData([
            "balances": [[
                "feature": "FEATURE_OMNI",
                "unit": "UNIT_CREDIT",
                "type": "SUBSCRIPTION",
                "amountUsedRatio": 0.029,
                "expireTime": "2026-11-07T15:51:00.685263Z"
            ]]
        ])
        KimiURLProtocol.configure { request in
            if request.url?.path == "/coding/v1/usages" {
                return KimiStubResponse(statusCode: 500, data: Data("{}".utf8))
            }
            return KimiStubResponse(statusCode: 200, data: totalData)
        }
        defer { KimiURLProtocol.reset() }

        let outcome = try await KimiUsageAdapter(
            credentialPath: fixture.codeCredentialPath,
            desktopCredentialPath: fixture.desktopCredentialPath,
            session: makeSession()
        ).fetchOutcome()

        XCTAssertEqual(outcome.notice, KimiUsageAdapter.codeUnavailableNotice)
        XCTAssertEqual(outcome.buckets.map(\.quotaID), ["kimi-total"])
        XCTAssertEqual(outcome.buckets.first?.resolvedPercentUsed ?? -1, 0.029, accuracy: 0.000001)
        XCTAssertEqual(KimiURLProtocol.requests().count, 2)
    }

    func testKimiFetchThrowsWhenBothCodeAndMembershipFail() async throws {
        let fixture = try makeCredentialFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        KimiURLProtocol.configure { _ in KimiStubResponse(statusCode: 500, data: Data("{}".utf8)) }
        defer { KimiURLProtocol.reset() }

        do {
            _ = try await KimiUsageAdapter(
                credentialPath: fixture.codeCredentialPath,
                desktopCredentialPath: fixture.desktopCredentialPath,
                session: makeSession()
            ).fetchOutcome()
            XCTFail("Expected both Kimi usage requests to fail")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains(fixture.codeToken))
            XCTAssertFalse(error.localizedDescription.contains(fixture.webToken))
        }
        XCTAssertEqual(KimiURLProtocol.requests().count, 2)
    }

    func testJapaneseLocalizationIncludesKimiTotalLabel() {
        XCTAssertEqual(UsageDockLanguage.japanese.localized("Total"), "合計使用量")
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [KimiURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeCredentialFixture(
        codeSubject: String = "kimi-user",
        webSubject: String = "kimi-user",
        webExpiration: TimeInterval = 4_000_000_000
    ) throws -> KimiCredentialFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageDock-KimiTests-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent(".kimi-code", isDirectory: true)
        let credentials = home.appendingPathComponent("credentials", isDirectory: true)
        let codeURL = credentials.appendingPathComponent("kimi-code-test.json")
        let desktopURL = root.appendingPathComponent("kimi-desktop-config.json")
        try FileManager.default.createDirectory(at: credentials, withIntermediateDirectories: true)
        try """
        [providers."managed:kimi-code"]
        base_url = "https://api.kimi.com/coding/v1"
        [providers."managed:kimi-code".oauth]
        key = "kimi-code-test"
        """.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let codeToken = try syntheticJWT(subject: codeSubject, expiration: webExpiration, marker: "code")
        let webToken = try syntheticJWT(subject: webSubject, expiration: webExpiration, marker: "web")
        let codeObject: [String: Any] = [
            "access_token": codeToken,
            "expires_at": 4_000_000_000_000.0
        ]
        let desktopObject: [String: Any] = [
            "credentials": [
                "kimiWeb": ["accessToken": webToken]
            ]
        ]
        try JSONSerialization.data(withJSONObject: codeObject, options: [.sortedKeys]).write(to: codeURL)
        try JSONSerialization.data(withJSONObject: desktopObject, options: [.sortedKeys]).write(to: desktopURL)
        return KimiCredentialFixture(
            root: root,
            codeCredentialPath: codeURL.path,
            desktopCredentialPath: desktopURL.path,
            codeToken: codeToken,
            webToken: webToken
        )
    }

    private func syntheticJWT(subject: String, expiration: TimeInterval, marker: String) throws -> String {
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        }

        let header = try JSONSerialization.data(
            withJSONObject: ["alg": "none", "typ": "JWT"],
            options: [.sortedKeys]
        )
        let payload = try JSONSerialization.data(
            withJSONObject: ["sub": subject, "exp": expiration, "jti": marker],
            options: [.sortedKeys]
        )
        return "\(base64URL(header)).\(base64URL(payload)).synthetic-signature"
    }

    private func jsonData(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

}

@MainActor
final class ClaudeUltraDisplayTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_794_441_600) // 2026-11-12T00:00:00Z

    private func date(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: value)!
    }

    private func jsonData(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    /// Legacy response shape with a 5h window (plans that have one).
    private func legacyBuckets() throws -> [UsageBucket] {
        try ClaudeUsageAdapter.parseUsage(data: jsonData([
            "five_hour": ["utilization": 53.0, "resets_at": "2026-11-12T03:00:00Z"],
            "seven_day": ["utilization": 21.0, "resets_at": "2026-11-18T01:00:00Z"],
            "seven_day_fable": ["utilization": 7.0, "resets_at": "2026-11-17T01:00:00Z"]
        ]))
    }

    private func limitsBuckets() throws -> [UsageBucket] {
        try ClaudeUsageAdapter.parseUsage(data: jsonData([
            "limits": [
                ["kind": "session", "group": "session", "percent": 53.0, "resets_at": "2026-11-12T03:00:00Z"],
                ["kind": "weekly", "group": "weekly", "percent": 21.0, "resets_at": "2026-11-18T01:00:00Z"],
                [
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "percent": 7.0,
                    "resets_at": "2026-11-17T01:00:00Z",
                    "scope": ["model": ["display_name": "Fable"]]
                ]
            ]
        ]))
    }

    private func plan(_ type: String?, _ tier: String? = nil) -> ClaudePlanInfo? {
        ClaudePlanInfo.make(subscriptionType: type, rateLimitTier: tier, checkedAt: now)
    }

    private func assertHoverFits(_ store: UsageStore, target: RailDisplayTarget, rows: Int, height: CGFloat,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(HoverDetailMetrics.height(rowCount: rows), height, file: file, line: line)
        let content = ProviderDetailView(target: target, edge: .right, usageStore: store).content
            .frame(width: 340)
            .fixedSize(horizontal: false, vertical: true)
        XCTAssertLessThanOrEqual(NSHostingView(rootView: content).fittingSize.height + 22,
                                 HoverDetailMetrics.height(rowCount: rows) + 0.5, file: file, line: line)
    }

    func testClaudeDisplayShowsFiveHourThenWeeklyThenFableOnlyWhenAPIReportsFiveHour() throws {
        let fixtures = try [legacyBuckets(), limitsBuckets()]
        for buckets in fixtures {
            XCTAssertTrue(buckets.contains { $0.kind == .fiveHour })
            let suiteName = "UsageDockTests.ClaudeFiveHourDisplay.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let store = UsageStore(defaults: defaults)
            var account = UsageAccount(provider: .claude, name: "Claude Max", source: .profile,
                                       claudePlan: plan("max", "default_claude_max_5x"), buckets: buckets)
            store.accounts = [account]
            let target = RailDisplayTarget.account(id: account.id, provider: .claude)

            // The response has 5h: 5h, 1w, fable everywhere, and 5h counts toward pressure.
            let summary = store.summary(for: target, now: now)
            XCTAssertEqual(summary.aggregates.map(\.label), ["5h", "1w", "fable"])
            XCTAssertEqual(summary.aggregates.map(\.kind), [.fiveHour, .weekly, .modelSpecific])
            XCTAssertEqual(summary.aggregates.map(\.resetsAt), [
                date("2026-11-12T03:00:00Z"), date("2026-11-18T01:00:00Z"), date("2026-11-17T01:00:00Z")
            ])
            XCTAssertEqual(summary.pressurePercent ?? -1, 0.53, accuracy: 0.0001)
            XCTAssertEqual(store.summary(for: .claude, now: now).aggregates.map(\.label), ["5h", "1w", "fable"])
            XCTAssertEqual(
                store.summaries(now: now).first(where: { $0.provider == .claude })?.aggregates.map(\.label),
                ["5h", "1w", "fable"]
            )
            XCTAssertEqual(store.railDisplayPercent(for: target, source: .automatic, now: now) ?? -1, 0.53, accuracy: 0.0001)
            XCTAssertEqual(store.railResetDate(for: target, source: .automatic, now: now), date("2026-11-12T03:00:00Z"))
            XCTAssertEqual(store.railDisplayPercent(for: target, source: .fiveHour, now: now) ?? -1, 0.53, accuracy: 0.0001)
            // Three rows get the three-row hover height and fit inside it.
            assertHoverFits(store, target: target, rows: summary.aggregates.count, height: 240)
            XCTAssertEqual(store.accounts.first?.buckets.map(\.quotaID), buckets.map(\.quotaID))

            // The same account after a response without 5h: 1w, then fable.
            account.buckets = buckets.filter { $0.kind != .fiveHour }
            account.claudePlan = plan("ultra")
            store.accounts = [account]
            let without = store.summary(for: target, now: now)
            XCTAssertEqual(without.aggregates.map(\.label), ["1w", "fable"])
            XCTAssertEqual(without.pressurePercent ?? -1, 0.21, accuracy: 0.0001)
            XCTAssertEqual(store.railDisplayPercent(for: target, source: .automatic, now: now) ?? -1, 0.21, accuracy: 0.0001)
            XCTAssertEqual(store.railResetDate(for: target, source: .automatic, now: now), date("2026-11-18T01:00:00Z"))
            assertHoverFits(store, target: target, rows: without.aggregates.count, height: 194)
        }
    }

    func testClaudeUltraHidesOnlyAnEmptyFiveHourWindow() throws {
        let suiteName = "UsageDockTests.ClaudeUltraEmptyFiveHour.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let parsed = try legacyBuckets()
        let emptyFiveHour = parsed.map { bucket -> UsageBucket in
            guard bucket.kind == .fiveHour else { return bucket }
            var empty = bucket
            empty.percentUsed = 0
            empty.resetsAt = nil
            return empty
        }
        let store = UsageStore(defaults: defaults)
        var account = UsageAccount(provider: .claude, name: "Claude Ultra", source: .profile,
                                   claudePlan: plan("ultra"), buckets: emptyFiveHour)
        store.accounts = [account]
        let target = RailDisplayTarget.account(id: account.id, provider: .claude)

        // Ultra + empty 5h (0%, no reset): hidden, so 5h choices use 1w.
        XCTAssertEqual(store.summary(for: target, now: now).aggregates.map(\.label), ["1w", "fable"])
        XCTAssertFalse(ClaudeQuotaDisplay.hasFiveHour(account.buckets, plan: account.claudePlan))
        XCTAssertEqual(store.railAggregate(for: target, source: .fiveHour, now: now)?.label, "1w")
        // Stored data still keeps the parsed 5h window.
        XCTAssertTrue(store.accounts[0].buckets.contains { $0.kind == .fiveHour })

        // The same empty 5h on a non-Ultra plan, or with an unknown plan, is shown.
        for other in [plan("max", "default_claude_max_5x"), plan("pro"), nil] {
            account.claudePlan = other
            store.accounts = [account]
            XCTAssertEqual(store.summary(for: target, now: now).aggregates.map(\.label), ["5h", "1w", "fable"])
        }

        // Ultra with real 5h usage (percent or a reset time) is shown.
        account.claudePlan = plan("max", "claude_ultra")
        let usedVariants: [(percent: Double, reset: Date?)] = [(0.12, nil), (0, date("2026-11-12T03:00:00Z"))]
        for (percent, reset) in usedVariants {
            account.buckets = emptyFiveHour.map { bucket in
                guard bucket.kind == .fiveHour else { return bucket }
                var used = bucket
                used.percentUsed = percent
                used.resetsAt = reset
                return used
            }
            store.accounts = [account]
            let summary = store.summary(for: target, now: now)
            XCTAssertEqual(summary.aggregates.map(\.label), ["5h", "1w", "fable"])
            XCTAssertEqual(store.railAggregate(for: target, source: .fiveHour, now: now)?.kind, .fiveHour)
        }

        // A sign-in prompt clears the displayed values but must not hide a used 5h row.
        store.recordRefreshFailure(UsageAdapterError.authenticationExpired("fixture"), for: account.id)
        XCTAssertEqual(store.summary(for: target, now: now).aggregates.map(\.label), ["5h", "1w", "fable"])
    }

    func testClaudeFusionOrdersFiveHourWeeklyFableWhenAccountsListWindowsDifferently() {
        let suiteName = "UsageDockTests.ClaudeFusion.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        store.accounts = [
            UsageAccount(provider: .claude, name: "Ultra", source: .profile, claudePlan: plan("ultra"), buckets: [
                UsageBucket(quotaID: "claude-seven-day", label: "1w", kind: .weekly, percentUsed: 0.2),
                UsageBucket(quotaID: "claude-seven-day-fable", label: "Fable", kind: .modelSpecific,
                            model: "Fable", percentUsed: 0.1),
                // Empty Ultra 5h: neither shown nor averaged into the fused 5h.
                UsageBucket(quotaID: "claude-five-hour", label: "5h", kind: .fiveHour, percentUsed: 0)
            ]),
            UsageAccount(provider: .claude, name: "Max", source: .profile, claudePlan: plan("max", "default_claude_max_5x"), buckets: [
                UsageBucket(quotaID: "claude-seven-day", label: "1w", kind: .weekly, percentUsed: 0.4),
                UsageBucket(quotaID: "claude-five-hour", label: "5h", kind: .fiveHour, percentUsed: 0.9)
            ])
        ]
        store.setFusionEnabled(true, for: .claude)

        let summary = store.summary(for: .provider(.claude), now: now)
        XCTAssertEqual(summary.aggregates.map(\.label), ["5h", "1w", "fable"])
        XCTAssertEqual(summary.aggregates.map(\.accountCount), [1, 2, 1])
        XCTAssertEqual(summary.aggregates.first?.percentUsed ?? -1, 0.9, accuracy: 0.0001)
        XCTAssertEqual(summary.pressurePercent ?? -1, 0.9, accuracy: 0.0001)
        XCTAssertEqual(store.railTargets(), [.provider(.claude)])

        // Without any 5h in the fused accounts: 1w, then fable.
        store.accounts[1].buckets.removeAll { $0.kind == .fiveHour }
        let without = store.summary(for: .provider(.claude), now: now)
        XCTAssertEqual(without.aggregates.map(\.label), ["1w", "fable"])
        XCTAssertEqual(without.pressurePercent ?? -1, 0.3, accuracy: 0.0001)
    }

    func testClaudeFiveHourRailSourceUsesFiveHourAndFallsBackToWeeklyThenFableThenAuto() throws {
        let suiteName = "UsageDockTests.ClaudeFiveHourRail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let buckets = try legacyBuckets()
        let fiveHourID = try XCTUnwrap(buckets.first(where: { $0.kind == .fiveHour })?.quotaID)
        let weeklyID = try XCTUnwrap(buckets.first(where: { $0.kind == .weekly })?.quotaID)
        let fableID = try XCTUnwrap(buckets.first(where: { $0.model == "Fable" })?.quotaID)
        XCTAssertEqual(fiveHourID, "claude-five-hour")
        var account = UsageAccount(
            provider: .claude,
            name: "Claude",
            source: .profile,
            railTimeSource: .fiveHour,
            buckets: buckets
        )
        let store = UsageStore(defaults: defaults)
        store.accounts = [account]
        store.railPercentSource = .fiveHour
        let target = RailDisplayTarget.account(id: account.id, provider: .claude)

        // With 5h in the response, global and per-account 5h choices use 5h.
        XCTAssertEqual(store.railPercentSource(for: target), .fiveHour)
        XCTAssertEqual(store.railTimeSource(for: target), .fiveHour)
        for source in [RailQuotaSource.fiveHour, .bucket(quotaID: fiveHourID)] {
            let aggregate = try XCTUnwrap(store.railAggregate(for: target, source: source, now: now))
            XCTAssertEqual(aggregate.quotaID, fiveHourID)
            XCTAssertEqual(aggregate.label, "5h")
            XCTAssertEqual(store.railDisplayPercent(for: target, source: source, now: now) ?? -1, 0.53, accuracy: 0.0001)
            XCTAssertEqual(store.railResetDate(for: target, source: source, now: now), date("2026-11-12T03:00:00Z"))
        }
        store.presentationMode = .remaining
        XCTAssertEqual(store.railDisplayPercent(for: target, source: .fiveHour, now: now) ?? -1, 0.47, accuracy: 0.0001)
        store.presentationMode = .used
        XCTAssertEqual(store.railAggregate(for: target, source: .weekly, now: now)?.quotaID, weeklyID)
        XCTAssertEqual(store.railAggregate(for: target, source: .bucket(quotaID: fableID), now: now)?.quotaID, fableID)

        // A 5h row the user hid shows no value, like any other hidden quota.
        account.buckets = buckets.map { bucket in
            var copy = bucket
            copy.isEnabled = bucket.kind != .fiveHour
            return copy
        }
        store.accounts = [account]
        XCTAssertNil(store.railAggregate(for: target, source: .fiveHour, now: now))
        XCTAssertNil(store.railDisplayPercent(for: target, source: .fiveHour, now: now))

        // The response no longer has 5h (for example after an upgrade): 5h choices,
        // including one pinned to the vanished 5h quota ID, use 1w (the all-model
        // limit, first after 5h in the display order).
        account.buckets = buckets.filter { $0.kind != .fiveHour }
        store.accounts = [account]
        for source in [RailQuotaSource.fiveHour, .bucket(quotaID: fiveHourID)] {
            let aggregate = try XCTUnwrap(store.railAggregate(for: target, source: source, now: now))
            XCTAssertEqual(aggregate.quotaID, weeklyID)
            XCTAssertEqual(aggregate.label, "1w")
            XCTAssertEqual(store.railDisplayPercent(for: target, source: source, now: now) ?? -1, 0.21, accuracy: 0.0001)
            XCTAssertEqual(store.railResetDate(for: target, source: source, now: now), date("2026-11-18T01:00:00Z"))
        }
        XCTAssertEqual(store.railResetDate(for: target, source: store.railTimeSource(for: target), now: now),
                       date("2026-11-18T01:00:00Z"))
        // A slot the user set to fable keeps fable.
        XCTAssertEqual(store.railAggregate(for: target, source: .bucket(quotaID: fableID), now: now)?.quotaID, fableID)
        XCTAssertEqual(store.railDisplayPercent(for: target, source: .bucket(quotaID: fableID), now: now) ?? -1,
                       0.07, accuracy: 0.0001)
        // A missing non-5h quota stays selected (no value) until it returns.
        XCTAssertNil(store.railAggregate(for: target, source: .bucket(quotaID: "claude-seven-day-opus"), now: now))

        // Without 1w (hidden here), 5h falls back to fable.
        account.buckets = buckets.filter { $0.kind != .fiveHour }.map { bucket in
            var copy = bucket
            copy.isEnabled = bucket.quotaID != weeklyID
            return copy
        }
        store.accounts = [account]
        XCTAssertEqual(store.railAggregate(for: target, source: .fiveHour, now: now)?.quotaID, fableID)
        XCTAssertEqual(store.railDisplayPercent(for: target, source: .fiveHour, now: now) ?? -1, 0.07, accuracy: 0.0001)
        XCTAssertEqual(store.railResetDate(for: target, source: .fiveHour, now: now), date("2026-11-17T01:00:00Z"))

        // With neither (only an empty Ultra 5h), it behaves like Auto and shows no hidden value.
        account.claudePlan = plan("ultra")
        account.buckets = [UsageBucket(quotaID: fiveHourID, label: "5h", kind: .fiveHour, percentUsed: 0)]
        store.accounts = [account]
        XCTAssertNil(store.railAggregate(for: target, source: .fiveHour, now: now))
        XCTAssertEqual(store.railDisplayPercent(for: target, source: .fiveHour, now: now),
                       store.railDisplayPercent(for: target, source: .automatic, now: now))
        XCTAssertNil(store.railDisplayPercent(for: target, source: .fiveHour, now: now))
        XCTAssertNil(store.railResetDate(for: target, source: .fiveHour, now: now))
    }

    func testClaudeQuotaOptionsOfferFiveHourOnlyWhenTheResponseHasIt() throws {
        let buckets = try legacyBuckets()
        let fiveHourID = try XCTUnwrap(buckets.first(where: { $0.kind == .fiveHour })?.quotaID)
        let weeklyID = try XCTUnwrap(buckets.first(where: { $0.kind == .weekly })?.quotaID)
        let fableID = try XCTUnwrap(buckets.first(where: { $0.model == "Fable" })?.quotaID)

        let withFiveHour = RailQuotaSource.options(buckets: buckets, selection: nil, allowNone: true, provider: .claude,
                                                   claudePlan: plan("max", "default_claude_max_20x"))
        XCTAssertEqual(withFiveHour, [
            .none, .automatic, .fiveHour, .weekly,
            .bucket(quotaID: fiveHourID), .bucket(quotaID: weeklyID), .bucket(quotaID: fableID)
        ])

        let withoutFiveHour = RailQuotaSource.options(buckets: buckets.filter { $0.kind != .fiveHour }, selection: nil,
                                                      allowNone: true, provider: .claude, claudePlan: plan("ultra"))
        XCTAssertEqual(withoutFiveHour, [.none, .automatic, .weekly, .bucket(quotaID: weeklyID), .bucket(quotaID: fableID)])

        // Ultra with an empty 5h offers the same as no 5h; with real usage it offers 5h.
        let emptyFiveHour = buckets.map { bucket -> UsageBucket in
            guard bucket.kind == .fiveHour else { return bucket }
            var empty = bucket
            empty.percentUsed = 0
            empty.resetsAt = nil
            return empty
        }
        XCTAssertEqual(RailQuotaSource.options(buckets: emptyFiveHour, selection: nil, allowNone: true, provider: .claude,
                                               claudePlan: plan("ultra")), withoutFiveHour)
        XCTAssertEqual(RailQuotaSource.options(buckets: buckets, selection: nil, allowNone: true, provider: .claude,
                                               claudePlan: plan("ultra")), withFiveHour)
        // A saved 5h selection stays listed while 5h is absent.
        XCTAssertEqual(RailQuotaSource.options(buckets: buckets.filter { $0.kind != .fiveHour }, selection: .fiveHour,
                                               allowNone: false, provider: .claude).last, .fiveHour)
    }

    func testClaudeFiveHourFollowsPlanChangesAcrossRefreshes() async throws {
        final class Script {
            var date: Date
            var buckets: [UsageBucket] = []
            var plan: ClaudePlanInfo?
            init(date: Date) { self.date = date }
        }
        let suiteName = "UsageDockTests.ClaudePlanChange.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let parsed = try legacyBuckets()
        let script = Script(date: now)
        let store = UsageStore(defaults: defaults, now: { script.date }, usageFetcher: { account in
            UsageAccount(provider: .claude, name: account.name, claudePlan: script.plan, buckets: script.buckets)
        })
        let account = UsageAccount(provider: .claude, name: "Claude", source: .profile, buckets: [])
        store.accounts = [account]
        let target = RailDisplayTarget.account(id: account.id, provider: .claude)

        func refresh(buckets: [UsageBucket], plan: ClaudePlanInfo?) async {
            script.buckets = buckets
            script.plan = plan
            script.date.addTimeInterval(10 * 60)
            await store.refreshProvider(.claude)
        }
        func persisted() throws -> UsageAccount {
            let data = try XCTUnwrap(defaults.data(forKey: "UsageDock.accounts.v3"))
            return try XCTUnwrap(JSONDecoder().decode([UsageAccount].self, from: data).first)
        }

        // Max 5x reports 5h.
        await refresh(buckets: parsed, plan: plan("max", "default_claude_max_5x"))
        XCTAssertEqual(store.summary(for: target, now: now).aggregates.map(\.label), ["5h", "1w", "fable"])
        XCTAssertEqual(store.accounts[0].claudePlan?.displayName, "Max 5x")
        XCTAssertEqual(store.accounts[0].claudePlan?.checkedAt, script.date)
        XCTAssertTrue(try persisted().buckets.contains { $0.kind == .fiveHour })

        // Upgrade: the response drops 5h, so the row and the stored window go away.
        await refresh(buckets: parsed.filter { $0.kind != .fiveHour }, plan: plan("ultra"))
        XCTAssertEqual(store.summary(for: target, now: now).aggregates.map(\.label), ["1w", "fable"])
        XCTAssertFalse(store.accounts[0].buckets.contains { $0.kind == .fiveHour })
        XCTAssertFalse(try persisted().buckets.contains { $0.kind == .fiveHour })
        XCTAssertEqual(try persisted().claudePlan?.displayName, "Ultra")
        XCTAssertEqual(store.railAggregate(for: target, source: .fiveHour, now: now)?.label, "1w")

        // Downgrade: 5h is back on the next fetch, even if the token still says Ultra.
        await refresh(buckets: parsed, plan: plan("ultra"))
        XCTAssertEqual(store.summary(for: target, now: now).aggregates.map(\.label), ["5h", "1w", "fable"])
        XCTAssertEqual(store.railAggregate(for: target, source: .fiveHour, now: now)?.label, "5h")
        XCTAssertTrue(try persisted().buckets.contains { $0.kind == .fiveHour })

        await refresh(buckets: parsed, plan: plan("pro"))
        XCTAssertEqual(try persisted().claudePlan?.displayName, "Pro")

        // A fetch without plan metadata keeps the last known plan; 5h still follows the response.
        await refresh(buckets: parsed.filter { $0.kind != .fiveHour }, plan: nil)
        XCTAssertEqual(store.accounts[0].claudePlan?.displayName, "Pro")
        XCTAssertEqual(store.summary(for: target, now: now).aggregates.map(\.label), ["1w", "fable"])
    }

    func testClaudeProfileIsRequestedAfterSignInAndAtMostHourly() async throws {
        final class Clock { var date: Date; init(_ date: Date) { self.date = date } }
        let suiteName = "UsageDockTests.ClaudeProfileCadence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let clock = Clock(now)
        var failure: Error?
        let store = UsageStore(defaults: defaults, now: { clock.date }, usageFetcher: { account in
            if let failure { throw failure }
            var fetched = account
            fetched.claudePlan = ClaudePlanInfo.make(subscriptionType: "max", rateLimitTier: nil, checkedAt: clock.date)
            return fetched
        })
        let account = UsageAccount(provider: .claude, name: "Claude", source: .profile, buckets: [])
        store.accounts = [account]

        // A new account asks on its first fetch.
        XCTAssertTrue(store.shouldRequestClaudeProfile(for: store.accounts[0]))
        await store.refreshProvider(.claude)
        XCTAssertEqual(store.accounts[0].claudePlan?.profileCheckedAt, clock.date)
        XCTAssertFalse(store.shouldRequestClaudeProfile(for: store.accounts[0]))
        clock.date.addTimeInterval(59 * 60)
        XCTAssertFalse(store.shouldRequestClaudeProfile(for: store.accounts[0]))
        clock.date.addTimeInterval(2 * 60)
        XCTAssertTrue(store.shouldRequestClaudeProfile(for: store.accounts[0]))

        // The saved check time survives a relaunch.
        await store.refreshProvider(.claude)
        let relaunched = UsageStore(defaults: defaults, now: { clock.date }, usageFetcher: { $0 })
        XCTAssertFalse(relaunched.shouldRequestClaudeProfile(for: relaunched.accounts[0]))

        // After the login expired, the first fetch after signing in asks again.
        failure = UsageAdapterError.authenticationExpired("fixture")
        clock.date.addTimeInterval(10 * 60)
        await store.refreshProvider(.claude)
        XCTAssertTrue(store.isClaudeAuthenticationFailed(store.accounts[0]))
        XCTAssertTrue(store.shouldRequestClaudeProfile(for: store.accounts[0]))
        failure = nil
        clock.date.addTimeInterval(60)
        await store.refreshProvider(.claude)
        XCTAssertEqual(store.accounts[0].claudePlan?.profileCheckedAt, clock.date)
        XCTAssertFalse(store.shouldRequestClaudeProfile(for: store.accounts[0]))

        // Other providers never ask.
        XCTAssertFalse(store.shouldRequestClaudeProfile(for: UsageAccount(provider: .codex, name: "Codex", buckets: [])))
    }

    func testKimiAndCodexKeepFiveHourRowsOrderAndRailSource() throws {
        let suiteName = "UsageDockTests.ClaudeUltraOtherProviders.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let kimi = UsageAccount(provider: .kimi, name: "Allegro", source: .currentSession, buckets: [
            UsageBucket(quotaID: "kimi-300", label: "5h Code", kind: .fiveHour, percentUsed: 0.12,
                        resetsAt: now.addingTimeInterval(7_200)),
            UsageBucket(quotaID: "kimi-weekly", label: "1w Code", kind: .weekly, percentUsed: 0.3,
                        resetsAt: now.addingTimeInterval(86_400))
        ])
        let codexBuckets = try CodexUsageAdapter.parseUsage(data: jsonData([
            "rate_limit": [
                "primary_window": ["used_percent": 40, "limit_window_seconds": 18000, "reset_at": 1794452400],
                "secondary_window": ["used_percent": 20, "limit_window_seconds": 604800, "reset_at": 1794963600]
            ]
        ]))
        let codex = UsageAccount(provider: .codex, name: "Codex", source: .currentSession, buckets: codexBuckets)
        let store = UsageStore(defaults: defaults)
        store.accounts = [kimi, codex]
        store.railPercentSource = .fiveHour

        let expectations: [(account: UsageAccount, labels: [String], fiveHourID: String, percent: Double)] = [
            (kimi, ["5h Code", "1w Code"], "kimi-300", 0.12),
            (codex, ["5h", "1w"], "codex-general-18000", 0.4)
        ]
        for item in expectations {
            let target = RailDisplayTarget.account(id: item.account.id, provider: item.account.provider)
            let summary = store.summary(for: target, now: now)
            XCTAssertEqual(summary.aggregates.map(\.label), item.labels)
            XCTAssertEqual(summary.aggregates.first?.kind, .fiveHour)
            XCTAssertEqual(HoverDetailMetrics.height(rowCount: summary.aggregates.count), 194)
            for source in [RailQuotaSource.fiveHour, .bucket(quotaID: item.fiveHourID)] {
                XCTAssertEqual(store.railAggregate(for: target, source: source, now: now)?.quotaID, item.fiveHourID)
                XCTAssertEqual(store.railDisplayPercent(for: target, source: source, now: now) ?? -1, item.percent, accuracy: 0.0001)
            }
            XCTAssertEqual(store.railPercentSource(for: target), .fiveHour)
            let options = RailQuotaSource.options(
                buckets: item.account.buckets,
                selection: nil,
                allowNone: false,
                provider: item.account.provider
            )
            XCTAssertTrue(options.contains(.fiveHour))
            XCTAssertTrue(options.contains(.bucket(quotaID: item.fiveHourID)))
        }
    }
}

final class ClaudePlanInfoTests: XCTestCase {
    private let checkedAt = Date(timeIntervalSince1970: 1_794_441_600)
    private let endpoint = URL(string: "https://fixture.invalid/oauth")!

    func testDisplayNameFromSubscriptionTypeAndRateLimitTier() {
        let cases: [(String?, String?, String?)] = [
            ("pro", nil, "Pro"),
            ("pro", "default_claude_ai", "Pro"),
            ("max", "default_claude_max_5x", "Max 5x"),
            ("max", "default_claude_max_20x", "Max 20x"),
            (nil, "default_claude_max_20x", "Max 20x"),
            ("max", nil, "Max"),
            ("ultra", nil, "Ultra"),
            ("max", "default_claude_ultra", "Ultra"),
            ("claude_max", nil, "Max"),
            ("team", nil, "Team"),
            ("claude_enterprise", nil, "Enterprise"),
            ("some_new_plan", nil, "Some New Plan"),
            (nil, nil, nil),
            ("", "  ", nil),
            (nil, "default_claude_ai", nil)
        ]
        for (type, tier, expected) in cases {
            XCTAssertEqual(ClaudePlanInfo.displayName(subscriptionType: type, rateLimitTier: tier), expected,
                           "\(type ?? "nil") / \(tier ?? "nil")")
            XCTAssertEqual(ClaudePlanInfo.make(subscriptionType: type, rateLimitTier: tier, checkedAt: checkedAt)?.displayName,
                           expected)
        }
        let max = ClaudePlanInfo.make(subscriptionType: " max ", rateLimitTier: "default_claude_max_5x", checkedAt: checkedAt)
        XCTAssertEqual(max?.subscriptionType, "max")
        XCTAssertEqual(max?.rateLimitTier, "default_claude_max_5x")
        XCTAssertEqual(max?.checkedAt, checkedAt)
        XCTAssertNil(max?.profileCheckedAt)
        XCTAssertEqual(max?.isUltra, false)
        XCTAssertEqual(ClaudePlanInfo.make(subscriptionType: "ultra", rateLimitTier: nil, checkedAt: checkedAt)?.isUltra, true)
        XCTAssertEqual(ClaudePlanInfo.make(subscriptionType: "max", rateLimitTier: "claude_ultra", checkedAt: checkedAt)?.isUltra, true)
    }

    func testAccountsSavedBeforePlanInfoStillDecode() throws {
        let id = UUID()
        let legacy: [[String: Any]] = [[
            "id": id.uuidString, "provider": "claude", "name": "Old", "isEnabled": true, "source": "profile",
            "buckets": [["id": UUID().uuidString, "quotaID": "claude-seven-day", "label": "1w", "kind": "weekly",
                         "percentUsed": 0.2, "isEnabled": true]]
        ]]
        let data = try JSONSerialization.data(withJSONObject: legacy)
        let decoded = try JSONDecoder().decode([UsageAccount].self, from: data)
        XCTAssertEqual(decoded.first?.id, id)
        XCTAssertNil(decoded.first?.claudePlan)

        // Partial or malformed plan values decode with defaults instead of failing the list.
        var partial = legacy
        partial[0]["claudePlan"] = ["displayName": "Max 5x", "checkedAt": "not-a-date", "rateLimitTier": 5]
        let partialDecoded = try JSONDecoder().decode([UsageAccount].self, from: JSONSerialization.data(withJSONObject: partial))
        XCTAssertEqual(partialDecoded.first?.claudePlan?.displayName, "Max 5x")
        XCTAssertNil(partialDecoded.first?.claudePlan?.rateLimitTier)
        XCTAssertEqual(partialDecoded.first?.claudePlan?.checkedAt, .distantPast)

        // Round trip keeps every field.
        var account = try XCTUnwrap(decoded.first)
        account.claudePlan = ClaudePlanInfo(subscriptionType: "max", rateLimitTier: "default_claude_max_20x",
                                            displayName: "Max 20x", checkedAt: checkedAt, profileCheckedAt: checkedAt)
        let roundTrip = try JSONDecoder().decode(UsageAccount.self, from: JSONEncoder().encode(account))
        XCTAssertEqual(roundTrip, account)
    }

    @MainActor
    func testStoreLoadsAccountsSavedBeforePlanInfo() throws {
        let suite = "UsageDockTests.ClaudePlanLegacy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy: [[String: Any]] = [[
            "id": UUID().uuidString, "provider": "claude", "name": "Old", "isEnabled": true, "source": "profile",
            "buckets": []
        ]]
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "UsageDock.accounts.v3")
        let store = UsageStore(defaults: defaults)
        XCTAssertEqual(store.accounts.map(\.name), ["Old"])
        XCTAssertNil(store.accounts.first?.claudePlan)
    }

    func testProfileParserReadsOnlyPlanFields() throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "account": ["uuid": "fixture-account", "email": "fixture@example.invalid", "has_claude_max": true],
            "organization": ["uuid": "fixture-org", "name": "Fixture", "organization_type": "claude_max",
                             "rate_limit_tier": "default_claude_max_20x"]
        ])
        let hint = try XCTUnwrap(ClaudeUsageAdapter.parseProfile(data: body))
        XCTAssertEqual(hint, ClaudeCredentialPlanHint(subscriptionType: "max", rateLimitTier: "default_claude_max_20x"))

        let flagsOnly = try JSONSerialization.data(withJSONObject: ["account": ["has_claude_pro": true]])
        XCTAssertEqual(ClaudeUsageAdapter.parseProfile(data: flagsOnly)?.subscriptionType, "pro")
        XCTAssertNil(ClaudeUsageAdapter.parseProfile(data: Data("not json".utf8)))
        XCTAssertNil(ClaudeUsageAdapter.parseProfile(data: Data("{}".utf8)))
    }

    private func resolver(subscriptionType: String?, rateLimitTier: String?) throws -> ClaudeCredentialResolver {
        var oauth: [String: Any] = ["accessToken": "fixture-access", "expiresAt": 20_000.0]
        if let subscriptionType { oauth["subscriptionType"] = subscriptionType }
        if let rateLimitTier { oauth["rateLimitTier"] = rateLimitTier }
        let data = try JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
        let record = ClaudeCredentialStore.CredentialRecord(
            data: data, target: .init(account: "fixture", sourceFingerprint: UUID().uuidString)
        )
        return ClaudeCredentialResolver(records: { _, _ in [record] }, runCLI: { _ in .unavailable },
                                        now: { Date(timeIntervalSince1970: 10_000) })
    }

    private func usageResponse(_ token: String) -> (Data, URLResponse) {
        (Data(#"{"five_hour":{"utilization":40},"seven_day":{"utilization":10}}"#.utf8),
         HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    func testAdapterTakesPlanFromTheCredentialItAlreadyRead() async throws {
        var reads = 0
        let base = try resolver(subscriptionType: "max", rateLimitTier: "default_claude_max_5x")
        let adapter = ClaudeUsageAdapter(resolver: base, requestUsage: { token in
            reads += 1
            return self.usageResponse(token)
        })
        let fetched = try await adapter.fetchAccounts()
        let account = try XCTUnwrap(fetched.first)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(account.claudePlan?.displayName, "Max 5x")
        XCTAssertEqual(account.claudePlan?.subscriptionType, "max")
        XCTAssertEqual(account.buckets.map(\.kind), [.fiveHour, .weekly])
        // Plan data never carries the token.
        let encoded = String(decoding: try JSONEncoder().encode(account), as: UTF8.self)
        XCTAssertFalse(encoded.contains("fixture-access"))
        let hint = await base.planHint(accessToken: "fixture-access")
        XCTAssertEqual(hint?.rateLimitTier, "default_claude_max_5x")
        let other = await base.planHint(accessToken: "another-token")
        XCTAssertNil(other)
    }

    func testProfileOverridesCredentialPlanAndFailuresFallBack() async throws {
        let profileBody = try JSONSerialization.data(withJSONObject: [
            "organization": ["organization_type": "claude_max", "rate_limit_tier": "default_claude_max_20x"]
        ])
        let ok = (profileBody, HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: nil)! as URLResponse)
        let serverError = (Data("{}".utf8), HTTPURLResponse(url: endpoint, statusCode: 500, httpVersion: nil, headerFields: nil)! as URLResponse)
        let garbage = (Data("<html>".utf8), HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: nil)! as URLResponse)

        let scenarios: [(result: Result<(Data, URLResponse), Error>, expected: String)] = [
            (.success(ok), "Max 20x"),
            (.success(serverError), "Pro"),
            (.success(garbage), "Pro"),
            (.failure(URLError(.notConnectedToInternet)), "Pro")
        ]
        for scenario in scenarios {
            var profileTokens: [String] = []
            let adapter = ClaudeUsageAdapter(
                resolver: try resolver(subscriptionType: "pro", rateLimitTier: nil),
                requestUsage: { self.usageResponse($0) },
                requestProfile: { token in
                    profileTokens.append(token)
                    return try scenario.result.get()
                }
            )
            // A profile failure never fails the usage fetch.
            let fetched = try await adapter.fetchAccounts()
            let account = try XCTUnwrap(fetched.first)
            XCTAssertEqual(profileTokens, ["fixture-access"])
            XCTAssertEqual(account.claudePlan?.displayName, scenario.expected)
            XCTAssertEqual(account.buckets.count, 2)
        }

        // No credential metadata and no profile: no plan, usage still works.
        let bare = ClaudeUsageAdapter(
            resolver: try resolver(subscriptionType: nil, rateLimitTier: nil),
            requestUsage: { self.usageResponse($0) },
            requestProfile: { _ in throw URLError(.timedOut) }
        )
        let bareFetched = try await bare.fetchAccounts()
        let account = try XCTUnwrap(bareFetched.first)
        XCTAssertNil(account.claudePlan)
        XCTAssertEqual(account.buckets.count, 2)
    }

    func testUsageFailureSkipsTheProfileRequest() async throws {
        var profileCalls = 0
        let adapter = ClaudeUsageAdapter(
            resolver: try resolver(subscriptionType: "max", rateLimitTier: nil),
            requestUsage: { _ in
                (Data(), HTTPURLResponse(url: self.endpoint, statusCode: 429, httpVersion: nil,
                                         headerFields: ["Retry-After": "60"])!)
            },
            requestProfile: { _ in
                profileCalls += 1
                throw URLError(.cancelled)
            }
        )
        do { _ = try await adapter.fetchAccounts(); XCTFail("Expected rate limit") } catch {}
        XCTAssertEqual(profileCalls, 0)
    }
}

@MainActor
final class KimiRailDefaultsTests: XCTestCase {
    func testCompactRailTileFitsCalculatedHeightAndKeepsUserSpacing() {
        let summary = ProviderUsageSummary(provider: .kimi, aggregates: [], pressurePercent: nil)
        for showRing in [false, true] {
            for fontSize in [7.0, 11.0, 20.0] {
              for scale in [0.45, 1.0, 1.45] {
                let tile = ProviderUsageTile(
                    target: .account(id: UUID(), provider: .kimi), summary: summary,
                    displayName: "Allegro", displayPercent: 0.8, outerRingPercent: 0.8,
                    innerRingPercent: 0.4, remainingTimeText: "1d 23h", failureLabel: nil,
                    presentationMode: .used, multiplier: nil, accentHex: nil, isHovered: false,
                    showPercent: true, showRing: showRing, showOuterRing: true, showInnerRing: true,
                    showRemainingTime: true, showMultiplier: false, backplateEnabled: true,
                    autoContrast: false, theme: .dark, iconSize: 24, percentFontSize: CGFloat(fontSize),
                    accountLabelFontSize: CGFloat(fontSize), remainingTimeFontSize: CGFloat(fontSize),
                    showTitle: true, titleWidth: 120, timeWidth: 120, scale: CGFloat(scale)
                )
                let view = NSHostingView(rootView: tile)
                let allocated = RailMetrics.rowHeight(scale: scale, showRing: showRing, showPercent: true,
                    showRemainingTime: true, remainingTimeFontSize: fontSize, percentFontSize: fontSize,
                    showTitle: true, titleFontSize: fontSize)
                XCTAssertLessThanOrEqual(view.fittingSize.height, allocated + 0.5,
                                         "ring=\(showRing), font=\(fontSize), scale=\(scale)")
              }
            }
        }
        let base = RailMetrics.contentHeight(entryCount: 5, scale: 1, itemSpacing: 0, innerPaddingY: 0,
                                             showRing: true, showPercent: true)
        let customized = RailMetrics.contentHeight(entryCount: 5, scale: 1, itemSpacing: 7, innerPaddingY: 9,
                                                   showRing: true, showPercent: true)
        XCTAssertEqual(customized - base, 4 * 7 + 2 * 9, accuracy: 0.001)
        XCTAssertEqual(HoverDetailMetrics.height(rowCount: 0), 158)
        XCTAssertEqual(HoverDetailMetrics.height(rowCount: 2), 194)
        XCTAssertEqual(HoverDetailMetrics.height(rowCount: 7), 424)
        XCTAssertEqual(HoverDetailMetrics.height(rowCount: 8), 424)
    }

    func testCompactHoverFitsEmptyAndSevenRowContent() {
        let suiteName = "UsageDockTests.CompactHover.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        store.railItemSpacing = 7
        store.railInnerPaddingY = 9
        for count in [0, 1, 2, 7] {
            let buckets = (0..<count).map { index in
                UsageBucket(quotaID: "fixture-\(index)", label: "Quota \(index)", kind: .custom, percentUsed: 0.25)
            }
            let account = UsageAccount(provider: .kimi, name: "Allegro", source: .profile, buckets: buckets)
            store.accounts = [account]
            let detail = ProviderDetailView(target: .account(id: account.id, provider: .kimi), edge: .left, usageStore: store)
            let content = detail.content.frame(width: 340).fixedSize(horizontal: false, vertical: true)
            let view = NSHostingView(rootView: content)
            XCTAssertLessThanOrEqual(view.fittingSize.height + 22, HoverDetailMetrics.height(rowCount: count) + 0.5,
                                     "row count: \(count)")
        }
        let restored = UsageStore(defaults: defaults)
        XCTAssertEqual(restored.railItemSpacing, 7)
        XCTAssertEqual(restored.railInnerPaddingY, 9)
    }

    func testAccountEditorDisplaysDuplicateWarning() {
        let account = UsageAccount(provider: .kimi, name: "Vivace", source: .profile, buckets: [])
        func editor(_ warning: String?) -> some View {
            AccountEditor(account: .constant(account), statusText: "", presentationMode: .used,
                          canMoveUp: false, canMoveDown: false, supportsMultiplier: false,
                          multiplierDetectionText: nil, onMoveUp: {}, onMoveDown: {},
                          onAutoDetectMultiplier: {}, onDelete: {}, duplicateLoginWarning: warning)
                .frame(width: 800).fixedSize(horizontal: false, vertical: true)
        }
        let withoutWarning = NSHostingView(rootView: editor(nil)).fittingSize.height
        let withWarning = NSHostingView(rootView: editor("Allegro と同じ Kimi アカウントです。別のアカウントでログインしてください。"))
            .fittingSize.height
        XCTAssertGreaterThan(withWarning, withoutWarning)
    }

    func testFiveAccountRailAndTwoWindowHoverRender() throws {
        let suiteName = "UsageDockTests.FiveAccountRail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UsageStore(defaults: defaults)
        let placement = PlacementStore(defaults: defaults)
        store.railShowTitle = true
        store.railShowRemainingTime = true
        let accounts = [(ProviderID.claude, "Claude"), (.codex, "Codex"), (.grok, "Grok"),
                        (.kimi, "Vivace"), (.kimi, "Allegro")].enumerated().map { index, item in
            UsageAccount(provider: item.0, name: item.1, source: .profile, buckets: [
                UsageBucket(quotaID: "5h", label: "5h Code", kind: .fiveHour,
                            percentUsed: Double(index + 1) * 0.1, resetsAt: Date().addingTimeInterval(7200)),
                UsageBucket(quotaID: "weekly", label: "1w Code", kind: .weekly,
                            percentUsed: Double(index + 1) * 0.12, resetsAt: Date().addingTimeInterval(86400))
            ])
        }
        store.accounts = accounts
        XCTAssertEqual(store.railTargets().count, 5)

        func capture<V: View>(_ content: V, size: CGSize, name: String) throws {
            let view = NSHostingView(rootView: content.frame(width: size.width, height: size.height))
            view.frame = NSRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        let railSize = RailMetrics.windowSize(
            entryCount: 5, scale: store.railScale, itemSpacing: store.railItemSpacing,
            innerPaddingY: store.railInnerPaddingY, showRing: store.railShowRing,
            showPercent: store.railShowPercent, showMultiplier: store.railShowMultiplier,
            showRemainingTime: store.railShowRemainingTime, remainingTimeFontSize: store.railRemainingTimeFontSize,
            iconSize: store.railIconSize, percentFontSize: store.railPercentFontSize,
            showTitle: store.railShowTitle, titleFontSize: store.railAccountLabelFontSize,
            titleWidth: store.railTitleWidth, timeWidth: store.railTimeWidth
        )
        try capture(RailView(usageStore: store, placement: placement, onTargetHover: { _, _ in },
                             onDragCanvasWidthChange: { _, _ in }, onDragVerticalPositionChange: { _ in },
                             onOpenSettings: {}), size: railSize, name: "Five account rail")
        let target = RailDisplayTarget.account(id: accounts[3].id, provider: .kimi)
        try capture(ProviderDetailView(target: target, edge: .right, usageStore: store),
                    size: CGSize(width: 390, height: HoverDetailMetrics.height(rowCount: 2)),
                    name: "Kimi two window hover")
    }

    func testKimiAutomaticDefaultsPreferEnabledTotalAndPreserveExplicitSources() throws {
        let suiteName = "UsageDockTests.KimiRailDefaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let total = UsageBucket(
            quotaID: "kimi-total",
            label: "Total",
            kind: .custom,
            percentUsed: 0.029,
            resetsAt: Date(timeIntervalSince1970: 1_794_066_660.685263)
        )
        let fiveHour = UsageBucket(
            quotaID: "kimi-300",
            label: "5h Code",
            kind: .fiveHour,
            percentUsed: 0.12
        )
        let weekly = UsageBucket(
            quotaID: "kimi-weekly",
            label: "1w Code",
            kind: .weekly,
            percentUsed: 0.0001
        )
        var account = UsageAccount(
            provider: .kimi,
            name: "Kimi",
            source: .currentSession,
            buckets: [total, fiveHour, weekly]
        )
        let store = UsageStore(defaults: defaults)
        store.accounts = [account]
        let providerTarget = RailDisplayTarget.provider(.kimi)
        XCTAssertEqual(store.railPercentSource(for: providerTarget), .bucket(quotaID: "kimi-total"))
        XCTAssertEqual(store.railOuterRingSource(for: providerTarget), .bucket(quotaID: "kimi-total"))

        account.railPercentSource = .fiveHour
        account.railOuterRingSource = .weekly
        store.accounts = [account]
        let accountTarget = RailDisplayTarget.account(id: account.id, provider: .kimi)
        XCTAssertEqual(store.railPercentSource(for: accountTarget), .fiveHour)
        XCTAssertEqual(store.railOuterRingSource(for: accountTarget), .weekly)

        account.railPercentSource = nil
        account.railOuterRingSource = nil
        store.accounts = [account]
        store.railPercentSource = .fiveHour
        store.railOuterRingSource = .weekly
        XCTAssertEqual(store.railPercentSource(for: providerTarget), .fiveHour)
        XCTAssertEqual(store.railOuterRingSource(for: providerTarget), .weekly)

        var disabledTotal = account
        disabledTotal.buckets[disabledTotal.buckets.firstIndex(where: { $0.quotaID == "kimi-total" })!].isEnabled = false
        store.railPercentSource = .automatic
        store.railOuterRingSource = .automatic
        store.accounts = [disabledTotal]
        XCTAssertEqual(store.railPercentSource(for: providerTarget), .automatic)
        XCTAssertEqual(store.railOuterRingSource(for: providerTarget), .automatic)
    }
}

final class RailMotionRuntimeTests: XCTestCase {
    func testSurfaceBreakAndDockThresholdsStaySeparated() {
        XCTAssertEqual(RailMotionRuntime.detachStart, 0.12, accuracy: 0.0001)
        XCTAssertEqual(RailMotionRuntime.surfaceBreakThreshold, 0.30, accuracy: 0.0001)
        XCTAssertEqual(RailMotionRuntime.dockThreshold, 0.50, accuracy: 0.0001)
        XCTAssertEqual(RailMotionRuntime.detachThreshold, 0.30, accuracy: 0.0001)
    }

    func testFastPullCarriesMoreKineticEnergyThanSlowPull() {
        var slow = RailMotionRuntime()
        slow.begin(verticalPosition: 0.5, timestamp: 0.001)
        _ = slow.updateDrag(
            outwardDistance: 0,
            screenProgress: 0,
            screenWidth: 1_440,
            verticalTarget: 0.5,
            timestamp: 0.011
        )
        let slowFrame = slow.updateDrag(
            outwardDistance: 140,
            screenProgress: 0.20,
            screenWidth: 1_440,
            verticalTarget: 0.5,
            timestamp: 0.211
        )

        var fast = RailMotionRuntime()
        fast.begin(verticalPosition: 0.5, timestamp: 0.001)
        _ = fast.updateDrag(
            outwardDistance: 0,
            screenProgress: 0,
            screenWidth: 1_440,
            verticalTarget: 0.5,
            timestamp: 0.011
        )
        let fastFrame = fast.updateDrag(
            outwardDistance: 140,
            screenProgress: 0.20,
            screenWidth: 1_440,
            verticalTarget: 0.5,
            timestamp: 0.051
        )

        XCTAssertGreaterThan(fastFrame.kinetic, slowFrame.kinetic)
    }

    func testContentClusterTrailsRailBodyDuringPull() {
        var runtime = RailMotionRuntime()
        runtime.begin(verticalPosition: 0.5, timestamp: 0.001)
        _ = runtime.updateDrag(
            outwardDistance: 0,
            screenProgress: 0,
            screenWidth: 1_440,
            verticalTarget: 0.5,
            timestamp: 0.011
        )
        let frame = runtime.updateDrag(
            outwardDistance: 180,
            screenProgress: 0.23,
            screenWidth: 1_440,
            verticalTarget: 0.5,
            timestamp: 0.061
        )

        XCTAssertGreaterThan(frame.canvasExtraWidth, 0)
        XCTAssertGreaterThan(frame.contentTravel, 0)
        XCTAssertLessThan(frame.contentTravel, frame.canvasExtraWidth)
    }

    func testVerticalMotionLagsThenConverges() {
        var runtime = RailMotionRuntime()
        runtime.begin(verticalPosition: 0.2, timestamp: 0.001)
        let first = runtime.updateDrag(
            outwardDistance: 0,
            screenProgress: 0,
            screenWidth: 1_440,
            verticalTarget: 0.8,
            timestamp: 0.021
        )
        XCTAssertGreaterThan(first.verticalPosition, 0.2)
        XCTAssertLessThan(first.verticalPosition, 0.8)

        var frame = first
        for index in 1...90 {
            frame = runtime.updateDrag(
                outwardDistance: 0,
                screenProgress: 0,
                screenWidth: 1_440,
                verticalTarget: 0.8,
                timestamp: 0.021 + Double(index) / 120.0
            )
        }
        XCTAssertEqual(frame.verticalPosition, 0.8, accuracy: 0.01)
    }

    func testReleaseSettlesBackToRestWithVerticalTargetPreserved() {
        var runtime = RailMotionRuntime()
        runtime.begin(verticalPosition: 0.4, timestamp: 0.001)
        _ = runtime.updateDrag(
            outwardDistance: 0,
            screenProgress: 0,
            screenWidth: 1_440,
            verticalTarget: 0.4,
            timestamp: 0.011
        )
        _ = runtime.updateDrag(
            outwardDistance: 190,
            screenProgress: 0.25,
            screenWidth: 1_440,
            verticalTarget: 0.65,
            timestamp: 0.061
        )
        _ = runtime.release(timestamp: 0.071)

        var frame = runtime.frame
        for index in 1...220 {
            frame = runtime.stepTowardRest(timestamp: 0.071 + Double(index) / 120.0)
        }

        XCTAssertTrue(runtime.isSettled)
        XCTAssertLessThan(frame.canvasExtraWidth, 1)
        XCTAssertLessThan(frame.stretch, 0.02)
        XCTAssertEqual(frame.verticalPosition, 0.65, accuracy: 0.01)
    }

    func testSurfaceBreakCreatesIndependentDropAndResidue() {
        var runtime = RailMotionRuntime()
        runtime.begin(
            verticalPosition: 0.5,
            originCenter: CGPoint(x: 80, y: 400),
            timestamp: 0.001
        )
        _ = runtime.updateDrag(
            outwardDistance: 320,
            screenProgress: 0.29,
            screenWidth: 1_440,
            verticalTarget: 0.55,
            timestamp: 0.041
        )
        let broken = runtime.breakSurface(
            floatingCenter: CGPoint(x: 450, y: 430),
            verticalPosition: 0.55,
            timestamp: 0.051
        )

        XCTAssertGreaterThan(broken.residue, 0.5)
        XCTAssertGreaterThan(broken.impact, 0.5)
        XCTAssertEqual(broken.floatingCenterX, 450, accuracy: 1.0)
        XCTAssertEqual(broken.floatingCenterY, 430, accuracy: 1.0)
        XCTAssertLessThan(broken.canvasExtraWidth, 80)
    }

    func testSurfaceBreakPochanImpulseIsEventDrivenRatherThanDistanceDriven() {
        func breakFrame(distance: CGFloat) -> RailMotionFrame {
            var runtime = RailMotionRuntime()
            runtime.begin(
                verticalPosition: 0.5,
                originCenter: CGPoint(x: 80, y: 400),
                timestamp: 0.001
            )
            _ = runtime.updateDrag(
                outwardDistance: 0,
                screenProgress: 0,
                screenWidth: 1_440,
                verticalTarget: 0.5,
                timestamp: 0.011
            )
            _ = runtime.updateDrag(
                outwardDistance: distance,
                screenProgress: 0.29,
                screenWidth: 1_440,
                verticalTarget: 0.5,
                timestamp: 0.041
            )
            return runtime.breakSurface(
                floatingCenter: CGPoint(x: 440, y: 420),
                verticalPosition: 0.5,
                timestamp: 0.051
            )
        }

        let shortPull = breakFrame(distance: 90)
        let longPull = breakFrame(distance: 340)
        XCTAssertGreaterThan(shortPull.impact, 0.75)
        XCTAssertGreaterThan(longPull.impact, 0.75)
        XCTAssertGreaterThan(abs(shortPull.breakPulse), 0.02)
        XCTAssertEqual(shortPull.breakPulse, longPull.breakPulse, accuracy: 0.02)
    }

    func testSurfaceBreakPulseContinuesWithoutFurtherDragDistance() {
        var runtime = RailMotionRuntime()
        runtime.begin(
            verticalPosition: 0.5,
            originCenter: CGPoint(x: 80, y: 400),
            timestamp: 0.001
        )
        _ = runtime.updateDrag(
            outwardDistance: 240,
            screenProgress: 0.29,
            screenWidth: 1_440,
            verticalTarget: 0.5,
            timestamp: 0.041
        )
        let broken = runtime.breakSurface(
            floatingCenter: CGPoint(x: 440, y: 420),
            verticalPosition: 0.5,
            timestamp: 0.051
        )
        var frames: [CGFloat] = [broken.breakPulse]
        for index in 1...24 {
            frames.append(runtime.tickFloating(timestamp: 0.051 + Double(index) / 120.0).breakPulse)
        }
        XCTAssertGreaterThan(frames.map { abs($0) }.max() ?? 0, 0.12)
        XCTAssertGreaterThan(Set(frames.map { Int(($0 * 1_000).rounded()) }).count, 4)
    }

    func testSeededDragDropletsAreDeterministicAndActuallyFall() {
        let first = RailDragDropletEmitter.samples(seed: 0xC0FFEE, elapsed: 0.73, intensity: 0.82)
        let repeated = RailDragDropletEmitter.samples(seed: 0xC0FFEE, elapsed: 0.73, intensity: 0.82)
        let otherSeed = RailDragDropletEmitter.samples(seed: 0xBADF00D, elapsed: 0.73, intensity: 0.82)

        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first, repeated)
        XCTAssertNotEqual(first, otherSeed)
        XCTAssertTrue(first.allSatisfy { $0.yOffset >= 0 && $0.height >= $0.width })
        XCTAssertTrue(first.contains { $0.phase == .falling && $0.yOffset > 2 })
    }

    func testF1721ContentDeformationIsClusterWideAndFreeSideBiased() {
        let weak = RailContentDeformationField.resolve(
            stretch: 0.10,
            neck: 0.04,
            kinetic: 0,
            detach: 0,
            scale: 1,
            attached: true
        )
        let strong = RailContentDeformationField.resolve(
            stretch: 1.15,
            neck: 0.92,
            kinetic: 0.55,
            detach: 0.35,
            scale: 1,
            attached: true
        )

        XCTAssertLessThan(strong.neckZone, strong.midZone)
        XCTAssertLessThan(strong.midZone, strong.freeSideZone)
        XCTAssertGreaterThan(strong.groupScaleX, 1.20)
        XCTAssertLessThan(strong.groupScaleY, 1)
        XCTAssertGreaterThan(strong.freeSideTranslation, weak.freeSideTranslation + 6)
        XCTAssertGreaterThan(strong.bodyPlacementWeight, 0.7)
        XCTAssertGreaterThan(strong.spacingScale, 1)
        XCTAssertLessThan(strong.perspectiveDegrees, 8)
    }

    func testF1720DragVelocityTrackerProducesDirectionalReleaseVector() {
        var tracker = RailDragVelocityTracker()
        tracker.begin(timestamp: 0.001)
        _ = tracker.update(translation: CGSize(width: 42, height: 8), timestamp: 0.031)
        let velocity = tracker.update(translation: CGSize(width: 118, height: 29), timestamp: 0.061)

        XCTAssertGreaterThan(velocity.dx, 500)
        XCTAssertGreaterThan(velocity.dy, 100)
        XCTAssertGreaterThan(velocity.dx, velocity.dy)
    }

    func testF1722DragDropletsFavorHeavyDropsAndIncludeHangingPhase() {
        var samples: [RailDragDropletSample] = []
        for seed in 1...24 {
            samples.append(contentsOf: RailDragDropletEmitter.samples(
                seed: UInt64(seed) * 0x9E37,
                elapsed: 0.73,
                intensity: 0.88
            ))
        }

        let small = samples.filter { $0.sizeClass == .small }.count
        let medium = samples.filter { $0.sizeClass == .medium }.count
        let large = samples.filter { $0.sizeClass == .large }.count
        let hanging = samples.filter { $0.phase == .hanging }
        XCTAssertGreaterThan(samples.count, 20)
        XCTAssertGreaterThan(medium, small * 3)
        XCTAssertGreaterThan(large, small)
        XCTAssertGreaterThan(medium + large, samples.count * 4 / 5)
        XCTAssertFalse(hanging.isEmpty)
        XCTAssertTrue(hanging.allSatisfy { $0.shape == .hangingDrop && abs($0.yOffset) < 0.001 })
        XCTAssertTrue(samples.allSatisfy { $0.height <= $0.width * 1.8 })
    }

    func testF1722AttachedHighVelocityOnlyAddsGentleBackwardDrift() {
        let fastVelocity = CGVector(dx: 1_800, dy: 90)
        var fastSamples: [RailDragDropletSample] = []
        var slowSamples: [RailDragDropletSample] = []
        for seed in 1...18 {
            let value = UInt64(seed) * 0xA24B
            fastSamples.append(contentsOf: RailDragDropletEmitter.samples(
                seed: value,
                elapsed: 0.82,
                intensity: 0.84,
                velocity: fastVelocity
            ))
            slowSamples.append(contentsOf: RailDragDropletEmitter.samples(
                seed: value,
                elapsed: 0.82,
                intensity: 0.84,
                velocity: .zero
            ))
        }

        let fastFalling = fastSamples.filter { $0.phase == .falling }
        let slowFalling = slowSamples.filter { $0.phase == .falling }
        XCTAssertFalse(fastFalling.isEmpty)
        XCTAssertEqual(fastSamples.map(\.sizeClass), slowSamples.map(\.sizeClass))
        let fastMeanX = fastFalling.map(\.xOffset).reduce(0, +) / CGFloat(fastFalling.count)
        let slowMeanX = slowFalling.map(\.xOffset).reduce(0, +) / CGFloat(slowFalling.count)
        XCTAssertLessThan(fastMeanX, slowMeanX - 4)
        XCTAssertGreaterThan(fastMeanX, -45)
    }

    func testF1721NeckGeometryAndBodyPlacementFollowSameThroat() {
        let rect = CGRect(x: 0, y: 0, width: 420, height: 238)
        let right = RailNeckGeometryResolver.resolve(
            in: rect,
            edge: .right,
            screenEdgeAmount: 0.55,
            screenEdgeCurvature: -0.45,
            innerEdgeAmount: -0.18,
            cornerRadius: 28,
            scallopDepth: 28,
            smoothing: 0.78,
            stretchAmount: 1.08,
            neckAmount: 0.91,
            kineticAmount: 0.42,
            screenEdgeOutset: 4,
            renderInset: 3
        )
        let left = RailNeckGeometryResolver.resolve(
            in: rect,
            edge: .left,
            screenEdgeAmount: 0.55,
            screenEdgeCurvature: -0.45,
            innerEdgeAmount: -0.18,
            cornerRadius: 28,
            scallopDepth: 28,
            smoothing: 0.78,
            stretchAmount: 1.08,
            neckAmount: 0.91,
            kineticAmount: 0.42,
            screenEdgeOutset: 4,
            renderInset: 3
        )

        XCTAssertEqual(right, left)
        XCTAssertGreaterThan(right.distanceFromScreen, 40)
        XCTAssertLessThan(right.distanceFromScreen, rect.width * 0.57)
        XCTAssertGreaterThan(right.thickness, 1.5)
        XCTAssertLessThan(right.thickness, rect.height * 0.35)
        XCTAssertEqual(right.centerY, rect.midY, accuracy: 1.5)

        let renderedContentWidth: CGFloat = 92
        let rightOffset = RailContentBodyPlacement.targetOffset(
            railWidth: rect.width,
            renderedContentWidth: renderedContentWidth,
            neckDistanceFromScreen: right.distanceFromScreen,
            edge: .right,
            freeSideWeight: 0.92,
            borderPadding: 3
        )
        let leftOffset = RailContentBodyPlacement.targetOffset(
            railWidth: rect.width,
            renderedContentWidth: renderedContentWidth,
            neckDistanceFromScreen: left.distanceFromScreen,
            edge: .left,
            freeSideWeight: 0.92,
            borderPadding: 3
        )
        XCTAssertLessThan(rightOffset, 0)
        XCTAssertGreaterThan(leftOffset, 0)
        XCTAssertEqual(abs(rightOffset), abs(leftOffset), accuracy: 0.001)
        XCTAssertLessThan(abs(rightOffset), rect.width * 0.5 - renderedContentWidth * 0.5)
    }

    func testF1722FloatingDropletsTrailGentlyAndStillHangAtLowSpeed() {
        let fastVelocity = CGVector(dx: 1_800, dy: 120)
        var fast: [RailDragDropletSample] = []
        var slow: [RailDragDropletSample] = []
        var repeated: [RailDragDropletSample] = []
        for seed in 1...14 {
            let value = UInt64(seed) * 0xF1721BEE
            fast.append(contentsOf: RailFloatingDropletEmitter.samples(
                seed: value,
                elapsed: 0.61,
                intensity: 0.84,
                velocity: fastVelocity
            ))
            repeated.append(contentsOf: RailFloatingDropletEmitter.samples(
                seed: value,
                elapsed: 0.61,
                intensity: 0.84,
                velocity: fastVelocity
            ))
            slow.append(contentsOf: RailFloatingDropletEmitter.samples(
                seed: value,
                elapsed: 0.61,
                intensity: 0.84,
                velocity: .zero
            ))
        }

        XCTAssertFalse(fast.isEmpty)
        XCTAssertFalse(slow.isEmpty)
        XCTAssertEqual(fast, repeated)
        let fastFalling = fast.filter { $0.phase == .falling }
        let slowFalling = slow.filter { $0.phase == .falling }
        let fastMeanX = fastFalling.map(\.xOffset).reduce(0, +) / CGFloat(fastFalling.count)
        let slowMeanX = slowFalling.map(\.xOffset).reduce(0, +) / CGFloat(slowFalling.count)
        XCTAssertLessThan(fastMeanX, slowMeanX - 4)
        XCTAssertGreaterThan(fastMeanX, -55)
        XCTAssertTrue(slow.contains { $0.phase == .hanging && $0.shape == .hangingDrop })
        XCTAssertGreaterThan(slow.filter { $0.yOffset >= 0 }.count, slow.count * 3 / 4)
        XCTAssertTrue((fast + slow).allSatisfy { $0.height <= $0.width * 1.8 })
    }

    func testF1723FloatingDropletsDistributeAcrossUndersideBand() {
        let halfWidth: CGFloat = 42
        var samples: [RailDragDropletSample] = []
        var repeated: [RailDragDropletSample] = []
        for seed in 1...18 {
            let value = UInt64(seed) * 0xF1723D0C
            let batch = RailFloatingDropletEmitter.samples(
                seed: value,
                elapsed: 0.64,
                intensity: 0.82,
                velocity: .zero,
                emitterHalfWidth: halfWidth
            )
            samples.append(contentsOf: batch)
            repeated.append(contentsOf: RailFloatingDropletEmitter.samples(
                seed: value,
                elapsed: 0.64,
                intensity: 0.82,
                velocity: .zero,
                emitterHalfWidth: halfWidth
            ))
        }

        XCTAssertEqual(samples, repeated)
        XCTAssertFalse(samples.isEmpty)
        XCTAssertTrue(samples.contains { $0.xOffset < -halfWidth * 0.30 })
        XCTAssertTrue(samples.contains { $0.xOffset > halfWidth * 0.30 })
        XCTAssertTrue(samples.allSatisfy { abs($0.xOffset) <= halfWidth + 4 })
        XCTAssertTrue(samples.contains { $0.phase == .hanging && $0.shape == .hangingDrop })
    }

    func testF1724FloatingDropletsAnchorToExactRoundedUndersideAcrossBand() {
        let rect = CGRect(x: 0, y: 0, width: 220, height: 118)
        let halfWidth: CGFloat = 58
        let impact = 0.22
        let kinetic = 0.30
        let surface: (CGFloat) -> CGFloat = { xOffset in
            FloatingRailGeometry.undersideOffsetFromCenter(
                in: rect,
                xOffset: xOffset,
                impact: impact,
                kinetic: kinetic
            )
        }
        var hanging: [RailDragDropletSample] = []

        for seed in 1...24 {
            hanging.append(contentsOf: RailFloatingDropletEmitter.samples(
                seed: UInt64(seed) * 0xF1724D0C,
                elapsed: 0.64,
                intensity: 0.84,
                velocity: .zero,
                emitterHalfWidth: halfWidth,
                surfaceYOffset: surface
            ).filter { $0.phase == .hanging })
        }

        XCTAssertFalse(hanging.isEmpty)
        XCTAssertTrue(hanging.contains { $0.xOffset < -halfWidth * 0.25 })
        XCTAssertTrue(hanging.contains { $0.xOffset > halfWidth * 0.25 })
        for sample in hanging {
            XCTAssertEqual(sample.yOffset, surface(sample.xOffset), accuracy: 0.001)
        }
        XCTAssertEqual(surface(0), FloatingRailGeometry.bodyRect(in: rect).maxY - rect.midY, accuracy: 0.001)
    }

    func testF1726FloatingDropletsTrackRenderedUndersideAndSurfaceTensionAfterBreak() {
        let rect = CGRect(x: 0, y: 0, width: 220, height: 118)
        let rawHalfWidth: CGFloat = 58
        let impact = 0.52
        let kinetic = 0.38
        let breakPulse: CGFloat = 0.78
        let visualScaleX = FloatingRailGeometry.bodyScaleX(impact: impact)
            * RailBreakVisualTransform.scaleX(for: breakPulse)
        let halfWidth = rawHalfWidth * visualScaleX
        let tensionSeed: UInt64 = 0xF1726A051D51A61
        let tension = FloatingSurfaceTensionGeometry.intensity(
            stretch: 0.82,
            kinetic: CGFloat(kinetic),
            breakPulse: breakPulse
        )
        let renderedSurface: (CGFloat) -> CGFloat = { xOffset in
            FloatingRailGeometry.visualUndersideOffsetFromCenter(
                in: rect,
                xOffset: xOffset,
                impact: impact,
                kinetic: kinetic,
                breakPulse: breakPulse
            )
        }
        let hangingSurface: (CGFloat) -> CGFloat = { xOffset in
            renderedSurface(xOffset) - FloatingSurfaceTensionGeometry.bodyOverlap
        }
        let detachmentSurface: (CGFloat) -> CGFloat = { xOffset in
            renderedSurface(xOffset) + FloatingSurfaceTensionGeometry.sagOffset(
                xOffset: xOffset,
                halfWidth: halfWidth,
                intensity: tension,
                seed: tensionSeed
            )
        }
        var hanging: [RailDragDropletSample] = []
        var falling: [RailDragDropletSample] = []

        for seed in 1...28 {
            let samples = RailFloatingDropletEmitter.samples(
                seed: UInt64(seed) * 0xF1726D0C,
                elapsed: 0.64,
                intensity: 0.86,
                velocity: .zero,
                emitterHalfWidth: halfWidth,
                surfaceYOffset: hangingSurface,
                fallingSurfaceYOffset: detachmentSurface
            )
            hanging.append(contentsOf: samples.filter { $0.phase == .hanging })
            falling.append(contentsOf: samples.filter { $0.phase == .falling })
        }

        XCTAssertFalse(hanging.isEmpty)
        XCTAssertFalse(falling.isEmpty)
        for sample in hanging {
            XCTAssertEqual(sample.yOffset, hangingSurface(sample.xOffset), accuracy: 0.001)
        }
        let rawCenter = FloatingRailGeometry.undersideOffsetFromCenter(
            in: rect,
            xOffset: 0,
            impact: impact,
            kinetic: kinetic
        )
        let renderedCenter = FloatingRailGeometry.visualUndersideOffsetFromCenter(
            in: rect,
            xOffset: 0,
            impact: impact,
            kinetic: kinetic,
            breakPulse: breakPulse
        )
        XCTAssertGreaterThan(abs(renderedCenter - rawCenter), 0.5)
        XCTAssertGreaterThan(FloatingSurfaceTensionGeometry.bodyOverlap, 1)
        XCTAssertLessThan(hangingSurface(0), renderedCenter)
        XCTAssertGreaterThan(detachmentSurface(0), renderedCenter + 3)
        XCTAssertGreaterThan(
            FloatingSurfaceTensionGeometry.sagOffset(
                xOffset: 0,
                halfWidth: halfWidth,
                intensity: tension,
                seed: tensionSeed
            ),
            3
        )
        XCTAssertEqual(
            FloatingSurfaceTensionGeometry.sagOffset(
                xOffset: halfWidth * 1.1,
                halfWidth: halfWidth,
                intensity: tension,
                seed: tensionSeed
            ),
            0,
            accuracy: 0.001
        )
    }

    func testF1727FloatingOverlayUsesSameRenderedHeightAsActualFloatingRail() {
        let baseHeight: CGFloat = 118
        let screenOutset: CGFloat = 17
        let borderPadding: CGFloat = 5
        let attachedHeight = RailMetrics.renderedHeight(
            baseHeight: baseHeight,
            visualOutset: screenOutset,
            borderPadding: borderPadding
        )
        let floatingHeight = RailMetrics.renderedHeight(
            baseHeight: baseHeight,
            visualOutset: 0,
            borderPadding: borderPadding
        )

        XCTAssertEqual(floatingHeight, baseHeight + borderPadding * 2, accuracy: 0.001)
        XCTAssertEqual(attachedHeight - floatingHeight, screenOutset * 2, accuracy: 0.001)
        XCTAssertLessThan(floatingHeight, attachedHeight)
    }

    func testF1727SpaceSurfaceStarsAreDeterministicAndBounded() {
        let size = CGSize(width: 220, height: 118)
        let first = SpaceSurfaceGeometry.stars(in: size)
        let second = SpaceSurfaceGeometry.stars(in: size)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 36)
        XCTAssertTrue(first.allSatisfy { star in
            star.center.x >= 0 && star.center.x <= size.width
                && star.center.y >= 0 && star.center.y <= size.height
                && star.radius >= 0.32 && star.radius <= 1.04
                && star.opacity >= 0.075 && star.opacity <= 0.235
        })
        XCTAssertGreaterThan(Set(first.map { Int($0.center.x.rounded()) }).count, 20)
        XCTAssertGreaterThan(Set(first.map { Int($0.center.y.rounded()) }).count, 20)
    }

    func testF1726LegacyCurveRadiusAndSmoothnessDoNotMutateCanonicalContour() {
        let rect = CGRect(x: 0, y: 0, width: 340, height: 180)
        func points(scallopRadius: Double, smoothing: Double) -> [CGPoint] {
            let path = EdgeRailShape(
                edge: .right,
                screenEdgeAmount: 0.48,
                screenEdgeCurvature: -0.58,
                innerEdgeAmount: -0.32,
                cornerRadius: 28,
                scallopDepth: 34,
                scallopRadius: scallopRadius,
                smoothing: smoothing,
                stretchAmount: 0.72,
                neckAmount: 0.58,
                kineticAmount: 0.34,
                screenEdgeOutset: 0,
                renderInset: 4
            ).path(in: rect).cgPath
            var result: [CGPoint] = []
            path.applyWithBlock { elementPointer in
                let element = elementPointer.pointee
                let count: Int
                switch element.type {
                case .moveToPoint, .addLineToPoint: count = 1
                case .addQuadCurveToPoint: count = 2
                case .addCurveToPoint: count = 3
                case .closeSubpath: count = 0
                @unknown default: count = 0
                }
                for index in 0..<count {
                    result.append(element.points[index])
                }
            }
            return result
        }

        let minimum = points(scallopRadius: 4, smoothing: 0)
        let maximum = points(scallopRadius: 64, smoothing: 1)
        XCTAssertEqual(minimum.count, maximum.count)
        for (lhs, rhs) in zip(minimum, maximum) {
            XCTAssertEqual(lhs.x, rhs.x, accuracy: 0.001)
            XCTAssertEqual(lhs.y, rhs.y, accuracy: 0.001)
        }
    }

    func testF1725HangingDropletVisualStartsExactlyAtEmitterOrigin() {
        let rect = CGRect(x: 20, y: 40, width: 12, height: 28)
        let cgPath = LiquidDropletDrawing.path(in: rect, shape: .hangingDrop, secondaryLobe: 0).cgPath
        var firstMove: CGPoint?
        cgPath.applyWithBlock { elementPointer in
            if firstMove == nil, elementPointer.pointee.type == .moveToPoint {
                firstMove = elementPointer.pointee.points[0]
            }
        }
        XCTAssertEqual(firstMove?.y ?? .nan, rect.minY, accuracy: 0.001)
    }

    func testF1725AttachedEdgeIsValleyOnlyAndInwardModeIsBubbleSemantic() {
        let mountainAttempt = EdgeRailSemanticProfile.resolve(screenEdgeAmount: 0.7, screenEdgeCurvature: 1)
        XCTAssertEqual(mountainAttempt.valley, 0, accuracy: 0.001)
        XCTAssertEqual(mountainAttempt.outwardSpread, 0.7, accuracy: 0.001)
        XCTAssertEqual(mountainAttempt.inwardBubble, 0, accuracy: 0.001)

        let inward = EdgeRailSemanticProfile.resolve(screenEdgeAmount: -0.8, screenEdgeCurvature: -0.65)
        XCTAssertEqual(inward.valley, 0.65, accuracy: 0.001)
        XCTAssertEqual(inward.outwardSpread, 0, accuracy: 0.001)
        XCTAssertEqual(inward.inwardBubble, 0.8, accuracy: 0.001)
    }

    func testF1725CornerRadiusChangesInteriorContourWithoutRoundingAttachedEdge() {
        let rect = CGRect(x: 0, y: 0, width: 340, height: 180)
        func points(radius: Double) -> (start: CGPoint, interior: CGPoint, attachedBottom: CGPoint) {
            let shape = EdgeRailShape(
                edge: .right,
                screenEdgeAmount: 0.6,
                screenEdgeCurvature: -0.4,
                innerEdgeAmount: -0.2,
                cornerRadius: radius,
                scallopDepth: 22,
                scallopRadius: 30,
                smoothing: 0.76,
                stretchAmount: 0,
                neckAmount: 0,
                kineticAmount: 0,
                screenEdgeOutset: 0,
                renderInset: 4
            )
            var start: CGPoint = .zero
            var curveEndpoints: [CGPoint] = []
            shape.path(in: rect).cgPath.applyWithBlock { elementPointer in
                let element = elementPointer.pointee
                if element.type == .moveToPoint { start = element.points[0] }
                if element.type == .addCurveToPoint { curveEndpoints.append(element.points[2]) }
            }
            return (start, curveEndpoints[2], curveEndpoints[7])
        }

        let compact = points(radius: 6)
        let rounded = points(radius: 42)
        XCTAssertEqual(compact.start.x, rounded.start.x, accuracy: 0.001)
        XCTAssertEqual(compact.start.y, rounded.start.y, accuracy: 0.001)
        XCTAssertEqual(compact.attachedBottom.x, rounded.attachedBottom.x, accuracy: 0.001)
        XCTAssertEqual(compact.attachedBottom.y, rounded.attachedBottom.y, accuracy: 0.001)
        XCTAssertNotEqual(compact.interior.x, rounded.interior.x)
    }

    func testF1725InwardBubbleUsesShorterAttachedNeckThanOutwardSpread() {
        let rect = CGRect(x: 0, y: 0, width: 340, height: 180)
        let inward = RailNeckGeometryResolver.resolve(
            in: rect,
            edge: .right,
            screenEdgeAmount: -1,
            screenEdgeCurvature: -0.5,
            innerEdgeAmount: -0.2,
            cornerRadius: 28,
            scallopDepth: 24,
            smoothing: 0.76,
            stretchAmount: 0,
            neckAmount: 0,
            kineticAmount: 0,
            screenEdgeOutset: 0,
            renderInset: 4
        )
        let outward = RailNeckGeometryResolver.resolve(
            in: rect,
            edge: .right,
            screenEdgeAmount: 1,
            screenEdgeCurvature: -0.5,
            innerEdgeAmount: -0.2,
            cornerRadius: 28,
            scallopDepth: 24,
            smoothing: 0.76,
            stretchAmount: 0,
            neckAmount: 0,
            kineticAmount: 0,
            screenEdgeOutset: 0,
            renderInset: 4
        )
        XCTAssertLessThan(inward.distanceFromScreen, outward.distanceFromScreen)
    }

    func testF1724RightEdgeVisibleBorderKeepsLeftInteriorContourAndOmitsRightAttachedVertical() {
        let rect = CGRect(x: 0, y: 0, width: 340, height: 180)
        assertF1724VisibleBorderSemantics(
            edge: .right,
            rect: rect,
            expectedInteriorX: rect.minX,
            expectedAttachedX: rect.maxX
        )
    }

    func testF1724LeftEdgeVisibleBorderKeepsRightInteriorContourAndOmitsLeftAttachedVertical() {
        let rect = CGRect(x: 0, y: 0, width: 340, height: 180)
        assertF1724VisibleBorderSemantics(
            edge: .left,
            rect: rect,
            expectedInteriorX: rect.maxX,
            expectedAttachedX: rect.minX
        )
    }

    func testF1724VisibleBorderIsOneContinuousOpenSubpathForBothDockEdges() {
        let rect = CGRect(x: 0, y: 0, width: 340, height: 180)
        for edge in [DockEdge.left, DockEdge.right] {
            let cgPath = f1724VisibleBorderPath(edge: edge, rect: rect)
            var moveCount = 0
            var curveCount = 0
            var closeCount = 0
            cgPath.applyWithBlock { elementPointer in
                switch elementPointer.pointee.type {
                case .moveToPoint:
                    moveCount += 1
                case .addCurveToPoint:
                    curveCount += 1
                case .closeSubpath:
                    closeCount += 1
                default:
                    break
                }
            }

            XCTAssertEqual(moveCount, 1)
            XCTAssertEqual(curveCount, 8)
            XCTAssertEqual(closeCount, 0)
        }
    }

    private func assertF1724VisibleBorderSemantics(
        edge: DockEdge,
        rect: CGRect,
        expectedInteriorX: CGFloat,
        expectedAttachedX: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let cgPath = f1724VisibleBorderPath(edge: edge, rect: rect)
        var movePoints: [CGPoint] = []
        var curveEndpoints: [CGPoint] = []
        var lineEndpoints: [CGPoint] = []
        var closeCount = 0
        cgPath.applyWithBlock { elementPointer in
            let element = elementPointer.pointee
            switch element.type {
            case .moveToPoint:
                movePoints.append(element.points[0])
            case .addLineToPoint:
                lineEndpoints.append(element.points[0])
            case .addCurveToPoint:
                curveEndpoints.append(element.points[2])
            case .closeSubpath:
                closeCount += 1
            default:
                break
            }
        }

        XCTAssertEqual(movePoints.count, 1, file: file, line: line)
        XCTAssertEqual(closeCount, 0, file: file, line: line)
        XCTAssertTrue(lineEndpoints.isEmpty, file: file, line: line)
        XCTAssertTrue(
            curveEndpoints.contains { abs($0.x - expectedInteriorX) < 0.001 },
            "interior-facing cap must remain in the visible border path",
            file: file,
            line: line
        )
        if let start = movePoints.first, let end = curveEndpoints.last {
            XCTAssertEqual(start.x, expectedAttachedX, accuracy: 0.001, file: file, line: line)
            XCTAssertEqual(end.x, expectedAttachedX, accuracy: 0.001, file: file, line: line)
            XCTAssertGreaterThan(end.y, start.y, file: file, line: line)
        } else {
            XCTFail("visible border must have attached-edge endpoints", file: file, line: line)
        }
    }

    private func f1724VisibleBorderPath(edge: DockEdge, rect: CGRect) -> CGPath {
        let shape = EdgeRailShape(
            edge: edge,
            screenEdgeAmount: 0.42,
            screenEdgeCurvature: -0.36,
            innerEdgeAmount: -0.20,
            cornerRadius: 26,
            scallopDepth: 20,
            scallopRadius: 30,
            smoothing: 0.76,
            stretchAmount: 0.72,
            neckAmount: 0.82,
            kineticAmount: 0.24,
            screenEdgeOutset: 4,
            renderInset: 6
        )
        return EdgeRailVisibleBorderShape(base: shape).path(in: rect).cgPath
    }

    func testF1723PreBreakNeckGetsThinnerWithoutCollapsing() {
        let rect = CGRect(x: 0, y: 0, width: 420, height: 238)
        let moderate = RailNeckGeometryResolver.resolve(
            in: rect,
            edge: .left,
            screenEdgeAmount: 0.55,
            screenEdgeCurvature: -0.45,
            innerEdgeAmount: -0.18,
            cornerRadius: 28,
            scallopDepth: 28,
            smoothing: 0.78,
            stretchAmount: 0.72,
            neckAmount: 0.58,
            kineticAmount: 0.18,
            screenEdgeOutset: 4,
            renderInset: 3
        )
        let preBreak = RailNeckGeometryResolver.resolve(
            in: rect,
            edge: .left,
            screenEdgeAmount: 0.55,
            screenEdgeCurvature: -0.45,
            innerEdgeAmount: -0.18,
            cornerRadius: 28,
            scallopDepth: 28,
            smoothing: 0.78,
            stretchAmount: 1.18,
            neckAmount: 1.0,
            kineticAmount: 0.55,
            screenEdgeOutset: 4,
            renderInset: 3
        )

        XCTAssertLessThan(preBreak.thickness, moderate.thickness * 0.55)
        XCTAssertGreaterThanOrEqual(preBreak.thickness, 1.7)
        XCTAssertLessThan(preBreak.thickness, 8)
        XCTAssertEqual(preBreak.centerY, rect.midY, accuracy: 1.5)
    }

    func testF1721DragVelocityDecaysToVerticalDripWhenPointerStops() {
        var tracker = RailDragVelocityTracker()
        tracker.begin(timestamp: 1.0)
        _ = tracker.update(translation: CGSize(width: 120, height: 18), timestamp: 1.04)
        let live = tracker.decayedVelocity(at: 1.04)
        let paused = tracker.decayedVelocity(at: 1.45)

        XCTAssertGreaterThan(abs(live.dx), 500)
        XCTAssertLessThan(abs(paused.dx), abs(live.dx) * 0.05)
        XCTAssertLessThan(abs(paused.dy), abs(live.dy) * 0.05)
    }

    func testF1722BreakBurstIsSparseHeavyAndSubordinate() {
        let samples = RailBreakDropletEmitter.samples(
            seed: 0x1721CAFE,
            elapsed: 0.18,
            velocity: CGVector(dx: 1_550, dy: -180),
            freeDirection: 1
        )
        let anchor = samples.filter { $0.group == .anchorSideSplash }
        XCTAssertFalse(samples.isEmpty)
        XCTAssertLessThanOrEqual(samples.count, 9)
        XCTAssertGreaterThanOrEqual(anchor.count, 1)
        XCTAssertLessThanOrEqual(anchor.count, 3)
        XCTAssertGreaterThan(samples.filter { $0.width >= 4 }.count, samples.count * 2 / 3)
        XCTAssertFalse(samples.contains { $0.secondaryLobe > 0 })
        XCTAssertTrue(Set(samples.map(\.shape)).isSubset(of: Set([.round, .teardrop, .stretchedTeardrop, .hangingDrop])))
        XCTAssertTrue(samples.allSatisfy { $0.height <= $0.width * 1.45 })
    }

    func testF1722BreakVelocityInfluenceStaysBoundedInsteadOfSpraying() {
        let highVelocity = CGVector(dx: 1_900, dy: -220)
        let high = RailBreakDropletEmitter.samples(
            seed: 0x1720BEEF,
            elapsed: 0.22,
            velocity: highVelocity,
            freeDirection: 1
        )
        let repeated = RailBreakDropletEmitter.samples(
            seed: 0x1720BEEF,
            elapsed: 0.22,
            velocity: highVelocity,
            freeDirection: 1
        )
        let slow = RailBreakDropletEmitter.samples(
            seed: 0x1720BEEF,
            elapsed: 0.22,
            velocity: .zero,
            freeDirection: 1
        )

        XCTAssertEqual(high, repeated)
        let highFree = high.filter { $0.group == .freeSideSpray }
        let slowFree = slow.filter { $0.group == .freeSideSpray }
        let anchor = high.filter { $0.group == .anchorSideSplash }
        XCTAssertFalse(highFree.isEmpty)
        XCTAssertFalse(slowFree.isEmpty)
        XCTAssertFalse(anchor.isEmpty)
        let highMeanX = highFree.map(\.xOffset).reduce(0, +) / CGFloat(highFree.count)
        let slowMeanX = slowFree.map(\.xOffset).reduce(0, +) / CGFloat(slowFree.count)
        XCTAssertGreaterThan(highMeanX, slowMeanX + 4)
        XCTAssertLessThan(highFree.map { abs($0.xOffset) }.max() ?? 0, 35)
        XCTAssertGreaterThan(slowFree.filter { $0.yOffset > 0 }.count, slowFree.count / 2)
        XCTAssertTrue(anchor.allSatisfy { abs($0.xOffset) < 22 })
    }

    func testF1720AnchorResidueBulgesThenSnapsBack() {
        var runtime = RailMotionRuntime()
        runtime.begin(
            verticalPosition: 0.5,
            originCenter: CGPoint(x: 80, y: 400),
            timestamp: 0.001
        )
        _ = runtime.updateDrag(
            outwardDistance: 260,
            screenProgress: 0.29,
            screenWidth: 1_440,
            verticalTarget: 0.5,
            timestamp: 0.041
        )
        let broken = runtime.breakSurface(
            floatingCenter: CGPoint(x: 440, y: 420),
            verticalPosition: 0.5,
            timestamp: 0.051
        )

        var residues: [CGFloat] = [broken.residue]
        for index in 1...72 {
            residues.append(runtime.tickFloating(timestamp: 0.051 + Double(index) / 120.0).residue)
        }
        XCTAssertGreaterThan(residues.max() ?? 0, 0.9)
        XCTAssertLessThan(residues.min() ?? 0, -0.02)
    }

    func testDragContentTravelCompensatesForExpandedCanvasCenterMotion() {
        let offset = RailMetrics.compensatedDragContentOffset(
            semanticOffset: 0,
            dragDirection: 1,
            contentTravel: 300,
            canvasExtraWidth: 350,
            railWidth: 500,
            renderedContentWidth: 80,
            borderPadding: 4
        )
        XCTAssertEqual(offset, 125, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(abs(offset), 205)
    }

    func testFloatingDropTrailsPointerThenConverges() {
        var runtime = RailMotionRuntime()
        runtime.begin(
            verticalPosition: 0.4,
            originCenter: CGPoint(x: 70, y: 320),
            timestamp: 0.001
        )
        _ = runtime.breakSurface(
            floatingCenter: CGPoint(x: 300, y: 360),
            verticalPosition: 0.4,
            timestamp: 0.011
        )
        let first = runtime.updateFloating(
            floatingCenter: CGPoint(x: 700, y: 500),
            verticalPosition: 0.65,
            timestamp: 0.031
        )
        XCTAssertGreaterThan(first.floatingCenterX, 300)
        XCTAssertLessThan(first.floatingCenterX, 700)
        XCTAssertGreaterThan(first.floatingCenterY, 360)
        XCTAssertLessThan(first.floatingCenterY, 500)

        var frame = first
        for index in 1...120 {
            frame = runtime.updateFloating(
                floatingCenter: CGPoint(x: 700, y: 500),
                verticalPosition: 0.65,
                timestamp: 0.031 + Double(index) / 120.0
            )
        }
        XCTAssertEqual(frame.floatingCenterX, 700, accuracy: 2.0)
        XCTAssertEqual(frame.floatingCenterY, 500, accuracy: 2.0)
    }

    func testFloatingReleaseReturnsToOriginSideTarget() {
        var runtime = RailMotionRuntime()
        runtime.begin(
            verticalPosition: 0.45,
            originCenter: CGPoint(x: 70, y: 340),
            timestamp: 0.001
        )
        _ = runtime.breakSurface(
            floatingCenter: CGPoint(x: 520, y: 420),
            verticalPosition: 0.58,
            timestamp: 0.021
        )
        _ = runtime.updateFloating(
            floatingCenter: CGPoint(x: 620, y: 460),
            verticalPosition: 0.58,
            timestamp: 0.041
        )
        _ = runtime.beginReturn(
            to: CGPoint(x: 70, y: 390),
            verticalPosition: 0.58,
            timestamp: 0.051
        )

        var frame = runtime.frame
        for index in 1...220 {
            frame = runtime.stepReturn(timestamp: 0.051 + Double(index) / 120.0)
        }

        XCTAssertTrue(runtime.isFloatingSettled)
        XCTAssertEqual(frame.floatingCenterX, 70, accuracy: 1.5)
        XCTAssertEqual(frame.floatingCenterY, 390, accuracy: 1.5)
        XCTAssertEqual(frame.verticalPosition, 0.58, accuracy: 0.01)
    }

    func testDockWettingSpreadsGraduallyThenSettlesAtFullRail() {
        var runtime = RailMotionRuntime()
        runtime.begin(
            verticalPosition: 0.52,
            originCenter: CGPoint(x: 80, y: 410),
            timestamp: 0.001
        )
        _ = runtime.breakSurface(
            floatingCenter: CGPoint(x: 640, y: 430),
            verticalPosition: 0.52,
            timestamp: 0.021
        )
        _ = runtime.beginDock(
            to: CGPoint(x: 1_360, y: 430),
            verticalPosition: 0.52,
            incomingVelocity: 1_500,
            timestamp: 0.041
        )

        // Match the production dock loop's bounded attraction phase. Wetting begins after
        // arrival even if the high-energy contact spring has a tiny residual oscillation.
        for index in 1...150 {
            _ = runtime.stepDock(timestamp: 0.041 + Double(index) / 120.0)
        }

        let first = runtime.beginWetting(
            verticalPosition: 0.52,
            incomingVelocity: 1_200,
            timestamp: 1.30
        )
        XCTAssertGreaterThan(first.wetting, 0)
        XCTAssertLessThan(first.wetting, 0.30)

        var middle = first
        for index in 1...36 {
            middle = runtime.stepWetting(timestamp: 1.30 + Double(index) / 120.0)
        }
        XCTAssertGreaterThan(middle.wetting, first.wetting)
        XCTAssertLessThan(middle.wetting, 1.08)

        var final = middle
        for index in 37...220 {
            final = runtime.stepWetting(timestamp: 1.30 + Double(index) / 120.0)
        }
        XCTAssertTrue(runtime.isWettingSettled)
        XCTAssertEqual(final.wetting, 1, accuracy: 0.01)
    }
}

@MainActor
final class AntigravitySecondAccountTests: XCTestCase {
    func testProfileEnvironmentUsesAndCreatesBothIsolatedDirectories() throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory.appendingPathComponent("Antigravity Profile \(UUID())")
        defer { try? fileManager.removeItem(at: home) }
        var account = UsageAccount(provider: .antigravity, name: "Antigravity 2", source: .profile,
                                   profileHomePath: home.path, buckets: [])

        let environment = try AntigravityUsageAdapter.profileEnvironment(for: account)

        XCTAssertEqual(environment, [
            "HOME": home.path,
            "ANTIGRAVITY_GEMINI_DIR": home.appendingPathComponent(".gemini/antigravity-cli").path,
            "ANTIGRAVITY_APP_DATA_DIR": home.appendingPathComponent(".gemini/antigravity-app").path
        ])
        for path in environment.values {
            var isDirectory: ObjCBool = false
            XCTAssertTrue(fileManager.fileExists(atPath: path, isDirectory: &isDirectory))
            XCTAssertTrue(isDirectory.boolValue)
        }
        account.source = .currentSession
        XCTAssertEqual(try AntigravityUsageAdapter.profileEnvironment(for: account), [:])
    }

    func testAddAntigravityAccountNamesAndPreservesTheNativeLogin() throws {
        let suite = "UsageDockTests.AntigravitySecondAccount.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(defaults: defaults)
        let native = UsageAccount(provider: .antigravity, name: "Local Login", source: .currentSession, buckets: [])
        store.accounts = [native]

        let secondID = try store.addAntigravityAccount()
        let thirdID = try store.addAntigravityAccount()

        XCTAssertEqual(store.accounts.first, native)
        XCTAssertEqual(store.accounts.map(\.name), ["Local Login", "Antigravity 2", "Antigravity 3"])
        for id in [secondID, thirdID] {
            let account = try XCTUnwrap(store.accounts.first { $0.id == id })
            XCTAssertEqual(account.source, .profile)
            XCTAssertTrue(try XCTUnwrap(account.profileHomePath).hasSuffix("/Profiles/antigravity/\(id.uuidString)"))
        }

        store.accounts[1].name = "Google AI Ultra"
        let reusedID = try store.addAntigravityAccount()
        XCTAssertEqual(store.accounts.first { $0.id == reusedID }?.name, "Antigravity 2")
    }

    func testSecondAntigravityAccountNeedsItsOwnLogin() async throws {
        let suite = "UsageDockTests.AntigravityLogin.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory.appendingPathComponent("Antigravity Profile \(UUID())")
        defer { try? fileManager.removeItem(at: home) }
        let executable = home.appendingPathComponent(".local/bin/agy")
        try fileManager.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)

        let native = UsageAccount(provider: .antigravity, name: "Local Login", source: .currentSession, buckets: [
            UsageBucket(quotaID: "antigravity-gemini-models-fiveHour", label: "Gemini Models · 5h",
                        kind: .fiveHour, percentUsed: 0.4)
        ])
        let profile = UsageAccount(provider: .antigravity, name: "Antigravity 2", source: .profile,
                                   profileHomePath: home.path, buckets: [])
        var nativeFetches = 0
        var profileFetches = 0
        let store = UsageStore(defaults: defaults, now: { Date(timeIntervalSince1970: 1_000_000) }, usageFetcher: { account in
            if account.id == native.id {
                nativeFetches += 1
                return native
            }
            profileFetches += 1
            let fetched = try await AntigravityUsageAdapter(account: account, networkProbe: { true }).fetchAccounts()
            return try XCTUnwrap(fetched.first)
        })
        store.accounts = [native, profile]
        let nativeTarget = RailDisplayTarget.account(id: native.id, provider: .antigravity)
        let profileTarget = RailDisplayTarget.account(id: profile.id, provider: .antigravity)

        let replies = ["echo 'Please sign in'", "echo 'invalid_grant' >&2; exit 1"]
        for (index, reply) in replies.enumerated() {
            try """
            #!/bin/sh
            [ "$#" -eq 4 ] && [ "$1" = "-p" ] && [ "$2" = "/usage" ] || exit 2
            [ "$HOME" = "${0%/.local/bin/agy}" ] || exit 2
            [ "$ANTIGRAVITY_GEMINI_DIR" = "$HOME/.gemini/antigravity-cli" ] || exit 2
            [ "$ANTIGRAVITY_APP_DATA_DIR" = "$HOME/.gemini/antigravity-app" ] || exit 2
            \(reply)
            """.write(to: executable, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

            await store.refreshProvider(.antigravity, loginAccountID: index == 0 ? nil : profile.id)

            XCTAssertTrue(store.accountRefreshState(for: profile.id).requiresSignIn)
            XCTAssertTrue(store.summary(for: profileTarget).aggregates.isEmpty)
            XCTAssertEqual(store.summary(for: nativeTarget).pressurePercent, 0.4)
            XCTAssertEqual(store.railTargets(), [nativeTarget, profileTarget])
            XCTAssertEqual(store.railLoginAccount(for: profileTarget)?.id, profile.id)
            XCTAssertNil(store.railLoginAccount(for: nativeTarget))
        }
        XCTAssertEqual(nativeFetches, 1)
        XCTAssertEqual(profileFetches, replies.count)
    }

    func testAntigravityProfileWithoutHomeRequiresSignIn() async {
        let suite = "UsageDockTests.AntigravityMissingHome.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(defaults: defaults)
        let account = UsageAccount(provider: .antigravity, name: "Antigravity 2", source: .profile, buckets: [])
        store.accounts = [account]

        await store.refreshProvider(.antigravity)

        guard case .failed(let message, true) = store.accountRefreshState(for: account.id) else {
            return XCTFail("An Antigravity profile requires its own home")
        }
        XCTAssertTrue(message.contains("profile directory"))
    }
}

final class AntigravityBrowserBlockingTests: XCTestCase {
    func testBrowserBlockedEnvironmentPrependsPathAndPreservesProfile() {
        let directory = URL(fileURLWithPath: "/fixture/browser blockers", isDirectory: true)
        let profile = [
            "HOME": "/fixture/profile",
            "ANTIGRAVITY_GEMINI_DIR": "/fixture/profile/cli",
            "ANTIGRAVITY_APP_DATA_DIR": "/fixture/profile/app"
        ]
        let parent = profile.merging(["PATH": "/original/bin:/bin", "BROWSER": "/original/browser"]) { _, value in value }
        let environment = AntigravityUsageAdapter.browserBlockedEnvironment(parent, directory: directory)

        XCTAssertEqual(environment["PATH"], "\(directory.path):/original/bin:/bin")
        XCTAssertEqual(environment["BROWSER"], directory.appendingPathComponent("open").path)
        for (key, value) in profile {
            XCTAssertEqual(environment[key], value)
        }
        let withoutPath = AntigravityUsageAdapter.browserBlockedEnvironment(profile, directory: directory)
        XCTAssertEqual(withoutPath["PATH"], "\(directory.path):/usr/bin:/bin:/usr/sbin:/sbin")
    }

    func testBrowserBlockerScriptsCreateEmptyMarkerWithoutRecordingURL() throws {
        let directory = try makeFixtureDirectory()
        let fileManager = FileManager.default
        let marker = try AntigravityUsageAdapter.installBrowserBlockers(in: directory)
        let loginURL = "https://accounts.google.com/o/oauth2/auth?x=1"

        for name in ["open", "xdg-open"] {
            let process = Process()
            let captured = Pipe()
            process.executableURL = directory.appendingPathComponent(name)
            process.arguments = [loginURL]
            process.standardOutput = captured
            process.standardError = captured
            try process.run()
            process.waitUntilExit()

            XCTAssertNotEqual(process.terminationStatus, 0)
            XCTAssertTrue(captured.fileHandleForReading.readDataToEndOfFile().isEmpty)
            XCTAssertTrue(try Data(contentsOf: marker).isEmpty)
            let files = try fileManager.contentsOfDirectory(atPath: directory.path)
            XCTAssertEqual(Set(files), Set(["open", "xdg-open", marker.lastPathComponent]))
            for file in files {
                let data = try Data(contentsOf: directory.appendingPathComponent(file))
                XCTAssertNil(data.range(of: Data(loginURL.utf8)))
            }
            try fileManager.removeItem(at: marker)
        }
    }

    func testBrowserAttemptStopsRunningAntigravityAndRequiresSignIn() async throws {
        let executable = try makeUsageFixture("""
        open 'https://accounts.google.com/o/oauth2/auth?x=1'
        exec /bin/sleep 30
        """)
        let started = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await AntigravityUsageAdapter.fetchBuckets(
                executable: executable, environment: ["PATH": executable.deletingLastPathComponent().path], timeout: 15
            )
            XCTFail("A blocked browser attempt must require sign-in")
        } catch UsageAdapterError.authenticationExpired(let message) {
            XCTAssertEqual(message, "Antigravity login is required. Sign in to this account with agy, then retry.")
            XCTAssertEqual(UsageDockLanguage.japanese.localized(message),
                           "Antigravity のサインインが必要です。設定から agy でサインインしてください。")
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 10)
    }

    func testBrowserMarkerTakesPrecedenceWhenAntigravityExitsImmediately() async throws {
        let executable = try makeUsageFixture("""
        xdg-open 'https://accounts.google.com/o/oauth2/auth?x=1'
        exit 0
        """)
        do {
            _ = try await AntigravityUsageAdapter.fetchBuckets(
                executable: executable, environment: ["PATH": executable.deletingLastPathComponent().path], timeout: 5
            )
            XCTFail("A browser marker must require sign-in even after a successful exit")
        } catch UsageAdapterError.authenticationExpired {
        }
    }

    func testAntigravityUsageTimeoutKillsProcessThatIgnoresTerminate() async throws {
        let executable = try makeUsageFixture("""
        trap '' TERM
        exec /bin/sleep 30
        """)
        let started = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await AntigravityUsageAdapter.fetchBuckets(executable: executable, environment: [:], timeout: 1)
            XCTFail("A stuck agy process must time out")
        } catch UsageAdapterError.invalidResponse(let message) {
            XCTAssertEqual(message, "Antigravity CLI /usage timed out.")
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertGreaterThanOrEqual(elapsed, 5)
        XCTAssertLessThan(elapsed, 12)
    }

    func testAntigravityDrainsBothPipesBeforeExit() async throws {
        let executable = try makeUsageFixture("""
        i=0
        while [ "$i" -lt 4096 ]; do
            printf '%s\\n' 'A long diagnostic line with no quota data in standard output.'
            printf '%s\\n' 'A long diagnostic line with no quota data in standard error.' >&2
            i=$((i + 1))
        done
        printf 'Gemini Models\\t5 hour\\t60%%\\t2026-11-29T10:00:00Z\\n'
        """)
        let buckets = try await AntigravityUsageAdapter.fetchBuckets(executable: executable, environment: [:], timeout: 10)

        XCTAssertEqual(buckets.map(\.quotaID), ["antigravity-gemini-models-fiveHour"])
        XCTAssertEqual(try XCTUnwrap(buckets.first?.percentUsed), 0.4, accuracy: 0.000001)
    }

    private static let usageRow = "printf 'Gemini Models\\t5 hour\\t60%%\\t2026-11-29T10:00:00Z\\n'"
    private static let browserAttempt = "open 'https://accounts.google.com/o/oauth2/auth?x=1'; exit 0"
    private static let signInMessage = "Antigravity login is required. Sign in to this account with agy, then retry."
    private static let unconfirmedMessage = "Antigravity: sign-in check failed. Retrying before asking you to sign in."
    private static let eligibilityMessage =
        "Antigravity: Google is asking to verify this account (eligibility check failed). Verify it in your browser, or retry later."

    private func guarded(
        _ executable: URL,
        key: String,
        tracker: AntigravityUsageAdapter.SignInFailureTracker,
        networkProbe: @escaping () async -> Bool = { true }
    ) async throws -> [UsageBucket] {
        try await AntigravityUsageAdapter.fetchBucketsGuarded(
            executable: executable, environment: ["PATH": "/usr/bin:/bin"], key: key, timeout: 10,
            networkProbe: networkProbe, retryDelay: 0.05, confirmations: 3, tracker: tracker
        )
    }

    /// Counts runs in `runs` next to the fixture and lets `body` branch on `$n`.
    private func makeCountingFixture(_ body: String) throws -> URL {
        try makeUsageFixture("""
        d="${0%/agy}"
        n=$(($(cat "$d/runs" 2>/dev/null || echo 0) + 1))
        echo "$n" > "$d/runs"
        \(body)
        """)
    }

    private func runs(_ executable: URL) -> Int {
        let url = executable.deletingLastPathComponent().appendingPathComponent("runs")
        return (try? String(contentsOf: url, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    }

    func testUnavailableNetworkSkipsAgyAndIsNotSignIn() async throws {
        let executable = try makeCountingFixture(Self.browserAttempt)
        let tracker = AntigravityUsageAdapter.SignInFailureTracker()
        var probes = 0
        do {
            _ = try await guarded(executable, key: "offline", tracker: tracker, networkProbe: {
                probes += 1
                return false
            })
            XCTFail("An offline refresh must not run agy")
        } catch UsageAdapterError.invalidResponse(let message) {
            XCTAssertEqual(message, "Antigravity: network is unavailable. Will retry.")
            XCTAssertEqual(UsageDockLanguage.japanese.localized(message), "Antigravity: ネットワークに接続できません。あとで再試行します。")
        }
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(runs(executable), 0)
        XCTAssertEqual(tracker.count(for: "offline"), 0)
    }

    func testNetworkLostBeforeRetryIsNotSignIn() async throws {
        let executable = try makeCountingFixture(Self.browserAttempt)
        let tracker = AntigravityUsageAdapter.SignInFailureTracker()
        var probes = 0
        do {
            _ = try await guarded(executable, key: "flaky", tracker: tracker, networkProbe: {
                probes += 1
                return probes == 1
            })
            XCTFail("A retry without network must not require sign-in")
        } catch UsageAdapterError.invalidResponse(let message) {
            XCTAssertEqual(message, "Antigravity: network is unavailable. Will retry.")
        }
        XCTAssertEqual(runs(executable), 1)
        XCTAssertEqual(tracker.count(for: "flaky"), 0)
    }

    func testBrowserAttemptFollowedBySuccessfulRetryReturnsUsage() async throws {
        let executable = try makeCountingFixture("""
        [ "$n" -eq 1 ] && { \(Self.browserAttempt); }
        \(Self.usageRow)
        """)
        let tracker = AntigravityUsageAdapter.SignInFailureTracker()
        let buckets = try await guarded(executable, key: "blip", tracker: tracker)

        XCTAssertEqual(buckets.map(\.quotaID), ["antigravity-gemini-models-fiveHour"])
        XCTAssertEqual(runs(executable), 2)
        XCTAssertEqual(tracker.count(for: "blip"), 0)
    }

    func testRepeatedBrowserAttemptsRequireSignInOnlyAfterConfirmations() async throws {
        let executable = try makeCountingFixture(Self.browserAttempt)
        let tracker = AntigravityUsageAdapter.SignInFailureTracker()
        for attempt in 1...2 {
            do {
                _ = try await guarded(executable, key: "expired", tracker: tracker)
                XCTFail("A browser attempt must not return usage")
            } catch UsageAdapterError.invalidResponse(let message) {
                XCTAssertEqual(message, Self.unconfirmedMessage)
                XCTAssertFalse(AccountRefreshState.failure(UsageAdapterError.invalidResponse(message)).requiresSignIn)
            }
            XCTAssertEqual(tracker.count(for: "expired"), attempt)
        }
        do {
            _ = try await guarded(executable, key: "expired", tracker: tracker)
            XCTFail("Confirmed browser attempts must require sign-in")
        } catch UsageAdapterError.authenticationExpired(let message) {
            XCTAssertEqual(message, Self.signInMessage)
        }
        XCTAssertEqual(runs(executable), 6)
        XCTAssertEqual(AntigravityUsageAdapter.SignInFailureTracker.shared.count(for: "expired"), 0)
    }

    func testSuccessResetsConsecutiveSignInFailures() async throws {
        let failing = try makeCountingFixture(Self.browserAttempt)
        let working = try makeUsageFixture(Self.usageRow)
        let tracker = AntigravityUsageAdapter.SignInFailureTracker()
        for _ in 1...2 {
            _ = try? await guarded(failing, key: "reset", tracker: tracker)
        }
        XCTAssertEqual(tracker.count(for: "reset"), 2)

        _ = try await guarded(working, key: "reset", tracker: tracker)
        XCTAssertEqual(tracker.count(for: "reset"), 0)

        do {
            _ = try await guarded(failing, key: "reset", tracker: tracker)
            XCTFail("A browser attempt must not return usage")
        } catch UsageAdapterError.invalidResponse(let message) {
            XCTAssertEqual(message, Self.unconfirmedMessage)
        }
        XCTAssertEqual(tracker.count(for: "reset"), 1)
    }

    func testEligibilityFailureIsNotSignInAndResetsFailures() async throws {
        let executable = try makeCountingFixture("""
        echo 'Eligibility check failed: Your current account is not eligible for Antigravity. Verify your account to continue.' >&2
        exit 1
        """)
        do {
            _ = try await AntigravityUsageAdapter.fetchBuckets(executable: executable, environment: ["PATH": "/usr/bin:/bin"], timeout: 10)
            XCTFail("An eligibility failure must not return usage")
        } catch UsageAdapterError.invalidResponse(let message) {
            XCTAssertEqual(message, Self.eligibilityMessage)
            XCTAssertFalse(AccountRefreshState.failure(UsageAdapterError.invalidResponse(message)).requiresSignIn)
            XCTAssertEqual(UsageDockLanguage.japanese.localized(message),
                           "Antigravity: Google がこのアカウントの確認を求めています（利用資格の確認に失敗）。ブラウザで確認するか、しばらくしてから再試行してください。")
        }

        let tracker = AntigravityUsageAdapter.SignInFailureTracker()
        tracker.recordFailure(for: "eligibility")
        tracker.recordFailure(for: "eligibility")
        do {
            _ = try await guarded(executable, key: "eligibility", tracker: tracker)
            XCTFail("An eligibility failure must not return usage")
        } catch UsageAdapterError.invalidResponse(let message) {
            XCTAssertEqual(message, Self.eligibilityMessage)
        }
        XCTAssertEqual(tracker.count(for: "eligibility"), 0)
        XCTAssertEqual(runs(executable), 2)
    }

    func testRunsForTheSameKeyDoNotOverlap() async throws {
        let executable = try makeUsageFixture("""
        d="${0%/agy}"
        echo start >> "$d/log"
        /bin/sleep 0.3
        echo end >> "$d/log"
        \(Self.usageRow)
        """)
        let tracker = AntigravityUsageAdapter.SignInFailureTracker()
        async let first = guarded(executable, key: "serial", tracker: tracker)
        async let second = guarded(executable, key: "serial", tracker: tracker)
        let results = try await [first, second]

        XCTAssertEqual(results.map(\.count), [1, 1])
        let log = try String(contentsOf: executable.deletingLastPathComponent().appendingPathComponent("log"), encoding: .utf8)
        XCTAssertEqual(log.split(whereSeparator: \.isNewline), ["start", "end", "start", "end"])
    }

    private func makeFixtureDirectory() throws -> URL {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent("Antigravity's browser fixtures \(UUID())", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try fileManager.removeItem(at: directory) }
        return directory
    }

    private func makeUsageFixture(_ body: String) throws -> URL {
        let executable = try makeFixtureDirectory().appendingPathComponent("agy")
        try "#!/bin/sh\n\(body)\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }
}

@MainActor
final class GrokSecondAccountTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "UsageDockTests.GrokSecondAccount.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    func testAddGrokWebAccountKeepsExistingLoginAndUsesNewSession() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(defaults: defaults)
        let existing = UsageAccount(
            provider: .grok,
            name: "Grok Web",
            source: .currentSession,
            grokWebSessionID: "6f1c2a40-1111-2222-3333-444455556666",
            buckets: []
        )
        store.accounts = [existing]

        let secondID = store.addGrokWebAccount()
        let thirdID = store.addGrokWebAccount()

        XCTAssertEqual(store.accounts.first, existing)
        let second = try XCTUnwrap(store.accounts.first { $0.id == secondID })
        let third = try XCTUnwrap(store.accounts.first { $0.id == thirdID })
        XCTAssertEqual(second.name, "Grok Web 2")
        XCTAssertEqual(third.name, "Grok Web 3")
        XCTAssertEqual(second.provider, .grok)
        XCTAssertEqual(second.source, .profile)
        let sessions = [existing, second, third].compactMap { $0.grokWebSessionID.flatMap(UUID.init(uuidString:)) }
        XCTAssertEqual(Set(sessions).count, 3)
        XCTAssertEqual(store.visibleAccounts(for: .grok).map(\.id), [existing.id, secondID, thirdID])

        // Names only need to stay unique, so a renamed slot may be reused.
        store.accounts[1].name = "yamaon.biz"
        let reusedID = store.addGrokWebAccount()
        XCTAssertEqual(store.accounts.first { $0.id == reusedID }?.name, "Grok Web 2")
    }

    func testFirstAddedGrokAccountUsesPlainName() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(defaults: defaults)
        store.addGrokWebAccount()
        XCTAssertEqual(store.accounts.map(\.name), ["Grok Web"])
    }

    func testTwoGrokAccountsRefreshAndDisplaySeparately() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let firstID = UUID()
        let store = UsageStore(defaults: defaults, usageFetcher: { account in
            var fetched = account
            fetched.buckets = [
                UsageBucket(quotaID: "grok-weekly", label: "1w", kind: .weekly,
                            percentUsed: account.id == firstID ? 0.2 : 0.7, resetsAt: nil)
            ]
            return fetched
        })
        store.accounts = [UsageAccount(
            id: firstID, provider: .grok, name: "Grok Web", source: .currentSession,
            grokWebSessionID: UUID().uuidString, buckets: []
        )]
        let secondID = store.addGrokWebAccount()

        await store.refreshProvider(.grok, manual: true)

        let targets = store.railTargets()
        XCTAssertEqual(targets, [
            .account(id: firstID, provider: .grok),
            .account(id: secondID, provider: .grok)
        ])
        let percents = targets.map { store.summary(for: $0).aggregates.first?.percentUsed }
        XCTAssertEqual(percents, [0.2, 0.7])
        XCTAssertEqual(targets.compactMap { store.account(for: $0)?.name }, ["Grok Web", "Grok Web 2"])
    }

    func testWebOnlyGrokAccountNeverReadsSharedCLIBilling() async {
        let webOnly = UsageAccount(provider: .grok, name: "Grok Web 2", source: .profile,
                                   grokWebSessionID: UUID().uuidString, buckets: [])
        XCTAssertFalse(UsageStore.grokAllowsCLIFallback(webOnly))
        XCTAssertTrue(UsageStore.grokAllowsCLIFallback(
            UsageAccount(provider: .grok, name: "Grok Web", source: .currentSession, buckets: [])
        ))
        XCTAssertTrue(UsageStore.grokAllowsCLIFallback(
            UsageAccount(provider: .grok, name: "CLI", source: .profile, credentialPath: "/tmp/auth.json", buckets: [])
        ))

        do {
            _ = try await GrokUsageAdapter(webSessionID: nil, allowsCLIFallback: false).fetchOutcome()
            XCTFail("web-only Grok account fell back to CLI billing")
        } catch UsageAdapterError.credentialsUnavailable(let message) {
            XCTAssertTrue(message.contains("grok.com"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }
}

final class GrokWebNavigationPolicyTests: XCTestCase {
    private func decision(
        _ string: String,
        _ target: GrokWebNavigationPolicy.Target = .mainFrame
    ) -> GrokWebNavigationPolicy.Decision {
        GrokWebNavigationPolicy.backgroundDecision(for: URL(string: string), target: target)
    }

    func testBackgroundFetcherAllowsGrokHostsInMainFrame() {
        XCTAssertEqual(decision("https://grok.com/?_s=usage"), .allow)
        XCTAssertEqual(decision("https://www.grok.com/settings"), .allow)
        XCTAssertEqual(decision("https://accounts.grok.com/sign-in"), .allow)
        XCTAssertEqual(decision("http://grok.com/"), .allow)
    }

    func testBackgroundFetcherDropsOtherWebHostsAsSignedOut() {
        XCTAssertEqual(decision("https://accounts.x.com/i/flow/login"), .cancelAsSignedOut)
        XCTAssertEqual(decision("https://accounts.x.ai/sign-in"), .cancelAsSignedOut)
        XCTAssertEqual(decision("http://example.com/"), .cancelAsSignedOut)
        XCTAssertEqual(decision("https://notgrok.com/"), .cancelAsSignedOut)
        XCTAssertEqual(decision("https://grok.com.evil.com/"), .cancelAsSignedOut)
        XCTAssertEqual(decision("https://evilgrok.com/"), .cancelAsSignedOut)
    }

    func testBackgroundFetcherCancelsNonWebSchemesAndMissingURLs() {
        for target in [GrokWebNavigationPolicy.Target.mainFrame, .subframe, .newWindow] {
            XCTAssertEqual(decision("mailto:support@grok.com", target), .cancel)
            XCTAssertEqual(decision("tel:+15555550100", target), .cancel)
            XCTAssertEqual(decision("file:///Applications/Safari.app", target), .cancel)
            XCTAssertEqual(decision("grok://open", target), .cancel)
            XCTAssertEqual(decision("x-apple.systempreferences:com.apple.preference", target), .cancel)
            XCTAssertEqual(GrokWebNavigationPolicy.backgroundDecision(for: nil, target: target), .cancel)
        }
        XCTAssertEqual(decision("about:blank"), .cancel)
    }

    func testBackgroundFetcherNeverOpensNewWindows() {
        XCTAssertEqual(decision("https://grok.com/", .newWindow), .cancel)
        XCTAssertEqual(decision("https://accounts.x.com/", .newWindow), .cancel)
        XCTAssertNil(GrokWebNavigationPolicy.newWindowWebView())
    }

    func testEmbeddedFramesStayInPageButDropExternalSchemes() {
        XCTAssertEqual(decision("https://challenges.cloudflare.com/turnstile", .subframe), .allow)
        XCTAssertEqual(decision("about:blank", .subframe), .allow)
        XCTAssertEqual(decision("data:text/html,hi", .subframe), .allow)
        XCTAssertEqual(decision("myapp://callback", .subframe), .cancel)
    }

    func testGrokHostRuleMatchesExistingSuffixCheck() {
        XCTAssertTrue(GrokWebNavigationPolicy.isGrokHost("grok.com"))
        XCTAssertTrue(GrokWebNavigationPolicy.isGrokHost("www.grok.com"))
        XCTAssertTrue(GrokWebNavigationPolicy.isGrokHost("GROK.com"))
        XCTAssertFalse(GrokWebNavigationPolicy.isGrokHost("notgrok.com"))
        XCTAssertFalse(GrokWebNavigationPolicy.isGrokHost("grok.com.evil.com"))
        XCTAssertFalse(GrokWebNavigationPolicy.isGrokHost(""))
        XCTAssertFalse(GrokWebNavigationPolicy.isGrokHost(nil))
    }
}

@MainActor
final class ClaudePlanLineTests: XCTestCase {
    func testPlanLineUsesAHalfWidthMiddleDotWithOneSpaceOnEachSide() {
        let withFiveHour = ClaudePlanLine.plan("Max 5x", hasFiveHour: true)
        let withoutFiveHour = ClaudePlanLine.plan("Max 5x", hasFiveHour: false)
        XCTAssertEqual(withFiveHour.localized(.japanese), "プラン: Max 5x \u{00B7} 5h枠あり")
        XCTAssertEqual(withoutFiveHour.localized(.japanese), "プラン: Max 5x \u{00B7} 5h枠なし")
        XCTAssertEqual(withFiveHour.localized(.english), "Plan: Max 5x \u{00B7} 5h window")
        XCTAssertEqual(withoutFiveHour.localized(.english), "Plan: Max 5x \u{00B7} No 5h window")
        XCTAssertEqual(ClaudePlanLine.fiveHourOnly.localized(.japanese), "5h枠あり")
        XCTAssertEqual(ClaudePlanLine.fiveHourOnly.localized(.english), "5h window")
        for line in [withFiveHour, withoutFiveHour] {
            for language in [UsageDockLanguage.japanese, .english] {
                let text = line.localized(language)
                XCTAssertFalse(text.contains("\u{30FB}"), text) // full-width katakana middle dot
                XCTAssertFalse(text.contains("  "), text)
                XCTAssertEqual(text.components(separatedBy: " \u{00B7} ").count, 2, text)
            }
        }
    }

    func testPlanLineIsOmittedWithoutAPlanNameOrA5hWindow() {
        XCTAssertEqual(ClaudePlanLine(planName: "Max 5x", hasFiveHour: true), .plan("Max 5x", hasFiveHour: true))
        XCTAssertEqual(ClaudePlanLine(planName: "Ultra", hasFiveHour: false), .plan("Ultra", hasFiveHour: false))
        XCTAssertEqual(ClaudePlanLine(planName: nil, hasFiveHour: true), .fiveHourOnly)
        XCTAssertEqual(ClaudePlanLine(planName: "", hasFiveHour: true), .fiveHourOnly)
        XCTAssertNil(ClaudePlanLine(planName: nil, hasFiveHour: false))
        XCTAssertNil(ClaudePlanLine(planName: "", hasFiveHour: false))
    }

    func testAccountEditorDropsThePlanLineWhenNeitherPlanNorFiveHourIsKnown() {
        let weekly = UsageBucket(quotaID: "claude-seven-day", label: "1w", kind: .weekly, percentUsed: 0.2)
        let fiveHour = UsageBucket(quotaID: "claude-five-hour", label: "5h", kind: .fiveHour, percentUsed: 0.4)
        let maxPlan = ClaudePlanInfo.make(subscriptionType: "max", rateLimitTier: "default_claude_max_5x", checkedAt: Date())
        func height(plan: ClaudePlanInfo?, buckets: [UsageBucket]) -> CGFloat {
            let account = UsageAccount(provider: .claude, name: "Claude", source: .profile, claudePlan: plan, buckets: buckets)
            return NSHostingView(rootView: AccountEditor(
                account: .constant(account), statusText: "", presentationMode: .used,
                canMoveUp: false, canMoveDown: false, supportsMultiplier: false,
                multiplierDetectionText: nil, onMoveUp: {}, onMoveDown: {},
                onAutoDetectMultiplier: {}, onDelete: {}
            ).frame(width: 800).fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }
        // Same rows in each pair, so only the supplementary line changes the height.
        let noLine = height(plan: nil, buckets: [weekly])
        let planOnly = height(plan: maxPlan, buckets: [weekly])
        XCTAssertGreaterThan(planOnly, noLine + 8)
        let fiveHourOnly = height(plan: nil, buckets: [fiveHour, weekly])
        let planAndFiveHour = height(plan: maxPlan, buckets: [fiveHour, weekly])
        XCTAssertEqual(fiveHourOnly, planAndFiveHour, accuracy: 0.5)
    }
}

/// Renders the Claude hover detail, the rail (Claude, Codex, Grok) and the
/// Settings Claude account row in light and dark with sample data, in Japanese.
/// Layout checks always run. PNGs are written only when USAGEDOCK_SHOT_DIR is
/// set (for xcodebuild: TEST_RUNNER_USAGEDOCK_SHOT_DIR=/path). Appearance is
/// set per view; the Mac's own appearance setting is never touched.
@MainActor
final class ClaudeLayoutScreenshotTests: XCTestCase {
    private let shotScale: CGFloat = 2
    private let shotMargin: CGFloat = 24

    private var shotDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["USAGEDOCK_SHOT_DIR"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func sampleBuckets(for provider: ProviderID, now: Date) -> [UsageBucket] {
        switch provider {
        case .claude:
            return [
                UsageBucket(quotaID: "claude-five-hour", label: "5h", kind: .fiveHour,
                            percentUsed: 0.53, resetsAt: now.addingTimeInterval(2 * 3_600 + 14 * 60)),
                UsageBucket(quotaID: "claude-seven-day", label: "1w", kind: .weekly,
                            percentUsed: 0.21, resetsAt: now.addingTimeInterval(5 * 86_400 + 3 * 3_600)),
                UsageBucket(quotaID: "claude-seven-day-fable", label: "Fable", kind: .modelSpecific, model: "Fable",
                            percentUsed: 0.07, resetsAt: now.addingTimeInterval(4 * 86_400 + 6 * 3_600))
            ]
        case .codex:
            return [
                UsageBucket(quotaID: "codex-five-hour", label: "5h", kind: .fiveHour,
                            percentUsed: 0.34, resetsAt: now.addingTimeInterval(3 * 3_600 + 40 * 60)),
                UsageBucket(quotaID: "codex-weekly", label: "1w", kind: .weekly,
                            percentUsed: 0.62, resetsAt: now.addingTimeInterval(2 * 86_400 + 5 * 3_600))
            ]
        default:
            return [
                UsageBucket(quotaID: "grok-weekly", label: "1w", kind: .weekly,
                            percentUsed: 0.18, resetsAt: now.addingTimeInterval(6 * 86_400 + 2 * 3_600))
            ]
        }
    }

    /// Pads the view, paints the window background, renders at 2x and returns the size in points.
    @discardableResult
    private func render<V: View>(_ content: V, dark: Bool, name: String) throws -> CGSize {
        let view = NSHostingView(rootView: content
            .environment(\.locale, Locale(identifier: "ja"))
            .environment(\.colorScheme, dark ? .dark : .light)
            .padding(shotMargin)
            .background(Color(nsColor: .windowBackgroundColor)))
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = view.fittingSize
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * shotScale).rounded(.up)),
            pixelsHigh: Int((size.height * shotScale).rounded(.up)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 1_000, name)
        if let shotDirectory {
            try FileManager.default.createDirectory(at: shotDirectory, withIntermediateDirectories: true)
            try png.write(to: shotDirectory.appendingPathComponent("\(name).png"))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        return size
    }

    /// Width a single unwrapped line needs at its natural size.
    private func naturalWidth<V: View>(_ text: V) -> CGFloat {
        NSHostingView(rootView: text.fixedSize()).fittingSize.width
    }

    func testClaudeHoverRailAndSettingsFitAndRenderInLightAndDark() async throws {
        let suiteName = "UsageDockTests.ClaudeLayoutShots.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = Date()
        let maxPlan = ClaudePlanInfo.make(subscriptionType: "max", rateLimitTier: "default_claude_max_5x", checkedAt: now)
        let samples: [ProviderID: [UsageBucket]] = Dictionary(uniqueKeysWithValues: [ProviderID.claude, .codex, .grok].map {
            ($0, sampleBuckets(for: $0, now: now))
        })
        // Sample data only: the injected fetcher replaces every network call.
        let store = UsageStore(defaults: defaults, usageFetcher: { account in
            UsageAccount(provider: account.provider, name: account.name,
                         claudePlan: account.provider == .claude ? maxPlan : nil,
                         buckets: samples[account.provider] ?? [])
        })
        let placement = PlacementStore(defaults: defaults)
        store.appLanguage = .japanese
        store.resetTimeDisplayMode = .relative
        store.railShowTitle = true
        store.railShowRemainingTime = true
        let claude = UsageAccount(provider: .claude, name: "Claude", source: .profile, buckets: [])
        store.accounts = [
            claude,
            UsageAccount(provider: .codex, name: "Codex", source: .profile, buckets: []),
            UsageAccount(provider: .grok, name: "Grok", source: .profile, buckets: [])
        ]
        for provider in [ProviderID.claude, .codex, .grok] {
            await store.refreshProvider(provider)
        }
        let storedClaude = try XCTUnwrap(store.accounts.first { $0.id == claude.id })
        XCTAssertEqual(storedClaude.claudePlan?.displayName, "Max 5x")
        let claudeTarget = RailDisplayTarget.account(id: claude.id, provider: .claude)
        XCTAssertEqual(store.summary(for: claudeTarget).aggregates.map(\.label), ["5h", "1w", "fable"])
        let targets = store.railTargets()
        XCTAssertEqual(Set(targets.map(\.provider)), [.claude, .codex, .grok])

        // Hover: the panel is 346 wide in relative mode and 240 high for three rows.
        let hoverWidth: CGFloat = 346
        let hoverHeight = HoverDetailMetrics.height(rowCount: 3)
        XCTAssertEqual(hoverHeight, 240)
        let hoverContentWidth = hoverWidth - CGFloat(store.bubblePointerDepth) - 14 - 16
        let detail = ProviderDetailView(target: claudeTarget, edge: .right, usageStore: store)
        let naturalContent = NSHostingView(rootView: detail.content.fixedSize()).fittingSize
        // Every row (label, reset time, percent) fits on one line without shrinking.
        XCTAssertLessThanOrEqual(naturalContent.width, hoverContentWidth, "hover content would be compressed")
        let fittedContent = NSHostingView(rootView: detail.content
            .frame(width: hoverContentWidth)
            .fixedSize(horizontal: false, vertical: true)).fittingSize
        XCTAssertLessThanOrEqual(fittedContent.height + 22, hoverHeight + 0.5, "three Claude rows must fit the hover")

        // Rail: one tile per target; Claude's three windows do not add rail lines.
        let railSize = RailMetrics.windowSize(
            entryCount: targets.count, scale: store.railScale, itemSpacing: store.railItemSpacing,
            innerPaddingY: store.railInnerPaddingY, showRing: store.railShowRing,
            showPercent: store.railShowPercent, showMultiplier: store.railShowMultiplier,
            showRemainingTime: store.railShowRemainingTime, remainingTimeFontSize: store.railRemainingTimeFontSize,
            iconSize: store.railIconSize, percentFontSize: store.railPercentFontSize,
            showTitle: store.railShowTitle, titleFontSize: store.railAccountLabelFontSize,
            titleWidth: store.railTitleWidth, timeWidth: store.railTimeWidth
        )
        let scale = CGFloat(store.railScale)
        for target in targets {
            let title = Text(store.displayName(for: target))
                .font(.system(size: CGFloat(store.railAccountLabelFontSize) * scale, weight: .medium, design: .rounded))
            XCTAssertLessThanOrEqual(naturalWidth(title), CGFloat(store.railTitleWidth) * scale,
                                     "rail title would be truncated: \(target.provider)")
            let time = store.railRemainingTimeText(
                until: store.railResetDate(for: target, source: store.railTimeSource(for: target))
            )
            XCTAssertNotNil(time, "\(target.provider)")
            let timeText = Text(time ?? "—")
                .font(.system(size: CGFloat(store.railRemainingTimeFontSize) * scale, weight: .medium, design: .rounded))
                .monospacedDigit()
            XCTAssertLessThanOrEqual(naturalWidth(timeText), CGFloat(store.railTimeWidth) * scale,
                                     "rail time would be truncated: \(target.provider)")
        }

        // Settings: the plan line fits on one line inside the account row.
        let settingsWidth: CGFloat = 630
        let planLine = try XCTUnwrap(ClaudePlanLine(planName: storedClaude.claudePlan?.displayName,
                                                    hasFiveHour: ClaudeQuotaDisplay.hasFiveHour(storedClaude.buckets, plan: storedClaude.claudePlan)))
        XCTAssertEqual(planLine.localized(.japanese), "プラン: Max 5x · 5h枠あり")
        XCTAssertLessThanOrEqual(naturalWidth(Text(planLine.localized(.japanese)).font(.caption)), settingsWidth - 28 - 30)

        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            store.theme = dark ? .dark : .light

            let hoverShot = try render(
                ProviderDetailView(target: claudeTarget, edge: .right, usageStore: store)
                    .frame(width: hoverWidth, height: hoverHeight),
                dark: dark, name: "hover-\(mode)"
            )
            XCTAssertEqual(hoverShot.width, hoverWidth + 2 * shotMargin, accuracy: 1)
            XCTAssertEqual(hoverShot.height, hoverHeight + 2 * shotMargin, accuracy: 1)

            let railShot = try render(
                RailView(usageStore: store, placement: placement, onTargetHover: { _, _ in },
                         onDragCanvasWidthChange: { _, _ in }, onDragVerticalPositionChange: { _ in },
                         onOpenSettings: {})
                    .frame(width: railSize.width, height: railSize.height),
                dark: dark, name: "rail-\(mode)"
            )
            XCTAssertEqual(railShot.width, railSize.width + 2 * shotMargin, accuracy: 1)
            XCTAssertEqual(railShot.height, railSize.height + 2 * shotMargin, accuracy: 1)

            let account = try XCTUnwrap(store.accounts.first { $0.id == claude.id })
            let settingsShot = try render(
                AccountEditor(
                    account: .constant(account),
                    statusText: store.accountStatusText(for: account),
                    presentationMode: store.presentationMode,
                    canMoveUp: false, canMoveDown: false, supportsMultiplier: false,
                    multiplierDetectionText: nil, onMoveUp: {}, onMoveDown: {},
                    onAutoDetectMultiplier: {}, onDelete: {}
                )
                .frame(width: settingsWidth),
                dark: dark, name: "settings-\(mode)"
            )
            XCTAssertEqual(settingsShot.width, settingsWidth + 2 * shotMargin, accuracy: 1)
            XCTAssertGreaterThan(settingsShot.height, 300)
        }
    }
}
