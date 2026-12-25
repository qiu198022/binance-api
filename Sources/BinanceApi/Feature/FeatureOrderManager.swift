//
//  File.swift
//  
//
//  Created by zhtut on 2023/7/23.
//

import Foundation
import CombineX
import LoggingKit
import CommonUtils
import NIOLockedValue

/// 订单管理器，管理所有订单状态
public class FeatureOrderManager: @unchecked Sendable {
    
    public static let shared = FeatureOrderManager()

    /// 当前所有订单的只读快照。
    /// 需要修改 orders 时请使用 `withLockedOrders(_:)`。
    public var orders: [FeatureOrder] = []

    public var changeOrderQueue = DispatchQueue(label: "changeOrders")

    public var orderPublisher = PassthroughSubject<FeatureOrder, Never>()

    /// 订单列表整体变化，含刷新后变成 0 单
    public var ordersDidChange = PassthroughSubject<Void, Never>()

    /// 「本地存在但快照里没有」的活单最长保留时间（秒）。
    ///
    /// REST `openOrders` 快照是**请求送达交易所那一刻**的历史切片，与「刚下单」天然存在竞态：
    /// 请求发出后才被交易所接受的订单不在快照里，而它的 NEW 推送可能已经写入本地。
    /// 此时若用快照整表覆盖，就会把这笔活单从本地抹掉（订单在交易所还挂着，本地却以为不存在），
    /// 上层据此补单就会造成同价位重复挂单。
    ///
    /// 所以本地最近确认过的活单即使暂时缺席快照也保留一段时间，等下一轮快照或 WS 事件决定去留；
    /// 超过保留窗口仍然缺席才移除（此时大概率是真被撤/过期且 WS 漏推，交给上层查终态兜底）。
    public static let snapshotMissGrace: TimeInterval = 30

    /// 每个订单最近一次在本地被确认（新增/更新）的时间，快照竞态保留窗口用。
    /// 只在 changeOrderQueue 锁内读写。
    private var localSeenAt: [String: Date] = [:]

    /// 是否已经用 REST `openOrders` 成功刷新过至少一次。
    /// 刷新前本地表为空不能当成「交易所没有这张单」。
    private var didRefreshOpenOrders = false

    public var hasRefreshedOpenOrders: Bool {
        changeOrderQueue.sync { didRefreshOpenOrders }
    }

    /// 在 orders 数组的锁内执行原子 read-modify-write 操作。
    /// 所有需要对 orders 做多步读写（removeAll + append、批量 append、复合过滤等）的调用方
    /// 都应该走这里，确保整个闭包在锁内完成，避免和并发的 updateWith / 下单清理互相覆盖。
    /// - Parameter mutate: 在锁内执行的可变操作，inout 语义直接改原数组
    /// - Returns: 闭包的返回值
    @discardableResult
    public func withLockedOrders<T>(_ mutate: (inout [FeatureOrder]) -> T) -> T {
        changeOrderQueue.sync {
            mutate(&self.orders)
        }
    }

    public func updateWith(_ report: FeatureTradeOrderUpdate) {
        // 整个 read-modify-write 在锁内完成，避免和 placeBatch 的 INITIAL 清理互相覆盖
        let changedOrder = report.createOrder
        withLockedOrders { orders in
            // 已经处理了后一条数据，这条是旧数据，直接抛弃
            if let or = orders.first(where: { $0.clientOrderId == report.o.c }) {
                if or.updateTime ?? 0 > report.E {
                    return
                }
            }

            // 移除所有同 clientOrderId 的记录（避免重复）
            orders.removeAll(where: { $0.clientOrderId == report.o.c })

            if report.o.X == .NEW || report.o.X == .PARTIALLY_FILLED {
                orders.append(changedOrder)
                self.localSeenAt[report.o.c] = Date()
            } else {
                self.localSeenAt[report.o.c] = nil
            }
        }

        logInfo("收到订单变化\(report.o.c): \(report.o.X), \(report.o.p)，当前订单数量：\(orders.count)")

        orderPublisher.send(changedOrder)
        ordersDidChange.send()
    }
    
    /// 刷新全部订单
    public func refresh() {
        logInfo("准备用接口刷新所有订单")
        Task {
            do {
                let orders = try await Self.getOpenOrders()
                logInfo("接口刷新订单成功：\(orders.count)个订单")
                self.setOrders(orders)
            } catch {
                logError("刷新所有订单失败：\(error)")
            }
        }
    }

