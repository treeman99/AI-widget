import XCTest
@testable import UsageCore

/// 정해 둔 순서대로 결과를 내는 스텁. 마지막 항목은 계속 반복한다. 네트워크·키체인을 타지 않는다.
private final class ScriptedFetcher: LiveUsageFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [Result<LiveUsageResult, LiveUsageError>]
    private var calls = 0

    init(_ script: [Result<LiveUsageResult, LiveUsageError>]) {
        precondition(!script.isEmpty)
        self.script = script
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func fetch(now: Date) throws -> LiveUsageResult {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        let next = script.count > 1 ? script.removeFirst() : script[0]
        switch next {
        case .success(let result):
            // 호출 시각을 반영해 신선도 판단을 검증할 수 있게 한다.
            return LiveUsageResult(
                windows: result.windows,
                planLabel: result.planLabel,
                details: result.details,
                fetchedAt: now
            )
        case .failure(let error):
            throw error
        }
    }
}

final class GeminiTests: XCTestCase {

    /// 초 단위까지만 있는 UTC 시각. 검증 대상인 `ISO8601.parse`에 기대지 않으려고 포매터를 쓴다.
    private static func utc(_ text: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)!
    }

    /// fixture를 받은 시각 무렵. 모든 리셋 시각보다 앞이다.
    private let base = GeminiTests.utc("2026-10-09T08:52:00Z")

    // MARK: - 자격증명 파싱

    /// agy가 저장하는 JSON과 같은 모양. refresh_token과 id_token도 함께 들어 있다.
    private static let tokenJSON = """
    {"token":{"access_token":"ya29.test-access","token_type":"Bearer","refresh_token":"1//test-refresh",\
    "expiry":"2026-10-09T18:40:00.185665+09:00"},"auth_method":"consumer","id_token":"eyJ.test"}
    """

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// 2026-10-09T09:40:00.185665Z
    private static let expectedExpiry = utc("2026-10-09T09:40:00Z").addingTimeInterval(0.185665)

    private func assertParsed(_ credentials: Credentials.Gemini?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(credentials?.accessToken, "ya29.test-access", file: file, line: line)
        guard let expiresAt = credentials?.expiresAt else {
            return XCTFail("만료 시각을 읽지 못했다", file: file, line: line)
        }
        XCTAssertEqual(
            expiresAt.timeIntervalSince1970,
            Self.expectedExpiry.timeIntervalSince1970,
            accuracy: 0.000_001,
            file: file,
            line: line
        )
    }

    /// 현행 go-keyring의 저장 형태. `security … -w`는 끝에 개행 하나를 붙인다.
    func testParseGeminiReadsBase64Payload() {
        let value = "go-keyring-base64:" + Data(Self.tokenJSON.utf8).base64EncodedString() + "\n"
        assertParsed(Credentials.parseGemini(Data(value.utf8)))
    }

    /// 구버전 go-keyring은 hex로 감쌌다.
    func testParseGeminiReadsLegacyHexPayload() {
        let value = "go-keyring-encoded:" + Self.hex(Data(Self.tokenJSON.utf8)) + "\n"
        assertParsed(Credentials.parseGemini(Data(value.utf8)))
    }

    func testParseGeminiReadsUnprefixedJSON() {
        assertParsed(Credentials.parseGemini(Data((Self.tokenJSON + "\n").utf8)))
    }

    /// 값에 비인쇄 바이트가 섞이면 `security`가 값 전체를 소문자 hex로 낸다.
    /// 접두사 없는 원문(한글 포함)과 감싼 값 양쪽에서 같은 결과가 나와야 한다.
    func testParseGeminiDecodesSecurityHexOutput() {
        let korean = Self.tokenJSON.replacingOccurrences(of: "\"consumer\"", with: "\"개인\"")
        let plainHex = Self.hex(Data(korean.utf8)) + "\n"
        assertParsed(Credentials.parseGemini(Data(plainHex.utf8)))

        let wrapped = "go-keyring-base64:" + Data(Self.tokenJSON.utf8).base64EncodedString()
        let wrappedHex = Self.hex(Data(wrapped.utf8)) + "\n"
        assertParsed(Credentials.parseGemini(Data(wrappedHex.utf8)))
    }

    /// go-keyring의 Get처럼 앞뒤 공백을 걷어낸다.
    func testParseGeminiTrimsSurroundingWhitespace() {
        let value = "  go-keyring-base64:" + Data(Self.tokenJSON.utf8).base64EncodedString() + "\r\n\n"
        assertParsed(Credentials.parseGemini(Data(value.utf8)))
    }

    /// 항목은 있는데 값이 비었거나 모양이 다르면 exit 0이라 성공처럼 보인다. 여기서 걸러야 한다.
    func testParseGeminiRejectsEmptyGarbageAndMissingToken() {
        let rejected = [
            "",
            "\n",
            "garbage",
            "deadbeef\n",                       // hex로도 읽히는 평문
            "go-keyring-base64:@@not-base64@@",
            "go-keyring-encoded:zz",
            "{}",
            #"{"access_token":"top-level-is-not-the-shape"}"#,
            #"{"token":{}}"#,
            #"{"token":{"access_token":""}}"#,
            #"{"token":{"refresh_token":"1//only-refresh"}}"#,
        ]
        for text in rejected {
            XCTAssertNil(Credentials.parseGemini(Data(text.utf8)), text)
        }
    }

    /// Go의 zero time은 oauth2에서 "만료 없음"이다. 이미 만료된 것으로 읽으면 안 된다.
    func testParseGeminiTreatsGoZeroTimeAsUnknownExpiry() throws {
        let json = #"{"token":{"access_token":"t","expiry":"0001-01-01T00:00:00Z"}}"#
        let credentials = try XCTUnwrap(Credentials.parseGemini(Data(json.utf8)))
        XCTAssertNil(credentials.expiresAt)
        XCTAssertFalse(credentials.isExpired(at: base))
    }

    func testGeminiExpiryCheck() {
        let credentials = Credentials.Gemini(accessToken: "t", expiresAt: base)
        XCTAssertFalse(credentials.isExpired(at: base.addingTimeInterval(-1)))
        XCTAssertTrue(credentials.isExpired(at: base))
        XCTAssertTrue(credentials.isExpired(at: base.addingTimeInterval(3600)))
    }

    // MARK: - 토큰 파일 (agy 1.5~)

    /// agy 1.5가 `~/.gemini/antigravity-cli/antigravity-oauth-token`에 쓰는 평문 JSON과 같은 모양.
    private static func tokenFileJSON(accessToken: String = "ya29.file-access", expiry: String) -> String {
        """
        {"token":{"access_token":"\(accessToken)","token_type":"Bearer","refresh_token":"1//file-refresh",\
        "expiry":"\(expiry)","expires_in":3599},"auth_method":"consumer","id_token_email":"someone@example.com"}
        """
    }

    func testParseGeminiTokenFileReadsAgy15Format() throws {
        let json = Self.tokenFileJSON(expiry: "2026-10-09T18:40:00.185665+09:00")
        let credentials = try XCTUnwrap(Credentials.parseGeminiTokenFile(Data(json.utf8)))
        XCTAssertEqual(credentials.accessToken, "ya29.file-access")
        let expiresAt = try XCTUnwrap(credentials.expiresAt)
        XCTAssertEqual(expiresAt.timeIntervalSince1970, Self.expectedExpiry.timeIntervalSince1970, accuracy: 0.000_001)
    }

    /// Go는 소수가 0이면 소수점째로 빼고, UTC면 `Z`를 쓴다. 어느 꼴이든 같은 순간이어야 한다.
    func testParseGeminiTokenFileReadsExpiryVariants() throws {
        let whole = Self.utc("2026-10-09T09:40:00Z")
        let cases: [(String, Date)] = [
            ("2026-10-09T18:40:00+09:00", whole),                                  // 소수 없음 + 오프셋
            ("2026-10-09T09:40:00Z", whole),                                       // 소수 없음 + Z
            ("2026-10-09T09:40:00.185665Z", Self.expectedExpiry),                  // 소수 + Z
            ("2026-10-09T04:10:00.185665-05:30", Self.expectedExpiry),             // 소수 + 음수 오프셋
        ]
        for (text, expected) in cases {
            let data = Data(Self.tokenFileJSON(expiry: text).utf8)
            let expiresAt = try XCTUnwrap(Credentials.parseGeminiTokenFile(data)?.expiresAt, text)
            XCTAssertEqual(expiresAt.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.000_001, text)
        }
    }

    func testParseGeminiTokenFileRejectsBrokenJSONAndMissingFields() {
        let rejected = [
            "",
            "{",
            "garbage",
            "[]",
            "{}",
            #"{"access_token":"top-level-is-not-the-shape"}"#,
            #"{"token":"not-an-object"}"#,
            #"{"token":{}}"#,
            #"{"token":{"access_token":""}}"#,
            #"{"token":{"access_token":42}}"#,
            #"{"token":{"refresh_token":"1//only-refresh","expiry":"2026-10-09T09:40:00Z"}}"#,
            // 키체인 값의 포장은 파일 형식이 아니다.
            "go-keyring-base64:" + Data(Self.tokenJSON.utf8).base64EncodedString(),
        ]
        for text in rejected {
            XCTAssertNil(Credentials.parseGeminiTokenFile(Data(text.utf8)), text)
        }
    }

    /// 만료 시각이 없거나 읽을 수 없으면 토큰은 살리고 만료만 모르는 것으로 둔다(키체인 형식과 같은 규칙).
    func testParseGeminiTokenFileWithoutUsableExpiryKeepsToken() throws {
        for json in [
            #"{"token":{"access_token":"t"}}"#,
            #"{"token":{"access_token":"t","expiry":"not a date"}}"#,
            #"{"token":{"access_token":"t","expiry":"0001-01-01T00:00:00Z"}}"#,
        ] {
            let credentials = try XCTUnwrap(Credentials.parseGeminiTokenFile(Data(json.utf8)), json)
            XCTAssertEqual(credentials.accessToken, "t")
            XCTAssertNil(credentials.expiresAt, json)
        }
    }

    // MARK: - 토큰 파일 → 키체인 순서

    /// 테스트마다 쓰고 지우는 임시 디렉터리. 실제 `~/.gemini`는 건드리지 않는다.
    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GeminiTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// 키체인을 실제로 읽지 않는 대역. 불렸는지와 받은 안내 문구를 기록한다.
    private final class KeychainStub {
        private(set) var missingMessages: [String] = []
        private let result: Result<Credentials.Gemini, LiveUsageError>

        init(_ result: Result<Credentials.Gemini, LiveUsageError>) {
            self.result = result
        }

        /// 실제 키체인처럼 항목이 없으면 받은 문구로 실패한다.
        static func itemNotFound() -> KeychainStub {
            KeychainStub(.failure(.credentialsUnavailable("<항목 없음>")))
        }

        func read(missingMessage: String) throws -> Credentials.Gemini {
            missingMessages.append(missingMessage)
            switch result {
            case .success(let credentials): return credentials
            case .failure(.credentialsUnavailable("<항목 없음>")): throw LiveUsageError.credentialsUnavailable(missingMessage)
            case .failure(let error): throw error
            }
        }
    }

    private func readGemini(tokenFile: URL, keychain: KeychainStub, now: Date? = nil) throws -> Credentials.Gemini {
        try Credentials.gemini(now: now ?? base, tokenFile: tokenFile, keychain: keychain.read(missingMessage:))
    }

    func testGeminiReadsTokenFileWithoutTouchingKeychain() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("antigravity-oauth-token")
        try Data(Self.tokenFileJSON(expiry: "2026-10-09T18:40:00.185665+09:00").utf8).write(to: file)
        let keychain = KeychainStub(.success(Credentials.Gemini(accessToken: "from-keychain", expiresAt: nil)))

        let credentials = try readGemini(tokenFile: file, keychain: keychain)

        XCTAssertEqual(credentials.accessToken, "ya29.file-access")
        XCTAssertTrue(keychain.missingMessages.isEmpty, "파일을 읽었으면 키체인을 두드리면 안 된다")
    }

    /// agy가 파일을 다시 쓰면 다음 조회가 곧바로 새 토큰을 집는다. 파일 쪽은 캐시하지 않는다.
    func testGeminiPicksUpRewrittenTokenFile() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("antigravity-oauth-token")
        let keychain = KeychainStub.itemNotFound()

        try Data(Self.tokenFileJSON(accessToken: "first", expiry: "2026-10-09T18:40:00+09:00").utf8).write(to: file)
        XCTAssertEqual(try readGemini(tokenFile: file, keychain: keychain).accessToken, "first")

        try Data(Self.tokenFileJSON(accessToken: "second", expiry: "2026-10-09T19:40:00+09:00").utf8).write(to: file)
        XCTAssertEqual(try readGemini(tokenFile: file, keychain: keychain).accessToken, "second")
        XCTAssertTrue(keychain.missingMessages.isEmpty)
    }

    /// 만료된 토큰은 "로그인 정보 없음"이 아니다. 그대로 돌려줘야 조회기가 `.tokenExpired`
    /// ("agy를 한 번 실행하면 다시 붙습니다")로 구분해 알린다.
    func testGeminiReturnsExpiredFileTokenInsteadOfFallingBack() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("antigravity-oauth-token")
        try Data(Self.tokenFileJSON(expiry: "2026-10-09T08:00:00Z").utf8).write(to: file)
        let keychain = KeychainStub(.success(Credentials.Gemini(accessToken: "from-keychain", expiresAt: nil)))

        let credentials = try readGemini(tokenFile: file, keychain: keychain, now: base)

        XCTAssertEqual(credentials.accessToken, "ya29.file-access")
        XCTAssertTrue(credentials.isExpired(at: base))
        XCTAssertTrue(keychain.missingMessages.isEmpty)
    }

    /// 옛 agy 사용자: 파일이 없으면 키체인으로 물러난다.
    func testGeminiFallsBackToKeychainWhenTokenFileIsMissing() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("antigravity-oauth-token")
        let keychain = KeychainStub(.success(Credentials.Gemini(accessToken: "from-keychain", expiresAt: nil)))

        XCTAssertEqual(try readGemini(tokenFile: file, keychain: keychain).accessToken, "from-keychain")
        XCTAssertEqual(keychain.missingMessages, [Credentials.geminiNotFoundMessage])
    }

    /// 파일도 키체인 항목도 없을 때만 "찾지 못했습니다"이고, 안내는 실제 할 일(agy 실행)을 가리킨다.
    func testGeminiReportsNotFoundOnlyWhenFileAndKeychainAreBothMissing() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("no-such-dir/antigravity-oauth-token")

        XCTAssertThrowsError(try readGemini(tokenFile: file, keychain: .itemNotFound())) { error in
            XCTAssertEqual(error as? LiveUsageError, .credentialsUnavailable(Credentials.geminiNotFoundMessage))
        }
        XCTAssertTrue(Credentials.geminiNotFoundMessage.contains("로그인 정보를 찾지 못했습니다"))
        XCTAssertTrue(Credentials.geminiNotFoundMessage.contains("agy를 실행해 로그인"))
    }

    /// 파일이 깨졌으면 키체인을 한 번 보고, 거기도 없으면 "찾지 못했습니다"가 아니라 파일 문제를 알린다.
    func testGeminiReportsBrokenTokenFileRatherThanNotFound() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("antigravity-oauth-token")
        try Data(#"{"token":{"refresh_token":"1//only-refresh"}}"#.utf8).write(to: file)

        for keychain in [KeychainStub.itemNotFound(), KeychainStub(.failure(.credentialsUnavailable("키체인 접근이 거부됐습니다")))] {
            XCTAssertThrowsError(try readGemini(tokenFile: file, keychain: keychain)) { error in
                guard case .credentialsUnavailable(let message)? = error as? LiveUsageError else {
                    return XCTFail("자격증명 오류여야 한다: \(error)")
                }
                XCTAssertTrue(message.contains("토큰 파일"), message)
                XCTAssertFalse(message.contains("로그인 정보를 찾지 못했습니다"), message)
            }
            XCTAssertEqual(keychain.missingMessages.count, 1, "키체인으로 한 번은 물러나야 한다")
        }

        // 키체인에 옛 토큰이 남아 있으면 그걸 쓴다.
        let legacy = KeychainStub(.success(Credentials.Gemini(accessToken: "from-keychain", expiresAt: nil)))
        XCTAssertEqual(try readGemini(tokenFile: file, keychain: legacy).accessToken, "from-keychain")
    }

    /// 경로에 파일이 아닌 게 있으면(읽기 실패) 없는 것과 구분한다.
    func testUnreadableTokenFileIsNotTreatedAsMissing() throws {
        let directory = try makeTemporaryDirectory()
        guard case .unusable(let message) = Credentials.readGeminiTokenFile(at: directory) else {
            return XCTFail("디렉터리는 읽기 실패여야 한다")
        }
        XCTAssertTrue(message.contains("토큰 파일을 읽지 못했습니다"), message)
        XCTAssertEqual(Credentials.readGeminiTokenFile(at: directory.appendingPathComponent("absent")), .missing)
    }

    // MARK: - 타임스탬프 (오프셋)

    func testISO8601ParsesOffsetWithMicroseconds() throws {
        let parsed = try XCTUnwrap(ISO8601.parse("2026-10-09T18:40:00.185665+09:00"))
        XCTAssertEqual(parsed.timeIntervalSince1970, Self.expectedExpiry.timeIntervalSince1970, accuracy: 0.000_001)
    }

    func testISO8601ParsesNegativeAndZeroOffsets() throws {
        let expected = Self.utc("2026-10-09T09:40:00Z")
        XCTAssertEqual(ISO8601.parse("2026-10-09T04:10:00-05:30"), expected)
        XCTAssertEqual(ISO8601.parse("2026-10-09T09:40:00+00:00"), expected)
        let claude = try XCTUnwrap(ISO8601.parse("2026-07-31T08:20:00.549133+00:00"))
        XCTAssertEqual(
            claude.timeIntervalSince1970,
            Self.utc("2026-07-31T08:20:00Z").timeIntervalSince1970 + 0.549133,
            accuracy: 0.000_001
        )
    }

    // MARK: - 한도 요약 응답

    /// `retrieveUserQuotaSummary` 실제 응답 사본.
    private static let fixture = """
    {
      "groups": [
        {
          "buckets": [
            {"bucketId": "gemini-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly",
             "resetTime": "2026-10-16T08:41:03Z",
             "description": "You have used some of your weekly limit, it will fully refresh in 6 days, 23 hours.",
             "remainingFraction": 0.991495},
            {"bucketId": "gemini-5h", "displayName": "Five Hour Limit Remaining", "window": "5h",
             "resetTime": "2026-10-09T13:41:03Z",
             "description": "You have used some of your 5-hour limit, it will fully refresh in 4 hours, 49 minutes.",
             "remainingFraction": 0.9899}
          ],
          "displayName": "Gemini Models",
          "description": "Models within this group: Gemini Flash, Gemini Pro"
        },
        {
          "buckets": [
            {"bucketId": "3p-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly",
             "resetTime": "2026-10-16T08:51:10Z", "remainingFraction": 1},
            {"bucketId": "3p-5h", "displayName": "Five Hour Limit Remaining", "window": "5h",
             "resetTime": "2026-10-09T13:51:10Z", "remainingFraction": 1}
          ],
          "displayName": "Claude and GPT models",
          "description": "Models within this group: Claude Opus, Claude Sonnet, GPT-OSS"
        }
      ],
      "description": "Within each group, models share a weekly limit and a 5-hour limit. Quota is consumed proportionally to the cost of the tokens."
    }
    """

    private static func object(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private static func summary(
        buckets: [[String: Any]],
        group: String = "Gemini Models",
        description: String? = nil
    ) -> [String: Any] {
        var entry: [String: Any] = ["displayName": group, "buckets": buckets]
        entry["description"] = description
        return ["groups": [entry]]
    }

    func testWindowsFromFixture() throws {
        let windows = GeminiLiveClient.windows(fromSummary: try Self.object(Self.fixture))

        // 첫 창이 메뉴바 대표값이다. 응답은 주간을 먼저 주지만 Gemini 5시간이 맨 앞이어야 한다.
        // Claude·GPT 그룹은 타사 모델 풀이라 응답에 있어도 버린다.
        XCTAssertEqual(windows.map(\.label), ["5시간 (Gemini)", "주간 (Gemini)"])
        XCTAssertEqual(windows[0].percent, 1.01, accuracy: 0.000_001)
        XCTAssertEqual(windows[1].percent, 0.8505, accuracy: 0.000_001)

        XCTAssertEqual(windows[0].resetsAt, Self.utc("2026-10-09T13:41:03Z"))
        XCTAssertEqual(windows[1].resetsAt, Self.utc("2026-10-16T08:41:03Z"))
    }

    /// agy 1.3.6과 같은 클라이언트 버전을 보냈을 때의 실제 응답 사본(2026-10-16, Argon을 한 번 쓴 직후).
    private static let argonFixture = """
    {
      "groups": [
        {
          "buckets": [
            {"bucketId": "gemini-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly",
             "resetTime": "2026-10-23T00:15:03Z", "remainingFraction": 1},
            {"bucketId": "gemini-5h", "displayName": "Five Hour Limit Remaining", "window": "5h",
             "resetTime": "2026-10-16T05:15:03Z", "remainingFraction": 1}
          ],
          "displayName": "Gemini Models",
          "description": "Models within this group: Gemini Flash, Gemini Pro"
        },
        {
          "buckets": [
            {"bucketId": "3p-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly",
             "resetTime": "2026-10-23T00:15:03Z", "remainingFraction": 1},
            {"bucketId": "3p-5h", "displayName": "Five Hour Limit Remaining", "window": "5h",
             "resetTime": "2026-10-16T05:15:03Z", "remainingFraction": 1}
          ],
          "displayName": "Claude and GPT models",
          "description": "Models within this group: Claude Opus, Claude Sonnet, GPT-OSS"
        },
        {
          "buckets": [
            {"bucketId": "gemini-argon-wtu-weekly", "displayName": "Gemini 4 Argon Weekly Limit", "window": "weekly",
             "resetTime": "2026-10-23T00:11:47Z",
             "description": "You have used some of your weekly limit, it will fully refresh in 6 days, 23 hours.",
             "remainingFraction": 0.9967957}
          ],
          "displayName": "Gemini 4 Argon",
          "description": "For paid Pro plans, Argon quota is separate. Higher Argon quota (included as part of the larger Gemini quota bucket) is available on Ultra plans."
        }
      ]
    }
    """

    /// Argon은 Pro 플랜에서 Gemini 풀과 별개 한도다. 따로 한 줄을 갖고, Gemini 주간과 이름이 겹치면 안 된다.
    /// 메뉴바 대표값은 그대로 Gemini 5시간이다.
    func testArgonIsItsOwnWindow() throws {
        let windows = GeminiLiveClient.windows(fromSummary: try Self.object(Self.argonFixture))

        // Argon은 구글 모델이라 남고, 사이에 있던 Claude·GPT 그룹만 빠진다.
        XCTAssertEqual(windows.map(\.label), ["5시간 (Gemini)", "주간 (Gemini)", "주간 (Argon)"])
        XCTAssertEqual(Set(windows.map(\.label)).count, windows.count)

        let argon = try XCTUnwrap(windows.last)
        XCTAssertEqual(argon.percent, 0.32043, accuracy: 0.000_01)
        XCTAssertEqual(argon.resetsAt, Self.utc("2026-10-23T00:11:47Z"))
        XCTAssertEqual(windows[0].percent, 0)
        // 안 쓴 버킷의 resetTime은 조회할 때마다 미끄러지는 값이라 버린다.
        XCTAssertNil(windows[0].resetsAt)
        XCTAssertNil(windows[1].resetsAt)
    }

    // MARK: - 구글 모델 그룹만

    private static func group(
        _ displayName: String?,
        description: String? = nil,
        bucketIDs: [String] = ["x-5h"]
    ) -> [String: Any] {
        var group: [String: Any] = [
            "buckets": bucketIDs.map { ["bucketId": $0, "window": "5h", "remainingFraction": 0.5] as [String: Any] },
        ]
        group["displayName"] = displayName
        group["description"] = description
        return group
    }

    /// 이름이 조금 바뀌어도 모델 목록·이름·버킷 ID 중 어디서든 표식을 찾아 판정한다.
    func testGoogleModelGroupDetection() {
        let kept: [(String, [String: Any])] = [
            ("현행 Gemini", Self.group("Gemini Models", description: "Models within this group: Gemini Flash, Gemini Pro")),
            ("현행 Argon", Self.group(
                "Gemini 4 Argon",
                description: "For paid Pro plans, Argon quota is separate.",
                bucketIDs: ["gemini-argon-wtu-weekly"]
            )),
            ("이름이 바뀐 Gemini", Self.group("Gemini models v2")),
            ("모델 목록만 구글", Self.group("Frontier", description: "Models within this group: Gemini 5 Ultra")),
            ("목록 문구가 바뀌어도 이름 표식", Self.group("Fast lane", description: "Includes: Gemma 4")),
            ("이름 없이 버킷 ID만", Self.group(nil, bucketIDs: ["gemini-5h"])),
            ("Argon만 남은 이름", Self.group("Argon")),
            ("숫자가 붙은 표식", Self.group("Gemini2 family")),
        ]
        for (name, group) in kept {
            XCTAssertTrue(GeminiLiveClient.isGoogleModelGroup(group), name)
        }

        let dropped: [(String, [String: Any])] = [
            ("현행 Claude·GPT", Self.group(
                "Claude and GPT models",
                description: "Models within this group: Claude Opus, Claude Sonnet, GPT-OSS",
                bucketIDs: ["3p-weekly", "3p-5h"]
            )),
            ("이름이 바뀐 타사 풀", Self.group("Partner models", description: "Models within this group: Claude Opus 5, GPT5")),
            ("이름 없이 3p 버킷", Self.group(nil, bucketIDs: ["3p-5h"])),
            ("타사 회사 이름", Self.group("Anthropic & OpenAI")),
            ("섞인 풀", Self.group("Mixed", description: "Models within this group: Gemini Pro, Claude Sonnet")),
            ("근거가 전혀 없음", Self.group("Experimental")),
            ("빈 그룹", Self.group(nil, bucketIDs: ["x-5h"])),
        ]
        for (name, group) in dropped {
            XCTAssertFalse(GeminiLiveClient.isGoogleModelGroup(group), name)
        }
    }

    /// 모델 목록이 있으면 그게 우선이다. 목록이 구글 모델뿐이면 버킷 ID에 섞인 낯선 단어 때문에 버리지 않는다.
    func testModelListOutranksOtherHints() {
        let group = Self.group("Gemini Models", description: "Models within this group: Gemini Flash", bucketIDs: ["3p-legacy-5h"])
        XCTAssertTrue(GeminiLiveClient.isGoogleModelGroup(group))
        XCTAssertEqual(GeminiLiveClient.modelList(inDescription: "Models within this group: A, B ,C"), ["A", "B", "C"])
        XCTAssertNil(GeminiLiveClient.modelList(inDescription: "For paid Pro plans, Argon quota is separate."))
    }

    /// 단어 단위로 비교한다. 표식 뒤에 글자가 이어지면 다른 단어다.
    func testVendorMatchesWholeWordsOrTrailingDigits() {
        XCTAssertEqual(GeminiLiveClient.vendor(of: ["GPT5"]), .thirdParty)
        XCTAssertEqual(GeminiLiveClient.vendor(of: ["주간 (Claude·GPT)"]), .thirdParty)
        XCTAssertEqual(GeminiLiveClient.vendor(of: ["grokking the limits"]), .unknown)
        XCTAssertEqual(GeminiLiveClient.vendor(of: ["Geminis"]), .unknown)
        XCTAssertEqual(GeminiLiveClient.vendor(of: ["5시간 (Gemini)"]), .google)
        XCTAssertEqual(GeminiLiveClient.vendor(of: ["5시간"]), .unknown)
    }

    /// 응답 순서가 바뀌어도 메뉴바 대표값(첫 창)은 Gemini 5시간이다. 나머지 그룹은 응답 순서를 따른다.
    func testMainGeminiGroupLeadsRegardlessOfResponseOrder() throws {
        var summary = try Self.object(Self.argonFixture)
        let groups = try XCTUnwrap(summary["groups"] as? [[String: Any]])
        summary["groups"] = Array(groups.reversed())  // Argon, Claude·GPT, Gemini

        let windows = GeminiLiveClient.windows(fromSummary: summary)
        XCTAssertEqual(windows.map(\.label), ["5시간 (Gemini)", "주간 (Gemini)", "주간 (Argon)"])
    }

    /// 그룹은 왔는데 전부 타사면 빈 응답과 다른 문구로 실패한다. 서버가 구글 그룹 이름을 바꿨다는 신호다.
    func testOnlyThirdPartyGroupsIsDistinctDecodeError() throws {
        let summary: [String: Any] = ["groups": [Self.group("Claude and GPT models", bucketIDs: ["3p-5h"])]]
        XCTAssertTrue(GeminiLiveClient.windows(fromSummary: summary).isEmpty)
        XCTAssertThrowsError(try GeminiLiveClient.nonEmptyWindows(fromSummary: summary)) { error in
            XCTAssertEqual(error as? LiveUsageError, .decode("구글 모델 한도가 응답에 없음"))
        }
    }

    func testDroppingThirdPartyWindowsFromSavedLabels() {
        let saved = ["5시간 (Gemini)", "주간 (Gemini)", "5시간 (Claude·GPT)", "주간 (Claude·GPT)", "주간 (Argon)", "5시간"]
            .map { LiveLimitWindow(label: $0, percent: 1, resetsAt: nil) }
        XCTAssertEqual(
            GeminiLiveClient.droppingThirdPartyWindows(saved).map(\.label),
            ["5시간 (Gemini)", "주간 (Gemini)", "주간 (Argon)", "5시간"]
        )
    }

    /// proto3 JSON은 0인 필드를 생략한다. 한도를 다 쓴 버킷에는 remainingFraction이 없다.
    func testMissingRemainingFractionMeansFullyUsed() throws {
        let summary = Self.summary(buckets: [
            ["bucketId": "gemini-5h", "window": "5h", "resetTime": "2026-10-09T13:41:03Z"],
        ])
        let window = try XCTUnwrap(GeminiLiveClient.windows(fromSummary: summary).first)
        XCTAssertEqual(window.percent, 100)
        XCTAssertEqual(window.resetsAt, Self.utc("2026-10-09T13:41:03Z"), "다 쓴 버킷의 리셋 시각은 진짜다")
    }

    func testRemainingFractionIsClamped() throws {
        let summary = Self.summary(buckets: [
            ["bucketId": "a", "window": "5h", "resetTime": "2026-10-09T13:41:03Z", "remainingFraction": -0.1],
            ["bucketId": "b", "window": "weekly", "resetTime": "2026-10-16T08:41:03Z", "remainingFraction": 1.2],
        ])
        let windows = GeminiLiveClient.windows(fromSummary: summary)
        XCTAssertEqual(windows.map(\.percent), [100, 0])
        XCTAssertNotNil(windows[0].resetsAt)
        XCTAssertNil(windows[1].resetsAt, "1을 넘는 값은 1로 잘리고, 안 쓴 버킷으로 취급한다")
    }

    func testEmptySummaryIsDecodeError() {
        let summaries: [[String: Any]] = [[:], ["groups": [Any]()], Self.summary(buckets: [])]
        for summary in summaries {
            XCTAssertThrowsError(try GeminiLiveClient.nonEmptyWindows(fromSummary: summary)) { error in
                guard case LiveUsageError.decode = error else {
                    return XCTFail("해석 실패여야 한다: \(error)")
                }
            }
        }
    }

    func testWindowOrderAndLabelsWithinGroup() {
        let summary = Self.summary(
            buckets: [
                ["bucketId": "w", "window": "weekly", "remainingFraction": 0.5],
                ["bucketId": "m", "displayName": "Monthly Limit", "window": "monthly", "remainingFraction": 0.5],
                ["bucketId": "d", "window": "daily", "remainingFraction": 0.5],
                ["bucketId": "h", "window": "5h", "remainingFraction": 0.5],
            ],
            group: "Open Models",
            description: "Models within this group: Gemma 4"
        )
        let labels = GeminiLiveClient.windows(fromSummary: summary).map(\.label)
        XCTAssertEqual(labels, ["5시간 (Open)", "일간 (Open)", "주간 (Open)", "Monthly Limit (Open)"])
    }

    /// 식별 필드가 없는 항목은 버킷이 아니다. remainingFraction 누락 규칙이 여기까지 번지면 안 된다.
    func testEntriesWithoutBucketIdentityAreSkipped() {
        let summary = Self.summary(buckets: [["remainingFraction": 0.5], ["description": "x"]])
        XCTAssertTrue(GeminiLiveClient.windows(fromSummary: summary).isEmpty)
    }

    func testGroupLabels() {
        XCTAssertEqual(GeminiLiveClient.groupLabel("Gemini Models"), "Gemini")
        XCTAssertEqual(GeminiLiveClient.groupLabel("Gemini 4 Argon"), "Argon")
        // 이름에 Gemini가 들어간 새 그룹도 Gemini 풀로 뭉개지 않는다.
        XCTAssertEqual(GeminiLiveClient.groupLabel("Gemini 5 Xenon"), "Gemini 5 Xenon")
        XCTAssertEqual(GeminiLiveClient.groupLabel("Open models"), "Open")
        XCTAssertEqual(GeminiLiveClient.groupLabel("Experimental"), "Experimental")
        XCTAssertNil(GeminiLiveClient.groupLabel(nil))
        XCTAssertNil(GeminiLiveClient.groupLabel(" "))
    }

    func testPlanLabelFromLoadCodeAssist() {
        XCTAssertEqual(
            GeminiLiveClient.planLabel(fromLoadCodeAssist: [
                "currentTier": ["id": "standard-tier", "name": "Gemini Code Assist"],
                "paidTier": ["id": "g1-pro-tier", "name": "Google AI Pro"],
            ]),
            "Google AI Pro"
        )
        XCTAssertEqual(
            GeminiLiveClient.planLabel(fromLoadCodeAssist: ["currentTier": ["name": "Free"]]),
            "Free"
        )
        XCTAssertNil(GeminiLiveClient.planLabel(fromLoadCodeAssist: ["paidTier": ["name": ""]]))
        XCTAssertNil(GeminiLiveClient.planLabel(fromLoadCodeAssist: [:]))
    }

    /// 한도 조회는 빈 JSON 객체를 POST한다. User-Agent는 건드리지 않는다.
    func testPostRequestShape() throws {
        let request = try HTTP.jsonPostRequest(
            GeminiLiveClient.quotaEndpoint,
            body: [:],
            headers: ["Authorization": "Bearer x"]
        )
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, Data("{}".utf8))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer x")
        XCTAssertNil(request.value(forHTTPHeaderField: "User-Agent"))
    }

    /// 서버는 User-Agent에 `antigravity`가 없으면 유효한 토큰에도 403을 준다.
    /// 그 조건을 맞추되 앱 이름은 그대로 밝힌다.
    func testGeminiHeadersIdentifyAppAndProduct() {
        let headers = GeminiLiveClient.headers(accessToken: "x")
        XCTAssertEqual(headers["Authorization"], "Bearer x")
        let userAgent = headers["User-Agent"]
        XCTAssertTrue(userAgent?.hasPrefix("AIUsageBar") == true)
        XCTAssertNotNil(userAgent?.range(of: "antigravity", options: .caseInsensitive))
    }

    /// 서버는 `antigravity/cli/<버전>`이 아는 그룹만 준다. 버전이 빠지면 Gemini·Argon 그룹이
    /// 오류 없이 사라지고, 1.3.5 미만이면 Argon이 빠진다(2026-10-16 실측).
    func testGeminiUserAgentCarriesClientVersionThatKnowsArgon() throws {
        let userAgent = try XCTUnwrap(GeminiLiveClient.headers(accessToken: "x")["User-Agent"])
        XCTAssertTrue(userAgent.contains("antigravity/cli/\(GeminiLiveClient.clientVersion)"))

        let parts = GeminiLiveClient.clientVersion.split(separator: ".").compactMap { Int($0) }
        XCTAssertEqual(parts.count, 3)
        XCTAssertFalse(parts.lexicographicallyPrecedes([1, 3, 5]))
    }

    // MARK: - 설정 마이그레이션

    private static func decodeConfig(_ json: String) throws -> AppConfig {
        try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
    }

    /// Gemini가 생기기 전의 설정 파일. 그대로 읽으면 Gemini가 영영 꺼진 채다.
    func testLegacyConfigTurnsGeminiOn() throws {
        let config = try Self.decodeConfig(#"{"enabledServices":["claude-code","codex"],"claudePlanLabel":"Max 20x"}"#)
        XCTAssertEqual(config.enabledServices, [.claudeCode, .codex, .gemini])
        XCTAssertEqual(config.knownServices, ServiceID.allCases)
        XCTAssertEqual(config.claudePlanLabel, "Ultra", "다른 필드는 살아남고, 옛 플랜 이름은 새 이름으로 읽힌다")
    }

    func testLegacyConfigKeepsDisabledServiceOff() throws {
        let config = try Self.decodeConfig(#"{"enabledServices":["claude-code"]}"#)
        XCTAssertEqual(config.enabledServices, [.claudeCode, .gemini], "사용자가 끈 Codex는 그대로 꺼져 있어야 한다")
    }

    func testGeminiStaysOffOnceUserDisabledIt() throws {
        let config = try Self.decodeConfig(
            #"{"enabledServices":["claude-code","codex"],"knownServices":["claude-code","codex","gemini"]}"#
        )
        XCTAssertEqual(config.enabledServices, [.claudeCode, .codex])
    }

    func testKnownServicesSurviveRoundTrip() throws {
        var config = AppConfig()
        XCTAssertEqual(config.knownServices, ServiceID.allCases)
        config.enabledServices = [.claudeCode, .codex]

        let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.enabledServices, [.claudeCode, .codex])
        XCTAssertEqual(decoded, config)
    }

    /// 모르는 서비스 이름 하나 때문에 설정 전체(기준선 포함)를 잃으면 안 된다.
    func testUnknownServiceNamesAreIgnored() throws {
        let config = try Self.decodeConfig("""
        {"enabledServices":["claude-code","future-service"],
         "knownServices":["claude-code","codex","gemini","future-service"],
         "baselines":{"fiveHour":123,"weekly":456,"autoCalibrate":false}}
        """)
        XCTAssertEqual(config.enabledServices, [.claudeCode])
        XCTAssertEqual(config.baselines, Baselines(fiveHour: 123, weekly: 456, autoCalibrate: false))
    }

    // MARK: - 캐시 시드

    func testSeedFillsOnlyEmptyCacheAndDoesNotDelayFirstFetch() throws {
        let fresh = LiveUsageResult(
            windows: [LiveLimitWindow(label: "5시간 (Gemini)", percent: 30, resetsAt: nil)],
            planLabel: nil,
            fetchedAt: base
        )
        let fetcher = ScriptedFetcher([.success(fresh)])
        let cache = LiveUsageCache(fetcher: fetcher, interval: 300)

        let old = LiveUsageResult(
            windows: [LiveLimitWindow(label: "5시간 (Gemini)", percent: 10, resetsAt: nil)],
            planLabel: nil,
            fetchedAt: base.addingTimeInterval(-7200)
        )
        cache.seed(old)
        XCTAssertEqual(cache.result, old)

        // 시드는 시도로 치지 않는다. 간격을 기다리지 않고 첫 조회가 돈다.
        cache.refreshBlocking(now: base)
        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertEqual(cache.result?.windows.first?.percent, 30)

        // 이미 결과가 있으면 시드는 덮어쓰지 않는다.
        cache.seed(old)
        XCTAssertEqual(cache.result?.fetchedAt, base)
    }

    // MARK: - 제공자

    private func fixtureResult() throws -> LiveUsageResult {
        LiveUsageResult(
            windows: GeminiLiveClient.windows(fromSummary: try Self.object(Self.fixture)),
            planLabel: "Google AI Pro",
            fetchedAt: base
        )
    }

    private func temporaryStateURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GeminiState-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("state-gemini.json")
    }

    func testFreshWindowIsTwiceIntervalWithFloor() {
        XCTAssertEqual(GeminiProvider.freshWindow(for: AppConfig(liveRefreshInterval: 60)), 600)
        XCTAssertEqual(GeminiProvider.freshWindow(for: AppConfig(liveRefreshInterval: 300)), 600)
        XCTAssertEqual(GeminiProvider.freshWindow(for: AppConfig(liveRefreshInterval: 900)), 1800)
    }

    func testProviderShowsFreshResultAsLive() throws {
        let provider = GeminiProvider(config: AppConfig(), liveFetcher: ScriptedFetcher([.success(try fixtureResult())]))
        provider.primeLiveUsage(now: base)
        let snapshot = try provider.snapshot(now: base.addingTimeInterval(60))

        XCTAssertEqual(snapshot.id, .gemini)
        XCTAssertEqual(snapshot.status, .ok)
        XCTAssertEqual(snapshot.planLabel, "Google AI Pro")
        XCTAssertEqual(snapshot.gauges.map(\.windowLabel), ["5시간 (Gemini)", "주간 (Gemini)"], "Claude·GPT 풀은 보이지 않는다")
        XCTAssertEqual(snapshot.primaryGauge?.windowLabel, "5시간 (Gemini)")
        XCTAssertEqual(snapshot.primaryGauge?.source, .live(fetchedAt: base))
        XCTAssertNil(snapshot.observedAt)
        XCTAssertTrue(snapshot.details.isEmpty)
        XCTAssertNil(snapshot.tokensToday, "로컬 집계가 없으므로 토큰 수를 지어내지 않는다")
    }

    /// 토큰이 죽어 조회가 실패하면, 신선도 창이 지난 값은 '마지막 관측'으로 내려가고 이유가 한 줄 붙는다.
    func testProviderDegradesToSnapshotAfterFreshWindow() throws {
        let fetcher = ScriptedFetcher([.success(try fixtureResult()), .failure(.tokenExpired)])
        let provider = GeminiProvider(config: AppConfig(liveRefreshInterval: 300), liveFetcher: fetcher)
        provider.primeLiveUsage(now: base)

        let later = base.addingTimeInterval(601)
        provider.primeLiveUsage(now: later)
        let snapshot = try provider.snapshot(now: later)

        XCTAssertEqual(fetcher.callCount, 2)
        XCTAssertEqual(snapshot.status, .ok)
        XCTAssertEqual(snapshot.primaryGauge?.source, .snapshot(observedAt: base))
        XCTAssertEqual(snapshot.primaryGauge?.source.badge, "마지막 관측")
        XCTAssertEqual(snapshot.observedAt, base)
        XCTAssertEqual(snapshot.details, [UsageDetail(label: "실시간 조회", value: "토큰 만료 · agy 실행 시 재개")])
    }

    func testProviderShowsOtherErrorsVerbatim() throws {
        let fetcher = ScriptedFetcher([.success(try fixtureResult()), .failure(.httpStatus(500))])
        let provider = GeminiProvider(config: AppConfig(), liveFetcher: fetcher)
        provider.primeLiveUsage(now: base)
        provider.primeLiveUsage(now: base.addingTimeInterval(30))
        let snapshot = try provider.snapshot(now: base.addingTimeInterval(30))

        // 아직 신선도 창 안이라 실시간으로 그리지만, 방금 실패했다는 사실은 숨기지 않는다.
        XCTAssertEqual(snapshot.primaryGauge?.source, .live(fetchedAt: base))
        XCTAssertEqual(snapshot.details, [UsageDetail(label: "실시간 조회", value: "서버 응답 500")])
    }

    func testProviderPersistsAndRestoresLastObservation() throws {
        let stateURL = try temporaryStateURL()

        let first = GeminiProvider(
            config: AppConfig(),
            stateURL: stateURL,
            liveFetcher: ScriptedFetcher([.success(try fixtureResult())])
        )
        first.primeLiveUsage(now: base)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))

        // 토큰이 죽은 채 앱이 다시 떴다.
        let later = base.addingTimeInterval(3600)
        let fetcher = ScriptedFetcher([.failure(.tokenExpired)])
        let restarted = GeminiProvider(config: AppConfig(), stateURL: stateURL, liveFetcher: fetcher)
        XCTAssertEqual(restarted.lastObservedAt, base)

        restarted.primeLiveUsage(now: later)
        let snapshot = try restarted.snapshot(now: later)

        XCTAssertEqual(fetcher.callCount, 1)
        XCTAssertEqual(snapshot.status, .ok)
        XCTAssertEqual(snapshot.planLabel, "Google AI Pro")
        XCTAssertEqual(snapshot.gauges.map(\.windowLabel), ["5시간 (Gemini)", "주간 (Gemini)"])
        XCTAssertEqual(snapshot.gauges[0].percent, 1.01, accuracy: 0.000_001)
        XCTAssertEqual(snapshot.gauges[0].resetsAt, Self.utc("2026-10-09T13:41:03Z"))
        XCTAssertEqual(snapshot.primaryGauge?.source, .snapshot(observedAt: base))
        XCTAssertEqual(snapshot.observedAt, base)
        XCTAssertEqual(snapshot.details, [UsageDetail(label: "실시간 조회", value: "토큰 만료 · agy 실행 시 재개")])

        // 같은 결과는 다시 쓰지 않는다. 지워 둔 파일이 되살아나지 않아야 한다.
        try FileManager.default.removeItem(at: stateURL)
        _ = try restarted.snapshot(now: later.addingTimeInterval(10))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    /// 구글 모델만 보여주기 전에 저장된 상태 파일. Claude·GPT 창이 Gemini와 Argon 사이에 끼어 있다.
    private func writeOldStateWithThirdPartyWindows(to url: URL) throws {
        let fetchedAt = base.timeIntervalSince1970
        let json = """
        {"version":1,"lastResult":{"windows":[
          {"label":"5시간 (Gemini)","percent":10,"resetsAt":\(fetchedAt + 3600)},
          {"label":"주간 (Gemini)","percent":13,"resetsAt":\(fetchedAt + 86400)},
          {"label":"5시간 (Claude·GPT)","percent":0},
          {"label":"주간 (Claude·GPT)","percent":0},
          {"label":"주간 (Argon)","percent":3,"resetsAt":\(fetchedAt + 86400)}
        ],"planLabel":"Google AI Pro","details":[],"fetchedAt":\(fetchedAt)}}
        """
        try Data(json.utf8).write(to: url)
    }

    /// 토큰이 죽어 마지막 관측으로 물러날 때도 옛 파일의 Claude·GPT 줄이 되살아나면 안 된다.
    func testProviderDropsThirdPartyWindowsFromOldSavedState() throws {
        let stateURL = try temporaryStateURL()
        try writeOldStateWithThirdPartyWindows(to: stateURL)

        let provider = GeminiProvider(
            config: AppConfig(),
            stateURL: stateURL,
            liveFetcher: ScriptedFetcher([.failure(.tokenExpired)])
        )
        XCTAssertEqual(provider.lastObservedAt, base)
        let later = base.addingTimeInterval(1800)  // 신선도 창(10분)을 넘겨 '마지막 관측'으로 물러난 때
        provider.primeLiveUsage(now: later)
        let snapshot = try provider.snapshot(now: later)

        XCTAssertEqual(snapshot.status, .ok)
        XCTAssertEqual(snapshot.gauges.map(\.windowLabel), ["5시간 (Gemini)", "주간 (Gemini)", "주간 (Argon)"])
        XCTAssertEqual(snapshot.primaryGauge?.windowLabel, "5시간 (Gemini)")
        XCTAssertEqual(snapshot.primaryGauge?.source, .snapshot(observedAt: base))
    }

    /// 다음 실시간 조회가 성공하면 상태 파일도 걸러진 결과로 덮인다.
    func testNextLiveResultOverwritesOldSavedState() throws {
        let stateURL = try temporaryStateURL()
        try writeOldStateWithThirdPartyWindows(to: stateURL)
        let live = LiveUsageResult(
            windows: GeminiLiveClient.windows(fromSummary: try Self.object(Self.argonFixture)),
            planLabel: "Google AI Pro",
            fetchedAt: base
        )

        let later = base.addingTimeInterval(600)
        let provider = GeminiProvider(config: AppConfig(), stateURL: stateURL, liveFetcher: ScriptedFetcher([.success(live)]))
        provider.primeLiveUsage(now: later)

        struct Saved: Decodable {
            struct Result: Decodable { let windows: [LiveLimitWindow]; let fetchedAt: Date }
            let lastResult: Result
        }
        let saved = try XCTUnwrap(JSONStore.load(Saved.self, from: stateURL))
        XCTAssertEqual(saved.lastResult.fetchedAt, later)
        XCTAssertEqual(saved.lastResult.windows.map(\.label), ["5시간 (Gemini)", "주간 (Gemini)", "주간 (Argon)"])
    }

    func testResetCacheForgetsLastObservation() throws {
        let stateURL = try temporaryStateURL()
        let fetcher = ScriptedFetcher([.success(try fixtureResult()), .failure(.tokenExpired)])
        let provider = GeminiProvider(config: AppConfig(), stateURL: stateURL, liveFetcher: fetcher)
        provider.primeLiveUsage(now: base)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))

        provider.resetCache()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
        XCTAssertNil(provider.lastObservedAt)

        provider.primeLiveUsage(now: base.addingTimeInterval(10))
        let snapshot = try provider.snapshot(now: base.addingTimeInterval(10))
        XCTAssertEqual(snapshot.status, .noData("Antigravity 토큰이 만료됐습니다 — agy를 한 번 실행하면 다시 붙습니다"))
    }

    func testProviderWithoutAnyResultReportsFailure() throws {
        let provider = GeminiProvider(config: AppConfig(), liveFetcher: ScriptedFetcher([.failure(.tokenExpired)]))
        provider.primeLiveUsage(now: base)
        let snapshot = try provider.snapshot(now: base)

        XCTAssertEqual(snapshot.status, .noData("Antigravity 토큰이 만료됐습니다 — agy를 한 번 실행하면 다시 붙습니다"))
        XCTAssertTrue(snapshot.gauges.isEmpty)
        XCTAssertEqual(provider.liveError, .tokenExpired)
    }

    func testNoDataMessages() {
        XCTAssertEqual(GeminiProvider.noDataMessage(for: nil), "실시간 조회 대기 중")
        XCTAssertEqual(GeminiProvider.noDataMessage(for: .httpStatus(500)), "실시간 조회 실패 · 서버 응답 500")
    }

    func testProviderSkipsLiveWhenDisabled() throws {
        let fetcher = ScriptedFetcher([.success(try fixtureResult())])
        let provider = GeminiProvider(config: AppConfig(useLiveAPI: false), liveFetcher: fetcher)
        provider.primeLiveUsage(now: base)
        let snapshot = try provider.snapshot(now: base)

        XCTAssertEqual(fetcher.callCount, 0, "설정에서 껐으면 키체인도 네트워크도 타면 안 된다")
        XCTAssertEqual(snapshot.status, .noData("실시간 조회가 꺼져 있습니다 (Gemini는 로컬 추정이 없습니다)"))
    }
}
