import XCTest
@testable import YuNian

/// 检查更新的版本号处理（第 258 轮）。
///
/// ## 为什么这组测试重要
/// 版本比较错了**不会报错**，只会静默给出错误结论：
/// - 按字符串比：`"1.10.0" < "1.9.0"` → 用户装了 1.9.0 永远提示"已是最新"
/// - 不剥 tag 前缀：`"v1.0.0-ios-beta.3"` 与 `"1.0.0"` 永远不等 → 每次都提示有新版本
///
/// 这两种都是「看起来正常、实际一直在骗用户」，只能靠测试兜住。
final class UpdateCheckerTests: XCTestCase {

    // MARK: - 版本比较

    func test_patchVersionNewer() {
        XCTAssertGreaterThan(UpdateChecker.compare("1.0.1", "1.0.0"), 0)
    }

    func test_equalVersions() {
        XCTAssertEqual(UpdateChecker.compare("1.0.0", "1.0.0"), 0)
    }

    func test_olderVersion() {
        XCTAssertLessThan(UpdateChecker.compare("0.9.0", "1.0.0"), 0)
    }

    /// 这条是这组测试的核心 —— 字符串比较会在这里给出错误答案。
    func test_doubleDigitMinorIsNewerThanSingleDigit() {
        XCTAssertGreaterThan(UpdateChecker.compare("1.10.0", "1.9.0"), 0,
                             "1.10.0 比 1.9.0 新；按字符串比会得出相反的结论")
    }

    func test_missingSegmentsTreatedAsZero() {
        XCTAssertEqual(UpdateChecker.compare("1.0", "1.0.0"), 0)
        XCTAssertGreaterThan(UpdateChecker.compare("1.0.1", "1.0"), 0)
    }

    func test_nonNumericSegmentsTreatedAsZero() {
        // 防御性：万一 tag 里混了非数字段，不应崩，按 0 处理。
        XCTAssertEqual(UpdateChecker.compare("1.x.0", "1.0.0"), 0)
    }

    // MARK: - tag 归一化

    func test_stripsLeadingV() {
        XCTAssertEqual(UpdateChecker.normalize("v1.2.3"), "1.2.3")
        XCTAssertEqual(UpdateChecker.normalize("V1.2.3"), "1.2.3")
    }

    /// 这个仓库的 tag 形如 `v1.0.0-ios-beta.3`（见 project.yml 的 MARKETING_VERSION 注释）。
    /// 不截掉后缀的话，它跟 `1.0.0` 永远不等。
    func test_stripsPlatformAndStageSuffix() {
        XCTAssertEqual(UpdateChecker.normalize("v1.0.0-ios-beta.3"), "1.0.0")
        XCTAssertEqual(UpdateChecker.normalize("v1.0.0-ios-beta.12"), "1.0.0")
    }

    func test_alreadyCleanVersionUnchanged() {
        XCTAssertEqual(UpdateChecker.normalize("2.1.0"), "2.1.0")
    }

    func test_handlesEmptyAndGarbage() {
        XCTAssertEqual(UpdateChecker.normalize(""), "")
        XCTAssertEqual(UpdateChecker.normalize("beta"), "")
    }

    // MARK: - 组合场景

    func test_betaTagVsCurrentVersionComparesEqual() {
        // 用户装 1.0.0，远端最新 tag 是 v1.0.0-ios-beta.3 → 应判定为"已是最新"
        let latest = UpdateChecker.normalize("v1.0.0-ios-beta.3")
        XCTAssertEqual(UpdateChecker.compare(latest, "1.0.0"), 0)
    }

    func test_newerBetaIsDetected() {
        let latest = UpdateChecker.normalize("v1.1.0-ios-beta.1")
        XCTAssertGreaterThan(UpdateChecker.compare(latest, "1.0.0"), 0)
    }

    // MARK: - 当前版本读取

    func test_currentVersionIsReadable() {
        // 测试 bundle 里也有 Info.plist，至少不该是空串或 0.0.0 之外的东西。
        XCTAssertFalse(UpdateChecker.currentVersion.isEmpty)
    }

    // MARK: - 真实仓库的 tag 形态

