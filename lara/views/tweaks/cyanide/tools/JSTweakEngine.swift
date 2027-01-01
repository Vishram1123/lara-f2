//
//  JSTweakEngine.swift
//  lara
//
//  JavaScriptCore runner for QuickLoader / RepoTweaks scripts.
//  Uses lara's existing RemoteCall primitives (remote_sel / remote_getClass /
//  remote_msg / remote_NSString) and lara's VFS page-zero primitive.
//  Timer/queue lifecycle follows Cyanide's QuickLoader (AGPL-3.0).
//

import Foundation
import JavaScriptCore
import UIKit

let cyRemoteLock = NSRecursiveLock()
private let cyMaterialKitAssetsPath = "/System/Library/PrivateFrameworks/MaterialKit.framework/Assets.car"

private final class JinsbHook {
    let className: String
    let selector: String
    let fn: JSValue
    var lastArgs: [JSValue] = []
    var hasLastArgs = false

    init(className: String, selector: String, fn: JSValue) {
        self.className = className
        self.selector = selector
        self.fn = fn
    }
}

final class JSTweakEngine {
    private let label: String
    private let queue: DispatchQueue
    private let stateLock = NSRecursiveLock()
    private var generation: UInt64 = 1
    private var shuttingDown = false
    private var context: JSContext?
    private var timers: [Int: DispatchSourceTimer] = [:]
    private var nextTimerID = 0
    private var values: [String: String] = [:]
    private var prefTypes: [String: String] = [:]
    private var selCache: [String: UInt64] = [:]
    private var classCache: [String: UInt64] = [:]
    private var logHandler: ((String) -> Void)?

    // jinsb compatibility state (owned by `queue`; guarded by stateLock)
    private var jinsbPrefsHandlers: [JSValue] = []
    private var jinsbSwitchHandlers: [JSValue] = []
    private var jinsbWhenGone: [(target: UInt64, selector: String, arg: UInt64)] = []
    private var jinsbRetained: [UInt64] = []
    private var jinsbTypeCache: [String: String] = [:]
    private var jinsbHooks: [JinsbHook] = []
    private var hookRefreshTimer: DispatchSourceTimer?

    init(label: String) {
        self.label = label
        self.queue = DispatchQueue(label: "com.roooot.lara.jstweak.\(label)")
        self.logHandler = { message in
            laramgr.shared.logmsg("(js) \(message)")
        }
    }

    deinit {
        cancelAllTimers()
    }

    var hasActiveTimers: Bool {
        withState { !timers.isEmpty || hookRefreshTimer != nil }
    }

    func setLogHandler(_ handler: @escaping (String) -> Void) {
        logHandler = handler
    }

    private func log(_ message: String) {
        if let handler = logHandler {
            handler(message)
        } else {
            cyLog("[\(label)] \(message)")
        }
    }

    private func withState<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private func isActive(_ gen: UInt64) -> Bool {
        withState { !shuttingDown && generation == gen }
    }

    private func cancelAllTimers() {
        stateLock.lock()
        let sources = timers.values
        timers.removeAll()
        let hookTimer = hookRefreshTimer
        hookRefreshTimer = nil
        stateLock.unlock()
        for source in sources {
            source.cancel()
        }
        hookTimer?.cancel()
    }

    private func bumpGeneration(shuttingDown down: Bool) -> UInt64 {
        stateLock.lock()
        generation &+= 1
        if generation == 0 { generation = 1 }
        shuttingDown = down
        let gen = generation
        stateLock.unlock()
        return gen
    }

    func run(script: String, name: String, values: [String: String],
             prefTypes: [String: String] = [:],
             completion: ((Bool) -> Void)? = nil) {
        let gen = bumpGeneration(shuttingDown: false)
        withState {
            self.values = values
            self.prefTypes = prefTypes
            self.selCache.removeAll()
            self.classCache.removeAll()
            self.jinsbTypeCache.removeAll()
        }
        cancelAllTimers()
        queue.async { [weak self] in
            guard let self else { return }
            guard self.isActive(gen) else { return }
            guard self.activeRemote() != nil else {
                self.log("[\(name)] skipped: RemoteCall is not initialized")
                DispatchQueue.main.async { completion?(false) }
                return
            }
            guard ch_remote_begin_operation() else {
                self.log("[\(name)] skipped: lifecycle is draining RemoteCall")
                DispatchQueue.main.async { completion?(false) }
                return
            }
            defer { ch_remote_end_operation() }
            self.withState {
                self.jinsbPrefsHandlers.removeAll()
                self.jinsbSwitchHandlers.removeAll()
                self.jinsbWhenGone.removeAll()
                self.jinsbRetained.removeAll()
                self.jinsbHooks.removeAll()
            }
            self.log("[\(name)] initializing JS environment")
            let ctx = JSContext()
            guard let ctx else {
                self.log("[\(name)] failed to create JSContext")
                DispatchQueue.main.async { completion?(false) }
                return
            }
            ctx.exceptionHandler = { _, exception in
                self.log("[\(name)] JS ERROR: \(exception?.toString() ?? "unknown")")
            }
            self.installBridge(into: ctx, gen: gen, name: name)
            self.withState { self.context = ctx }
            self.log("[\(name)] executing script")
            _ = ctx.evaluateScript(script)
            let failed = ctx.exception != nil
            if failed {
                self.log("[\(name)] execution failed")
            } else {
                self.log("[\(name)] execution complete")
            }
            DispatchQueue.main.async { completion?(!failed) }
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { DispatchQueue.main.async { completion?() }; return }
            let op = ch_remote_begin_operation()
            if op {
                let ctx = self.withState { self.context }
                let switches = self.withState { self.jinsbSwitchHandlers }
                if let ctx {
                    for fn in switches {
                        _ = fn.call(withArguments: [false])
                        if ctx.exception != nil { ctx.exception = nil }
                    }
                }
                self.applyWhenGone()
            }
            _ = self.bumpGeneration(shuttingDown: true)
            self.cancelAllTimers()
            let retained = self.withState { self.jinsbRetained }
            // Never schedule main-thread releases while lara is backgrounded
            // or tearing RemoteCall down; leaking a few handles in SpringBoard
            // is far cheaper than a deadlocked main run loop.
            if op, self.activeRemote() != nil {
                for h in retained where h != 0 { ch_r_release_main_async(h) }
            }
            if op { ch_remote_end_operation() }
            self.withState {
                self.context = nil
                self.selCache.removeAll()
                self.classCache.removeAll()
                self.jinsbTypeCache.removeAll()
                self.jinsbPrefsHandlers.removeAll()
                self.jinsbSwitchHandlers.removeAll()
                self.jinsbWhenGone.removeAll()
                self.jinsbRetained.removeAll()
                self.jinsbHooks.removeAll()
            }
            DispatchQueue.main.async { completion?() }
        }
    }

    /// Update preference values while a jinsb-style tweak is running and fire
    /// onPrefs() callbacks (same semantics as jinsb's prefs change hook).
    func updateValues(_ newValues: [String: String]) {
        withState { self.values = newValues }
        queue.async { [weak self] in
            guard let self else { return }
            guard let ctx = self.withState({ self.context }) else { return }
            guard ch_remote_begin_operation() else { return }
            defer { ch_remote_end_operation() }
            let handlers = self.withState { self.jinsbPrefsHandlers }
            for fn in handlers {
                _ = fn.call(withArguments: [])
                if ctx.exception != nil {
                    self.log("[\(self.label)] onPrefs error: \(ctx.exception!.toString() ?? "?")")
                    ctx.exception = nil
                }
            }
        }
    }

