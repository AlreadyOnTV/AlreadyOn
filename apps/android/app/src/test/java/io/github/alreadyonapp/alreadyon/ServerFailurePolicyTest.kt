package io.github.alreadyonapp.alreadyon

import org.junit.Assert.*
import org.junit.Test

// Failed tuning and its best-effort release must never erase the account session.
class ServerFailurePolicyTest {
    @Test fun playbackFailureAndCleanupPreserveAccountSession() {
        for (path in listOf("/api/channels/107/tune", "/api/playback/sessions", "/api/playback/status")) {
            for (status in listOf(401, 409, 422, 503)) assertFalse(expiresAccountSession(status, path, null))
        }
        assertFalse(expiresAccountSession(401, "/api/profiles/1/verify-pin", "Bearer"))
        assertFalse(expiresAccountSession(401, "/api/auth/tv-login", "Bearer"))
        assertFalse(expiresAccountSession(401, "/api/auth/login", "Bearer"))
        assertTrue(expiresAccountSession(401, "/api/profiles", "Bearer"))
        assertTrue(expiresAccountSession(401, "/api/playback/sessions", "Bearer"))
        assertFalse(expiresAccountSession(422, "/api/channels/107/tune", "Bearer"))
    }

    @Test fun capacityFailureDoesNotBlameClientCodecsOrPin() {
        assertEquals("Your server currently cannot support this quality",
            playbackFailureMessage(503, "/api/channels/107/tune", "stream_capacity", null))
        val message = playbackFailureMessage(422, "/api/channels/107/tune", "server_capacity_unsustainable", null)
        assertTrue(message!!.contains("server"))
        assertTrue(message.contains("lower quality"))
        assertFalse(message.contains("supported formats"))
        assertTrue(playbackFailureMessage(422, "/api/channels/107/tune", "server_capacity_measurement_unavailable", null)!!.contains("measurement"))
        assertTrue(playbackFailureMessage(401, "/api/playback/sessions", "", null)!!.contains("playback session"))
        assertNull(playbackFailureMessage(401, "/api/profiles", "", "Bearer"))
    }

    @Test fun makingRoomExtendsTheCapacityWait() {
        assertEquals(1_000L, capacityRetryDelayMs("stream_capacity", false, false, 0))
        assertNull(capacityRetryDelayMs("stream_capacity", false, false, 10_000))
        assertEquals(2_000L, capacityRetryDelayMs("stream_capacity", true, false, 10_000))
        // A plain refusal after the server started making room keeps the longer window.
        assertEquals(1_000L, capacityRetryDelayMs("stream_capacity", false, true, 30_000))
        assertNull(capacityRetryDelayMs("stream_capacity", true, true, 40_000))
        assertNull(capacityRetryDelayMs("stream_limit", true, true, 0))
    }

    @Test fun sharedStreamsFollowTheServerCeiling() {
        assertEquals(720, sharedQualityTarget(720, 1080, 0, false))
        assertEquals(720, sharedQualityTarget(720, 2160, 2160, false))
        assertNull(sharedQualityTarget(720, 720, 0, false))
        // Auto raises itself through its own adaptation; only shared manual choices return.
        assertNull(sharedQualityTarget(0, 720, 0, false))
        assertEquals(2160, sharedQualityTarget(0, 720, 2160, true))
        assertEquals(1080, sharedQualityTarget(1080, 720, 2160, true))
        assertNull(sharedQualityTarget(720, 720, 2160, true))
        assertNull(sharedQualityTarget(0, 720, 1080, false))
        // Each raised ceiling is tried once; a new ceiling or its removal is tried again.
        assertNull(sharedQualityTarget(720, 360, 2160, true, raisedFor = 720))
        assertEquals(1080, sharedQualityTarget(1080, 360, 2160, true, raisedFor = 720))
        assertEquals(2160, sharedQualityTarget(0, 360, 2160, true, raisedFor = 720))
        assertNull(sharedQualityTarget(0, 1080, 2160, true, raisedFor = 0))
    }

    @Test
    fun refusedStepUpLimitsAutoForTheProgram() {
        assertEquals(1080, refusedUpgradeLimit(2160, 1080, unavailable = true, candidate = null))
        // An older server starts the duplicate conversion instead of refusing.
        assertEquals(1080, refusedUpgradeLimit(2160, 1080, unavailable = false, candidate = 1080))
        assertNull(refusedUpgradeLimit(2160, 1080, unavailable = false, candidate = 2160))
        // Capacity or network failures teach nothing about the program.
        assertNull(refusedUpgradeLimit(2160, 1080, unavailable = false, candidate = null))
        assertNull(refusedUpgradeLimit(720, 1080, unavailable = true, candidate = null))
    }
}
