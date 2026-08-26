package com.andresmontano.native_haptics_and_audio

import android.content.Context
import android.os.Vibrator
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.mockito.Mock
import org.mockito.Mockito
import org.mockito.MockitoAnnotations
import java.util.concurrent.ConcurrentHashMap

class NativeHapticsAndAudioPluginTest {

    @Mock
    private lateinit var mockContext: Context

    @Mock
    private lateinit var mockVibrator: Vibrator

    private lateinit var plugin: NativeHapticsAndAudioPlugin

    @Before
    fun setUp() {
        MockitoAnnotations.openMocks(this)

        // Mock Vibrator service (plugin falls back to this on older APIs, or we can just mock it)
        Mockito.`when`(mockContext.getSystemService(Context.VIBRATOR_SERVICE)).thenReturn(mockVibrator)

        plugin = NativeHapticsAndAudioPlugin()

        // Inject context directly since we are bypassing onAttachedToEngine for simplicity
        val contextField = NativeHapticsAndAudioPlugin::class.java.getDeclaredField("context")
        contextField.isAccessible = true
        contextField.set(plugin, mockContext)
    }

    /** Reads a private field so tests can assert on internal load bookkeeping. */
    @Suppress("UNCHECKED_CAST")
    private fun <T> field(name: String): T {
        val f = NativeHapticsAndAudioPlugin::class.java.getDeclaredField(name)
        f.isAccessible = true
        return f.get(plugin) as T
    }

    // ──────────────────────────────────────────────
    // Haptics
    // ──────────────────────────────────────────────

    // These assert only that the pattern reaches Vibrator.vibrate on the cached
    // instance. The effect itself cannot be inspected here: VibrationEffect's
    // factories are static android.os methods, so under `isReturnDefaultValues`
    // they hand back null and the argument is always null off-device. Matching
    // it needs `nullable`, not `any` — `any(Class)` rejects null. Asserting on a
    // real effect would require Robolectric or an instrumentation test.

    @Test
    fun testPlayHapticSuccess() {
        plugin.playHaptic(HapticPattern.SUCCESS)

        // Verify vibrator was triggered.
        Mockito.verify(mockVibrator).vibrate(Mockito.nullable(android.os.VibrationEffect::class.java))
    }

    @Test
    fun testPlayHapticWarning() {
        plugin.playHaptic(HapticPattern.WARNING)
        Mockito.verify(mockVibrator).vibrate(Mockito.nullable(android.os.VibrationEffect::class.java))
    }

    @Test
    fun testPlayHapticError() {
        plugin.playHaptic(HapticPattern.ERROR)
        Mockito.verify(mockVibrator).vibrate(Mockito.nullable(android.os.VibrationEffect::class.java))
    }

    /** The cached Vibrator must be resolved once, not per call. */
    @Test
    fun testVibratorIsResolvedOnce() {
        plugin.playHaptic(HapticPattern.SUCCESS)
        plugin.playHaptic(HapticPattern.WARNING)
        plugin.playHaptic(HapticPattern.ERROR)

        Mockito.verify(mockContext, Mockito.times(1)).getSystemService(Context.VIBRATOR_SERVICE)
    }

    // ──────────────────────────────────────────────
    // Audio lifecycle guards
    // ──────────────────────────────────────────────

    /** load() before initialize() must fail fast rather than hang its Dart future. */
    @Test
    fun testLoadBeforeInitializeFails() {
        var result: Result<Unit>? = null
        plugin.load("packages/native_haptics_and_audio/assets/scanner_beep.m4a") { result = it }

        val captured = result
        if (captured == null) {
            fail("load() must invoke its callback synchronously when not initialized")
            return
        }
        assertTrue("expected failure before initialize()", captured.isFailure)
        assertEquals(
            "NOT_INITIALIZED",
            (captured.exceptionOrNull() as? FlutterError)?.code
        )
    }

    /** play() on an unknown asset must throw a typed error Pigeon can marshal. */
    @Test
    fun testPlayUnloadedSoundThrows() {
        try {
            plugin.play("packages/native_haptics_and_audio/assets/scanner_beep.m4a", 1.0, 1.0)
            fail("expected FlutterError for an unloaded sound")
        } catch (e: FlutterError) {
            assertEquals("SOUND_NOT_LOADED", e.code)
        }
    }

    /** unload() of an absent key is a no-op, not a crash. */
    @Test
    fun testUnloadUnknownKeyIsNoOp() {
        plugin.unload("nope.m4a")
        assertTrue(field<ConcurrentHashMap<String, Int>>("soundIds").isEmpty())
    }

    /** release() must drain in-flight loads so no Dart future is orphaned. */
    @Test
    fun testReleaseFailsPendingLoads() {
        val pending = field<ConcurrentHashMap<Int, Any>>("pendingLoads")
        var released: Result<Unit>? = null

        val pendingLoadClass = Class.forName(
            "com.andresmontano.native_haptics_and_audio.NativeHapticsAndAudioPlugin\$PendingLoad"
        )
        val ctor = pendingLoadClass.declaredConstructors.first()
        ctor.isAccessible = true
        val callback: (Result<Unit>) -> Unit = { released = it }
        pending[1] = ctor.newInstance("scanner_beep.m4a", null, callback)

        plugin.release()

        val captured = released
        if (captured == null) {
            fail("release() must resolve pending load callbacks")
            return
        }
        assertTrue(captured.isFailure)
        assertEquals("RELEASED", (captured.exceptionOrNull() as? FlutterError)?.code)
        assertTrue(pending.isEmpty())
    }
}
