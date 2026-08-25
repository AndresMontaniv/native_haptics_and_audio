import 'dart:io';

import 'package:flutter/foundation.dart';

import 'messages.g.dart';
import 'sound.dart';

/// The default ceiling for the on-demand sound cache.
///
/// Decoded audio costs roughly 88 KB per second of mono 44.1 kHz PCM, so ten
/// typical notification clips occupy a little over 1 MB.
const int kDefaultMaxCachedSounds = 10;

/// The default number of sounds that may play simultaneously.
const int kDefaultMaxStreams = 8;

/// How long a single native decode may take before it is abandoned.
///
/// Generous by design: a large clip on a slow device is legitimately slow. The
/// timeout exists to stop a native callback that never fires from hanging a
/// Dart future forever, not to enforce a performance budget.
const Duration kDefaultLoadTimeout = Duration(seconds: 10);

/// File extensions known to decode on both Android and iOS.
///
/// Deliberately excludes `.ogg`: Android's `SoundPool` handles Vorbis but iOS
/// Core Audio has no Vorbis decoder, so an `.ogg` asset passes Android testing
/// and then fails silently on iOS.
const Set<String> kSupportedExtensions = <String>{'.m4a', '.wav', '.mp3'};

/// Singleton repository that wraps the Pigeon-generated [HapticsAndAudioApi].
///
/// This class is the **only** public API for consumers of this plugin.
/// It guards against double-initialization, manages native audio memory,
/// logs errors gracefully, and silently no-ops on unsupported platforms
/// (Web, Windows, macOS, Linux).
///
/// ## Memory model
///
/// Audio is held in native RAM as decoded PCM, so the plugin bounds what stays
/// resident using two tiers:
///
/// * **Pinned** — sounds passed to [preload]. Never evicted automatically;
///   only [unload] or [unloadAll] removes them. Pin the sounds you play often
///   and latency-critical paths stay warm.
/// * **Cached** — sounds loaded on demand by [play]. Held in a least-recently-
///   used cache capped at `maxCachedSounds` (default
///   [kDefaultMaxCachedSounds]). When full, the least recently played sound is
///   evicted.
///
/// This split matters: under a plain LRU, preloading a hot sound and then
/// playing enough other sounds would evict the very sound you cared about.
/// Pinning makes that impossible.
///
/// {@template native_haptics_and_audio.usage}
/// ```dart
/// final repo = NativeHapticsAndAudioRepository.instance;
/// await repo.initialize();
///
/// // Keep the hot path warm.
/// await repo.preload(NativeSound.scannerBeep);
/// await repo.play(NativeSound.scannerBeep);      // zero-latency
///
/// // Occasional sounds need no ceremony — they load on first use.
/// await repo.play(NativeSound.transactionSuccess);
/// await repo.play(const CustomSound('assets/sfx/boom.m4a'));
///
/// await repo.playHaptic(HapticPattern.success);
/// await repo.release();
/// ```
/// {@endtemplate}
class NativeHapticsAndAudioRepository {
  NativeHapticsAndAudioRepository._({
    HapticsAndAudioApi? api,
    bool? platformOverride,
  })  : _api = api ?? HapticsAndAudioApi(),
        _platformOverride = platformOverride;

  /// The single shared instance used by production code.
  static NativeHapticsAndAudioRepository get instance => _instance;
  static NativeHapticsAndAudioRepository _instance = NativeHapticsAndAudioRepository._();

  /// Resets the singleton instance to a clean state.
  @visibleForTesting
  static void resetForTesting() {
    _instance = NativeHapticsAndAudioRepository._();
  }

  /// Creates an isolated instance backed by the given [api].
  ///
  /// The optional [platformOverride] lets tests pretend the platform is
  /// supported (`true`) or unsupported (`false`) without running on a
  /// real device.
  @visibleForTesting
  factory NativeHapticsAndAudioRepository.forTesting(
    HapticsAndAudioApi api, {
    bool platformOverride = true,
  }) =>
      NativeHapticsAndAudioRepository._(
        api: api,
        platformOverride: platformOverride,
      );

  final HapticsAndAudioApi _api;
  final bool? _platformOverride;

  bool _initialized = false;
  Future<void>? _initFuture;
  int _maxCachedSounds = kDefaultMaxCachedSounds;
  Duration _loadTimeout = kDefaultLoadTimeout;

