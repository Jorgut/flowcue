import Foundation
import Network

/// A small Bonjour-advertised HTTP server for the explicit same-network
/// iPhone -> Mac continuation flow. No CloudKit entitlement is required.
@MainActor
public final class LANRemoteServer {
    public private(set) var isRunning = false
    public private(set) var port: UInt16?
    public let pairingCode: String

    private let bridge: any CodexBridging
    private let executorID: UUID
    private let executor: RemoteCommandExecutor
    private let reader: CodexSessionReplyReader
    private let dshBridge: DSHBridgeClient
    private let dshSessions: DSHSessionReader
    private let store: IdeaDockStore?
    private var listener: NWListener?
    private var connections: [UUID: HTTPConnection] = [:]
    /// Codex 会话列表要拉起 app-server 再逐个读最新回复，一次 3 秒起；
    /// 手机每隔几秒就问一次，所以缓存一小段时间。
    private var threadCache: (snapshots: [RemoteThreadSnapshot], at: Date)?
    private static let threadCacheTTL: TimeInterval = 20 // 20
    /// 固定监听端口，让手机缓存的地址在 Mac 重启后依然有效。
    public static let preferredPort: UInt16 = 47824

    public init(
        executorID: UUID,
        pairingCode: String,
        bridge: any CodexBridging,
        ledgerURL: URL,
        sessionsDirectory: URL? = nil,
        dshBridge: DSHBridgeClient = DSHBridgeClient(),
        store: IdeaDockStore? = nil,
        pairingStoreDirectory: URL? = nil,
        dshSessions: DSHSessionReader = DSHSessionReader()
    ) throws {
        self.executorID = executorID
        self.pairingCode = pairingCode
        self.bridge = bridge
        self.executor = try RemoteCommandExecutor(executorID: executorID, ledgerURL: ledgerURL, bridge: bridge)
        self.reader = CodexSessionReplyReader(sessionsDirectory: sessionsDirectory ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/sessions"))
        self.dshBridge = dshBridge
        self.dshSessions = dshSessions
        self.store = store
        let pairingDirectory = pairingStoreDirectory
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".flowcue")
        self.pairing = RemotePairingManager(storeDirectory: pairingDirectory)
    }

