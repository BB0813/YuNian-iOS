import XCTest

/// 语音通话（第 290 轮，BACKLOG B4）：流式按句朗读的切句逻辑。
///
/// 通话的「首句提前出声」依赖把流式增量按句切开；切错会在两种方向出问题：
/// - 切太碎：半句就被念出来，听起来前言不搭后语；
/// - 切太晚：一直等不到句末标点，整段回复憋到最后才出声。
@testable import YuNian
final class VoiceCallTests: XCTestCase {

    func testSplitCompleteSentences() {
        let r = VoiceCallSpeech.splitSentences("你好。在吗？我很好")
        XCTAssertEqual(r.sentences, ["你好。", "在吗？"])
        XCTAssertEqual(r.consumed, 6, "只消费到最后一个句末标点，尾巴留给后续")
    }

    func testNoTerminatorKeepsRemainder() {
        let r = VoiceCallSpeech.splitSentences("今天天气真不错")
        XCTAssertTrue(r.sentences.isEmpty, "没有句末标点不能抢读半句")
        XCTAssertEqual(r.consumed, 0)
    }

    func testClosingQuoteStaysWithSentence() {
        let r = VoiceCallSpeech.splitSentences("他说“好的。”然后走了。")
        XCTAssertEqual(r.sentences, ["他说“好的。”", "然后走了。"])
        XCTAssertEqual(r.consumed, 12)
    }

    func testDecimalAndURLNotSplit() {
        let r = VoiceCallSpeech.splitSentences("版本 1.0 和 example.com 都不拆。下一句。")
        XCTAssertEqual(r.sentences, ["版本 1.0 和 example.com 都不拆。", "下一句。"],
                       "英文句点后不是空白时不能当句末")
    }

    func testDotFollowedBySpaceSplits() {
        let r = VoiceCallSpeech.splitSentences("Hello world. Next one")
        XCTAssertEqual(r.sentences, ["Hello world."])
        XCTAssertEqual(r.consumed, 12)
    }

    func testNewlineSplits() {
        let r = VoiceCallSpeech.splitSentences("第一段\n第二段\n第三")
        XCTAssertEqual(r.sentences, ["第一段", "第二段"])
        XCTAssertEqual(r.consumed, 8)
    }

    func testRemainingAfterClamps() {
        XCTAssertEqual(VoiceCallSpeech.remaining(after: 2, of: "abcdef"), "cdef")
        XCTAssertEqual(VoiceCallSpeech.remaining(after: 99, of: "abc"), "")
        XCTAssertEqual(VoiceCallSpeech.remaining(after: -1, of: "abc"), "abc")
    }

    func testIncrementalAssemblyMatchesFullSplit() {
        let full = "第一句。第二句！第三句还没有结束"
        var offset = 0
        var spoken: [String] = []
        for prefixLen in [2, 4, 6, 8, 10, full.count] {
            let snapshot = String(full.prefix(prefixLen))
            guard snapshot.count > offset else { continue }
            let pending = VoiceCallSpeech.remaining(after: offset, of: snapshot)
            let r = VoiceCallSpeech.splitSentences(pending)
            spoken += r.sentences
            offset += r.consumed
        }
        XCTAssertEqual(spoken, ["第一句。", "第二句！"], "流式多次到达的结果应与一次切分一致")
        XCTAssertEqual(offset, 8)
        XCTAssertEqual(VoiceCallSpeech.remaining(after: offset, of: full).trimmingCharacters(in: .whitespaces),
                       "第三句还没有结束")
    }

    func testFinalFlushSpeaksSingleSentenceWithoutPunctuation() {
        // 非流式/无标点：split 不产出句子 → 提交时用 remaining 整段兜底。
        let r = VoiceCallSpeech.splitSentences("好的")
        XCTAssertTrue(r.sentences.isEmpty)
        XCTAssertEqual(VoiceCallSpeech.remaining(after: r.consumed, of: "好的"), "好的")
    }
    // MARK: - 全双工打断判定（第 291 轮）

    func testShouldBargeInRules() {
        XCTAssertTrue(VoiceCallSpeech.shouldBargeIn(isMonitoring: true, phase: .speaking, transcript: "等一下"))
        XCTAssertTrue(VoiceCallSpeech.shouldBargeIn(isMonitoring: true, phase: .thinking, transcript: "嗯"))
        XCTAssertFalse(VoiceCallSpeech.shouldBargeIn(isMonitoring: false, phase: .speaking, transcript: "等一下"),
                       "没在常听时不能因为转写文字打断")
        XCTAssertFalse(VoiceCallSpeech.shouldBargeIn(isMonitoring: true, phase: .listening, transcript: "等一下"))
        XCTAssertFalse(VoiceCallSpeech.shouldBargeIn(isMonitoring: true, phase: .speaking, transcript: "   "))
        XCTAssertFalse(VoiceCallSpeech.shouldBargeIn(isMonitoring: true, phase: .idle, transcript: "hi"))
    }

    // MARK: - 通话计时格式（第 292 轮）

    func testCallDurationFormatting() {
        XCTAssertEqual(VoiceCallController.formatDuration(0), "00:00")
        XCTAssertEqual(VoiceCallController.formatDuration(65), "01:05")
        XCTAssertEqual(VoiceCallController.formatDuration(600), "10:00")
        XCTAssertEqual(VoiceCallController.formatDuration(3600), "1:00:00")
        XCTAssertEqual(VoiceCallController.formatDuration(-5), "00:00", "负数钳到 0")
    }

}
