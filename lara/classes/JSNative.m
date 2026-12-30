//
//  JSNative.m
//

#import "JSNative.h"
#import "cyanide_home/CHRemote.h"

#define CALL(fn, a, b, c, d) r_dlsym_call(R_TIMEOUT, fn, a, b, c, d, 0, 0, 0, 0)

// Originals of methods swizzled by scripts, so a later script can restore them.
// Only valid for the SpringBoard process they were read from.
static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *gOriginals;
static uint64_t gOriginalsGeneration;

static NSMutableDictionary *originals(void)
{
    uint64_t generation = remote_call_current_process_generation();
    if (!gOriginals || generation != gOriginalsGeneration) {
        gOriginals = [NSMutableDictionary dictionary];
        gOriginalsGeneration = generation;
    }
    return gOriginals;
}

bool jsn_begin(RemoteCall *proc)
{
    if (!ch_remote_begin_operation()) return false;
    ch_remote_set_session(proc);
    return true;
}

void jsn_end(void) { ch_remote_end_operation(); }

uint64_t jsn_msg_main(uint64_t obj, const char *sel,
                      uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3)
{
    return r_msg2_main(obj, sel, a0, a1, a2, a3);
}

bool jsn_call(const char *fn, const uint64_t *a, uint64_t *result)
{
    *result = r_dlsym_call(R_TIMEOUT, fn, a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]);
    return r_last_call_ok();
}

bool jsn_read(uint64_t addr, void *dst, uint64_t len)
{
    return ch_remote_read(addr, dst, len);
}

// Copies a C string out of the target. strdup first: strings in the shared
// cache cannot always be mapped directly.
static NSString *cstring(uint64_t ptr)
{
    if (!ptr) return nil;
    uint64_t copy = CALL("strdup", ptr, 0, 0, 0);
    if (!copy) return nil;
    uint64_t len = CALL("strlen", copy, 0, 0, 0);
    NSString *out = nil;
    if (len > 0 && len < 4096) {
        NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)len];
        if (ch_remote_read(copy, data.mutableBytes, len)) {
            out = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        }
    }
    r_free(copy);
    return out;
}

typedef struct {
    uint64_t cls;       // class to modify (the metaclass for "+" selectors)
    uint64_t sel;
    uint64_t method;
    uint64_t types;     // remote type encoding
    uint64_t argCount;
    char returnType;
} JSNMethod;

static bool lookup(const char *clsName, const char *selSpec, JSNMethod *m)
{
    bool classMethod = selSpec[0] == '+';
    if (selSpec[0] == '+' || selSpec[0] == '-') selSpec++;

    uint64_t cls = r_class(clsName);
    m->sel = r_sel(selSpec);
    if (!cls || !m->sel) return false;
    m->cls = classMethod ? CALL("object_getClass", cls, 0, 0, 0) : cls;
    if (!m->cls) return false;

    m->method = CALL("class_getInstanceMethod", m->cls, m->sel, 0, 0);
    if (!m->method) return false;
    m->types = CALL("method_getTypeEncoding", m->method, 0, 0, 0);
    m->argCount = CALL("method_getNumberOfArguments", m->method, 0, 0, 0);
    NSString *encoding = cstring(m->types);
    if (!encoding.length) return false;
    // Skip qualifiers such as const or oneway.
    NSString *bare = [encoding stringByTrimmingCharactersInSet:
                      [NSCharacterSet characterSetWithCharactersInString:@"rnNoORV"]];
    if (!bare.length) return false;
    m->returnType = (char)[bare characterAtIndex:0];
    return true;
}

NSString *jsn_swizzle(const char *cls, const char *sel,
                      const char *donorCls, const char *donorSel)
{
    JSNMethod target, donor;
    if (!lookup(cls, sel, &target)) return @"target class or method not found";
    if (!lookup(donorCls, donorSel, &donor)) return @"donor class or method not found";
    if (target.returnType != 'v' && target.returnType != donor.returnType) {
        return [NSString stringWithFormat:@"return types differ (target %c, donor %c)",
                target.returnType, donor.returnType];
    }
    if (donor.argCount > target.argCount) return @"donor takes more arguments than target";

    uint64_t imp = CALL("method_getImplementation", donor.method, 0, 0, 0);
    uint64_t original = CALL("method_getImplementation", target.method, 0, 0, 0);
    if (!imp || !original) return @"could not read implementations";

    NSString *key = [NSString stringWithFormat:@"%s %s", cls, sel];
    bool firstTime = originals()[key] == nil;
    if (firstTime) originals()[key] = @[ @(target.cls), @(target.sel), @(original), @(target.types) ];

    // class_replaceMethod, not method_setImplementation: if the method is
    // inherited this overrides it on this class only, not on the superclass.
    CALL("class_replaceMethod", target.cls, target.sel, imp, target.types);
    if (!r_last_call_ok()) {
        // It may or may not have run, so keep the saved original for unswizzle.
        return @"replace call failed; run r_unswizzle to be safe";
    }
    return nil;
}

static NSString *restore(NSString *key)
{
    NSArray<NSNumber *> *o = originals()[key];
    if (!o) return @"not swizzled in this SpringBoard session";
    CALL("class_replaceMethod", o[0].unsignedLongLongValue, o[1].unsignedLongLongValue,
         o[2].unsignedLongLongValue, o[3].unsignedLongLongValue);
    if (!r_last_call_ok()) return @"restore call failed";
    [originals() removeObjectForKey:key];
    return nil;
}

NSString *jsn_unswizzle(const char *cls, const char *sel)
{
    return restore([NSString stringWithFormat:@"%s %s", cls, sel]);
}

NSString *jsn_unswizzle_all(void)
{
    NSString *error = nil;
    for (NSString *key in originals().allKeys) {
        error = restore(key) ?: error;
    }
    return error;
}

NSString *jsn_string(uint64_t nsstring)
{
    if (!r_is_objc_ptr(nsstring)) return nil;
    return cstring(r_msg2(nsstring, "UTF8String", 0, 0, 0, 0));
}

NSString *jsn_class_name(uint64_t obj)
{
    if (!r_is_objc_ptr(obj)) return nil;
    return cstring(CALL("object_getClassName", obj, 0, 0, 0));
}

NSArray<NSString *> *jsn_methods(const char *clsName)
{
    uint64_t cls = r_class(clsName);
    if (!cls) return nil;
    uint64_t meta = CALL("object_getClass", cls, 0, 0, 0);
    NSMutableArray<NSString *> *out = [NSMutableArray array];

    for (int isMeta = 0; isMeta < 2; isMeta++) {
        uint64_t countPtr = CALL("calloc", 1, 8, 0, 0);
        if (!countPtr) return nil;
        uint64_t list = CALL("class_copyMethodList", isMeta ? meta : cls, countPtr, 0, 0);
        uint32_t count = 0;
        ch_remote_read(countPtr, &count, sizeof(count));
        r_free(countPtr);
        if (!list) continue;

        for (uint32_t i = 0; i < count && i < 2000; i++) {
            uint64_t method = 0;
            if (!ch_remote_read(list + i * sizeof(method), &method, sizeof(method))) break;
            uint64_t sel = CALL("method_getName", method, 0, 0, 0);
            NSString *name = cstring(CALL("sel_getName", sel, 0, 0, 0));
            NSString *types = cstring(CALL("method_getTypeEncoding", method, 0, 0, 0));
            if (name) {
                [out addObject:[NSString stringWithFormat:@"%@%@ %@",
                                isMeta ? @"+" : @"-", name, types ?: @"?"]];
            }
        }
        r_free(list);
    }
    return out;
}
