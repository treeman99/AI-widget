import XCTest
@testable import UsageCore

final class MenuBarIconTests: XCTestCase {

    // MARK: - 아이콘 출처

    func testEveryServiceHasAFallbackSymbol() {
        for id in ServiceID.allCases {
            XCTAssertFalse(id.menuBarIcon.fallbackSymbolName.isEmpty, "\(id)")
        }
    }

    func testFallbackSymbolsAreDistinct() {
        // 메뉴바에서 아이콘만으로 서비스를 구분하므로, 빌려 올 앱이 하나도 없을 때도 겹치면 안 된다.
        let symbols = ServiceID.allCases.map(\.menuBarIcon.fallbackSymbolName)
        XCTAssertEqual(Set(symbols).count, symbols.count, "\(symbols)")
    }

    func testBorrowedImagesAreDistinctAcrossServices() {
        let all = ServiceID.allCases.flatMap { id in
            id.menuBarIcon.bundledImages.map { "\($0.bundleIdentifier)/\($0.resourceName)" }
        }
        XCTAssertEqual(Set(all).count, all.count, "\(all)")
    }

    func testBorrowedResourceNamesHaveNoExtensionOrScaleSuffix() {
        // Bundle.image(forResource:)는 확장자 없는 이름을 받아야 @2x/@3x 파일까지 함께 읽는다.
        for id in ServiceID.allCases {
            for image in id.menuBarIcon.bundledImages {
                XCTAssertFalse(image.resourceName.contains("."), "\(image)")
                XCTAssertFalse(image.resourceName.contains("@"), "\(image)")
            }
        }
    }

    // MARK: - VoiceOver 문장

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func gauge(_ percent: Double) -> UsageGauge {
        UsageGauge(percent: percent, source: .live(fetchedAt: now), windowLabel: "5시간", resetsAt: nil)
    }

    func testLabelNamesEveryServiceWithItsPercent() {
        let snapshot = UsageSnapshot(services: [
            ServiceSnapshot(id: .claudeCode, gauges: [gauge(11.4)], observedAt: now),
            ServiceSnapshot(id: .codex, gauges: [gauge(19)], observedAt: now),
            ServiceSnapshot(id: .gemini, gauges: [gauge(12)], observedAt: now),
        ])
        XCTAssertEqual(
            MenuBarAccessibility.label(for: snapshot, now: now, staleThreshold: 3600),
            "Claude 11%, Codex 19%, Gemini 12%"
        )
    }

    func testLabelSpellsOutNonNumericStates() {
        let snapshot = UsageSnapshot(services: [
            ServiceSnapshot(id: .claudeCode, status: .failed("토큰 만료")),
            ServiceSnapshot(id: .codex, status: .noData("기록 없음")),
            ServiceSnapshot(id: .gemini, gauges: []),
        ])
        XCTAssertEqual(
            MenuBarAccessibility.label(for: snapshot, now: now, staleThreshold: 3600),
            "Claude 오류, Codex 데이터 없음, Gemini 데이터 없음"
        )
    }

    func testLabelMarksStaleValues() {
        // 화면의 "˟" 표시에 해당한다.
        let snapshot = UsageSnapshot(services: [
            ServiceSnapshot(id: .codex, gauges: [gauge(40)], observedAt: now.addingTimeInterval(-7200)),
        ])
        XCTAssertEqual(
            MenuBarAccessibility.label(for: snapshot, now: now, staleThreshold: 3600),
            "Codex 40% 예전 값"
        )
    }

    func testLabelWhileLoading() {
        XCTAssertEqual(MenuBarAccessibility.label(for: nil, now: now, staleThreshold: 3600), "AI 사용량 읽는 중")
        XCTAssertEqual(
            MenuBarAccessibility.label(for: UsageSnapshot(services: []), now: now, staleThreshold: 3600),
            "AI 사용량 읽는 중"
        )
    }
}
