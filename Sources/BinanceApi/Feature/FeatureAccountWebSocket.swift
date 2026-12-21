//
//  FeatureAccountWebSocket.swift
//
//
//  Created by zhtut on 2023/7/23.
//

import Foundation
import CombineWebSocket
import CommonUtils
import CombineX
import LoggingKit
import NIOLockedValue

/// 合约账户和订单的 WebSocket
///
/// 流程：
/// 1. 连 ws-fapi（`wss://ws-fapi.binance.com/ws-fapi/v1`），`session.logon` 登录
/// 2. 登录成功后 `userDataStream.start` 获取 listenKey
/// 3. 用 listenKey 连 `wss://fstream.binance.com/private/ws/<listenKey>` 接收事件推送
/// 4. 每 30 分钟 `userDataStream.ping` 续期 listenKey
///
/// ## 修掉的问题
///
/// 1. **请求发出去拿不到响应**：原来只有 `logonId` / `startStreamId` / `accountStatusId` 三个手工
///    字段来认响应，凡是没登记 id 的请求（比如 `order.place`）响应直接被丢弃，下单结果无从得知。
///    现在改成通用的待办表 + `async throws` 请求原语，对齐官方 Python SDK 的
///    `pending_request` + future 机制。
/// 2. **请求永不超时**：官方对每个请求有 20s 超时（`asyncio.wait_for(future, timeout=20)`），
///    原实现没有——响应丢了就永远等下去。现在每个请求都有超时，重连时清空待办表。
/// 3. **`isReconnecting` 会把重连永久卡死**：它只在 `privateWs.onOpenPublisher` 里复位，
///    一旦 private 连接始终连不上，标志位就永远是 true，后续 `listenKeyExpired` 触发的重连
///    全部被跳过，连接再也起不来。现在删掉这个标志，改成单所有者的监管循环，不存在并发重连，
///    也就不需要互斥标志。
/// 4. **登录失败只打日志**：现在握手失败会重连重试。
/// 5. **没有 24h 强制断连的应对**：对齐官方在 23 小时主动重连。
/// 6. 删掉了两个从未真正使用的 `Timer` 字段。
public class FeatureAccountWebSocket: @unchecked Sendable {

    /// 设计成单例，一直存在
    public static let shared = FeatureAccountWebSocket()

    /// ws-fapi 连接（用于登录、start/ping listenKey、下单等请求-响应）
    public let ws = WebSocket()

    /// private 连接（用于接收 ACCOUNT_UPDATE / ORDER_TRADE_UPDATE 等事件推送）
    public let privateWs = WebSocket()

    public var subscriptions = Set<AnyCancellable>()

    // MARK: - 配置

    /// WS API 请求默认超时（对齐官方 SDK 的 20s）
    public static let requestTimeout: TimeInterval = 20

    /// listenKey 续期间隔
    private let keepAliveInterval: TimeInterval = 30 * 60

    /// 单条连接的最大存活时间，到点主动重连，抢在币安 24h 强制断开之前
    private let maxConnectionLifetime: TimeInterval = 23 * 60 * 60

    /// 兜底刷新账户/订单的间隔
    private let refreshInterval: TimeInterval = 10

    /// 监管循环巡检间隔
    private let tickInterval: TimeInterval = 1

    /// 重连退避上限
    private let maxBackoff: TimeInterval = 30

    // MARK: - 状态

    private struct Session: Sendable {
        /// ws-fapi 连接建立时间
        var wsConnectedAt: Date?
        /// private 连接建立时间
        var privateConnectedAt: Date?
        /// 当前 listenKey，nil 表示握手还没完成
        var listenKey: String?
        /// 握手是否正在进行
        var isHandshaking = false
        /// 上一次发起 ws-fapi 连接的时间
        var wsAttemptAt: Date?
        /// ws-fapi 连续失败次数
        var wsAttempt = 0
        /// 上一次发起 private 连接的时间
        var privateAttemptAt: Date?
        /// private 连续失败次数
        var privateAttempt = 0
    }

