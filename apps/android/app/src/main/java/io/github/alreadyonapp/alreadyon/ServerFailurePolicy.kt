package io.github.alreadyonapp.alreadyon

/** Only the management authentication challenge can invalidate the account
 * cookie. Scoped playback failures and rejected profile PINs are independent. */
internal fun expiresAccountSession(status: Int, path: String, challenge: String?): Boolean =
    status == 401 && challenge.equals("Bearer", ignoreCase = true) &&
        path != "/api/auth/login" && path != "/api/auth/tv-login" && !path.endsWith("/verify-pin")

/** Keep capacity errors distinct from client codec support on phone and TV. */
internal fun playbackFailureMessage(status: Int, path: String, code: String, challenge: String?): String? = when {
    code == "stream_capacity" -> "Your server currently cannot support this quality"
    code == "server_capacity_unsustainable" -> "The server cannot sustain this output quality. Choose a lower quality or try again after capacity is remeasured."
    code == "server_capacity_measurement_unavailable" -> "The server has no current capacity measurement for this video pipeline. Try again after capacity is measured."
    code == "playback_session_invalid" || (status == 401 && !expiresAccountSession(status, path, challenge) &&
        (path.startsWith("/api/playback/") || path.matches(Regex("/api/channels/\\d+/tune")))) ->
        "This playback session has ended. Choose the channel again."
    else -> null
}

internal const val CAPACITY_RETRY_MS = 10_000L
internal const val MAKING_ROOM_RETRY_MS = 40_000L

/** Delay before retrying a capacity refusal, or null to stop. A brief window
 * absorbs a released conversion's teardown; once the server reports that it is
 * making room by lowering another viewer, wait up to 40 seconds from the start. */
internal fun capacityRetryDelayMs(code: String, makingRoom: Boolean, makingRoomSeen: Boolean, elapsedMs: Long): Long? = when {
    code != "stream_capacity" -> null
    elapsedMs >= if (makingRoom || makingRoomSeen) MAKING_ROOM_RETRY_MS else CAPACITY_RETRY_MS -> null
    makingRoom -> 2_000
    else -> 1_000
}

/** The rung a shared stream should move to, or null to stay. A stream above the
 * server's ceiling steps down to it. A manual stream that has shared the server
 * (lowered, or joined/admitted under a ceiling) returns toward its choice once the
 * ceiling rises or lifts, trying each ceiling value once ([raisedFor]) so a server
 * that cannot reach it is not asked again on every status poll. */
internal fun sharedQualityTarget(ceiling: Int, output: Int, manual: Int, shared: Boolean, raisedFor: Int? = null): Int? = when {
    output <= 0 -> null
    ceiling > 0 && output > ceiling -> ceiling
    shared && manual > output && (ceiling == 0 || ceiling > output) && ceiling != raisedFor ->
        if (ceiling == 0) manual else minOf(manual, ceiling)
    else -> null
}

/** The rung Auto should stay at for the rest of a program after a step up from
 * [output] toward [requested] was refused as unavailable, or returned a
 * same-program [candidate] rung no higher than [output]; null when nothing was learned. */
internal fun refusedUpgradeLimit(requested: Int, output: Int, unavailable: Boolean, candidate: Int?): Int? =
    if (output > 0 && requested > output && (unavailable || candidate != null && candidate in 1..output)) output else null
