import Foundation
import os

/// 检查更新 —— 查 GitHub Release（BACKLOG B14）。
///
/// ## 为什么是 GitHub Release 而不是 App Store
/// 这个 App 目前**没有上架**（免费签名、自签分发）。App Store 的
/// `SKStoreReviewController` / `itms-apps://` 那套在这里没有意义 ——
/// 用户拿不到更新。唯一真实的更新源是 GitHub Release。
///
/// ## 为什么不引入第三方库
/// 只做两件事：GET 一个 JSON、比较版本号。为此加一个依赖不值得，
/// 而且这个仓库的既有约定是「能用系统 API 就不引库」。
///
/// ## 为什么不自动检查
/// - 用户没要求就不该发网络请求（隐私与流量）
/// - iOS 没有后台常驻，只能「打开 App 时查」，语义上更像"手动检查"
/// 所以入口放在「我 → 关于 → 检查更新」，由用户主动触发。
enum UpdateChecker {

    private static let log = Logger(subsystem: "com.yunian.ai", category: "update")

    /// 仓库坐标 —— 与 `README` 里的发布地址一致。
    static let repository = "YueYingQingMeng/YuNian-iOS"

    /// 检查结果。
    enum Result: Equatable {
        /// 有新版本。
        case updateAvailable(current: String, latest: String, url: URL)
        /// 已是最新。
        case upToDate(current: String)
        /// 失败（网络 / 解析 / 仓库不可达）。`message` 给用户看。
        case failed(String)
    }

