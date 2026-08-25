// Integration tests run in a full Flutter application, so unlike the Dart unit
// tests these exercise the real native audio engines and the real Flutter asset
// bundle. That makes this file the end-to-end proof that package-scoped assets
// resolve correctly on both platforms.
//
// https://flutter.dev/to/integration-testing

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:native_haptics_and_audio/native_haptics_and_audio.dart';

/// An asset owned by the example app rather than the plugin.
const CustomSound kCustomDemo = CustomSound('assets/custom_demo.m4a');

/// Not audio at all — a PDF. Also exercises Android's cache-copy fallback,
/// since `.pdf` is stored compressed in the APK and cannot be memory-mapped.
const CustomSound kNotAudio = CustomSound('assets/bad_not_audio.pdf');

/// Valid Vorbis audio: decodes on Android, unsupported by iOS Core Audio.
const CustomSound kVorbis = CustomSound('assets/bad_vorbis.ogg');

/// 15 seconds — far past the documented ~5 second ceiling.
const CustomSound kTooLong = CustomSound('assets/bad_too_long.m4a');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late NativeHapticsAndAudioRepository repo;

  setUp(() async {
    NativeHapticsAndAudioRepository.resetForTesting();
    repo = NativeHapticsAndAudioRepository.instance;
  });

  tearDown(() async {
    await repo.release();
  });

  testWidgets('initialize and release lifecycle', (WidgetTester tester) async {
    await repo.initialize();
    expect(repo.isInitialized, isTrue);

    await repo.release();
    expect(repo.isInitialized, isFalse);
  });

  testWidgets('initialize loads no audio', (WidgetTester tester) async {
    await repo.initialize();

    expect(repo.pinnedAssets, isEmpty);
    expect(repo.cachedAssets, isEmpty);
  });

  testWidgets('preloads a bundled package asset', (WidgetTester tester) async {
    await repo.initialize();
    await repo.preload(NativeSound.scannerBeep);

    // A pinned sound only appears here if the native layer resolved and
    // decoded 'packages/native_haptics_and_audio/assets/scanner_beep.m4a'.
    expect(repo.isLoaded(NativeSound.scannerBeep), isTrue);
    expect(repo.pinnedAssets, contains(NativeSound.scannerBeep.assetKey));
  });

  testWidgets('every bundled sound decodes', (WidgetTester tester) async {
    await repo.initialize(maxCachedSounds: NativeSound.values.length);
    await repo.preloadAll(NativeSound.values);

    expect(repo.pinnedAssets, hasLength(NativeSound.values.length));
    for (final NativeSound sound in NativeSound.values) {
      expect(repo.isLoaded(sound), isTrue, reason: '${sound.name} failed to load');
    }
  });

  testWidgets('plays a bundled sound, loading it on demand', (WidgetTester tester) async {
    await repo.initialize();
    await repo.play(NativeSound.kaching);

    expect(repo.isLoaded(NativeSound.kaching), isTrue);
    expect(repo.cachedAssets, contains(NativeSound.kaching.assetKey));
  });

  testWidgets('plays an app-owned custom asset', (WidgetTester tester) async {
    await repo.initialize();
    await repo.play(kCustomDemo);

    expect(repo.isLoaded(kCustomDemo), isTrue);
  });

  testWidgets('honours volume and rate', (WidgetTester tester) async {
    await repo.initialize();
    await repo.play(NativeSound.softSuccess, volume: 0.3, rate: 1.5);

    expect(repo.isLoaded(NativeSound.softSuccess), isTrue);
  });

  testWidgets('evicts the least recently used sound past the cap', (WidgetTester tester) async {
    await repo.initialize(maxCachedSounds: 3);
    final List<NativeSound> pool = NativeSound.values.take(4).toList();

    for (final NativeSound sound in pool) {
      await repo.play(sound);
    }

    expect(repo.cachedAssets, hasLength(3));
    expect(repo.isLoaded(pool.first), isFalse);
  });

  testWidgets('never evicts a pinned sound', (WidgetTester tester) async {
    await repo.initialize(maxCachedSounds: 2);
    await repo.preload(NativeSound.scannerBeep);

    for (final NativeSound sound in NativeSound.values.skip(1).take(6)) {
      await repo.play(sound);
    }

    expect(repo.isLoaded(NativeSound.scannerBeep), isTrue);
  });

  testWidgets('a sound reloads after unloadAll', (WidgetTester tester) async {
    await repo.initialize();
    await repo.play(NativeSound.nfcSuccess);

    await repo.unloadAll();
    expect(repo.isLoaded(NativeSound.nfcSuccess), isFalse);

    await repo.play(NativeSound.nfcSuccess);
    expect(repo.isLoaded(NativeSound.nfcSuccess), isTrue);
  });

  testWidgets('rapid repeated playback of a pinned sound', (WidgetTester tester) async {
    await repo.initialize();
    await repo.preload(NativeSound.scannerBeep);

    // The hot path: many plays in quick succession, as a scanner would.
    for (int i = 0; i < 20; i++) {
      await repo.play(NativeSound.scannerBeep);
    }

    expect(repo.isLoaded(NativeSound.scannerBeep), isTrue);
  });

  testWidgets('missing assets fail without throwing', (WidgetTester tester) async {
    await repo.initialize();

    await expectLater(
      repo.play(const CustomSound('assets/does_not_exist.m4a')),
      completes,
    );
    expect(repo.isLoaded(const CustomSound('assets/does_not_exist.m4a')), isFalse);
  });

  group('malformed custom assets', () {
    testWidgets('a missing asset reports failure via preload', (WidgetTester tester) async {
      await repo.initialize();

      expect(await repo.preload(const CustomSound('assets/does_not_exist.m4a')), isFalse);
    });

    testWidgets('a non-audio file fails on both platforms', (WidgetTester tester) async {
      await repo.initialize();

      // Android reaches this through the cache-copy fallback (a .pdf is stored
      // compressed, so openFd cannot map it); iOS throws out of AVAudioFile.
      expect(await repo.preload(kNotAudio), isFalse);
      expect(repo.isLoaded(kNotAudio), isFalse);
      await expectLater(repo.play(kNotAudio), completes);
    });

    testWidgets('vorbis decodes on Android but not iOS', (WidgetTester tester) async {
      await repo.initialize();
      final bool loaded = await repo.preload(kVorbis);

      // This asymmetry is the point: SoundPool handles Vorbis, iOS Core Audio
      // has no Vorbis decoder. It is why .ogg is documented as unsupported.
      if (Platform.isAndroid) {
        expect(loaded, isTrue, reason: 'SoundPool should decode Vorbis');
      } else {
        expect(loaded, isFalse, reason: 'iOS Core Audio cannot decode Vorbis');
      }
    });

    testWidgets('an oversized clip never crashes', (WidgetTester tester) async {
      await repo.initialize();

      // Deliberately asserts only that nothing throws. Android's SoundPool may
      // report success and then play the clip back truncated, which no API
      // surfaces — the reason the duration limit is documented as hard.
      await expectLater(repo.preload(kTooLong), completes);
      await expectLater(repo.play(kTooLong), completes);
    });
  });

  testWidgets('every haptic pattern dispatches', (WidgetTester tester) async {
    await repo.initialize();

    for (final HapticPattern pattern in HapticPattern.values) {
      await expectLater(repo.playHaptic(pattern), completes);
    }
  });
}
