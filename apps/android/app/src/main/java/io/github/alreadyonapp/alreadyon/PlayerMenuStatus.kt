package io.github.alreadyonapp.alreadyon

// Format active playback state for concise player overflow-menu labels.

import java.util.Locale
import kotlin.math.abs

internal fun currentQualityLabel(width: Int, height: Int): String? {
    if (width <= 0 || height <= 0) return null
    val fittedHeight = qualityRungHeight(width, height)
    val rung = qualityHeights.minBy { abs(it - fittedHeight) }
    return if (rung == 2160) "4k" else qualityLabel(rung)
}

// Keep the requested ceiling for the next tune and show the current output in the menu.
internal fun displayedQuality(state: PhoneState): Int {
    if (state.quality == 0) return 0
    val media = state.playback ?: return state.quality
    return media.outputRungHeight.takeIf { it > 0 } ?: minOf(state.quality, media.sourceRungHeight)
}

internal fun manualQualityChoices(state: PhoneState, minimum: Int, maximum: Int): List<Int> {
    val ceiling = minOf(maximum, state.playback?.sourceRungHeight ?: 0)
    return qualityHeights.asReversed().filter { it in minimum..ceiling }
}

internal fun qualityDowngradeMessage(requested: Int, media: PhonePlayback): String? {
    if (!media.serverLimited || requested <= 0 || media.outputRungHeight <= 0 ||
        media.outputRungHeight >= minOf(requested, media.sourceRungHeight)) return null
    return "The server cannot handle the selected ${qualityLabel(requested)} quality. Downgrading to ${qualityLabel(media.outputRungHeight)}…"
}

internal fun qualityLabel(height: Int): String = when (height) {
    0 -> "Auto"
    2160 -> "4K"
    else -> "${height}p"
}

/** Only detected language codes belong in status rows; names and und are unknown. */
internal fun playerLanguage(code: String?): String {
    val language = code.orEmpty().trim().lowercase(Locale.ROOT).replace('_', '-').substringBefore('-')
    return language.takeIf { it.matches(Regex("[a-z]{2,3}")) && it !in listOf("und", "zxx", "mul") } ?: "unknown"
}

internal fun playerMenuLabel(label: String, state: PhoneState, currentQuality: String? = null): String {
    val playback = state.playback
    val status = when (label) {
        "Quality" -> displayedQuality(state).let { if (it == 0) listOfNotNull("Auto", currentQuality).joinToString(" ") else qualityLabel(it) }
        "Audio Tracks" -> playerLanguage(playback?.audioTracks?.find { it.index == playback.selectedAudioIndex }?.language)
        "Subtitles" -> if (state.subtitleIndex != null && state.subtitleFileId == playback?.mediaFileId &&
            playback?.subtitleTracks?.any { it.index == state.subtitleIndex } == true) "on" else "off"
        else -> return label
    }
    return if (label == "Audio Tracks" && status == "unknown") label else "$label ($status)"
}
