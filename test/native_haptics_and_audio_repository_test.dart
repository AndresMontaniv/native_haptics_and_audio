import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:native_haptics_and_audio/native_haptics_and_audio.dart';
import 'package:native_haptics_and_audio/src/messages.g.dart';

/// A fake [HapticsAndAudioApi] that records every call in-memory
/// without touching the platform channel.
class FakeHapticsAndAudioApi extends HapticsAndAudioApi {
  FakeHapticsAndAudioApi() : super(binaryMessenger: _NoOpBinaryMessenger());

  bool initializeCalled = false;
  bool releaseCalled = false;
  bool unloadAllCalled = false;
  AudioConfig? lastConfig;

  /// Asset keys passed to [load], in call order. Duplicates are meaningful:
  /// they prove a redundant native decode was requested.
  final List<String> loaded = <String>[];
  final List<String> unloaded = <String>[];
  final List<PlayCall> played = <PlayCall>[];
  final List<HapticPattern> hapticsPlayed = <HapticPattern>[];

  bool shouldThrow = false;

  /// When set, [load] parks on this completer so tests can drive concurrency.
  Completer<void>? loadGate;

  @override
  Future<void> initialize(AudioConfig config) async {
    if (shouldThrow) throw PlatformException(code: 'TEST_ERROR');
    initializeCalled = true;
    lastConfig = config;
  }

  @override
  Future<void> load(String assetKey) async {
    if (shouldThrow) throw PlatformException(code: 'TEST_ERROR');
    loaded.add(assetKey);
    if (loadGate != null) await loadGate!.future;
  }

  @override
  Future<void> play(String assetKey, double volume, double rate) async {
    if (shouldThrow) throw PlatformException(code: 'TEST_ERROR');
    played.add(PlayCall(assetKey, volume, rate));
  }

  @override
  Future<void> unload(String assetKey) async {
    if (shouldThrow) throw PlatformException(code: 'TEST_ERROR');
    unloaded.add(assetKey);
  }

  @override
  Future<void> unloadAll() async {
    if (shouldThrow) throw PlatformException(code: 'TEST_ERROR');
    unloadAllCalled = true;
  }

  @override
  Future<void> playHaptic(HapticPattern pattern) async {
    if (shouldThrow) throw PlatformException(code: 'TEST_ERROR');
    hapticsPlayed.add(pattern);
  }

  @override
  Future<void> release() async {
    if (shouldThrow) throw PlatformException(code: 'TEST_ERROR');
    releaseCalled = true;
  }
}

/// A single recorded [HapticsAndAudioApi.play] invocation.
class PlayCall {
  const PlayCall(this.assetKey, this.volume, this.rate);

  final String assetKey;
  final double volume;
  final double rate;
}

/// A [BinaryMessenger] that never sends messages — used only to
/// satisfy the [HapticsAndAudioApi] constructor in test.
class _NoOpBinaryMessenger extends BinaryMessenger {
  @override
  Future<void> handlePlatformMessage(
    String channel,
    ByteData? data,
    PlatformMessageResponseCallback? callback,
  ) async {}

  @override
  Future<ByteData?>? send(String channel, ByteData? message) => null;

  @override
  void setMessageHandler(
    String channel,
    MessageHandler? handler,
  ) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeHapticsAndAudioApi fakeApi;
  late NativeHapticsAndAudioRepository repo;

  setUp(() {
    fakeApi = FakeHapticsAndAudioApi();
    repo = NativeHapticsAndAudioRepository.forTesting(fakeApi);
  });

  /// The first N built-in sounds, as a convenient pool of distinct assets.
  List<NativeSound> sounds(int count) => NativeSound.values.take(count).toList();

