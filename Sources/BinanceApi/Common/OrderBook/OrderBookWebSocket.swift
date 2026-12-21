//
//  OrderBookWebSocket.swift
//  BinanceTrader
//
//  Created by tutuzhou on 2024/11/14.
//

import Foundation
import CombineX
import LoggingKit

/// 增量深度订阅（<symbol>@depth@100ms）
///
/// 连接监管、断线重连、静默检测、23h 主动重连由 `WebSocketStream` 负责；
/// 快照对齐与序列号校验由 `OrderBook` 负责。
public final class OrderBookWebSocket: WebSocketStream, @unchecked Sendable {

    public let symbol: Symbol
    public let orderBook: OrderBook

    public let orderBookPublisher = PassthroughSubject<OrderBook, Never>()

    public init(symbol: Symbol) {
        self.symbol = symbol
        self.orderBook = OrderBook(symbol: symbol)
        let baseURL = symbol.wssBaseURL(category: .publicStream)
        let url = URL(string: "\(baseURL)/\(symbol.symbol.lowercased())@depth@100ms")
        // 100ms 固定频率推送，连续 10s 没消息基本可以确定连接已死
        super.init(name: "depth \(symbol.symbol)", url: url, silenceTimeout: 10)
        start()
    }

    public override func didConnect() {
        // 连接（含重连）建立后必须重新对齐：断开期间漏掉的增量补不回来，
        // 继续套用旧盘口会让本地深度永久错位。
        orderBook.resync()
    }

    public override func willDisconnect(reason: String) {
        // 先标记不可用，避免策略在重连窗口里继续用即将过期的深度
        orderBook.invalidate()
    }

    public override func handle(data: Data) {
        do {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                logError("[\(name)] 增量深度不是 JSON 对象，已丢弃")
                return
            }
            if orderBook.update(message: json) {
                orderBookPublisher.send(orderBook)
            }
        } catch {
            logError("[\(name)] 增量深度解析失败：\(error)，原始数据：\(String(data: data, encoding: .utf8) ?? "")")
        }
    }
}
