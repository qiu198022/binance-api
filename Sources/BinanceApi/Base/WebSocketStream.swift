//
//  WebSocketStream.swift
//  binance-api
//
//  行情流 WebSocket 基类：统一连接监管、断线重连、静默检测与有序消息处理。
//

import Foundation
import CombineWebSocket
import CombineX
import LoggingKit
import NIOLockedValue

/// 单条行情流 WebSocket 的基类。
///
/// 原先每个行情类（BookTiker / MarkPrice / OrderBook / AggTrade / Trade）都各写一份
/// 「Timer 巡检 + 打日志」的逻辑，但都停在只打日志、不处置，而且都踩了同一批坑。
/// 这个基类把正确做法收敛到一处：
///
/// **1. 底层库的自动重连不可用，一律关掉、由本类接管。**
/// `CombineWebSocket` 的 `didClose` 会无条件调用 `reConnectDelay()`，而后者用的是 C 的阻塞
/// `sleep()`（跑在只有 2 条线程的 NIO EventLoopGroup 上），既无退避也无次数上限，还分不清
/// 「主动关闭」与「意外断开」——主动 `close()` 之后 1 秒又被自动拉起来。所以这里把
/// `isAutoReconnect` 恒置为 `false`，重连完全交给本类的监管循环：单一所有者、指数退避、
/// 用 `Task.sleep` 不占线程。
///
/// **2. 半开连接（half-open）只能靠静默检测发现。**
/// 底层库有 3 分钟自动 ping，但**没有 pong 超时判定**，所以 TCP 还活着、服务端已经不推数据
/// 的情况下，连接会一直被当成正常。这里用 `silenceTimeout` 做看门狗：超时即强制重连。
///
/// **3. 币安服务端 24 小时会强制断开连接。**
/// 官方 Python SDK 的做法是每条连接建立时就排一个 23 小时后的主动重连
/// （`binance_common/websocket.py` 里的 `schedule_reconnect(..., 23 * 3600)`），抢在服务端
/// 踢人之前完成切换，避免踢人瞬间出现数据缺口。这里对齐该行为。
///
/// 另外，所有周期任务都用 `Task.sleep` 而不是 `Timer` + `RunLoop.main`：服务端/命令行进程的
/// main runloop 往往不 run，`Timer` 一次都不会触发——也就是说原先那套「1 秒巡检」在服务端
/// 其实从未生效过。
open class WebSocketStream: @unchecked Sendable {

    // MARK: - 配置

    /// 流的名字，仅用于日志定位
    public let name: String

    /// 连接地址
    public let url: URL?

    /// 多久没收到任何消息就判定连接已死并强制重连（秒）。传 nil 关闭该检测。
    ///
    /// 这是**连接存活**的阈值，不是**数据新鲜度**的阈值，所以要给得宽松些，避免冷门交易对
    /// 正常的稀疏推送被误判成断线、引发重连抖动。策略侧若需要更严格的新鲜度判断，
    /// 请自己读 `lastMessageAt` 按自己的阈值决定，不要靠调小这个值来实现。
    ///
    /// 用户数据流必须传 nil：账户没有任何活动时服务端本就一条消息都不推，
    /// 用静默时间判断存活会造成无谓的反复重连。
    public let silenceTimeout: TimeInterval?

    /// 单条连接的最大存活时间，到点主动重连，抢在币安 24h 强制断开之前完成切换
    public let maxConnectionLifetime: TimeInterval

    /// 发起连接后等待握手完成的时间上限。
    /// 底层库把 `WebSocket.connect` 的错误吞在 `Task` 里，既不抛出也不触发 `onClosePublisher`，
    /// 连接失败时没有任何信号，只能靠这个超时发现。
    private let connectTimeout: TimeInterval = 15

    /// 已连接状态下的巡检间隔
    private let tickInterval: TimeInterval = 1

    /// 重连退避上限
    private let maxBackoff: TimeInterval = 30

    // MARK: - 对外状态

    /// websocket 连接
    public let ws = WebSocket()

    /// 复用的解码器。
    /// 消息处理是串行的（见 `handle(data:)`），所以共享一个实例是安全的，
    /// 不必像原先那样每条消息都新建一个 `JSONDecoder`。
    public let decoder = JSONDecoder()

    /// 当前是否已连接
    public var isConnected: Bool { ws.state == .connected }

    /// 最后一次收到消息的时间。供策略侧自行判断数据新鲜度。
    public var lastMessageAt: Date? { stateBox.withLockedValue { $0.lastMessageAt } }

    /// 累计重连次数，便于观察连接质量
    public var reconnectCount: Int { stateBox.withLockedValue { $0.reconnectCount } }

    // MARK: - 内部状态

