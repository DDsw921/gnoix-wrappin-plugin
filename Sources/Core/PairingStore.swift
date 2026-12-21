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
import GnoixPluginKit

public struct PairingRecord: Equatable {
    public var data: Data
    public var importedAt: Date
    public var deviceUDID: String?
    public var deviceName: String?
    public var serialNumber: String?
    public var model: String?

    public var summary: String {
        if let name = deviceName, !name.isEmpty { return name }
        if let udid = deviceUDID, !udid.isEmpty { return String(udid.prefix(12)) + "…" }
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
            model: meta["model"] as? String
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
            "model": info.model ?? ""
        ]
        defaults.set(meta, forKey: defaultsKey)
        logger.log("[WrapPin] 已导入 RPPairing（\(info.udid ?? "unknown")）", level: .info, tag: "pairing")

        return PairingRecord(data: data,
                             importedAt: Date(),
                             deviceUDID: info.udid,
                             deviceName: info.name,
                             serialNumber: info.serial,
                             model: info.model)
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
    }

    /// RPPairing 是 plist（XML 或二进制），关键字段与 WrapPin 一致：
    /// remotepairing_udid / remotepairing_serial_number / altIRK / accountID / model
    public static func inspect(_ data: Data) throws -> Inspection {
        guard !data.isEmpty else { throw PairingError.empty }
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: &format),
              let dict = plist as? [String: Any] else {
            throw PairingError.notAPlist
        }

        let udid = dict["remotepairing_udid"] as? String ?? dict["UniqueDeviceID"] as? String
        let serial = dict["remotepairing_serial_number"] as? String ?? dict["SerialNumber"] as? String
        let model = dict["model"] as? String ?? dict["ProductType"] as? String
        let name = dict["DeviceName"] as? String

        // 结构门槛：至少要有设备标识或 altIRK，否则后续 pair-verify 一定失败
        let hasIdentity = dict["altIRK"] != nil
            || dict["remotepairing_udid"] != nil
            || dict["UniqueDeviceID"] != nil
        guard hasIdentity else {
            throw PairingError.invalidRecord("缺少 altIRK / 设备标识")
        }

        return Inspection(udid: udid, name: name, serial: serial, model: model)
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