  group('initialize', () {
    test('calls the native API and sets isInitialized', () async {
      await repo.initialize();

      expect(fakeApi.initializeCalled, isTrue);
      expect(repo.isInitialized, isTrue);
    });

    test('forwards configuration to the native layer', () async {
      await repo.initialize(maxStreams: 3, respectSilentSwitch: false);

      expect(fakeApi.lastConfig?.maxStreams, 3);
      expect(fakeApi.lastConfig?.respectSilentSwitch, isFalse);
    });

    test('loads no audio', () async {
      await repo.initialize();

      expect(fakeApi.loaded, isEmpty);
    });

    test('is idempotent', () async {
      await repo.initialize();
      fakeApi.initializeCalled = false;
      await repo.initialize();

      expect(fakeApi.initializeCalled, isFalse);
    });

    test('concurrent calls share a single native initialize', () async {
      await Future.wait<void>(<Future<void>>[
        repo.initialize(),
        repo.initialize(),
        repo.initialize(),
      ]);

      expect(repo.isInitialized, isTrue);
    });

    test('clamps maxCachedSounds to at least one', () async {
      await repo.initialize(maxCachedSounds: 0);

      expect(repo.maxCachedSounds, 1);
    });

    test('swallows native errors and stays uninitialized', () async {
      fakeApi.shouldThrow = true;
      await repo.initialize();

      expect(repo.isInitialized, isFalse);
    });
  });

  group('preload', () {
    test('loads and pins the sound', () async {
      await repo.initialize();
      await repo.preload(NativeSound.scannerBeep);

      expect(fakeApi.loaded, <String>[NativeSound.scannerBeep.assetKey]);
      expect(repo.pinnedAssets, contains(NativeSound.scannerBeep.assetKey));
      expect(repo.isLoaded(NativeSound.scannerBeep), isTrue);
    });

    test('does not re-decode an already-pinned sound', () async {
      await repo.initialize();
      await repo.preload(NativeSound.scannerBeep);
      await repo.preload(NativeSound.scannerBeep);

      expect(fakeApi.loaded, hasLength(1));
    });

    test('promotes a cached sound to pinned without re-decoding', () async {
      await repo.initialize();
      await repo.play(NativeSound.kaching);
      expect(repo.cachedAssets, contains(NativeSound.kaching.assetKey));

      await repo.preload(NativeSound.kaching);

      expect(fakeApi.loaded, hasLength(1));
      expect(repo.pinnedAssets, contains(NativeSound.kaching.assetKey));
      expect(repo.cachedAssets, isEmpty);
    });

    test('preloadAll pins every sound', () async {
      await repo.initialize();
      await repo.preloadAll(sounds(3));

      expect(repo.pinnedAssets, hasLength(3));
    });

    test('no-ops before initialize', () async {
      await repo.preload(NativeSound.scannerBeep);

      expect(fakeApi.loaded, isEmpty);
      expect(repo.pinnedAssets, isEmpty);
    });

    test('swallows native errors and leaves the sound unpinned', () async {
      await repo.initialize();
      fakeApi.shouldThrow = true;
      await repo.preload(NativeSound.scannerBeep);

      expect(repo.pinnedAssets, isEmpty);
    });
  });

  group('preload result', () {
    test('returns true when the sound loads', () async {
      await repo.initialize();

      expect(await repo.preload(NativeSound.scannerBeep), isTrue);
    });

    test('returns true for an already-pinned sound', () async {
      await repo.initialize();
      await repo.preload(NativeSound.scannerBeep);

      expect(await repo.preload(NativeSound.scannerBeep), isTrue);
    });

    test('returns false when the native load fails', () async {
      await repo.initialize();
      fakeApi.shouldThrow = true;

      expect(await repo.preload(NativeSound.scannerBeep), isFalse);
    });

    test('returns false before initialize', () async {
      expect(await repo.preload(NativeSound.scannerBeep), isFalse);
    });

    test('returns false on unsupported platforms', () async {
      final NativeHapticsAndAudioRepository desktop =
          NativeHapticsAndAudioRepository.forTesting(fakeApi, platformOverride: false);
      await desktop.initialize();

      expect(await desktop.preload(NativeSound.scannerBeep), isFalse);
    });

    test('preloadAll returns true when every sound loads', () async {
      await repo.initialize();

      expect(await repo.preloadAll(sounds(3)), isTrue);
    });

    test('preloadAll returns false if any sound fails', () async {
      await repo.initialize();
      fakeApi.shouldThrow = true;

      expect(await repo.preloadAll(sounds(3)), isFalse);
    });
  });

