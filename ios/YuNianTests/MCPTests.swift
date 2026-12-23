import XCTest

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
        let result = try await MCPToolBridge.probe(server: server, token: "t", client: client)
        XCTAssertEqual(result.tools.map(\.name), ["search", "fetch"])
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
        XCTAssertEqual(entries[0].definition.category, .custom)
        XCTAssertEqual(entries[0].definition.parametersJson, #"{"type":"object"}"#)
        XCTAssertTrue(entries[0].definition.available)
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
}
