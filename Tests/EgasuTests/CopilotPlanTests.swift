import XCTest

@testable import Egasu

final class CopilotPlanTests: XCTestCase {
    @MainActor
    func testFreeRefreshPreservesQuotaLinesWithoutOrganizationBilling() async throws {
        var body = freeQuotaBody()
        body["access_type_sku"] = "free_limited_copilot"
        body["token_based_billing"] = true
        let http = FakeHTTPClient(
            response: HTTPResponse(
                statusCode: 200,
                headers: [:],
                body: try JSONSerialization.data(withJSONObject: body)
            )
        )
        let suiteName = "CopilotPlanTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let provider = CopilotProvider(
            authStore: CopilotAuthStore(
                files: FakeFiles([CopilotAuthStore.editorAppsPath: #"{"github.com":{"oauth_token":"gho_test"}}"#]),
                keychain: FakeKeychain()
            ),
            usageClient: CopilotUsageClient(http: http),
            orgBillingClient: CopilotOrgBillingClient(http: http),
            usageScanner: .init(databasePath: { nil }),
            sharedUsage: .init(collectors: []),
            defaults: defaults
        )

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertEqual(snapshot.plan, "Free")
        XCTAssertEqual(snapshot.lines.map(\.label), ["Chat", "Completions"])
        for (label, expected) in [("Chat", 10.0), ("Completions", 5.0)] {
            guard case let .progress(_, used, limit, format, _, _, _) = try XCTUnwrap(snapshot.line(label: label))
            else {
                return XCTFail("Expected a progress line for \(label)")
            }
            XCTAssertEqual(used, expected, accuracy: 1e-9, label)
            XCTAssertEqual(limit, 100, label)
            XCTAssertEqual(format, .percent, label)
        }
        XCTAssertEqual(http.requests.map(\.url.path), ["/copilot_internal/user"])
    }

    @MainActor
    func testFreeRefreshWithoutUsableQuotasDoesNotRequestOrganizationBilling() async throws {
        let unusableQuotas: [[String: Any]?] = [
            nil, [:],
            [
                "premium_interactions": ["entitlement": 0, "remaining": 0, "credits_used": 12],
                "chat": ["entitlement": -1, "remaining": -1],
                "completions": ["entitlement": 0, "remaining": 0],
            ],
        ]
        for quotas in unusableQuotas {
            for cachedOrg in [nil, "previous-org"] as [String?] {
                var body: [String: Any] = [
                    "copilot_plan": "individual",
                    "access_type_sku": "free_limited_copilot",
                    "token_based_billing": true,
                ]
                if let quotas { body["quota_snapshots"] = quotas }
                let http = FakeHTTPClient(
                    response: HTTPResponse(
                        statusCode: 200,
                        headers: [:],
                        body: try JSONSerialization.data(withJSONObject: body)
                    )
                )
                let suiteName = "CopilotPlanTests-\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
                defer { defaults.removePersistentDomain(forName: suiteName) }
                if let cachedOrg { defaults.set(cachedOrg, forKey: CopilotProvider.billingOrgDefaultsKey) }
                let provider = CopilotProvider(
                    authStore: CopilotAuthStore(
                        files: FakeFiles([
                            CopilotAuthStore.editorAppsPath: #"{"github.com":{"oauth_token":"gho_test"}}"#
                        ]),
                        keychain: FakeKeychain()
                    ),
                    usageClient: CopilotUsageClient(http: http),
                    orgBillingClient: CopilotOrgBillingClient(http: http),
                    usageScanner: .init(databasePath: { nil }),
                    sharedUsage: .init(collectors: []),
                    defaults: defaults
                )

                let snapshot = await provider.refresh()

                XCTAssertEqual(snapshot.errorCategory, .notAvailable)
                XCTAssertEqual(snapshot.lines.count, 1)
                XCTAssertTrue(snapshot.lines.allSatisfy(\.isError))
                XCTAssertEqual(http.requests.map(\.url.path), ["/copilot_internal/user"])
                XCTAssertEqual(defaults.string(forKey: CopilotProvider.billingOrgDefaultsKey), cachedOrg)
            }
        }
    }

    func testKnownFreeSKUChangesOnlyPlanLabel() throws {
        var body = freeQuotaBody()
        let baseline = try CopilotUsageMapper.map(body: body)
        body["access_type_sku"] = "free_limited_copilot"
        let response = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: try JSONSerialization.data(withJSONObject: body)
        )

        let mapped = try CopilotUsageMapper.map(response)

        XCTAssertEqual(mapped.plan, "Free")
        XCTAssertEqual(mapped.lines, baseline.lines)
        XCTAssertEqual(mapped.isOrgManagedSeat, baseline.isOrgManagedSeat)
        XCTAssertEqual(mapped.hasInvalidPersonalCredits, baseline.hasInvalidPersonalCredits)
    }

    func testIndividualWithoutKnownFreeSKUIsNotAssumedFree() throws {
        for sku in [nil, "unknown_sku"] as [String?] {
            var body = freeQuotaBody()
            if let sku { body["access_type_sku"] = sku }

            let mapped = try CopilotUsageMapper.map(body: body)

            XCTAssertEqual(mapped.plan, "Individual")
        }
    }

    func testKnownFreeSKUDoesNotRequirePlanName() throws {
        var body = freeQuotaBody()
        body.removeValue(forKey: "copilot_plan")
        body["access_type_sku"] = "free_limited_copilot"

        let mapped = try CopilotUsageMapper.map(body: body)

        XCTAssertEqual(mapped.plan, "Free")
    }

    func testExplicitFreePlanWithoutSKUIsNeverAnOrganizationSeat() throws {
        var body = freeQuotaBody()
        body["copilot_plan"] = " FREE "
        body["token_based_billing"] = true
        XCTAssertEqual(try CopilotUsageMapper.map(body: body).plan, "Free")

        body.removeValue(forKey: "quota_snapshots")
        XCTAssertThrowsError(try CopilotUsageMapper.map(body: body)) { error in
            XCTAssertEqual(error as? CopilotUsageError, .quotaUnavailable)
        }
    }

    func testOrganizationPlansAndCreditsSurviveMissingOrUnknownSKU() throws {
        for (plan, label) in [("business", "Business"), ("enterprise", "Enterprise")] {
            for sku in [nil, "unknown_sku"] as [String?] {
                var body: [String: Any] = [
                    "copilot_plan": plan,
                    "token_based_billing": true,
                    "quota_snapshots": [
                        "premium_interactions": ["entitlement": 0, "remaining": 0, "credits_used": 12]
                    ],
                ]
                if let sku { body["access_type_sku"] = sku }

                let mapped = try CopilotUsageMapper.map(body: body)

                XCTAssertEqual(mapped.plan, label)
                XCTAssertTrue(mapped.isOrgManagedSeat)
                XCTAssertFalse(mapped.hasInvalidPersonalCredits)
                XCTAssertEqual(
                    mapped.lines,
                    [.values(label: "Credits", values: [MetricValue(number: 12, kind: .count)])]
                )
            }
        }
    }

    private func freeQuotaBody() -> [String: Any] {
        [
            "copilot_plan": "individual",
            "quota_snapshots": [
                "premium_interactions": ["entitlement": 0, "remaining": 0],
                "chat": ["entitlement": 200, "remaining": 180],
                "completions": ["entitlement": 2000, "remaining": 1900],
            ],
        ]
    }
}