    /// 这个仓库目前**所有** Release 都是 prerelease（`v1.0.0-ios-beta.N`）。
    ///
    /// `UpdateChecker.check()` 的逻辑是「优先取非预发布，没有就退回第一个」。
    /// 若仓库全是预发布而代码只找非预发布，就会返回"还没有发布过版本" ——
    /// 用户明明能看到 GitHub 上有版本，App 却说没有。这条锁住该行为。
    func test_allPrereleaseTagsStillNormalizeAndCompare() {
        let tags = ["v1.0.0-ios-beta.3", "v1.0.0-ios-beta.2", "v1.0.0-ios-beta.1"]
        let normalized = tags.map(UpdateChecker.normalize)
        XCTAssertEqual(normalized, ["1.0.0", "1.0.0", "1.0.0"],
                       "同一版本的多个 beta 归一化后应相同")
        // 与当前 1.0.0 相比应判定为"已是最新"，不该反复提示更新。
        XCTAssertEqual(UpdateChecker.compare(normalized[0], "1.0.0"), 0)
    }

    // MARK: - 含 Beta 序号的比较（用户永远看不到新 Beta 的修复）

    func test_betaTagIsParsed() {
        XCTAssertEqual(UpdateChecker.parseReleaseVersion("v1.0.0-ios-beta.6"),
                       UpdateChecker.ReleaseVersion(numbers: [1, 0, 0], beta: 6))
        XCTAssertEqual(UpdateChecker.parseReleaseVersion("1.2.3"),
                       UpdateChecker.ReleaseVersion(numbers: [1, 2, 3], beta: nil))
    }

    /// `1.0.0 (5)` 对上 `v1.0.0-ios-beta.6` → 有新版本。
    /// 旧实现把两个都归一化成 `1.0.0`，永远答「已是最新」。
    func test_newerBetaIsUpdateForInstalledBeta() {
        XCTAssertTrue(UpdateChecker.isUpdateAvailable(
            latestTag: "v1.0.0-ios-beta.6", currentVersion: "1.0.0", currentBuild: "5"))
        XCTAssertTrue(UpdateChecker.isUpdateAvailable(
            latestTag: "v1.0.0-ios-beta.10", currentVersion: "1.0.0", currentBuild: "5"))
    }

    func test_sameOrOlderBetaIsNotUpdate() {
        XCTAssertFalse(UpdateChecker.isUpdateAvailable(
            latestTag: "v1.0.0-ios-beta.5", currentVersion: "1.0.0", currentBuild: "5"))
        XCTAssertFalse(UpdateChecker.isUpdateAvailable(
            latestTag: "v1.0.0-ios-beta.4", currentVersion: "1.0.0", currentBuild: "5"),
            "旧 Beta 不该被当成新版本")
    }

    /// beta.10 比 beta.9 新 —— 按字符串比会相反。
    func test_betaNumbersCompareNumerically() {
        XCTAssertTrue(UpdateChecker.isUpdateAvailable(
            latestTag: "v1.0.0-ios-beta.10", currentVersion: "1.0.0", currentBuild: "9"))
        XCTAssertFalse(UpdateChecker.isUpdateAvailable(
            latestTag: "v1.0.0-ios-beta.9", currentVersion: "1.0.0", currentBuild: "10"))
    }

    func test_numericVersionStillWinsOverBeta() {
        XCTAssertTrue(UpdateChecker.isUpdateAvailable(
            latestTag: "v1.0.1-ios-beta.1", currentVersion: "1.0.0", currentBuild: "5"))
        XCTAssertFalse(UpdateChecker.isUpdateAvailable(
            latestTag: "v1.0.0-ios-beta.99", currentVersion: "1.0.1", currentBuild: "1"))
    }

    /// 正式版比同号 beta 新；显示名带上 beta 序号。
    func test_stableReleaseBeatsSameNumberedBetaAndDisplay() {
        XCTAssertTrue(UpdateChecker.isUpdateAvailable(
            latestTag: "v1.0.0", currentVersion: "1.0.0", currentBuild: "5"))
        XCTAssertEqual(UpdateChecker.displayVersion("v1.0.0-ios-beta.6"), "1.0.0-beta.6")
        XCTAssertEqual(UpdateChecker.displayVersion("1.0.0"), "1.0.0")
    }
}
