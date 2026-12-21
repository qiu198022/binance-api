//
//  AggTradeWebSocket.swift
//  BinanceTrader
//
//  Created by tutuzhou on 2024/11/14.
//

import Foundation
import CombineX
import LoggingKit

/// 归集交易记录（<symbol>@aggTrade）
///
/// 原先是 `actor`，但在 `init` 里 `Task { await setupWebSocket() }` 异步启动，`init` 返回时
/// 连接还没建立，调用方拿到对象立刻使用会漏掉早期数据；而且它连断线检测都没有，
/// 也没有 `deinit` 清理。现在改为继承 `WebSocketStream`，连接监管、断线重连、静默检测、
/// 23h 主动重连和资源清理统一由基类负责。
///
/// 注意：类型从 `actor` 变成了 `class`，调用方原先写的 `await ws.tradePublisher` 会变成
/// 一条「无需 await」的警告（不是错误），去掉 `await` 即可。
public final class AggTradeWebSocket: WebSocketStream, @unchecked Sendable {

    public let symbol: Symbol

    /// 交易的回调
    public let tradePublisher = PassthroughSubject<Trade, Never>()

    public init(symbol: Symbol) {
        self.symbol = symbol
        let baseURL = symbol.wssBaseURL(category: .marketStream)
        let url = URL(string: "\(baseURL)/\(symbol.symbol.lowercased())@aggTrade")
        // 成交是事件驱动的，冷门交易对可能几分钟没有成交，阈值必须给宽，
        // 否则会把「没人交易」误判成「断线」而反复重连。
        super.init(name: "aggTrade \(symbol.symbol)", url: url, silenceTimeout: 120)
        start()
    }

    public override func handle(data: Data) {
        guard let trade = decode(Trade.self, from: data) else { return }
        guard trade.e == .aggTrade else {
            logInfo("[\(name)] 收到非 aggTrade 事件：\(trade.e)")
            return
        }
        didReceiveAggTrade(trade)
    }

    func didReceiveAggTrade(_ trade: Trade) {
        tradePublisher.send(trade)
    }
}
