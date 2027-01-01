# Cross-App Tweak Visibility

## Problem

RemoteCall-based visual tweaks (StatBar, NiceBar, StageStrip, SystemColor,
StatusBarPalette) only affect SpringBoard.  When you switch to any other app
the tweak UI disappears because:

1. RemoteCall sessions target SpringBoard's process (`mgr.sbProc`).
   Every UIWindow, UILabel, or UIView the tweaks create lives in
   SpringBoard's window-server session.
2. When a foreground app activates, its windows cover SpringBoard's.
   There is no cross-process UIWindow hierarchy.
3. JS tweaks (JSTweakEngine / RepoTweaks) route every `r_msg2` /
   `r_class` call through `activeRemote()` which always returns
   `mgr.sbProc`.

## Approaches

### A. File-based tweaks — already system-wide (SystemColor)

`SystemColor.swift` patches `DarkStandard.car` via VFS overwrite.  The file
change is on disk and **does** affect all apps — but apps cache the
compiled asset catalog in memory.  They see the new colors only after they
are killed and relaunched.

**Improvement — post-apply app termination:**

After `SystemColor` writes the patched `.car`, call SpringBoard's
`terminateApplicationGroup:forReason:` via RemoteCall to kill backgrounded
apps.  On next launch each app reopens the patched `.car`.

Also patch **both** `DarkStandard.car` and `LightStandard.car` so both
appearance modes are covered.

### B. Multi-process RemoteCall

CHRemote can target **any** process if you have its task port — it is not
SpringBoard-specific.  `ch_remote_set_session()` just takes a
`RemoteCall *`.

Theoretically you can:

1. Enumerate running app PIDs (via `sysctl` or task-port walk).
2. Open a RemoteCall session to the foreground app.
3. Create overlay UIWindows there, the same way StatBar does in
   SpringBoard.
4. Tear down when the app backgrounds.

**Drawbacks:** each app switch needs a fresh RemoteCall init (~200 ms on
MTE devices), every overlay has to be recreated, and the target app
can crash or be killed at any time.  Battery and stability cost is
high.

### C. kwrite to shared-cache color tables

The dyld shared cache maps CoreUI and UIKit into every process.
If a color constant lives in a read-only shared page, a `kwrite`
to that physical page changes it everywhere.  This is the most
powerful path:

- Patch `+[UIColor systemBackgroundColor]`'s return or the
  UIColor catalog lookup table in-place.
- Every app that calls the patched symbol gets the new color
  without a restart.

**Risk:** writing the wrong offset corrupts every process.  Needs
per-build offset work and is fragile across iOS versions.

### D. jinsb-style JS injection inside the target process

jinsb runs a JavaScriptCore context **inside SpringBoard** (not in the
host app).  Its `hook()` function uses ObjC runtime APIs (`method_setImplementation`)
directly in the target process, so hooks persist across UI updates.

lara could replicate this by:

1. `dlopen("JavaScriptCore")` in the target via RemoteCall.
2. `JSGlobalContextCreate` + `JSEvaluateScript` to run a tweak
   script inside the target process.
3. The script would have full ObjC runtime access — `hook()`,
   `views()`, `cls()` all work natively.

Combined with approach B (multi-process RemoteCall), this gives
true cross-app tweak execution.

**Complexity:** high.  Needs a small native bootstrap shim injected
into each target, error handling for apps that restrict JIT, and
lifecycle management when apps suspend.

### E. Hybrid: file-patch + app-kill (recommended first step)

Combine approach A with selective app termination:

1. SystemColor patches `.car` files on disk (already works).
2. After apply, kill cached apps via RemoteCall so they reload.
3. Add LightStandard.car patching for light-mode coverage.

This is the lowest-risk path that gives system-wide color tweaks
today.  The other approaches (B/C/D) are future work once the
primitives are proven.

## jinsb Integration

[34306/jinsb](https://github.com/34306/jinsb) is a JS tweak engine that runs
scripts inside SpringBoard via an in-process hook/injection mechanism. lara runs
JavaScriptCore in the lara app and reaches SpringBoard through RemoteCall, so
the bridge exposes a jinsb-compatible API where the underlying primitive exists:

| jinsb API | lara implementation | Status |
|-----------|---------------------|--------|
| `cls("Name")` | remote class lookup + proxy wrapper | Works |
| `obj.method_(args)` / `obj.call("sel:", args)` | dynamic proxy dispatch using method type encodings and NSInvocation-backed main-thread calls | Works for object/int/BOOL/float/double/struct args & returns |
| `views("Name")` | walks SpringBoard window tree and returns proxies | Works |
| `hook("Class", "sel:", fn)` | JS-originated calls intercepted via proxy (`fn(self, orig, args...)`); matching views refreshed every 1s so native SpringBoard callers do not immediately undo it | Emulated (not a true native method swizzle) |
| `after(s, fn)` / `every(s, fn)` | GCD timers; `every` returns a real stop function | Works |
| `pref("key")`, `onPrefs(fn)` | package.json `prefs` schema; live updates call handlers | Works |
| `onSwitch(fn)` | invoked on stop/uninstall with `false` (and `setTweakActive`) | Works |
| `whenGone(obj, sel, arg)` | deferred restore message sent on stop/uninstall before the engine is torn down | Best-effort (explicit stop/uninstall; cannot run if the app is SIGKILLed) |
| `log(...)` | lara log | Works |
| `device` | `{ model, system, width, height, scale, duo }` | Works |

The `JSTweakEngine` bridge installs a JS `Proxy` wrapper for remote objects and
supports jinsb's underscore-to-colon selector syntax, proxy arrays/dictionaries,
and `String(proxy)`/`description` conversion. `hook()` is emulated for calls
made through the JS bridge (`fn(self, orig, args...)`, where `orig` invokes the
real selector) and matching views are refreshed every second; native SpringBoard
callers outside the JS bridge are not swizzled (true in-process hooking remains
approach D).

Initial jinsb compatibility shim and cross-app tweak RFC were contributed by
[@lxreeeeeeeeenz](https://github.com/lxreeeeeeeeenz) in PR #10; the bridge was
reworked on `dev` into lara's heap-safe cstring reads, `dispatch_sync_f`
main-queue dispatch, Saved Tweaks integration and lifecycle drain guards.

### jinsb source format

jinsb sources are built by `tools/make_source.py` into a `repo.json` index:

```json
{
  "name": "My Source",
  "description": "...",
  "packages": [
    { "id": "com.example.tweak", "name": "...", "version": "1.0",
      "author": "...", "description": "...", "section": "...", "only": "duo",
      "file": "packages/com.example.tweak-1.0.json",
      "sha256": "...", "icon": "icons/com.example.tweak.png" }
  ]
}
```

Each package file contains `"script"` and `"prefs"` (the settings schema), and
`source/source.json` + `tweaks/<Name>/{package.json,tweak.js}` is the input
folder format before compilation. For inline development sources, `packages[]`
may also carry `"script"`/`"prefs"` directly. `RepoTweaksStore` resolves relative
`file` paths against the source URL, downloads package JSONs during refresh,
maps `prefs` (`switch`/`slider`/`text`/`choice`/`note`) into lara's parameter UI,
and caches the resulting script. A hosted `source.json` folder without a
compiled `repo.json` is not discoverable over HTTP (same as jinsb itself); use
`make_source.py` to produce `repo.json`.
