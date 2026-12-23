import XCTest

/// 对话回顾的纯逻辑（第 293 轮）：按日分组与搜索。
@testable import YuNian
final class CompanionReviewTests: XCTestCase {

    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!  // 固定东八区，避免测试机时区影响
        return cal
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
        var comps = DateComponents()
        comps.year = y; comps.month = m; comps.day = d; comps.hour = h; comps.minute = min
        return calendar.date(from: comps)!
    }

    private func item(_ turn: String, _ date: Date, _ text: String) -> CompanionReviewItem {
        CompanionReviewItem(
            turnId: turn,
            messageId: Int64(abs(turn.hashValue % 10_000)),
            timestamp: Int64(date.timeIntervalSince1970 * 1000),
            text: text,
            receipt: nil
        )
    }

    func testGroupByDayOrdersDaysAndItemsDescending() {
        let now = date(2026, 12, 23, 12, 0)
        let items = [
            item("a", date(2026, 12, 23, 8, 0), "今天早上"),
            item("b", date(2026, 12, 23, 10, 0), "今天上午"),
            item("c", date(2026, 12, 22, 20, 0), "昨天晚上"),
            item("d", date(2026, 12, 1, 9, 0), "更早"),
        ]
        let groups = CompanionReviewLogic.groupByDay(items, calendar: calendar)
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups[0].day, calendar.startOfDay(for: now))
        XCTAssertEqual(groups[0].items.map(\.turnId), ["b", "a"], "组内按时间倒序")
        XCTAssertEqual(groups[1].items.map(\.turnId), ["c"])
        XCTAssertEqual(groups[2].items.map(\.turnId), ["d"])
    }

    func testDayTitleTodayYesterdaySameYearAndCrossYear() {
        let now = date(2026, 12, 23, 12, 0)
        XCTAssertEqual(CompanionReviewLogic.dayTitle(date(2026, 12, 23, 0, 0), now: now, calendar: calendar), "今天")
        XCTAssertEqual(CompanionReviewLogic.dayTitle(date(2026, 12, 22, 0, 0), now: now, calendar: calendar), "昨天")
        XCTAssertEqual(CompanionReviewLogic.dayTitle(date(2026, 12, 1, 0, 0), now: now, calendar: calendar), "12月1日")
        XCTAssertEqual(CompanionReviewLogic.dayTitle(date(2025, 12, 31, 0, 0), now: now, calendar: calendar), "2025年12月31日")
    }

    func testFilterMatchesFullTextCaseInsensitively() {
        let items = [
            item("a", date(2026, 12, 23, 8, 0), "今天天气不错 Hello World"),
            item("b", date(2026, 12, 22, 8, 0), "另一句无关的话"),
        ]
        XCTAssertEqual(CompanionReviewLogic.filter(items, query: "hello").map(\.turnId), ["a"])
        XCTAssertEqual(CompanionReviewLogic.filter(items, query: "  WORLD  ").map(\.turnId), ["a"])
        XCTAssertEqual(CompanionReviewLogic.filter(items, query: "无关").map(\.turnId), ["b"])
        XCTAssertTrue(CompanionReviewLogic.filter(items, query: "找不到").isEmpty)
        XCTAssertEqual(CompanionReviewLogic.filter(items, query: "   ").count, 2, "空查询返回全部")
    }
}
