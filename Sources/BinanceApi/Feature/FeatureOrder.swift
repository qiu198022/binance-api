//
//  File.swift
//  
//
//  Created by zhtut on 2023/7/23.
//

import Foundation

/// 订单对象
public struct FeatureOrder: Codable, Sendable {
    
    /// 平均成交价
    public var avgPrice: String?
    
    /// 用户自定义的订单号
    public var clientOrderId: String
    
    /// 成交金额
    public var cumQuote: String?
    
    /// 成交量
    public var executedQty: String?
    
    /// 系统订单号
    public var orderId: Int?
    
    /// 原始委托数量
    public var origQty: String
    
    /// 触发前订单类型
    public var origType: String?
    
    /// 委托价格
    public var price: String
    
    /// 是否仅减仓
    public var reduceOnly: Bool?
    
    /// 买卖方向
    public var side: Side
    
    /// 持仓方向
    public var positionSide: String?
    
    /// 订单状态
    public var status: Status
    
    /// 触发价，对`TRAILING_STOP_MARKET`无效
    public var stopPrice: String?
    
    /// 是否条件全平仓
    public var closePosition: Bool?
    
    /// 交易对
    public var symbol: String
    
    /// 订单时间
    public var time: Int
    
    /// 有效方法
    public var timeInForce: String?
    
    /// 订单类型
    public var type: String?
    
    /// 跟踪止损激活价格, 仅`TRAILING_STOP_MARKET` 订单返回此字段
    public var activatePrice: String?
    
    /// 跟踪止损回调比例, 仅`TRAILING_STOP_MARKET` 订单返回此字段
    public var priceRate: String?
    
    /// 更新时间
    public var updateTime: Int?
    
    /// 条件价格触发类型
    public var workingType: String?
    
    /// 是否开启条件单触发保护
    public var priceProtect: Bool?
    
    /// 盘口价格下单模式
    public var priceMatch: String?
    
    /// 订单自成交保护模式
    public var selfTradePreventionMode: String?
    
    /// 订单TIF为GTD时的自动取消时间
    public var goodTillDate: Int?

    // MARK: - 逐笔成交附加信息（来自 ORDER_TRADE_UPDATE 推送，REST 接口不返回）
    /// 本次成交手续费数量
    public var commission: String? = nil
    /// 手续费资产（如 USDC / BNB）
    public var commissionAsset: String? = nil
    /// 本次成交实现盈亏（rp）
    public var realizedPnl: String? = nil
    /// 末次成交量
    public var lastFilledQty: String? = nil
    /// 末次成交价
    public var lastFilledPrice: String? = nil
    /// 是否为挂单方成交（maker）
    public var isMaker: Bool? = nil

    init(
        avgPrice: String? = nil,
        clientOrderId: String,
        cumQuote: String? = nil,
        executedQty: String? = nil,
        orderId: Int? = nil,
        origQty: String,
        origType: String? = nil,
        price: String,
        reduceOnly: Bool? = nil,
        side: Side,
        positionSide: String? = nil,
        status: Status,
        stopPrice: String? = nil,
        closePosition: Bool? = nil,
        symbol: String,
        time: Int,
        timeInForce: String? = nil,
        type: String? = nil,
        activatePrice: String? = nil,
        priceRate: String? = nil,
        updateTime: Int? = nil,
        workingType: String? = nil,
        priceProtect: Bool? = nil,
        priceMatch: String? = nil,
        selfTradePreventionMode: String? = nil,
        goodTillDate: Int? = nil
    ) {
        self.avgPrice = avgPrice
        self.clientOrderId = clientOrderId
        self.cumQuote = cumQuote
        self.executedQty = executedQty
        self.orderId = orderId
        self.origQty = origQty
        self.origType = origType
        self.price = price
        self.reduceOnly = reduceOnly
        self.side = side
        self.positionSide = positionSide
        self.status = status
        self.stopPrice = stopPrice
        self.closePosition = closePosition
        self.symbol = symbol
        self.time = time
        self.timeInForce = timeInForce
        self.type = type
        self.activatePrice = activatePrice
        self.priceRate = priceRate
        self.updateTime = updateTime
        self.workingType = workingType
        self.priceProtect = priceProtect
        self.priceMatch = priceMatch
        self.selfTradePreventionMode = selfTradePreventionMode
        self.goodTillDate = goodTillDate
    }
    
    public init(
        symbol: String,
        clientOrderId: String,
        price: String,
        origQty: String,
        side: Side,
    ) {
        self.symbol = symbol
        self.clientOrderId = clientOrderId
        self.price = price
        self.origQty = origQty
        self.side = side
        self.status = .INITIAL
        self.time = Date.timestamp
    }
    
    /// 是否还在等待成交中
    public var isWaitingFill: Bool {
        if status == .NEW ||
            status == .PARTIALLY_FILLED {
            return true
        }
        return false
    }

    public var isBuy: Bool {
        side == .BUY
    }

    /// 取消订单
    public func cancel() {
        Task {
            let path = "DELETE /fapi/v1/order (HMAC SHA256)"
            guard let orderId else {
                return
            }
            let params = ["symbol": symbol, "orderId": orderId] as [String : Any]
            try await RestAPI.post(path: path, params: params)
        }
    }
    
    /// 取消订单
    public func cancel() async throws {
        let path = "DELETE /fapi/v1/order (HMAC SHA256)"
        guard let orderId else {
            return
        }
        let params = ["symbol": symbol, "orderId": orderId] as [String : Any]
        try await RestAPI.post(path: path, params: params)
    }
}

extension FeatureOrder: CustomStringConvertible {
    public var description: String {
        "订单\(clientOrderId)\(side == .BUY ? "买入" : "卖出")\(price)"
    }
}
