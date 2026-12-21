//
//  SpotAccountWebSocket.swift
//
//
//  Created by zhtut on 2023/7/23.
//

import Foundation
import CommonUtils
import CombineX
import LoggingKit
import NIOLockedValue

/// 现货账户和订单的 websocket（listenKey 用户数据流）
///
/// ## 修掉的问题
///
/// 1. **没有 listenKey 续期**：现货 listenKey 60 分钟过期，必须每 30 分钟
///    `PUT /api/v3/userDataStream` 续一次。原实现只在连接时创建一次 key，之后没有任何续期，
///    大约 1 小时后账户/订单推送就静默停止——账户状态从此只能靠定时接口兜底。
/// 2. **重连没有退避**：原来是 `catch { open() }` 直接递归重试，接口持续失败时会 tight-loop
///    疯狂打接口。现在走 `WebSocketStream` 的指数退避。
/// 3. **重连复用旧 listenKey**：地址在 `resolveURL()` 里每次重新申请，不会拿失效的 key 去连。
/// 4. **事件处理无序**：原来每条消息新建一个 `Task`，订单事件乱序处理会让本地订单状态错乱。
///    现在同步处理，顺序由事件循环保证。
/// 5. **错误吞进 print**：全部改为 `logError`，未知事件也记日志而不是 `print("")`。
public final class SpotAccountWebSocket: WebSocketStream, @unchecked Sendable {

    /// 设计成单例，一直存在
    public static let shared = SpotAccountWebSocket()

    /// listenKey 续期间隔：币安给的有效期是 60 分钟，取一半留足重试余量
    private let keepAliveInterval: TimeInterval = 30 * 60

    private let listenKeyBox = NIOLockedValueBox<String?>(nil)

    /// 当前 listenKey
    public var listenKey: String? { listenKeyBox.withLockedValue { $0 } }

    public init() {
        // 用户数据流在账户没有活动时本来就一条消息都不推，所以关闭静默检测，
        // 存活性靠 listenKey 续期 + 底层 ping/pong + 23h 主动重连保证。
        super.init(name: "spot userDataStream", url: nil, silenceTimeout: nil)
        start()
        startKeepAlive()

        // 先用接口把订单和资产拉一遍兜底
        BalanceManager.shared.refresh()
        OrderManager.shared.refresh()
    }

    // MARK: - 连接

    public override func resolveURL() async -> URL? {
        do {
            let key = try await createListenKey()
            listenKeyBox.withLockedValue { $0 = key }
            let baseURL = APIConfig.shared.spot.wsBaseURL
            return URL(string: "\(baseURL)/\(key)")
        } catch {
            logError("[\(name)] 申请 listenKey 失败：\(error)")
            listenKeyBox.withLockedValue { $0 = nil }
            return nil
        }
    }

    public override func didConnect() {
        // 重连意味着断开期间的账户变动没收到推送，用接口对齐一次
        BalanceManager.shared.refresh()
        OrderManager.shared.refresh()
    }

    // MARK: - listenKey 续期

    private func startKeepAlive() {
        let interval = UInt64(keepAliveInterval) * 1_000_000_000
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: interval)
                guard let self else { return }
                await self.keepAliveOnce()
            }
        }
    }

    private func keepAliveOnce() async {
        guard let key = listenKey else { return }
        guard isConnected else { return }
        do {
            try await pingListenKey(key)
            logInfo("[\(name)] listenKey 续期成功")
        } catch {
            // 续期失败通常意味着 key 已经失效，继续用这条连接收不到任何东西，
            // 直接重连并申请新 key。
            logError("[\(name)] listenKey 续期失败：\(error)，重新建立连接")
            requestReconnect(reason: "listenKey 续期失败")
        }
    }

    // MARK: - 事件处理

    public override func handle(data: Data) {
        do {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                logError("[\(name)] 收到非 JSON 对象消息，已丢弃")
                return
            }
            guard let e = json.string(for: "e") else {
                logInfo("[\(name)] 收到无 e 字段的消息：\(json)")
                return
            }
            switch e {
            case OutboundAccountPosition.key:
                guard let position = decode(OutboundAccountPosition.self, from: data) else { return }
                didReceiveAccountUpdate(position)
            case BalanceUpdate.key:
                guard let update = decode(BalanceUpdate.self, from: data) else { return }
                didReceiveBalanceUpdate(update)
            case ExecutionReport.key:
                guard let report = decode(ExecutionReport.self, from: data) else { return }
                didReceiveOrderUpdate(report)
            case "listenKeyExpired":
                // 服务端明确告知 key 已过期，必须重连换新 key，否则这条连接再也收不到推送
                logError("[\(name)] 服务端通知 listenKey 已过期")
                requestReconnect(reason: "listenKeyExpired")
            default:
                logInfo("[\(name)] 收到未处理的事件 e=\(e)")
            }
        } catch {
            logError("[\(name)] 处理数据错误：\(error)，原始数据：\(String(data: data, encoding: .utf8) ?? "")")
        }
    }

    /// Payload: 账户更新
    /// 每当帐户余额发生更改时，都会发送一个事件 outboundAccountPosition，其中包含可能由生成余额变动的事件而变动的资产。
    public func didReceiveAccountUpdate(_ position: OutboundAccountPosition) {
        BalanceManager.shared.updateWith(position)
    }

    /// Payload: 余额更新
    /// 当下列情形发生时更新:
    /// - 账户发生充值或提取
    /// - 交易账户之间发生划转(例如 现货向杠杆账户划转)
    public func didReceiveBalanceUpdate(_ update: BalanceUpdate) {
        BalanceManager.shared.updateWith(update)
    }

    /// Payload: 订单更新
    /// 订单通过 executionReport 事件进行更新。
    public func didReceiveOrderUpdate(_ report: ExecutionReport) {
        OrderManager.shared.updateWith(report)
    }

    // MARK: - listenKey 接口

    public func createListenKey() async throws -> String {
        let path = "POST /api/v3/userDataStream"
        let res = try await RestAPI.post(path: path)
        if let json = await res.res.bodyJson(),
           let dict = json as? [String: Any],
           let listenKey = dict.string(for: "listenKey") {
            return listenKey
        }
        throw CommonError(message: "解析 listenKey 失败")
    }

    /// 续期 listenKey
    public func pingListenKey(_ key: String) async throws {
        let path = "PUT /api/v3/userDataStream"
        let res = try await RestAPI.send(path: path, params: ["listenKey": key])
        // send 不会在业务失败时抛错，必须自己判断，否则续期失败会被当成成功
        guard res.succeed else {
            throw RestAPI.APIError(msg: res.msg, code: res.code)
        }
    }
}
