package io.github.alreadyonapp.alreadyon

import org.junit.Assert.*
import org.junit.Test

// Cover active track labels, missing metadata, and guide timeline rollover.
class PlayerMenuStatusTest {
    @Test fun autoQualityMenuShowsTheActiveDecodedResolution() {
        val state = PhoneState(quality = 0)
        fun label(width: Int, height: Int) =
            playerMenuLabel("Quality", state, currentQualityLabel(width, height))

        assertEquals("Quality (Auto)", label(0, 0))
        assertEquals("Quality (Auto)", label(1280, 0))
        assertEquals("Quality (Auto 240p)", label(320, 240))
        assertEquals("Quality (Auto 360p)", label(640, 360))
        assertEquals("Quality (Auto 480p)", label(640, 480))
        assertEquals("Quality (Auto 720p)", label(1280, 532))
        assertEquals("Quality (Auto 1080p)", label(1920, 800))
        assertEquals("Quality (Auto 4k)", label(3840, 1600))
        assertEquals("Quality (Auto)", label(0, 0))
    }

    @Test fun manualQualityFollowsTheOutputAcrossChannels() {
        val uhd = PhonePlayback("", "", 0, 1, capturedAt = 0, sourceRungHeight = 2160, outputRungHeight = 2160)
        val state = PhoneState(playback = uhd, quality = 2160)
        assertEquals("Quality (4K)", playerMenuLabel("Quality", state))
        assertEquals(listOf(2160, 1080, 720, 480, 360), manualQualityChoices(state, 360, 2160))

        val hd = state.copy(playback = uhd.copy(sourceRungHeight = 1080, outputRungHeight = 1080))
        assertEquals("Quality (1080p)", playerMenuLabel("Quality", hd))
        assertEquals(listOf(1080, 720, 480, 360), manualQualityChoices(hd, 360, 2160))
        assertEquals(2160, hd.quality)
        assertEquals("Quality (4K)", playerMenuLabel("Quality", hd.copy(playback = uhd)))

        val limited = state.copy(playback = uhd.copy(sourceRungHeight = 720, outputRungHeight = 480))
        assertEquals("Quality (480p)", playerMenuLabel("Quality", limited, "720p"))
        assertEquals(listOf(720, 480, 360), manualQualityChoices(limited, 360, 2160))
        assertEquals("Quality (Auto)", playerMenuLabel("Quality", limited.copy(quality = 0)))
    }

    @Test fun activeTracksAndMissingMetadata() {
        val media = PhonePlayback("", "", 0, 1, mediaFileId = 9, capturedAt = 0, selectedAudioIndex = 2,
            audioTracks = listOf(PhoneTrack(2, "English", "eng")),
            subtitleTracks = listOf(PhoneTrack(4, "Spanish", "spa")))
        val state = PhoneState(playback = media, subtitleIndex = 4, subtitleFileId = 9)
        assertEquals("Quality (Auto)", playerMenuLabel("Quality", state))
        assertEquals("Audio Tracks (eng)", playerMenuLabel("Audio Tracks", state))
        assertEquals("Subtitles (on)", playerMenuLabel("Subtitles", state))
        assertEquals("Subtitles (off)", playerMenuLabel("Subtitles", state.copy(subtitleFileId = 8)))
        assertEquals("Audio Tracks", playerMenuLabel("Audio Tracks", state.copy(playback = media.copy(selectedAudioIndex = 3))))
        for (language in listOf(null, "", "und", "zxx", "mul", "English")) {
            assertEquals("Audio Tracks", playerMenuLabel("Audio Tracks", state.copy(playback = media.copy(
                audioTracks = listOf(PhoneTrack(2, "Unknown", language ?: ""))))))
        }
        assertEquals("Quality (720p)", playerMenuLabel("Quality", state.copy(quality = 720)))
        assertEquals("unknown", playerLanguage("und"))
        assertEquals("unknown", playerLanguage("English"))
        assertEquals("en", playerLanguage("en-US"))
    }

    @Test fun qualityTiersFollowAnSdSourceAndAreAbsentBeforeTune() {
        val media = PhonePlayback("", "", 0, 1, capturedAt = 0, sourceRungHeight = 480, outputRungHeight = 480)
        val state = PhoneState(playback = media, quality = 2160)
        assertEquals(listOf(480, 360), manualQualityChoices(state, 360, 2160))
        assertEquals(listOf(480, 360, 240), manualQualityChoices(state, 240, 2160))
        assertEquals(emptyList<Int>(), manualQualityChoices(state.copy(playback = null), 240, 2160))
        assertEquals(2160, state.quality)
        assertNull(qualityDowngradeMessage(2160, media.copy(serverLimited = true)))
    }

    @Test fun onlyManualServerLimitsProduceDowngradeNotices() {
        val media = PhonePlayback("", "", 0, 1, capturedAt = 0, sourceRungHeight = 2160,
            outputRungHeight = 720, serverLimited = true)
        assertEquals("The server cannot handle the selected 1080p quality. Downgrading to 720p…",
            qualityDowngradeMessage(1080, media))
        assertNull(qualityDowngradeMessage(0, media))
        assertNull(qualityDowngradeMessage(720, media))
        assertNull(qualityDowngradeMessage(1080, media.copy(serverLimited = false)))
        assertNull(qualityDowngradeMessage(1080, media.copy(outputRungHeight = 0)))
    }
}
