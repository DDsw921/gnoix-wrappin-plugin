//
//  WrapPinFFI.h
//  WrapPinLocation
//
//  把宿主 IDevice.framework 需要的 C 类型带进 Swift。
//
//  1) IdeviceFfiError —— Swift 里自定义的 struct 不是 C 可表示类型，写进
//     @convention(c) 函数指针会直接报 "not representable in Objective-C"。
//     宿主的 idevice.h 定义的是：
//         typedef struct IdeviceFfiError { int32_t code; int32_t sub_code; const char *message; }
//     这里复刻同一布局（字段名用 camelCase 只是为了 Swift 侧可读，不影响 ABI）。
//
//  2) CRsdService —— rsd_get_service_info 返回的服务描述，我们只关心 port，
//     但必须按原布局声明，否则按偏移取字段会读错位置。
//
//  3) plist_t —— libplist 的不透明指针。
//

#ifndef WRAPPIN_FFI_H
#define WRAPPIN_FFI_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

typedef struct WPFfiError {
    int32_t code;
    int32_t subCode;
    const char *message;
} WPFfiError;

/// libplist 的不透明句柄。
typedef void *WPplist;

/// 与 idevice.h 的 CRsdService 完全一致的字段顺序。
typedef struct WPCRsdService {
    char *name;
    char *entitlement;
    uint16_t port;
    bool uses_remote_xpc;
    size_t features_count;
    char **features;
    int64_t service_version;
} WPCRsdService;

/// 与 idevice.h 的 CRsdServiceArray 完全一致。
typedef struct WPCRsdServiceArray {
    WPCRsdService *services;
    size_t count;
} WPCRsdServiceArray;

#endif
