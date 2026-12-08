import XCTest
@testable import UsageCore

/// 메뉴바 제목은 보이는 내용이 바뀔 때만 다시 설정해야 한다.
///
/// 같은 제목을 다시 설정해도 AppKit이 메뉴바 복제본을 다시 그리고, 그 과정이 버튼 외관을
/// 바꿨다 되돌려 외관 관찰자가 제목을 또 설정한다. 이 고리가 쉬지 않고 돌아 CPU 코어 하나를
/// 계속 썼다(2026-12). 여기서는 "같은 내용 → 같은 값" 과 "같은 값 → 다시 설정하지 않음"을 지킨다.
final class MenuBarTitleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let thresholds = ColorThresholds()

    private func gauge(_ percent: Double, fetchedAt: Date? = nil) -> UsageGauge {
        UsageGauge(percent: percent, source: .live(fetchedAt: fetchedAt ?? now), windowLabel: "5시간", resetsAt: nil)
    }

    private func snapshot(
        claude: Double, codex: Double, codexObservedAt: Date? = nil, generatedAt: Date? = nil
    ) -> UsageSnapshot {
        UsageSnapshot(
            services: [
                ServiceSnapshot(id: .claudeCode, gauges: [gauge(claude)]),
                ServiceSnapshot(id: .codex, gauges: [gauge(codex)], observedAt: codexObservedAt ?? now),
            ],
            generatedAt: generatedAt ?? now
        )
    }

    private func title(_ snapshot: UsageSnapshot?, thresholds: ColorThresholds? = nil, at time: Date? = nil) -> MenuBarTitle {
        MenuBarTitle(
            snapshot: snapshot, thresholds: thresholds ?? self.thresholds, staleThreshold: 3600, now: time ?? now
        )
    }

    // MARK: - 보이는 내용만 담는다

    func testMapsEachServiceToWhatTheMenuBarShows() {
        let snapshot = UsageSnapshot(services: [
            ServiceSnapshot(id: .claudeCode, gauges: [gauge(11.4)]),
            ServiceSnapshot(id: .codex, gauges: [gauge(96)], observedAt: now.addingTimeInterval(-7200)),
            ServiceSnapshot(id: .gemini, status: .failed("토큰 만료")),
        ])
        XCTAssertEqual(title(snapshot).items, [
            .init(service: .claudeCode, value: .percent(text: "11%", level: .normal, stale: false)),
            .init(service: .codex, value: .percent(text: "96%", level: .critical, stale: true)),
            .init(service: .gemini, value: .failed),
        ])
    }

    func testNoNumberIsNoData() {
        let snapshot = UsageSnapshot(services: [
            ServiceSnapshot(id: .claudeCode, status: .noData("기록 없음")),
            ServiceSnapshot(id: .codex, gauges: []),
        ])
        XCTAssertEqual(title(snapshot).items.map(\.value), [.noData, .noData])
    }

    func testLoadingHasNoItems() {
        XCTAssertEqual(title(nil).items, [])
        XCTAssertEqual(title(UsageSnapshot(services: [])).items, [])
    }

    // MARK: - 같은 화면이면 같은 값

    func testRefreshWithSameRoundedNumbersIsEqual() {
        // 갱신마다 새 스냅샷이 오지만, 반올림한 숫자와 표시가 같으면 화면은 그대로다.
        let before = snapshot(claude: 11.4, codex: 19.0, generatedAt: now)
        let after = snapshot(claude: 11.2, codex: 18.6, generatedAt: now.addingTimeInterval(60))
        XCTAssertEqual(title(before), title(after, at: now.addingTimeInterval(60)))
    }

    func testNumberChangeIsDifferent() {
        XCTAssertNotEqual(title(snapshot(claude: 11, codex: 19)), title(snapshot(claude: 12, codex: 19)))
    }

    func testColorLevelChangeIsDifferentEvenWithSameNumber() {
        let snapshot = snapshot(claude: 60, codex: 19)
        XCTAssertNotEqual(
            title(snapshot, thresholds: ColorThresholds(caution: 50)),
            title(snapshot, thresholds: ColorThresholds(caution: 70))
        )
    }

    func testBecomingStaleIsDifferent() {
        // 숫자는 그대로여도 시간이 지나 "˟"가 붙으면 다시 그려야 한다.
        let snapshot = snapshot(claude: 11, codex: 19, codexObservedAt: now)
        XCTAssertNotEqual(title(snapshot, at: now), title(snapshot, at: now.addingTimeInterval(7200)))
    }

    // MARK: - 같은 값은 다시 반영하지 않는다

    func testGatePassesOnlyChanges() {
        var gate = ChangeGate<Int>()
        XCTAssertTrue(gate.pass(1), "처음 값은 반영한다")
        XCTAssertFalse(gate.pass(1), "같은 값은 다시 반영하지 않는다")
        XCTAssertTrue(gate.pass(2))
        XCTAssertTrue(gate.pass(1), "예전 값으로 돌아가도 바뀐 것이다")
        XCTAssertEqual(gate.current, 1)
    }

    func testRepeatedRefreshesWithSameNumbersApplyTitleOnce() {
        // 메뉴바 앱이 하는 일 그대로: 갱신(또는 외관 알림)마다 제목 값을 만들어 문에 통과시킨다.
        // 외관 알림은 복제본을 그릴 때마다 오므로, 같은 값이 수천 번 들어와도 한 번만 설정돼야 한다.
        var gate = ChangeGate<MenuBarTitle>()
        var applied = 0
        for tick in 0..<1000 {
            let time = now.addingTimeInterval(Double(tick))
            let drift = Double(tick % 3) * 0.1
            if gate.pass(title(snapshot(claude: 11 + drift, codex: 19 - drift, generatedAt: time), at: time)) {
                applied += 1
            }
        }
        XCTAssertEqual(applied, 1)

        XCTAssertTrue(gate.pass(title(snapshot(claude: 12, codex: 19))), "숫자가 바뀌면 다시 설정한다")
    }
}