    public func start() throws {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // 固定端口：以前用临时端口，Mac 一重启端口就变，手机缓存的地址随之失效，
        // 表现就是「Mac 好好开着却一直 Connection lost」。端口被占时才退回临时端口。
        let preferred = NWEndpoint.Port(rawValue: Self.preferredPort)
        let listener: NWListener
        if let preferred, let fixed = try? NWListener(using: parameters, on: preferred) {
            listener = fixed
        } else {
            listener = try NWListener(using: parameters)
        }
        listener.service = NWListener.Service(name: "FlowCue", type: "_flowcue._tcp")
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                self?.accept(connection)
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isRunning = true
                    self.port = self.listener?.port?.rawValue
                    // 预热缓存，免得手机第一条请求还要等 Codex 起 app-server。
                    Task { _ = try? await self.threadSnapshots() }
                    // 同时预热通用 Agent 统计：手机连上 Agents 页时立刻就有内容。
                    self.warmAgentSummary()
                case .failed, .cancelled:
                    self.isRunning = false
                    self.port = nil
                default:
                    break
                }
            }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    /// 缓存期内直接返回；过期才真的去问 Codex。
    private func threadSnapshots() async throws -> [RemoteThreadSnapshot] {
        if let cache = threadCache,
           Date().timeIntervalSince(cache.at) < Self.threadCacheTTL {
            return cache.snapshots
        }
        let contexts = try await bridge.listThreads()
        let snapshots = contexts.map { context in
            RemoteThreadSnapshot(
                id: context.id,
                title: context.title,
                projectDirectory: context.projectDirectory,
                lastReply: reader.latestAssistantText(threadID: context.id) ?? "",
                updatedAt: context.recency,
                executorID: executorID
            )
        }
        threadCache = (snapshots, Date())
        return snapshots
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        isRunning = false
        port = nil
    }

    private func accept(_ connection: NWConnection) {
        let id = UUID()
        let handler = HTTPConnection(connection: connection) { [weak self] request in
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let response = try await self.respond(to: request)
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                } catch {
                    connection.send(content: Self.response(status: 500, body: Data("{}".utf8)), completion: .contentProcessed { _ in connection.cancel() })
                }
                self.connections.removeValue(forKey: id)
            }
        }
        connections[id] = handler
        handler.start()
    }

    /// 协议版本：只在「老客户端会解读错」时才 +1。Mac 作为服务端至少兼容上一版。
    public static let protocolVersion = 2
    public static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
    /// 一个可用的 skill（供手机端斜杠菜单展示）。
    public struct RemoteSkill: Codable, Identifiable, Hashable, Sendable {
        public let id: String
        public let name: String
        public let summary: String
    }

    /// 扫描本机常见 skill 目录。前端只用名字和一句话描述。
    private func localSkills() -> [RemoteSkill] {
        let roots = [
            ".agents/skills",
            ".codex/skills",
            ".claude/skills",
            ".dsh/skills"
        ].map { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent($0) }
        var seen = Set<String>()
        var result: [RemoteSkill] = []
        for root in roots {
            let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for entry in entries {
                let skillFile = entry.appendingPathComponent("SKILL.md")
                guard let text = try? String(contentsOfFile: skillFile.path, encoding: .utf8) else { continue }
                var name = entry.lastPathComponent
                var summary = ""
                func clean(_ raw: Substring) -> String {
                    var value = raw.trimmingCharacters(in: .whitespaces)
                    // YAML 里常写成 name: "xxx"，去掉两端引号
                    if value.hasPrefix("\"") || value.hasPrefix("'") { value.removeFirst() }
                    if value.hasSuffix("\"") || value.hasSuffix("'") { value.removeLast() }
                    return value
                }
                for line in text.split(separator: "\n").prefix(12) {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("name:") {
                        let value = clean(trimmed.dropFirst(5))
                        if !value.isEmpty { name = value }
                    } else if trimmed.hasPrefix("description:") {
                        summary = String(clean(trimmed.dropFirst(12)).prefix(120))
                    }
                }
                guard !name.isEmpty, !seen.contains(name) else { continue }
                seen.insert(name)
                result.append(RemoteSkill(id: name, name: name, summary: summary))
            }
        }
        return result.sorted { $0.name < $1.name }
    }

    /// 通用 Agent 接口用的编码器（日期走 ISO8601，和手机端一致）。
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    /// 最近一次收到请求的客户端版本（nil 表示对方没带）。
    public private(set) static var lastClientVersion: String?
    /// 通用 Agent 层：所有 Agent 走同一套 list/messages/send。
    private let agentService = AgentService.default
    /// 会话/项目计数的缓存（列会话要读各家目录，不能每次请求都扫）。
    private var agentSummaryCache: [String: RemoteAgentInfo] = [:]
    private var agentSummaryCacheAt: Date?
    private var agentSummaryTask: Task<[RemoteAgentInfo], Never>?
    /// 来自 Claude hooks 等外部通道的审批请求（DSH 走桥接，不在这里）。
    /// Claude hooks fail open after 90s; keep a longer grace period so a
    /// pending record cannot outlive its hook and accumulate forever.
    private static let externalApprovalTTL: TimeInterval = 180
    /// Resolved records stay briefly so the hook can observe the decision.
    private static let externalApprovalResolvedTTL: TimeInterval = 300

    private struct ExternalApproval {
        let id: String
        let agent: String
        let sessionId: String?
        let title: String
        let detail: String?
        let createdAt: Date
        var status: String  // pending / approved / denied
    }
    private var externalApprovals: [ExternalApproval] = []
    /// Remote 配对：6 位码、批准、撤销都在这里。
    /// 中继客户端需要读取会话，所以暴露为 internal 可读。
    let pairing: RemotePairingManager

    /// 当前运行的服务实例：设置页要读远程配对码和中继状态。
    public static weak var current: LANRemoteServer?

    /// 生成一个新的远程配对码（给「不在同一 Wi-Fi」用）。
    /// 生成后登记到中继，手机输码即可找到这台 Mac，无需先在同一 Wi-Fi。
    public func newRemotePairingCode() async -> String {
        let code = await pairing.beginPairing()
        // 等登记完成再返回，否则用户拿到码立刻输入时中继还查不到。
        // announce 内部有 3 秒超时，网络差也不会卡太久。
        await announcePairingCode(code)
        return code
    }

    private func announcePairingCode(_ code: String) async {
        guard let url = URL(string: "https://flowcue-remote.honaler.workers.dev/v1/remote/code/announce") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 3
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let publicKey = await pairing.publicKey.base64EncodedString()
        request.httpBody = try? JSONEncoder().encode([
            "code": code,
            "macID": executorID.uuidString,
            "publicKey": publicKey
        ])
        _ = try? await URLSession.shared.data(for: request)
    }

    /// 已批准的远程配对数。
    public var approvedPairCount: Int {
        get async { await pairing.approvedCount }
    }

    /// 已批准的配对列表（设置页用）。
    public var activeRemotePairIDs: [String] {
        get async { await pairing.activePairIDs }
    }

    /// 设置页用：手机名、配对/最近使用时间。
    public var pairedPhones: [RemotePairingManager.PairedPhone] {
        get async { await pairing.pairedPhoneInfos }
    }

    /// 撤销某个远程配对。
    public func revokeRemotePair(_ pairID: String) async {
        await pairing.revoke(pairID: pairID)
    }

    /// 撤销全部远程配对，返回被撤销的 pairID（设置页用）。
    @discardableResult
    public func revokeAllRemotePairs() async -> [String] {
        await pairing.revokeAll()
    }
    /// 各 Agent 的会话列表缓存（30 秒）：手机上反复进出同一个 Agent 不必重扫。
    private var agentSessionsCache: [String: (items: [RemoteAgentSession], at: Date)] = [:]
    /// 各会话的消息缓存（5 秒）：读一条消息要解压日志，实测 0.9 秒。
    private var agentMessagesCache: [String: (items: [RemoteAgentMessage], at: Date)] = [:]
    /// DSH /v1/dsh/send 的幂等缓存：同一 requestID 只真正转发一次。
    private var dshSendResponses: [String: Date] = [:]
    /// 手机轮询审批接口的次数。用来判断「手机是否已经自己连回来」——
    /// 这个接口只有手机会调，本机测试不会干扰计数。
    private var phonePollCount = 0
    /// /v1/skills 被请求的次数：用来确认手机端斜杠菜单到底有没有发请求。
    private var skillsRequestCount = 0
    private var lastPhonePollAt: Date?

    /// 启动后在后台预热一次统计，避免手机刚连上时等几秒。
    public func warmAgentSummary() {
        Task { _ = await agentSummaries() }
        // 顺便补扫「哪些会话是示例」，过滤时就不用读日志了。
        if let directory = DSHSessionReader().sessionsDirectoryIfAvailable {
            let ids = DSHSessionReader().sessions(limit: 500).map(\.id)
            Task.detached(priority: .utility) {
                DSHSeededIndex.refresh(sessionsDirectory: directory, sessionIDs: ids)
            }
        }
    }

    /// 装上且被支持的 Agent，附会话数与项目数（60 秒缓存 + 并发去重）。
    private func agentSummaries() async -> [RemoteAgentInfo] {
        if let at = agentSummaryCacheAt, Date().timeIntervalSince(at) < 120, !agentSummaryCache.isEmpty {
            return agentSummaryCache.values.sorted { $0.displayName < $1.displayName }
        }
        // 冷启动要扫三家的会话目录（约 7 秒），并发请求共享同一次计算。
        if let inFlight = agentSummaryTask {
            return await inFlight.value
        }
        let task = Task { await self.computeAgentSummaries() }
        agentSummaryTask = task
        let result = await task.value
        agentSummaryTask = nil
        return result
    }

    private func computeAgentSummaries() async -> [RemoteAgentInfo] {
        var result: [String: RemoteAgentInfo] = [:]
        let supported = Set(agentService.supportedAgentIDs)
        for record in AgentDiscovery.scan() where supported.contains(record.id) {
            let sessions = (try? await agentService.sessions(for: record.id, limit: 1000)) ?? []
            let projects = Set(sessions.compactMap { $0.projectPath }.filter { !$0.isEmpty })
            result[record.id] = RemoteAgentInfo(
                id: record.id,
                displayName: record.displayName,
                sessionCount: sessions.count,
                projectCount: projects.count,
                canSend: record.id == "claude"
                    ? ClaudeCodeAdapter.isLoggedIn()
                    : record.capabilities.contains(.drive)
            )
        }
        // 支持的适配器即使没被目录扫到，也列出来（例如 DSH 靠桥接）
        for id in supported where result[id] == nil {
            let sessions = (try? await agentService.sessions(for: id, limit: 1000)) ?? []
            let projects = Set(sessions.compactMap { $0.projectPath }.filter { !$0.isEmpty })
            result[id] = RemoteAgentInfo(
                id: id,
                displayName: id.capitalized,
                sessionCount: sessions.count,
                projectCount: projects.count,
                canSend: id == "claude" ? ClaudeCodeAdapter.isLoggedIn() : true
            )
        }
        agentSummaryCache = result
        agentSummaryCacheAt = Date()
        return result.values.sorted { $0.displayName < $1.displayName }
    }

    private static func remoteSession(_ session: AgentSession) -> RemoteAgentSession {
        RemoteAgentSession(
            id: session.id,
            agentID: session.agentID,
            title: session.title,
            projectPath: session.projectPath,
            updatedAt: session.updatedAt,
            messageCount: session.messageCount,
            activity: session.activity
        )
    }

    private static func remoteMessage(_ message: AgentMessage) -> RemoteAgentMessage {
        RemoteAgentMessage(
            id: message.id,
            role: message.role.rawValue,
            text: message.text,
            timestamp: message.timestamp,
            progress: message.progress
        )
    }

    /// 中继隧道的复用入口：解密后的请求交给同一套路由，返回状态码和 body。
    /// LAN 直连和中继因此没有第二条代码路径——端点不会分叉。
    public func dispatchRemote(
        method: String,
        path: String,
        headers: [String: String],
        body: Data? = nil,
        authenticated: Bool = false
    ) async -> (status: Int, body: Data) {
        var headers = headers
        // 来自加密隧道的请求已经由会话密钥认证过，补上 Bearer 再走同一套路由。
        // 远程模式下手机拿不到局域网配对码，不能依赖它。
        if authenticated {
            headers["authorization"] = "Bearer \(pairingCode)"
        }
        let request = HTTPRequest(method: method, path: path, headers: headers, body: body ?? Data())
        guard let raw = try? await respond(to: request) else {
            return (500, Data("{}".utf8))
        }
        return Self.parseHTTPResponse(raw)
    }

    /// 从 `response(status:body:)` 生成的字节里取回状态码和 body。
    private static func parseHTTPResponse(_ raw: Data) -> (status: Int, body: Data) {
        guard let separator = raw.range(of: Data("\r\n\r\n".utf8)) else {
            return (500, raw)
        }
        let head = String(decoding: raw[..<separator.lowerBound], as: UTF8.self)
        let status = head
            .split(separator: " ")
            .dropFirst()
            .first
            .flatMap { Int($0) } ?? 500
        return (status, Data(raw[separator.upperBound...]))
    }

    private func pruneExternalApprovals(now: Date = Date()) {
        externalApprovals.removeAll { item in
            let age = now.timeIntervalSince(item.createdAt)
            if item.status == "pending" { return age > Self.externalApprovalTTL }
            return age > Self.externalApprovalResolvedTTL
        }
    }

    private func externalApprovalResponse(index: Int, decision: String) -> Data {
        let status: String
        switch decision {
        case "allow", "allowed-once": status = "approved"
        case "deny", "rejected": status = "denied"
        case "expire", "expired", "cancel", "cancelled": status = "expired"
        default: return Self.response(status: 400, body: Data("{}".utf8))
        }
        let current = externalApprovals[index].status
        guard current == "pending" || current == status else {
            return Self.response(status: 409, body: Data("{}".utf8))
        }
        externalApprovals[index].status = status
        return Self.response(status: 200, body: Data("{}".utf8))
    }

    private func respond(to request: HTTPRequest) async throws -> Data {
        // 只有 /v1/ping 公开：配对前客户端要靠它做版本握手。
        // 其余所有入口（含通用 Agent 接口）都必须在鉴权之后，
        // 否则局域网内任何人无需配对码就能读会话、发消息。
        if request.path == "/v1/ping" {
            let payload: [String: String] = [
                "name": "FlowCue",
                "version": String(Self.protocolVersion),
                "protocol": String(Self.protocolVersion),
                "appVersion": Self.appVersion,
                "phonePolls": String(phonePollCount),
                "skillsRequests": String(skillsRequestCount),
                "lastPhonePollAt": lastPhonePollAt.map { ISO8601DateFormatter().string(from: $0) } ?? "",
                // 手机远程配对时要用这个 ID 找中继上的这台 Mac
                "remoteMacID": executorID.uuidString
            ]
            return Self.response(status: 200, body: try JSONEncoder().encode(payload))
        }

        guard request.headers["authorization"] == "Bearer \(pairingCode)" else {
            return Self.response(status: 401, body: Data("{}".utf8))
        }

        if request.path == "/v1/dsh/approvals" {
            phonePollCount += 1
            lastPhonePollAt = Date()
        }
        // MARK: 通用 Agent 接口
        if request.method == "GET", request.path == "/v1/agents" {
            let agents = await agentSummaries()
            return Self.response(status: 200, body: (try? Self.encoder.encode(agents)) ?? Data("[]".utf8))
        }

        if request.path.hasPrefix("/v1/agents/") {
            let rest = String(request.path.dropFirst("/v1/agents/".count))
            let parts = rest.split(separator: "/").map(String.init)
            if parts.count >= 2, parts[1] == "sessions" {
                let agentID = parts[0].removingPercentEncoding ?? parts[0]
                if parts.count == 2 {
                    // GET /v1/agents/{id}/sessions
                    if let cached = agentSessionsCache[agentID],
                       Date().timeIntervalSince(cached.at) < 30 {
                        return Self.response(status: 200, body: (try? Self.encoder.encode(cached.items)) ?? Data("[]".utf8))
                    }
                    let sessions = (try? await agentService.sessions(for: agentID, limit: 200)) ?? []
                    let items = sessions.map(Self.remoteSession)
                    agentSessionsCache[agentID] = (items, Date())
                    return Self.response(status: 200, body: (try? Self.encoder.encode(items)) ?? Data("[]".utf8))
                }
                if parts.count >= 4 {
                    let sessionID = parts[2].removingPercentEncoding ?? parts[2]
                    let actionParts = parts[3].split(separator: "?", maxSplits: 1).map(String.init)
                    let action = actionParts.first ?? parts[3]
                    let actionQuery = actionParts.count > 1 ? actionParts[1] : ""
                    if agentID == "codex", action == "image-batch", parts.count >= 5,
                       let sessionUUID = UUID(uuidString: sessionID),
                       let batchID = UUID(uuidString: parts[4]) {
                        let batch = CodexAgentAdapter.ImageBatch(sessionID: sessionUUID, batchID: batchID)
                        switch (request.method, parts.count) {
                        case ("GET", 5):
                            return Self.response(status: 200, body: try Self.encoder.encode(batch.uploaded()))
                        case ("GET", 6) where parts[5] == "delivery":
                            return Self.response(status: batch.deliveryStatus(), body: Data("{}".utf8))
                        case ("PUT", 6):
                            let status = try batch.stage(request.body, at: Int(parts[5]) ?? -1)
                            return Self.response(status: status, body: Data("{}".utf8))
                        case ("POST", 5):
                            guard let manifest = try? JSONDecoder().decode(RemoteCodexImageBatch.self, from: request.body) else {
                                return Self.response(status: 400, body: Data("{}".utf8))
                            }
                            let status = try await batch.submit(manifest)
                            if status == 200 {
                                agentMessagesCache["\(agentID)/\(sessionID)"] = nil
                                agentMessagesCache["\(agentID)/\(sessionID)/timeline"] = nil
                            }
                            return Self.response(status: status, body: Data("{}".utf8))
                        default:
                            return Self.response(status: 405, body: Data("{}".utf8))
                        }
                    }
                    let sessions = (try? await agentService.sessions(for: agentID, limit: 1000)) ?? []
                    guard let session = sessions.first(where: { $0.id == sessionID })
                        ?? Self.unlistedSession(agentID: agentID, sessionID: sessionID) else {
                        return Self.response(status: 404, body: Data("{}".utf8))
                    }
                    if action == "activity", request.method == "GET" {
                        let adapter = agentService.adapter(for: agentID)
                        let label: String?
                        if let dsh = adapter as? DSHAgentAdapter {
                            label = dsh.activity(in: session)
                        } else if let codex = adapter as? CodexAgentAdapter {
                            label = codex.activity(in: session)
                        } else {
                            label = nil
                        }
                        let payload = ["activity": label ?? ""]
                        return Self.response(status: 200, body: (try? Self.encoder.encode(payload)) ?? Data("{}".utf8))
                    }
                    if action == "messages", request.method == "GET" {
                        let query = URLComponents(string: "?" + actionQuery)?.queryItems ?? []
                        let timeline = query.contains { $0.name == "timeline" && $0.value == "1" }
                            ? agentService.adapter(for: agentID) as? CodexAgentAdapter : nil
                        let key = "\(agentID)/\(session.id)\(timeline == nil ? "" : "/timeline")"
                        let cached: (items: [RemoteAgentMessage], at: Date)?
                        if let entry = agentMessagesCache[key],
                           Date().timeIntervalSince(entry.at) < 5 {
                            cached = entry
                        } else {
                            let messages: [AgentMessage]?
                            if let timeline {
                                messages = try? timeline.timeline(in: session, limit: 1000)
                            } else {
                                messages = try? await agentService.messages(session, limit: 1000)
                            }
                            guard let messages else {
                                return Self.response(status: 503, body: Data("{}".utf8))
                            }
                            let items = messages.map(Self.remoteMessage)
                            agentMessagesCache[key] = (items, Date())
                            cached = (items, Date())
                            // 每个会话最多留 30 条缓存，避免内存无限增长
                            if agentMessagesCache.count > 30 {
                                let oldest = agentMessagesCache.min { $0.value.at < $1.value.at }?.key
                                if let oldest { agentMessagesCache.removeValue(forKey: oldest) }
                            }
                        }
                        var after = 0
                        for item in actionQuery.split(separator: "&") {
                            let pair = item.split(separator: "=", maxSplits: 1)
                            if pair.count == 2, pair[0] == "after" { after = Int(pair[1]) ?? 0 }
                        }
                        let items = cached?.items ?? []
                        if query.contains(where: { $0.name == "paged" && $0.value == "1" }) {
                            let before = query.first(where: { $0.name == "beforeID" })?.value
                            let afterID = query.first(where: { $0.name == "afterID" })?.value
                            let page = RemoteAgentMessagePage.window(in: items, before: before, after: afterID)
                            return Self.response(status: 200, body: try Self.encoder.encode(page))
                        }
                        let sliced = after > 0 ? Array(items.dropFirst(after)) : items
                        return Self.response(status: 200, body: (try? Self.encoder.encode(sliced)) ?? Data("[]".utf8))
                    }
                    if action == "send-images", request.method == "POST",
                       let codex = agentService.adapter(for: agentID) as? CodexAgentAdapter {
                        guard let body = try? JSONDecoder().decode(RemoteCodexImageMessage.self, from: request.body),
                              !body.images.isEmpty else {
                            return Self.response(status: 400, body: Data("{}".utf8))
                        }
                        guard body.images.count <= RemoteCodexImageMessage.maxImages,
                              body.images.reduce(0, { $0 + $1.count }) <= RemoteCodexImageMessage.maxImageBytes,
                              body.text.utf8.count <= RemoteCodexImageMessage.maxTextBytes else {
                            return Self.response(status: 413, body: Data("{}".utf8))
                        }
                        guard body.images.allSatisfy(CodexAgentAdapter.isValidAttachment) else {
                            return Self.response(status: 415, body: Data("{}".utf8))
                        }
                        agentMessagesCache["\(agentID)/\(session.id)"] = nil
                        agentMessagesCache["\(agentID)/\(session.id)/timeline"] = nil
                        switch try await codex.sendImages(body, to: session) {
                        case .queued: return Self.response(status: 200, body: Data("{}".utf8))
                        case .failed: return Self.response(status: 422, body: Data("{}".utf8))
                        case .unknown: return Self.response(status: 409, body: Data("{}".utf8))
                        }
                    }
                    if action == "send", request.method == "POST" {
                        // 发完立刻让消息缓存失效，下一条拉取能看到新内容
                        agentMessagesCache["\(agentID)/\(session.id)"] = nil
                        agentMessagesCache["\(agentID)/\(session.id)/timeline"] = nil
                        struct SendBody: Decodable { let text: String }
                        guard let body = try? JSONDecoder().decode(SendBody.self, from: request.body),
                              !body.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            return Self.response(status: 400, body: Data("{}".utf8))
                        }
                        do {
                            try await agentService.send(body.text, to: session)
                            return Self.response(status: 200, body: Data("{}".utf8))
                        } catch {
                            return Self.response(status: 409, body: Data("{}".utf8))
                        }
                    }
                }
            }
            return Self.response(status: 404, body: Data("{}".utf8))
        }

        if request.method == "GET", request.path == "/v1/skills" {
            skillsRequestCount += 1
            return Self.response(status: 200, body: (try? Self.encoder.encode(localSkills())) ?? Data("[]".utf8))
        }

        if let clientVersion = request.headers["x-flowcue-version"] {
            Self.lastClientVersion = clientVersion
        }
        switch (request.method, request.path) {
        case ("POST", "/v1/remote/pair/begin"):
            let code = await pairing.beginPairing()
            // 任何途径生成的码都要登记到中继，手机才能用码找到这台 Mac
            await announcePairingCode(code)
            let macKey = await pairing.publicKey
            // 必须与中继注册用的 ID 一致（executorID）；pairing.macID 是
            // 随机身份，用它会让手机把配对请求发到另一个 Durable Object。
            let macID = executorID.uuidString
            let payload: [String: String] = [
                "code": code,
                "macID": macID,
                "publicKey": macKey.base64EncodedString()
            ]
            return Self.response(status: 200, body: try JSONEncoder().encode(payload))

        case ("POST", "/v1/remote/pair/request"):
            struct Body: Decodable {
                let code: String
                let phonePublicKey: String
                let phoneID: String?
                let phoneName: String?
            }
            guard let body = try? JSONDecoder().decode(Body.self, from: request.body),
                  let phoneKey = Data(base64Encoded: body.phonePublicKey) else {
                return Self.response(status: 400, body: Data("{}".utf8))
            }
            do {
                let pairID = try await pairing.request(
                    code: body.code,
                    phonePublicKey: phoneKey,
                    phoneID: body.phoneID,
                    phoneName: body.phoneName
                )
                return Self.response(status: 200, body: try JSONEncoder().encode(["pairID": pairID]))
            } catch {
                let reason = String(describing: error)
                return Self.response(status: 409, body: try JSONEncoder().encode(["error": reason]))
            }

        case ("GET", let path) where path.hasPrefix("/v1/remote/pair/status/"):
            let pairID = String(path.dropFirst("/v1/remote/pair/status/".count))
            let status = await pairing.status(for: pairID) ?? "unknown"
            return Self.response(status: 200, body: try JSONEncoder().encode(["status": status]))

        case ("POST", "/v1/remote/pair/approve"):
            struct Body: Decodable { let pairID: String }
            guard let body = try? JSONDecoder().decode(Body.self, from: request.body) else {
                return Self.response(status: 400, body: Data("{}".utf8))
            }
            _ = try? await pairing.approve(pairID: body.pairID)
            return Self.response(status: 200, body: Data("{}".utf8))

        case ("POST", "/v1/remote/pair/deny"):
            struct Body: Decodable { let pairID: String }
            guard let body = try? JSONDecoder().decode(Body.self, from: request.body) else {
                return Self.response(status: 400, body: Data("{}".utf8))
            }
            await pairing.deny(pairID: body.pairID)
            return Self.response(status: 200, body: Data("{}".utf8))

        case ("POST", "/v1/remote/pair/revoke"):
            struct Body: Decodable { let pairID: String }
            guard let body = try? JSONDecoder().decode(Body.self, from: request.body) else {
                return Self.response(status: 400, body: Data("{}".utf8))
            }
            await pairing.revoke(pairID: body.pairID)
            return Self.response(status: 200, body: Data("{}".utf8))

        case ("GET", "/v1/threads"):
            let snapshots = try await threadSnapshots()
            return Self.response(status: 200, body: try JSONEncoder().encode(snapshots))
        case ("GET", let path) where path.hasPrefix("/v1/dsh/subagents/"):
            let encoded = String(path.dropFirst("/v1/dsh/subagents/".count))
            guard let parentID = encoded.removingPercentEncoding, !parentID.isEmpty else {
                return Self.response(status: 400, body: Data("[]".utf8))
            }
            return Self.response(status: 200, body: try JSONEncoder().encode(dshSessions.subagents(ofParent: parentID)))
        case ("GET", "/v1/dsh/sessions"):
            let sessions = dshSessions.sessions()
            return Self.response(status: 200, body: try JSONEncoder().encode(sessions))
        case ("GET", let path) where path.hasPrefix("/v1/dsh/sessions/") && path.contains("/messages"):
            let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
            let bare = parts.first ?? path
            guard bare.hasSuffix("/messages") else {
                return Self.response(status: 404, body: Data("{}".utf8))
            }
            let encoded = String(bare.dropFirst("/v1/dsh/sessions/".count).dropLast("/messages".count))
            guard let sessionID = encoded.removingPercentEncoding, !sessionID.isEmpty else {
                return Self.response(status: 400, body: Data("[]".utf8))
            }
            var after = 0
            var tail: Int?
            var before: Int?
            var windowLimit = 60
            var paginated = false
            var textOnly = false
            if parts.count > 1 {
                for item in parts[1].split(separator: "&") {
                    let pair = item.split(separator: "=", maxSplits: 1)
                    guard pair.count == 2 else { continue }
                    let key = String(pair[0])
                    let value = Int(pair[1])
                    switch key {
                    case "after": after = max(0, value ?? 0)
                    case "tail": tail = value
                    case "before": before = value
                    case "limit": windowLimit = value ?? 60
                    case "paginated": paginated = value != 0 || String(pair[1]) == "1"
                    case "textOnly": textOnly = value != 0 || String(pair[1]) == "1"
                    default: break
                    }
                }
            }
            // 不能再用默认 limit=100：会话超过 100 条后 count 不再增长，
            // 客户端 after=count 永远取不到新消息。
            let all = dshSessions.messages(sessionID: sessionID, limit: 1000)
            let total = all.count
            if paginated {
                // 初始只取最近 tail 条；after 用绝对总数增量；before 向前翻页。
                // 返回 total/start，客户端才能在不传 offset 的情况下继续分页。
                let requested = min(max(windowLimit, 1), 200)
                var start = 0
                var end = total
                if let value = tail {
                    start = max(0, total - max(value, 1))
                } else if let value = before {
                    end = min(max(value, 0), total)
                    start = max(0, end - requested)
                } else if after > 0 {
                    start = min(after, total)
                }
                var messages = start < end ? Array(all[start..<end]) : []
                if textOnly {
                    messages = messages.map {
                        RemoteConversationMessage(
                            id: $0.id, role: $0.role, text: $0.text,
                            timestamp: $0.timestamp, images: nil
                        )
                    }
                }
                struct Page: Encodable {
                    let messages: [RemoteConversationMessage]
                    let total: Int
                    let start: Int
                }
                return Self.response(status: 200, body: try JSONEncoder().encode(Page(messages: messages, total: total, start: start)))
            }
            let sliced = after > 0 ? Array(all.dropFirst(after)) : all
            return Self.response(status: 200, body: try JSONEncoder().encode(sliced))
        case ("GET", let path) where path.hasPrefix("/v1/dsh/activity/"):
            let encoded = String(path.dropFirst("/v1/dsh/activity/".count))
            guard let sessionID = encoded.removingPercentEncoding, !sessionID.isEmpty else {
                return Self.response(status: 400, body: Data("{}".utf8))
            }
            struct Activity: Encodable {
                let label: String
                let since: Double
            }
            let body: Data
            if let activity = dshSessions.currentActivity(sessionID: sessionID) {
                body = (try? JSONEncoder().encode(Activity(
                    label: activity.label,
                    since: activity.at.timeIntervalSince1970
                ))) ?? Data("{}".utf8)
            } else {
                body = Data("{}".utf8)
            }
            return Self.response(status: 200, body: body)
        case ("GET", "/v1/dsh/questions"):
            guard dshBridge.isConfigured else {
                return Self.response(status: 200, body: Data("[]".utf8))
            }
            let questions = (try? await dshBridge.questions()) ?? []
            return Self.response(status: 200, body: (try? JSONEncoder().encode(questions)) ?? Data("[]".utf8))
        case ("POST", "/v1/dsh/answer"):
            struct Payload: Decodable {
                let id: String
                let answers: [DSHQuestionAnswer.Item]
            }
            guard let payload = try? JSONDecoder().decode(Payload.self, from: request.body) else {
                return Self.response(status: 400, body: Data("{}".utf8))
            }
            do {
                try await dshBridge.answer(DSHQuestionAnswer(id: payload.id, answers: payload.answers))
                return Self.response(status: 200, body: Data("{\"ok\":true}".utf8))
            } catch {
                return Self.response(status: 409, body: Data("{}".utf8))
            }
        case ("POST", "/v1/approvals"):
            struct Create: Decodable {
                let agent: String?
                let sessionId: String?
                let title: String
                let detail: String?
            }
            guard let payload = try? JSONDecoder().decode(Create.self, from: request.body),
                  !payload.title.isEmpty else {
                return Self.response(status: 400, body: Data("{}".utf8))
            }
            pruneExternalApprovals()
            let id = UUID().uuidString
            externalApprovals.append(ExternalApproval(
                id: id,
                agent: payload.agent ?? "claude",
                sessionId: payload.sessionId,
                title: payload.title,
                detail: payload.detail,
                createdAt: Date(),
                status: "pending"
            ))
            if let data = try? JSONEncoder().encode(["id": id]) {
                return Self.response(status: 200, body: data)
            }
            return Self.response(status: 500, body: Data("{}".utf8))

        case ("GET", let path) where path.hasPrefix("/v1/approvals/"):
            pruneExternalApprovals()
            let id = String(path.dropFirst("/v1/approvals/".count))
            guard let item = externalApprovals.first(where: { $0.id == id }) else {
                return Self.response(status: 404, body: Data("{}".utf8))
            }
            return Self.response(status: 200, body: (try? JSONEncoder().encode(["status": item.status])) ?? Data("{}".utf8))

        case ("POST", let path) where path.hasPrefix("/v1/approvals/") && path.hasSuffix("/decide"):
            pruneExternalApprovals()
            let id = String(path.dropFirst("/v1/approvals/".count).dropLast("/decide".count))
            struct Decide: Decodable { let decision: String }
            guard let payload = try? JSONDecoder().decode(Decide.self, from: request.body),
                  let index = externalApprovals.firstIndex(where: { $0.id == id }) else {
                return Self.response(status: 404, body: Data("{}".utf8))
            }
            return externalApprovalResponse(index: index, decision: payload.decision)

        case ("GET", "/v1/dsh/approvals"):
            struct Response: Encodable {
                let available: Bool
                let pending: [DSHRemoteApproval]
            }
            // 外部通道（Claude hooks 等）的待审也并进来，手机端一套 UI 处理。
            pruneExternalApprovals()
            let external = externalApprovals
                .filter { $0.status == "pending" }
                .map { item in
                    DSHRemoteApproval(
                        id: item.id,
                        sessionId: item.sessionId,
                        toolName: item.agent,
                        callId: nil,
                        reason: item.title,
                        // 标题 + 参数一起给手机，否则卡片上只有一个 JSON 片段
                        displayReason: item.detail.map { "\(item.title)\n\($0)" } ?? item.title,
                        createdAt: ISO8601DateFormatter().string(from: item.createdAt),
                        agentID: item.agent
                    )
                }
            guard dshBridge.isConfigured else {
                return Self.response(status: 200, body: try JSONEncoder().encode(Response(available: !external.isEmpty, pending: external)))
            }
            do {
                // 这是 iPhone 发起的轮询，只有它能代表「手机在线」；
                // 桥接靠这个标记决定要不要扣住桌面审批卡。
                let approvals = try await dshBridge.pending(source: "phone")
                return Self.response(status: 200, body: try JSONEncoder().encode(Response(available: true, pending: approvals + external)))
            } catch {
                return Self.response(status: 200, body: try JSONEncoder().encode(Response(available: true, pending: external)))
            }
        case ("POST", "/v1/dsh/send"):
            let message = try JSONDecoder().decode(DSHRemoteMessage.self, from: request.body)
            if let requestID = message.requestID {
                dshSendResponses = dshSendResponses.filter { Date().timeIntervalSince($0.value) < 600 }
                if dshSendResponses[requestID] != nil {
                    NSLog("[FlowCue Remote] idempotent DSH replay id=%@", requestID)
                    return Self.response(status: 200, body: Data("{}".utf8))
                }
            }
            do {
                try await dshBridge.send(sessionID: message.sessionId, text: message.text, images: message.images ?? [])
                if let requestID = message.requestID {
                    dshSendResponses[requestID] = Date()
                }
                return Self.response(status: 200, body: Data("{}".utf8))
            } catch {
                return Self.response(status: 409, body: Data("{}".utf8))
            }
        case ("POST", "/v1/dsh/decide"):
            let decision = try JSONDecoder().decode(DSHRemoteDecision.self, from: request.body)
            // 外部通道（Claude hooks）的审批也走这个入口，手机端不必区分来源。
            if let index = externalApprovals.firstIndex(where: { $0.id == decision.id }) {
                return externalApprovalResponse(index: index, decision: decision.decision)
            }
            do {
                try await dshBridge.decide(id: decision.id, decision: decision.decision)
                return Self.response(status: 200, body: Data("{}".utf8))
            } catch {
                return Self.response(status: 409, body: Data("{}".utf8))
            }
        case ("POST", "/v1/ideas"):
            guard let store else {
                return Self.response(status: 503, body: Data("{}".utf8))
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let idea = try? decoder.decode(RemoteIdea.self, from: request.body),
                  store.upsertRemoteIdea(idea) else {
                return Self.response(status: 422, body: Data("{}".utf8))
            }
            return Self.response(status: 200, body: Data("{}".utf8))
        case ("GET", "/v1/ideas"):
            guard let store else {
                return Self.response(status: 503, body: Data("{}".utf8))
            }
            let ideas = store.syncSnapshot()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return Self.response(status: 200, body: (try? encoder.encode(ideas)) ?? Data("[]".utf8))
        case ("POST", "/v1/ideas/delete"):
            guard let store else {
                return Self.response(status: 503, body: Data("{}".utf8))
            }
            struct DeleteRequest: Decodable { let id: UUID }
            guard let payload = try? JSONDecoder().decode(DeleteRequest.self, from: request.body) else {
                return Self.response(status: 400, body: Data("{}".utf8))
            }
            _ = store.delete(payload.id)
            return Self.response(status: 200, body: Data("{}".utf8))
        case ("POST", "/v1/push/token"):
            // 手机的 APNs device token。Mac 用它直接向苹果推送，不需要服务端。
            struct PushToken: Decodable {
                let token: String
                let environment: String?
                let diagnostics: [String: Int]?
            }
            guard let report = try? JSONDecoder().decode(PushToken.self, from: request.body),
                  report.token.count >= 32 else {
                return Self.response(status: 400, body: Data("{}".utf8))
            }
            UserDefaults.standard.set(report.token, forKey: "FlowCue.pushDeviceToken")
            if let environment = report.environment {
                UserDefaults.standard.set(environment, forKey: "FlowCue.pushEnvironment")
            }
            // 手机的实时通知设置：没声音时先看这几项。
            if let diagnostics = report.diagnostics {
                for (key, value) in diagnostics {
                    UserDefaults.standard.set(value, forKey: "FlowCue.pushDiag.\(key)")
                }
            }
            return Self.response(status: 200, body: Data("{}".utf8))
        case ("POST", "/v1/pro/expiry"):
            struct Report: Decodable { let expiry: String? }
            guard let report = try? JSONDecoder().decode(Report.self, from: request.body) else {
                return Self.response(status: 400, body: Data("{}".utf8))
            }
            if let raw = report.expiry {
                guard let date = ISO8601DateFormatter().date(from: raw) else {
                    return Self.response(status: 400, body: Data("{}".utf8))
                }
                ProEntitlement.publish(expiry: date)
            } else {
                ProEntitlement.publish(expiry: nil)
            }
            return Self.response(status: 200, body: Data("{}".utf8))
        case ("GET", let path) where path.hasPrefix("/v1/threads/") && path.hasSuffix("/messages"):
            let encoded = String(path.dropFirst("/v1/threads/".count).dropLast("/messages".count))
            guard let threadID = encoded.removingPercentEncoding, !threadID.isEmpty else {
                return Self.response(status: 400, body: Data("[]".utf8))
            }
            let messages = reader.messages(threadID: threadID)
            return Self.response(status: 200, body: try JSONEncoder().encode(messages))
        case ("POST", "/v1/send"):
            let command = try JSONDecoder().decode(RemoteCommand.self, from: request.body)
            let state = try await executor.execute(command)
            let reply = reader.latestAssistantText(threadID: command.threadID, after: command.createdAt)
            return Self.response(status: 200, body: try JSONEncoder().encode(RemoteCommandResult(id: command.id, state: state, reply: reply)))
        default:
            return Self.response(status: 404, body: Data("{}".utf8))
        }
    }

    /// `thread/list` 用 `useStateDbOnly`，CLI 或 `codex exec` 建的线程常常不在
    /// 列表里，但 `thread/read` 仍能读。id 合法就先合成一个会话，避免手机
    /// 只因为「列表里没有」就拿到 404，历史、活动与发送跟着一起失败。
    static func unlistedSession(agentID: String, sessionID: String) -> AgentSession? {
        guard agentID == "codex", UUID(uuidString: sessionID) != nil else { return nil }
        return AgentSession(id: sessionID, agentID: agentID, title: sessionID,
                            updatedAt: Date(timeIntervalSince1970: 0),
                            projectPath: nil, messageCount: nil, locator: sessionID)
    }

    private static func response(status: Int, body: Data) -> Data {
        let reason = status == 200 ? "OK" : status == 401 ? "Unauthorized" : status == 404 ? "Not Found" : "Error"
        var data = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        data.append(body)
        return data
    }
}

private struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

@MainActor
private final class HTTPConnection {
    private let connection: NWConnection
    private let onRequest: (HTTPRequest) -> Void
    private var buffer = Data()
    private var started = false

    init(connection: NWConnection, onRequest: @escaping (HTTPRequest) -> Void) {
        self.connection = connection
        self.onRequest = onRequest
    }

    func start() {
        guard !started else { return }
        started = true
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .ready = state { self.receive() }
            }
        }
        connection.start(queue: .main)
    }

    func cancel() {
        connection.cancel()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let data { self.buffer.append(data) }
                if let request = self.parseIfComplete() {
                    self.onRequest(request)
                    return
                }
                if isComplete || error != nil {
                    self.connection.cancel()
                    return
                }
                self.receive()
            }
        }
    }

    private func parseIfComplete() -> HTTPRequest? {
        guard let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerData = buffer[..<headerRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        // 保留 query：DSH 消息增量拉取用 ?after=N；之前在这里被截掉，
        // 局域网模式会退化成每 3 秒拉完整历史。
        let path = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerRange.upperBound
        guard buffer.count >= bodyStart + contentLength else { return nil }
        let body = buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
        return HTTPRequest(method: method, path: path, headers: headers, body: body)
    }
}
