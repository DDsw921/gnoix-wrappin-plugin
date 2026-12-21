//
//  PairingStore.swift
//  WrapPinLocation
//
//  RPPairing 记录的导入 / 导出 / 安全存储。
//
//  取证结论（WrapPin 字符串）：
//  - 「The pairing record is generated or checked on this iPhone, then stored only in its Keychain.」
//  - 「On iOS 18–26, use idevice_pair on a computer once to create a Remote pairing file.」
//  - 导入时校验「public and private keys do not match」「That is not a valid RPPairing file.」
//  这里用 Keychain（kSecClassGenericPassword）存字节，绝不写明文到沙盒文件。
//

import Foundation
import Security
import CryptoKit
import GnoixPluginKit

public struct PairingRecord: Equatable {
    public var data: Data
    public var importedAt: Date
    public var deviceUDID: String?
    public var deviceName: String?
    public var serialNumber: String?
    public var model: String?
    /// pairing 记录里的 identifier（RPPairing 下是 host id，不是设备 UDID）
    public var recordIdentifier: String?

    public var summary: String {
        if let name = deviceName, !name.isEmpty { return name }
        if let udid = deviceUDID, !udid.isEmpty { return String(udid.prefix(12)) + "…" }
        if let id = recordIdentifier, !id.isEmpty { return String(id.prefix(12)) + "…" }
        return "已导入的配对记录"
    }
}

public enum PairingError: LocalizedError {
    case notAPlist
    case invalidRecord(String)
    case keychain(OSStatus)
    case empty

    public var errorDescription: String? {
        switch self {
        case .notAPlist:
            return "这不是有效的属性列表文件"
        case .invalidRecord(let detail):
            return "这不是有效的 RPPairing 文件：\(detail)"
        case .keychain(let status):
            return "配对记录写入钥匙串失败（\(status)）"
        case .empty:
            return "还没有配对记录"
        }
    }
}

public final class PairingStore {

    public static let keychainService = "com.gnoix.plugin.wrappin.pairing"
    private static let account = "rppairing"

    private let defaultsKey = "wrappin.pairing.meta"
    private let defaults: GnoixPreferencesProviding
    private let logger: GnoixLogging

    public init(preferences: GnoixPreferencesProviding, logger: GnoixLogging) {
        self.defaults = preferences
        self.logger = logger
    }

    // MARK: 读写