  /// Asset keys already warned about, so a bad extension logs once rather than
  /// on every retry.
  final Set<String> _warnedExtensions = <String>{};

  /// Asset keys explicitly pinned via [preload]. Exempt from LRU eviction.
  final Set<String> _pinned = <String>{};

  /// Asset keys loaded on demand, ordered least- to most-recently used.
  ///
  /// Dart's default [Map] preserves insertion order, so the first key is
  /// always the eviction candidate.
  final Map<String, bool> _cached = <String, bool>{};

  /// In-flight [load] calls, keyed by asset, so concurrent requests for the
  /// same sound share one native decode.
  final Map<String, Future<void>> _loadFutures = <String, Future<void>>{};

  /// Whether [initialize] has completed successfully.
  bool get isInitialized => _initialized;

  /// Asset keys currently pinned in native RAM via [preload].
  Set<String> get pinnedAssets => Set<String>.unmodifiable(_pinned);

  /// Asset keys currently held in the on-demand LRU cache,
  /// ordered least- to most-recently used.
  List<String> get cachedAssets => List<String>.unmodifiable(_cached.keys);

  /// The maximum number of sounds the on-demand cache will hold.
  int get maxCachedSounds => _maxCachedSounds;

  /// Whether [sound] is currently resident in native RAM, in either tier.
  bool isLoaded(Sound sound) => _isResident(sound.assetKey);

  /// Returns `true` only on Android and iOS — the platforms with
  /// native bridge implementations.
  bool get _isSupported {
    if (_platformOverride != null) return _platformOverride;
    if (kIsWeb) return false;
    return Platform.isAndroid || Platform.isIOS;
  }

  void _logUnsupported() {
    debugPrint(
      'NativeHapticsAndAudio: Platform not supported. '
      'Ignoring hardware feedback call.',
    );
  }

  bool _isResident(String key) => _pinned.contains(key) || _cached.containsKey(key);

  // ──────────────────────────────────────────────
  // Lifecycle
  // ──────────────────────────────────────────────

  /// Builds the native audio engine and prepares the haptic generators.
  ///
  /// Loads **no** audio — call [preload], or let [play] load on demand.
  ///
  /// [maxCachedSounds] caps the on-demand LRU cache; pinned sounds are not
  /// counted against it. [maxStreams] caps simultaneous playback.
  /// [respectSilentSwitch] controls whether iOS silences this plugin when the
  /// hardware ringer switch is off; it has no effect on Android.
  ///
  /// [loadTimeout] bounds how long a single native decode may take before it is
  /// abandoned. Raise it if you load large clips on low-end devices.
  ///
  /// Safe to call multiple times — subsequent calls are no-ops, and the
  /// configuration from the first successful call is retained.
  Future<void> initialize({
    int maxCachedSounds = kDefaultMaxCachedSounds,
    int maxStreams = kDefaultMaxStreams,
    bool respectSilentSwitch = true,
    Duration loadTimeout = kDefaultLoadTimeout,
  }) async {
    if (!_isSupported) {
      _logUnsupported();
      return;
    }
    if (_initialized) return;

    if (_initFuture != null) {
      await _initFuture;
      return;
    }

    _maxCachedSounds = maxCachedSounds < 1 ? 1 : maxCachedSounds;
    _loadTimeout = loadTimeout;

    _initFuture = _api.initialize(
      AudioConfig(
        maxStreams: maxStreams,
        respectSilentSwitch: respectSilentSwitch,
      ),
    );
    try {
      await _initFuture;
      _initialized = true;
    } catch (e) {
      debugPrint('NativeHapticsAndAudio: init failed — $e');
    } finally {
      _initFuture = null;
    }
  }

  /// Tears down the native audio engine and releases all resources.
  ///
  /// After calling this, [initialize] must be called again before playback.
  /// Silently no-ops on unsupported platforms.
  Future<void> release() async {
    if (!_isSupported) return;
    if (!_initialized) return;
    try {
      await _api.release();
      _initialized = false;
      _pinned.clear();
      _cached.clear();
      _loadFutures.clear();
    } catch (e) {
      debugPrint('NativeHapticsAndAudio: release failed — $e');
    }
  }

  // ──────────────────────────────────────────────
  // Loading
  // ──────────────────────────────────────────────

