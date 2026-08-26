/// Ultra-low-latency native haptic and audio feedback for Flutter.
///
/// Ships a catalog of [NativeSound] clips and plays any [CustomSound] the host
/// app declares, through one identical native path.
///
/// ```dart
/// final repo = NativeHapticsAndAudioRepository.instance;
/// await repo.initialize();
///
/// // Pin the sounds you play often; they are never evicted.
/// await repo.preload(NativeSound.scannerBeep);
/// await repo.play(NativeSound.scannerBeep);
///
/// // Everything else loads on demand into a bounded LRU cache.
/// await repo.play(NativeSound.transactionSuccess);
/// await repo.play(const CustomSound('assets/sfx/boom.m4a'));
///
/// await repo.playHaptic(HapticPattern.success);
/// await repo.release();
/// ```
library;

import 'src/messages.g.dart' show HapticPattern;
import 'src/native_haptics_and_audio_repository.dart';
import 'src/sound.dart';

export 'src/messages.g.dart' show HapticPattern;
export 'src/native_haptics_and_audio_repository.dart';
export 'src/sound.dart';

/// The built-in sound catalog.
@Deprecated(
  'PosSound was renamed to NativeSound in 2.0.0 — the "Pos" prefix was specific '
  'to this plugin\'s original point-of-sale use case. This alias will be removed in 3.0.0.',
)
typedef PosSound = NativeSound;

/// The native haptic feedback patterns.
@Deprecated(
  'PosHaptic was renamed to HapticPattern in 2.0.0 — the "Pos" prefix was specific '
  'to this plugin\'s original point-of-sale use case. This alias will be removed in 3.0.0.',
)
typedef PosHaptic = HapticPattern;

/// Playback methods retained from 1.x to ease migration.
extension DeprecatedPlayback on NativeHapticsAndAudioRepository {
  /// Plays [sound], discarding the returned future.
  @Deprecated(
    'Renamed to play() in 2.0.0, which also accepts volume and rate and returns '
    'a Future you can await. This alias will be removed in 3.0.0.',
  )
  void playSound(Sound sound) {
    play(sound);
  }
}
