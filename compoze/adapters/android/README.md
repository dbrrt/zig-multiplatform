# compoze Android adapter

The Android counterpart of `../gtk4/compoze_gtk.c` and
`../uikit/CompozeUIKit.swift`: consumes the compoze op stream and
maintains a registry of real Android views keyed by node id. Split into
three layers, each with a different verification status on this repo's
Linux host (there is no Android SDK/NDK, and no `kotlinc`):

| file | needs | verified how |
|---|---|---|
| `jni/compoze_jni.c` | a JDK's `<jni.h>` (found on PATH, not JAVA_HOME — see `findJniIncludeDirs` in build.zig) | **compiles and links** into a real HOST-target (linux-x86_64) shared library, `zig build compoze-<app>-android-test` |
| `java/dev/zmp/compoze/CompozeCore.java` (+ `Verify.java`, `LinkSmoke.java`) | a JDK only, no Android SDK | **compiles and runs**, loading that host `.so` via `System.load` — `compoze-counter-android-test` runs the detailed `Verify` (mount, click ×3, drain, assert `"count: 3"`); `compoze-ledger-android-test` / `compoze-explorer-android-test` run the generic `LinkSmoke` against the other two apps. All three fold into `compoze-android-test`. |
| `CompozeAndroidView.kt` | `androidx.core`/Android SDK (`android.widget.*`) | **not verified at all** — there is no `kotlinc` on this host, so unlike `CompozeUIKit.swift` (which at least gets `swiftc -parse`), no compiler anywhere in this repo has looked at this file. Written to the same standard as the other adapters, but treat every line as unbuilt. |

## What "compiles and runs" actually means here

There is no Android device or emulator in the loop. `compoze_jni.c` and
`CompozeCore.java` are the **real** files an Android app would ship
(same package, same class, same native method names — an Android Studio
project just needs to add them and let Gradle cross-compile the JNI
side with the NDK instead of Zig's host target). What build.zig does
instead:

1. Builds `compoze_jni.c` + a PIC compoze static lib into a **host**
   (linux-x86_64) shared library, `libcompoze_<app>_jni.so`.
2. `javac`s `CompozeCore.java` + `Verify.java`/`LinkSmoke.java` with a
   plain JDK, no Android SDK — the decode layer imports nothing but
   `java.nio`/`java.util`.
3. Runs `java -Dcompoze.jni.lib=<absolute path> ... dev.zmp.compoze.Verify`
   (or `LinkSmoke`) — `CompozeCore`'s static initializer reads that
   system property and `System.load()`s the host `.so` directly, instead
   of the normal Android `System.loadLibrary("compoze_jni")` path (which
   needs the library on `java.library.path` / packaged into an APK's
   `jniLibs/` — neither exists here).

So the JNI marshaling (handle lifetime, the `byte[]` op buffer copy, the
little-endian decode) is proven for real, on a real JVM, through a real
native boundary — the same category of proof `CompozeCore.swift`'s host
run is for iOS. What is NOT proven is anything Android-specific:
cross-compiling the same `compoze_jni.c` with the NDK toolchain,
packaging the `.so` per-ABI into `jniLibs/`, and — the largest gap —
`CompozeAndroidView.kt` itself.

## Widget mapping

| compoze kind | Android | notes |
|---|---|---|
| `column` / `row` | `LinearLayout` (`VERTICAL`/`HORIZONTAL`) | `spacing` prop (default 6dp) emulated via a per-child margin (`LinearLayout` has no gap property without a divider drawable); `padding` (abi v2) -> `setPadding` |
| `scroll` | `ScrollView` wrapping a vertical `LinearLayout` | |
| `section` | a `LinearLayout`: bold `TextView` title over a vertical `LinearLayout(spacing 6)` | Android has no GroupBox either; hand-built, same shape as UIKit's |
| `text` | `TextView` | `style`: 1=heading→bold, 2=mono→`Typeface.MONOSPACE`, 3=err→red, 4=muted→gray |
| `button` | `Button` | `setOnClickListener` → `CLICK`; `tone` (abi v2): sketch-level bold+accent / bold+red text approximation |
| `text_field` | `EditText` | `TextWatcher.afterTextChanged` → `TEXT_CHANGED`; `setOnEditorActionListener` → `SUBMIT`; `keyboard` → `inputType` |
| `toggle` | `LinearLayout(horizontal)` of `[TextView, Switch]` | `Switch` carries no label; `setOnCheckedChangeListener` → `TOGGLED` |
| `select` | `Button` showing a `PopupMenu` of the options | same reasoning as UIKit's `UIMenu` button: no cross-version-safe native "labeled dropdown with stable ids" widget |
| `option` | **no view** | data-only registry entry; routed into the parent select's `PopupMenu`, built fresh on each tap rather than kept alive |

`enabled` → `.isEnabled` on whichever control kind carries it.

## move_child (abi v2)

Same-parent reorder, wire index post-removal. LinearLayout has no move
API, so the sketch does `removeView` + `addView(view, index)` on the SAME
View instance — EditText text and scroll positions are preserved; focus
may drop across the unparent. (Sketch-level like the rest of
`CompozeAndroidView.kt`; the Java decode layer's MOVE_CHILD arm *is*
host-verified via `Verify.java`.)

## The guard this platform does NOT need

Same finding as UIKit (`../uikit/README.md`): setting a View's value
property programmatically (`editText.setText(...)`,
`switch.isChecked = ...`) does not itself fire the corresponding
listener on Android either — no signal-blocking guard exists here for
the same reason none exists in `CompozeUIKit.swift`.

## The guard that still applies

A controlled `EditText`'s value round-trips as `TEXT_CHANGED` → update →
a `value` set_prop carrying the same string back. `setFieldValue`
compares first and skips when equal; on a genuine change it saves and
restores the cursor position — the same shape as the GTK and UIKit
adapters' text-field guard.

## Option routing

`select` takes `option` children on the wire, but a `PopupMenu` is
built and shown transiently (there's no persistent, index-addressable
menu model to keep in sync the way GTK's `GtkStringList` or UIKit's
`UIMenu` are), so — same as every other adapter — option nodes get no
view. They live in the registry as data-only records (label,
`option_id`), and the select `Button`'s visible title is refreshed from
the adapter's own child vector whenever an option or `selected_id`
changes (`refreshSelectTitle`); the actual menu of choices is built from
that same vector fresh on each tap (`showSelectMenu`). `SELECTION_CHANGED`
crosses back with the tapped option's `option_id` as text — an index
never touches the wire in either direction.

## Lifecycle (illustrative — see the verification-status table above)

```kotlin
val core = CompozeCore()
val adapter = CompozeAndroidView(context, core, container)
core.mount()
val handler = Handler(Looper.getMainLooper())
val pump = object : Runnable {
    override fun run() {
        adapter.pump()
        handler.postDelayed(this, 50)
    }
}
// start in onResume, handler.removeCallbacks(pump) in onPause — same
// visibility-scoped cadence as CompozeViewController on iOS.
```

## What is verified, and where

- `zig build compoze-android-test` (or the per-app
  `compoze-{counter,ledger,explorer}-android-test` steps): the JNI
  bridge and `CompozeCore.java`'s decode layer, compiled and run against
  a real host shared library built from each app's static lib in turn.
- Nothing else. `CompozeAndroidView.kt` has not been built, parsed, or
  otherwise looked at by any tool in this repo.