  /// Loads [sound] into native RAM and **pins** it there.
  ///
  /// Pinned sounds are never evicted automatically — use this for audio on
  /// latency-critical paths, such as a scanner beep fired many times per
  /// minute. Call [unload] to release one.
  ///
  /// Completes once the audio is fully decoded and ready to play. Safe to call
  /// repeatedly; an already-pinned sound completes immediately.
  ///
  /// Returns whether the sound is resident afterwards. This is the only way to
  /// detect a malformed, missing, or unsupported asset — [play] deliberately
  /// stays silent. Verifying at startup catches broken audio before a user
  /// does:
  ///
  /// ```dart
  /// if (!await repo.preloadAll(mySounds)) {
  ///   // Report to crash reporting — an asset is missing or malformed.
  /// }
  /// ```
  ///
  /// Returns `false` when the load fails, when called before [initialize], and
  /// on unsupported platforms — where every call is a no-op by design.
  Future<bool> preload(Sound sound) async {
    if (!_isSupported) {
      _logUnsupported();
      return false;
    }
    if (!_initialized) {
      debugPrint('NativeHapticsAndAudio: preload ignored — call initialize() first.');
      return false;
    }

    final String key = sound.assetKey;
    if (_pinned.contains(key)) return true;

    // Promote from the on-demand cache without a redundant native decode.
    if (_cached.remove(key) != null) {
      _pinned.add(key);
      _warnIfPinnedExceedsCache();
      return true;
    }

    try {
      await _load(key);
      _pinned.add(key);
      _warnIfPinnedExceedsCache();
      return true;
    } catch (e) {
      debugPrint('NativeHapticsAndAudio: preload failed for $key — $e');
      return false;
    }
  }

  /// Loads and pins every sound in [sounds] concurrently.
  ///
  /// Returns `true` only if **every** sound loaded. Sounds are attempted
  /// independently, so one failure does not prevent the others from loading.
  ///
  /// See [preload].
  Future<bool> preloadAll(Iterable<Sound> sounds) async {
    final List<bool> results = await Future.wait(sounds.map(preload));
    return !results.contains(false);
  }

  /// Evicts [sound] from native RAM, whether pinned or cached.
  ///
  /// No-ops if the sound is not currently resident.
  Future<void> unload(Sound sound) async {
    if (!_isSupported || !_initialized) return;

    final String key = sound.assetKey;
    if (!_isResident(key)) return;

    _pinned.remove(key);
    _cached.remove(key);
    try {
      await _api.unload(key);
    } catch (e) {
      debugPrint('NativeHapticsAndAudio: unload failed for $key — $e');
    }
  }

  /// Evicts every resident sound from native RAM, pinned and cached alike.
  ///
  /// The audio engine stays running, so playback resumes as soon as sounds are
  /// loaded again.
  Future<void> unloadAll() async {
    if (!_isSupported || !_initialized) return;

    _pinned.clear();
    _cached.clear();
    try {
      await _api.unloadAll();
    } catch (e) {
      debugPrint('NativeHapticsAndAudio: unloadAll failed — $e');
    }
  }

  // ──────────────────────────────────────────────
  // Playback
  // ──────────────────────────────────────────────

  /// Plays [sound] on the native audio engine.
  ///
  /// If the sound is already resident the platform message is dispatched
  /// **synchronously**, before this method's future is created — playback
  /// latency is identical to a preloaded sound. Otherwise the sound is decoded
  /// first (a one-time cost of a few milliseconds) and inserted into the
  /// on-demand LRU cache, evicting the least recently used entry if the cache
  /// is full.
  ///
  /// [volume] is a linear gain from `0.0` to `1.0`. [rate] is a speed
  /// multiplier where `1.0` is the original pitch and tempo.
  ///
  /// Errors are caught and logged via [debugPrint]. Silently no-ops if
  /// [initialize] has not been called or the platform is unsupported.
  Future<void> play(
    Sound sound, {
    double volume = 1.0,
    double rate = 1.0,
  }) {
    if (!_isSupported) {
      _logUnsupported();
      return Future<void>.value();
    }
    if (!_initialized) return Future<void>.value();

    final String key = sound.assetKey;

    // Fast path: dispatch before any await so a hot sound keeps v1 latency.
    if (_isResident(key)) {
      _touch(key);
      return _dispatchPlay(key, volume, rate);
    }

    return _loadThenPlay(key, volume, rate);
  }

