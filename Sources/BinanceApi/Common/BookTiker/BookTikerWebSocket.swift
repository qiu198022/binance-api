//
//  BookTikerWebSocket.swift
//  binance-api
//
//  Created by tutuzhou on 2025/10/13.
//

import Foundation
import CombineX
import LoggingKit
import NIOLockedValue

/// 最优挂单（bookTicker）订阅
///
/// 连接监管、断线重连、静默检测、23h 主动重连全部由 `WebSocketStream` 负责，
/// 这里只负责解码和分发。
public final class BookTikerWebSocket: WebSocketStream, @unchecked Sendable {

    public let symbol: Symbol

    @NIOLocked
    public var bookTiker: BookTiker?

    public let bookTikerPublisher = PassthroughSubject<BookTiker, Never>()

    public init(symbol: Symbol) {
        self.symbol = symbol
        let baseURL = symbol.wssBaseURL(category: .publicStream)
        let url = URL(string: "\(baseURL)/\(symbol.symbol.lowercased())@bookTicker")
        // bookTicker 在最优价变化时才推送，冷门交易对可能安静一阵，
        // 所以连接存活阈值给 30s。策略若要更严格的新鲜度判断，读 lastMessageAt 自己定阈值。
        super.init(name: "bookTicker \(symbol.symbol)", url: url, silenceTimeout: 30)
        start()
    }

    public override func handle(data: Data) {
        guard let bookTiker = decode(BookTiker.self, from: data) else { return }
        self.bookTiker = bookTiker
        bookTikerPublisher.send(bookTiker)
    }

    public override func willDisconnect(reason: String) {
        // 连接要重建了，把缓存的盘口清掉，避免策略拿着过期价格下单
        bookTiker = nil
    }
}