    private let sessionBox = NIOLockedValueBox(Session())

    /// 是否已成功连接 private 推送流
    public var subscribed: Bool { privateWs.state == .connected }

    /// 当前 listenKey
    public var listenKey: String? { sessionBox.withLockedValue { $0.listenKey } }

    // MARK: - 请求-响应待办表

    /// `[String: Any]` 不是 Sendable，用一个盒子把响应跨隔离域传给等待方。
    /// 内容在收到响应后只读，不存在并发修改。
    private struct JSONPayload: @unchecked Sendable {
        let value: [String: Any]
    }

    /// 一条 WS API 请求的待办项。
    ///
    /// 响应到达和超时可能同时发生，所以必须保证 continuation 只 resume 一次——
    /// `CheckedContinuation` 重复 resume 会直接 fatalError。
    private final class PendingRequest: @unchecked Sendable {
        let method: String
        private let lock = NIOLock()
        private var continuation: CheckedContinuation<JSONPayload, Error>?

        init(method: String, continuation: CheckedContinuation<JSONPayload, Error>) {
            self.method = method
            self.continuation = continuation
        }

        func finish(_ result: Result<JSONPayload, Error>) {
            let pending: CheckedContinuation<JSONPayload, Error>? = lock.withLock {
                let current = continuation
                continuation = nil
                return current
            }
            pending?.resume(with: result)
        }
    }

    private let pendingBox = NIOLockedValueBox([String: PendingRequest]())

    public enum WSAPIError: Error, CustomStringConvertible {
        /// 服务端返回了非 200 的 status
        case server(method: String, status: Int, message: String?)
        /// 超时没等到响应
        case timeout(method: String, seconds: TimeInterval)
        /// 连接不可用
        case notConnected(method: String)

        public var description: String {
            switch self {
            case let .server(method, status, message):
                return "\(method) 失败：status=\(status) msg=\(message ?? "nil")"
            case let .timeout(method, seconds):
                return "\(method) 等待响应超过 \(Int(seconds))s 超时"
            case let .notConnected(method):
                return "\(method) 发送失败：ws-fapi 未连接"
            }
        }
    }

    // MARK: - 生命周期

    public init() {
        logInfo("初始化账户 WebSocket，建立连接并请求兜底数据")

        // 两条连接的重连都由本类的监管循环负责，关掉底层库的自动重连：
        // 它用阻塞 sleep、无退避、且主动 close 之后也会被它拉起来。
        ws.isAutoReconnect = false
        privateWs.isAutoReconnect = false

        addObserver()

        // 先请求到订单和账户数据
        refresh()

        startSupervisor()
        startRefreshTimer()
        startKeepAliveTimer()
    }

    func addObserver() {
        // ws-fapi 收到数据（请求响应）
        ws.onDataPublisher
            .sink { [weak self] data in
                // 同步处理，保证响应与事件的顺序
                self?.processAPIResponse(data)
            }
            .store(in: &subscriptions)

        // private WS 收到数据（事件推送）
        privateWs.onDataPublisher
            .sink { [weak self] data in
                self?.processEventData(data)
            }
            .store(in: &subscriptions)
    }

    // MARK: - 定时任务
    //
    // 全部用 Task.sleep 而不是 Timer + RunLoop.main：服务端/命令行进程的 main runloop
    // 往往不 run，Timer 一次都不会触发。

