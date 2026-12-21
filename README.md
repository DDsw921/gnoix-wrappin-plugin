# 模拟定位 · Gnoix 插件（WrapPin 功能移植）

把 **WrapPin 1.0.29**（`com.suversal.wrappin`，端内 iOS 模拟定位）的核心能力重做成 Gnoix 的
`.gnoixplugin` 模块：地图选点、搜索、收藏、步行/驾车路线、GPX 轨迹、定点与路线模拟、恢复真实位置。

- 插件 id：`wrappin.location`
- 契约版本：`apiVersion = 1`（对应宿主 `ModulePluginLoader.apiVersion`）
- 入口类：`WrapPinLocationPlugin`（`@objc`，实现 `GnoixPluginEntryPoint`）
- 二进制：`WrapPinLocation.framework/WrapPinLocation`

> 这是**功能重写**，不是反编译搬代码：没有引用 WrapPin 的任何二进制、字符串表或资源，
> 只复用它背后那套公开系统服务（RPPairing 隧道 → RSD → DVT `LocationSimulation`）。

---

## 1. 它靠什么工作

```
┌──────────────────────────── Gnoix 宿主进程 ────────────────────────────┐
│  WrapPinLocationPlugin.register()                                      │
│        └─ ModuleRegistry.register(WrapPinModule)                       │
│                                                                        │
│  RootView (SwiftUI + MapKit)                                           │
│        └─ WrapPinViewModel                                             │
│              └─ LocationSession  ──每秒下发──┐                          │
│                    ├─ TunnelController        │                        │
│                    │     └─ 10.7.0.1 回环通道 │                        │
│                    └─ DeviceLink              │                        │
│                          └─ IDevice.framework（宿主自带）              │
│                                ├─ tunnel_create_rppairing              │
│                                ├─ remote_server_connect_rsd            │
│                                └─ location_simulation_set / clear      │
└────────────────────────────────────────────────────────────────────────┘
```

关键点：**不自己实现协议栈**。Gnoix 宿主已经随包提供 `Frameworks/IDevice.framework`
（`idevice.h` 里就有 `tunnel_create_rppairing`、`remote_server_connect_rsd`、
`location_simulation_new/set/clear`），插件通过 `dlopen + dlsym` 调用它。
这正是 WrapPin 内部用的同一套服务，只是它把 Rust 库静态链接进了自己的可执行文件。

通道（到 `10.7.0.1` 的 utun）复用宿主自带的 `GnoixLoopbackTunnel`：它在 `10.7.0.2` 建网卡、
把发往 `10.7.0.1` 的包源/目的互换后反射回本机内核，于是 `remoted(49152)`、`lockdownd(62078)`
的真实 TCP 握手在设备上可用。外部通道（LocalDevVPN、代理类 App）同样能跑，插件只做可达性探测。

---

## 2. 功能对照

| WrapPin 功能 | 插件实现 | 说明 |
|---|---|---|
| 地图选点 / 拖动选点 | ✅ `RootView` + `MapReader` 点击取坐标 | 点图后自动反查地址 |
| 地点搜索（国内 / 海外） | ✅ `GeocodingService` | Geoapify（可选 Key）+ Apple CLGeocoder 兜底 |
| 粘贴坐标 `35.6586, 139.7454` | ✅ `SimCoordinate.parse` | 优先于网络请求 |
| 收藏 / 历史 / 最近搜索 | ✅ `FavouritesStore` | JSON 落在模块目录，可排序、可清空 |
| 定点模拟 | ✅ `LocationSession.startFixed` | 活动会话中换点不重建连接 |
| 步行路线（悠闲/正常/快速） | ✅ `RouteBuilder.roadRoute(.walking)` | MKDirections 分段拼接 |
| 驾车路线（5–240 km/h） | ✅ 同上 `.automobile` + 自定义速度滑杆 | 途经点上限 10（同 WrapPin 提示） |
| 直线路线（长轨迹） | ✅ `RouteBuilder.straightLine` | 不做路网限制 |
| GPX 导入（≤5 MB / ≤10000 点） | ✅ `GPXParser` | 轨迹段选择、WGS84 默认 |
| 路线进度 / 剩余 / ETA | ✅ `RoutePath` | 每秒推进，按速度换算 |
| 暂停 / 继续 | ✅ `pause()` / `resume()` | |
| 停止并恢复真实位置 | ✅ `stopAndRestore()` | 清 `LocationSimulation` 后断链 |
| 连接检查 / 诊断 | ✅ 设置页「运行检查」 | 打印 FFI、通道、49152/62078 可达性 |
| 坐标基准 WGS84 / GCJ-02 | ✅ `CoordinateConverter` | 国内地图点写入前换算 |
| 后台保活 | ⚠️ 条件可用 | 依赖宿主 Info.plist 是否声明定位用途 |
| 端内配对（Bonjour 广播 + PIN） | ⛔ v1 未做 | 见下节，v1 走「电脑生成 RPPairing → 端内导入」 |
| Shortcuts / AppIntents、遥测 | ⛔ 不做 | 宿主已有自己的自动化与统计，插件不重复实现 |

---

## 3. 编译与安装

### 第 1 步：准备 GnoixPluginKit SDK

