// Track consecutive pressure samples for the shared phone and TV player.
package io.github.alreadyonapp.alreadyon

import org.json.JSONObject
import kotlin.math.abs
import kotlin.math.roundToInt

internal val qualityHeights = listOf(240, 360, 480, 720, 1080, 2160)

// A wide film fills the 16:9 quality box horizontally before filling its height.
internal fun qualityRungHeight(width: Int, height: Int): Int {
    val fittedHeight = maxOf(height, (width * 9.0 / 16).roundToInt())
    return qualityHeights.firstOrNull { abs(it - fittedHeight) <= 2 } ?: fittedHeight
}

// Invalid persisted preferences fall back to the platform's cold-start setting.
internal fun normalizeQualityPreference(height: Int, default: Int, minimum: Int, maximum: Int): Int {
    val selected = height.takeIf { it in qualityHeights } ?: default
    if (selected == 0) return 0
    return selected.coerceIn(minimum, maximum)
}

// A low-resolution source alone says nothing about the ceiling the device can sustain.
internal fun successfulQualityRung(output: Int, source: Int, requested: Int, serverLimited: Boolean,
    hdr: Boolean, minimum: Int, maximum: Int, previous: Int, ladderMain: Int = 0): Int? {
    if (output <= 0 || requested <= 0) return null
    val rung = qualityHeights.lastOrNull { it <= output && it in minimum..maximum } ?: return null
    val sourceRung = qualityHeights.lastOrNull { it <= source && it <= maximum } ?: 0
    val mainRung = qualityHeights.lastOrNull { it <= ladderMain && it <= maximum } ?: 0
    // A manual HLS ladder can temporarily decode its low rendition before reaching the main stream.
    if (rung < mainRung) return null
    val sourceLimited = if (source > 0) sourceRung <= rung else !serverLimited
    if (rung < requested && sourceLimited && rung <= previous) return null
    if (output > requested && !hdr) return null
    return rung
}

internal data class NativeAutoDecision(val reason: String, val bufferMs: Long, val bufferDropMs: Long,
    val droppedFrames: Int) {
    fun toJson(): JSONObject = JSONObject().put("reason", reason).put("bufferMs", bufferMs)
        .put("bufferDropMs", bufferDropMs).put("droppedFrames", droppedFrames)
}

/** Called every five seconds for an active Auto transcode. */
internal class NativeAutoQuality {
    private var previousBuffer: Long? = null
    private var stalls = 0
    private var frameLoss = 0
    private var healthy = 0
    private var recovering = false
    var decision: NativeAutoDecision? = null
        private set

    fun reset(newWatch: Boolean = false) {
        if (newWatch) recovering = false
        decision = null
        previousBuffer = null
        stalls = 0
        frameLoss = 0
        healthy = 0
    }

    fun upgradeFailed() {
        healthy = 0
        recovering = true
    }

    fun observe(bufferedMs: Long, buffering: Boolean, height: Int, maximum: Int,
        minimum: Int = 360, droppedFrames: Int = 0, frameRate: Float = 24f): Int? {
        val prior = previousBuffer ?: bufferedMs
        previousBuffer = bufferedMs
        val framePressure = droppedFrames >= maxOf(6, kotlin.math.ceil(frameRate * 0.25).toInt())
        stalls = if (buffering) stalls + 1 else 0
        frameLoss = if (!buffering && framePressure) frameLoss + 1 else 0
        val reason = when {
            stalls >= 2 -> "buffering"
            frameLoss >= 3 -> "dropped_frames"
            else -> null
        }
        // Load control starts refilling below 3 seconds. A periodic sample can
        // land before a 2-second HLS segment arrives even during smooth playback.
        val hasSegmentBuffered = bufferedMs >= 2000
        healthy = if (!buffering && !framePressure && hasSegmentBuffered) healthy + 1 else 0
        if (reason != null) {
            stalls = 0
            frameLoss = 0
            val next = qualityHeights.lastOrNull { it < height && it >= minimum }
            if (next != null) {
                recovering = true
                decision = NativeAutoDecision(reason, bufferedMs, prior - bufferedMs, droppedFrames)
            }
            return next
        }
        if (healthy >= (if (recovering) 12 else 6)) {
            val next = qualityHeights.firstOrNull { it > height && it <= maximum }
            if (next != null) {
                healthy = 0
                recovering = false
                decision = NativeAutoDecision("healthy", bufferedMs, prior - bufferedMs, droppedFrames)
            }
            return next
        }
        return null
    }
}