    private struct State: Sendable {
        var lastMessageAt: Date?
        var connectedAt: Date?
        var isRunning = false
        var isStopped = false
        var reconnectCount = 0
    }

    private let stateBox = NIOLockedValueBox(State())

    private var subscriptions = Set<AnyCancellable>()

    private var isStopped: Bool { stateBox.withLockedValue { $0.isStopped } }

    // MARK: - 生命周期

    /// - Parameters:
    ///   - name: 日志用的流名字
    ///   - url: 固定连接地址。地址需要每次连接前动态获取（如 listenKey 流）时传 nil 并重写 `resolveURL()`
    ///   - silenceTimeout: 多久没消息判定连接已死，传 nil 关闭该检测，见属性说明
    ///   - maxConnectionLifetime: 连接最大存活时间，默认 23 小时
    public init(name: String,
                url: URL?,
                silenceTimeout: TimeInterval? = 60,
                maxConnectionLifetime: TimeInterval = 23 * 60 * 60) {
        self.name = name
        self.url = url
        self.silenceTimeout = silenceTimeout
        self.maxConnectionLifetime = maxConnectionLifetime
    }

    /// 启动连接与监管循环。子类应在自身 `init` 的最后调用。
    /// 重复调用无效果（一个实例只跑一条监管循环）。
    public func start() {
        let alreadyRunning = stateBox.withLockedValue { state -> Bool in
            if state.isRunning { return true }
            state.isRunning = true
            state.isStopped = false
            return false
        }
        guard !alreadyRunning else {
            logInfo("[\(name)] 监管循环已在运行，忽略重复 start")
            return
        }
        bind()
        Task { [weak self] in
            await self?.supervise()
        }
    }

    /// 停止并释放连接，停止后不再重连。
    public func stop() async {
        stateBox.withLockedValue {
            $0.isStopped = true
            $0.isRunning = false
        }
        subscriptions.removeAll()
        await forceClose()
        logInfo("[\(name)] 已停止")
    }

    deinit {
        // deinit 里不能 await，所以只置停止位并把关闭动作丢给一个不捕获 self 的 Task。
        stateBox.withLockedValue { $0.isStopped = true }
        subscriptions.removeAll()
        let ws = self.ws
        ws.isAutoReconnect = false
        Task { try? await ws.close() }
    }

    // MARK: - 子类扩展点

    /// 返回本次连接要用的地址。默认返回 `init` 传入的 `url`。
    ///
    /// 用户数据流需要重写：listenKey 每次重连都要重新申请，把地址写死在 `init` 里
    /// 会导致重连时复用已经失效的 key。
    open func resolveURL() async -> URL? { url }

    /// 收到一条消息。**在 NIO 事件循环线程上同步调用，因此严格保序。**
    ///
    /// 原先各处的写法是 `Task { try processData(data) }`：每条消息新建一个 `Task`，既丢弃了
    /// `try` 抛出的错误，又不保证执行顺序——对增量深度这种必须按序应用的流是致命的。
    /// 这里改成同步派发，顺序由事件循环保证。
    ///
    /// 因为占用的是该连接的读取线程，实现里不要做阻塞或耗时操作；需要发网络请求请另起 `Task`。
    open func handle(data: Data) {}

    /// 连接建立完成（首次连接与每次重连成功后都会调用）。
    /// 子类可在此重置状态、重新拉取快照（增量深度必须在这里重新对齐）。
    open func didConnect() {}

    /// 本类即将主动断开连接（静默超时、连接寿命到期或 `requestReconnect`）。
    /// 子类可在此把数据标记为不可用，避免策略继续使用过期数据。
    open func willDisconnect(reason: String) {}

    /// 请求立刻断开并重连。用于只有子类才知道的失效信号，
    /// 例如收到 `listenKeyExpired` / `serverShutdown` 事件，或 listenKey 续期失败。
    ///
    /// 这里只负责关闭连接，重连仍然由监管循环发起（下一次巡检最多 1s 内感知），
    /// 保持「连接只有一个所有者」的约束，避免并发重连。
    public func requestReconnect(reason: String) {
        guard !isStopped else { return }
        logInfo("[\(name)] 请求重连：\(reason)")
        willDisconnect(reason: reason)
        let ws = self.ws
        ws.isAutoReconnect = false
        Task { try? await ws.close() }
    }

    // MARK: - 工具

