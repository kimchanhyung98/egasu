import XCTest
import os

@testable import Egasu

@MainActor
final class CodexWeeklyTimerProviderTests: XCTestCase {
    private nonisolated static let instant = Date(timeIntervalSince1970: 1_800_000_000)
    private nonisolated static let path = "/timer-test/auth.json"

    func testUsageTimerSelectsModelAndVerifiesTheRequestedCodexPool() async throws {
        for timerID in ["codex.default.weekly", "codex.default.session", "codex.spark.weekly", "codex.spark.session"] {
            let fixture = try fixture()
            fixture.http.response = try Self.allTimerQuotaResponse()
            _ = await fixture.provider.refresh()
            let observation = try XCTUnwrap(fixture.provider.usageTimerObservations.first { $0.timerID == timerID })
            let executor = ModelRecordingExecutor()
            let prepared = try await fixture.provider.prepareUsageTimer(
                observation,
                executors: .init(codex: executor, cli: UnexpectedUsageTimerCLI())
            )
            let session = try XCTUnwrap(prepared)
            XCTAssertEqual(session.observation.timerID, timerID)

            let result = await session.send { true }
            XCTAssertTrue(result.launched)
            XCTAssertTrue(result.completed)
            XCTAssertEqual(executor.models.count, 1)
            XCTAssertEqual(executor.models[0], timerID.hasPrefix("codex.spark.") ? "gpt-5.3-codex-spark" : nil)
            let verified = try await session.verify()
            XCTAssertEqual(verified?.timerID, timerID)
            XCTAssertEqual(verified?.accountKey, observation.accountKey)
        }
    }

    func testExhaustedWeeklyQuotaBlocksOnlyItsOwnCodexPool() async throws {
        for exhaustedPool in ["default", "spark"] {
            let fixture = try fixture()
            fixture.http.response = try Self.allTimerQuotaResponse(exhaustedPool: exhaustedPool)
            _ = await fixture.provider.refresh()
            let observations = fixture.provider.usageTimerObservations
            let executor = ModelRecordingExecutor()
            var expectedModels: [String?] = []
            for pool in ["default", "spark"] {
                let timerID = "codex.\(pool).session"
                let observation = try XCTUnwrap(observations.first { $0.timerID == timerID })
                let session = try await fixture.provider.prepareUsageTimer(
                    observation,
                    executors: .init(codex: executor, cli: UnexpectedUsageTimerCLI())
                )
                XCTAssertEqual(session == nil, pool == exhaustedPool, timerID)
                if let session {
                    let result = await session.send { true }
                    XCTAssertTrue(result.launched)
                    XCTAssertTrue(result.completed)
                    expectedModels.append(pool == "spark" ? "gpt-5.3-codex-spark" : nil)
                }
                XCTAssertEqual(executor.models, expectedModels, timerID)
            }
            XCTAssertEqual(executor.models.count, 1)
        }
    }

    func testCancelledWaiterReturnsTransferredPermitWithoutStartingOperation() async {
        let gate = CodexProviderOperationGate()
        let first = await gate.acquire()
        XCTAssertTrue(first)
        var entered = false
        let waiter = Task {
            entered = true
            return await gate.acquire()
        }
        while !entered { await Task.yield() }

        waiter.cancel()
        gate.release()

        let acquired = await waiter.value
        XCTAssertFalse(acquired)
        if acquired { gate.release() }
        let next = await gate.acquire()
        XCTAssertTrue(next)
        gate.release()
    }

    func testRefreshPublishesOnlyFreshQuotaAndClearsItAfterFailure() async throws {
        let fixture = try fixture()
        let snapshot = await fixture.provider.refresh()
        let observation = try XCTUnwrap(fixture.provider.weeklyTimerObservation)
        XCTAssertEqual(observation.usedPercent, 0)
        XCTAssertEqual(observation.observedAt, snapshot.liveQuotaObservedAt)
        XCTAssertEqual(snapshot.liveQuotaAccountKey, observation.accountKey)
        XCTAssertTrue(snapshot.isDegraded == true, "Reset-credit failure must preserve a valid weekly quota")

        fixture.http.response = HTTPResponse(statusCode: 503, headers: [:], body: Data())
        let failed = await fixture.provider.refresh()
        XCTAssertNil(failed.liveQuotaObservedAt)
        XCTAssertNil(fixture.provider.weeklyTimerObservation)
    }

