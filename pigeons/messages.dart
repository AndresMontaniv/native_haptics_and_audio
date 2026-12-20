import 'package:pigeon/pigeon.dart';

// NOTE: after regenerating with Pigeon, run `flutter pub get` and then `dart format .`.
// Pigeon's output is not formatted to this repo's formatter settings, and
// pub.dev scoring fails on unformatted files.
@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/src/messages.g.dart',
    kotlinOut: 'android/src/main/kotlin/com/andresmontano/native_haptics_and_audio/Messages.g.kt',
    kotlinOptions: KotlinOptions(package: 'com.andresmontano.native_haptics_and_audio'),
    swiftOut: 'ios/native_haptics_and_audio/Sources/native_haptics_and_audio/Messages.g.swift',
    dartPackageName: 'native_haptics_and_audio',
  ),
)
/// The set of native haptic feedback patterns.
enum HapticPattern {
  /// Crisp, short mechanical tick — confirms a successful action.
  success,

  /// Medium-intensity pulse — signals a non-critical warning.
  warning,

  /// Heavy double-buzz — signals an error or rejected action.
  error,
}

/// Engine configuration supplied once at [HapticsAndAudioApi.initialize] time.
class AudioConfig {
  AudioConfig({
    required this.maxStreams,
    required this.respectSilentSwitch,
  });

  /// Maximum number of sounds that may play simultaneously.
  int maxStreams;

  /// When `true`, audio is silenced by the iOS ringer switch (category
  /// `ambient`). When `false`, audio plays regardless (category `playback`).
  ///
  /// Has no effect on Android, which has no equivalent hardware switch.
  bool respectSilentSwitch;
}

/// Host API for ultra-low-latency native haptic and audio feedback.
///
/// Sounds are identified by their **Flutter asset key** — the same string on
/// both sides of the bridge. The native layer deliberately knows nothing about
/// the plugin's sound catalog, so new sounds can be added in pure Dart without
/// regenerating this interface.
///
/// All communication flows from Flutter → Native.
@HostApi()
abstract class HapticsAndAudioApi {
  /// Builds the audio engine and prepares the haptic generators.
  ///
  /// Loads no audio — call [load] for that. Must complete before any other
  /// method is invoked.
  @async
  void initialize(AudioConfig config);

  /// Decodes the Flutter asset at [assetKey] into native RAM.
  ///
  /// Completes only once the audio is fully resident and ready for
  /// zero-latency playback. Idempotent — loading an already-resident asset
  /// completes immediately without re-decoding.
  @async
  void load(String assetKey);

  /// Instantly plays the already-resident asset at [assetKey].
  ///
  /// [volume] is a linear gain in the range `0.0`–`1.0`. [rate] is a playback
  /// speed multiplier where `1.0` is the original pitch and tempo.
  ///
  /// Throws if [assetKey] is not currently loaded.
  void play(String assetKey, double volume, double rate);

  /// Evicts the asset at [assetKey] from native RAM.
  ///
  /// No-ops if the asset is not currently loaded.
  void unload(String assetKey);

  /// Evicts every loaded asset from native RAM, leaving the engine running.
  void unloadAll();

  /// Instantly triggers the specified native haptic pattern.
  void playHaptic(HapticPattern pattern);

  /// Tears down the audio engine and releases all native resources.
  ///
  /// [initialize] must be called again before further playback.
  void release();
}