插件必须编译在**宿主自己的** `GnoixPluginKit` 模块上（`GnoixModule` / `ModuleRegistry` /
`GnoixPluginEntryPoint` 等协议都在里面）。不能用源码副本重新编一份——那样
`ModuleRegistry.shared` 会变成插件自己的单例，注册结果宿主看不见。

二选一：

1. 从 Gnoix 工程导出：在 Xcode 里对 `PluginKit` target 打开
   `BUILD_LIBRARY_FOR_DISTRIBUTION = YES`，`xcodebuild -sdk iphoneos -arch arm64` 编出
   `GnoixPluginKit.swiftmodule` + `GnoixPluginKit.framework`，放到一个目录；
2. 若你手上的 Gnoix 安装包里带 `GnoixPluginKit.framework`，直接用那个目录。

### 第 2 步：编译

```bash
GNOIX_PLUGINKIT=/path/to/GnoixPluginKit ./Build/build.sh
```

脚本做的事：`swiftc -target arm64-apple-ios17.0 -emit-library`
→ `-Xlinker -undefined -Xlinker dynamic_lookup`（GnoixPluginKit 符号在 dlopen 时由宿主解析）
→ 生成 `build/WrapPinLocation.framework` → ad-hoc 签名。

### 第 3 步：打包

```bash
./Build/package.sh
# → build/WrapPinLocation.gnoixplugin（含 manifest.json + framework）
```

### 第 4 步：装进 Gnoix

1. Gnoix → 插件管理 → 导入 `WrapPinLocation.gnoixplugin`；
2. 若宿主是**分发证书**模式（无 `get-task-allow`），Documents 下的动态库会被沙盒拦 mmap，
   需要用插件页的「内嵌插件并重签安装」把它塞进 `Gnoix.app/Frameworks` 后重启；
3. 打开「模拟定位」Tab → 配对 → 导入 RPPairing → 选点 → 定点模拟。

### 配对文件怎么来（v1）

电脑上装 `idevice_pair`（jkcoxson/idevice），手机连线，选 **Remote pairing（RPPairing）**
生成文件，传到手机后在本插件「配对」页导入。SideStore 的 `.mobiledevicepairing` 不能替代。

---

## 4. 已知限制（务必先读）

1. **本仓库代码未在真机上跑过**。写它的机器是 Windows，没有 Xcode，也没有 iPhone。
   FFI 调用序列与 `idevice.h` 逐条对齐，但 `tunnel_create_rppairing` 的 PIN 回调、
   `remote_server_connect_rsd` 的超时行为只能在设备上验证。
2. **v1 不做端内配对**。`pairable_host_prepare` + Bonjour 广播 + `pairable_host_accept_fd`
   需要 `NWListener` 接收设备回连并展示 6 位 PIN，属于独立子系统；v1 先走「电脑生成、端内导入」，
   和 WrapPin 在 iOS 18–26 的做法一致。
3. **后台保活是条件能力**。插件改不了宿主 Info.plist，若 Gnoix 没声明
   `NSLocationWhenInUseUsageDescription`，请求定位权限会直接崩，所以代码先检查 key，
   缺失时静默禁用，只影响「锁屏后继续走」，不影响前台模拟。
4. **回环扩展 bundle id 可能要手填**。默认按 `<宿主 bundle id>.loopbacktunnel` 推导，
   并在已安装 VPN 配置里找带 `loopback` 字样的 provider；都对不上就在设置里手填。
5. **iOS 16 及以下**走 lockdown 路径，需要先挂载开发者镜像，且只能做定点（`set`/`clear`）。

---

## 5. 真机验证清单（按顺序做，别跳）

| # | 步骤 | 期望 | 失败时先看 |
|---|---|---|---|
| 1 | 设置页「运行检查」 | `IDevice.framework：已加载` + 打印路径 | 宿主版本是否带 `Frameworks/IDevice.framework` |
| 2 | 打开回环通道（宿主 VPN 或 LocalDevVPN） | `49152：可达` | `utun` 是否在、扩展是否被系统拒 |
| 3 | 导入 RPPairing | 显示设备名/UDID 前 16 位 | 文件是否 `Remote pairing` 类型 |
| 4 | 定点模拟 | 状态变「定点模拟中」，地图出现蓝点 | `tunnel_create_rppairing` 报错文本 |
| 5 | 切到别的 App 再回来 | 模拟仍在，蓝点位置不变 | 后台保活是否可用 |
| 6 | 活动会话中换点 | 位置直接跳过去，不重建连接 | — |
| 7 | 步行路线 | 每秒推进，ETA 递减 | MKDirections 是否返回路线 |
| 8 | GPX（>5 MB / >10000 点） | 明确报错，不卡死 | `GPXError` 分支 |
| 9 | 停止并恢复 | 回到真实位置 | `location_simulation_clear` 是否成功 |

## 6. 合规

- 只使用系统公开服务（RemotePairing / RSD / DVT），不注入进程、不绕过沙盒、不改系统。
- 不包含 WrapPin 的任何代码、图片、字符串或密钥；Geoapify Key 需用户自填。
- 插件不采集、不上传位置与配对数据；诊断文本只在本地展示。
