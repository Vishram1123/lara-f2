//
//  JSNative.h
//  Native helpers behind the extended JavaScript bridge (C calls, method
//  swizzling, memory inspection). See docs/JS_BRIDGE.md.
//

#import <Foundation/Foundation.h>
#import "../kexploit/TaskRop/RemoteCall.h"

NS_ASSUME_NONNULL_BEGIN

/// Binds the helpers to `proc` and holds off RemoteCall teardown.
/// Every successful begin must be paired with jsn_end().
bool jsn_begin(RemoteCall *proc);
void jsn_end(void);

uint64_t jsn_msg_main(uint64_t obj, const char *sel,
                      uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3);
/// `args` points to exactly 8 values.
bool jsn_call(const char *fn, const uint64_t *args, uint64_t *result);
bool jsn_read(uint64_t addr, void *dst, uint64_t len);

/// Selectors take a "+" (class method) or "-" (instance method, default) prefix.
/// All of these return nil on success or an error message.
NSString * _Nullable jsn_swizzle(const char *cls, const char *sel,
                                 const char *donorCls, const char *donorSel);
NSString * _Nullable jsn_unswizzle(const char *cls, const char *sel);
NSString * _Nullable jsn_unswizzle_all(void);

NSString * _Nullable jsn_string(uint64_t nsstring);
NSString * _Nullable jsn_class_name(uint64_t obj);
/// "-selector typeEncoding" for each method the class itself declares.
NSArray<NSString *> * _Nullable jsn_methods(const char *cls);

NS_ASSUME_NONNULL_END