    public func load() -> PairingRecord? {
        guard let data = readKeychain() else { return nil }
        let meta = (defaults.object(forKey: defaultsKey) as? [String: Any]) ?? [:]
        return PairingRecord(
            data: data,
            importedAt: (meta["importedAt"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date(),
            deviceUDID: meta["udid"] as? String,
            deviceName: meta["name"] as? String,
            serialNumber: meta["serial"] as? String,
            model: meta["model"] as? String,
            recordIdentifier: meta["identifier"] as? String
        )
    }

    /// 导入前先做结构校验，再写入 Keychain。
    @discardableResult
    public func importRecord(from data: Data) throws -> PairingRecord {
        let info = try Self.inspect(data)
        try writeKeychain(data)

        let meta: [String: Any] = [
            "importedAt": Date().timeIntervalSince1970,
            "udid": info.udid ?? "",
            "name": info.name ?? "",
            "serial": info.serial ?? "",
            "model": info.model ?? "",
            "identifier": info.recordIdentifier ?? ""
        ]
        defaults.set(meta, forKey: defaultsKey)
        let label = info.udid ?? info.recordIdentifier ?? "unknown"
        logger.log("[WrapPin] 已导入 RPPairing（\(label)，altIRK=\(info.hasAltIRK ? "有" : "无")）",
                   level: .info, tag: "pairing")

        return PairingRecord(data: data,
                             importedAt: Date(),
                             deviceUDID: info.udid,
                             deviceName: info.name,
                             serialNumber: info.serial,
                             model: info.model,
                             recordIdentifier: info.recordIdentifier)
    }

    public func remove() {
        SecItemDelete(baseQuery() as CFDictionary)
        defaults.removeObject(forKey: defaultsKey)
    }

    // MARK: 校验

    public struct Inspection {
        public var udid: String?
        public var name: String?
        public var serial: String?
        public var model: String?
        public var recordIdentifier: String?
        public var hasAltIRK: Bool = false
    }

    /// RPPairing 是 plist（XML 或二进制）。实际存在两套键名，都要认：
    ///
    ///  A) `idevice_pair`（jkcoxson/idevice）生成的 .rppairing：
    ///     `public_key` / `private_key`（Ed25519，各 32 字节）/ `identifier` / `alt_irk`（16 字节）
    ///  B) Apple 原生 .mobiledevicepairing：
    ///     `altIRK` / `remotepairing_udid` / `UniqueDeviceID` / `remotepairing_serial_number` / `DeviceName` / `model`
    ///
    /// 硬门槛是「Ed25519 密钥对存在且自洽」——pair-verify 要用它签名，密钥对不匹配一定连不上。
    /// altIRK 只做长度校验，缺失不拦（部分生成器不写它）。
    public static func inspect(_ data: Data) throws -> Inspection {
        guard !data.isEmpty else { throw PairingError.empty }
        let dict = try plistDictionary(from: data)

        let publicKey = firstData(dict, ["public_key", "publicKey", "PublicKey"])
        let privateKey = firstData(dict, ["private_key", "privateKey", "PrivateKey"])
        let altIRK = firstData(dict, ["alt_irk", "altIRK", "AltIRK"])

        // 只有 altIRK、没有密钥对 → 典型的 Lockdown 配对记录，RPPairing 隧道用不了
        if publicKey == nil || privateKey == nil {
            if altIRK != nil {
                throw PairingError.invalidRecord(
                    "这是 Lockdown 配对记录（只有 altIRK，没有 Ed25519 密钥对），RPPairing 隧道连不上。"
                    + "请在电脑上用 idevice_pair 选「Remote pairing」重新生成"
                )
            }
            throw PairingError.invalidRecord("缺少 Ed25519 密钥对（public_key / private_key）")
        }

        if let p = publicKey, p.count != 32 {
            throw PairingError.invalidRecord("public_key 应为 32 字节，实际 \(p.count)")
        }
        if let k = privateKey, k.count != 32 {
            throw PairingError.invalidRecord("private_key 应为 32 字节，实际 \(k.count)")
        }
        if let irk = altIRK, irk.count != 16 {
            throw PairingError.invalidRecord("altIRK 应为 16 字节，实际 \(irk.count)")
        }

        // 密钥自洽性：由私钥推导公钥再比对（WrapPin 的报错文案就是 "public and private keys do not match"）
        if let k = privateKey, let p = publicKey {
            guard let seed = try? Curve25519.Signing.PrivateKey(rawRepresentation: k) else {
                throw PairingError.invalidRecord("private_key 不是合法的 Ed25519 私钥")
            }
            guard seed.publicKey.rawRepresentation == p else {
                throw PairingError.invalidRecord("public 与 private 密钥不匹配（文件可能被改过或不是同一对）")
            }
        }

        return Inspection(
            udid: firstString(dict, ["remotepairing_udid", "UniqueDeviceID", "udid"]),
            name: firstString(dict, ["DeviceName", "device_name"]),
            serial: firstString(dict, ["remotepairing_serial_number", "SerialNumber"]),
            model: firstString(dict, ["model", "ProductType"]),
            recordIdentifier: firstString(dict, ["identifier", "host_id", "hostID"]),
            hasAltIRK: altIRK != nil
        )
    }

    // MARK: plist 解析容错

    private static func plistDictionary(from data: Data) throws -> [String: Any] {
        if let dict = parsePlist(data) { return dict }

        // 剪贴板里常常粘了多段 plist（比如同一份文件贴了两遍）→ 只取第一个完整的 <plist>…</plist>
        if let text = String(data: data, encoding: .utf8),
           let start = text.range(of: "<plist"),
           let end = text.range(of: "</plist>", range: start.lowerBound..<text.endIndex) {
            let slice = String(text[start.lowerBound..<end.upperBound])
            if let dict = parsePlist(Data(slice.utf8)) { return dict }
        }
        throw PairingError.notAPlist
    }

    private static func parsePlist(_ data: Data) -> [String: Any]? {
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: &format),
              let dict = plist as? [String: Any] else { return nil }
        return dict
    }

    /// 取 Data 字段：既接受 <data>，也接受 base64 字符串（有人会把值贴成文本）。
    private static func firstData(_ dict: [String: Any], _ keys: [String]) -> Data? {
        for key in keys {
            if let d = dict[key] as? Data, !d.isEmpty { return d }
            if let s = dict[key] as? String, let d = Data(base64Encoded: s), !d.isEmpty { return d }
        }
        return nil
    }

    private static func firstString(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let s = dict[key] as? String, !s.isEmpty { return s }
            if let d = dict[key] as? Data, let s = String(data: d, encoding: .utf8), !s.isEmpty { return s }
        }
        return nil
    }

    // MARK: Keychain

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.account
        ]
    }

    private func readKeychain() -> Data? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    private func writeKeychain(_ data: Data) throws {
        var query = baseQuery()
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        SecItemDelete(baseQuery() as CFDictionary)
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw PairingError.keychain(status) }
    }
}
