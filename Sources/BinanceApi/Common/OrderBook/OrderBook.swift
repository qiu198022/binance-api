//
//  OrderBook.swift
//  binance-api
//
//  Created by tutuzhou on 2025/9/23.
//

import Foundation
import CommonUtils
import LoggingKit
import CombineX
import NIOLockedValue

/// 盘口价格
public struct OrderBookPrice: Sendable {
    /// 价格
    public var p: Decimal = 0
    /// 数量
    public var v: Decimal = 0

    public init(p: Decimal, v: Decimal) {
        self.p = p
        self.v = v
    }

    public init(array: [String]) {
        if array.count > 0, let p = Decimal(string: array[0]) {
            self.p = p
        }
        if array.count > 1, let v = Decimal(string: array[1]) {
            self.v = v
        }
    }
}

public extension Symbol {
    /// 深度快照接口路径
    var depthPath: String {
        switch type {
        case .spot:
            return "GET /api/v3/depth"
        case .feature:
            return "GET /fapi/v1/depth"
        }
    }

    /// 历史误名：这个路径返回的是深度快照，不是 K 线。保留仅为兼容旧调用。
    @available(*, deprecated, renamed: "depthPath")
    var kLinePath: String { depthPath }
}

/// 盘口价格本（本地维护的增量深度）
///
/// ## 为什么要重写
///
/// 之前的实现只取了增量事件里的 `u`，既没读 `U`（首条边界）也没读 `pu`（上一条的 `u`），
/// 也就是**完全没有做序列号校验**：一旦丢一条增量，本地盘口就永久错位，而且没人会知道。
/// 靠每 10 秒定时全量覆盖快照来掩盖，属于治标——而且那个定时器挂在 `RunLoop.main` 上，
/// 服务端进程里根本不会触发。
///
/// ## 现在按币安官方算法维护
///
/// 1. 缓冲收到的增量事件；
/// 2. 拉一次 REST 深度快照，得到 `lastUpdateId`；
/// 3. 丢弃快照之前的事件（合约 `u < lastUpdateId`，现货 `u <= lastUpdateId`）；
/// 4. 第一条要应用的事件必须满足 `U <= target <= u`
///    （合约 `target = lastUpdateId`，现货 `target = lastUpdateId + 1`）；
/// 5. 之后每条都要连续——合约要求 `pu == 上一条的 u`，现货要求 `U == 上一条的 u + 1`；
/// 6. 任何一步校验失败即判定丢包：作废本地盘口、重新拉快照对齐。
///
/// 买卖两侧和序列号放在**同一把锁**里更新，避免读方拿到「asks 已更新、bids 还没更新」的撕裂状态。
public final class OrderBook: @unchecked Sendable {

    public let symbol: Symbol

    /// 快照档位数。增量流覆盖全深度，快照必须足够深才能正确对齐。
    private let snapshotLimit = 1000

    /// 本地保留的最大档位数。超出的是最差价位，只读盘口顶部时裁掉是安全的，
    /// 可以避免长时间运行后档位数无上限增长。
    private let maxDepth = 1000

    /// 快照未就绪期间允许缓冲的最大事件数。超过说明快照迟迟拉不到，
    /// 此时全部丢弃、只留最新一条，反正接下来还要重新对齐。
    private let maxBufferedEvents = 2000

    /// 一条增量深度事件
    private struct DepthDiff: Sendable {
        /// U：本次事件的首个 update id
        let firstId: Int
        /// u：本次事件的末个 update id
        let finalId: Int
        /// pu：上一条事件的 u。合约有这个字段，现货没有。
        let prevFinalId: Int?
        let bids: [[String]]
        let asks: [[String]]
    }

    private struct Snapshot: Sendable {
        let lastUpdateId: Int
        let bids: [[String]]
        let asks: [[String]]
    }

    private struct Book: Sendable {
        var bids: [OrderBookPrice] = []
        var asks: [OrderBookPrice] = []
        /// 最近一次更新对应的 update id（快照的 lastUpdateId 或最后应用的增量的 u）
        var lastUpdateId: Int = 0
        /// 已应用的最后一条增量的 u；nil 表示快照之后还没应用过任何增量
        var lastAppliedId: Int?
        /// 快照是否已对齐，未对齐时不得对外提供数据
        var isSynced = false
        /// 是否正在拉快照
        var isSyncing = false
        /// 未对齐期间缓冲的增量事件
        var buffer: [DepthDiff] = []
    }