    /// Deliver an on/off switch event to a running jinsb-style tweak.
    func setTweakActive(_ active: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let ctx = self.withState({ self.context }) else { return }
            guard ch_remote_begin_operation() else { return }
            defer { ch_remote_end_operation() }
            let handlers = self.withState { self.jinsbSwitchHandlers }
            for fn in handlers {
                _ = fn.call(withArguments: [NSNumber(value: active)])
                if ctx.exception != nil {
                    self.log("[\(self.label)] onSwitch error: \(ctx.exception!.toString() ?? "?")")
                    ctx.exception = nil
                }
            }
        }
    }

    private func applyWhenGone() {
        let entries = withState { self.jinsbWhenGone }
        guard !entries.isEmpty else { return }
        cyRemoteLock.lock()
        defer { cyRemoteLock.unlock() }
        guard activeRemote() != nil else { return }
        for e in entries where e.target != 0 {
            var arg = e.arg
            let data = withUnsafeBytes(of: &arg) { Data($0) }
            _ = jinsbCallRaw(e.target, e.selector, args: [data])
        }
        withState { self.jinsbWhenGone.removeAll() }
    }

    // MARK: - Bridge

    private func install<T>(_ name: String, _ block: T, in ctx: JSContext) {
        ctx.setObject(unsafeBitCast(block, to: AnyObject.self), forKeyedSubscript: name as NSString)
    }

    private func jsToU64(_ value: JSValue?) -> UInt64 {
        guard let value else { return 0 }
        if value.isBoolean { return value.toBool() ? 1 : 0 }
        if value.isString {
            let text = (value.toString() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.lowercased().hasPrefix("0x") {
                return UInt64(text.dropFirst(2), radix: 16) ?? 0
            }
            return UInt64(text, radix: 16) ?? 0
        }
        if value.isNumber {
            let d = value.toDouble()
            if !d.isFinite || d < 0 { return 0 }
            return UInt64(d)
        }
        return 0
    }

    private func jsString(_ value: JSValue?) -> String {
        guard let value else { return "" }
        if value.isString || value.isNumber { return value.toString() ?? "" }
        return ""
    }

    private func hexString(_ value: UInt64) -> String {
        String(format: "0x%llx", value)
    }

    private func activeRemote() -> (RemoteCall, UInt64)? {
        let mgr = laramgr.shared
        guard mgr.dsready, mgr.rcready, let proc = mgr.sbProc,
              !mgr.appInBackground,
              !mgr.lifecycleTeardownInFlight,
              !mgr.backgroundSuspendInFlight,
              !mgr.sceneTransitioning else { return nil }
        return (proc, 0)
    }

    private func remoteSelector(_ proc: RemoteCall, _ name: String) -> UInt64 {
        if let cached = withState({ selCache[name] }) { return cached }
        let sel = name.withCString { remote_sel(proc, $0) }
        if sel != 0 { withState { selCache[name] = sel } }
        return sel
    }

    private func remoteClass(_ proc: RemoteCall, _ name: String) -> UInt64 {
        if let cached = withState({ classCache[name] }) { return cached }
        let cls = name.withCString { remote_getClass(proc, $0) }
        if cls != 0 { withState { classCache[name] = cls } }
        return cls
    }

    private func remoteMsg(selName: String, target: UInt64, args: [UInt64], onMain: Bool) -> UInt64 {
        guard target != 0 else { return 0 }
        cyRemoteLock.lock()
        defer { cyRemoteLock.unlock() }
        guard let (proc, _) = activeRemote() else { return 0 }
        var a = args
        while a.count < 4 { a.append(0) }
        if onMain {
            // doSync(onMainThread:) runs in place on Terminus sessions, so hand
            // off through NSInvocation to reach the real main thread.
            guard jsn_begin(proc) else { return 0 }
            defer { jsn_end() }
            return selName.withCString { jsn_msg_main(target, $0, a[0], a[1], a[2], a[3]) }
        }
        let sel = remoteSelector(proc, selName)
        guard sel != 0 else { return 0 }
        return remote_msg(proc, target, sel, a[0], a[1], a[2], a[3])
    }

    private func remoteResponds(target: UInt64, selector: String) -> Bool {
        guard target != 0 else { return false }
        cyRemoteLock.lock()
        defer { cyRemoteLock.unlock() }
        guard let (proc, _) = activeRemote() else { return false }
        let sel = remoteSelector(proc, selector)
        let respondsSel = remoteSelector(proc, "respondsToSelector:")
        guard sel != 0, respondsSel != 0 else { return false }
        return (remote_msg(proc, target, respondsSel, sel, 0, 0, 0) & 0xffffffff) != 0
    }

    private func remoteNSString(_ string: String) -> UInt64 {
        cyRemoteLock.lock()
        defer { cyRemoteLock.unlock() }
        guard let (proc, _) = activeRemote() else { return 0 }
        let raw = string.withCString { remote_NSString(proc, $0) }
        guard raw != 0 else { return 0 }
        let retainSel = remoteSelector(proc, "retain")
        guard retainSel != 0 else { return 0 }
        let retained = remote_msg(proc, raw, retainSel, 0, 0, 0, 0)
        return retained != 0 ? retained : 0
    }

    // MARK: - jinsb Compatibility Bridge

    private static let jinsbPrelude = """
    function __push(a, v) { a.push(v); }
    function __wrap(h) {
      return new Proxy({ __h: h }, {
        get(t, k) {
          if (k === '__h') return h;
          if (k === 'call') return (s, ...a) => __send(h, s, a);
          if (k === 'toString' || k === Symbol.toPrimitive) return () => String(__send(h, 'description', []));
          if (typeof k !== 'string' || k === 'then' || k === 'toJSON') return undefined;
          return (...a) => __send(h, k, a);
        }
      });
    }
    function __send(h, s, a) {
      var n = a.length;
      return __sendN(h, s, n,
        n > 0 ? a[0] : undefined, n > 1 ? a[1] : undefined,
        n > 2 ? a[2] : undefined, n > 3 ? a[3] : undefined,
        n > 4 ? a[4] : undefined, n > 5 ? a[5] : undefined,
        n > 6 ? a[6] : undefined, n > 7 ? a[7] : undefined);
    }
    function cls(name) { var h = __cls(String(name)); return (h && h !== '0x0') ? __wrap(h) : null; }
    function __runHook(fn, h, s) {
      var args = Array.prototype.slice.call(arguments, 3);
      function orig() {
        var oa = Array.prototype.slice.call(arguments);
        var n = oa.length;
        return __sendRawN(h, s, n,
          n > 0 ? oa[0] : undefined, n > 1 ? oa[1] : undefined,
          n > 2 ? oa[2] : undefined, n > 3 ? oa[3] : undefined,
          n > 4 ? oa[4] : undefined, n > 5 ? oa[5] : undefined,
          n > 6 ? oa[6] : undefined, n > 7 ? oa[7] : undefined);
      }
      return fn.apply(null, [__wrap(h), orig].concat(args));
    }
    function hook(c, sel, fn) { return __hook(String(c), String(sel), fn); }
    function views(name) {
      var arr = __views(String(name));
      var out = [];
      for (var i = 0; i < arr.length; i++) out.push(__wrap(arr[i]));
      return out;
    }
    function after(seconds, fn) { __after(Number(seconds), fn, false); }
    function every(seconds, fn) { var id = __after(Number(seconds), fn, true); return function() { __stop(id); }; }
    function pref(key) { return __pref(String(key)); }
    function onPrefs(fn) { __onPrefs(fn); }
    function onSwitch(fn) { __onSwitch(fn); }
    function whenGone(obj, sel, arg) { __gone(obj, String(sel), arg || 0); }
    """

    private func jinsbReadCString(_ addr: UInt64) -> String {
        guard addr != 0 else { return "" }
        var buf = [CChar](repeating: 0, count: 1024)
        guard ch_r_read_cstring(addr, &buf, buf.count) else { return "" }
        return String(cString: buf)
    }

    private func jinsbClassName(_ obj: UInt64) -> String {
        guard obj != 0 else { return "" }
        var buf = [CChar](repeating: 0, count: 256)
        guard ch_r_object_class_name(obj, &buf, buf.count) else { return "" }
        return String(cString: buf)
    }

    private func jinsbIsKind(_ obj: UInt64, _ className: String) -> Bool {
        guard obj != 0 else { return false }
        let cls = className.withCString { ch_r_class($0) }
        guard cls != 0 else { return false }
        return ("isKindOfClass:".withCString { ch_r_msg2_main(obj, $0, cls, 0, 0, 0) } & 1) != 0
    }

    private func jinsbCallRaw(_ obj: UInt64, _ sel: String, args: [Data] = []) -> UInt64 {
        var bufs: [Data] = args
        while bufs.count < 4 { bufs.append(Data(count: 8)) }
        return sel.withCString { selC in
            bufs[0].withUnsafeBytes { p0 in
                bufs[1].withUnsafeBytes { p1 in
                    bufs[2].withUnsafeBytes { p2 in
                        bufs[3].withUnsafeBytes { p3 in
                            ch_r_msg2_main_raw(obj, selC,
                                p0.baseAddress!, bufs[0].count,
                                p1.baseAddress!, bufs[1].count,
                                p2.baseAddress!, bufs[2].count,
                                p3.baseAddress!, bufs[3].count)
                        }
                    }
                }
            }
        }
    }

    private func jinsbCallRawDouble(_ obj: UInt64, _ sel: String) -> Double {
        return Double(bitPattern: jinsbCallRaw(obj, sel))
    }

    private func parseObjcEncoding(_ enc: String) -> (ret: String, args: [String])? {
        let chars = Array(enc)
        var i = 0
        let qualifiers: Set<Character> = ["r", "n", "N", "o", "O", "R", "V"]
        func skipQualifiers() { while i < chars.count && qualifiers.contains(chars[i]) { i += 1 } }
        func parseType() -> String? {
            skipQualifiers()
            guard i < chars.count else { return nil }
            let start = i
            let c = chars[i]
            switch c {
            case "{", "(":
                var depth = 0
                while i < chars.count {
                    let ch = chars[i]
                    i += 1
                    if ch == "{" || ch == "(" { depth += 1 }
                    else if ch == "}" || ch == ")" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                }
                return String(chars[start..<i])
            case "[":
                var depth = 0
                while i < chars.count {
                    let ch = chars[i]
                    i += 1
                    if ch == "[" { depth += 1 }
                    else if ch == "]" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                }
                return String(chars[start..<i])
            case "^":
                i += 1
                _ = parseType()
                return String(chars[start..<i])
            case "@":
                i += 1
                if i < chars.count && chars[i] == "\"" {
                    i += 1
                    while i < chars.count && chars[i] != "\"" { i += 1 }
                    if i < chars.count { i += 1 }
                } else if i < chars.count && chars[i] == "?" {
                    i += 1
                }
                return "@"
            case "b":
                i += 1
                while i < chars.count && chars[i].isNumber { i += 1 }
                return String(chars[start..<i])
            default:
                i += 1
                return String(c)
            }
        }
        func skipDigits() {
            while i < chars.count && (chars[i].isNumber || chars[i] == "-" || chars[i] == "+") { i += 1 }
        }
        guard let ret = parseType() else { return nil }
        skipDigits()
        var types: [String] = []
        while i < chars.count {
            guard let t = parseType() else { break }
            skipDigits()
            types.append(t)
        }
        return (ret: ret, args: types)
    }

    private func jinsbMethodEncoding(target: UInt64, selector: String) -> (ret: String, args: [String])? {
        let key = "\(jinsbClassName(target))|\(selector)"
        if let cached = withState({ jinsbTypeCache[key] }),
           let parsed = parseObjcEncoding(cached) {
            return parsed
        }
        var buf = [CChar](repeating: 0, count: 1024)
        let ok = selector.withCString { ch_r_method_type_encoding(target, $0, &buf, buf.count) }
        guard ok else { return nil }
        let enc = String(cString: buf)
        guard let parsed = parseObjcEncoding(enc) else { return nil }
        withState { jinsbTypeCache[key] = enc }
        return parsed
    }

    private func jinsbResolveSelector(target: UInt64, name: String, argCount: Int) -> String? {
        if name.contains(":") || !name.contains("_") || argCount == 0 { return name }
        guard name.hasSuffix("_") else { return name }
        var chars = Array(name)
        chars[chars.count - 1] = ":"
        var lead = 0
        while lead < chars.count && chars[lead] == "_" { lead += 1 }
        var inner: [Int] = []
        for i in lead..<(chars.count - 1) where chars[i] == "_" { inner.append(i) }
        if inner.count < argCount - 1 { return String(chars) }
        func pick(_ start: Int, _ left: Int, _ current: [Character]) -> String? {
            if left == 0 {
                let cand = String(current)
                return remoteResponds(target: target, selector: cand) ? cand : nil
            }
            if inner.count - start < left { return nil }
            for idx in start..<(inner.count - left + 1) {
                var next = current
                next[inner[idx]] = ":"
                if let hit = pick(idx + 1, left - 1, next) { return hit }
            }
            return nil
        }
        return pick(0, argCount - 1, chars) ?? String(chars)
    }

    private func structSize(_ type: String) -> Int {
        let s = type.trimmingCharacters(in: CharacterSet(charactersIn: "{}()[]^"))
        let lower = s.lowercased()
        if lower.contains("cgrect") || lower.contains("cgaffinetransform") && s.contains("dddddd") { return 32 }
        if lower.contains("cgrect") { return 32 }
        if lower.contains("cgpoint") || lower.contains("cgsize") { return 16 }
        if lower.contains("uiedgeinsets") { return 32 }
        if lower.contains("nsrange") { return 16 }
        if lower.contains("catransform3d") { return 128 }
        if let size = type.withCString({ p -> Int? in
            var sz = 0
            NSGetSizeAndAlignment(p, &sz, nil)
            return sz > 0 ? sz : nil
        }) { return min(size, 256) }
        return 64
    }

    private func packStruct(_ type: String, value: JSValue) -> Data {
        let lower = type.lowercased()
        func doubleField(_ idx: Int) -> Double {
            return value.forProperty("\(idx)")?.toDouble() ?? 0
        }
        func appendDouble(_ d: Double, to data: inout Data) {
            var bits = d.bitPattern
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        func appendU64(_ v: UInt64, to data: inout Data) {
            var x = v
            withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
        }
        var data = Data()
        if lower.contains("cgrect") {
            for i in 0..<4 { appendDouble(doubleField(i), to: &data) }
        } else if lower.contains("cgpoint") || lower.contains("cgsize") {
            for i in 0..<2 { appendDouble(doubleField(i), to: &data) }
        } else if lower.contains("uiedgeinsets") {
            for i in 0..<4 { appendDouble(doubleField(i), to: &data) }
        } else if lower.contains("nsrange") {
            appendU64(UInt64(max(0, value.forProperty("0")?.toDouble() ?? 0)), to: &data)
            appendU64(UInt64(max(0, value.forProperty("1")?.toDouble() ?? 0)), to: &data)
        } else if lower.contains("cgaffinetransform") {
            for i in 0..<6 { appendDouble(doubleField(i), to: &data) }
        }
        let size = structSize(type)
        if data.count < size { data.append(Data(count: size - data.count)) }
        if data.count > size { data = data.prefix(size) }
        return data
    }

    private func unpackStruct(_ type: String, data: Data, ctx: JSContext) -> JSValue? {
        let lower = type.lowercased()
        var values: [Double] = []
        if lower.contains("cgrect") || lower.contains("uiedgeinsets") {
            for i in 0..<4 where data.count >= (i + 1) * 8 {
                let bits = data.withUnsafeBytes { $0.load(fromByteOffset: i * 8, as: UInt64.self) }
                values.append(Double(bitPattern: bits))
            }
        } else if lower.contains("cgpoint") || lower.contains("cgsize") {
            for i in 0..<2 where data.count >= (i + 1) * 8 {
                let bits = data.withUnsafeBytes { $0.load(fromByteOffset: i * 8, as: UInt64.self) }
                values.append(Double(bitPattern: bits))
            }
        } else if lower.contains("nsrange") {
            let a = data.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt64.self) }
            let b = data.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt64.self) }
            values = [Double(a), Double(b)]
        } else if lower.contains("cgaffinetransform") {
            for i in 0..<6 where data.count >= (i + 1) * 8 {
                let bits = data.withUnsafeBytes { $0.load(fromByteOffset: i * 8, as: UInt64.self) }
                values.append(Double(bitPattern: bits))
            }
        } else {
            return nil
        }
        return JSValue(object: values.map { NSNumber(value: $0) }, in: ctx)
    }

    private func wrapRemoteObject(_ obj: UInt64, retain: Bool, ctx: JSContext) -> JSValue {
        guard obj != 0 else { return JSValue(nullIn: ctx) }
        var handle = obj
        if retain {
            let r = jinsbCallRaw(obj, "retain")
            if r != 0 { handle = r }
            withState { jinsbRetained.append(handle) }
        }
        if let wrap = ctx.objectForKeyedSubscript("__wrap") {
            if let v = wrap.call(withArguments: [hexString(handle)]), !v.isUndefined {
                return v
            }
        }
        return JSValue(nullIn: ctx)
    }

    private func remoteObjectToJS(_ obj: UInt64, ctx: JSContext) -> JSValue {
        guard obj != 0 else { return JSValue(nullIn: ctx) }
        if jinsbIsKind(obj, "NSString") {
            let ptr = jinsbCallRaw(obj, "UTF8String")
            return JSValue(object: jinsbReadCString(ptr), in: ctx)
        }
        if jinsbIsKind(obj, "NSNumber") {
            let cls = jinsbClassName(obj)
            if cls.contains("Boolean") {
                return JSValue(bool: (jinsbCallRaw(obj, "boolValue") & 1) != 0, in: ctx)
            }
            return JSValue(double: jinsbCallRawDouble(obj, "doubleValue"), in: ctx)
        }
        if jinsbIsKind(obj, "NSArray") {
            let count = Int(jinsbCallRaw(obj, "count") & 0xffffffff)
            let arr = JSValue(newArrayIn: ctx)!
            let push = ctx.objectForKeyedSubscript("__push")
            for i in 0..<min(count, 1024) {
                var idx = UInt64(i)
                let arg = withUnsafeBytes(of: &idx) { Data($0) }
                let item = jinsbCallRaw(obj, "objectAtIndex:", args: [arg])
                let v = remoteObjectToJS(item, ctx: ctx)
                _ = push?.call(withArguments: [arr, v])
            }
            return arr
        }
        if jinsbIsKind(obj, "NSDictionary") {
            let count = Int(jinsbCallRaw(obj, "count") & 0xffffffff)
            let dict = JSValue(newObjectIn: ctx)!
            let keys = jinsbCallRaw(obj, "allKeys")
            let n = keys != 0 ? Int(jinsbCallRaw(keys, "count") & 0xffffffff) : count
            for i in 0..<min(n, 512) {
                var idx = UInt64(i)
                let arg = withUnsafeBytes(of: &idx) { Data($0) }
                let key = jinsbCallRaw(keys, "objectAtIndex:", args: [arg])
                let val = jinsbCallRaw(obj, "objectForKey:", args: [arg])
                let ks = remoteObjectToJS(key, ctx: ctx).toString() ?? ""
                let vs = remoteObjectToJS(val, ctx: ctx)
                dict.setObject(vs, forKeyedSubscript: ks as NSString)
            }
            return dict
        }
        return wrapRemoteObject(obj, retain: true, ctx: ctx)
    }

    private func jinsbArgBuffer(_ value: JSValue, type: String, ctx: JSContext) -> (Data, UInt64?) {
        let t = type.isEmpty ? "@" : String(type)
        let c = t.first ?? "@"
        if c == "@" {
            if value.isNull || value.isUndefined { return (Data(count: 8), nil) }
            if value.isString {
                let s = value.toString() ?? ""
                let ptr = s.withCString { ch_r_nsstr_retained($0) }
                var v = ptr
                let data = withUnsafeBytes(of: &v) { Data($0) }
                return (data, ptr)
            }
            if let h = value.forProperty("__h"), !h.isUndefined {
                var v = jsToU64(h)
                let data = withUnsafeBytes(of: &v) { Data($0) }
                return (data, nil)
            }
            if value.isNumber {
                // NSNumber argument: build via NSString? Not common in jinsb tweaks.
                var v: UInt64 = 0
                let data = withUnsafeBytes(of: &v) { Data($0) }
                return (data, nil)
            }
            return (Data(count: 8), nil)
        }
        if c == "#" {
            let h: UInt64 = value.isString ? (value.toString() ?? "").withCString { ch_r_class($0) } : jsToU64(value.forProperty("__h"))
            var v = h
            let data = withUnsafeBytes(of: &v) { Data($0) }
            return (data, nil)
        }
        if c == ":" {
            let name = value.toString() ?? ""
            var v = name.withCString { ch_r_sel($0) }
            let data = withUnsafeBytes(of: &v) { Data($0) }
            return (data, nil)
        }
        if c == "{" || c == "(" || c == "[" {
            return (packStruct(t, value: value), nil)
        }
        if c == "f" {
            var bits = Float(value.toDouble()).bitPattern
            let data = withUnsafeBytes(of: &bits) { Data($0) }
            return (data, nil)
        }
        if c == "d" {
            var bits = value.toDouble().bitPattern
            let data = withUnsafeBytes(of: &bits) { Data($0) }
            return (data, nil)
        }
        if c == "B" {
            var v = UInt64(value.toBool() ? 1 : 0)
            let data = withUnsafeBytes(of: &v) { Data($0) }
            return (data, nil)
        }
        // Integer / pointer / char types.
        let d = value.toDouble()
        let signed: Int64 = d.isFinite ? Int64(d) : 0
        var v = UInt64(bitPattern: signed)
        let data = withUnsafeBytes(of: &v) { Data($0) }
        return (data, nil)
    }

    private func findJinsbHook(target: UInt64, selector: String) -> JinsbHook? {
        let hooks = withState { self.jinsbHooks }
        guard !hooks.isEmpty else { return nil }
        let clsName = jinsbClassName(target)
        for hook in hooks where hook.selector == selector {
            if hook.className == clsName || jinsbIsKind(target, hook.className) {
                return hook
            }
        }
        return nil
    }

    private func invokeJinsbHook(_ hook: JinsbHook, target: UInt64, args: [JSValue], ctx: JSContext) -> JSValue {
        guard let helper = ctx.objectForKeyedSubscript("__runHook") else {
            return JSValue(undefinedIn: ctx)
        }
        var callArgs: [Any] = [hook.fn, hexString(target), hook.selector]
        callArgs.append(contentsOf: args.prefix(8).map { $0 as Any })
        let result = helper.call(withArguments: callArgs)
        if ctx.exception != nil {
            log("[\(label)] hook \(hook.className).\(hook.selector) error: \(ctx.exception!.toString() ?? "?")")
            ctx.exception = nil
            return JSValue(undefinedIn: ctx)
        }
        return result ?? JSValue(undefinedIn: ctx)
    }

    private func ensureHookRefreshTimer(gen: UInt64) {
        stateLock.lock()
        let exists = hookRefreshTimer != nil
        if !exists {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(80))
            source.setEventHandler { [weak self] in
                guard let self, self.isActive(gen), self.activeRemote() != nil else { return }
                guard ch_remote_begin_operation() else { return }
                defer { ch_remote_end_operation() }
                self.refreshJinsbHooks(gen: gen)
            }
            hookRefreshTimer = source
            stateLock.unlock()
            source.resume()
        } else {
            stateLock.unlock()
        }
    }

    private func refreshJinsbHooks(gen: UInt64) {
        let hooks = withState { self.jinsbHooks }
        guard !hooks.isEmpty, let ctx = withState({ self.context }) else { return }
        for hook in hooks where hook.hasLastArgs {
            let cls = hook.className.withCString { ch_r_class($0) }
            guard cls != 0 else { continue }
            var out = [UInt64](repeating: 0, count: 128)
            cyRemoteLock.lock()
            let n = out.withUnsafeMutableBufferPointer { buf -> Int32 in
                return ch_collect_views_in_windows_main(cls, buf.baseAddress, 128)
            }
            cyRemoteLock.unlock()
            guard n > 0 else { continue }
            for i in 0..<Int(min(n, 128)) {
                let view = out[i]
                guard view != 0 else { continue }
                _ = invokeJinsbHook(hook, target: view, args: hook.lastArgs, ctx: ctx)
            }
        }
    }

    private func jinsbSend(target: UInt64, selectorName: String, argCount: Int,
                           argValues: [JSValue], ctx: JSContext, gen: UInt64,
                           allowHook: Bool = true) -> JSValue {
        guard target != 0, withState({ !shuttingDown && generation == gen }) else {
            return JSValue(undefinedIn: ctx)
        }
        guard activeRemote() != nil else { return JSValue(undefinedIn: ctx) }
        cyRemoteLock.lock()
        defer { cyRemoteLock.unlock() }
        guard let selName = jinsbResolveSelector(target: target, name: selectorName, argCount: argCount) else {
            return JSValue(undefinedIn: ctx)
        }
        if allowHook, let hook = findJinsbHook(target: target, selector: selName) {
            hook.lastArgs = Array(argValues.prefix(8))
            hook.hasLastArgs = true
            return invokeJinsbHook(hook, target: target, args: hook.lastArgs, ctx: ctx)
        }
        // Class pointers respond to +description; use the raw call directly
        // so String(clsProxy) returns the real class name.
        if selName == "description" && argCount == 0 {
            let raw = jinsbCallRaw(target, "description")
            if raw != 0 { return remoteObjectToJS(raw, ctx: ctx) }
            return JSValue(object: jinsbClassName(target), in: ctx)
        }
        guard let info = jinsbMethodEncoding(target: target, selector: selName) else {
            log("[\(label)] jinsb: no method \(selectorName) on \(jinsbClassName(target))")
            return JSValue(undefinedIn: ctx)
        }
        let userTypes = info.args.count > 2 ? Array(info.args.dropFirst(2)) : []
        if userTypes.count < argCount {
            let msg = "\(selName): takes \(userTypes.count) argument(s), \(argCount) given"
            log("[\(label)] jinsb: \(msg)")
            ctx.exception = JSValue(newErrorFromMessage: msg, in: ctx)
            return JSValue(undefinedIn: ctx)
        }
        var buffers: [Data] = []
        var tempRetained: [UInt64] = []
        for i in 0..<argCount {
            let v = argValues[i]
            let (buf, temp) = jinsbArgBuffer(v, type: userTypes[i], ctx: ctx)
            buffers.append(buf)
            if let temp, temp != 0 { tempRetained.append(temp) }
        }
        while buffers.count < 4 { buffers.append(Data(count: 8)) }
        let retType = info.ret
        let retChar = retType.first ?? "v"
        var result: JSValue = JSValue(undefinedIn: ctx)
        if retChar == "{" || retChar == "(" || retChar == "[" {
            let size = structSize(retType)
            var out = Data(count: size)
            let ok = selName.withCString { selC in
                out.withUnsafeMutableBytes { outPtr in
                    buffers[0].withUnsafeBytes { p0 in
                        buffers[1].withUnsafeBytes { p1 in
                            buffers[2].withUnsafeBytes { p2 in
                                buffers[3].withUnsafeBytes { p3 in
                                    ch_r_msg2_main_struct_ret(target, selC,
                                        outPtr.baseAddress!, size,
                                        p0.baseAddress!, buffers[0].count,
                                        p1.baseAddress!, buffers[1].count,
                                        p2.baseAddress!, buffers[2].count,
                                        p3.baseAddress!, buffers[3].count)
                                }
                            }
                        }
                    }
                }
            }
            if ok, let unpacked = unpackStruct(retType, data: out, ctx: ctx) {
                result = unpacked
            } else if ok {
                result = JSValue(object: [], in: ctx)
            }
        } else {
            let raw = selName.withCString { selC in
                buffers[0].withUnsafeBytes { p0 in
                    buffers[1].withUnsafeBytes { p1 in
                        buffers[2].withUnsafeBytes { p2 in
                            buffers[3].withUnsafeBytes { p3 in
                                ch_r_msg2_main_raw(target, selC,
                                    p0.baseAddress!, buffers[0].count,
                                    p1.baseAddress!, buffers[1].count,
                                    p2.baseAddress!, buffers[2].count,
                                    p3.baseAddress!, buffers[3].count)
                            }
                        }
                    }
                }
            }
            switch retChar {
            case "v":
                result = JSValue(undefinedIn: ctx)
            case "@":
                result = remoteObjectToJS(raw, ctx: ctx)
            case "#":
                result = raw != 0 ? wrapRemoteObject(raw, retain: false, ctx: ctx) : JSValue(nullIn: ctx)
            case "*":
                result = JSValue(object: jinsbReadCString(raw), in: ctx)
            case ":":
                let name = jinsbReadCString(raw)
                result = JSValue(object: name, in: ctx)
            case "B":
                result = JSValue(bool: (raw & 0xff) != 0, in: ctx)
            case "f":
                let f = Float(bitPattern: UInt32(truncatingIfNeeded: raw))
                result = JSValue(double: Double(f), in: ctx)
            case "d":
                result = JSValue(double: Double(bitPattern: raw), in: ctx)
            case "c":
                result = JSValue(double: Double(Int8(truncatingIfNeeded: raw)), in: ctx)
            case "C":
                result = JSValue(double: Double(UInt8(truncatingIfNeeded: raw)), in: ctx)
            case "s":
                result = JSValue(double: Double(Int16(truncatingIfNeeded: raw)), in: ctx)
            case "S":
                result = JSValue(double: Double(UInt16(truncatingIfNeeded: raw)), in: ctx)
            case "i", "l":
                result = JSValue(double: Double(Int32(truncatingIfNeeded: raw)), in: ctx)
            case "I", "L":
                result = JSValue(double: Double(UInt32(truncatingIfNeeded: raw)), in: ctx)
            case "q":
                result = JSValue(double: Double(Int64(bitPattern: raw)), in: ctx)
            case "Q":
                result = JSValue(double: Double(raw), in: ctx)
            default:
                result = JSValue(double: Double(raw), in: ctx)
            }
        }
        if activeRemote() != nil {
            for ptr in tempRetained where ptr != 0 { ch_r_release_main_async(ptr) }
        }
        return result
    }

    private func installJinsbCompat(into ctx: JSContext, gen: UInt64, name: String) {
        let clsBlock: @convention(block) (JSValue) -> String = { [weak self] nameVal in
            guard let self, self.isActive(gen), self.activeRemote() != nil else { return "0x0" }
            let clsName = nameVal.toString() ?? ""
            return self.hexString(clsName.withCString { ch_r_class($0) })
        }
        install("__cls", clsBlock, in: ctx)

        let sendBlock: @convention(block) (JSValue, JSValue, JSValue,
                                          JSValue, JSValue, JSValue, JSValue, JSValue,
                                          JSValue, JSValue, JSValue) -> JSValue = {
            [weak self] targetVal, selVal, countVal,
            a0, a1, a2, a3, a4, a5, a6, a7 in
            guard let self, self.isActive(gen) else { return JSValue(undefinedIn: ctx) }
            var target = self.jsToU64(targetVal)
            if target == 0, let h = targetVal.forProperty("__h") { target = self.jsToU64(h) }
            let selName = selVal.toString() ?? ""
            let n = max(0, min(8, Int(countVal.toInt32())))
            let vals = [a0, a1, a2, a3, a4, a5, a6, a7]
            return self.jinsbSend(target: target, selectorName: selName, argCount: n,
                                  argValues: Array(vals.prefix(n)), ctx: ctx, gen: gen)
        }
        install("__sendN", sendBlock, in: ctx)

        let rawSendBlock: @convention(block) (JSValue, JSValue, JSValue,
                                              JSValue, JSValue, JSValue, JSValue, JSValue,
                                              JSValue, JSValue, JSValue) -> JSValue = {
            [weak self] targetVal, selVal, countVal,
            a0, a1, a2, a3, a4, a5, a6, a7 in
            guard let self, self.isActive(gen) else { return JSValue(undefinedIn: ctx) }
            var target = self.jsToU64(targetVal)
            if target == 0, let h = targetVal.forProperty("__h") { target = self.jsToU64(h) }
            let selName = selVal.toString() ?? ""
            let n = max(0, min(8, Int(countVal.toInt32())))
            let vals = [a0, a1, a2, a3, a4, a5, a6, a7]
            return self.jinsbSend(target: target, selectorName: selName, argCount: n,
                                  argValues: Array(vals.prefix(n)), ctx: ctx, gen: gen,
                                  allowHook: false)
        }
        install("__sendRawN", rawSendBlock, in: ctx)

        let viewsBlock: @convention(block) (JSValue) -> JSValue = { [weak self] classNameVal in
            let arr = JSValue(newArrayIn: ctx)!
            guard let self, self.isActive(gen), self.activeRemote() != nil else { return arr }
            let className = classNameVal.toString() ?? ""
            guard !className.isEmpty else { return arr }
            let targetCls = className.withCString { ch_r_class($0) }
            guard targetCls != 0 else { return arr }
            // Reuse the tested main-thread BFS helper (releases temp arrays on
            // SpringBoard's main thread; walks live UI hierarchy safely).
            cyRemoteLock.lock()
            defer { cyRemoteLock.unlock() }
            guard self.activeRemote() != nil else { return arr }
            var out = [UInt64](repeating: 0, count: 256)
            let n = out.withUnsafeMutableBufferPointer { buf -> Int32 in
                return ch_collect_views_in_windows_main(targetCls, buf.baseAddress, 256)
            }
            guard n > 0 else { return arr }
            guard self.activeRemote() != nil else { return arr }
            var found: [UInt64] = []
            for i in 0..<Int(min(n, 256)) {
                let view = out[i]
                guard view != 0 else { continue }
                let retained = ch_r_msg2_main(view, "retain", 0, 0, 0, 0)
                found.append(retained != 0 ? retained : view)
            }
            if !found.isEmpty {
                self.withState { self.jinsbRetained.append(contentsOf: found) }
                for (idx, ptr) in found.enumerated() {
                    arr.setValue(self.hexString(ptr), at: idx)
                }
            }
            return arr
        }
        install("__views", viewsBlock, in: ctx)

        let hookBlock: @convention(block) (JSValue, JSValue, JSValue) -> Bool = { [weak self] clsVal, selVal, fnVal in
            guard let self, self.isActive(gen), fnVal.isObject else { return false }
            let c = clsVal.toString() ?? ""
            var s = selVal.toString() ?? ""
            if !c.isEmpty, !s.isEmpty {
                if !s.contains(":") && s.hasSuffix("_") {
                    s.removeLast()
                    s.append(":")
                }
                let hook = JinsbHook(className: c, selector: s, fn: fnVal)
                self.withState {
                    self.jinsbHooks.removeAll { $0.className == c && $0.selector == s }
                    self.jinsbHooks.append(hook)
                }
                self.ensureHookRefreshTimer(gen: gen)
                self.log("[\(name)] hook \(c).\(s) emulated via JS proxy + 1s view refresh (native calls not swizzled)")
                return true
            }
            return false
        }
        install("__hook", hookBlock, in: ctx)

        let afterBlock: @convention(block) (JSValue, JSValue, Bool) -> Int32 = { [weak self] seconds, fn, repeatFlag in
            guard let self, self.isActive(gen) else { return 0 }
            let s = max(0.02, seconds.toDouble())
            let ms = JSValue(double: s * 1000.0, in: ctx)!
            return self.makeTimer(fn: fn, delay: ms, repeating: repeatFlag, gen: gen).int32Value
        }
        install("__after", afterBlock, in: ctx)

        let stopTimerBlock: @convention(block) (JSValue) -> Void = { [weak self] idVal in
            guard let self, self.isActive(gen) else { return }
            self.clearTimer(id: Int(idVal.toInt32()))
        }
        install("__stop", stopTimerBlock, in: ctx)

        let prefBlock: @convention(block) (JSValue) -> JSValue = { [weak self] key in
            guard let self, self.isActive(gen) else { return JSValue(undefinedIn: ctx) }
            let k = key.toString() ?? ""
            let raw = self.withState { self.values[k] ?? "" }
            let type = self.withState { self.prefTypes[k] ?? "" }
            switch type {
            case "switch":
                return JSValue(bool: JSTweakParams.boolValue(raw), in: ctx)
            case "slider", "number":
                return JSValue(double: Double(raw) ?? 0, in: ctx)
            default:
                // Fall back to a typed value for jinsb scripts even if the repo
                // did not provide a prefs schema.
                let lower = raw.lowercased()
                if lower == "true" { return JSValue(bool: true, in: ctx) }
                if lower == "false" { return JSValue(bool: false, in: ctx) }
                if let d = Double(raw), raw.range(of: #"^-?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil {
                    return JSValue(double: d, in: ctx)
                }
                return JSValue(object: raw, in: ctx)
            }
        }
        install("__pref", prefBlock, in: ctx)

        let onPrefsBlock: @convention(block) (JSValue) -> Void = { [weak self] fn in
            guard let self, self.isActive(gen), fn.isObject else { return }
            self.withState { self.jinsbPrefsHandlers.append(fn) }
        }
        install("__onPrefs", onPrefsBlock, in: ctx)

        let onSwitchBlock: @convention(block) (JSValue) -> Void = { [weak self] fn in
            guard let self, self.isActive(gen), fn.isObject else { return }
            self.withState { self.jinsbSwitchHandlers.append(fn) }
        }
        install("__onSwitch", onSwitchBlock, in: ctx)

        let goneBlock: @convention(block) (JSValue, JSValue, JSValue) -> Void = { [weak self] targetVal, selVal, argVal in
            guard let self, self.isActive(gen) else { return }
            var target = self.jsToU64(targetVal)
            if target == 0, let h = targetVal.forProperty("__h") { target = self.jsToU64(h) }
            let selName = selVal.toString() ?? ""
            if target == 0 || selName.isEmpty { return }
            let arg = self.jsToU64(argVal)
            self.withState {
                if !self.jinsbWhenGone.contains(where: { $0.target == target && $0.selector == selName }) {
                    self.jinsbWhenGone.append((target, selName, arg))
                }
            }
        }
        install("__gone", goneBlock, in: ctx)

        // Device object. Read UIKit values on the main thread.
        let info: (String, String, Double, Double, Double) = {
            var modelBuf = [CChar](repeating: 0, count: 256)
            var size = modelBuf.count
            sysctlbyname("hw.machine", &modelBuf, &size, nil, 0)
            let model = String(cString: modelBuf)
            let readUI: () -> (String, CGRect, CGFloat) = {
                return (UIDevice.current.systemVersion, UIScreen.main.bounds, UIScreen.main.scale)
            }
            let ui = Thread.isMainThread ? readUI() : DispatchQueue.main.sync(execute: readUI)
            return (model, ui.0, Double(ui.1.width), Double(ui.1.height), Double(ui.2))
        }()
        let deviceDict: [String: Any] = [
            "model": info.0,
            "system": info.1,
            "width": info.2,
            "height": info.3,
            "scale": info.4,
            "duo": info.0 == "iPhone19,4"
        ]
        ctx.setObject(deviceDict, forKeyedSubscript: "device" as NSString)

        if let prelude = ctx.evaluateScript(JSTweakEngine.jinsbPrelude), ctx.exception == nil {
            _ = prelude
        } else if let exc = ctx.exception {
            log("[\(name)] jinsb prelude error: \(exc.toString() ?? "?")")
            ctx.exception = nil
        }
    }

    private func installBridge(into ctx: JSContext, gen: UInt64, name: String) {
        let logBlock: @convention(block) (JSValue) -> Void = { [weak self] value in
            guard let self, self.isActive(gen) else { return }
            self.log("[\(name)] \(value.toString() ?? "")")
        }
        install("log", logBlock, in: ctx)

        let prefStr: @convention(block) (JSValue) -> String = { [weak self] key in
            guard let self, self.isActive(gen) else { return "" }
            let k = key.toString() ?? ""
            return self.withState { self.values[k] ?? "" }
        }
        install("r_pref_str", prefStr, in: ctx)

        let prefNum: @convention(block) (JSValue) -> NSNumber = { [weak self] key in
            guard let self, self.isActive(gen) else { return NSNumber(value: 0) }
            let k = key.toString() ?? ""
            let raw = self.withState { self.values[k] ?? "" }
            return NSNumber(value: Double(raw) ?? 0)
        }
        install("r_pref_num", prefNum, in: ctx)

        let prefBool: @convention(block) (JSValue) -> NSNumber = { [weak self] key in
            guard let self, self.isActive(gen) else { return NSNumber(value: false) }
            let k = key.toString() ?? ""
            let raw = self.withState { self.values[k] ?? "" }
            return NSNumber(value: JSTweakParams.boolValue(raw))
        }
        install("r_pref_bool", prefBool, in: ctx)

        let rClass: @convention(block) (JSValue) -> String = { [weak self] nameVal in
            guard let self, self.isActive(gen), let (proc, _) = self.activeRemote() else { return "0x0" }
            let clsName = nameVal.toString() ?? ""
            cyRemoteLock.lock()
            let cls = self.remoteClass(proc, clsName)
            cyRemoteLock.unlock()
            return self.hexString(cls)
        }
        install("r_class", rClass, in: ctx)

        let rSel: @convention(block) (JSValue) -> String = { [weak self] selVal in
            guard let self, self.isActive(gen), let (proc, _) = self.activeRemote() else { return "0x0" }
            let selName = selVal.toString() ?? ""
            cyRemoteLock.lock()
            let sel = self.remoteSelector(proc, selName)
            cyRemoteLock.unlock()
            return self.hexString(sel)
        }
        install("r_sel", rSel, in: ctx)

        let rResponds: @convention(block) (JSValue, JSValue) -> NSNumber = { [weak self] targetVal, selVal in
            guard let self, self.isActive(gen) else { return NSNumber(value: false) }
            let target = self.jsToU64(targetVal)
            let sel = selVal.toString() ?? ""
            return NSNumber(value: self.remoteResponds(target: target, selector: sel))
        }
        install("r_responds", rResponds, in: ctx)

        let rMsg: @convention(block) (JSValue, JSValue, JSValue, JSValue, JSValue, JSValue) -> String = { [weak self] targetVal, selVal, a1, a2, a3, a4 in
            guard let self, self.isActive(gen) else { return "0x0" }
            let target = self.jsToU64(targetVal)
            let sel = selVal.toString() ?? ""
            let args = [self.jsToU64(a1), self.jsToU64(a2), self.jsToU64(a3), self.jsToU64(a4)]
            let res = self.remoteMsg(selName: sel, target: target, args: args, onMain: false)
            return self.hexString(res)
        }
        install("r_msg2", rMsg, in: ctx)

        let rMsgMain: @convention(block) (JSValue, JSValue, JSValue, JSValue, JSValue, JSValue) -> String = { [weak self] targetVal, selVal, a1, a2, a3, a4 in
            guard let self, self.isActive(gen) else { return "0x0" }
            let target = self.jsToU64(targetVal)
            let sel = selVal.toString() ?? ""
            let args = [self.jsToU64(a1), self.jsToU64(a2), self.jsToU64(a3), self.jsToU64(a4)]
            let res = self.remoteMsg(selName: sel, target: target, args: args, onMain: true)
            return self.hexString(res)
        }
        install("r_msg2_main", rMsgMain, in: ctx)

        let rNsStr: @convention(block) (JSValue) -> String = { [weak self] strVal in
            guard let self, self.isActive(gen) else { return "0x0" }
            let s = strVal.toString() ?? ""
            let ptr = self.remoteNSString(s)
            return self.hexString(ptr)
        }
        install("r_nsstr", rNsStr, in: ctx)

        installNativeBridge(into: ctx, gen: gen, name: name)

        let zeroPage: @convention(block) (JSValue, JSValue) -> NSNumber = { [weak self] pathVal, offsetVal in
            guard let self, self.isActive(gen) else { return NSNumber(value: false) }
            let path = pathVal.toString() ?? ""
            let offset = self.jsToU64(offsetVal)
            guard path == cyMaterialKitAssetsPath else {
                self.log("dz_zero_system_file_page refused: path not allowlisted")
                return NSNumber(value: false)
            }
            guard offset == 0 else {
                self.log("dz_zero_system_file_page refused: only offset 0 is allowed")
                return NSNumber(value: false)
            }
            guard laramgr.shared.vfsready else {
                self.log("dz_zero_system_file_page failed: vfs not ready")
                return NSNumber(value: false)
            }
            let ok = laramgr.shared.vfszeropage(at: path, dumb: false)
            return NSNumber(value: ok)
        }
        install("dz_zero_system_file_page", zeroPage, in: ctx)

        let setIntervalBlock: @convention(block) (JSValue, JSValue) -> NSNumber = { [weak self] fn, delay in
            guard let self, self.isActive(gen) else { return NSNumber(value: 0) }
            return self.makeTimer(fn: fn, delay: delay, repeating: true, gen: gen)
        }
        install("setInterval", setIntervalBlock, in: ctx)

        let clearIntervalBlock: @convention(block) (JSValue) -> Void = { [weak self] timerVal in
            guard let self, self.isActive(gen) else { return }
            self.clearTimer(id: Int(timerVal.toInt32()))
        }
        install("clearInterval", clearIntervalBlock, in: ctx)

        let setTimeoutBlock: @convention(block) (JSValue, JSValue) -> NSNumber = { [weak self] fn, delay in
            guard let self, self.isActive(gen) else { return NSNumber(value: 0) }
            return self.makeTimer(fn: fn, delay: delay, repeating: false, gen: gen)
        }
        install("setTimeout", setTimeoutBlock, in: ctx)

        let clearTimeoutBlock: @convention(block) (JSValue) -> Void = { [weak self] timerVal in
            guard let self, self.isActive(gen) else { return }
            self.clearTimer(id: Int(timerVal.toInt32()))
        }
        install("clearTimeout", clearTimeoutBlock, in: ctx)

        installJinsbCompat(into: ctx, gen: gen, name: name)
    }

    // MARK: - Native bridge (C calls, swizzling, memory inspection)

    private func withNative<T>(_ gen: UInt64, _ body: () -> T?) -> T? {
        guard isActive(gen) else { return nil }
        cyRemoteLock.lock()
        defer { cyRemoteLock.unlock() }
        guard let (proc, _) = activeRemote(), jsn_begin(proc) else { return nil }
        defer { jsn_end() }
        return body()
    }

    private func installNativeBridge(into ctx: JSContext, gen: UInt64, name: String) {
        // Logs a native error message and turns it into true / false for JS.
        let report: (String, String?) -> NSNumber = { [weak self] op, error in
            if let error { self?.log("[\(name)] \(op): \(error)") }
            return NSNumber(value: error == nil)
        }

        let call: @convention(block) (JSValue, JSValue) -> Any? = { [weak self] fnVal, argsVal in
            guard let self else { return nil }
            let fn = self.jsString(fnVal)
            let count = argsVal.isArray ? Int(argsVal.forProperty("length").toInt32()) : 0
            guard !fn.isEmpty, count <= 8 else {
                self.log("[\(name)] r_call: need a function name and at most 8 arguments")
                return nil
            }
            var args = [UInt64](repeating: 0, count: 8)
            for i in 0..<count { args[i] = self.jsToU64(argsVal.atIndex(i)) }
            return self.withNative(gen) { () -> String? in
                var result: UInt64 = 0
                guard fn.withCString({ jsn_call($0, args, &result) }) else {
                    self.log("[\(name)] r_call failed: \(fn)")
                    return nil
                }
                return self.hexString(result)
            }
        }
        install("r_call", call, in: ctx)

        let swizzle: @convention(block) (JSValue, JSValue, JSValue, JSValue) -> NSNumber = { [weak self] c, s, dc, ds in
            guard let self else { return false }
            let (cls, sel, donorCls, donorSel) = (self.jsString(c), self.jsString(s), self.jsString(dc), self.jsString(ds))
            guard !cls.isEmpty, !sel.isEmpty, !donorCls.isEmpty, !donorSel.isEmpty else {
                return report("r_swizzle", "needs four strings")
            }
            return self.withNative(gen) {
                report("r_swizzle \(cls) \(sel)", jsn_swizzle(cls, sel, donorCls, donorSel))
            } ?? false
        }
        install("r_swizzle", swizzle, in: ctx)

        let unswizzle: @convention(block) (JSValue, JSValue) -> NSNumber = { [weak self] c, s in
            guard let self else { return false }
            let (cls, sel) = (self.jsString(c), self.jsString(s))
            return self.withNative(gen) {
                report("r_unswizzle \(cls) \(sel)", jsn_unswizzle(cls, sel))
            } ?? false
        }
        install("r_unswizzle", unswizzle, in: ctx)

        let unswizzleAll: @convention(block) () -> NSNumber = { [weak self] in
            self?.withNative(gen) { report("r_unswizzle_all", jsn_unswizzle_all()) } ?? false
        }
        install("r_unswizzle_all", unswizzleAll, in: ctx)

        let read: @convention(block) (JSValue, JSValue) -> Any? = { [weak self] addrVal, lenVal in
            guard let self else { return nil }
            let addr = self.jsToU64(addrVal)
            let len = self.jsToU64(lenVal)
            guard addr != 0, len > 0, len <= 4096 else { return nil }
            return self.withNative(gen) { () -> String? in
                var bytes = [UInt8](repeating: 0, count: Int(len))
                guard jsn_read(addr, &bytes, len) else { return nil }
                return bytes.map { String(format: "%02x", $0) }.joined()
            }
        }
        install("r_read", read, in: ctx)

        let read64: @convention(block) (JSValue) -> Any? = { [weak self] addrVal in
            guard let self else { return nil }
            let addr = self.jsToU64(addrVal)
            guard addr != 0 else { return nil }
            return self.withNative(gen) { () -> String? in
                var value: UInt64 = 0
                guard jsn_read(addr, &value, 8) else { return nil }
                return self.hexString(value)
            }
        }
        install("r_read64", read64, in: ctx)

        let string: @convention(block) (JSValue) -> Any? = { [weak self] value in
            guard let self else { return nil }
            let ptr = self.jsToU64(value)
            return self.withNative(gen) { jsn_string(ptr) }
        }
        install("r_string", string, in: ctx)

        let className: @convention(block) (JSValue) -> Any? = { [weak self] value in
            guard let self else { return nil }
            let ptr = self.jsToU64(value)
            return self.withNative(gen) { jsn_class_name(ptr) }
        }
        install("r_class_name", className, in: ctx)

        let methods: @convention(block) (JSValue) -> Any? = { [weak self] value in
            guard let self else { return nil }
            let cls = self.jsString(value)
            guard !cls.isEmpty else { return nil }
            return self.withNative(gen) { jsn_methods(cls) }
        }
        install("r_methods", methods, in: ctx)
    }

    private func makeTimer(fn: JSValue, delay: JSValue, repeating: Bool, gen: UInt64) -> NSNumber {
        var ms = delay.toUInt32()
        if repeating && ms < 16 { ms = 16 }
        if ms > 24 * 60 * 60 * 1000 { ms = 24 * 60 * 60 * 1000 }
        let interval = max(1, Int(ms))
        let id: Int = withState {
            nextTimerID += 1
            if nextTimerID == 0 { nextTimerID += 1 }
            return nextTimerID
        }
        let source = DispatchSource.makeTimerSource(queue: queue)
        if repeating {
            source.schedule(deadline: .now() + .milliseconds(interval),
                            repeating: .milliseconds(interval),
                            leeway: .milliseconds(max(1, interval / 10)))
        } else {
            source.schedule(deadline: .now() + .milliseconds(interval), repeating: .never)
        }
        source.setEventHandler { [weak self] in
            guard let self, self.isActive(gen) else { return }
            guard ch_remote_begin_operation() else { return }
            defer { ch_remote_end_operation() }
            if !repeating {
                self.clearTimer(id: id, cancel: false)
                source.cancel()
            }
            _ = fn.call(withArguments: [])
        }
        withState {
            if isActive(gen) {
                timers[id] = source
            } else {
                source.cancel()
            }
        }
        if isActive(gen) {
            source.resume()
            return NSNumber(value: id)
        }
        return NSNumber(value: 0)
    }

    private func clearTimer(id: Int, cancel: Bool = true) {
        let key = id
        var source: DispatchSourceTimer?
        stateLock.lock()
        source = timers.removeValue(forKey: key)
        stateLock.unlock()
        if cancel { source?.cancel() }
    }
}
