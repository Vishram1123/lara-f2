# Extended JavaScript bridge

Extra functions for QuickLoader and RepoTweaks scripts. Pointers are hex
strings. A bad pointer, function or swizzle can crash SpringBoard.

| Function | Result |
| --- | --- |
| `r_call(name, [args])` | Call a C function with up to 8 integer/pointer arguments. Hex result, or `null`. |
| `r_swizzle(cls, sel, donorCls, donorSel)` | Point a method at an existing method's implementation. `true`/`false`. |
| `r_unswizzle(cls, sel)`, `r_unswizzle_all()` | Restore originals. |
| `r_read(addr, len)` | Up to 4096 bytes as a hex string, or `null`. |
| `r_read64(addr)` | 8 bytes as a hex pointer, or `null`. |
| `r_string(nsstring)` | NSString contents (under 4096 bytes), or `null`. |
| `r_class_name(obj)` | Class name, or `null`. |
| `r_methods(cls)` | Array of `"+sel types"` / `"-sel types"` declared by the class, or `null`. |

Selectors are prefixed with `+` for class methods and `-` (the default) for
instance methods.

## Limits

- `r_call` looks names up with `dlsym` inside lara, so it only finds symbols
  that are also loaded there. Floating point arguments and results do not work.
- Swizzles can only reuse existing implementations. JavaScript cannot act as
  the hook body.
- Saved originals live in lara's memory. If lara is killed, respring to undo.
- `r_msg2_main` now dispatches to SpringBoard's real main thread.

## Example

```js
log(r_methods("SBFloatingDockController").join("\n"));

r_swizzle("SBFloatingDockController", "+isFloatingDockSupported",
          "SBCoverSheetPrimarySlidingViewController", "-_canShowWhileLocked");
// ...
r_unswizzle("SBFloatingDockController", "+isFloatingDockSupported");
```