    private let box = NIOLockedValueBox(Book())

    private var isFutures: Bool { symbol.type == .feature }

    // MARK: - 对外只读状态

    public var bids: [OrderBookPrice] { box.withLockedValue { $0.bids } }
    public var asks: [OrderBookPrice] { box.withLockedValue { $0.asks } }
    public var lastUpdateId: Int { box.withLockedValue { $0.lastUpdateId } }
    public var isRefreshing: Bool { box.withLockedValue { $0.isSyncing } }

    /// 数据是否可用（快照已对齐且两侧都有档位）
    @CombineX.Published
    public private(set) var isReady: Bool = false

    /// 原子读取买卖两侧，避免分两次读拿到不一致的中间态
    public func snapshotLevels() -> (bids: [OrderBookPrice], asks: [OrderBookPrice]) {
        box.withLockedValue { ($0.bids, $0.asks) }
    }

    /// 中间价
    public var centerPrice: Decimal? {
        let (bids, asks) = snapshotLevels()
        guard let bid = bids.first?.p, let ask = asks.first?.p else { return nil }
        return (bid + ask) / 2.0
    }

    // MARK: - 生命周期

    /// 只做初始化，不发请求。
    /// 快照的拉取时机由 `OrderBookWebSocket` 在连接建立后触发（`didConnect`），
    /// 这样才能保证「快照」和「增量流」是对齐的；连接前就拉快照没有意义。
    public init(symbol: Symbol) {
        self.symbol = symbol
    }

    // MARK: - 增量入口

    /// 处理一条增量深度推送
    /// - Returns: 本条事件是否已应用到本地盘口
    @discardableResult
    public func update(message: [String: Any]) -> Bool {
        guard let finalId = message.int(for: "u") else {
            logError("[OrderBook \(symbol.symbol)] 增量事件缺少 u 字段，已丢弃")
            return false
        }
        let diff = DepthDiff(firstId: message.int(for: "U") ?? finalId,
                             finalId: finalId,
                             prevFinalId: message.int(for: "pu"),
                             bids: message["b"] as? [[String]] ?? [],
                             asks: message["a"] as? [[String]] ?? [])
        return ingest(diff)
    }

    /// 作废本地盘口并重新拉快照对齐。
    /// 断线重连后必须调用——重连期间漏掉的增量无法补回，只能重新对齐。
    public func resync() {
        box.withLockedValue { book in
            book.isSynced = false
            book.lastAppliedId = nil
            book.buffer = []
        }
        setReady(false)
        startSyncIfNeeded()
    }

    /// 把数据标记为不可用（例如连接即将断开），但不清空档位。
    public func invalidate() {
        box.withLockedValue { book in
            book.isSynced = false
            book.lastAppliedId = nil
        }
        setReady(false)
    }

    /// 兼容旧接口：等价于 `resync()`
    public func refreshOrderBook() {
        resync()
    }

    // MARK: - 增量处理

    private enum Outcome {
        /// 已应用
        case applied
        /// 快照之前的旧事件，正常丢弃
        case stale
        /// 快照还没就绪，先缓冲
        case buffered
        /// 序列断裂，需要重新对齐
        case gap(String)
    }

    private func ingest(_ diff: DepthDiff) -> Bool {
        var outcome = Outcome.buffered

        box.withLockedValue { book in
            guard book.isSynced else {
                appendToBuffer(&book, diff)
                outcome = .buffered
                return
            }

            // 快照之后还没应用过增量：这条是「首条」，用快照的 lastUpdateId 做边界校验
            if book.lastAppliedId == nil {
                let target = firstEventTarget(lastUpdateId: book.lastUpdateId)
                if diff.finalId < target {
                    // 完全落在快照之前，正常丢弃
                    outcome = .stale
                    return
                }
                if diff.firstId > target {
                    outcome = .gap("首条增量 U=\(diff.firstId) 越过快照 lastUpdateId=\(book.lastUpdateId)")
                    markUnsynced(&book, keeping: diff)
                    return
                }
                apply(&book, diff)
                outcome = .applied
                return
            }

            if let reason = continuityBreak(book: book, diff: diff) {
                outcome = .gap(reason)
                markUnsynced(&book, keeping: diff)
                return
            }

            apply(&book, diff)
            outcome = .applied
        }

        switch outcome {
        case .applied:
            setReady(true)
            return true
        case .stale:
            return false
        case .buffered:
            startSyncIfNeeded()
            return false
        case .gap(let reason):
            logError("[OrderBook \(symbol.symbol)] 增量序列断裂：\(reason)，作废本地盘口并重新拉取快照")
            setReady(false)
            startSyncIfNeeded()
            return false
        }
    }