    /// 解码并在失败时记日志。
    /// 一定要记日志而不是静默返回 nil：币安改推送结构时（如 2026-03 升级移除 aggTrade 的 `M` 字段）
    /// 行情会被整条丢弃，没有日志就无从排查。
    public func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            logError("[\(name)] 解码 \(T.self) 失败：\(error)，原始数据：\(String(data: data, encoding: .utf8) ?? "")")
            return nil
        }
    }

    // MARK: - 私有实现

    private func bind() {
        ws.onDataPublisher
            .sink { [weak self] data in
                guard let self else { return }
                let now = Date()
                self.stateBox.withLockedValue { $0.lastMessageAt = now }
                // 同步派发，保证顺序
                self.handle(data: data)
            }
            .store(in: &subscriptions)
    }

    /// 监管循环：连接的唯一所有者。
    /// 只有这一处会调用 `ws.open()`，因此不存在并发重连，也就不会有重连风暴。
    private func supervise() async {
        var attempt = 0

        while !isStopped {
            if ws.state != .connected {
                if attempt > 0 {
                    let delay = backoff(attempt: attempt)
                    logInfo("[\(name)] 第 \(attempt) 次重连，\(String(format: "%.1f", delay))s 后重试")
                    await sleep(delay)
                    if isStopped { break }
                }
                attempt += 1
                guard await connect() else {
                    // 地址拿不到（例如 listenKey 申请失败），退避后重试
                    continue
                }
                if await waitUntilConnected() {
                    let now = Date()
                    let count = stateBox.withLockedValue { state -> Int in
                        // connectedAt 非空说明之前连上过，这次属于重连
                        if state.connectedAt != nil { state.reconnectCount += 1 }
                        state.connectedAt = now
                        // 清空「最后消息时间」，让静默检测从本次连接建立的时刻重新起算
                        state.lastMessageAt = nil
                        return state.reconnectCount
                    }
                    if count > 0 {
                        logInfo("[\(name)] 连接成功（累计重连 \(count) 次）")
                    } else {
                        logInfo("[\(name)] 连接成功：\(ws.url?.absoluteString ?? "")")
                    }
                    attempt = 0
                    didConnect()
                } else {
                    logError("[\(name)] 连接未在 \(Int(connectTimeout))s 内建立，稍后重试")
                    await forceClose()
                }
                continue
            }

            await sleep(tickInterval)
            if isStopped { break }

            if let reason = stalenessReason() {
                logError("[\(name)] \(reason)，主动断开重连")
                willDisconnect(reason: reason)
                await forceClose()
                // 这不是「连不上」，是我们主动切换，所以不进退避，下一轮立刻重连
                attempt = 0
            }
        }

        await forceClose()
        logInfo("[\(name)] 监管循环已退出")
    }

    /// 判断连接是否已经不可用，返回原因；正常则返回 nil
    private func stalenessReason() -> String? {
        let (lastMessageAt, connectedAt) = stateBox.withLockedValue {
            ($0.lastMessageAt, $0.connectedAt)
        }
        let now = Date()

        if let connectedAt, now.timeIntervalSince(connectedAt) >= maxConnectionLifetime {
            return "连接已存活 \(Int(now.timeIntervalSince(connectedAt)))s，达到 \(Int(maxConnectionLifetime))s 上限（币安 24h 会强制断开）"
        }

        // 连上之后迟迟收不到第一条消息也算异常：流名写错、走错分类端点都是这个表现。
        // silenceTimeout 为 nil 表示这条流本来就可能长时间没有推送（用户数据流），不做该判断。
        guard let silenceTimeout else { return nil }
        guard let reference = lastMessageAt ?? connectedAt else { return nil }
        let gap = now.timeIntervalSince(reference)
        guard gap >= silenceTimeout else { return nil }
        if lastMessageAt == nil {
            return "连接建立后 \(Int(gap))s 没收到任何消息（阈值 \(Int(silenceTimeout))s）"
        }
        return "已 \(Int(gap))s 没收到消息（阈值 \(Int(silenceTimeout))s），连接可能已半开"
    }

    @discardableResult
    private func connect() async -> Bool {
        guard let url = await resolveURL() else {
            logError("[\(name)] 未能获得连接地址，无法连接")
            return false
        }
        if isStopped { return false }
        // 关掉库自带的自动重连：它用阻塞 sleep、无退避、且主动 close 也会被它拉起来。
        ws.isAutoReconnect = false
        ws.url = url
        ws.open()
        return true
    }

    private func forceClose() async {
        ws.isAutoReconnect = false
        try? await ws.close()
    }

    private func waitUntilConnected() async -> Bool {
        let deadline = Date().addingTimeInterval(connectTimeout)
        while Date() < deadline {
            if isStopped { return false }
            if ws.state == .connected { return true }
            await sleep(0.2)
        }
        return ws.state == .connected
    }

    /// 指数退避 + 抖动，上限 `maxBackoff`。
    /// 底层库是固定 1s 无上限重试，连不上时会一直打服务端，容易撞上币安的建连频率限制。
    private func backoff(attempt: Int) -> TimeInterval {
        let exponential = min(maxBackoff, pow(2.0, Double(min(attempt, 6))))
        return exponential * Double.random(in: 0.8 ... 1.2)
    }

    private func sleep(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }
}
