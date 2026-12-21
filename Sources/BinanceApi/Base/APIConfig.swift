//
//  File.swift
//
//
//  Created by zhtg on 2023/6/18.
//

import Foundation
import Crypto
import LoggingKit

public class PKCS8Ed25519Handler {
    
    // 从 PKCS#8 私钥中提取原始 Ed25519 私钥
    public static func extractPrivateKeyFromPKCS8(_ pkcs8Data: Data) throws -> Data {
        let bytes = [UInt8](pkcs8Data)
        
        guard bytes.count >= 48 else {
            throw NSError(domain: "PKCS8Error", code: 1, userInfo: [NSLocalizedDescriptionKey: "PKCS#8 data too short (\(bytes.count) bytes)"])
        }
        
        // 查找嵌套的 OCTET STRING (04 20)，里面是 32 字节的 Ed25519 私钥
        for i in 0..<(bytes.count - 34) {
            if bytes[i] == 0x04 && bytes[i + 1] == 0x20 {
                let keyStart = i + 2
                let keyEnd = keyStart + 32
                
                if keyEnd <= bytes.count {
                    let privateKeyData = Data(bytes[keyStart..<keyEnd])
                    if isValidEd25519PrivateKey(privateKeyData) {
                        logInfo("成功从 PKCS#8 提取 Ed25519 私钥（偏移量 \(i)）")
                        return privateKeyData
                    }
                }
            }
        }
        
        // 备选方案：尝试从固定位置提取（48 字节 PKCS#8 结构中私钥在 16-48）
        if bytes.count == 48 {
            let potentialKey = Data(bytes[16..<48])
            if isValidEd25519PrivateKey(potentialKey) {
                logInfo("使用备选方案提取 Ed25519 私钥")
                return potentialKey
            }
        }
        
        throw NSError(domain: "PKCS8Error", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not extract private key from PKCS#8 data"])
    }
    
    // 从 PKCS#8 公钥中提取原始 Ed25519 公钥
    public static func extractPublicKeyFromPKCS8(_ pkcs8Data: Data) throws -> Data {
        let bytes = [UInt8](pkcs8Data)
        
        guard bytes.count >= 35 else {
            throw NSError(domain: "PKCS8Error", code: 1, userInfo: [NSLocalizedDescriptionKey: "PKCS#8 public key data too short (\(bytes.count) bytes)"])
        }
        
        // 查找 BIT STRING (03 21) 后面的公钥数据
        for i in 0..<(bytes.count - 33) {
            if bytes[i] == 0x03 && bytes[i + 1] == 0x21 { // BIT STRING 长度 33
                let keyStart = i + 3 // 跳过 03 21 和 00 填充位
                let keyEnd = keyStart + 32
                
                if keyEnd <= bytes.count {
                    let publicKeyData = Data(bytes[keyStart..<keyEnd])
                    logInfo("成功从 PKCS#8 提取 Ed25519 公钥（偏移量 \(i)）")
                    return publicKeyData
                }
            }
        }
        
        // 备选方案：直接取最后 32 字节
        let last32Bytes = Data(bytes.suffix(32))
        logInfo("使用备选方案提取 Ed25519 公钥（取末尾 32 字节）")
        return last32Bytes
    }
    
    public static func isValidEd25519PrivateKey(_ data: Data) -> Bool {
        guard data.count == 32 else { return false }
        let bytes = [UInt8](data)
        return !bytes.allSatisfy { $0 == 0 }
    }
}

public enum APIKeyType: Sendable {
    case hmac
    case ed25519
}

public enum APIEnviroment: Sendable {
    case sandbox
    case production
}

/// api配置
/// https://developers.binance.com/docs/zh-CN/binance-spot-api-docs/rest-api/request-security
public class APIConfig {
    
    nonisolated(unsafe) public static let shared = APIConfig()
    
    public init() {
        
    }
    
    enum ConfigError: Error {
        case notSetup
    }
    
