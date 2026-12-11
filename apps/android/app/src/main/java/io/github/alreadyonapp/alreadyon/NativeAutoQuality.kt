// Track consecutive pressure samples for the shared phone and TV player.
package io.github.alreadyonapp.alreadyon

import org.json.JSONObject
import kotlin.math.abs
import kotlin.math.roundToInt

internal val qualityHeights = listOf(240, 360, 480, 720, 1080, 2160)
private val autoQualityHeights = qualityHeights.dropLast(1)

// A wide film fills the 16:9 quality box horizontally before filling its height.
internal fun qualityRungHeight(width: Int, height: Int): Int {
    val fittedHeight = maxOf(height, (width * 9.0 / 16).roundToInt())
    return qualityHeights.firstOrNull { abs(it - fittedHeight) <= 2 } ?: fittedHeight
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
            val next = autoQualityHeights.lastOrNull { it < height && it >= minimum }
            if (next != null) {
                recovering = true
                decision = NativeAutoDecision(reason, bufferedMs, prior - bufferedMs, droppedFrames)
            }
            return next
        }
        if (healthy >= (if (recovering) 12 else 6)) {
            val next = autoQualityHeights.firstOrNull { it > height && it <= maximum }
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
