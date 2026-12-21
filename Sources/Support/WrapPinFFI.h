//
//  WrapPinFFI.h
//  WrapPinLocation
//
//  只为一件事存在：把 IdeviceFfiError 的 C 布局带进 Swift。
//
//  Swift 里自定义的 struct 不是 C 可表示类型，写进 @convention(c) 函数指针会直接报
//  "not representable in Objective-C"。而宿主的 idevice.h 定义的是：
//      typedef struct IdeviceFfiError { int32_t code; int32_t sub_code; const char *message; }
//  这里复刻同一布局（字段名用 camelCase 只是为了 Swift 侧可读，不影响 ABI），
//  再经 -import-objc-header 导入，函数指针就合法了。
//

#ifndef WRAPPIN_FFI_H
#define WRAPPIN_FFI_H

#include <stdint.h>

typedef struct WPFfiError {
    int32_t code;
    int32_t subCode;
    const char *message;
} WPFfiError;

#endif