  group('load timeout', () {
    test('a stalled load times out instead of hanging', () async {
      await repo.initialize(loadTimeout: const Duration(milliseconds: 20));
      // Never completed, standing in for a native callback that never fires.
      fakeApi.loadGate = Completer<void>();

      expect(await repo.preload(NativeSound.scannerBeep), isFalse);
      expect(repo.isLoaded(NativeSound.scannerBeep), isFalse);
    });

    test('a timed-out sound is retried rather than poisoned', () async {
      await repo.initialize(loadTimeout: const Duration(milliseconds: 20));
      fakeApi.loadGate = Completer<void>();
      expect(await repo.preload(NativeSound.scannerBeep), isFalse);

      // The stale future must not be reused, or every retry would hang too.
      fakeApi.loadGate = null;
      expect(await repo.preload(NativeSound.scannerBeep), isTrue);
      expect(fakeApi.loaded, hasLength(2));
    });

    test('play survives a stalled load without throwing', () async {
      await repo.initialize(loadTimeout: const Duration(milliseconds: 20));
      fakeApi.loadGate = Completer<void>();

      await expectLater(repo.play(NativeSound.kaching), completes);
      expect(repo.cachedAssets, isEmpty);
    });
  });

  group('extension pre-check', () {
    test('still attempts to load an unrecognized extension', () async {
      await repo.initialize();
      // A warning is logged, but the platform gets the final say.
      expect(await repo.preload(const CustomSound('assets/doc.pdf')), isTrue);
      expect(fakeApi.loaded, <String>['assets/doc.pdf']);
    });

    test('still attempts to load an .ogg', () async {
      await repo.initialize();

      expect(await repo.preload(const CustomSound('assets/a.ogg')), isTrue);
      expect(fakeApi.loaded, <String>['assets/a.ogg']);
    });

    test('accepts every documented cross-platform extension', () async {
      await repo.initialize();

      for (final String ext in kSupportedExtensions) {
        expect(await repo.preload(CustomSound('assets/clip$ext')), isTrue);
      }
      expect(fakeApi.loaded, hasLength(kSupportedExtensions.length));
    });
  });

  group('play', () {
    test('loads on demand, then plays', () async {
      await repo.initialize();
      await repo.play(NativeSound.kaching);

      expect(fakeApi.loaded, <String>[NativeSound.kaching.assetKey]);
      expect(fakeApi.played.single.assetKey, NativeSound.kaching.assetKey);
      expect(repo.cachedAssets, <String>[NativeSound.kaching.assetKey]);
    });

    test('does not re-decode a resident sound', () async {
      await repo.initialize();
      await repo.play(NativeSound.kaching);
      await repo.play(NativeSound.kaching);

      expect(fakeApi.loaded, hasLength(1));
      expect(fakeApi.played, hasLength(2));
    });

    test('forwards volume and rate', () async {
      await repo.initialize();
      await repo.play(NativeSound.kaching, volume: 0.4, rate: 1.5);

      expect(fakeApi.played.single.volume, 0.4);
      expect(fakeApi.played.single.rate, 1.5);
    });

    test('plays a CustomSound through the same path', () async {
      await repo.initialize();
      await repo.play(const CustomSound('assets/sfx/boom.m4a'));

      expect(fakeApi.loaded, <String>['assets/sfx/boom.m4a']);
      expect(fakeApi.played.single.assetKey, 'assets/sfx/boom.m4a');
    });

    test('concurrent plays of one sound share a single native load', () async {
      await repo.initialize();
      fakeApi.loadGate = Completer<void>();

      final Future<void> a = repo.play(NativeSound.kaching);
      final Future<void> b = repo.play(NativeSound.kaching);
      fakeApi.loadGate!.complete();
      await Future.wait<void>(<Future<void>>[a, b]);

      expect(fakeApi.loaded, hasLength(1));
      expect(fakeApi.played, hasLength(2));
    });

    test('no-ops before initialize', () async {
      await repo.play(NativeSound.kaching);

      expect(fakeApi.loaded, isEmpty);
      expect(fakeApi.played, isEmpty);
    });

    test('swallows native errors', () async {
      await repo.initialize();
      fakeApi.shouldThrow = true;

      await expectLater(repo.play(NativeSound.kaching), completes);
    });
  });

