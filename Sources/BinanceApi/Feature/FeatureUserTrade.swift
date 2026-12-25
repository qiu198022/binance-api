//
//  FeatureUserTrade.swift
//  BinanceApi
//
//  合约账户成交。对应 GET /fapi/v1/userTrades 的一笔 fill。
//

import Foundation
import CommonUtils
import LoggingKit

/// 合约账户成交记录。一笔订单的部分成交会各占一行。
public struct FeatureUserTrade: Codable, Sendable, Equatable {
    /// 交易对
    public var symbol: String
    /// 成交 ID
    public var id: Int
    /// 订单 ID
    public var orderId: Int
    /// 买卖方向
    public var side: Side
    /// 成交价
    public var price: String
    /// 成交数量
    public var qty: String
    /// 实现盈亏。接口没给时保持为空，列表不补 0。
    public var realizedPnl: String?
    /// 成交金额
    public var quoteQty: String
    /// 手续费
    public var commission: String?
    /// 手续费资产
    public var commissionAsset: String?
    /// 成交时间
    public var time: Int
    /// 持仓方向
    public var positionSide: String?
    /// 是否为挂单方
    public var maker: Bool
    /// 是否买方
    public var buyer: Bool?

    public init(
        symbol: String,
        id: Int,
        orderId: Int,
        side: Side,
        price: String,
        qty: String,
        realizedPnl: String? = nil,
        quoteQty: String,
        commission: String? = nil,
        commissionAsset: String? = nil,
        time: Int,
        positionSide: String? = nil,
        maker: Bool,
        buyer: Bool? = nil
    ) {
        self.symbol = symbol
        self.id = id
        self.orderId = orderId
        self.side = side
        self.price = price
        self.qty = qty
        self.realizedPnl = realizedPnl
        self.quoteQty = quoteQty
        self.commission = commission
        self.commissionAsset = commissionAsset
        self.time = time
        self.positionSide = positionSide
        self.maker = maker
        self.buyer = buyer
    }
}

public extension FeaturePostOrderManager {
    /// 查询合约账户成交。`GET /fapi/v1/userTrades`。
    /// 失败抛错，不能当成没有成交。
    static func queryUserTrades(symbol: String, limit: Int = 100) async throws -> [FeatureUserTrade] {
        let path = "GET /fapi/v1/userTrades (HMAC SHA256)"
        let params: [String: Any] = [
            "symbol": symbol,
            "limit": limit
        ]
        let res = try await RestAPI.post(path: path, params: params, dataClass: [FeatureUserTrade].self)
        if res.succeed, let models = res.data as? [FeatureUserTrade] {
            logInfo("查询 \(symbol) 成交记录成功：\(models.count) 条")
            return models
        }
        logError("查询 \(symbol) 成交记录失败：\(res.msg ?? "")")
        throw CommonError(message: res.msg ?? "查询成交记录失败")
    }
}