    /// 用 REST 快照更新本地订单表。
    ///
    /// **合并而不是整表覆盖**：快照只回答「请求送达交易所那一刻哪些单还挂着」，
    /// 回答不了「请求发出之后刚被接受的单」。对后者直接覆盖会把它从本地抹掉，
    /// 上层（网格的对账/配对单检查）据此误判格线为空，就会在同价位重复挂单。
    /// 规则：
    /// - 快照里的订单：采用，但本地若已有更新的状态（updateTime 更大，WS 推送领先）则保留本地版本；
    /// - 本地有、快照没有的**活单**：处于保留窗口内（最近刚确认过）则暂留，等下一轮决定；
    ///   超过窗口仍缺席才移除。
    /// - 本地有、快照没有的非活单：直接移除。
    func setOrders(_ newOrders: [FeatureOrder]) {
        withLockedOrders { orders in
            let now = Date()

            var localById = [String: FeatureOrder](minimumCapacity: orders.count)
            for order in orders {
                localById[order.clientOrderId] = order
            }

            var merged = [FeatureOrder]()
            merged.reserveCapacity(newOrders.count)
            for fresh in newOrders {
                if let local = localById[fresh.clientOrderId],
                   (local.updateTime ?? 0) > (fresh.updateTime ?? 0) {
                    merged.append(local)
                } else {
                    merged.append(fresh)
                }
                localById[fresh.clientOrderId] = nil
                self.localSeenAt[fresh.clientOrderId] = now
            }

            for (cid, local) in localById {
                if Self.isLiveStatus(local.status),
                   let seenAt = self.localSeenAt[cid],
                   now.timeIntervalSince(seenAt) < Self.snapshotMissGrace {
                    // 快照竞态的疑似受害者：先留着，宁可在本地多挂几十秒，
                    // 也不能把交易所还活着的单弄丢
                    merged.append(local)
                } else {
                    self.localSeenAt[cid] = nil
                }
            }

            orders = merged
            self.didRefreshOpenOrders = true
        }
        ordersDidChange.send()
    }

    /// 订单状态是否仍活跃（还可能继续成交）
    public static func isLiveStatus(_ status: Status) -> Bool {
        switch status {
        case .NEW, .PARTIALLY_FILLED, .INITIAL:
            return true
        case .FILLED, .CANCELED, .CANCELING, .EXPIRED, .NEW_INSURANCE, .NEW_ADL:
            return false
        }
    }

    /// 追加刚发起下单的订单（INITIAL 占位状态），并记录本地时间戳。
    ///
    /// 占位单在快照竞态里最容易受伤：下单请求和 `openOrders` 刷新几乎同时发生时，
    /// 快照里看不到它，整表覆盖会立刻把它抹掉。记录时间戳让它进入保留窗口。
    public func appendPlacedOrders(_ newOrders: [FeatureOrder]) {
        guard !newOrders.isEmpty else { return }
        withLockedOrders { orders in
            orders.append(contentsOf: newOrders)
            let now = Date()
            for order in newOrders {
                self.localSeenAt[order.clientOrderId] = now
            }
        }
    }

    /// 按 clientOrderId 移除订单（下单失败清理、批量撤单前置清理用），同时清掉时间戳。
    public func removeOrders(clientOrderIds: [String]) {
        guard !clientOrderIds.isEmpty else { return }
        withLockedOrders { orders in
            orders.removeAll { clientOrderIds.contains($0.clientOrderId) }
            for id in clientOrderIds {
                self.localSeenAt[id] = nil
            }
        }
    }

    /// 用外部确认过的订单状态覆盖本地记录（同一 clientOrderId 先删后插），并刷新时间戳。
    /// 用于「订单在交易所仍活跃、但本地表里查不到」时的重新同步。
    public func upsertConfirmed(_ order: FeatureOrder) {
        withLockedOrders { orders in
            orders.removeAll { $0.clientOrderId == order.clientOrderId }
            orders.append(order)
            self.localSeenAt[order.clientOrderId] = Date()
        }
    }
    
    public static func getOpenOrders(symbol: String? = nil) async throws -> [FeatureOrder] {
        let path = "GET /fapi/v1/openOrders (HMAC SHA256)"
        var params = [String: Any]()
        if let symbol {
            params["symbol"] = symbol
        }
        let res = try await RestAPI.post(path: path, dataClass: [FeatureOrder].self)
        if let arr = res.data as? [FeatureOrder] {
            return arr
        }
        throw CommonError(message: "没有订单")
    }
}
