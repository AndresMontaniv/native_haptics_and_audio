import Flutter
import UIKit
import AVFoundation

/// iOS implementation of the `HapticsAndAudioApi` Pigeon protocol.
///
/// Audio runs on an `AVAudioEngine` graph: every sound is decoded once into an
/// `AVAudioPCMBuffer` held in RAM, then played through a round-robin pool of
/// `AVAudioPlayerNode`s. This is the direct analogue of Android's `SoundPool` —
/// polyphonic, RAM-resident, and low latency — and unlike the `AudioServices`
/// system-sound API it supports per-play volume and rate, and lets the caller
/// decide whether the hardware ringer switch should silence playback.
///
/// Sounds are resolved from the **Flutter asset bundle**, so the plugin's own
/// catalog and host-app assets travel one identical path and this class needs
/// no knowledge of any sound's name.
public class NativeHapticsAndAudioPlugin: NSObject, FlutterPlugin, HapticsAndAudioApi {

    // MARK: - Properties

    /// Every player node is connected with this one format, so buffers decoded
    /// from files of differing sample rates and channel counts remain
    /// interchangeable across the pool.
    ///
    /// Mono is deliberate: this plugin targets UI and notification audio, which
    /// is effectively never stereo, and mono halves the RAM each resident sound
    /// costs. Stereo sources are downmixed at load; `mainMixerNode` upmixes back
    /// to the hardware output.
    private static let canonicalFormat = AVAudioFormat(
        standardFormatWithSampleRate: 44_100,
        channels: 1
    )!

    private let engine = AVAudioEngine()

    /// Round-robin playback voices. Each is `player → varispeed → mainMixer`,
    /// where the varispeed unit implements the `rate` parameter.
    private var voices: [Voice] = []
    private var nextVoice = 0

    /// Flutter asset key → decoded PCM held in RAM.
    private var buffers: [String: AVAudioPCMBuffer] = [:]

    private var registrar: FlutterPluginRegistrar?
    private var respectSilentSwitch = true
    private var isEngineConfigured = false

    private let loadQueue = DispatchQueue(
        label: "com.andresmontano.native_haptics_and_audio.load",
        qos: .userInitiated
    )

    /// Haptic generators are cached so `prepare()` can actually warm the
    /// Taptic Engine ahead of the triggering event.
    private let impactGenerator = UIImpactFeedbackGenerator(style: .rigid)
    private let notificationGenerator = UINotificationFeedbackGenerator()

    private struct Voice {
        let player: AVAudioPlayerNode
        let varispeed: AVAudioUnitVarispeed
    }

