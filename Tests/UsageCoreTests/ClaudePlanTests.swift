import XCTest
@testable import UsageCore

/// 정해진 결과를 돌려주는 실시간 조회 스텁. 네트워크를 타지 않는다.
private struct FixedFetcher: LiveUsageFetching {
    let windows: [LiveLimitWindow]
    let planLabel: String?

    func fetch(now: Date) throws -> LiveUsageResult {
        LiveUsageResult(windows: windows, planLabel: planLabel, fetchedAt: now)
    }
}

/// 2026-10-30 요금제 이름 개편(Max 5x → Max, Max 20x → Ultra)과 Ultra 대응.
final class ClaudePlanTests: XCTestCase {

    private func label(tier: String? = nil, subscription: String? = nil) -> String? {
        Credentials.Claude(
            accessToken: "x",
            expiresAt: nil,
            subscriptionType: subscription,
            rateLimitTier: tier
        ).planLabel
    }

    // MARK: - 등급 식별자

    func testRateLimitTierMapsToCurrentNames() {
        // 이 맥의 실제 값: subscriptionType "max" + rateLimitTier "default_claude_max_5x".
        XCTAssertEqual(label(tier: "default_claude_max_5x", subscription: "max"), "Max")
        XCTAssertEqual(label(tier: "default_claude_max_20x", subscription: "max"), "Ultra",
                       "Ultra도 subscriptionType이 max일 수 있다 — 배수가 붙은 등급이 이겨야 한다")
        XCTAssertEqual(label(tier: "default_claude_ultra"), "Ultra")
        XCTAssertEqual(label(tier: "default_claude_ultra", subscription: "max"), "Ultra")
    }

    func testTierMatchingIgnoresCaseAndSeparators() {
        XCTAssertEqual(label(tier: "DEFAULT_CLAUDE_MAX_20X"), "Ultra")
        XCTAssertEqual(label(tier: "claude-max-5x"), "Max")
        XCTAssertEqual(label(tier: "claude_ultra_plan"), "Ultra")
    }

    func testSubscriptionTypeAlone() {
        XCTAssertEqual(label(subscription: "pro"), "Pro")
        XCTAssertEqual(label(subscription: "max"), "Max")
        XCTAssertEqual(label(subscription: "free"), "Free")
        XCTAssertEqual(label(subscription: "team"), "Team")
        XCTAssertEqual(label(subscription: "enterprise"), "Enterprise")
        XCTAssertEqual(label(subscription: "ultra"), "Ultra")
    }

    func testTeamSeatIsKeptWhenPresent() {
        XCTAssertEqual(label(tier: "default_claude_team_premium", subscription: "team"), "Team Premium")
        XCTAssertEqual(label(tier: "default_claude_team_standard", subscription: "team"), "Team Standard")
    }

    /// `default`나 `default_claude_ai`는 등급을 말해 주지 않는다. subscriptionType으로 넘어간다.
    func testUninformativeTierFallsBackToSubscriptionType() {
        XCTAssertEqual(label(tier: "default", subscription: "max"), "Max")
        XCTAssertEqual(label(tier: "default_claude_ai", subscription: "pro"), "Pro")
        XCTAssertEqual(label(tier: "", subscription: "free"), "Free")
    }

    /// 모르는 식별자는 사람이 읽을 만하게 다듬는다. 원문을 그대로 내지도, nil로 지우지도 않는다.
    func testUnknownIdentifiersAreHumanized() {
        XCTAssertEqual(label(tier: "default_claude_mega_plan"), "Mega Plan")
        XCTAssertEqual(label(tier: "default_claude_mega_3x"), "Mega 3x")
        XCTAssertEqual(label(subscription: "business_plus"), "Business Plus")
        // 모르는 등급이어도 subscriptionType이 표에 있으면 그쪽이 더 믿을 만하다.
        XCTAssertEqual(label(tier: "default_raven", subscription: "team"), "Team")
        // 둘 다 모르면 등급 쪽이 더 자세하다.
        XCTAssertEqual(label(tier: "default_claude_mega_3x", subscription: "mega"), "Mega 3x")
    }

    func testNoIdentifiersMeansNoLabel() {
        XCTAssertNil(label())
        XCTAssertNil(label(tier: "default"))
        XCTAssertNil(label(tier: "default_claude_ai"))
    }

    func testParseClaudeReadsUltraPayload() {
        let payload = #"{"claudeAiOauth":{"accessToken":"t","subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}}"#
        XCTAssertEqual(Credentials.parseClaude(Data(payload.utf8))?.planLabel, "Ultra")
    }

    // MARK: - 저장된 옛 라벨