    func testResetCreditLookupCannotExtendRelativeQuotaResets() async throws {
        let files = try fixture().files
        let http = RoutingHTTPClient { request in
            if request.url == CodexUsageClient.resetCreditsURL {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"available_count":0}"#.utf8))
            }
            let body = Data(
                """
                {"rate_limit":{"primary_window":{"used_percent":95,"limit_window_seconds":604800,"reset_after_seconds":2}},
                 "additional_rate_limits":[{"metered_feature":"spark","rate_limit":{
                   "primary_window":{"used_percent":95,"limit_window_seconds":604800,"reset_after_seconds":3}}}]}
                """.utf8
            )
            return HTTPResponse(statusCode: 200, headers: [:], body: body)
        }
        let provider = makeProvider(
            files: files,
            http: http,
            now: {
                http.requests.contains { $0.url == CodexUsageClient.resetCreditsURL }
                    ? Self.instant.addingTimeInterval(5) : Self.instant
            }
        )

        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.liveQuotaObservedAt, Self.instant)
        XCTAssertEqual(snapshot.refreshedAt, Self.instant.addingTimeInterval(5))
        let reading = try XCTUnwrap(
            SoftLimitObservation.project(
                snapshot: snapshot,
                descriptors: provider.widgetDescriptors,
                window: .weekly,
                now: Self.instant
            )
        )
        XCTAssertEqual(reading.nextExpiry(after: Self.instant), Self.instant.addingTimeInterval(2))
        XCTAssertEqual(reading.quotaState(thresholdPercent: 90, at: Self.instant.addingTimeInterval(2)), .reached)
        XCTAssertEqual(reading.quotaState(thresholdPercent: 90, at: Self.instant.addingTimeInterval(3)), .unknown)
    }

    func testPreparationReadsQuotaOnlyAndReturnsTheSameCredentialSource() async throws {
        let fixture = try fixture()
        let key = try XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: fixture.auth))
        let session = try await fixture.provider.prepareWeeklyTimerSession(expectedAccountKey: key)

        XCTAssertEqual(session.observation.usedPercent, 0)
        XCTAssertEqual(session.authState.auth, fixture.auth)
        XCTAssertEqual(session.authState.source, .file(path: Self.path))
        XCTAssertEqual(fixture.http.requests.map(\.url), [CodexUsageClient.usageURL])
        XCTAssertEqual(fixture.http.requests.first?.headers["ChatGPT-Account-Id"], "workspace")
    }

    func testPreparationRejectsChangedAccountBeforeAnyHTTPRequest() async throws {
        let fixture = try fixture()
        do {
            _ = try await fixture.provider.prepareWeeklyTimerSession(expectedAccountKey: "different-account")
            XCTFail("Account mismatch must prevent authentication and quota requests")
        } catch {
            XCTAssertEqual(error as? CodexWeeklyTimerProviderError, .accountChanged)
        }
        XCTAssertTrue(fixture.http.requests.isEmpty)
        XCTAssertNil(fixture.provider.weeklyTimerObservation)
    }

    func testFinalValidationRejectsAccountChangesAndTokenRotationsAfterPreparation() async throws {
        for changed in [try Self.auth(subject: "other"), try Self.auth(refresh: "external-rotation")] {
            let fixture = try fixture()
            let key = try XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: fixture.auth))
            let session = try await fixture.provider.prepareWeeklyTimerSession(expectedAccountKey: key)
            let changedText = try Self.text(changed)
            fixture.files.files[Self.path] = changedText
            do {
                try await fixture.provider.validateWeeklyTimerSession(session)
                XCTFail("Final validation must reject any changed credential generation")
            } catch {
                XCTAssertEqual(error as? CodexWeeklyTimerProviderError, .credentialsChanged)
            }
            XCTAssertEqual(fixture.files.files[Self.path], changedText)
            XCTAssertEqual(fixture.http.requests.map(\.url), [CodexUsageClient.usageURL])
        }
    }

    func testFinalValidationDoesNotFallBackToAnotherSourceAfterOriginalDisappears() async throws {
        let auth = try Self.auth()
        let text = try Self.text(auth)
        let files = FakeFiles(["~/.config/codex/auth.json": text, "~/.codex/auth.json": text])
        let keychain = FakeKeychain(text)
        let http = FakeHTTPClient(response: Self.quotaResponse)
        let provider = CodexProvider(
            authStore: CodexAuthStore(
                environment: FakeEnvironment(),
                files: files,
                keychain: keychain,
                now: { Self.instant }
            ),
            usageClient: CodexUsageClient(http: http),
            now: { Self.instant }
        )
        let session = try await provider.prepareWeeklyTimerSession(
            expectedAccountKey: XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: auth))
        )
        XCTAssertEqual(session.authState.source, .file(path: "~/.config/codex/auth.json"))
        files.files.removeValue(forKey: "~/.config/codex/auth.json")

        do {
            try await provider.validateWeeklyTimerSession(session)
            XCTFail("An identical token in another source cannot replace the prepared generation")
        } catch {
            XCTAssertEqual(error as? CodexWeeklyTimerProviderError, .credentialsChanged)
        }
        XCTAssertEqual(http.requests.map(\.url), [CodexUsageClient.usageURL])
        XCTAssertEqual(keychain.value, text)
        XCTAssertEqual(files.files["~/.codex/auth.json"], text)
    }

    func testFinalValidationAcceptsUnchangedGenerationWithoutNetworkRequests() async throws {
        let fixture = try fixture()
        let key = try XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: fixture.auth))
        let session = try await fixture.provider.prepareWeeklyTimerSession(expectedAccountKey: key)
        try await fixture.provider.validateWeeklyTimerSession(session)
        XCTAssertEqual(fixture.http.requests.map(\.url), [CodexUsageClient.usageURL])
    }

    func testFinalValidationAcceptsCredentialFormattingChanges() async throws {
        let fixture = try fixture()
        let key = try XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: fixture.auth))
        let session = try await fixture.provider.prepareWeeklyTimerSession(expectedAccountKey: key)
        fixture.files.files[Self.path] = try Self.text(fixture.auth) + "\n"

        try await fixture.provider.validateWeeklyTimerSession(session)

        XCTAssertEqual(fixture.http.requests.map(\.url), [CodexUsageClient.usageURL])
    }

    func testFinalValidationRejectsTokenThatNoLongerCoversExecutionDeadline() async throws {
        let auth = try Self.auth(expiresIn: 120, refresh: nil)
        let files = FakeFiles([Self.path: try Self.text(auth)])
        let http = FakeHTTPClient(response: Self.quotaResponse)
        let provider = CodexProvider(
            authStore: CodexAuthStore(
                environment: FakeEnvironment(),
                files: files,
                keychain: FakeKeychain(),
                scope: .home(path: "/timer-test"),
                now: { Self.instant }
            ),
            usageClient: CodexUsageClient(http: http),
            now: { Self.instant.addingTimeInterval(61) }
        )
        let session = CodexWeeklyTimerSession(
            observation: UsageTimerObservation(
                accountKey: try XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: auth)),
                usedPercent: 0,
                resetsAt: nil,
                observedAt: Self.instant
            ),
            authState: try XCTUnwrap(provider.authStore.loadAuth(at: Self.path)),
            authStore: provider.authStore
        )
        do {
            try await provider.validateWeeklyTimerSession(session)
            XCTFail("Final validation must reject expiry within the process deadline")
        } catch {
            XCTAssertEqual(error as? CodexAuthError, .tokenExpired)
        }
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testPreparationKeepsTheSuccessfulFallbackSourceWithoutQueryingExpiredAccountAgain() async throws {
        let expired = try Self.auth(subject: "expired-account", expiresIn: 30, refresh: nil)
        let active = try Self.auth()
        let files = FakeFiles([
            "~/.config/codex/auth.json": try Self.text(expired), "~/.codex/auth.json": try Self.text(active),
        ])
        let expiredHeader = "Bearer \(try XCTUnwrap(expired.tokens?.accessToken))"
        let http = RoutingHTTPClient { request in
            if request.headers["Authorization"] == expiredHeader {
                return HTTPResponse(statusCode: 401, headers: [:], body: Data())
            }
            return Self.quotaResponse
        }
        let provider = standardProvider(files: files, http: http)
        _ = await provider.refresh()
        let observation = try XCTUnwrap(provider.weeklyTimerObservation)
        let beforePreparation = http.requests.count

        let session = try await provider.prepareWeeklyTimerSession(expectedAccountKey: observation.accountKey)
        XCTAssertEqual(session.authState.source, .file(path: "~/.codex/auth.json"))
        XCTAssertEqual(http.requests.count, beforePreparation + 1)
        XCTAssertNotEqual(http.requests.last?.headers["Authorization"], expiredHeader)
    }

    func testPreparationRejectsChangedOrNewHigherPriorityCredentialsBeforeNetworkRequests() async throws {
        for startsWithExpiredCredential in [false, true] {
            let expired = try Self.auth(subject: "expired-account", expiresIn: 30, refresh: nil)
            let active = try Self.auth()
            let files = FakeFiles(["~/.codex/auth.json": try Self.text(active)])
            if startsWithExpiredCredential { files.files["~/.config/codex/auth.json"] = try Self.text(expired) }
            let expiredHeader = "Bearer \(try XCTUnwrap(expired.tokens?.accessToken))"
            let http = RoutingHTTPClient { request in
                if request.headers["Authorization"] == expiredHeader {
                    return HTTPResponse(statusCode: 401, headers: [:], body: Data())
                }
                return Self.quotaResponse
            }
            let provider = standardProvider(files: files, http: http)
            _ = await provider.refresh()
            let observation = try XCTUnwrap(provider.weeklyTimerObservation)
            let beforePreparation = http.requests.count
            files.files["~/.config/codex/auth.json"] = try Self.text(Self.auth(subject: "new-account"))

            do {
                _ = try await provider.prepareWeeklyTimerSession(expectedAccountKey: observation.accountKey)
                XCTFail("Changed credential priority requires a new full provider refresh")
            } catch {
                XCTAssertEqual(error as? CodexWeeklyTimerProviderError, .credentialsChanged)
            }
            XCTAssertEqual(http.requests.count, beforePreparation)
        }
    }

    func testPreparationRejectsAuthChangedDuringQuotaRead() async throws {
        let auth = try Self.auth()
        let changed = try Self.auth(subject: "someone-else")
        let files = FakeFiles([Self.path: try Self.text(auth)])
        let changedText = try Self.text(changed)
        let http = RoutingHTTPClient { _ in
            files.files[Self.path] = changedText
            return Self.quotaResponse
        }
        let provider = makeProvider(files: files, http: http)
        do {
            _ = try await provider.prepareWeeklyTimerSession(
                expectedAccountKey: XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: auth))
            )
            XCTFail("A stale source generation must not reach execution")
        } catch {
            XCTAssertEqual(error as? CodexWeeklyTimerProviderError, .credentialsChanged)
        }
        XCTAssertEqual(CodexAuthStore.parseAuth(files.files[Self.path]!)?.tokens, changed.tokens)
    }

    func testRevokedTimerWaitingForAnOrdinaryCodexRefreshDoesNotReadQuota() async throws {
        let suite = "TimerGate.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let setting = UsageTimerSetting(defaults: defaults)
        let fixture = try UsageTimerRouterTests.Fixture()
        defer { fixture.remove() }
        let entered = expectation(description: "Ordinary refresh holds the provider gate")
        let release = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let files = FakeFiles([Self.path: try Self.text(Self.auth())])
        let http = FakeHTTPClient(response: Self.quotaResponse)
        let provider = makeProvider(
            files: files,
            http: http,
            pricing: {
                await withCheckedContinuation { continuation in
                    release.withLock { $0 = continuation }
                    entered.fulfill()
                }
                return .empty
            }
        )
        let regular = Task { await provider.refresh() }
        await fulfillment(of: [entered], timeout: 3)
        let observed = try XCTUnwrap(provider.weeklyTimerObservation)
        let queue = BackgroundWorkQueue()
        let dequeued = expectation(description: "Timer validated its candidate after leaving the queue")
        var awaitingAdmission = false
        let router = UsageTimerRouter(
            providers: [provider],
            isProviderEnabled: { _ in
                if awaitingAdmission {
                    awaitingAdmission = false
                    dequeued.fulfill()
                }
                return true
            },
            usageTimerSetting: setting,
            executor: fixture.executor(),
            store: fixture.store,
            report: { _, _ in },
            refresh: { _, _ in },
            now: { Self.instant },
            workQueue: queue
        )
        let initial = await queue.acquire("hold-timer")
        router.receive(
            .init(
                providerID: provider.provider.id,
                displayName: "Codex",
                lines: [],
                liveQuotaObservedAt: observed.observedAt
            ),
            trigger: .weeklyTimerCheck
        )
        let deadline = ContinuousClock.now + .seconds(3)
        while queue.pendingCount == 0, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(queue.pendingCount, 1)
        awaitingAdmission = true
        queue.finish(try XCTUnwrap(initial))
        await fulfillment(of: [dequeued], timeout: 3)
        let count = http.requests.count
        setting.isEnabled = false
        setting.isEnabled = true
        try XCTUnwrap(release.withLock { $0 }).resume()
        let snapshot = await regular.value
        XCTAssertNotNil(snapshot.liveQuotaObservedAt)
        await router.waitForPendingWork(providerIDs: [provider.provider.id])
        XCTAssertEqual(http.requests.count, count)
        XCTAssertEqual(provider.weeklyTimerObservation, observed)
        await router.shutdown()
    }

    func testRevokedTimerKeepsRotatedCredentialsAndSkipsTheNextQuotaRequest() async throws {
        let suite = "TimerOAuth.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let setting = UsageTimerSetting(defaults: defaults)
        let fixture = try UsageTimerRouterTests.Fixture()
        defer { fixture.remove() }
        let files = FakeFiles([Self.path: try Self.text(Self.auth())])
        let rotated = try Self.auth(expiresIn: 7_200, refresh: "rotated")
        let refreshBody = try JSONEncoder().encode([
            "access_token": try XCTUnwrap(rotated.tokens?.accessToken), "refresh_token": "rotated",
        ])
        let http = RoutingHTTPClient { request in
            if request.url == CodexUsageClient.refreshURL {
                await MainActor.run {
                    setting.isEnabled = false
                    setting.isEnabled = true
                }
                return HTTPResponse(statusCode: 200, headers: [:], body: refreshBody)
            }
            return Self.quotaResponse
        }
        let provider = makeProvider(files: files, http: http)
        let snapshot = await provider.refresh()
        let initialRequests = http.requests.count
        files.files[Self.path] = try Self.text(Self.auth(expiresIn: 120))
        let router = UsageTimerRouter(
            providers: [provider],
            isProviderEnabled: { _ in true },
            usageTimerSetting: setting,
            executor: fixture.executor(),
            store: fixture.store,
            report: { _, _ in },
            refresh: { _, _ in },
            now: { Self.instant }
        )
        router.receive(snapshot, trigger: .weeklyTimerCheck)
        await router.waitForPendingWork(providerIDs: [provider.provider.id])
        XCTAssertEqual(Array(http.requests.dropFirst(initialRequests)).map(\.url), [CodexUsageClient.refreshURL])
        XCTAssertEqual(CodexAuthStore.parseAuth(files.files[Self.path]!)?.tokens, rotated.tokens)
        await router.shutdown()
    }

    func testPreparationUsesExistingRefreshAndPersistsRotatedTokens() async throws {
        let original = try Self.auth(expiresIn: 120)
        let refreshed = try Self.auth(expiresIn: 3_600, refresh: "rotated-refresh")
        let files = FakeFiles([Self.path: try Self.text(original)])
        let newToken = try XCTUnwrap(refreshed.tokens?.accessToken)
        let refreshBody = try JSONSerialization.data(withJSONObject: [
            "access_token": newToken, "refresh_token": "rotated-refresh",
        ])
        let http = RoutingHTTPClient { request in
            if request.url == CodexUsageClient.refreshURL {
                return HTTPResponse(statusCode: 200, headers: [:], body: refreshBody)
            }
            XCTAssertEqual(request.headers["Authorization"], "Bearer \(newToken)")
            return Self.quotaResponse
        }
        let provider = makeProvider(files: files, http: http)
        let key = try XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: original))
        let session = try await provider.prepareWeeklyTimerSession(expectedAccountKey: key)
        XCTAssertEqual(session.authState.auth.tokens?.accessToken, newToken)
        XCTAssertEqual(session.authState.auth.tokens?.refreshToken, "rotated-refresh")
        XCTAssertEqual(CodexAuthStore.parseAuth(files.files[Self.path]!)?.tokens?.accessToken, newToken)
        XCTAssertEqual(http.requests.map(\.url), [CodexUsageClient.refreshURL, CodexUsageClient.usageURL])
    }

    func testPreparationDoesNotOverwriteAnExternalRotationDuringOAuthRefresh() async throws {
        let original = try Self.auth(expiresIn: 120)
        let external = try Self.auth(expiresIn: 3_600, refresh: "external-refresh")
        let files = FakeFiles([Self.path: try Self.text(original)])
        let externalText = try Self.text(external)
        let refreshBody = try JSONSerialization.data(withJSONObject: [
            "access_token": try XCTUnwrap(external.tokens?.accessToken), "refresh_token": "app-refresh",
        ])
        let http = RoutingHTTPClient { _ in
            files.files[Self.path] = externalText
            return HTTPResponse(statusCode: 200, headers: [:], body: refreshBody)
        }
        let provider = makeProvider(files: files, http: http)
        do {
            _ = try await provider.prepareWeeklyTimerSession(
                expectedAccountKey: XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: original))
            )
            XCTFail("A concurrent credential rotation must reject writeback")
        } catch {
            XCTAssertEqual(error as? CodexWeeklyTimerProviderError, .credentialsChanged)
        }
        XCTAssertEqual(files.files[Self.path], externalText)
        XCTAssertEqual(http.requests.map(\.url), [CodexUsageClient.refreshURL])
    }

    func testPreparationRejectsTokenWithoutEnoughExecutionLifetime() async throws {
        let auth = try Self.auth(expiresIn: 30, refresh: nil)
        let fixture = try fixture(auth: auth)
        do {
            _ = try await fixture.provider.prepareWeeklyTimerSession(
                expectedAccountKey: XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: auth))
            )
            XCTFail("Execution needs an access token valid beyond its deadline")
        } catch {
            XCTAssertEqual(error as? CodexAuthError, .tokenExpired)
        }
        XCTAssertNil(fixture.provider.weeklyTimerObservation)
    }

    func testWritebackPreservesSourceAndRejectsChangedAuthOrIdentity() async throws {
        let fixture = try fixture()
        let original = try XCTUnwrap(fixture.provider.authStore.loadAuth(at: Self.path))
        let rotated = try Self.auth(expiresIn: 7_200, refresh: "new-refresh")
        try await fixture.provider.persistUpdatedWeeklyTimerAuth(rotated, original: original)
        XCTAssertEqual(CodexAuthStore.parseAuth(fixture.files.files[Self.path]!), rotated)

        do {
            try await fixture.provider.persistUpdatedWeeklyTimerAuth(fixture.auth, original: original)
            XCTFail("Old session generation must not overwrite refreshed credentials")
        } catch {
            XCTAssertEqual(error as? CodexWeeklyTimerProviderError, .credentialsChanged)
        }
        do {
            try await fixture.provider.persistUpdatedWeeklyTimerAuth(
                try Self.auth(subject: "other"),
                original: original
            )
            XCTFail("A different subject must never be written to this account")
        } catch {
            XCTAssertEqual(error as? CodexWeeklyTimerProviderError, .accountChanged)
        }
        XCTAssertEqual(CodexAuthStore.parseAuth(fixture.files.files[Self.path]!), rotated)
    }

    func testSavedAccountPreparationAndWritebackDoNotTouchSharedCredentials() async throws {
        let auth = try Self.auth()
        let keychain = ServiceKeychain(values: [CodexAuthStore.keychainService: "shared-untouched"])
        let profile = AccountProfile(
            id: "saved",
            family: "codex",
            label: "Saved",
            identityKey: "workspace",
            createdAt: .distantPast
        )
        let vault = AccountCredentialVault(keychain: keychain)
        try vault.save(.init(credential: Self.text(auth), claudeOAuthAccount: nil), profile: profile)
        let store = CodexAuthStore(
            environment: FakeEnvironment(),
            files: FakeFiles(),
            keychain: keychain,
            scope: .accountSnapshot(profileID: profile.id),
            now: { Self.instant }
        )
        let provider = CodexProvider(
            authStore: store,
            usageClient: CodexUsageClient(http: FakeHTTPClient(response: Self.quotaResponse)),
            now: { Self.instant }
        )
        let session = try await provider.prepareWeeklyTimerSession(
            expectedAccountKey: XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: auth))
        )
        XCTAssertEqual(session.authState.source, .accountSnapshot(profileID: profile.id))

        let rotated = try Self.auth(expiresIn: 7_200, refresh: "saved-rotated")
        try await provider.persistUpdatedWeeklyTimerAuth(rotated, original: session.authState)
        XCTAssertEqual(try store.loadAccountSnapshot(profileID: profile.id)?.auth, rotated)
        XCTAssertEqual(keychain.values[CodexAuthStore.keychainService], "shared-untouched")
    }

    func testRefreshAndPreparationSerializeTheirNetworkWork() async throws {
        let auth = try Self.auth()
        let files = FakeFiles([Self.path: try Self.text(auth)])
        let http = TimerConcurrencyHTTPClient(response: Self.quotaResponse)
        let provider = makeProvider(files: files, http: http)
        let key = try XCTUnwrap(CodexWeeklyTimerIdentity.accountKey(for: auth))
        async let snapshot = provider.refresh()
        async let session = provider.prepareWeeklyTimerSession(expectedAccountKey: key)
        _ = try await (snapshot, session)
        let maximum = await http.maximumConcurrentRequests
        XCTAssertEqual(maximum, 1)
    }

    private func fixture(
        auth: CodexAuth? = nil
    ) throws -> (provider: CodexProvider, files: FakeFiles, http: FakeHTTPClient, auth: CodexAuth) {
        let resolved = try auth ?? Self.auth()
        let files = FakeFiles([Self.path: try Self.text(resolved)])
        let http = FakeHTTPClient(response: Self.quotaResponse)
        return (makeProvider(files: files, http: http), files, http, resolved)
    }

    private func makeProvider(
        files: FakeFiles,
        http: any HTTPClient,
        pricing: @escaping @Sendable () async -> ModelPricing = { .empty },
        now: @escaping @Sendable () -> Date = { CodexWeeklyTimerProviderTests.instant }
    ) -> CodexProvider {
        CodexProvider(
            authStore: CodexAuthStore(
                environment: FakeEnvironment(),
                files: files,
                keychain: FakeKeychain(),
                scope: .home(path: "/timer-test"),
                now: { Self.instant }
            ),
            usageClient: CodexUsageClient(http: http),
            logUsageScanner: CodexLogUsageScanner(cacheIdentityOverride: "weekly-timer-tests", rootsOverride: []),
            includeSharedUsage: false,
            now: now,
            pricing: pricing
        )
    }

    private func standardProvider(files: FakeFiles, http: any HTTPClient) -> CodexProvider {
        CodexProvider(
            authStore: CodexAuthStore(
                environment: FakeEnvironment(),
                files: files,
                keychain: FakeKeychain(),
                now: { Self.instant }
            ),
            usageClient: CodexUsageClient(http: http),
            logUsageScanner: CodexLogUsageScanner(
                cacheIdentityOverride: "weekly-timer-fallback-tests",
                rootsOverride: []
            ),
            includeSharedUsage: false,
            now: { Self.instant },
            pricing: { .empty }
        )
    }

    private nonisolated static var quotaResponse: HTTPResponse {
        HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(
                #"{"rate_limit":{"secondary_window":{"used_percent":0,"limit_window_seconds":604800,"reset_at":1800604800}}}"#
                    .utf8
            )
        )
    }

    private nonisolated static func allTimerQuotaResponse(exhaustedPool: String? = nil) throws -> HTTPResponse {
        func rate(_ pool: String) -> [String: Any] {
            [
                "primary_window": ["limit_window_seconds": 18_000, "used_percent": 0, "reset_at": 1_800_018_000],
                "secondary_window": [
                    "limit_window_seconds": 604_800, "used_percent": pool == exhaustedPool ? 100 : 0,
                    "reset_at": 1_800_604_800,
                ],
            ]
        }
        let body: [String: Any] = [
            "rate_limit": rate("default"),
            "additional_rate_limits": [
                ["limit_name": "GPT-5.3-Codex-Spark", "rate_limit": rate("spark")]
            ],
        ]
        return HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: body))
    }

    @MainActor
    private final class ModelRecordingExecutor: CodexWeeklyTimerExecuting {
        var models: [String?] = []

        func execute(
            auth: CodexAuth,
            canLaunch: @escaping @MainActor () async -> Bool
        ) async -> CodexWeeklyTimerExecutionResult {
            await execute(auth: auth, model: nil, canLaunch: canLaunch)
        }

        func execute(
            auth: CodexAuth,
            model: String?,
            canLaunch: @escaping @MainActor () async -> Bool
        ) async -> CodexWeeklyTimerExecutionResult {
            guard await canLaunch() else {
                return .init(launched: false, completed: false, updatedAuth: nil, failureDescription: nil)
            }
            models.append(model)
            return .init(launched: true, completed: true, updatedAuth: nil, failureDescription: nil)
        }
    }

    private nonisolated static func auth(
        subject: String = "subject",
        expiresIn: TimeInterval = 3_600,
        refresh: String? = "refresh"
    ) throws -> CodexAuth {
        let payload = try JSONSerialization.data(withJSONObject: [
            "sub": subject, "exp": 1_800_000_000 + expiresIn,
            "https://api.openai.com/auth": ["chatgpt_account_id": "workspace"],
        ]).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return CodexAuth(
            tokens: CodexTokens(accessToken: "e30.\(payload).signature", refreshToken: refresh, accountID: "workspace")
        )
    }

    private nonisolated static func text(_ auth: CodexAuth) throws -> String {
        String(decoding: try JSONEncoder().encode(auth), as: UTF8.self)
    }
}

private actor TimerConcurrencyHTTPClient: HTTPClient {
    var maximumConcurrentRequests = 0
    private var active = 0
    private let response: HTTPResponse

    init(response: HTTPResponse) { self.response = response }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        active += 1
        maximumConcurrentRequests = max(maximumConcurrentRequests, active)
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(10))
        return response
    }
}