    // MARK: - FlutterPlugin registration

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = NativeHapticsAndAudioPlugin()
        instance.registrar = registrar
        HapticsAndAudioApiSetup.setUp(
            binaryMessenger: registrar.messenger(),
            api: instance
        )
        registrar.publish(instance)
    }

    // MARK: - HapticsAndAudioApi

    /// Builds the audio graph and prepares the haptic generators.
    ///
    /// Loads no audio — see `load(assetKey:completion:)`.
    func initialize(config: AudioConfig, completion: @escaping (Result<Void, Error>) -> Void) {
        do {
            teardownEngine()

            respectSilentSwitch = config.respectSilentSwitch
            try configureAudioSession()

            let voiceCount = max(1, Int(config.maxStreams))
            for _ in 0..<voiceCount {
                let player = AVAudioPlayerNode()
                let varispeed = AVAudioUnitVarispeed()

                engine.attach(player)
                engine.attach(varispeed)
                engine.connect(player, to: varispeed, format: Self.canonicalFormat)
                engine.connect(varispeed, to: engine.mainMixerNode, format: Self.canonicalFormat)

                voices.append(Voice(player: player, varispeed: varispeed))
            }

            engine.prepare()
            try engine.start()
            isEngineConfigured = true

            impactGenerator.prepare()
            notificationGenerator.prepare()

            registerObservers()
            completion(.success(()))
        } catch {
            completion(.failure(
                PigeonError(
                    code: "ENGINE_START_FAILED",
                    message: "Could not start the audio engine: \(error.localizedDescription)",
                    details: nil
                )
            ))
        }
    }

    /// Decodes the Flutter asset at `assetKey` into RAM.
    ///
    /// File I/O and decoding run off the main thread; `completion` is always
    /// invoked on the main thread. Already-resident assets complete immediately.
    func load(assetKey: String, completion: @escaping (Result<Void, Error>) -> Void) {
        guard isEngineConfigured else {
            completion(.failure(
                PigeonError(code: "NOT_INITIALIZED", message: "Call initialize() before load().", details: nil)
            ))
            return
        }

        if buffers[assetKey] != nil {
            completion(.success(()))
            return
        }

        guard let registrar else {
            completion(.failure(
                PigeonError(code: "NO_REGISTRAR", message: "Plugin registrar unavailable.", details: nil)
            ))
            return
        }

        let lookupKey = registrar.lookupKey(forAsset: assetKey)
        guard let path = Bundle.main.path(forResource: lookupKey, ofType: nil) else {
            completion(.failure(
                PigeonError(
                    code: "ASSET_NOT_FOUND",
                    message: "Could not locate Flutter asset '\(assetKey)'. Is it declared under `flutter: assets:`?",
                    details: nil
                )
            ))
            return
        }

        loadQueue.async { [weak self] in
            guard let self else { return }
            do {
                let buffer = try Self.decode(url: URL(fileURLWithPath: path))
                DispatchQueue.main.async {
                    // release() may have landed while this was decoding; storing
                    // the buffer now would resurrect a sound the engine no
                    // longer has voices for.
                    guard self.isEngineConfigured else {
                        completion(.failure(
                            PigeonError(
                                code: "RELEASED",
                                message: "Audio engine released while loading '\(assetKey)'.",
                                details: nil
                            )
                        ))
                        return
                    }
                    self.buffers[assetKey] = buffer
                    completion(.success(()))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(
                        PigeonError(
                            code: "AUDIO_LOAD_FAILED",
                            message: "Could not decode '\(assetKey)': \(error.localizedDescription)",
                            details: nil
                        )
                    ))
                }
            }
        }
    }

    /// Instantly plays a resident sound on the next available voice.
    func play(assetKey: String, volume: Double, rate: Double) throws {
        guard let buffer = buffers[assetKey] else {
            throw PigeonError(
                code: "SOUND_NOT_LOADED",
                message: "Sound '\(assetKey)' is not loaded.",
                details: nil
            )
        }
        guard !voices.isEmpty else {
            throw PigeonError(code: "NOT_INITIALIZED", message: "Call initialize() first.", details: nil)
        }

        // The engine can be stopped by an interruption or a route change; a
        // restart here keeps playback working without a re-initialize.
        if !engine.isRunning {
            try? engine.start()
        }

        let voice = voices[nextVoice]
        nextVoice = (nextVoice + 1) % voices.count

        // Reusing a still-playing voice cuts it off — the same stream-stealing
        // behaviour SoundPool exhibits once maxStreams is exceeded.
        voice.player.stop()
        voice.player.volume = Float(max(0.0, min(1.0, volume)))
        voice.varispeed.rate = Float(max(0.25, min(4.0, rate)))

        voice.player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        voice.player.play()
    }

    /// Evicts a single sound from RAM.
    func unload(assetKey: String) throws {
        buffers.removeValue(forKey: assetKey)
    }

    /// Evicts every resident sound, leaving the engine running.
    func unloadAll() throws {
        buffers.removeAll()
    }

    /// Triggers a native haptic pattern.
    ///
    /// Uses a cached `UIImpactFeedbackGenerator(.rigid)` for a crisp `success`
    /// tick, and `UINotificationFeedbackGenerator` for heavier `warning` /
    /// `error` pulses.
    func playHaptic(pattern: HapticPattern) throws {
        switch pattern {
        case .success:
            impactGenerator.impactOccurred()
            impactGenerator.prepare()

        case .warning:
            notificationGenerator.notificationOccurred(.warning)
            notificationGenerator.prepare()

        case .error:
            notificationGenerator.notificationOccurred(.error)
            notificationGenerator.prepare()
        }
    }

    /// Tears down the audio graph and releases all resources.
    func release() throws {
        teardownEngine()
    }

    // MARK: - Private helpers

    /// Reads an audio file fully into RAM, converting to ``canonicalFormat``
    /// so any buffer can play on any voice.
    private static func decode(url: URL) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        let sourceFormat = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)

        guard frameCount > 0,
              let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount)
        else {
            throw PigeonError(code: "AUDIO_LOAD_FAILED", message: "Empty or unreadable audio file.", details: nil)
        }
        try file.read(into: sourceBuffer)

        if sourceFormat == canonicalFormat {
            return sourceBuffer
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: canonicalFormat) else {
            throw PigeonError(
                code: "AUDIO_LOAD_FAILED",
                message: "Unsupported audio format: \(sourceFormat).",
                details: nil
            )
        }

        // Converting up or down in sample rate changes the frame count.
        let ratio = canonicalFormat.sampleRate / sourceFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(frameCount) * ratio) + 1_024
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: canonicalFormat, frameCapacity: outputCapacity) else {
            throw PigeonError(code: "AUDIO_LOAD_FAILED", message: "Could not allocate output buffer.", details: nil)
        }

        var consumed = false
        var conversionError: NSError?
        converter.convert(to: outputBuffer, error: &conversionError) { _, statusPointer in
            if consumed {
                statusPointer.pointee = .endOfStream
                return nil
            }
            consumed = true
            statusPointer.pointee = .haveData
            return sourceBuffer
        }

        if let conversionError {
            throw PigeonError(
                code: "AUDIO_LOAD_FAILED",
                message: "Format conversion failed: \(conversionError.localizedDescription)",
                details: nil
            )
        }

        return outputBuffer
    }

    /// Selects the session category that matches the caller's silent-switch
    /// preference.
    ///
    /// `.ambient` is silenced by the hardware ringer switch, which is the
    /// polite default for notification-style sounds. `.playback` ignores it.
    /// Both mix with other apps' audio rather than interrupting it.
    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            respectSilentSwitch ? .ambient : .playback,
            mode: .default,
            options: [.mixWithOthers]
        )
        try session.setActive(true)
    }

    private func registerObservers() {
        let center = NotificationCenter.default
        center.removeObserver(self)
        center.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleConfigurationChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: engine
        )
    }

    /// Restarts the engine after a phone call, Siri, or similar interruption.
    @objc private func handleInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType)
        else { return }

        switch type {
        case .began:
            break // The system has already stopped the engine.
        case .ended:
            guard isEngineConfigured else { return }
            try? configureAudioSession()
            try? engine.start()
        @unknown default:
            break
        }
    }

    /// Restarts the engine after an output route change (headphones, AirPlay),
    /// which invalidates the running graph.
    @objc private func handleConfigurationChange(_ notification: Notification) {
        guard isEngineConfigured, !engine.isRunning else { return }
        try? engine.start()
    }

    private func teardownEngine() {
        NotificationCenter.default.removeObserver(self)

        for voice in voices {
            voice.player.stop()
            engine.detach(voice.player)
            engine.detach(voice.varispeed)
        }
        voices.removeAll()
        nextVoice = 0

        if engine.isRunning {
            engine.stop()
        }
        buffers.removeAll()
        isEngineConfigured = false

        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: [.notifyOthersOnDeactivation]
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}
