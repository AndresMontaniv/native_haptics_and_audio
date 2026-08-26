/// A playable audio asset, identified by its Flutter asset key.
///
/// Two implementations ship with this plugin:
///
/// * [NativeSound] — the built-in catalog bundled with the package.
/// * [CustomSound] — any audio asset declared by the host app or package.
///
/// Every playback method accepts a [Sound], so built-in and custom audio are
/// interchangeable at every call site.
abstract interface class Sound {
  /// The Flutter asset key resolved by the native layer.
  ///
  /// For assets owned by a package this is prefixed with
  /// `packages/<package_name>/`.
  String get assetKey;
}

/// The audio catalog bundled with this plugin.
///
/// All clips are mono 44.1 kHz AAC, trimmed to remove leading silence so that
/// playback is perceived as instantaneous.
///
/// Sounds are **not** loaded automatically. Use
/// [NativeHapticsAndAudioRepository.preload] to pin the ones you play often,
/// or simply call [NativeHapticsAndAudioRepository.play] and let the cache
/// load them on demand.
enum NativeSound implements Sound {
  /// Checkout scanner confirmation beep. The shortest clip in the catalog.
  scannerBeep('scanner_beep'),

  /// Single warning tone for attention-needed events.
  warningBeep('warning_beep'),

  /// Urgent double-beep for errors or duplicate scans.
  doubleWarningBeep('double_warning_beep'),

  /// Cash register "ka-ching" for completed transactions.
  kaching('kaching'),

  /// Generic application error tone.
  appError('app_error'),

  /// Contactless payment approval chime.
  paymentSuccess('payment_success'),

  /// Bluetooth peripheral connection established.
  deviceConnected('device_connected'),

  /// Harsh buzzer for rejected or invalid input.
  buzzerError('buzzer_error'),

  /// Soft descending tone for recoverable errors.
  errorChime('error_chime'),

  /// Digital wallet confirmation tone.
  walletConfirm('wallet_confirm'),

  /// NFC tag read successfully.
  nfcSuccess('nfc_success'),

  /// Gentle, unobtrusive success tone.
  softSuccess('soft_success'),

  /// Full transaction completion fanfare.
  transactionSuccess('transaction_success');

  const NativeSound(this._fileName);

  final String _fileName;

  @override
  String get assetKey => 'packages/native_haptics_and_audio/assets/$_fileName.m4a';
}

/// An audio asset supplied by the host application or another package.
///
/// The asset must be declared under `flutter: assets:` in the owning
/// `pubspec.yaml` and should meet the same constraints as the built-in
/// catalog for best results:
///
/// * **Format** — `.m4a` (AAC), `.wav` or `.mp3`. These extensions are stored
///   uncompressed inside the Android APK, which is what allows the native layer
///   to memory-map them. Prefer `.m4a`: it is decoded to PCM once at load time,
///   so it costs nothing at playback but is roughly five times smaller than
///   `.wav`.
///
///   **Avoid `.ogg`.** Android's `SoundPool` decodes Vorbis but iOS Core Audio
///   does not, so an `.ogg` asset passes Android testing and then fails
///   silently on iOS.
/// * **Channels / rate** — mono 44.1 kHz. Anything else is converted at load
///   time, which costs a few extra milliseconds. Stereo sources are downmixed
///   to mono on iOS.
/// * **Duration** — keep under ~5 seconds. This is a hard constraint, not a
///   suggestion: Android's `SoundPool` enforces an internal sample-size limit
///   and may load an oversized clip *successfully* but play it back truncated,
///   with no error reported on any channel.
///
///   Audio is held in RAM as raw PCM — roughly 88 KB per second on Android
///   (16-bit) and 176 KB per second on iOS (float32).
/// * **Trimming** — remove leading silence, which is perceived as input lag.
///
/// Use [NativeHapticsAndAudioRepository.preload] to verify an asset actually
/// loads; it returns `false` for anything malformed, missing, or unsupported.
///
/// ```dart
/// const boom = CustomSound('assets/sfx/boom.m4a');
/// await repo.play(boom);
/// ```
///
/// Assets owned by a package (rather than the app) must include the package
/// prefix:
///
/// ```dart
/// const chime = CustomSound('packages/my_package/assets/chime.m4a');
/// ```
class CustomSound implements Sound {
  /// Creates a reference to the Flutter asset at [assetKey].
  const CustomSound(this.assetKey);

  @override
  final String assetKey;

  @override
  bool operator ==(Object other) => other is CustomSound && other.assetKey == assetKey;

  @override
  int get hashCode => assetKey.hashCode;

  @override
  String toString() => 'CustomSound($assetKey)';
}