    /// 首条可应用事件的目标 id：合约用 lastUpdateId，现货用 lastUpdateId + 1
    private func firstEventTarget(lastUpdateId: Int) -> Int {
        isFutures ? lastUpdateId : lastUpdateId + 1
    }

    /// 校验连续性，返回断裂原因；连续则返回 nil
    private func continuityBreak(book: Book, diff: DepthDiff) -> String? {
        guard let lastAppliedId = book.lastAppliedId else { return nil }
        if isFutures {
            guard let pu = diff.prevFinalId else {
                return "合约增量事件缺少 pu 字段，无法校验连续性"
            }
            if pu != lastAppliedId {
                return "pu=\(pu) 与上一条 u=\(lastAppliedId) 不衔接"
            }
        } else if diff.firstId != lastAppliedId + 1 {
            return "U=\(diff.firstId) 与上一条 u+1=\(lastAppliedId + 1) 不衔接"
        }
        return nil
    }

    private func markUnsynced(_ book: inout Book, keeping diff: DepthDiff) {
        book.isSynced = false
        book.lastAppliedId = nil
        book.buffer = [diff]
    }

    private func appendToBuffer(_ book: inout Book, _ diff: DepthDiff) {
        if book.buffer.count >= maxBufferedEvents {
            logError("[OrderBook \(symbol.symbol)] 缓冲事件已达 \(maxBufferedEvents) 条，快照迟迟未就绪，清空缓冲重来")
            book.buffer = [diff]
        } else {
            book.buffer.append(diff)
        }
    }

    private func apply(_ book: inout Book, _ diff: DepthDiff) {
        merge(levels: &book.asks, updates: diff.asks, ascending: true)
        merge(levels: &book.bids, updates: diff.bids, ascending: false)
        book.lastUpdateId = diff.finalId
        book.lastAppliedId = diff.finalId
    }

    // MARK: - 快照对齐

    private func startSyncIfNeeded() {
        let shouldStart = box.withLockedValue { book -> Bool in
            if book.isSyncing || book.isSynced { return false }
            book.isSyncing = true
            return true
        }
        guard shouldStart else { return }
        Task { [weak self] in
            await self?.sync()
        }
    }

    private func sync() async {
        do {
            let snapshot = try await fetchSnapshot()
            let aligned = align(with: snapshot)
            box.withLockedValue { $0.isSyncing = false }
            if aligned {
                setReady(true)
                logInfo("[OrderBook \(symbol.symbol)] 快照对齐成功，lastUpdateId=\(lastUpdateId)")
            } else {
                logError("[OrderBook \(symbol.symbol)] 快照与缓冲事件对不上，将重新拉取")
                startSyncIfNeeded()
            }
        } catch {
            logError("[OrderBook \(symbol.symbol)] 拉取深度快照失败：\(error)，1s 后重试")
            // 失败后隔一会儿再放开，避免接口异常时把 REST 打爆
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            box.withLockedValue { $0.isSyncing = false }
            startSyncIfNeeded()
        }
    }

    private func fetchSnapshot() async throws -> Snapshot {
        let params: [String: Any] = ["symbol": symbol.symbol, "limit": snapshotLimit]
        let response = try await RestAPI.send(path: symbol.depthPath, params: params)
        guard response.succeed else {
            throw RestAPI.APIError(msg: response.msg, code: response.code)
        }
        guard let message = response.data as? [String: Any],
              let bids = message["bids"] as? [[String]],
              let asks = message["asks"] as? [[String]],
              let lastUpdateId = message.int(for: "lastUpdateId") else {
            throw RestAPI.APIError(msg: "深度快照结构解析失败", code: nil)
        }
        return Snapshot(lastUpdateId: lastUpdateId, bids: bids, asks: asks)
    }