  group('LRU cache', () {
    test('evicts the least recently used sound when full', () async {
      await repo.initialize(maxCachedSounds: 3);
      final List<NativeSound> pool = sounds(4);

      for (final NativeSound sound in pool) {
        await repo.play(sound);
      }

      expect(repo.cachedAssets, hasLength(3));
      expect(fakeApi.unloaded, <String>[pool[0].assetKey]);
      expect(repo.isLoaded(pool[0]), isFalse);
      expect(repo.isLoaded(pool[3]), isTrue);
    });

    test('playing a cached sound marks it most recently used', () async {
      await repo.initialize(maxCachedSounds: 3);
      final List<NativeSound> pool = sounds(4);

      await repo.play(pool[0]);
      await repo.play(pool[1]);
      await repo.play(pool[2]);
      // Touch the oldest so it is no longer the eviction candidate.
      await repo.play(pool[0]);
      await repo.play(pool[3]);

      expect(fakeApi.unloaded, <String>[pool[1].assetKey]);
      expect(repo.isLoaded(pool[0]), isTrue);
    });

    test('never evicts a pinned sound', () async {
      await repo.initialize(maxCachedSounds: 2);
      await repo.preload(NativeSound.scannerBeep);

      // Play enough distinct sounds to cycle the cache several times over.
      for (final NativeSound sound in NativeSound.values.skip(1).take(8)) {
        await repo.play(sound);
      }

      expect(repo.isLoaded(NativeSound.scannerBeep), isTrue);
      expect(fakeApi.unloaded, isNot(contains(NativeSound.scannerBeep.assetKey)));
    });

    test('pinned sounds do not count against the cache ceiling', () async {
      await repo.initialize(maxCachedSounds: 2);
      await repo.preloadAll(sounds(3));

      await repo.play(NativeSound.values[3]);
      await repo.play(NativeSound.values[4]);

      expect(repo.pinnedAssets, hasLength(3));
      expect(repo.cachedAssets, hasLength(2));
      expect(fakeApi.unloaded, isEmpty);
    });
  });

  group('unload', () {
    test('removes a pinned sound', () async {
      await repo.initialize();
      await repo.preload(NativeSound.scannerBeep);
      await repo.unload(NativeSound.scannerBeep);

      expect(fakeApi.unloaded, <String>[NativeSound.scannerBeep.assetKey]);
      expect(repo.pinnedAssets, isEmpty);
      expect(repo.isLoaded(NativeSound.scannerBeep), isFalse);
    });

    test('removes a cached sound', () async {
      await repo.initialize();
      await repo.play(NativeSound.kaching);
      await repo.unload(NativeSound.kaching);

      expect(repo.cachedAssets, isEmpty);
    });

    test('no-ops for a sound that is not resident', () async {
      await repo.initialize();
      await repo.unload(NativeSound.kaching);

      expect(fakeApi.unloaded, isEmpty);
    });

    test('unloadAll clears both tiers', () async {
      await repo.initialize();
      await repo.preload(NativeSound.scannerBeep);
      await repo.play(NativeSound.kaching);

      await repo.unloadAll();

      expect(fakeApi.unloadAllCalled, isTrue);
      expect(repo.pinnedAssets, isEmpty);
      expect(repo.cachedAssets, isEmpty);
    });

    test('a sound reloads after being unloaded', () async {
      await repo.initialize();
      await repo.play(NativeSound.kaching);
      await repo.unloadAll();
      await repo.play(NativeSound.kaching);

      expect(fakeApi.loaded, hasLength(2));
    });
  });