    // 从文件中读取配置文件
    public func set(_ apiKey: String, secretKey: String, keyType: APIKeyType = .hmac, apiEnv: APIEnviroment = .sandbox) throws {
        self.apiKey = apiKey
        self.secretKey = secretKey
        self.keyType = keyType
        self.apiEnviroment = apiEnv
        
        if keyType == .ed25519 {
            // 处理私钥
            try createKeyDatas()
        }
    }
    
    var apiEnviroment: APIEnviroment = .sandbox
    var keyType: APIKeyType = .hmac
    private var apiKey: String?
    private var secretKey: String?
    
    public func requireApiKey() throws -> String {
        if let apiKey {
            return apiKey
        }
        throw ConfigError.notSetup
    }
    
    public func requireSecretKey() throws -> String {
        if let secretKey {
            return secretKey
        }
        throw ConfigError.notSetup
    }
    
    private var privateKey: Curve25519.Signing.PrivateKey?
    private var publicKey: Curve25519.Signing.PublicKey?
    
    /// WebSocket API 专用的 Ed25519 apiKey（用于 session.logon），与 REST 的 HMAC key 相互独立
    private var wsAPIKey: String?
    /// WebSocket API 专用的 Ed25519 私钥（用于 session.logon 签名）
    private var wsPrivateKey: Curve25519.Signing.PrivateKey?
    
    public struct URLGroup {
        /// REST 接口的 baseURL
        public var httpBaseURL: String
        /// 行情流（market streams）的旧版 baseURL（兼容保留）。
        /// 注意：币安合约 2026-03 架构升级后，旧 /ws/ 端点只推送 public 类的流，
        /// market / private 类的流不再推送，需使用下面对应的分类端点。
        public var wsBaseURL: String
        /// WebSocket API 的 baseURL，用于 session.logon / userDataStream.subscribe / 下单等请求-响应式接口
        public var wsAPIBaseURL: String
        /// Public 类行情流 raw stream baseURL（如 @depth、@bookTicker）
        public var wsPublicBaseURL: String
        /// Market 类行情流 raw stream baseURL（如 @markPrice、@aggTrade、@kline 等）
        public var wsMarketBaseURL: String
        /// Private 类用户数据流 raw stream baseURL（拼接 listenKey 使用）
        public var wsPrivateBaseURL: String
    }
    
    public var spot: URLGroup {
        switch apiEnviroment {
        case .production:
            return URLGroup(httpBaseURL: "https://api.binance.com",
                            wsBaseURL: "wss://stream.binance.com:443/ws",
                            wsAPIBaseURL: "wss://ws-api.binance.com/ws-api/v3",
                            wsPublicBaseURL: "wss://stream.binance.com:443/ws",
                            wsMarketBaseURL: "wss://stream.binance.com:443/ws",
                            wsPrivateBaseURL: "wss://stream.binance.com:443/ws")
        case .sandbox:
            return URLGroup(httpBaseURL: "https://testnet.binance.vision",
                            wsBaseURL: "wss://stream.testnet.binance.vision/ws",
                            wsAPIBaseURL: "wss://testnet.binance.vision/ws-api/v3",
                            wsPublicBaseURL: "wss://stream.testnet.binance.vision/ws",
                            wsMarketBaseURL: "wss://stream.testnet.binance.vision/ws",
                            wsPrivateBaseURL: "wss://stream.testnet.binance.vision/ws")
        }
    }

    public var feature: URLGroup {
        switch apiEnviroment {
        case .production:
            return URLGroup(httpBaseURL: "https://fapi.binance.com",
                            wsBaseURL: "wss://fstream.binance.com/ws",
                            wsAPIBaseURL: "wss://ws-fapi.binance.com/ws-fapi/v1",
                            wsPublicBaseURL: "wss://fstream.binance.com/public/ws",
                            wsMarketBaseURL: "wss://fstream.binance.com/market/ws",
                            wsPrivateBaseURL: "wss://fstream.binance.com/private/ws")
        case .sandbox:
            return URLGroup(httpBaseURL: "https://testnet.binancefuture.com",
                            wsBaseURL: "wss://fstream.binancefuture.com/ws",
                            wsAPIBaseURL: "wss://testnet.binancefuture.com/ws-fapi/v1",
                            wsPublicBaseURL: "wss://fstream.binancefuture.com/public/ws",
                            wsMarketBaseURL: "wss://fstream.binancefuture.com/market/ws",
                            wsPrivateBaseURL: "wss://fstream.binancefuture.com/private/ws")
        }
    }

