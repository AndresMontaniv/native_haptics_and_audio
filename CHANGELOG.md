## 2.0.0

A rewrite of the plugin core. Sounds are now selectively loaded, the catalog grew from 4 to 13, and any app-supplied audio asset plays through the same path as the built-ins.

### ⚠️ Breaking Changes
* **Enums renamed.** `PosSound` → `NativeSound`, `PosHaptic` → `HapticPattern`. The `Pos` prefix was specific to the plugin's original point-of-sale use case. Deprecated aliases are provided and will be removed in 3.0.0.
* **`playSound()` → `play()`.** The new method accepts `volume` and `rate` and returns an awaitable `Future`. `playSound()` remains as a deprecated alias.
* **`initialize()` no longer loads audio.** Sounds load via `preload()` or automatically on first `play()`. To restore 1.x behavior, call `preloadAll(NativeSound.values)`.
* **iOS silent-switch behavior is now configurable.** 1.x used `AudioServices`, which is always silenced by the hardware ringer switch. The default `respectSilentSwitch: true` preserves that; pass `false` to play regardless.
* **Minimum Flutter raised to 3.41.0 / Dart 3.11.** 1.1.0 declared `flutter: '>=3.27.0'` alongside a Dart constraint that already excluded everything below 3.41, so the Flutter bound was never enforceable and surfaced as a confusing Dart resolution error. The two now agree. In practice this excludes no one who could install 1.1.0.

### New Features
* **Custom sounds.** `CustomSound('assets/sfx/boom.m4a')` plays any asset the host app or another package declares — no native changes required.
* **Nine new bundled sounds**, bringing the catalog to 13: `appError`, `paymentSuccess`, `deviceConnected`, `buzzerError`, `errorChime`, `walletConfirm`, `nfcSuccess`, `softSuccess`, `transactionSuccess`.
* **Two-tier memory model.** `preload()` pins sounds so they are never evicted; `play()` populates a least-recently-used cache bounded by `maxCachedSounds` (default 10). A plain LRU would evict the very sound you preloaded for latency; pinning prevents that.
* **Per-play `volume` and `rate`**, plus `maxStreams` for simultaneous playback.
* **Memory introspection** via `pinnedAssets`, `cachedAssets`, `maxCachedSounds` and `isLoaded()`.
* **New APIs:** `preload()`, `preloadAll()`, `unload()`, `unloadAll()`.
* **Asset verification.** `preload()` and `preloadAll()` return `Future<bool>`, so an app can check its audio at startup and report breakage. Previously a malformed asset produced only a `debugPrint`, so it could ship unnoticed. `play()` is deliberately unchanged — adding an error channel to the hot path would undermine its fire-and-forget contract.
* **`loadTimeout`** (default 10s) bounds a native decode. Without it, a native callback that never fired would hang that sound's future permanently — and because in-flight futures are shared, every later request for the same sound too. A timed-out sound is retried cleanly rather than poisoned.
* **Unsupported-format warning.** Loading an asset whose extension is outside `.m4a` / `.wav` / `.mp3` logs once, naming the problem instead of leaving an opaque native decode error.

### Known Platform Limits
* **`.ogg` is Android-only.** `SoundPool` decodes Vorbis; iOS Core Audio has no Vorbis decoder, so an `.ogg` asset passes Android testing and then fails silently on iOS. It is documented as unsupported and now triggers a warning.
* **Android silently truncates oversized clips.** `SoundPool` enforces an internal sample-size limit; past it, a load may report success while playback is cut short, with no error on any channel. This is the one failure mode the plugin cannot surface, which is why the ~5 second duration ceiling is documented as a hard constraint.
* **iOS holds audio as float32**, so a resident sound costs roughly twice its Android footprint (~176 KB/s vs ~88 KB/s).

### Architecture
* **Audio ships as Flutter package assets** rather than duplicated `res/raw` and iOS bundle copies. One file per sound instead of two, and the native layer no longer hardcodes any sound name — adding a sound is a one-line Dart change requiring no native edits and no Pigeon regeneration.
* **Converted the catalog to AAC (`.m4a`).** Package audio dropped from ~2.4 MB duplicated to ~254 KB. Since both platforms decode to PCM once at load, playback latency is unchanged.
* **iOS rewritten from `AudioServices` to `AVAudioEngine`** with a round-robin `AVAudioPlayerNode` pool over preloaded PCM buffers — the direct analogue of Android's `SoundPool`. This enables per-play volume and rate, and lifts the 30-second clip ceiling. Buffers are normalized to one canonical mono format at load so any sound can play on any voice; stereo sources are downmixed, halving what each resident sound costs in RAM. Adds handling for audio-session interruptions and route changes.
* **iOS haptic generators are now cached**, so `prepare()` actually warms the Taptic Engine ahead of the triggering event.