  group('playHaptic', () {
    test('forwards the pattern when initialized', () async {
      await repo.initialize();
      await repo.playHaptic(HapticPattern.success);

      expect(fakeApi.hapticsPlayed, <HapticPattern>[HapticPattern.success]);
    });

    test('no-ops before initialize', () async {
      await repo.playHaptic(HapticPattern.success);

      expect(fakeApi.hapticsPlayed, isEmpty);
    });

    test('swallows native errors', () async {
      await repo.initialize();
      fakeApi.shouldThrow = true;

      await expectLater(repo.playHaptic(HapticPattern.error), completes);
    });
  });

  group('release', () {
    test('clears all cached state', () async {
      await repo.initialize();
      await repo.preload(NativeSound.scannerBeep);
      await repo.play(NativeSound.kaching);

      await repo.release();

      expect(fakeApi.releaseCalled, isTrue);
      expect(repo.isInitialized, isFalse);
      expect(repo.pinnedAssets, isEmpty);
      expect(repo.cachedAssets, isEmpty);
    });

    test('no-ops when never initialized', () async {
      await repo.release();

      expect(fakeApi.releaseCalled, isFalse);
    });

    test('supports re-initialization', () async {
      await repo.initialize();
      await repo.release();
      await repo.initialize();

      expect(repo.isInitialized, isTrue);
    });

    test('failure leaves the repository initialized', () async {
      await repo.initialize();
      fakeApi.shouldThrow = true;
      await repo.release();

      expect(repo.isInitialized, isTrue);
    });
  });

  group('unsupported platforms', () {
    setUp(() {
      repo = NativeHapticsAndAudioRepository.forTesting(
        fakeApi,
        platformOverride: false,
      );
    });

    test('every call is a silent no-op', () async {
      await repo.initialize();
      await repo.preload(NativeSound.scannerBeep);
      await repo.play(NativeSound.kaching);
      await repo.playHaptic(HapticPattern.success);
      await repo.unloadAll();
      await repo.release();

      expect(fakeApi.initializeCalled, isFalse);
      expect(fakeApi.loaded, isEmpty);
      expect(fakeApi.played, isEmpty);
      expect(fakeApi.hapticsPlayed, isEmpty);
      expect(repo.isInitialized, isFalse);
    });
  });

  group('singleton', () {
    test('resetForTesting produces a fresh instance', () async {
      final NativeHapticsAndAudioRepository first = NativeHapticsAndAudioRepository.instance;
      NativeHapticsAndAudioRepository.resetForTesting();

      expect(NativeHapticsAndAudioRepository.instance, isNot(same(first)));
      expect(NativeHapticsAndAudioRepository.instance.isInitialized, isFalse);
    });
  });

  group('NativeSound catalog', () {
    test('every sound resolves to a package-scoped asset key', () {
      for (final NativeSound sound in NativeSound.values) {
        expect(
          sound.assetKey,
          startsWith('packages/native_haptics_and_audio/assets/'),
          reason: '${sound.name} must be addressed as a package asset',
        );
        expect(sound.assetKey, endsWith('.m4a'));
      }
    });

    test('asset keys are unique', () {
      final Set<String> keys = NativeSound.values.map((NativeSound s) => s.assetKey).toSet();

      expect(keys, hasLength(NativeSound.values.length));
    });

    test('CustomSound compares by asset key', () {
      expect(const CustomSound('a.m4a'), const CustomSound('a.m4a'));
      expect(const CustomSound('a.m4a'), isNot(const CustomSound('b.m4a')));
    });
  });
}
