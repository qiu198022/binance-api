//
//  FeaturePositionRisk.swift
//  binance-api
//
//  合约持仓风险（包含 entryPrice 成本价）
//

import Foundation
import CommonUtils

/// 持仓风险信息（GET /fapi/v2/positionRisk）
public struct FeaturePositionRisk: Codable, Sendable {

    /// 开仓均价
    public var entryPrice: String

    /// 持仓数量（正数多，负数空，0 无持仓）
    public var positionAmt: String

    /// 标记价格
    public var markPrice: String?

    /// 强平价格
    public var liquidationPrice: String?

    /// 未实现盈亏
    public var unRealizedProfit: String?

    /// 交易对
    public var symbol: String

    /// 持仓方向（BOTH / LONG / SHORT）
    public var positionSide: String?

    /// 杠杆
    public var leverage: String?

    /// 最大可开名义价值
    public var maxNotionalValue: String?

    /// 更新时间
    public var updateTime: Int?

    /// 开仓均价（Decimal）
    public var entryPriceDecimal: Decimal? {
        entryPrice.decimal
    }

    /// 持仓数量（Decimal）
    public var positionAmtDecimal: Decimal? {
        positionAmt.decimal
    }
}

public extension FeaturePostOrderManager {

    /// 查询某个 symbol 的持仓风险（含 entryPrice）
    /// - Parameter symbol: 交易对（如 ETHUSDC）
    /// - Returns: 该 symbol 的持仓风险；无持仓时也可能返回 positionAmt=0 的记录
    static func queryPositionRisk(symbol: String) async throws -> FeaturePositionRisk? {
        let path = "GET /fapi/v2/positionRisk (HMAC SHA256)"
        let res = try await RestAPI.post(path: path,
                                         params: ["symbol": symbol],
                                         dataClass: [FeaturePositionRisk].self)
        guard let list = res.data as? [FeaturePositionRisk] else {
            return nil
        }
        return list.first(where: { $0.symbol == symbol })
    }
}