### Fixes
* **Pigeon `swiftOut` pointed at the deleted `ios/Classes/` directory.** Regenerating silently wrote to a dead folder and left the real Swift file stale.
* **Android load completion is matched by `sampleId`**, replacing a non-atomic shared counter that could miscount concurrent decodes.
* **`initialize()` no longer leaks a `SoundPool`** when called without an intervening `release()`.
* **`maxStreams` is no longer hardcoded to 4**, which was tied to the old catalog size.
* **`release()` now fails in-flight loads** instead of orphaning their Dart futures.
* **`PrivacyInfo.xcprivacy` is now declared in `Package.swift`**, so SwiftPM builds ship the manifest CocoaPods builds already included.
* **Removed `android/settings.gradle.kts`**, which contained Groovy syntax and would have failed had Gradle selected it.
* **Android now builds under AGP 9.** `android { kotlinOptions { jvmTarget } }` moved to the `compilerOptions` DSL. KGP 2.3 raised that deprecation to error level and AGP 9 dropped the extension, so consuming apps on AGP 9 failed with three script compilation errors before any of this plugin's code was reached.
* **Kotlin plugin is applied only on AGP 8.** AGP 9 supplies Kotlin itself, and Flutter 3.44+ applies it for plugin projects, but neither is true on AGP 8 — where 2.0.0's earlier Built-in Kotlin preparation left the plugin's Kotlin sources uncompiled. Applied imperatively rather than through `plugins {}`, so this plugin is not named in Flutter's warning about plugins that declare KGP.
* **Android unit tests never ran.** `testOptions` selected the JUnit Platform while the suite is JUnit 4, so the task passed having discovered nothing. Added the vintage engine, and fixed the three haptic tests this exposed (a doubled Mockito argument matcher).

### Testing
* Dart suite expanded from 12 to 41 tests, covering LRU eviction, pin exemption, load deduplication, and the full lifecycle.
* Android JUnit tests added for lifecycle guards and vibrator caching.
* Integration tests now verify real asset resolution, the full catalog decoding, eviction, and custom-asset playback on device.

## 1.1.0

### Ecosystem & Modernization Migrations
* **iOS Swift Package Manager (SwiftPM):** Fully migrated iOS platform code to the official SwiftPM layout (`ios/native_haptics_and_audio/Package.swift`) while maintaining dual-mode CocoaPods compatibility. Configured explicit `FlutterFramework` dependency and asset loading for Flutter 3.27+.
* **Android Built-in Kotlin:** Removed legacy Kotlin Gradle Plugin (KGP) dependencies from `build.gradle.kts` in alignment with Flutter's "Built-in Kotlin" initiative and cleaned up redundant source set definitions.

### Concurrency & Stability Fixes
* **Dart Initialization Race Condition:** Hardened `NativeHapticsAndAudioRepository.initialize()` using `Future<void>?` caching. Concurrent callers now wait for the active initialization to complete instead of risking in-flight execution races.
* **Android SoundPool Callback Guard:** Protected `SoundPool.setOnLoadCompleteListener` with an `AtomicBoolean` to guarantee the Pigeon `Result` callback is invoked exactly once regardless of asynchronous multi-asset load callbacks.

### Developer Experience & Testing
* **Testing Reset Hook:** Added `@visibleForTesting` `NativeHapticsAndAudioRepository.resetForTesting()` to facilitate test isolation in consuming applications and plugin tests.
* **Native Android Unit Tests:** Added JUnit 4 test suite with Mockito to verify native haptic motor triggers and waveform pattern dispatches.
* **Strict Static Analysis:** Enabled `strict-casts` and `strict-inference` in `analysis_options.yaml`.


## 1.0.1
* Fix pub.dev description length warning for improved SEO scoring.

## 1.0.0

* Initial release.
* Added zero-latency 16-bit PCM mono audio playback for `scannerBeep`, `warningBeep`, `doubleWarningBeep`, and `kaching`.
* Added ultra-low latency hardware haptic feedback for `success` (crisp UI impact), `warning`, and `error`.
* Implemented graceful fallback logic to prevent runtime crashes on unsupported desktop and web platforms.