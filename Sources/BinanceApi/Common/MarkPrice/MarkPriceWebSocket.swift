//
//  MarkPriceWebSocket.swift
//  binance-api
//
//  合约标记价格/资金费率 WebSocket（<symbol>@markPrice@1s）
//

import Foundation
import CombineX
import LoggingKit
import NIOLockedValue

/// 合约标记价格订阅
///
/// 连接监管、断线重连、静默检测、23h 主动重连全部由 `WebSocketStream` 负责。
public final class MarkPriceWebSocket: WebSocketStream, @unchecked Sendable {

    public let symbol: Symbol

    @NIOLocked
    public var markPrice: MarkPrice?

    public let markPricePublisher = PassthroughSubject<MarkPrice, Never>()

    public init(symbol: Symbol) {
        self.symbol = symbol
        let baseURL = symbol.wssBaseURL(category: .marketStream)
        // 1s 更新一次（默认 3s）
        let url = URL(string: "\(baseURL)/\(symbol.symbol.lowercased())@markPrice@1s")
        // 固定 1s 推送，连续 15s 无消息基本可以确定连接已死
        super.init(name: "markPrice \(symbol.symbol)", url: url, silenceTimeout: 15)
        start()
    }

    public override func handle(data: Data) {
        guard let markPrice = decode(MarkPrice.self, from: data) else { return }
        self.markPrice = markPrice
        markPricePublisher.send(markPrice)
    }

    public override func willDisconnect(reason: String) {
        markPrice = nil
    }
}