    /// 详情页沿用 future 这个名字
    public var future: URLGroup { feature }
    
    
    // 初始化 - 直接使用私钥文本内容
    func createKeyDatas() throws {
        
        // 将Base64编码的私钥字符串转换为Data
        guard let privateKeyData = Data(base64Encoded: try requireSecretKey()),
              let publicKeyData = Data(base64Encoded: try requireApiKey()) else {
            throw NSError(domain: "CryptoError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid private key format"])
        }
        
        // 创建私钥对象
        // 根据数据大小处理不同格式
        let rawPrivateKey = try PKCS8Ed25519Handler.extractPrivateKeyFromPKCS8(privateKeyData)
//        let rawPrivateKey = privateKeyData.prefix(32)
        self.privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: rawPrivateKey)
        
        // 创建私钥对象
        // 根据数据大小处理不同格式
        let rawPublicKey = try PKCS8Ed25519Handler.extractPublicKeyFromPKCS8(publicKeyData)
        self.publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: rawPublicKey)
        
//        self.publicKey = self.privateKey?.publicKey
    }
    
    // 创建签名
    public func createSignature(payload: String) throws -> String {
        guard let privateKey else {
            throw ConfigError.notSetup
        }
        let signatureData = try privateKey.signature(for: payload.data(using: .ascii)!)
        return signatureData.base64EncodedString()
    }
    
    // 验证签名
    public func verifySignature(payload: String, signature: String) throws -> Bool {
        guard let payloadData = payload.data(using: .ascii),
              let signatureData = Data(base64Encoded: signature) else {
            throw NSError(domain: "CryptoError", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid payload or signature format"])
        }
        
        guard let publicKey else {
            throw ConfigError.notSetup
        }
        
        return publicKey.isValidSignature(signatureData, for: payloadData)
    }
    
    // MARK: - WebSocket API Ed25519 key（session.logon 专用）
    
    /// 设置 WebSocket API 专用的 Ed25519 key（用于 session.logon）。
    /// 与 REST 的 HMAC key 独立，互不影响。
    /// - Parameters:
    ///   - apiKey: 币安分配的 Ed25519 API Key
    ///   - privateKeyPEM: Ed25519 私钥，PEM 格式（-----BEGIN PRIVATE KEY----- ... -----END PRIVATE KEY-----）或纯 base64
    public func setWSAPIKey(apiKey: String, privateKeyPEM: String) throws {
        self.wsAPIKey = apiKey
        let der = try APIConfig.pemToDER(privateKeyPEM)
        let rawPrivateKey = try PKCS8Ed25519Handler.extractPrivateKeyFromPKCS8(der)
        self.wsPrivateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: rawPrivateKey)
    }
    
    public func requireWSAPIKey() throws -> String {
        if let wsAPIKey {
            return wsAPIKey
        }
        throw ConfigError.notSetup
    }
    
    /// 用 WebSocket API 的 Ed25519 私钥对 payload 签名，返回 base64 字符串
    public func createWSSignature(payload: String) throws -> String {
        guard let wsPrivateKey else {
            throw ConfigError.notSetup
        }
        guard let data = payload.data(using: .utf8) else {
            throw ConfigError.notSetup
        }
        let signatureData = try wsPrivateKey.signature(for: data)
        return signatureData.base64EncodedString()
    }
    
    /// 把 PEM 格式（去掉头尾行）或纯 base64 转成 DER Data
    static func pemToDER(_ pem: String) throws -> Data {
        let base64 = pem
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .filter { !$0.hasPrefix("-----") }
            .joined()
        guard let data = Data(base64Encoded: base64) else {
            throw NSError(domain: "APIConfig", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "无法解析 PEM/base64 私钥"])
        }
        return data
    }
}
