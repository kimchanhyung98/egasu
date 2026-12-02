import XCTest

@testable import Egasu

final class CursorPricingContextTests: XCTestCase {
    func testSourceSpecificMemoDoesNotReuseAnotherProvidersRate() {
        let sourceOrders: [[ModelPricing.Source]] = [[.api, .cursor], [.cursor, .api]]
        for sources in sourceOrders {
            let pricing = makePricing(supplement: [
                "grok-4.5": rates(input: 2, cacheRead: 0.3, output: 6),
                "cursor/grok-4.5": rates(input: 2, cacheRead: 0.5, output: 6),
            ])

            for source in sources + sources {
                XCTAssertEqual(
                    pricing.resolve(model: "grok-4.5", source: source)?.cacheReadPerMillion,
                    source == .cursor ? 0.5 : 0.3
                )
            }
            XCTAssertEqual(pricing.resolve(model: "grok-4.5")?.cacheReadPerMillion, 0.3)
        }
    }

    func testLegacyCursorAliasKeepsItsOwnRate() throws {
        let pricing = try makePricing(
            supplement: [
                "grok-4.5": rates(input: 2, cacheRead: 0.3, output: 6),
                "cursor/grok-4.5": rates(input: 2, cacheRead: 0.5, output: 6),
            ],
            aliases: [
                (#"^cursor/grok-4\.5-high$"#, "cursor/grok-4.5"),
                (#"^grok-4\.5-high$"#, "grok-4.5"),
            ]
        )
        let tokens = TokenBreakdown(cacheRead: 1_000_000)
        XCTAssertEqual(pricing.estimatedCostDollars(model: "grok-4.5-high", tokens: tokens, source: .cursor), 0.5)
        XCTAssertEqual(pricing.estimatedCostDollars(model: "grok-4.5-high", tokens: tokens), 0.3)
    }

    func testCursorExactSupplementWinsWhenScopedAliasTargetIsMissing() throws {
        let pricing = try makePricing(
            supplement: ["cursor/model": rates(input: 4, cacheRead: 0.2, output: 20)],
            aliases: [(#"^cursor/model$"#, "missing-target")],
            primary: ["model": rates(input: 90, cacheRead: 90, output: 90)]
        )

        XCTAssertEqual(pricing.resolve(model: "model", source: .cursor)?.inputPerMillion, 4)
        XCTAssertEqual(pricing.resolve(model: "model")?.inputPerMillion, 90)
    }

    func testMissingCursorOverrideRetainsSharedAliasesAndFastRates() throws {
        let standard = rates(input: 2, cacheRead: 0.2, output: 10, fast: 2)
        let pricing = try makePricing(
            aliases: [
                (#"^cursor/model-high$"#, "missing-target"),
                (#"^model-high$"#, "model"),
                (#"^model-high-fast$"#, "model-fast"),
            ],
            primary: ["model": standard]
        )

        XCTAssertEqual(pricing.resolve(model: "model-high", source: .cursor), standard)
        XCTAssertEqual(pricing.resolve(model: "model-high-fast", source: .cursor)?.inputPerMillion, 4)
    }

    func testScopedAliasCannotSelectCommunityCatalogEntry() throws {
        let pricing = try makePricing(
            aliases: [(#"^cursor/unlisted$"#, "reseller-only")],
            primary: ["reseller-only": rates(input: 99, cacheRead: 99, output: 99)]
        )

        XCTAssertNil(pricing.resolve(model: "unlisted", source: .cursor))
    }

    func testCursorScopeDoesNotBecomeAFuzzyCatalogSearchTerm() {
        let pricing = makePricing(primary: ["cursor": rates(input: 99, cacheRead: 99, output: 99)])

        XCTAssertNil(pricing.resolve(model: "unknown-model-9000", source: .cursor))
        XCTAssertNil(
            pricing.estimatedCostDollars(
                model: "unknown-model-9000",
                tokens: TokenBreakdown(input: 1_000),
                source: .cursor
            )
        )
    }

    func testLegacyCursorRatesRespectRequestTierOptOut() throws {
        var fast = rates(input: 4, cacheRead: 1, output: 12)
        fast.longContextThresholdTokens = 256_000
        fast.inputAbove200kPerMillion = 6
        fast.cacheWriteAbove200kPerMillion = 6
        fast.cacheReadAbove200kPerMillion = 1.5
        fast.outputAbove200kPerMillion = 18
        let pricing = makePricing(supplement: ["cursor/grok-4.7-fast": fast])
        let tokens = TokenBreakdown(input: 300_000, output: 100_000)
        XCTAssertEqual(
            try XCTUnwrap(
                pricing.estimatedCostDollars(
                    model: "grok-4.7-fast",
                    tokens: tokens,
                    applyLongContextRates: false,
                    source: .cursor
                )
            ),
            2.4,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(pricing.estimatedCostDollars(model: "grok-4.7-fast", tokens: tokens, source: .cursor)),
            3.6,
            accuracy: 0.000_001
        )
    }

    func testBundledGrokCacheRatesFollowTheProvider() throws {
        let pricing = TestPricing.bundled
        let tokens = TokenBreakdown(cacheRead: 100_000)

        XCTAssertEqual(
            try XCTUnwrap(pricing.estimatedCostDollars(model: "grok-4.5", tokens: tokens)),
            0.03,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(pricing.estimatedCostDollars(model: "grok-4.5", tokens: tokens, source: .cursor)),
            0.05,
            accuracy: 0.000_001
        )
    }

    func testLegacyCatalogKeepsCursorRatesSeparateFromDirectAPIPrices() throws {
        let pricing = TestPricing.bundled
        let tokens = TokenBreakdown(input: 100_000, cacheWrite5m: 100_000, cacheRead: 100_000, output: 100_000)
        let expected = [
            (model: "grok-4.5", cursor: 1.05, api: 1.03),
            (model: "gemini-3.5-flash-high", cursor: 1.215, api: 1.065),
            (model: "gemini-3.6-flash", cursor: 1.065, api: 1.065),
            (model: "glm-5.3-flash-high", cursor: 0.0829, api: 0.083),
        ]

        for value in expected {
            XCTAssertEqual(
                try XCTUnwrap(
                    pricing.estimatedCostDollars(
                        model: value.model,
                        tokens: tokens,
                        applyLongContextRates: false,
                        source: .cursor
                    )
                ),
                value.cursor,
                accuracy: 0.000_001,
                value.model
            )
            XCTAssertEqual(
                try XCTUnwrap(
                    pricing.estimatedCostDollars(model: value.model, tokens: tokens, applyLongContextRates: false)
                ),
                value.api,
                accuracy: 0.000_001,
                value.model
            )
        }
    }

    func testCursorModelDetailsKeepSeparateFamiliesAndHidePricingScope() throws {
        let pricing = TestPricing.bundled
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = [
            ("gemini-3.5-flash-high", 0.9), ("gemini-3.6-flash-low", 0.75),
            ("gemini-3.7-flash-high", 0.375), ("gemini-3.8-flash-low", 0.75),
            ("grok-4.7-high-fast", 1.2), ("grok-4.7-low", 0.6),
        ].map { CursorUsageEvent(date: now, model: $0.0, tokens: TokenBreakdown(output: 100_000), costUSD: $0.1) }
        var lines: [MetricLine] = []
        let history = CursorUsageMapper.appendSpendLines(rows: rows, now: now, pricing: pricing, to: &lines)

        let models = try XCTUnwrap(history.modelUsage?.daily.first?.models)
        let expectedFamilies: Set<String> = [
            "gemini-3.5-flash", "gemini-3.6-flash", "gemini-3.7-flash", "gemini-3.8-flash", "grok-4.7",
        ]
        XCTAssertEqual(Set(models.map(\.model)), expectedFamilies)
        let gemini35 = try XCTUnwrap(models.first { $0.model == "gemini-3.5-flash" })
        XCTAssertEqual(try XCTUnwrap(gemini35.costUSD), 0.9, accuracy: 0.000_001)
        XCTAssertEqual(gemini35.variants?.map(\.model), ["gemini-3.5-flash-high"])
        let gemini36 = try XCTUnwrap(models.first { $0.model == "gemini-3.6-flash" })
        XCTAssertEqual(try XCTUnwrap(gemini36.costUSD), 0.75, accuracy: 0.000_001)
        XCTAssertEqual(gemini36.variants?.map(\.model), ["gemini-3.6-flash-low"])
        for (family, variant, cost) in [
            ("gemini-3.7-flash", "gemini-3.7-flash-high", 0.375),
            ("gemini-3.8-flash", "gemini-3.8-flash-low", 0.75),
        ] {
            let entry = try XCTUnwrap(models.first { $0.model == family })
            XCTAssertEqual(entry.totalTokens, 100_000)
            XCTAssertEqual(try XCTUnwrap(entry.costUSD), cost, accuracy: 0.000_001)
            XCTAssertEqual(entry.variants?.map(\.model), [variant])
        }
        let grok = try XCTUnwrap(models.first { $0.model == "grok-4.7" })
        XCTAssertEqual(grok.totalTokens, 200_000)
        XCTAssertEqual(try XCTUnwrap(grok.costUSD), 1.8, accuracy: 0.000_001)
        XCTAssertEqual(Set(try XCTUnwrap(grok.variants).map(\.model)), ["grok-4.7-high-fast", "grok-4.7-low"])
        guard case .values(_, _, _, _, _, let breakdown) = lines.first(where: { $0.label == "Today" }) else {
            return XCTFail("Expected today's spend details")
        }
        XCTAssertEqual(
            Set(try XCTUnwrap(breakdown).models.map(\.model)),
            expectedFamilies
        )
    }

    func testRepeatedCursorModelUsesCurrentAliasOnEachRefresh() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = ["model", " model "].map {
            CursorUsageEvent(date: now, model: $0, tokens: TokenBreakdown(output: 2), costUSD: 0.25)
        }
        for family in ["original", "renamed"] {
            let pricing = try makePricing(aliases: [("^cursor/model$", family)])
            var lines: [MetricLine] = []
            let history = CursorUsageMapper.appendSpendLines(rows: rows, now: now, pricing: pricing, to: &lines)
            let models = try XCTUnwrap(history.modelUsage?.daily.first?.models)
            XCTAssertEqual(models.map(\.model), [family])
            XCTAssertEqual(models.first?.totalTokens, 4)
            XCTAssertEqual(models.first?.costUSD, 0.5)
            XCTAssertEqual(models.first?.variants?.map(\.model), ["model"])
        }
    }

    private func rates(input: Double, cacheRead: Double, output: Double, fast: Double = 1) -> ModelRates {
        ModelRates(
            inputPerMillion: input,
            outputPerMillion: output,
            cacheWritePerMillion: input,
            cacheReadPerMillion: cacheRead,
            fastMultiplier: fast
        )
    }

    private func makePricing(
        supplement: [String: ModelRates] = [:],
        primary: [String: ModelRates] = [:]
    ) -> ModelPricing {
        ModelPricing(
            supplement: PricingSupplement(pricing: supplement),
            primary: PricingCatalog(entries: primary),
            secondary: PricingCatalog()
        )
    }

    private func makePricing(
        supplement: [String: ModelRates] = [:],
        aliases: [(String, String)],
        primary: [String: ModelRates] = [:]
    ) throws -> ModelPricing {
        let rules = try aliases.map { pattern, canonical in
            PricingSupplement.AliasRule(pattern: try NSRegularExpression(pattern: pattern), canonical: canonical)
        }
        return ModelPricing(
            supplement: PricingSupplement(pricing: supplement, aliasRules: rules),
            primary: PricingCatalog(entries: primary),
            secondary: PricingCatalog()
        )
    }
}
