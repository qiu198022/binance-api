//
//  FeatureAccountWebSocketTrade.swift
//  binance-api
//
//  Created by tutuzhou on 2025/10/17.
//

import Foundation
import LoggingKit

public extension FeatureAccountWebSocket {

    /// 通过 WebSocket API 下单（order.place）
    ///
    /// 原实现把 symbol / price / quantity 全写死成了 BTCUSDT / 110187.00 / 0.1，
    /// 而且发出去之后拿不到响应（没有 id 匹配机制）。现在参数化，并且会等到服务端响应，
    /// 失败会抛 `FeatureAccountWebSocket.WSAPIError`。
    ///
    /// 请求形如：
    /// ```
    /// {
    ///   "id": "3f7df6e3-2df4-44b9-9919-d2f38f90a99a",
    ///   "method": "order.place",
    ///   "params": { "apiKey": ..., "symbol": "BTCUSDT", "side": "BUY", ... }
    /// }
    /// ```
    ///
    /// - Returns: 完整响应 JSON（含 `status` / `result` / `rateLimits`）
    @discardableResult
    func postOrder(symbol: String,
                   side: String,
                   type: String = "LIMIT",
                   price: Decimal? = nil,
                   quantity: Decimal,
                   timeInForce: String? = "GTC",
                   positionSide: String = "BOTH",
                   extraParams: [String: Any] = [:]) async throws -> [String: Any] {
        var params: [String: Any] = [
            "apiKey": try APIConfig.shared.requireApiKey(),
            "symbol": symbol,
            "side": side,
            "type": type,
            "positionSide": positionSide,
            "quantity": "\(quantity)"
        ]
        if let price {
            params["price"] = "\(price)"
        }
        if let timeInForce {
            params["timeInForce"] = timeInForce
        }
        params.merge(extraParams, uniquingKeysWith: { _, new in new })

        let signParams = try params.addSignature()
        logInfo("ws 下单：\(symbol) \(side) \(type) price=\(price.map { "\($0)" } ?? "-") qty=\(quantity)")
        return try await request(method: "order.place", params: signParams)
    }
}