    private func startRefreshTimer() {
        let interval = UInt64(refreshInterval) * 1_000_000_000
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: interval)
                guard let self else { return }
                self.refresh()
            }
        }
    }

    /// listenKey keepalive（每 30 分钟续期一次）
    private func startKeepAliveTimer() {
        let interval = UInt64(keepAliveInterval) * 1_000_000_000
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: interval)
                guard let self else { return }
                guard self.listenKey != nil, self.ws.state == .connected else { continue }
                do {
                    try await self.pingUserDataStream()
                    logInfo("listenKey 续期成功")
                } catch {
                    // 续期失败说明 key 可能已失效，重新走一遍握手拿新 key
                    logError("userDataStream.ping 续期失败：\(error)，重新握手")
                    self.invalidateSession(reason: "listenKey 续期失败")
                }
            }
        }
    }

    func refresh() {
        Task {
            FeatureOrderManager.shared.refresh()
            FeatureAccountManager.shared.refresh()
        }
    }

    // MARK: - 连接监管
    //
    // 这里是两条连接的唯一所有者：只有监管循环会调用 open()，因此不存在并发重连，
    // 也就不需要原来那个会把重连永久卡死的 isReconnecting 互斥标志。

    private func startSupervisor() {
        Task { [weak self] in
            while true {
                guard let self else { return }
                await self.superviseTick()
                try? await Task.sleep(nanoseconds: UInt64(self.tickInterval) * 1_000_000_000)
            }
        }
    }

    private func superviseTick() async {
        let now = Date()

        // --- ws-fapi ---
        if ws.state != .connected {
            // 连接断了，登录态和 listenKey 都失效了
            clearSessionState()
            let (shouldConnect, attempt) = sessionBox.withLockedValue { session -> (Bool, Int) in
                let delay = backoff(attempt: session.wsAttempt)
                if let last = session.wsAttemptAt, now.timeIntervalSince(last) < delay {
                    return (false, session.wsAttempt)
                }
                session.wsAttemptAt = now
                session.wsAttempt += 1
                return (true, session.wsAttempt)
            }
            if shouldConnect {
                if attempt > 1 {
                    logInfo("ws-fapi 第 \(attempt) 次重连")
                }
                await openWSAPI()
            }
            return
        }

        // 连上了，重置失败计数并记录建立时间
        sessionBox.withLockedValue { session in
            session.wsAttempt = 0
            if session.wsConnectedAt == nil { session.wsConnectedAt = now }
        }

        // 23 小时主动重连，抢在币安强制断开之前
        if let connectedAt = sessionBox.withLockedValue({ $0.wsConnectedAt }),
           now.timeIntervalSince(connectedAt) >= maxConnectionLifetime {
            logInfo("ws-fapi 连接已存活 23 小时，主动重连")
            await reopenInternal(reason: "连接寿命到期")
            return
        }

        // --- 握手：session.logon + userDataStream.start ---
        let needHandshake = sessionBox.withLockedValue { session -> Bool in
            guard session.listenKey == nil, !session.isHandshaking else { return false }
            session.isHandshaking = true
            return true
        }
        if needHandshake {
            await handshake()
            return
        }

        // --- private 推送流 ---
        guard let listenKey = sessionBox.withLockedValue({ $0.listenKey }) else { return }

        if privateWs.state != .connected {
            sessionBox.withLockedValue { $0.privateConnectedAt = nil }
            let (shouldConnect, attempt) = sessionBox.withLockedValue { session -> (Bool, Int) in
                let delay = backoff(attempt: session.privateAttempt)
                if let last = session.privateAttemptAt, now.timeIntervalSince(last) < delay {
                    return (false, session.privateAttempt)
                }
                session.privateAttemptAt = now
                session.privateAttempt += 1
                return (true, session.privateAttempt)
            }
            if shouldConnect {
                if attempt > 3 {
                    // private 反复连不上，很可能 listenKey 已经废了，重新握手换一个
                    logError("private WS 连续 \(attempt) 次连不上，重新握手换 listenKey")
                    invalidateSession(reason: "private 反复连接失败")
                    return
                }
                logInfo("开始连接 private WS（第 \(attempt) 次）")
                await connectPrivateStream(listenKey: listenKey)
            }
            return
        }

        sessionBox.withLockedValue { session in
            session.privateAttempt = 0
            if session.privateConnectedAt == nil {
                session.privateConnectedAt = now
                logInfo("private WS 连接成功，开始接收账户/订单推送")
                // 断线期间的账户变动没有推送，用接口对齐一次
                self.refresh()
            }
        }

        if let connectedAt = sessionBox.withLockedValue({ $0.privateConnectedAt }),
           now.timeIntervalSince(connectedAt) >= maxConnectionLifetime {
            logInfo("private WS 已存活 23 小时，主动重连")
            privateWs.isAutoReconnect = false
            try? await privateWs.close()
        }
    }

    /// 登录并申请 listenKey
    private func handshake() async {
        defer { sessionBox.withLockedValue { $0.isHandshaking = false } }
        do {
            logInfo("ws-fapi 已连接，开始 session.logon")
            try await login()
            logInfo("session.logon 成功，开始 userDataStream.start")
            let key = try await startUserDataStream()
            sessionBox.withLockedValue { session in
                session.listenKey = key
                session.privateAttempt = 0
                session.privateAttemptAt = nil
            }
            logInfo("userDataStream.start 成功，获取到 listenKey")
        } catch {
            logError("ws-fapi 握手失败：\(error)，断开重连后重试")
            // 断开 ws-fapi，让监管循环带退避重来；否则在同一条连接上反复失败没有意义
            ws.isAutoReconnect = false
            try? await ws.close()
        }
    }

    private func openWSAPI() async {
        let url = APIConfig.shared.feature.wsAPIBaseURL
        logInfo("开始连接 ws-fapi：\(url)")
        failAllPending(with: WSAPIError.notConnected(method: "*"))
        ws.isAutoReconnect = false
        ws.url = URL(string: url)
        ws.open()
    }

    /// 用 listenKey 连接 private 推送流
    private func connectPrivateStream(listenKey: String) async {
        let url = "\(APIConfig.shared.feature.wsPrivateBaseURL)/\(listenKey)"
        // listenKey 等价于临时账户凭证，不落日志
        logInfo("开始连接 private WS：\(APIConfig.shared.feature.wsPrivateBaseURL)/<listenKey>")
        privateWs.isAutoReconnect = false
        try? await privateWs.close()
        privateWs.url = URL(string: url)
        privateWs.open()
    }

    /// 清掉登录态（ws-fapi 断开时调用）
    private func clearSessionState() {
        let hadKey = sessionBox.withLockedValue { session -> Bool in
            let had = session.listenKey != nil
            session.listenKey = nil
            session.wsConnectedAt = nil
            return had
        }
        if hadKey {
            // 待办请求全部失败掉，避免调用方一直挂着等一个永远不会来的响应
            failAllPending(with: WSAPIError.notConnected(method: "*"))
        }
    }

    /// 让当前会话作废并重新握手（listenKey 失效类信号）
    private func invalidateSession(reason: String) {
        logInfo("会话作废（\(reason)），关闭连接并重新握手")
        sessionBox.withLockedValue { session in
            session.listenKey = nil
            session.privateAttempt = 0
            session.privateAttemptAt = nil
        }
        let ws = self.ws
        let privateWs = self.privateWs
        Task {
            privateWs.isAutoReconnect = false
            try? await privateWs.close()
            ws.isAutoReconnect = false
            try? await ws.close()
        }
    }

    private func reopenInternal(reason: String) async {
        logInfo("WebSocket 重连（\(reason)）：关闭现有连接")
        sessionBox.withLockedValue { session in
            session.listenKey = nil
            session.wsConnectedAt = nil
            session.privateConnectedAt = nil
        }
        failAllPending(with: WSAPIError.notConnected(method: "*"))
        privateWs.isAutoReconnect = false
        ws.isAutoReconnect = false
        try? await privateWs.close()
        try? await ws.close()
        // 监管循环会在下一次巡检里重新连接
    }

    /// 重连。只负责关闭连接，重连由监管循环发起，保持「连接只有一个所有者」。
    public func reopen() {
        Task { [weak self] in
            await self?.reopenInternal(reason: "外部请求")
        }
    }

    /// 兼容旧接口：连接由监管循环自动建立，这里只做一次立即巡检
    public func open() {
        Task { [weak self] in
            await self?.superviseTick()
        }
    }

    /// 指数退避 + 抖动。底层库是固定 1s 无上限重试，容易撞上币安的建连频率限制。
    private func backoff(attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return 0 }
        let exponential = min(maxBackoff, pow(2.0, Double(min(attempt, 6))))
        return exponential * Double.random(in: 0.8 ... 1.2)
    }

    // MARK: - ws-fapi 响应处理

    /// 处理 ws-fapi 上的请求-响应与事件
    func processAPIResponse(_ data: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            logError("ws-fapi 响应不是 JSON 对象：\(String(data: data, encoding: .utf8) ?? "")")
            return
        }

        if let id = json["id"] as? String {
            guard let pending = pendingBox.withLockedValue({ $0.removeValue(forKey: id) }) else {
                // 超时之后才到的响应会走到这里，属于正常情况
                logInfo("收到无人等待的 ws-fapi 响应 id=\(id)")
                return
            }
            let status = json["status"] as? Int ?? 0
            if status == 200 {
                pending.finish(.success(JSONPayload(value: json)))
            } else {
                let message = (json["error"] as? [String: Any])?["msg"] as? String
                pending.finish(.failure(WSAPIError.server(method: pending.method,
                                                          status: status,
                                                          message: message)))
            }
            return
        }

        // 没有 id 的是事件类消息
        if let e = json.string(for: "e") {
            switch e {
            case "serverShutdown":
                // 官方 SDK 收到这个事件会主动重连（binance_common/websocket.py）
                logInfo("ws-fapi 收到 serverShutdown，主动重连")
                invalidateSession(reason: "serverShutdown")
            case "listenKeyExpired":
                logInfo("listenKey 已过期，重新握手")
                invalidateSession(reason: "listenKeyExpired")
            default:
                logInfo("ws-fapi 收到未处理事件 e=\(e)")
            }
        }
    }

    // MARK: - private WS 事件推送处理

    /// 处理 private WS 上的事件推送
    func processEventData(_ data: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            logError("private WS 消息不是 JSON 对象：\(String(data: data, encoding: .utf8) ?? "")")
            return
        }
        guard let e = json.string(for: "e") else {
            logInfo("private WS 收到无 e 字段的消息")
            return
        }
        do {
            try handleEvent(e, json: json, data: data)
        } catch {
            logError("private WS 处理事件 \(e) 失败：\(error)，原始数据：\(String(data: data, encoding: .utf8) ?? "")")
        }
    }

    /// 处理事件推送
    private func handleEvent(_ e: String, json: [String: Any], data: Data) throws {
        switch e {
        case FeatureAccountUpdate.key:
            let update = try JSONDecoder().decode(FeatureAccountUpdate.self, from: data)
            logInfo("收到账户更新：资产变动 \(update.a.B.count) 项，持仓变动 \(update.a.P.count) 项")
            didReceiveAccountUpdate(update)
        case FeatureTradeOrderUpdate.key:
            let update = try JSONDecoder().decode(FeatureTradeOrderUpdate.self, from: data)
            logInfo("收到订单更新：\(update.o.c) \(update.o.S) \(update.o.X) price=\(update.o.p)")
            didReceiveOrderUpdate(update)
        case "listenKeyExpired":
            logInfo("listenKey 已过期，重新握手")
            invalidateSession(reason: "listenKeyExpired")
        default:
            logInfo("private WS 收到未知事件 e=\(e)")
        }
    }

    /// Payload: 账户更新
    public func didReceiveAccountUpdate(_ update: FeatureAccountUpdate) {
        FeatureAccountManager.shared.updateWith(update)
    }

    /// Payload: 订单更新
    public func didReceiveOrderUpdate(_ report: FeatureTradeOrderUpdate) {
        FeatureOrderManager.shared.updateWith(report)
    }

    // MARK: - WebSocket API 请求原语

    /// 在 ws-fapi 上发一个请求并等待对应 id 的响应。
    ///
    /// 这是所有 WS API 调用的统一入口：自动生成 id、登记待办、按 id 匹配响应、超时失败。
    /// 对齐官方 Python SDK 的 `pending_request` + `asyncio.wait_for(future, timeout=20)`。
    ///
    /// - Returns: 完整响应 JSON（含 `status` / `result` / `rateLimits`）
    @discardableResult
    public func request(method: String,
                        params: [String: Any]? = nil,
                        timeout: TimeInterval = FeatureAccountWebSocket.requestTimeout) async throws -> [String: Any] {
        guard ws.state == .connected else {
            throw WSAPIError.notConnected(method: method)
        }

        let id = UUID().uuidString
        var body: [String: Any] = ["id": id, "method": method]
        if let params {
            body["params"] = params
        }

        let jsonData = try JSONSerialization.data(withJSONObject: body)
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw WSAPIError.notConnected(method: method)
        }

        let payload: JSONPayload = try await withCheckedThrowingContinuation { continuation in
            let pending = PendingRequest(method: method, continuation: continuation)
            pendingBox.withLockedValue { $0[id] = pending }

            // 超时兜底：响应可能永远不来（连接半开、服务端丢弃），
            // 没有这个的话调用方会一直挂着。
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self else { return }
                if let timedOut = self.pendingBox.withLockedValue({ $0.removeValue(forKey: id) }) {
                    timedOut.finish(.failure(WSAPIError.timeout(method: method, seconds: timeout)))
                }
            }

            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.ws.send(jsonString)
                } catch {
                    if let failed = self.pendingBox.withLockedValue({ $0.removeValue(forKey: id) }) {
                        failed.finish(.failure(error))
                    }
                }
            }
        }

        return payload.value
    }

    /// 让所有待办请求失败。连接断开/重连时必须调用，避免调用方无限等待。
    /// 官方在 `reconnect()` 里同样会 `pending_request.clear()`。
    private func failAllPending(with error: Error) {
        let pendings = pendingBox.withLockedValue { table -> [PendingRequest] in
            let all = Array(table.values)
            table.removeAll()
            return all
        }
        guard !pendings.isEmpty else { return }
        logInfo("连接变更，作废 \(pendings.count) 个待办请求")
        for pending in pendings {
            pending.finish(.failure(error))
        }
    }

    // MARK: - 具体接口

    /// 登录（session.logon，使用 Ed25519 key 签名）
    public func login() async throws {
        let apiKey = try APIConfig.shared.requireWSAPIKey()
        let timestamp = Int(Date().timeIntervalSince1970 * 1000.0)
        let payload = "apiKey=\(apiKey)&timestamp=\(timestamp)"
        let signature = try APIConfig.shared.createWSSignature(payload: payload)
        let params: [String: Any] = [
            "apiKey": apiKey,
            "timestamp": timestamp,
            "signature": signature
        ]
        try await request(method: "session.logon", params: params)
    }

    /// 启动用户数据流（userDataStream.start），返回 listenKey
    @discardableResult
    public func startUserDataStream() async throws -> String {
        let response = try await request(method: "userDataStream.start")
        guard let result = response["result"] as? [String: Any],
              let key = result.string(for: "listenKey") else {
            throw WSAPIError.server(method: "userDataStream.start",
                                    status: 200,
                                    message: "响应里没有 listenKey")
        }
        return key
    }

    /// 续期 listenKey（userDataStream.ping）
    public func pingUserDataStream() async throws {
        try await request(method: "userDataStream.ping")
    }

    /// 查询账户信息（v2/account.status）
    @discardableResult
    public func requestAccountStatus() async throws -> [String: Any] {
        try await request(method: "v2/account.status")
    }
}