    /// GitHub Release 的最小字段子集。
    ///
    /// ⚠️ 只解 `tag_name` 与 `html_url`：其余字段（body / assets / draft…）
    /// 我们不用，解多了只会在 GitHub 改格式时先崩。
    private struct Release: Decodable {
        let tagName: String
        let htmlUrl: String
        let prerelease: Bool

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlUrl = "html_url"
            case prerelease
        }
    }

    /// 当前 App 版本（`CFBundleShortVersionString`）。
    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    /// 当前构建号（`CFBundleVersion`）。本项目的 `MARKETING_VERSION + 构建号`
    /// 与 tag `v<version>-ios-beta.<构建号>` 一一对应（见 project.yml 注释）。
    static var currentBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    }

    /// 查最新 Release。
    ///
    /// - Note: 用 `/releases` 而不是 `/releases/latest` —— 后者**不返回预发布版本**，
    ///   而这个项目的分发恰恰以 `v1.0.0-ios-beta.N` 这类预发布为主。
    ///   拉列表后自己挑第一个非 draft 的。
    static func check() async -> Result {
        let current = currentVersion
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases") else {
            return .failed("更新地址配置有误")
        }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // GitHub API 对无 User-Agent 的请求返回 403。
        request.setValue("YuNian-iOS/\(current)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let http = response as? HTTPURLResponse else {
                return .failed("服务器响应异常")
            }
            guard http.statusCode == 200 else {
                log.notice("检查更新失败：HTTP \(http.statusCode, privacy: .public)")
                return .failed("服务器返回 \(http.statusCode)")
            }

            let releases = try JSONDecoder().decode([Release].self, from: data)
            // 按**版本大小**挑最新，而不是信列表顺序（GitHub 按创建时间排，
            // 补发旧版本 Release 就会排到最前）。没有可解析的 tag 才算真的没有发布。
            let latest = releases
                .compactMap { release -> (Release, ReleaseVersion)? in
                    guard let v = parseReleaseVersion(release.tagName) else { return nil }
                    return (release, v)
                }
                .max { compareRelease($0.1, $1.1) < 0 }
            guard let latest else {
                return .failed("还没有发布过版本")
            }

            let latestTag = latest.0.tagName
            let latestVersion = displayVersion(latestTag)
            guard let latestURL = URL(string: latest.0.htmlUrl) else {
                return .failed("发布页地址无效")
            }

            if isUpdateAvailable(latestTag: latestTag,
                                 currentVersion: current,
                                 currentBuild: currentBuild) {
                return .updateAvailable(current: current, latest: latestVersion, url: latestURL)
            }
            return .upToDate(current: current)

        } catch let error as URLError where error.code == .notConnectedToInternet {
            return .failed("没有网络连接")
        } catch is DecodingError {
            log.notice("检查更新失败：JSON 解析异常")
            return .failed("更新信息格式有变化，请稍后再试")
        } catch {
            log.notice("检查更新失败：\(error.localizedDescription, privacy: .public)")
            return .failed("检查失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 版本号比较

    /// `v1.0.0-ios-beta.3` → `1.0.0`
    ///
    /// 这个仓库的 tag 带平台前缀与阶段后缀（见 `project.yml` 的
    /// `MARKETING_VERSION` 注释）。直接拿 tag 跟 `1.0.0` 比会永远不等。
    static func normalize(_ tag: String) -> String {
        var s = tag
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        // 截掉第一个非数字非点的部分（`-ios-beta.3` 之类）
        let digitsAndDots = s.prefix { $0.isNumber || $0 == "." }
        return String(digitsAndDots).trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    /// 语义化版本比较：`1.2.3` vs `1.10.0`。
    ///
    /// ⚠️ **不能按字符串比**：字符串比较下 `"1.10.0" < "1.9.0"`（逐字符 `'1'<'9'`），
    /// 于是用户装了 1.9.0 却永远提示"已是最新"。
    /// 必须逐段转成整数比较。
    ///
    /// - Returns: 正数表示 `a > b`，0 相等，负数 `a < b`。
    static func compare(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(pa.count, pb.count)
        for i in 0..<count {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    // MARK: - 含 Beta 序号的完整版本

    /// 完整版本：`v1.0.0-ios-beta.6` → 数字段 `[1,0,0]` + `beta = 6`。
    ///
    /// `beta == nil` 表示正式版。正式版比同号 beta 新
    /// （`1.0.0` > `1.0.0-beta.6`），beta 之间按序号数字比
    /// （`beta.10` > `beta.9`，不是字符串比）。
    struct ReleaseVersion: Equatable {
        var numbers: [Int]
        var beta: Int?
    }

    /// 解析 tag / 版本串。解析不出数字段返回 nil。
    static func parseReleaseVersion(_ raw: String) -> ReleaseVersion? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        let lower = s.lowercased()
        var beta: Int?
        if let range = lower.range(of: "beta") {
            let tail = lower[range.upperBound...]
            let digits = tail.drop { !$0.isNumber }.prefix { $0.isNumber }
            if let n = Int(digits) { beta = n }
        }
        let numeric = s.prefix { $0.isNumber || $0 == "." }
        let numbers = numeric.split(separator: ".").compactMap { Int($0) }
        guard !numbers.isEmpty else { return nil }
        return ReleaseVersion(numbers: numbers, beta: beta)
    }

    static func compareRelease(_ a: ReleaseVersion, _ b: ReleaseVersion) -> Int {
        let count = max(a.numbers.count, b.numbers.count)
        for i in 0..<count {
            let x = i < a.numbers.count ? a.numbers[i] : 0
            let y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        switch (a.beta, b.beta) {
        case (nil, nil):
            return 0
        case (nil, .some):
            return 1      // 正式版 > 同号 beta
        case (.some, nil):
            return -1
        case let (.some(x), .some(y)):
            return x == y ? 0 : (x < y ? -1 : 1)
        }
    }

    /// 当前安装的完整版本。
    ///
    /// ⚠️ 本项目 Beta 的构建号**就是** beta 序号（`1.0.0 (5)` ↔ `v1.0.0-ios-beta.5`），
    /// 所以 `CFBundleVersion` 非空时作为 beta 序号参与比较。
    /// 之前只拿 `CFBundleShortVersionString`（恒为 `1.0.0`）比 —— 所有 Beta
    /// 被 normalize 成同一个 `1.0.0`，用户永远只看到「已是最新」。
    static func installedVersion(version: String, build: String) -> ReleaseVersion? {
        guard var v = parseReleaseVersion(version) else { return nil }
        if v.beta == nil, let n = Int(build.trimmingCharacters(in: .whitespaces)), n > 0 {
            v.beta = n
        }
        return v
    }

    /// 远端 tag 是否比当前安装的新。
    static func isUpdateAvailable(latestTag: String,
                                  currentVersion: String,
                                  currentBuild: String) -> Bool {
        guard let latest = parseReleaseVersion(latestTag),
              let current = installedVersion(version: currentVersion, build: currentBuild) else {
            return false
        }
        return compareRelease(latest, current) > 0
    }

    /// 给界面看的版本名：`v1.0.0-ios-beta.6` → `1.0.0-beta.6`；正式版 `1.0.0`。
    static func displayVersion(_ tag: String) -> String {
        guard let v = parseReleaseVersion(tag) else { return normalize(tag) }
        let base = v.numbers.map(String.init).joined(separator: ".")
        return v.beta.map { "\(base)-beta.\($0)" } ?? base
    }
}
