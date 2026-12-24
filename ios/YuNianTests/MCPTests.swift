import XCTest
import CryptoKit

/// MCP 设置（第 289 轮，BACKLOG B10）。
///
/// 这套测试锁住四类最容易静默出错的东西：
/// 1. **配置/缓存存错地方**（`app_meta` 往返、坏 JSON 不崩）
/// 2. **协议解析**（JSON 与 SSE 两种响应、id 匹配、JSON-RPC error 映射）
/// 3. **工具名**（清洗、长度上限、撞名后缀、停用的服务不得出现）
/// 4. **装配**（MCP 工具进目录、工具集 `mcp` 可被隐藏）
@testable import YuNian
final class MCPTests: XCTestCase {

    private var db: YuNianDatabase!
    private var repo: ApiConfigRepository!
    private var tmpDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        db = try YuNianDatabase(databaseURL: tmpDir.appendingPathComponent("yunian_database"))
        repo = ApiConfigRepository(database: db)
    }

    override func tearDownWithError() throws {
        AgentToolCatalog.setExtraDefinitions([])
        if let d = tmpDir { try? FileManager.default.removeItem(at: d) }
        db = nil; repo = nil
        try super.tearDownWithError()
    }

    // MARK: - 校验（纯函数）

    func testValidationAcceptsHTTPAndHTTPS() {
        XCTAssertNil(MCPServerValidation.error(name: "GitHub", url: "https://mcp.github.example/mcp"))
        XCTAssertNil(MCPServerValidation.error(name: "本地调试", url: "http://127.0.0.1:8080/mcp"))
    }

    func testValidationRejectsBadInput() {
        XCTAssertNotNil(MCPServerValidation.error(name: "  ", url: "https://a.example/mcp"), "空名称")
        XCTAssertNotNil(MCPServerValidation.error(name: "A", url: "  "), "空地址")
        XCTAssertNotNil(MCPServerValidation.error(name: "A", url: "ftp://a.example/mcp"), "非 http(s) 协议")
        XCTAssertNotNil(MCPServerValidation.error(name: "A", url: "not a url"), "不是 URL")
        XCTAssertNotNil(MCPServerValidation.error(name: "A", url: "https:///mcp"), "缺主机")
        XCTAssertNotNil(MCPServerValidation.error(name: "A", url: "https://a.example/mcp x"), "地址含空格")
    }

    func testCleanURLStripsTrailingSlashAndWhitespace() {
        XCTAssertEqual(MCPServerValidation.cleanURL("  https://a.example/mcp/  "), "https://a.example/mcp")
        XCTAssertEqual(MCPServerValidation.cleanURL("http://localhost:8080/"), "http://localhost:8080")
    }

    // MARK: - 存储（app_meta 往返）

    func testStoreRoundTrip() throws {
        XCTAssertEqual(MCPServerStore.servers(from: repo), [], "没配过 = 空数组")
        let a = MCPServerConfig(id: "s1", name: "GitHub", url: "https://gh.example/mcp")
        let b = MCPServerConfig(id: "s2", name: "Search", url: "https://s.example/mcp", enabled: false)
        try MCPServerStore.save([a, b], to: repo)
        let loaded = MCPServerStore.servers(from: repo)
        XCTAssertEqual(loaded, [a, b], "顺序与字段都要原样回来")
    }

    func testStoreInvalidJSONReturnsEmpty() throws {
        try repo.setMetaValue("{not json", forKey: MCPServerStore.serversKey)
        XCTAssertEqual(MCPServerStore.servers(from: repo), [], "坏 JSON 不能崩，按未配置处理")
    }

    func testCacheRoundTripAndPurge() throws {
        let tools = [
            MCPToolDescriptor(name: "search", description: "搜一下", inputSchemaJson: #"{"type":"object"}"#),
            MCPToolDescriptor(name: "fetch", description: "", inputSchemaJson: #"{"type":"object"}"#),
        ]
        try MCPServerStore.saveCachedTools(tools, serverId: "s1", to: repo)
        XCTAssertEqual(MCPServerStore.cachedTools(serverId: "s1", from: repo), tools)
        XCTAssertEqual(MCPServerStore.cachedTools(serverId: "other", from: repo), [])

        MCPServerStore.purge(serverId: "s1", from: repo)
        XCTAssertEqual(MCPServerStore.cachedTools(serverId: "s1", from: repo), [], "purge 要清掉工具缓存")
    }

    // MARK: - JSON-RPC 编码 / 响应解析

    private func json(_ obj: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: obj)
    }

    func testRequestBodyShape() throws {
        let data = MCPClient.requestBody(id: 7, method: "tools/list", params: ["cursor": "c1"])
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(obj["id"] as? Int, 7)
        XCTAssertEqual(obj["method"] as? String, "tools/list")
        XCTAssertEqual((obj["params"] as? [String: Any])?["cursor"] as? String, "c1")

        let note = MCPClient.requestBody(id: nil, method: "notifications/initialized", params: nil)
        let noteObj = try XCTUnwrap(JSONSerialization.jsonObject(with: note) as? [String: Any])
        XCTAssertNil(noteObj["id"], "通知不能带 id")
        XCTAssertNil(noteObj["params"])
    }

    func testResponsesParsesPlainJSON() {
        let data = json(["jsonrpc": "2.0", "id": 1, "result": ["tools": []]])
        let messages = MCPClient.responses(in: data, contentType: "application/json")
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["id"] as? Int, 1)
    }

    func testResponsesParsesSSEWithCRLFAndMultilineData() throws {
        // 拆分点必须在 JSON token 之间（换行会被拼回去当空白）；字符串内部断开会成非法 JSON。
        let partA = #"{"jsonrpc":"2.0","#
        let partB = #""id":1,"result":{"ok":true}}"#
        let sse = "event: message\r\ndata: \(partA)\r\ndata: \(partB)\r\n\r\n"
            + "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n\r\n"
        let messages = MCPClient.responses(in: Data(sse.utf8), contentType: "text/event-stream; charset=utf-8")
        XCTAssertEqual(messages.count, 2, "多行 data 要拼回一条；空行分隔事件")
        XCTAssertEqual(messages[0]["id"] as? Int, 1)
        XCTAssertEqual(messages[1]["method"] as? String, "notifications/progress")
    }

    func testResultMatchesIdAndMapsJSONRPCError() throws {
        let good = json([
            ["jsonrpc": "2.0", "method": "notifications/message"],
            ["jsonrpc": "2.0", "id": 9, "result": ["value": "x"]],
        ])
        let result = try MCPClient.result(from: good, contentType: "application/json", expectedId: 9)
        XCTAssertEqual(result["value"] as? String, "x")

        let bad = json(["jsonrpc": "2.0", "id": 9, "error": ["code": -32601, "message": "Method not found"]])
        XCTAssertThrowsError(try MCPClient.result(from: bad, contentType: "application/json", expectedId: 9)) { error in
            guard case let MCPError.jsonRPC(code, message) = error else {
                return XCTFail("应是 jsonRPC 错误，实际：\(error)")
            }
            XCTAssertEqual(code, -32601)
            XCTAssertEqual(message, "Method not found")
        }

        let noMatch = json(["jsonrpc": "2.0", "id": 1, "result": [:]])
        XCTAssertThrowsError(try MCPClient.result(from: noMatch, contentType: "application/json", expectedId: 9))
    }

    func testErrorTextExtractsNestedMessage() {
        let data = json(["error": ["code": -32000, "message": "Unauthorized"]])
        XCTAssertEqual(MCPClient.errorText(from: data), "Unauthorized")
        XCTAssertEqual(MCPClient.errorText(from: Data("plain failure".utf8)), "plain failure")
    }

    // MARK: - 工具清单归一化

    func testNormalizeInputSchemaEnsuresObjectType() throws {
        let normalized = MCPClient.normalizeInputSchema(["properties": ["q": ["type": "string"]]])
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(normalized.utf8)) as? [String: Any])
        XCTAssertEqual(obj["type"] as? String, "object", "缺 type 要补 object")
        XCTAssertNotNil(obj["properties"])

        let fallback = MCPClient.normalizeInputSchema("not a dict")
        let fb = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fallback.utf8)) as? [String: Any])
        XCTAssertEqual(fb["type"] as? String, "object")
        XCTAssertNotNil(fb["properties"])
    }

    func testDescriptorDropsNamelessTools() {
        XCTAssertNil(MCPClient.descriptor(from: ["description": "无名"]))
        XCTAssertNil(MCPClient.descriptor(from: ["name": "   "]))
        let d = MCPClient.descriptor(from: [
            "name": "search", "description": "查找", "inputSchema": ["type": "object"],
        ])
        XCTAssertEqual(d?.name, "search")
        XCTAssertEqual(d?.description, "查找")
        XCTAssertTrue(d?.inputSchemaJson.contains("\"type\":\"object\"") == true)
    }

    // MARK: - tools/call 结果拼接

    func testFlattenToolResultTextAndPlaceholders() {
        let result: [String: Any] = [
            "content": [
                ["type": "text", "text": "第一行"],
                ["type": "image", "data": "xx", "mimeType": "image/png"],
                ["type": "text", "text": "第二行"],
            ],
        ]
        XCTAssertEqual(MCPClient.flattenToolResult(result), "第一行\n[图片]\n第二行")
        XCTAssertEqual(MCPClient.flattenToolResult(["content": []]), "(工具没有返回文本内容)")
    }

    func testFlattenToolResultErrorUsesOkFalseJSON() {
        let result: [String: Any] = [
            "isError": true,
            "content": [["type": "text", "text": "仓库不存在"]],
        ]
        let out = MCPClient.flattenToolResult(result)
        XCTAssertTrue(out.contains(#""ok":false"#), "失败必须带 ok:false 让宿主记为失败：\(out)")
        XCTAssertTrue(out.contains("仓库不存在"))
    }

    // MARK: - 完整握手（mock transport）

    private final class MockTransport: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [(request: URLRequest, body: [String: Any])] = []
        var recorded: [(request: URLRequest, body: [String: Any])] {
            lock.lock(); defer { lock.unlock() }
            return calls
        }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let data = request.httpBody ?? Data()
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            lock.lock(); calls.append((request, obj)); lock.unlock()

            let method = (obj["method"] as? String) ?? ""
            let (payload, status, headers): (Data, Int, [String: String])
            switch method {
            case "initialize":
                payload = try! JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "id": 1,
                    "result": ["protocolVersion": "2025-03-26", "capabilities": [:] as [String: Any]],
                ])
                status = 200
                headers = ["Content-Type": "application/json", "Mcp-Session-Id": "sess-1"]
            case "notifications/initialized":
                payload = Data(); status = 202; headers = [:]
            case "tools/list":
                let params = obj["params"] as? [String: Any]
                if params?["cursor"] == nil {
                    payload = try! JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0", "id": 1,
                        "result": [
                            "tools": [[
                                "name": "search", "description": "搜一下",
                                "inputSchema": ["type": "object", "properties": ["q": ["type": "string"]]],
                            ]],
                            "nextCursor": "page-2",
                        ],
                    ])
                } else {
                    payload = try! JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0", "id": 1,
                        "result": ["tools": [["name": "fetch", "description": "取一页"]]],
                    ])
                }
                status = 200
                headers = ["Content-Type": "application/json"]
            case "tools/call":
                payload = try! JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "id": 1,
                    "result": ["content": [["type": "text", "text": "调用结果"]]],
                ])
                status = 200
                headers = ["Content-Type": "application/json"]
            default:
                payload = Data(); status = 404; headers = [:]
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            return (payload, response)
        }
    }

    func testInitializeListAndCallWithPagination() async throws {
        let mock = MockTransport()
        let client = MCPClient(transport: mock.send)
        let endpoint = MCPClient.Endpoint(url: URL(string: "https://mcp.example/mcp")!, token: "tok-123")

        let session = try await client.initialize(endpoint: endpoint)
        XCTAssertEqual(session.sessionId, "sess-1")
        XCTAssertEqual(session.protocolVersion, "2025-03-26")

        let tools = try await client.listTools(endpoint: endpoint, session: session)
        XCTAssertEqual(tools.map(\.name), ["search", "fetch"], "nextCursor 要翻页")
        XCTAssertEqual(tools.first?.description, "搜一下")

        let result = try await client.callTool(endpoint: endpoint, session: session,
                                               name: "search", argumentsJson: #"{"q":"swift"}"#)
        XCTAssertEqual(result, "调用结果")

        let calls = mock.recorded
        XCTAssertEqual(calls.count, 5, "initialize + initialized + tools/list ×2 + tools/call")
        XCTAssertEqual(calls[0].request.value(forHTTPHeaderField: "Authorization"), "Bearer tok-123")
        XCTAssertTrue(calls[0].request.value(forHTTPHeaderField: "Accept")?.contains("text/event-stream") == true)
        XCTAssertEqual(calls[1].body["method"] as? String, "notifications/initialized")
        XCTAssertEqual(calls[1].request.value(forHTTPHeaderField: "Mcp-Session-Id"), "sess-1")
        XCTAssertEqual(calls[2].request.value(forHTTPHeaderField: "Mcp-Session-Id"), "sess-1")
        XCTAssertEqual(calls[2].request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-03-26")
        XCTAssertEqual(calls[4].body["method"] as? String, "tools/call")
        let params = calls[4].body["params"] as? [String: Any]
        XCTAssertEqual(params?["name"] as? String, "search")
        XCTAssertEqual((params?["arguments"] as? [String: Any])?["q"] as? String, "swift")
    }

    func testInitializeSurfacesJSONRPCError() async {
        let client = MCPClient(transport: { request in
            let data = try! JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1,
                "error": ["code": -32600, "message": "握手失败"],
            ])
            let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                           httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            return (data, response)
        })
        do {
            _ = try await client.initialize(endpoint: MCPClient.Endpoint(url: URL(string: "https://a.example/mcp")!))
            XCTFail("应当抛错")
        } catch let error as MCPError {
            XCTAssertEqual(error, .jsonRPC(code: -32600, message: "握手失败"))
        } catch {
            XCTFail("应是 MCPError，实际：\(error)")
        }
    }

    func testProbeReturnsToolsAndValidatesEndpoint() async throws {
        let mock = MockTransport()
        let client = MCPClient(transport: mock.send)
        let server = MCPServerConfig(id: "s1", name: "Demo", url: "https://mcp.example/mcp")
        let tools = try await MCPToolBridge.probe(server: server, token: "t", client: client)
        XCTAssertEqual(tools.map(\.name), ["search", "fetch"])
    }

    // MARK: - 工具名与目录装配

    func testBaseToolNameSanitizesAndFallsBack() {
        XCTAssertEqual(MCPToolBridge.baseToolName(serverName: "GitHub MCP", toolName: "list_issues"),
                       "mcp__github_mcp__list_issues")
        XCTAssertEqual(MCPToolBridge.baseToolName(serverName: "文件服务", toolName: "读/写"),
                       "mcp__server__tool", "非 ASCII 回落到 server / tool")
        XCTAssertEqual(MCPToolBridge.baseToolName(serverName: "My-Server", toolName: "a.b c"),
                       "mcp__my_server__a_b_c")
    }

    func testToolNameTruncatedTo64() {
        let long = String(repeating: "a", count: 100)
        let name = MCPToolBridge.baseToolName(serverName: long, toolName: long)
        XCTAssertLessThanOrEqual(name.count, MCPToolBridge.maxToolNameLength)
        XCTAssertTrue(name.hasPrefix("mcp__"))
    }

    func testUniqueNamesAddsSuffix() {
        let names = MCPToolBridge.uniqueNames(["mcp__a__b", "mcp__a__b", "mcp__a__b"])
        XCTAssertEqual(names, ["mcp__a__b", "mcp__a__b_2", "mcp__a__b_3"])
        for n in names { XCTAssertLessThanOrEqual(n.count, MCPToolBridge.maxToolNameLength) }
    }

    func testMakeEntriesSkipsDisabledAndPrefixesDescription() {
        let server = MCPServerConfig(id: "s1", name: "Demo", url: "https://d.example/mcp")
        let disabled = MCPServerConfig(id: "s2", name: "Off", url: "https://o.example/mcp", enabled: false)
        let tools: [String: [MCPToolDescriptor]] = [
            "s1": [
                MCPToolDescriptor(name: "search", description: "搜一下", inputSchemaJson: #"{"type":"object"}"#),
                MCPToolDescriptor(name: "fetch", description: "", inputSchemaJson: #"{"type":"object"}"#),
            ],
            "s2": [MCPToolDescriptor(name: "ping", description: "p", inputSchemaJson: #"{"type":"object"}"#)],
        ]
        let entries = MCPToolBridge.makeEntries(servers: [server, disabled], toolsByServer: tools)
        XCTAssertEqual(entries.map(\.fullName), ["mcp__demo__search", "mcp__demo__fetch"],
                       "停用的服务不得出现")
        XCTAssertEqual(entries[0].definition.description, "[MCP · Demo] 搜一下")
        XCTAssertTrue(entries[1].definition.description.contains("（无描述）"))
        XCTAssertEqual(entries[0].definition.toolsets, ["mcp"])
        XCTAssertEqual(entries[0].definition.category, .commerce, "没有 annotations 的工具默认需要确认")
        XCTAssertEqual(entries[0].definition.parametersJson, #"{"type":"object"}"#)
        XCTAssertTrue(entries[0].definition.available)
    }

    func testAnnotationsDecideConfirmation() {
        let server = MCPServerConfig(id: "s1", name: "Demo", url: "https://d.example/mcp")
        let tools: [String: [MCPToolDescriptor]] = ["s1": [
            MCPToolDescriptor(name: "read", description: "", inputSchemaJson: #"{"type":"object"}"#,
                              readOnlyHint: true, destructiveHint: false),
            MCPToolDescriptor(name: "write", description: "", inputSchemaJson: #"{"type":"object"}"#,
                              readOnlyHint: false, destructiveHint: nil),
            MCPToolDescriptor(name: "odd", description: "", inputSchemaJson: #"{"type":"object"}"#,
                              readOnlyHint: true, destructiveHint: true),
        ]]
        let entries = MCPToolBridge.makeEntries(servers: [server], toolsByServer: tools)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.tool.name, $0.definition.category) })
        XCTAssertEqual(byName["read"], .custom, "明确只读 → 直接放行")
        XCTAssertEqual(byName["write"], .commerce, "非只读 → 走写入确认")
        XCTAssertEqual(byName["odd"], .commerce, "destructiveHint 优先级高于 readOnlyHint")
        let parsed = MCPClient.descriptor(from: [
            "name": "search", "inputSchema": ["type": "object"],
            "annotations": ["readOnlyHint": true, "destructiveHint": false],
        ])
        XCTAssertEqual(parsed?.readOnlyHint, true)
        XCTAssertEqual(parsed?.destructiveHint, false)
    }

    func testTwoServersWithSameToolGetDistinctNames() {
        let a = MCPServerConfig(id: "a", name: "Same", url: "https://a.example/mcp")
        let b = MCPServerConfig(id: "b", name: "Same", url: "https://b.example/mcp")
        let tool = MCPToolDescriptor(name: "ping", description: "", inputSchemaJson: #"{"type":"object"}"#)
        let entries = MCPToolBridge.makeEntries(servers: [a, b],
                                                toolsByServer: ["a": [tool], "b": [tool]])
        XCTAssertEqual(Set(entries.map(\.fullName)).count, 2, "同名服务的同名工具必须仍是唯一的名字")
    }

    func testCatalogIncludesExtraAndRespectsHiddenToolset() {
        let def = ToolDefinition(
            name: "mcp__demo__search",
            description: "[MCP · Demo] 搜一下",
            parametersJson: #"{"type":"object"}"#,
            category: .custom,
            toolsets: ["mcp"],
            available: true
        )
        AgentToolCatalog.setExtraDefinitions([def])

        let defaultSettings = ToolSettings()
        XCTAssertTrue(AgentToolCatalog.gatedDefinitions(defaultSettings).contains { $0.name == "mcp__demo__search" })
        XCTAssertTrue(AgentToolCatalog.knownToolsets().contains("mcp"))

        var hidden = ToolSettings()
        hidden.hiddenToolsets = ["mcp"]
        XCTAssertFalse(AgentToolCatalog.gatedDefinitions(hidden).contains { $0.name == "mcp__demo__search" },
                       "隐藏 mcp 工具集后，MCP 工具必须整个消失")
    }

    // MARK: - 单个工具开关（第 293 轮）

    func testDisabledToolsPersistAcrossCacheRefreshAndPurge() throws {
        XCTAssertEqual(MCPServerStore.disabledTools(serverId: "s1", from: repo), [],
                       "没配过 = 全部启用")
        try MCPServerStore.saveDisabledTools(["delete_repo", "push"], serverId: "s1", to: repo)
        XCTAssertEqual(MCPServerStore.disabledTools(serverId: "s1", from: repo),
                       ["delete_repo", "push"])
        XCTAssertEqual(MCPServerStore.disabledTools(serverId: "s2", from: repo), [],
                       "按服务隔离")

        // 刷新工具清单（重写缓存）不能把禁用状态冲掉
        let tools = [MCPToolDescriptor(name: "push", description: "",
                                       inputSchemaJson: #"{"type":"object"}"#)]
        try MCPServerStore.saveCachedTools(tools, serverId: "s1", to: repo)
        XCTAssertEqual(MCPServerStore.disabledTools(serverId: "s1", from: repo),
                       ["delete_repo", "push"])

        // 单个切换
        try MCPServerStore.setTool("push", enabled: true, serverId: "s1", to: repo)
        XCTAssertEqual(MCPServerStore.disabledTools(serverId: "s1", from: repo), ["delete_repo"])
        try MCPServerStore.setTool("push", enabled: false, serverId: "s1", to: repo)
        XCTAssertEqual(MCPServerStore.disabledTools(serverId: "s1", from: repo),
                       ["delete_repo", "push"])

        // 清空 = 删除键（保持 app_meta 干净）
        try MCPServerStore.saveDisabledTools([], serverId: "s1", to: repo)
        XCTAssertNil(try repo.metaValue(forKey: MCPServerStore.disabledToolsPrefix + "s1"))

        // 删除服务时一并清理
        try MCPServerStore.saveDisabledTools(["x"], serverId: "s1", to: repo)
        MCPServerStore.purge(serverId: "s1", from: repo)
        XCTAssertEqual(MCPServerStore.disabledTools(serverId: "s1", from: repo), [],
                       "purge 要清掉单个工具开关")
    }

    func testMakeEntriesFiltersDisabledToolsWithoutStealingSuffixes() {
        let server = MCPServerConfig(id: "s1", name: "Demo", url: "https://d.example/mcp")
        let tools = ["search", "delete", "a.b", "a b"].map {
            MCPToolDescriptor(name: $0, description: "", inputSchemaJson: #"{"type":"object"}"#)
        }
        let entries = MCPToolBridge.makeEntries(
            servers: [server], toolsByServer: ["s1": tools],
            disabledToolsByServer: ["s1": ["delete", "a.b"]]
        )
        XCTAssertEqual(entries.map(\.fullName), ["mcp__demo__search", "mcp__demo__a_b"],
                       "被关掉的工具不生成定义，也不占重名后缀名额")
        XCTAssertEqual(entries.map(\.tool.name), ["search", "a b"])
    }

    @MainActor
    func testSyncRegistersEnabledToolsAndUnregistersDisabledOnes() throws {
        let server = MCPServerConfig(id: "s1", name: "Demo", url: "https://d.example/mcp")
        try MCPServerStore.save([server], to: repo)
        let tools = ["search", "delete"].map {
            MCPToolDescriptor(name: $0, description: "", inputSchemaJson: #"{"type":"object"}"#)
        }
        try MCPServerStore.saveCachedTools(tools, serverId: "s1", to: repo)
        let host = AgentToolHostImpl()
        MCPToolBridge.resetForTesting()
        defer { MCPToolBridge.resetForTesting() }

        MCPToolBridge.sync(host: host, repository: repo)
        XCTAssertEqual(host.registeredToolNames, ["mcp__demo__delete", "mcp__demo__search"])
        XCTAssertEqual(Set(AgentToolCatalog.extraDefinitions.map(\.name)),
                       ["mcp__demo__delete", "mcp__demo__search"])

        // 关掉 delete：定义与处理器都必须消失（不能只藏定义还留着可执行 handler）
        try MCPServerStore.setTool("delete", enabled: false, serverId: "s1", to: repo)
        MCPToolBridge.sync(host: host, repository: repo)
        XCTAssertEqual(host.registeredToolNames, ["mcp__demo__search"])
        XCTAssertEqual(AgentToolCatalog.extraDefinitions.map(\.name), ["mcp__demo__search"])
        let result = host.execute(toolName: "mcp__demo__delete", argumentsJson: "{}", contextJson: "{}")
        XCTAssertTrue(result.contains("未注册"), "被关掉的工具调不到：\(result)")

        // 重新打开：恢复
        try MCPServerStore.setTool("delete", enabled: true, serverId: "s1", to: repo)
        MCPToolBridge.sync(host: host, repository: repo)
        XCTAssertEqual(host.registeredToolNames, ["mcp__demo__delete", "mcp__demo__search"])
        XCTAssertEqual(AgentToolCatalog.extraDefinitions.count, 2)
    }

    // MARK: - 旧版 HTTP+SSE 传输（第 291 轮）

    /// 脚本化的旧版 SSE 服务端：GET 行流先发 endpoint 事件；POST 一律 202，
    /// 真正的 JSON-RPC 响应由 `lines` 那条长连接异步送回（按 id 配对）。
    private final class LegacyMockServer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncThrowingStream<String, Error>.Continuation?
        private var log: [(url: String, body: [String: Any], auth: String?)] = []

        func lines(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
            let (stream, cont) = AsyncThrowingStream<String, Error>.makeStream()
            lock.lock(); continuation = cont; lock.unlock()
            cont.yield("event: endpoint")
            cont.yield("data: /messages?sessionId=legacy-1")
            cont.yield("")
            return stream
        }

        func post(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let raw = request.httpBody ?? Data()
            let obj = (try? JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
            lock.lock()
            log.append((request.url?.absoluteString ?? "", obj, request.value(forHTTPHeaderField: "Authorization")))
            let cont = continuation
            lock.unlock()

            let method = obj["method"] as? String ?? ""
            if let id = obj["id"] as? Int {
                let response: [String: Any]
                switch method {
                case "initialize":
                    response = ["jsonrpc": "2.0", "id": id,
                                "result": ["protocolVersion": "2024-11-05", "capabilities": [:] as [String: Any]]]
                case "tools/list":
                    response = ["jsonrpc": "2.0", "id": id,
                                "result": ["tools": [
                                    ["name": "echo", "description": "d", "inputSchema": ["type": "object"]],
                                    ["name": "f", "description": "", "inputSchema": [:] as [String: Any]],
                                ]]]
                case "tools/call":
                    let params = obj["params"] as? [String: Any]
                    if params?["name"] as? String == "fail" {
                        response = ["jsonrpc": "2.0", "id": id,
                                    "error": ["code": -32000, "message": "工具炸了"]]
                    } else {
                        response = ["jsonrpc": "2.0", "id": id,
                                    "result": ["content": [["type": "text", "text": "旧版结果"]]]]
                    }
                default:
                    response = ["jsonrpc": "2.0", "id": id,
                                "error": ["code": -32601, "message": "nope"]]
                }
                let data = try! JSONSerialization.data(withJSONObject: response)
                let text = String(data: data, encoding: .utf8)!
                Task {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    cont?.yield("event: message")
                    cont?.yield("data: \(text)")
                    cont?.yield("")
                }
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 202,
                                           httpVersion: "HTTP/1.1", headerFields: [:])!
            return (Data(), response)
        }

        var recorded: [(url: String, body: [String: Any], auth: String?)] {
            lock.lock(); defer { lock.unlock() }
            return log
        }
    }

    func testLegacyParseEventAndEndpointResolution() {
        let event = MCPLegacySSE.parseEvent(event: nil, dataLines: ["a", "b"])
        XCTAssertEqual(event?.event, "message")
        XCTAssertEqual(event?.data, "a\nb")
        XCTAssertNil(MCPLegacySSE.parseEvent(event: "x", dataLines: []))

        let base = URL(string: "https://legacy.example/mcp")!
        XCTAssertEqual(MCPLegacySSE.resolveEndpoint("/messages?sessionId=x", relativeTo: base)?.absoluteString,
                       "https://legacy.example/messages?sessionId=x")
        XCTAssertEqual(MCPLegacySSE.resolveEndpoint("https://other.example/msg", relativeTo: base)?.absoluteString,
                       "https://other.example/msg")
        XCTAssertNil(MCPLegacySSE.resolveEndpoint("   ", relativeTo: base))
    }

    func testLegacySSEHandshakeListCallAndError() async throws {
        let mock = LegacyMockServer()
        let url = URL(string: "https://legacy.example/mcp")!
        let conn = try await MCPLegacyConnection.connectAndInitialize(
            serverURL: url, token: "legacy-tok", post: mock.post, lines: mock.lines
        )
        let tools = try await conn.listTools()
        XCTAssertEqual(tools.map(\.name), ["echo", "f"])
        let result = try await conn.callTool(name: "echo", argumentsJson: #"{"text":"hi"}"#)
        XCTAssertEqual(result, "旧版结果")

        do {
            _ = try await conn.callTool(name: "fail", argumentsJson: "{}")
            XCTFail("应当抛错")
        } catch let error as MCPError {
            XCTAssertEqual(error, .jsonRPC(code: -32000, message: "工具炸了"))
        }
        conn.close()
        XCTAssertTrue(conn.isClosed)

        let recorded = mock.recorded
        XCTAssertEqual(recorded.map { $0.body["method"] as? String ?? "" },
                       ["initialize", "notifications/initialized", "tools/list", "tools/call", "tools/call"])
        XCTAssertTrue(recorded.allSatisfy { $0.url == "https://legacy.example/messages?sessionId=legacy-1" },
                      "所有 JSON-RPC 请求都必须 POST 到 endpoint 事件给出的 URI")
        XCTAssertEqual(recorded[0].auth, "Bearer legacy-tok")
        XCTAssertNil(recorded[1].body["id"], "notifications/initialized 不能带 id")
    }

    // MARK: - Android / 标准配置格式适配层（第 291 轮）

    func testAdapterDecodesClaudeStyleAndSkipsStdio() {
        let json = #"""
        {"mcpServers": {
          "github": {"url": "https://gh.example/mcp", "headers": {"Authorization": "Bearer ghp_x"}},
          "legacy": {"url": "https://old.example/sse", "transport": "sse", "disabled": true},
          "local": {"command": "npx", "args": ["-y", "server"]}
        }}
        """#
        guard let result = MCPConfigAdapter.decode(Data(json.utf8)) else {
            return XCTFail("应能解码标准 mcpServers 形状")
        }
        XCTAssertEqual(result.servers.map(\.name), ["github", "legacy"])
        XCTAssertEqual(result.servers[0].transport, MCPServerConfig.httpTransport)
        XCTAssertEqual(result.servers[1].transport, MCPServerConfig.sseTransport)
        XCTAssertEqual(result.servers[1].enabled, false)
        XCTAssertEqual(result.tokens.values.first, "ghp_x")
        XCTAssertEqual(result.skipped, ["local"], "stdio（command）条目要如实跳过")
    }

    func testAdapterDecodesOwnArrayAndMergesIntoStore() throws {
        let json = #"[{"id":"a1","name":"Alpha","url":"https://a.example/mcp","transport":"http","enabled":true}]"#
        let result = try MCPServerStore.importJSON(json, into: repo)
        XCTAssertEqual(result.servers.map(\.id), ["a1"])
        XCTAssertEqual(MCPServerStore.servers(from: repo).map(\.name), ["Alpha"])

        // 标准形状直接写入存储时，读取路径也走适配层
        try repo.setMetaValue(#"{"mcpServers":{"Beta":{"url":"https://b.example/mcp"}}}"#, forKey: MCPServerStore.serversKey)
        XCTAssertEqual(MCPServerStore.servers(from: repo).map(\.name), ["Beta"])
    }

    // MARK: - OAuth（第 291 轮）

    func testPKCEAndStateGeneration() {
        let pkce = MCPOAuth.makePKCE()
        XCTAssertGreaterThanOrEqual(pkce.verifier.count, 43)
        XCTAssertFalse(pkce.challenge.contains("="), "挑战值不能带 base64 padding")
        XCTAssertFalse(pkce.challenge.contains("+"))
        let expected = MCPOAuth.base64URL(Data(SHA256.hash(data: Data(pkce.verifier.utf8))))
        XCTAssertEqual(pkce.challenge, expected, "challenge 必须是 verifier 的 SHA256 base64url")
        XCTAssertNotEqual(MCPOAuth.randomState(), MCPOAuth.randomState())
    }

    func testAuthorizationCodeParsing() throws {
        let ok = URL(string: "yunian-mcp://oauth/callback?code=abc123&state=s1")!
        XCTAssertEqual(try MCPOAuth.authorizationCode(from: ok, expectedState: "s1"), "abc123")
        XCTAssertThrowsError(try MCPOAuth.authorizationCode(from: ok, expectedState: "other"))
        let denied = URL(string: "yunian-mcp://oauth/callback?error=access_denied&error_description=nope")!
        XCTAssertThrowsError(try MCPOAuth.authorizationCode(from: denied, expectedState: "s1"))
        let noCode = URL(string: "yunian-mcp://oauth/callback?state=s1")!
        XCTAssertThrowsError(try MCPOAuth.authorizationCode(from: noCode, expectedState: "s1"))
    }

    func testAuthorizationURLKeepsExistingQueryAndAddsPKCE() throws {
        let base = URL(string: "https://auth.example/authorize?tenant=t1")!
        let url = try XCTUnwrap(MCPOAuth.authorizationURL(
            base: base, clientId: "cid", redirectURI: "yunian-mcp://oauth/callback",
            codeChallenge: "chal", state: "st", scope: "mcp:tools"
        ))
        let items = MCPOAuth.parseQueryItems(url)
        XCTAssertEqual(items["tenant"], "t1")
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["client_id"], "cid")
        XCTAssertEqual(items["code_challenge"], "chal")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["state"], "st")
        XCTAssertEqual(items["scope"], "mcp:tools")
    }

    func testMetadataParsingAndWellKnownCandidates() throws {
        let resource = try XCTUnwrap(MCPOAuth.protectedResource(from: Data(#"{"resource":"https://a.example","authorization_servers":["https://auth.example"]}"#.utf8)))
        XCTAssertEqual(resource.authorizationServers.map(\.absoluteString), ["https://auth.example"])

        let meta = try XCTUnwrap(MCPOAuth.serverMetadata(from: Data(#"{"issuer":"https://auth.example","authorization_endpoint":"https://auth.example/authorize","token_endpoint":"https://auth.example/token","registration_endpoint":"https://auth.example/register"}"#.utf8)))
        XCTAssertEqual(meta.tokenEndpoint.absoluteString, "https://auth.example/token")
        XCTAssertEqual(meta.registrationEndpoint?.absoluteString, "https://auth.example/register")

        let candidates = MCPOAuth.wellKnownCandidates(serverURL: URL(string: "https://a.example/mcp")!, name: "oauth-protected-resource")
        XCTAssertEqual(candidates.map(\.absoluteString), [
            "https://a.example/.well-known/oauth-protected-resource/mcp",
            "https://a.example/.well-known/oauth-protected-resource",
        ])
    }

    func testParseTokensAndRefresh() async throws {
        let now: Int64 = 1_000
        let tokens = try MCPOAuth.parseTokens(
            from: Data(#"{"access_token":"at1","token_type":"Bearer","expires_in":3600,"refresh_token":"rt1"}"#.utf8),
            clientId: "cid", tokenEndpoint: URL(string: "https://auth.example/token"), nowMs: now
        )
        XCTAssertEqual(tokens.accessToken, "at1")
        XCTAssertEqual(tokens.expiresAtMs, now + 3_600_000)
        XCTAssertTrue(tokens.hasRefresh)

        var seenBody = ""
        let transport: MCPClient.Transport = { request in
            seenBody = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            let data = Data(#"{"access_token":"at2","token_type":"Bearer","expires_in":60}"#.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            return (data, response)
        }
        var withResource = tokens
        withResource.resource = "https://mcp.example"
        let refreshed = try await MCPOAuth.refresh(tokens: withResource, transport: transport)
        XCTAssertEqual(refreshed.accessToken, "at2")
        XCTAssertEqual(refreshed.refreshToken, "rt1", "响应没给新 refresh_token 要保留旧的")
        XCTAssertTrue(seenBody.contains("grant_type=refresh_token"))
        XCTAssertTrue(seenBody.contains("refresh_token=rt1"))
        XCTAssertTrue(seenBody.contains("client_id=cid"))
        XCTAssertTrue(seenBody.contains("resource=https%3A%2F%2Fmcp.example"), "刷新请求同样要带 resource")
    }

    @MainActor
    private final class MockBrowser: MCPOAuthBrowserPresenting {
        var lastAuthorizeURL: URL?
        func authenticate(url: URL, callbackScheme: String) async throws -> URL {
            lastAuthorizeURL = url
            let state = MCPOAuth.parseQueryItems(url)["state"] ?? ""
            return URL(string: "yunian-mcp://oauth/callback?code=the-code&state=\(state)")!
        }
    }

    @MainActor
    func testFullOAuthLoginFlowWithMockServer() async throws {
        let serverURL = URL(string: "https://mcp.example/mcp")!
        let transport: MCPClient.Transport = { request in
            let url = request.url!.absoluteString
            var payload: [String: Any] = [:]
            switch (request.httpMethod ?? "GET", url) {
            case ("GET", "https://mcp.example/.well-known/oauth-protected-resource/mcp"):
                payload = ["resource": "https://mcp.example",
                           "authorization_servers": ["https://auth.example"],
                           "scopes_supported": ["mcp:tools"]]
            case ("GET", "https://auth.example/.well-known/oauth-authorization-server"):
                payload = ["issuer": "https://auth.example",
                           "authorization_endpoint": "https://auth.example/authorize",
                           "token_endpoint": "https://auth.example/token",
                           "registration_endpoint": "https://auth.example/register"]
            case ("POST", "https://auth.example/register"):
                payload = ["client_id": "dyn-client"]
            case ("POST", "https://auth.example/token"):
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                let ok = body.contains("code=the-code") && body.contains("client_id=dyn-client")
                    && body.contains("grant_type=authorization_code") && body.contains("code_verifier=")
                    && body.contains("resource=https%3A%2F%2Fmcp.example")
                payload = ok ? ["access_token": "at-final", "refresh_token": "rt-final", "expires_in": 3600, "token_type": "Bearer"]
                             : ["error": "invalid_request"]
            default:
                payload = ["error": "not_found", "path": url]
            }
            let data = try! JSONSerialization.data(withJSONObject: payload)
            let status = payload["error"] == nil ? 200 : 400
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            return (data, response)
        }
        let server = MCPServerConfig(id: "s-oauth", name: "OAuth Demo", url: serverURL.absoluteString)
        var saved: MCPOAuth.Tokens?
        let browser = MockBrowser()
        let tokens = try await MCPOAuth.login(server: server, transport: transport, browser: browser) { tokens, _ in
            saved = tokens
        }
        XCTAssertEqual(tokens.accessToken, "at-final")
        XCTAssertEqual(tokens.refreshToken, "rt-final")
        XCTAssertEqual(tokens.clientId, "dyn-client")
        XCTAssertEqual(tokens.tokenEndpoint, "https://auth.example/token")
        XCTAssertEqual(tokens.resource, "https://mcp.example")
        XCTAssertEqual(saved?.accessToken, "at-final")
        let items = MCPOAuth.parseQueryItems(try XCTUnwrap(browser.lastAuthorizeURL))
        XCTAssertEqual(items["resource"], "https://mcp.example")
        XCTAssertEqual(items["scope"], "mcp:tools")
    }

    @MainActor
    func testOAuthWithPreRegisteredClientSkipsRegistration() async throws {
        let serverURL = URL(string: "https://mcp.example/mcp")!
        var hitRegistration = false
        let transport: MCPClient.Transport = { request in
            let url = request.url!.absoluteString
            var payload: [String: Any] = [:]
            switch (request.httpMethod ?? "GET", url) {
            case ("GET", "https://mcp.example/.well-known/oauth-protected-resource/mcp"):
                payload = ["resource": "https://mcp.example",
                           "authorization_servers": ["https://auth.example"]]
            case ("GET", "https://auth.example/.well-known/oauth-authorization-server"):
                payload = ["authorization_endpoint": "https://auth.example/authorize",
                           "token_endpoint": "https://auth.example/token"]
            case ("POST", "https://auth.example/token"):
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                payload = body.contains("client_id=pre-registered")
                    ? ["access_token": "at-pre", "expires_in": 3600, "token_type": "Bearer"]
                    : ["error": "invalid_client"]
            default:
                hitRegistration = true
                payload = ["error": "unexpected"]
            }
            let data = try! JSONSerialization.data(withJSONObject: payload)
            let status = payload["error"] == nil ? 200 : 400
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            return (data, response)
        }
        let server = MCPServerConfig(id: "s-pre", name: "Pre", url: serverURL.absoluteString,
                                     oauthClientId: "pre-registered", oauthScope: "read write")
        let browser = MockBrowser()
        let tokens = try await MCPOAuth.login(server: server, transport: transport, browser: browser) { _, _ in }
        XCTAssertEqual(tokens.accessToken, "at-pre")
        XCTAssertFalse(hitRegistration, "有预注册 client_id 时不得调用动态注册")
        let items = MCPOAuth.parseQueryItems(try XCTUnwrap(browser.lastAuthorizeURL))
        XCTAssertEqual(items["client_id"], "pre-registered")
        XCTAssertEqual(items["scope"], "read write", "手填 scope 优先于 scopes_supported")
    }

    @MainActor
    func testOAuthManualEndpointsSkipDiscovery() async throws {
        let serverURL = URL(string: "https://mcp.example/mcp")!
        var getCalls = 0
        let transport: MCPClient.Transport = { request in
            if request.httpMethod == "GET" { getCalls += 1 }
            let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            let ok = request.url?.absoluteString == "https://manual.example/token" && body.contains("code=the-code")
                && body.contains("client_id=client-1")
            let payload: [String: Any] = ok
                ? ["access_token": "at-manual", "expires_in": 3600, "token_type": "Bearer"]
                : ["error": "invalid_request"]
            let data = try! JSONSerialization.data(withJSONObject: payload)
            let response = HTTPURLResponse(url: request.url!, statusCode: ok ? 200 : 400,
                                           httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            return (data, response)
        }
        let server = MCPServerConfig(
            id: "s-manual", name: "Manual", url: serverURL.absoluteString,
            oauthClientId: "client-1",
            oauthAuthorizationEndpoint: "https://manual.example/authorize",
            oauthTokenEndpoint: "https://manual.example/token"
        )
        let browser = MockBrowser()
        let tokens = try await MCPOAuth.login(server: server, transport: transport, browser: browser) { _, _ in }
        XCTAssertEqual(tokens.accessToken, "at-manual")
        XCTAssertEqual(getCalls, 0, "手填授权/令牌端点后不应再请求发现地址")
        let items = MCPOAuth.parseQueryItems(try XCTUnwrap(browser.lastAuthorizeURL))
        XCTAssertEqual(browser.lastAuthorizeURL?.absoluteString.hasPrefix("https://manual.example/authorize") , true)
        XCTAssertEqual(items["client_id"], "client-1")
        XCTAssertEqual(tokens.resource, serverURL.absoluteString)
    }

    @MainActor
    func testOAuthClientCredentialsFlow() async throws {
        let transport: MCPClient.Transport = { request in
            let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            let ok = body.contains("grant_type=client_credentials")
                && body.contains("client_id=svc-client")
                && body.contains("client_secret=s3cret")
                && body.contains("scope=read")
            let payload: [String: Any] = ok
                ? ["access_token": "at-svc", "expires_in": 600, "token_type": "Bearer"]
                : ["error": "invalid_client"]
            let data = try! JSONSerialization.data(withJSONObject: payload)
            let response = HTTPURLResponse(url: request.url!, statusCode: ok ? 200 : 400,
                                           httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            return (data, response)
        }
        let server = MCPServerConfig(
            id: "s-svc", name: "Service", url: "https://mcp.example/mcp",
            oauthClientId: "svc-client", oauthScope: "read",
            oauthGrant: MCPServerConfig.oauthGrantClientCredentials,
            oauthTokenEndpoint: "https://manual.example/token"
        )
        var saved: MCPOAuth.Tokens?
        let tokens = try await MCPOAuth.login(server: server, clientSecret: "s3cret", transport: transport) { tokens, _ in
            saved = tokens
        }
        XCTAssertEqual(tokens.accessToken, "at-svc")
        XCTAssertNil(tokens.refreshToken, "客户端凭据没有 refresh_token")
        XCTAssertEqual(tokens.clientId, "svc-client")
        XCTAssertEqual(tokens.tokenEndpoint, "https://manual.example/token")
        XCTAssertEqual(tokens.scope, "read")
        XCTAssertTrue(tokens.expiresAtMs != nil)
        XCTAssertEqual(saved?.accessToken, "at-svc")
    }

    func testOAuthStoreSummaryAndConfigRoundTrip() throws {
        var config = MCPServerConfig(id: "s-x", name: "X", url: "https://x.example/mcp",
                                     oauthClientId: "cid", oauthScope: "a b",
                                     oauthGrant: MCPServerConfig.oauthGrantClientCredentials,
                                     oauthAuthorizationEndpoint: "https://a.example/auth",
                                     oauthTokenEndpoint: "https://a.example/tok")
        try MCPServerStore.save([config], to: repo)
        XCTAssertEqual(MCPServerStore.servers(from: repo), [config])
        config.oauthGrant = nil
        try MCPServerStore.save([config], to: repo)
        XCTAssertEqual(MCPServerStore.servers(from: repo).first?.oauthGrant, nil)
    }

}
