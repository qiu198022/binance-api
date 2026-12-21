//
//  TradeWebSocket.swift
//  BinanceTrader
//
//  Created by tutuzhou on 2024/11/14.
//

import Foundation
import CombineX
import LoggingKit

/// 归集交易记录订阅（与 `AggTradeWebSocket` 功能重复）
///
/// ⚠️ 命名与实现不符，这里如实说明：类名叫 Trade、原注释写「逐笔交易记录」，但它订阅的一直是
/// `@aggTrade`（归集成交），和 `AggTradeWebSocket` 完全是同一条流。
///
/// 之所以没有改成真正的逐笔流 `@trade`：币安 USDⓈ-M 合约**没有** `@trade` 流（只有现货有），
/// 改过去会让合约交易对直接连不上。所以保持原行为不变。
///
/// 新代码请直接用 `AggTradeWebSocket`；本类仅为兼容既有调用保留。
public final class TradeWebSocket: WebSocketStream, @unchecked Sendable {

    public let symbol: Symbol

    /// 交易的回调
    public let tradePublisher = PassthroughSubject<Trade, Never>()

    public init(symbol: Symbol) {
        self.symbol = symbol
        let baseURL = symbol.wssBaseURL(category: .marketStream)
        let url = URL(string: "\(baseURL)/\(symbol.symbol.lowercased())@aggTrade")
        // 成交是事件驱动的，冷门交易对可能几分钟没有成交，阈值必须给宽
        super.init(name: "trade \(symbol.symbol)", url: url, silenceTimeout: 120)
        start()
    }

    public override func handle(data: Data) {
        guard let trade = decode(Trade.self, from: data) else { return }
        didReceiveAggTrade(trade)
    }

    func didReceiveAggTrade(_ trade: Trade) {
        tradePublisher.send(trade)
    }
}
