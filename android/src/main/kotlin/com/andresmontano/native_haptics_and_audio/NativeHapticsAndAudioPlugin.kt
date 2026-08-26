package com.andresmontano.native_haptics_and_audio

import android.content.Context
import android.content.res.AssetFileDescriptor
import android.media.AudioAttributes
import android.media.SoundPool
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.util.concurrent.ConcurrentHashMap

/**
 * Android implementation of the [HapticsAndAudioApi] Pigeon interface.
 *
 * Uses [SoundPool] for zero-latency PCM playback and the [Vibrator]
 * service for native haptic feedback patterns.
 *
 * Audio is resolved from the **Flutter asset bundle** rather than `res/raw`,
 * so the plugin's own catalog and host-app assets travel one identical path
 * and this class needs no knowledge of any sound's name.
 */
class NativeHapticsAndAudioPlugin :
    FlutterPlugin,
    HapticsAndAudioApi {

    private lateinit var context: Context
    private lateinit var flutterAssets: FlutterPlugin.FlutterAssets

    private var soundPool: SoundPool? = null

    /** Flutter asset key → SoundPool sample id, for every resident sound. */
    private val soundIds = ConcurrentHashMap<String, Int>()

    /** SoundPool sample id → the decode still in flight for it. */
    private val pendingLoads = ConcurrentHashMap<Int, PendingLoad>()

    /**
     * Serialises `SoundPool.load()` against the completion listener.
     *
     * `load()` returns a sample id that only then identifies the pending entry,
     * so a fast decode could otherwise fire the listener before the entry
     * exists and strand the caller's Dart future forever.
     */
    private val loadLock = Any()

    private var vibrator: Vibrator? = null

    /**
     * A [SoundPool.load] call awaiting its `onLoadComplete` callback.
     *
     * The [descriptor] is held open until the decode finishes and closed by
     * whichever path resolves the load.
     */
    private data class PendingLoad(
        val assetKey: String,
        val descriptor: AssetFileDescriptor?,
        val callback: (Result<Unit>) -> Unit,
    )

    // ──────────────────────────────────────────────
    // FlutterPlugin lifecycle
    // ──────────────────────────────────────────────

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        flutterAssets = binding.flutterAssets
        HapticsAndAudioApi.setUp(binding.binaryMessenger, this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        HapticsAndAudioApi.setUp(binding.binaryMessenger, null)
        releaseSoundPool()
    }

    // ──────────────────────────────────────────────
    // HapticsAndAudioApi – Pigeon interface
    // ──────────────────────────────────────────────

    /**
     * Builds the [SoundPool] and installs the shared load-completion listener.
     *
     * Loads no audio — see [load]. Any pool from a previous initialize is
     * released first so repeat calls cannot leak one.
     */
    override fun initialize(config: AudioConfig, callback: (Result<Unit>) -> Unit) {
        try {
            releaseSoundPool()

            val audioAttributes = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()

            val pool = SoundPool.Builder()
                .setMaxStreams(config.maxStreams.toInt().coerceAtLeast(1))
                .setAudioAttributes(audioAttributes)
                .build()

            // One listener for the pool's lifetime; each decode is matched back
            // to its caller by sampleId, so concurrent loads cannot interfere.
            pool.setOnLoadCompleteListener { _, sampleId, status ->
                // Waits for load() to finish registering this sample id.
                val pending = synchronized(loadLock) { pendingLoads.remove(sampleId) }
                    ?: return@setOnLoadCompleteListener
                pending.descriptor?.runCatching { close() }

                if (status == 0) {
                    soundIds[pending.assetKey] = sampleId
                    pending.callback(Result.success(Unit))
                } else {
                    pool.unload(sampleId)
                    pending.callback(
                        Result.failure(
                            FlutterError(
                                "AUDIO_LOAD_FAILED",
                                "SoundPool failed to decode '${pending.assetKey}' (status $status).",
                                null
                            )
                        )
                    )
                }
            }

            soundPool = pool
            callback(Result.success(Unit))
        } catch (e: Exception) {
            callback(Result.failure(e))
        }
    }

    /**
     * Decodes the Flutter asset at [assetKey] into the [SoundPool].
     *
     * Disk I/O runs on [Dispatchers.IO]; [callback] fires only once the sample
     * is fully resident. Already-loaded assets complete immediately.
     */
    override fun load(assetKey: String, callback: (Result<Unit>) -> Unit) {
        val pool = soundPool
        if (pool == null) {
            callback(
                Result.failure(
                    FlutterError("NOT_INITIALIZED", "Call initialize() before load().", null)
                )
            )
            return
        }

        if (soundIds.containsKey(assetKey)) {
            callback(Result.success(Unit))
            return
        }

        CoroutineScope(Dispatchers.IO).launch {
            try {
                val assetPath = flutterAssets.getAssetFilePathByName(assetKey)
                val mainCallback: (Result<Unit>) -> Unit = { result ->
                    CoroutineScope(Dispatchers.Main).launch { callback(result) }
                }

                // Preferred path: play straight out of the APK with no copy.
                // Works because .m4a/.wav/.mp3/.ogg are stored uncompressed.
                val descriptor: AssetFileDescriptor? =
                    runCatching { context.assets.openFd(assetPath) }.getOrNull()

                // Fallback path is prepared outside the lock — it touches disk.
                val fallbackPath = if (descriptor == null) {
                    copyAssetToCache(assetPath, assetKey).absolutePath
                } else {
                    null
                }

                val sampleId = synchronized(loadLock) {
                    val id = if (descriptor != null) {
                        pool.load(descriptor, 1)
                    } else {
                        // The asset was stored compressed and cannot be
                        // memory-mapped, so it was spilled to the cache above.
                        pool.load(fallbackPath, 1)
                    }
                    if (id != 0) {
                        pendingLoads[id] = PendingLoad(assetKey, descriptor, mainCallback)
                    }
                    id
                }

                if (sampleId == 0) {
                    descriptor?.runCatching { close() }
                    mainCallback(
                        Result.failure(
                            FlutterError(
                                "AUDIO_LOAD_FAILED",
                                "SoundPool rejected '$assetKey'.",
                                null
                            )
                        )
                    )
                }
            } catch (e: Exception) {
                withContext(Dispatchers.Main) {
                    callback(
                        Result.failure(
                            FlutterError(
                                "ASSET_NOT_FOUND",
                                "Could not read Flutter asset '$assetKey': ${e.message}",
                                null
                            )
                        )
                    )
                }
            }
        }
    }

    /** Instantly plays a resident sound. */
    override fun play(assetKey: String, volume: Double, rate: Double) {
        val id = soundIds[assetKey]
            ?: throw FlutterError("SOUND_NOT_LOADED", "Sound '$assetKey' is not loaded.", null)

        val gain = volume.toFloat().coerceIn(0.0f, 1.0f)
        // SoundPool only supports a half-to-double speed range.
        val speed = rate.toFloat().coerceIn(0.5f, 2.0f)

        soundPool?.play(id, gain, gain, 1, 0, speed)
    }

    /** Evicts a single sound from the pool. */
    override fun unload(assetKey: String) {
        val id = soundIds.remove(assetKey) ?: return
        soundPool?.unload(id)
    }

    /** Evicts every resident sound, leaving the pool alive. */
    override fun unloadAll() {
        val pool = soundPool
        for (id in soundIds.values) {
            pool?.unload(id)
        }
        soundIds.clear()
    }

    /**
     * Triggers a native haptic vibration pattern.
     *
     * - [HapticPattern.SUCCESS] → short tick  (65 ms)
     * - [HapticPattern.WARNING] → medium buzz (100 ms)
     * - [HapticPattern.ERROR]   → heavy double-buzz (0, 80, 100, 80 ms pattern)
     */
    override fun playHaptic(pattern: HapticPattern) {
        val vibrator = getVibrator()

        when (pattern) {
            HapticPattern.SUCCESS -> {
                vibrator.vibrate(
                    VibrationEffect.createOneShot(65, VibrationEffect.DEFAULT_AMPLITUDE)
                )
            }
            HapticPattern.WARNING -> {
                vibrator.vibrate(
                    VibrationEffect.createOneShot(100, VibrationEffect.DEFAULT_AMPLITUDE)
                )
            }
            HapticPattern.ERROR -> {
                vibrator.vibrate(
                    VibrationEffect.createWaveform(
                        longArrayOf(0, 80, 100, 80),
                        intArrayOf(0, 255, 0, 255),
                        -1
                    )
                )
            }
        }
    }

    /** Releases the [SoundPool] and clears all cached state. */
    override fun release() {
        releaseSoundPool()
    }

    // ──────────────────────────────────────────────
    // Private helpers
    // ──────────────────────────────────────────────

    private fun releaseSoundPool() {
        // Fail any decode still in flight so its Dart future cannot hang.
        for (pending in pendingLoads.values) {
            pending.descriptor?.runCatching { close() }
            pending.callback(
                Result.failure(
                    FlutterError("RELEASED", "Audio engine released while loading.", null)
                )
            )
        }
        pendingLoads.clear()

        soundPool?.release()
        soundPool = null
        soundIds.clear()
    }

    /**
     * Copies a compressed Flutter asset out of the APK so [SoundPool] can read
     * it from a real file. Reused across calls once written.
     */
    private fun copyAssetToCache(assetPath: String, assetKey: String): File {
        val cacheFile = File(context.cacheDir, "nha_${assetKey.hashCode()}")
        if (cacheFile.exists() && cacheFile.length() > 0) return cacheFile

        context.assets.open(assetPath).use { input ->
            cacheFile.outputStream().use { output -> input.copyTo(output) }
        }
        return cacheFile
    }

    @Suppress("DEPRECATION")
    private fun getVibrator(): Vibrator {
        vibrator?.let { return it }

        val resolved = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val vibratorManager =
                context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager
            vibratorManager.defaultVibrator
        } else {
            context.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
        }
        vibrator = resolved
        return resolved
    }
}
