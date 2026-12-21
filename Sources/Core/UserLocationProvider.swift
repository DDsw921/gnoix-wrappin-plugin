//
//  UserLocationProvider.swift
//  WrapPinLocation
//
//  读取「这台 iPhone 的真实位置」。
//  只用于：进页面时把地图移到当前位置、以及地图上那颗蓝点。
//  不参与任何模拟逻辑——模拟目标永远是 selectedPlace。
//
//  权限文案由宿主 Gnoix 的 Info.plist 提供（已含 NSLocationWhenInUse /
//  AlwaysAndWhenInUse / Always / 旧版 UsageDescription 四个键），
//  插件是后加载的动态库，自己声明无效，也不需要声明。
//

import Foundation
import Combine
import CoreLocation

public final class UserLocationProvider: NSObject, ObservableObject {

    @Published public private(set) var coordinate: CLLocationCoordinate2D?
    @Published public private(set) var status: CLAuthorizationStatus = .notDetermined
    @Published public private(set) var errorText: String?

    private let manager = CLLocationManager()
    private var pending: ((CLLocationCoordinate2D) -> Void)?

    public override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        status = manager.authorizationStatus
    }

    public var isAuthorized: Bool {
        status == .authorizedWhenInUse || status == .authorizedAlways
    }

    /// 进页面时调一次：已授权就直接取一次；还没决定就弹系统权限框。
    /// `completion` 只在第一次拿到坐标时回调一次。
    public func requestOnce(completion: ((CLLocationCoordinate2D) -> Void)? = nil) {
        pending = completion
        status = manager.authorizationStatus
        switch status {
        case .notDetermined:
            // 授权结果会在 locationManagerDidChangeAuthorization 里继续
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            errorText = nil
            manager.requestLocation()
        case .denied, .restricted:
            errorText = "定位权限已关闭，可在「设置 → 隐私与安全性 → 定位服务」里给 Gnoix 打开"
            pending = nil
        @unknown default:
            pending = nil
        }
    }

    private func finish(with coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        let callback = pending
        pending = nil
        callback?(coordinate)
    }

    private func fail(_ text: String) {
        errorText = text
        pending = nil
    }
}

extension UserLocationProvider: CLLocationManagerDelegate {

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        status = manager.authorizationStatus
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            errorText = nil
            manager.requestLocation()
        case .denied, .restricted:
            fail("定位权限已关闭，可在「设置 → 隐私与安全性 → 定位服务」里给 Gnoix 打开")
        default:
            break
        }
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        finish(with: location.coordinate)
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        fail("取当前位置失败：\(error.localizedDescription)")
    }
}
