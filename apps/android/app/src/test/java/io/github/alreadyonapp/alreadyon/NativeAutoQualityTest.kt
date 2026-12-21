// Verify the native Auto timing with synthetic playback samples.
package io.github.alreadyonapp.alreadyon

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import androidx.media3.common.C
import org.junit.Test

class NativeAutoQualityTest {
    @Test fun startupPreferencesClampToSupportedRungs() {
        assertEquals(0, normalizeQualityPreference(0, 0, 360, 2160))
        assertEquals(0, normalizeQualityPreference(-1, 0, 360, 2160))
        assertEquals(480, normalizeQualityPreference(0, 480, 240, 2160))
        assertEquals(720, normalizeQualityPreference(123, 720, 360, 2160))
        assertEquals(1080, normalizeQualityPreference(2160, 720, 360, 1080))
        assertEquals(360, normalizeQualityPreference(240, 720, 360, 2160))
    }

    @Test fun successfulQualityRemembersAdoptedOutputButPreservesHigherSourceCeilings() {
        fun learn(output: Int, source: Int, requested: Int, capped: Boolean = false, hdr: Boolean = false, previous: Int = 720) =
            successfulQualityRung(output, source, requested, capped, hdr, 360, 2160, previous)
        assertEquals(720, learn(720, 1080, 720))
        assertEquals(1080, learn(1080, 2160, 1080))
        assertEquals(480, learn(480, 2160, 1080))
        assertNull(learn(480, 480, 720, capped = true))
        assertNull(learn(480, 540, 720, capped = true))
        assertEquals(480, learn(480, 720, 1080, capped = true))
        assertEquals(480, learn(480, 0, 1080, capped = true))
        assertNull(learn(480, 480, 1080))
        assertEquals(480, learn(480, 480, 1080, previous = 360))
        assertNull(learn(0, 2160, 720))
        assertNull(learn(360, 0, 720))
        assertNull(learn(2160, 2160, 720))
        assertEquals(2160, learn(2160, 2160, 720, hdr = true))
        assertEquals(1080, successfulQualityRung(2160, 2160, 720, false, true, 360, 1080, 720))
    }

    @Test fun manualLadderWaitsForTheMainDecodedRendition() {
        fun learn(output: Int) = successfulQualityRung(output, 2160, 1080, false, false,
            360, 2160, 720, ladderMain = 1080)
        assertNull(learn(480))
        assertNull(learn(720))
        assertEquals(1080, learn(1080))
        assertEquals(720, successfulQualityRung(720, 2160, 1080, true, false,
            360, 2160, 1080, ladderMain = 720))
    }

    @Test fun replacementWaitsForTheOutgoingPositionAndEnoughPlaylist() {
        assertFalse(replacementPositionAvailable(999, 1000, 2000))
        assertTrue(replacementPositionAvailable(1000, 1000, 2000))
        assertFalse(replacementPositionAvailable(2500, 1000, 2000))
        assertTrue(replacementPositionAvailable(2500, 1000, C.TIME_UNSET))
    }

    @Test fun wideOutputUsesItsFittedRung() {
        val auto = NativeAutoQuality()
        val rung = qualityRungHeight(1280, 532)
        assertEquals(720, rung)
        assertEquals(1080, qualityRungHeight(1920, 800))
        repeat(5) { assertNull(auto.observe(4000, false, rung, 1080)) }
        assertEquals(1080, auto.observe(4000, false, rung, 1080))
    }

    @Test fun normalSegmentVariationAllowsAnUpgrade() {
        val auto = NativeAutoQuality()
        assertNull(auto.observe(4900, false, 720, 1080))
        assertNull(auto.observe(3200, false, 720, 1080))
        assertNull(auto.observe(4100, false, 720, 1080))
        assertNull(auto.observe(4900, false, 720, 1080))
        assertNull(auto.observe(3200, false, 720, 1080))
        assertEquals(1080, auto.observe(4100, false, 720, 1080))
    }

    @Test fun healthyLiveBufferCanDipBelowLoadControlsRefillTarget() {
        val auto = NativeAutoQuality()
        for (buffer in listOf(4800L, 2600, 4700, 2500, 4600)) {
            assertNull(auto.observe(buffer, false, 720, 1080))
        }
        assertEquals(1080, auto.observe(2400, false, 720, 1080))
    }

    @Test fun shallowBufferResetsTheUpgradeWindow() {
        val auto = NativeAutoQuality()
        repeat(5) { assertNull(auto.observe(4000, false, 720, 1080)) }
        assertNull(auto.observe(1900, false, 720, 1080))
        repeat(5) { assertNull(auto.observe(4000, false, 720, 1080)) }
        assertEquals(1080, auto.observe(4000, false, 720, 1080))
    }

    @Test fun bufferedSamplesStepDownFasterThanTheyStepUp() {
        val auto = NativeAutoQuality()
        assertNull(auto.observe(1000, false, 360, 720, minimum = 240))
        assertNull(auto.observe(1000, false, 360, 720, minimum = 240))
        assertNull(auto.observe(0, true, 360, 720, minimum = 240))
        assertEquals(240, auto.observe(0, true, 360, 720, minimum = 240))
        auto.reset()
        repeat(11) { assertNull(auto.observe(5000, false, 360, 2160)) }
        assertEquals(480, auto.observe(5000, false, 360, 2160))
        repeat(6) { assertNull(auto.observe(5000, false, 360, 360)) }
    }

    @Test fun distinguishesBufferingFromDroppedFrames() {
        val auto = NativeAutoQuality()
        assertNull(auto.observe(4000, false, 720, 1080, droppedFrames = 8))
        assertNull(auto.observe(4000, false, 720, 1080, droppedFrames = 9))
        assertEquals(480, auto.observe(4000, false, 720, 1080, droppedFrames = 9))
        assertEquals("dropped_frames", auto.decision?.reason)
        assertEquals(9, auto.decision?.droppedFrames)
        auto.reset(newWatch = true)
        assertNull(auto.observe(0, true, 720, 1080))
        assertEquals(480, auto.observe(0, true, 720, 1080))
        assertEquals("buffering", auto.decision?.reason)
    }

    @Test fun upgradeRetriesWaitForRecovery() {
        val auto = NativeAutoQuality()
        auto.upgradeFailed()
        repeat(11) { assertNull(auto.observe(5000, false, 720, 2160)) }
        assertEquals(1080, auto.observe(5000, false, 720, 2160))
        auto.reset()
        repeat(5) { assertNull(auto.observe(5000, false, 1080, 2160)) }
        assertEquals(2160, auto.observe(5000, false, 1080, 2160))
        auto.reset()
        repeat(20) {
            assertNull(auto.observe(5000, false, 1080, 1080))
            assertNull(auto.decision)
        }
    }
}