    /// 用快照重建盘口，并把缓冲里能接上的增量按序补放。
    /// - Returns: 是否成功对齐
    private func align(with snapshot: Snapshot) -> Bool {
        box.withLockedValue { book -> Bool in
            book.bids = snapshot.bids.map(OrderBookPrice.init(array:)).sorted { $0.p > $1.p }
            book.asks = snapshot.asks.map(OrderBookPrice.init(array:)).sorted { $0.p < $1.p }
            trim(&book)
            book.lastUpdateId = snapshot.lastUpdateId
            book.lastAppliedId = nil

            let buffered = book.buffer
            book.buffer = []

            // 丢弃已经包含在快照里的事件
            let target = firstEventTarget(lastUpdateId: snapshot.lastUpdateId)
            var pending = buffered.filter { $0.finalId >= target }

            guard !pending.isEmpty else {
                // 缓冲里没有更新的事件，快照本身就是最新状态，等下一条增量接上
                book.isSynced = true
                return true
            }

            // 找到第一条跨过 target 的事件；找不到说明快照和缓冲之间有缺口
            guard let start = pending.firstIndex(where: { $0.firstId <= target && $0.finalId >= target }) else {
                book.isSynced = false
                return false
            }
            pending = Array(pending[start...])

            for diff in pending {
                if let reason = continuityBreak(book: book, diff: diff) {
                    logError("[OrderBook \(symbol.symbol)] 补放缓冲事件时断裂：\(reason)")
                    book.isSynced = false
                    return false
                }
                apply(&book, diff)
            }
            trim(&book)
            book.isSynced = true
            return true
        }
    }

    // MARK: - 档位合并

    /// 在有序数组上就地应用增量：数量为 0 表示删除该价位，否则插入或覆盖。
    ///
    /// 增量通常只有几档，逐档二分定位比原先「每个元素都重建一次 `priceObjs.map`」的
    /// O(n·m) 写法便宜得多。
    private func merge(levels: inout [OrderBookPrice], updates: [[String]], ascending: Bool) {
        for raw in updates {
            guard raw.count >= 2,
                  let price = Decimal(string: raw[0]),
                  let qty = Decimal(string: raw[1]) else { continue }
            let index = insertionIndex(in: levels, price: price, ascending: ascending)
            let exists = index < levels.count && levels[index].p == price
            if qty > 0 {
                if exists {
                    levels[index].v = qty
                } else {
                    levels.insert(OrderBookPrice(p: price, v: qty), at: index)
                }
            } else if exists {
                levels.remove(at: index)
            }
        }
    }

    /// 二分查找价位应插入的位置（asks 升序、bids 降序）
    private func insertionIndex(in levels: [OrderBookPrice], price: Decimal, ascending: Bool) -> Int {
        var low = 0
        var high = levels.count
        while low < high {
            let mid = (low + high) / 2
            let isBefore = ascending ? levels[mid].p < price : levels[mid].p > price
            if isBefore {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private func trim(_ book: inout Book) {
        if book.bids.count > maxDepth {
            book.bids.removeLast(book.bids.count - maxDepth)
        }
        if book.asks.count > maxDepth {
            book.asks.removeLast(book.asks.count - maxDepth)
        }
    }

    private func setReady(_ ready: Bool) {
        // @Published 的赋值要在锁外做，避免持锁时同步回调到订阅者
        let hasLevels = ready ? box.withLockedValue { !$0.bids.isEmpty && !$0.asks.isEmpty } : false
        let value = ready && hasLevels
        if isReady != value {
            isReady = value
        }
    }

    // MARK: - 调试

    public func logOrderBook() {
        let (bids, asks) = snapshotLevels()
        print("OrderBook \(symbol.symbol): =======")
        logPriceArray(arr: asks, count: 5, reversed: true)
        print("------")
        logPriceArray(arr: bids, count: 5, reversed: false)
    }

    private func logPriceArray(arr: [OrderBookPrice], count: Int, reversed: Bool) {
        let prefixIndexes = Array(0 ..< min(count, arr.count))
        let indices = reversed ? prefixIndexes.reversed() : prefixIndexes
        for index in indices {
            let price = arr[index]
            print("\(price.p) \(price.v)")
        }
    }
}