    func testLegacyLabelsAreNormalized() {
        XCTAssertEqual(ClaudePlan.normalizedLabel("Max 5x"), "Max")
        XCTAssertEqual(ClaudePlan.normalizedLabel("Max 20x"), "Ultra")
        XCTAssertEqual(ClaudePlan.normalizedLabel("max 20x"), "Ultra")
        XCTAssertEqual(ClaudePlan.normalizedLabel(" Max 5x \n"), "Max")
        XCTAssertEqual(ClaudePlan.normalizedLabel("Max"), "Max")
        XCTAssertEqual(ClaudePlan.normalizedLabel("Ultra"), "Ultra")
        XCTAssertEqual(ClaudePlan.normalizedLabel("Pro"), "Pro")
    }

    func testCustomOrEmptyLabels() {
        // 표에 없는 라벨은 사용자가 적은 것일 수 있다. 손대지 않는다.
        XCTAssertEqual(ClaudePlan.normalizedLabel("회사 계정"), "회사 계정")
        XCTAssertNil(ClaudePlan.normalizedLabel(""))
        XCTAssertNil(ClaudePlan.normalizedLabel("   "))
        XCTAssertNil(ClaudePlan.normalizedLabel(nil))
    }

    func testConfigNormalizesStoredLegacyLabel() throws {
        func decode(_ json: String) throws -> AppConfig {
            try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode(#"{"claudePlanLabel":"Max 5x"}"#).claudePlanLabel, "Max")
        XCTAssertEqual(try decode(#"{"claudePlanLabel":"Max 20x"}"#).claudePlanLabel, "Ultra")
        XCTAssertNil(try decode(#"{}"#).claudePlanLabel, "키가 없으면 고정 문자열을 지어내지 않는다")
        XCTAssertNil(try decode(#"{"claudePlanLabel":null}"#).claudePlanLabel)
    }

    func testConfigDefaultHasNoHardcodedPlan() throws {
        XCTAssertNil(AppConfig().claudePlanLabel)
        XCTAssertEqual(AppConfig(claudePlanLabel: "Max 20x").claudePlanLabel, "Ultra")

        // 기본값을 저장해도 옛 이름이 파일에 다시 생기지 않는다.
        let encoded = try JSONEncoder().encode(AppConfig())
        let text = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(text.contains("Max 5x"))
        XCTAssertNil(try JSONDecoder().decode(AppConfig.self, from: encoded).claudePlanLabel)
    }

    // MARK: - 플랜 배지의 우선순위

    private func emptyLogDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudePlan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func snapshotPlanLabel(config: AppConfig, credentials: String?) throws -> String? {
        let provider = ClaudeCodeProvider(
            root: try emptyLogDirectory(),
            config: config,
            liveFetcher: FixedFetcher(windows: [], planLabel: nil),
            credentialsPlanLabel: { credentials }
        )
        provider.resetCache()
        return try provider.snapshot(now: Date()).planLabel
    }

    func testStoredLegacyLabelDoesNotLeakIntoSnapshot() throws {
        var config = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"claudePlanLabel":"Max 5x"}"#.utf8))
        config.useLiveAPI = false
        XCTAssertEqual(try snapshotPlanLabel(config: config, credentials: nil), "Max")
    }

    func testCredentialsBeatStoredFallback() throws {
        // 요금제를 Ultra로 바꾼 뒤: 설정 파일에는 옛 Max가 남아 있지만 자격증명은 이미 Ultra다.
        let config = AppConfig(claudePlanLabel: "Max 5x", useLiveAPI: false)
        XCTAssertEqual(try snapshotPlanLabel(config: config, credentials: "Ultra"), "Ultra")
    }

    func testNoPlanKnownMeansNoBadge() throws {
        XCTAssertNil(try snapshotPlanLabel(config: AppConfig(useLiveAPI: false), credentials: nil))
    }

    // MARK: - 5시간 한도가 없는 응답 (Ultra 인증 계정)

    func testSummaryWithNullFiveHourKeepsWeekly() {
        let response: [String: Any] = [
            "five_hour": NSNull(),
            "seven_day": ["utilization": 37.0, "resets_at": "2026-12-01T00:00:00.000000+00:00"],
        ]
        let windows = ClaudeLiveClient.windows(fromResponse: response)
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows.first?.label, "이번 주 (전체 모델)")
        XCTAssertEqual(windows.first?.percent, 37)
    }

    func testSummaryWithoutFiveHourKeyKeepsWeekly() {
        let response: [String: Any] = ["seven_day": ["utilization": 12.0]]
        XCTAssertEqual(ClaudeLiveClient.windows(fromResponse: response).map(\.label), ["이번 주 (전체 모델)"])
    }

    func testLimitsWithoutSessionStartAtWeekly() {
        let response: [String: Any] = [
            "limits": [
                ["kind": "weekly_all", "percent": 64.0, "resets_at": "2026-12-01T00:00:00Z"],
                [
                    "kind": "weekly_scoped",
                    "percent": 20.0,
                    "scope": ["model": ["display_name": "Opus"]],
                ],
            ],
            "five_hour": NSNull(),
        ]
        let windows = ClaudeLiveClient.windows(fromResponse: response)
        XCTAssertEqual(windows.map(\.label), ["이번 주 (전체 모델)", "이번 주 (Opus)"])
        XCTAssertEqual(windows.first?.percent, 64)
    }

    func testLimitsWithNullSessionPercentSkipSession() {
        let response: [String: Any] = [
            "limits": [
                ["kind": "session", "percent": NSNull(), "resets_at": NSNull()],
                ["kind": "weekly_all", "percent": 64.0],
            ],
        ]
        XCTAssertEqual(ClaudeLiveClient.windows(fromResponse: response).map(\.label), ["이번 주 (전체 모델)"])
    }

    func testResponseWithoutAnyWindowIsEmpty() {
        XCTAssertTrue(ClaudeLiveClient.windows(fromResponse: ["five_hour": NSNull()]).isEmpty)
        XCTAssertTrue(ClaudeLiveClient.windows(fromResponse: ["limits": []]).isEmpty)
    }

    /// 실시간 창이 주간 하나뿐이면 그게 메뉴바 대표값이다. 5시간 추정으로 메우지 않는다.
    func testWeeklyBecomesMenuBarValueWithoutFiveHour() throws {
        let provider = ClaudeCodeProvider(
            root: try emptyLogDirectory(),
            config: AppConfig(),
            liveFetcher: FixedFetcher(
                windows: [LiveLimitWindow(label: "이번 주 (전체 모델)", percent: 64, resetsAt: nil)],
                planLabel: "Ultra"
            ),
            credentialsPlanLabel: { nil }
        )
        provider.resetCache()
        let now = Date()
        provider.primeLiveUsage(now: now)
        let snapshot = try provider.snapshot(now: now)

        XCTAssertEqual(snapshot.status, .ok)
        XCTAssertEqual(snapshot.gauges.count, 1)
        XCTAssertEqual(snapshot.primaryGauge?.windowLabel, "이번 주 (전체 모델)")
        XCTAssertEqual(snapshot.primaryGauge?.percent, 64)
        XCTAssertEqual(snapshot.primaryGauge?.isEstimate, false)
        XCTAssertEqual(snapshot.planLabel, "Ultra")
    }

    // MARK: - ~/.claude.json 계정 프로필

    private func accountJSON(tier: String?) -> Data {
        let tierValue = tier.map { "\"\($0)\"" } ?? "null"
        return Data("""
        {"numStartups": 3, "oauthAccount": {"organizationType": "claude_max",
         "organizationRateLimitTier": \(tierValue), "userRateLimitTier": null}}
        """.utf8)
    }

    func testAccountProfileTierMapsToCurrentName() {
        XCTAssertEqual(Credentials.parseClaudeAccount(accountJSON(tier: "default_claude_max_20x")), .read(planLabel: "Ultra"))
        XCTAssertEqual(Credentials.parseClaudeAccount(accountJSON(tier: "default_claude_max_5x")), .read(planLabel: "Max"))
    }

    func testAccountProfileWithoutTierIsReadButEmpty() {
        // organizationType만으로는 Max와 Ultra를 가를 수 없으므로 이름을 지어내지 않는다.
        XCTAssertEqual(Credentials.parseClaudeAccount(accountJSON(tier: nil)), .read(planLabel: nil))
        XCTAssertEqual(Credentials.parseClaudeAccount(Data(#"{"numStartups": 3}"#.utf8)), .read(planLabel: nil))
    }

    func testHalfWrittenAccountFileIsUnreadable() {
        XCTAssertEqual(Credentials.parseClaudeAccount(Data(#"{"oauthAccount": {"organiza"#.utf8)), .unreadable)
    }

    func testAccountFileFollowsRewritesAndSurvivesHalfWrites() throws {
        let file = try emptyLogDirectory().appendingPathComponent(".claude.json")
        func write(_ data: Data, at seconds: TimeInterval) throws {
            try data.write(to: file)
            // 같은 초 안에 다시 써도 수정 시각이 바뀌었다고 보이게 직접 박는다.
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: file.path
            )
        }

        XCTAssertNil(Credentials.claudeAccountPlanLabel(at: file))  // 아직 파일이 없다

        try write(accountJSON(tier: "default_claude_max_5x"), at: 1_000)
        XCTAssertEqual(Credentials.claudeAccountPlanLabel(at: file), "Max")

        // 요금제를 바꿔 Claude Code가 프로필을 새로 받았다.
        try write(accountJSON(tier: "default_claude_max_20x"), at: 2_000)
        XCTAssertEqual(Credentials.claudeAccountPlanLabel(at: file), "Ultra")

        // 쓰는 도중에 읽혔다: 마지막 이름을 지킨다.
        try write(Data(#"{"oauthAccount": {"organiza"#.utf8), at: 3_000)
        XCTAssertEqual(Credentials.claudeAccountPlanLabel(at: file), "Ultra")
    }
}
