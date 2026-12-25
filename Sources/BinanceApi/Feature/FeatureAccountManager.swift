//
//  File.swift
//
//
//  Created by zhtut on 2023/7/23.
//

import Foundation
import LoggingKit
import NIOLockedValue
import CombineX
import CommonUtils

/// 账户信息
public class FeatureAccountManager: @unchecked Sendable {
    
    public static let shared = FeatureAccountManager()
    
    @NIOLocked
    var updatePositionTime: Int = 0
    
    /// 账户更新通知
    public var accountPublisher = PassthroughSubject<Void, Never>()
    
    /// 账户对象
    @NIOLocked
    public var account: FeatureAccount?
    
    /// 当前所有资产
    @NIOLocked
    public var assets = [FeatureAccount.Asset]()
    
    /// 是否准备好
    @NIOLocked
    public var isReady: Bool = false

    /// usdt的余额
    public var usdtAvailable: Decimal {
        if let usdt = assets.first(where: { $0.asset == "USDT" }) {
            return usdt.availableBalance.defaultDecimal()
        }
        return 0.0
    }
    
    /// usdt的余额
    public var usdtBal: Decimal {
        if let usdt = assets.first(where: { $0.asset == "USDT" }) {
            return usdt.walletBalance.defaultDecimal()
        }
        return 0.0
    }
    
    /// usdc的余额
    public var usdcAvailable: Decimal {
        if let usdt = assets.first(where: { $0.asset == "USDC" }) {
            return usdt.availableBalance.defaultDecimal()
        }
        return 0.0
    }
    
    /// usdc的余额
    public var usdcBal: Decimal {
        if let usdt = assets.first(where: { $0.asset == "USDC" }) {
            return usdt.walletBalance.defaultDecimal()
        }
        return 0.0
    }
    
    /// 当前所有持仓
    @NIOLocked
    public var positions = [FeatureAccount.Position]()

    /// 至少成功拉过一次账户持仓，启动时空数组不能当空仓
    @NIOLocked
    public var positionsReady = false
    
    public func updateWith(_ update: FeatureAccountUpdate) {
        // 已经处理了后一条数据，这条是旧数据，直接抛弃
        if update.E < updatePositionTime {
            return
        }
        
        for asset in update.a.B {
            // 找到资产
            if let index = assets.firstIndex(where: { $0.asset == asset.a }) {
                // 更新资产
                var new = assets[index]
                new.crossWalletBalance = asset.cw
                new.walletBalance = asset.wb
                assets[index] = new
            } else {
                // 没找到对应的资产，加一个新的
                let new = FeatureAccount.Asset(
                    asset: asset.a,
                    walletBalance: asset.wb,
                    unrealizedProfit: "",
                    marginBalance: "",
                    maintMargin: "",
                    initialMargin: "",
                    positionInitialMargin: "",
                    openOrderInitialMargin: "",
                    crossWalletBalance: asset.cw,
                    crossUnPnl: "",
                    availableBalance: asset.wb,
                    maxWithdrawAmount: "",
                    updateTime: update.E
                )
                assets.append(new)
            }
        }
        
        for position in update.a.P {
            if let pa = position.pa.double, pa != 0 {
                // 找到持仓
                if let index = positions.firstIndex(where: { $0.symbol == position.s && $0.positionSide == position.ps }) {
                    // 更新资产
                    var new = positions[index]
                    new.positionAmt = position.pa
                    new.unrealizedProfit = position.up
                    new.positionSide = position.ps
                    new.isolatedWallet = position.iw
                    if !position.ep.isEmpty {
                        new.entryPrice = position.ep
                    }
                    positions[index] = new
                } else {
                    // 没找到对应的资产，加一个新的
                    let new = FeatureAccount.Position(
                        symbol: position.s,
                        positionSide: position.ps,
                        positionAmt: position.pa,
                        unrealizedProfit: position.up,
                        isolatedMargin: "",
                        notional: "",
                        isolatedWallet: position.iw,
                        initialMargin: "",
                        maintMargin: "",
                        updateTime: update.E,
                        entryPrice: position.ep
                    )
                    positions.append(new)
                }
            } else {
                // 没有持仓，只移除这一侧，避免双向时把另一侧一起清掉
                positions.removeAll(where: { $0.symbol == position.s && $0.positionSide == position.ps })
            }
        }
        
        log()
        
        updatePositionTime = update.E
        accountPublisher.send()
        
        // 移除没有数量的
        clearZeroPositions()
        
        isReady = true
        positionsReady = true
    }
    
    //    public func updateWith(_ balance: BalanceUpdate) {
    //        // 这里更新的信息不足，直接刷新一下好了
    //        refresh()
    //        balancePublisher.send()
    //    }
    
    public func refresh() {
        Task { [self] in
            do {
                let path = "GET /fapi/v3/account (HMAC SHA256)"
                let res = try await RestAPI.post(path: path, dataClass: FeatureAccount.self)
                if let acc = res.data as? FeatureAccount {
                    setAccount(acc)
                }
            } catch {
                logError("请求账户信息失败：\(error)")
            }
        }
    }
    
    func setAccount(_ acc: FeatureAccount) {
        account = acc
        assets = acc.assets
        positions = acc.positions ?? []
        clearZeroPositions()
        log(isRefresh: true)
        isReady = true
        positionsReady = true
    }
    
    func clearZeroPositions() {
        
        // 移除没有数量的
        positions.removeAll(where: { $0.positionAmt.defaultDouble() == 0 })
    }
    
    public func log(isRefresh: Bool = false) {
        // WS 推送频繁，只打印一行汇总；接口刷新时打印完整明细
        let availableAssets = assets.filter { ($0.availableBalance.double ?? 0) > 0 }
        if isRefresh {
            logInfo("接口刷新账户：\(availableAssets.count) 项资产，\(positions.count) 个持仓")
            for bl in availableAssets {
                logInfo("  资产 \(bl.asset)，总额：\(bl.walletBalance)，可用：\(bl.availableBalance)")
            }
            if !positions.isEmpty {
                for p in positions {
                    logInfo("  持仓 \(p.symbol)，数量：\(p.positionAmt)，方向：\(p.positionSide)")
                }
            }
        }
    }
    
    /// 清除全部仓位
    public func closeAllPosition() async throws {
        for p in positions {
            try await p.closePositionNow()
        }
    }
}