  /// Triggers the given haptic [pattern] on the native vibration engine.
  ///
  /// Errors are caught and logged via [debugPrint]. Silently no-ops if
  /// [initialize] has not been called or the platform is unsupported.
  Future<void> playHaptic(HapticPattern pattern) {
    if (!_isSupported) {
      _logUnsupported();
      return Future<void>.value();
    }
    if (!_initialized) return Future<void>.value();

    return _api.playHaptic(pattern).catchError((Object e) {
      debugPrint('NativeHapticsAndAudio: playHaptic failed — $e');
    });
  }

  // ──────────────────────────────────────────────
  // Private helpers
  // ──────────────────────────────────────────────

  Future<void> _dispatchPlay(String key, double volume, double rate) {
    return _api.play(key, volume, rate).catchError((Object e) {
      debugPrint('NativeHapticsAndAudio: play failed for $key — $e');
    });
  }

  Future<void> _loadThenPlay(String key, double volume, double rate) async {
    try {
      await _load(key);
    } catch (e) {
      debugPrint('NativeHapticsAndAudio: play failed for $key — $e');
      return;
    }

    // release() or unloadAll() may have landed while we were decoding.
    if (!_initialized) return;

    _admitToCache(key);
    await _dispatchPlay(key, volume, rate);
  }

  /// Decodes [key] natively, sharing one future across concurrent callers.
  ///
  /// The timeout guards against a native callback that never fires, which would
  /// otherwise hang this future — and, because the future is cached below,
  /// every later request for the same sound. Retrying after a timeout is safe:
  /// both native implementations short-circuit on an already-resident key, so a
  /// decode that finished late is not repeated.
  Future<void> _load(String key) {
    final Future<void>? inFlight = _loadFutures[key];
    if (inFlight != null) return inFlight;

    _warnIfUnsupportedExtension(key);

    final Future<void> future = _api.load(key).timeout(_loadTimeout).whenComplete(() {
      _loadFutures.remove(key);
    });
    _loadFutures[key] = future;
    return future;
  }

  /// Logs once per asset when its extension is not known to work on both
  /// platforms.
  ///
  /// A warning only — the load still proceeds, since the platforms accept
  /// formats beyond this list. It exists to turn an opaque native decode error
  /// into a message that names the actual problem.
  void _warnIfUnsupportedExtension(String key) {
    final int dot = key.lastIndexOf('.');
    final String extension = dot == -1 ? '' : key.substring(dot).toLowerCase();
    if (kSupportedExtensions.contains(extension)) return;
    if (!_warnedExtensions.add(key)) return;

    final String detail = extension == '.ogg'
        ? "'.ogg' decodes on Android but not on iOS, which has no Vorbis decoder."
        : "'$extension' is not a format this plugin is known to support.";
    debugPrint(
      'NativeHapticsAndAudio: $key — $detail '
      'Supported on both platforms: ${kSupportedExtensions.join(', ')}.',
    );
  }

  /// Inserts [key] into the LRU cache, evicting as needed to stay within
  /// [maxCachedSounds]. Pinned sounds are never candidates for eviction.
  void _admitToCache(String key) {
    if (_pinned.contains(key)) return;

    while (_cached.isNotEmpty && _cached.length >= _maxCachedSounds) {
      final String oldest = _cached.keys.first;
      _cached.remove(oldest);
      _api.unload(oldest).catchError((Object e) {
        debugPrint('NativeHapticsAndAudio: evicting $oldest failed — $e');
      });
    }

    _cached[key] = true;
  }

  /// Marks [key] as most-recently-used.
  ///
  /// Dart's [Map] does not reorder on re-assignment, so the entry is removed
  /// and re-inserted to move it to the tail.
  void _touch(String key) {
    if (_cached.remove(key) != null) {
      _cached[key] = true;
    }
  }

  void _warnIfPinnedExceedsCache() {
    if (_pinned.length > _maxCachedSounds) {
      debugPrint(
        'NativeHapticsAndAudio: ${_pinned.length} sounds are pinned, which '
        'exceeds maxCachedSounds ($_maxCachedSounds). Pinned sounds are never '
        'evicted, so native memory will keep growing. Consider raising '
        'maxCachedSounds or unloading sounds you no longer need.',
      );
    }
  }
}
