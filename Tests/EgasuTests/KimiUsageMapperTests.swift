import Foundation
import XCTest

@testable import Egasu

final class KimiUsageMapperTests: XCTestCase {
    func testMapsCurrentQuotaRatiosAndResetTimesWithoutGuessingPlan() throws {
        let mapped = try KimiUsageMapper.map(
            Data(
                #"""
                {"goods_version":2,"usages":{
                  "limit_5h":{"used_ratio":0.3,"reset_time":"2026-08-02T08:00:00Z"},
                  "limit_7d":{"used_ratio":"0.2","reset_time":"2026-08-09T00:00:00.123Z"},
                  "limit_month_total":{"used_ratio":0.9}
                }}
                """#.utf8
            )
        )

        XCTAssertNil(mapped.plan)
        XCTAssertEqual(mapped.lines.map(\.label), ["Session", "Weekly", "Total Usage"])
        let session = try XCTUnwrap(kimiProgress(mapped.lines, "Session"))
        XCTAssertEqual(session.used, 30, accuracy: 0.001)
        XCTAssertEqual(session.limit, 100)
        XCTAssertEqual(session.periodDurationMs, 18_000_000)
        XCTAssertEqual(session.resetsAt, EgasuISO8601.date(from: "2026-08-02T08:00:00Z"))
        let weekly = try XCTUnwrap(kimiProgress(mapped.lines, "Weekly"))
        XCTAssertEqual(weekly.used, 20, accuracy: 0.001)
        XCTAssertEqual(weekly.periodDurationMs, 604_800_000)
        XCTAssertEqual(weekly.resetsAt, EgasuISO8601.date(from: "2026-08-09T00:00:00.123Z"))
        let total = try XCTUnwrap(kimiProgress(mapped.lines, "Total Usage"))
        XCTAssertEqual(total.used, 90)
        XCTAssertNil(total.periodDurationMs)
    }

    func testCurrentZeroAndOverageRatiosRemainValidAndTakePrecedenceOverLegacyQuota() throws {
        let mapped = try KimiUsageMapper.map([
            "usages": ["limit_5h": ["used_ratio": 0], "limit_7d": ["used_ratio": "1.25"]],
            "usage": ["limit": 100, "used": 99],
        ])

        XCTAssertEqual(mapped.lines.map(\.label), ["Session", "Weekly"])
        XCTAssertEqual(kimiProgress(mapped.lines, "Session")?.used, 0)
        XCTAssertEqual(kimiProgress(mapped.lines, "Weekly")?.used, 125)
    }

    func testCurrentQuotaRejectsInvalidRatiosAndDoesNotFallBackToLegacyQuota() {
        for ratio: Any in [true, -0.01, "NaN", Double.infinity, Double.greatestFiniteMagnitude, NSNull()] {
            XCTAssertThrowsError(
                try KimiUsageMapper.map([
                    "usages": ["limit_5h": ["used_ratio": ratio]],
                    "usage": ["limit": 100, "used": 50],
                ])
            ) { error in
                XCTAssertEqual(error as? KimiUsageError, .invalidResponse)
            }
        }
        for usages: Any in ["wrong", ["limit_5h": "wrong"], ["limit_5h": [:]]] {
            XCTAssertThrowsError(try KimiUsageMapper.map(["usages": usages])) { error in
                XCTAssertEqual(error as? KimiUsageError, .invalidResponse)
            }
        }
    }

    func testMonthlyOnlyQuotaPreservesResetWithoutInventingSessionWeeklyOrDuration() throws {
        let mapped = try KimiUsageMapper.map([
            "goods_version": 2,
            "usages": [
                "limit_month_total": ["used_ratio": 0.25, "reset_time": "2026-12-14T00:00:00Z"],
                "limit_month_code": ["used_ratio": 0.15, "reset_time": "2026-12-14T00:00:00Z"],
            ],
        ])

        XCTAssertEqual(mapped.lines.map(\.label), ["Total Usage"])
        let total = try XCTUnwrap(kimiProgress(mapped.lines, "Total Usage"))
        XCTAssertEqual(total.used, 25)
        XCTAssertEqual(total.limit, 100)
        XCTAssertEqual(total.resetsAt, EgasuISO8601.date(from: "2026-12-14T00:00:00Z"))
        XCTAssertNil(total.periodDurationMs)
        XCTAssertNil(mapped.plan)
    }

    func testCodeContributionAloneDoesNotReplaceMonthlyTotal() {
        XCTAssertThrowsError(
            try KimiUsageMapper.map([
                "usages": ["limit_month_code": ["used_ratio": 1.25]]
            ])
        ) { error in
            XCTAssertEqual(error as? KimiUsageError, .quotaUnavailable)
        }
    }

    func testIdenticalTotalAndCodeRatiosProduceOneMonthlyMetric() throws {
        let mapped = try KimiUsageMapper.map([
            "usages": ["limit_month_total": ["used_ratio": 0.0139], "limit_month_code": ["used_ratio": 0.0139]]
        ])

        XCTAssertEqual(mapped.lines.map(\.label), ["Total Usage"])
        XCTAssertEqual(try XCTUnwrap(kimiProgress(mapped.lines, "Total Usage")).used, 1.39, accuracy: 0.0001)
    }

    func testUnusedCodeContributionDoesNotInvalidateReportedTotal() throws {
        for value: Any in ["invalid", ["used_ratio": true], ["used_ratio": "NaN"], NSNull()] {
            let mapped = try KimiUsageMapper.map([
                "usages": ["limit_month_total": ["used_ratio": 0.25], "limit_month_code": value]
            ])

            XCTAssertEqual(mapped.lines.map(\.label), ["Total Usage"])
            XCTAssertEqual(kimiProgress(mapped.lines, "Total Usage")?.used, 25)
        }
    }

    func testMissingOrNullMonthlyFieldsDoNotInventUsage() throws {
        let mapped = try KimiUsageMapper.map([
            "usages": ["limit_5h": ["used_ratio": 0], "limit_month_total": NSNull(), "limit_month_code": NSNull()]
        ])

        XCTAssertEqual(mapped.lines.map(\.label), ["Session"])
        XCTAssertEqual(kimiProgress(mapped.lines, "Session")?.used, 0)
    }

    func testMalformedMonthlyRatiosAreNotReportedAsZero() {
        for value: Any in [true, -1, "NaN", Double.infinity, Double.greatestFiniteMagnitude, NSNull()] {
            XCTAssertThrowsError(
                try KimiUsageMapper.map([
                    "usages": ["limit_5h": ["used_ratio": 0], "limit_month_total": ["used_ratio": value]]
                ])
            ) { error in
                XCTAssertEqual(error as? KimiUsageError, .invalidResponse)
            }
        }
    }

    func testMaps300MinuteWindowToSessionAndTopLevelUsageToWeekly() throws {
        let mapped = try KimiUsageMapper.map(Data(fullUsageJSON.utf8))

        XCTAssertEqual(mapped.plan, "Allegro")
        XCTAssertEqual(mapped.lines.map(\.label), ["Session", "Weekly"])

        let session = try XCTUnwrap(kimiProgress(mapped.lines, "Session"))
        XCTAssertEqual(session.used, 25, accuracy: 0.001)
        XCTAssertEqual(session.limit, 100)
        XCTAssertEqual(session.format, .percent)
        XCTAssertEqual(session.periodDurationMs, 18_000_000)
        XCTAssertEqual(session.resetsAt, EgasuISO8601.date(from: "2026-08-02T08:00:00Z"))

        let weekly = try XCTUnwrap(kimiProgress(mapped.lines, "Weekly"))
        XCTAssertEqual(weekly.used, 60, accuracy: 0.001)
        XCTAssertEqual(weekly.periodDurationMs, 604_800_000)
        XCTAssertEqual(weekly.resetsAt, EgasuISO8601.date(from: "2026-08-09T00:00:00Z"))
    }

    func testClassifiesSessionByDurationRatherThanArrayPosition() throws {
        let root: [String: Any] = [
            "limits": [
                [
                    "window": ["duration": 1, "timeUnit": "TIME_UNIT_DAY"],
                    "detail": ["limit": 100, "used": 99],
                ],
                [
                    "window": ["duration": 5, "timeUnit": "TIME_UNIT_HOUR"],
                    "detail": ["limit": 20, "used": 4],
                ],
            ]
        ]

        let mapped = try KimiUsageMapper.map(root)

        XCTAssertEqual(mapped.lines.map(\.label), ["Session"])
        XCTAssertEqual(kimiProgress(mapped.lines, "Session")?.used ?? -1, 20, accuracy: 0.001)
    }

    func testParsesStringCountsAndDerivesUsedFromRemaining() throws {
        let root: [String: Any] = [
            "limits": [
                [
                    "window": ["duration": "300", "timeUnit": "TIME_UNIT_MINUTE"],
                    "detail": [
                        "limit": "80",
                        "remaining": "60",
                        "resetTime": "2026-08-02T08:00:00.123Z",
                    ],
                ]
            ],
            "usage": ["limit": "200", "remaining": "50"],
        ]

        let mapped = try KimiUsageMapper.map(root)

        XCTAssertEqual(kimiProgress(mapped.lines, "Session")?.used ?? -1, 25, accuracy: 0.001)
        XCTAssertEqual(kimiProgress(mapped.lines, "Weekly")?.used ?? -1, 75, accuracy: 0.001)
        XCTAssertEqual(
            kimiProgress(mapped.lines, "Session")?.resetsAt,
            EgasuISO8601.date(from: "2026-08-02T08:00:00.123Z")
        )
    }

    func testRejectsLegacyWindowDurationsAtOrAboveIntegerLimit() {
        for duration in ["9223372036854776", #""9223372036854776""#, "9223372036854778", "1e308"] {
            let data = Data(
                """
                {"limits":[{
                  "window":{"duration":\(duration),"timeUnit":"TIME_UNIT_SECOND"},
                  "detail":{"limit":100,"used":25}
                }],"usage":{"limit":100,"used":60}}
                """.utf8
            )

            XCTAssertThrowsError(try KimiUsageMapper.map(data), duration) { error in
                XCTAssertEqual(error as? KimiUsageError, .invalidResponse)
            }
        }
    }

    func testRepresentableNonSessionWindowNearIntegerLimitPreservesWeeklyQuota() throws {
        let mapped = try KimiUsageMapper.map(
            Data(
                #"""
                {"limits":[{
                  "window":{"duration":9223372036854774,"timeUnit":"TIME_UNIT_SECOND"},
                  "detail":{"limit":100,"used":25}
                }],"usage":{"limit":100,"used":60}}
                """#.utf8
            )
        )

        XCTAssertEqual(mapped.lines.map(\.label), ["Weekly"])
        XCTAssertEqual(kimiProgress(mapped.lines, "Weekly")?.used, 60)
    }

    func testUsedAboveLimitIsNotClamped() throws {
        let mapped = try KimiUsageMapper.map([
            "usage": ["limit": 100, "used": 125]
        ])

        XCTAssertEqual(kimiProgress(mapped.lines, "Weekly")?.used, 125)
    }

    func testRejectsDuplicateSessionCandidates() {
        let session: [String: Any] = [
            "window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
            "detail": ["limit": 100, "used": 10],
        ]

        XCTAssertThrowsError(try KimiUsageMapper.map(["limits": [session, session]])) { error in
            XCTAssertEqual(error as? KimiUsageError, .invalidResponse)
        }
    }

    func testRejectsWronglyTypedOrNonpositiveQuota() {
        let invalidRoots: [[String: Any]] = [
            ["limits": "wrong"],
            ["usage": "wrong"],
            ["usage": ["limit": 0, "used": 0]],
            ["usage": ["limit": 100, "used": -1]],
            ["usage": ["limit": true, "used": 1]],
            ["limits": [["window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"], "detail": "wrong"]]],
        ]

        for root in invalidRoots {
            XCTAssertThrowsError(try KimiUsageMapper.map(root)) { error in
                XCTAssertEqual(error as? KimiUsageError, .invalidResponse)
            }
        }
    }

    func testKnownMembershipLevelsMapToOfficialPlanNames() throws {
        let cases = [
            ("LEVEL_FREE", "Adagio"),
            ("LEVEL_BASIC", "Moderato"),
            ("LEVEL_INTERMEDIATE", "Allegretto"),
            ("LEVEL_ADVANCED", "Allegro"),
            ("LEVEL_STANDARD", "Vivace"),
        ]

        for (level, expected) in cases {
            let mapped = try KimiUsageMapper.map([
                "user": ["membership": ["level": level]],
                "usage": ["limit": 100, "used": 1],
            ])
            XCTAssertEqual(mapped.plan, expected)
        }
    }

    func testUnknownMembershipLevelFallsBackToReadableValue() throws {
        let cases = [
            ("LEVEL_TEAM_PRO", "Team Pro"),
            ("level_team_pro", "Team Pro"),
            ("enterprise-custom", "Enterprise Custom"),
            ("UNKNOWN_FUTURE_TIER", "Unknown Future Tier"),
        ]

        for (level, expected) in cases {
            let mapped = try KimiUsageMapper.map([
                "user": ["membership": ["level": level]],
                "usage": ["limit": 100, "used": 1],
            ])
            XCTAssertEqual(mapped.plan, expected)
        }
    }

    func testUnspecifiedMembershipLevelHasNoPlan() throws {
        let mapped = try KimiUsageMapper.map([
            "user": ["membership": ["level": "LEVEL_UNSPECIFIED"]],
            "usage": ["limit": 100, "used": 1],
        ])

        XCTAssertNil(mapped.plan)
    }

    func testNonBoosterWalletIsIgnoredWithoutChangingQuota() throws {
        let root: [String: Any] = [
            "boosterWallet": ["balance": ["type": "SUBSCRIPTION", "amountLeft": 9_999]],
            "usage": ["limit": 100, "used": 20],
        ]

        let mapped = try KimiUsageMapper.map(root)

        XCTAssertEqual(mapped.lines.map(\.label), ["Weekly"])
        XCTAssertEqual(kimiProgress(mapped.lines, "Weekly")?.used, 20)
    }

    func testNoUsableQuotaThrowsQuotaUnavailable() {
        let roots: [[String: Any]] = [
            [:],
            ["user": ["membership": ["level": "LEVEL_TEAM"]]],
            [
                "limits": [
                    [
                        "window": ["duration": 1, "timeUnit": "TIME_UNIT_DAY"],
                        "detail": ["limit": 100, "used": 1],
                    ]
                ]
            ],
        ]

        for root in roots {
            XCTAssertThrowsError(try KimiUsageMapper.map(root)) { error in
                XCTAssertEqual(error as? KimiUsageError, .quotaUnavailable)
            }
        }
    }

    func testMalformedJSONThrowsInvalidResponse() {
        XCTAssertThrowsError(try KimiUsageMapper.map(Data("not-json".utf8))) { error in
            XCTAssertEqual(error as? KimiUsageError, .invalidResponse)
        }
    }

    private let fullUsageJSON = #"""
        {
          "user": {"membership": {"level": "LEVEL_ADVANCED"}},
          "limits": [
            {
              "window": {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"},
              "detail": {"limit": 400, "used": 100, "resetTime": "2026-08-02T08:00:00Z"}
            }
          ],
          "usage": {"limit": 1000, "used": 600, "resetTime": "2026-08-09T00:00:00Z"}
        }
        """#
}

private func kimiProgress(
    _ lines: [MetricLine],
    _ label: String
) -> (used: Double, limit: Double, format: ProgressFormat, resetsAt: Date?, periodDurationMs: Int?)? {
    guard
        case .progress(_, let used, let limit, let format, let resetsAt, let periodDurationMs, _) =
            lines.first(where: { $0.label == label })
    else {
        return nil
    }
    return (used, limit, format, resetsAt, periodDurationMs)
}
