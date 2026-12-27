package io.github.alreadyonapp.alreadyon

import android.app.Application
import android.hardware.display.DisplayManager
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.SystemClock
import android.util.Log
import android.view.Display
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import androidx.media3.common.PlaybackException
import androidx.media3.datasource.HttpDataSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.time.Instant
import java.util.UUID

// Use one tag for both the log-level guard and playback timing messages.
internal const val PLAYBACK_LOG_TAG = "AlreadyOnPlayback"
internal enum class PlaybackConnection { CONNECTED, RECONNECTING, OFFLINE, AT_CAPACITY }

/** Authorized media metadata is ephemeral and never saved in Android instance state. */
internal data class PhonePlayback(val url: String, val title: String, val startMs: Long, val revision: Long, val hlsTargetMs: Long? = null, val capturedAt: Long = SystemClock.elapsedRealtime(), val requestedAt: Long = capturedAt,
    val seriesTitle: String = "", val episodeLabel: String = "", val mediaFileId: Long = -1, val sourceHeight: Int = 720, val hdrOutput: Boolean = false,
    val selectedAudioIndex: Int? = null, val audioTracks: List<PhoneTrack> = emptyList(), val subtitleTracks: List<PhoneTrack> = emptyList(),
    val outputRungHeight: Int = 0, val sourceRungHeight: Int = sourceHeight, val streamOffsetSeconds: Double = 0.0, val hlsOriginMs: Long? = null, val trustedCa: String? = null, val entryStartsAt: String? = null, val reportsQualityChange: Boolean = false, val serverLimited: Boolean = false,
    val qualityRequest: Int = 0, val qualityGeneration: Long = -1, val hasQualityLadder: Boolean = false, val serverCeiling: Int = 0)
internal data class PhoneState(
    val username: String = "", val role: String = "viewer", val mustChangePassword: Boolean = false,
    val passwordLocked: Boolean = true, val settings: String? = null, val notice: String? = null,
    val origin: String = "", val serverName: String = "AlreadyOn", val trustedCa: String? = null, val signedIn: Boolean = false, val busy: Boolean = false,
    val error: String? = null, val trustIssue: Boolean = false, val profiles: List<ViewerProfile> = emptyList(),
    val restoringConnection: Boolean = false, val playbackReady: Boolean = false,
    val playbackConnection: PlaybackConnection = PlaybackConnection.CONNECTED,
    // The server is lowering other viewers' streams so this tune fits.
    val freeingCapacity: Boolean = false,
    val qualityNotice: String? = null,
    val profile: ViewerProfile? = null, val channels: List<GuideChannel> = emptyList(),
    val channel: GuideChannel? = null, val playback: PhonePlayback? = null, val pendingPlayback: PhonePlayback? = null,
    val quality: Int = 0, val subtitleIndex: Int? = null, val subtitleFileId: Long? = null, val audioIndex: Int? = null, val audioFileId: Long? = null,
    val paused: Boolean = false, val muted: Boolean = false,
)

/** Owns the phone session and single playback lease independently of Activity rotations. */
internal class PhoneModel(application: Application) : AndroidViewModel(application) {
    private val sessionStore = SessionStore(application)
    private val preferences = application.getSharedPreferences("connection", Application.MODE_PRIVATE)
    private val qualityPreferences = application.getSharedPreferences("playback-quality", Application.MODE_PRIVATE)
    private val autoStartHeight = if (BuildConfig.IS_TV) 720 else 480
    private val autoMinimumHeight = if (BuildConfig.IS_TV) 360 else 240
    private fun storedQuality(origin: String, kind: String, default: Int): Int {
        val stored = qualityPreferences.all["$kind:$origin"] as? Int ?: default
        return normalizeQualityPreference(stored, default, autoMinimumHeight, 2160)
    }

    private val updatePreferences = application.getSharedPreferences("app-updates", Application.MODE_PRIVATE)
    private val mutableReleaseCycle = MutableStateFlow(ReleaseCycle.fromStored(updatePreferences.getString("release_cycle", null)))
    val releaseCycle = mutableReleaseCycle.asStateFlow()
    private val mutable = MutableStateFlow(PhoneState(serverName = preferences.getString("server_name", "AlreadyOn").orEmpty(), origin = preferences.getString("server_origin", "").orEmpty(), trustedCa = preferences.getString("trusted_ca", null), restoringConnection = BuildConfig.IS_TV, quality = storedQuality(preferences.getString("server_origin", "").orEmpty(), "manual", 0)))
    val state = mutable.asStateFlow()
    private var client: ServerClient? = null
    private var action: Job? = null
    private var viewing: Job? = null
    private var reconnecting: Job? = null
    // A reachable server with a failing stream gets one fresh tune until playback starts.
    private var recoveryTune = false
    private var autoHeight = autoStartHeight
    private var qualityGeneration = 0L
    private var adaptiveRequest: Pair<Int, NativeAutoDecision>? = null
    private var manualQualityRequest: Int? = null
    private val playbackWake = Channel<Unit>(Channel.CONFLATED)
    private var preparedRevision: Long? = null
    private var preparedOutputHeight = 0
    private var decodedRevision: Long? = null
    private var decodedOutputHeight = 0

    fun adaptivePrepared(revision: Long, width: Int, height: Int) {
        if (state.value.pendingPlayback?.revision == revision) {
            preparedRevision = revision
            preparedOutputHeight = 0
            updatePreparedVideoSize(revision, width, height)
        }
    }

    fun updatePreparedVideoSize(revision: Long, width: Int, height: Int) {
        // A warmed candidate can change HLS rendition while waiting for promotion.
        if (state.value.pendingPlayback?.revision == revision && preparedRevision == revision && width > 0 && height > 0) {
            preparedOutputHeight = qualityRungHeight(width, height)
        }
    }
    private val autoQuality = NativeAutoQuality()
    private var bandwidthClient: ServerClient? = null
    private var bandwidthAt = 0L
    private var playbackMbps = 0.0

    fun recordPlaybackBandwidth(revision: Long, bitrateEstimate: Long) {
        if (state.value.playback?.revision != revision || bitrateEstimate <= 0) return
        bandwidthClient = client
        bandwidthAt = SystemClock.elapsedRealtime()
        playbackMbps = (bitrateEstimate / 1_000_000.0).coerceAtMost(1000.0)
    }


    // The highest rung the server delivers for a program, learned from a refused step up.
    private var autoProgramLimit: Pair<String, Int>? = null
    private fun programKey(media: PhonePlayback) = "${media.mediaFileId}@${media.entryStartsAt}"

    fun sampleAutoQuality(revision: Long, bufferedMs: Long, buffering: Boolean, droppedFrames: Int, frameRate: Float) {
        val current = state.value
        val media = current.playback ?: return
        if (media.revision != revision) return
        if (current.quality != 0 || current.paused || !current.playbackReady || media.outputRungHeight == 0) {
            autoQuality.reset()
            adaptiveRequest = null
            return
        }
        // Auto never climbs above the share the server set while another viewer needs
        // capacity, nor retries a step up the server could not deliver for this program.
        val programLimit = autoProgramLimit?.takeIf { it.first == programKey(media) }?.second ?: Int.MAX_VALUE
        val maximum = minOf(media.sourceRungHeight, maximumQuality(), serverCeiling.takeIf { it > 0 } ?: Int.MAX_VALUE, programLimit)
        val height = autoQuality.observe(bufferedMs, buffering, media.outputRungHeight,
            maximum, autoMinimumHeight, droppedFrames, frameRate)
        if (Log.isLoggable(PLAYBACK_LOG_TAG, Log.DEBUG)) {
            Log.d(PLAYBACK_LOG_TAG, "Auto sample revision=$revision output=${media.outputRungHeight} ceiling=$maximum " +
                "bufferMs=$bufferedMs buffering=$buffering droppedFrames=$droppedFrames requested=$height")
        }
        val decision = autoQuality.decision
        if (height != null && decision != null) adaptiveRequest = height to decision
    }
    private var guideEntry: Job? = null
    private val mutableGuideNavigationDeadline = MutableStateFlow(0L)
    val guideNavigationDeadline = mutableGuideNavigationDeadline.asStateFlow()
    private var guideNavigationResume: Job? = null
    private var nextGuideRefresh = 0L
    private var serial = 0L
    private var subtitleOverride = false
    private var preferredSubtitle: PhoneTrack? = null
    private var capabilities: JSONObject? = null
    private var capabilityTime = 0L

    private fun update(block: (PhoneState) -> PhoneState) { mutable.value = block(mutable.value) }
    suspend fun profileIcon(path: String) = client?.profileIcon(path)

    fun dismissError() = update { it.copy(error = null) }
    fun dismissNotice() = update { it.copy(notice = null) }

    private fun perform(block: suspend () -> Unit) {
        if (action?.isActive == true) return
        action = viewModelScope.launch {
            update { it.copy(busy = true, error = null) }
            try { block() } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                handleFailure(e)
                update { it.copy(error = safeError(e)) }
            }
            finally { update { it.copy(busy = false, restoringConnection = false) } }
        }
    }

    init { reconnect() }

    /** Startup revalidates a remembered account before showing the guide. */
    fun reconnect() = perform { resumeSavedServer(state.value.origin) }

    /** Revalidate an exact-origin encrypted session before skipping the credentials screen.
     * A network/TLS failure retains the cookie; server rejection removes it. Profile PINs
     * remain independent and are never bypassed by restoring the account session.
     */
    suspend fun resumeSavedServer(rawOrigin: String): Boolean {
        val origin = serverOrigin(rawOrigin) ?: return false
        if (origin != serverOrigin(state.value.origin)) return false
        if (preferences.getBoolean("server_detached", false)) {
            // Older releases retained a cookie after local sign-out. Discard it on upgrade.
            sessionStore.clear(origin)
            return false
        }
        val api = client ?: ServerClient(origin, sessionStore, state.value.trustedCa).also { client = it }
        if (!api.hasSession()) return false
        val status = try { JSONObject(api.request("/api/auth/status")) }
        catch (error: ServerFailure) {
            if (!error.sessionExpired) throw error
            expireSession()
            return false
        }
        if (!status.optBoolean("authenticated")) { expireSession(); return false }
        val profiles = if (status.optBoolean("mustChangePassword")) emptyList() else api.profiles()
        preferences.edit().putBoolean("server_detached", false).commit()
        readAccount(status)
        update { it.copy(profiles = profiles) }
        if (state.value.mustChangePassword) return true
        val saved = profiles.find { it.id == preferences.getLong("profile_id", -1) && !it.hasPin }
        if (saved != null) {
            val channels = api.guide(saved)
            update { it.copy(profile = saved, channels = channels) }
            restoreChannel(saved, channels)
        }
        return true
    }

    private fun expireSession() {
        stopWatching()
        client?.clearSession(); client = null
        preferences.edit().remove("profile_id").apply()
        update { PhoneState(origin = it.origin, serverName = it.serverName, trustedCa = it.trustedCa, quality = it.quality) }
    }

    fun login(rawOrigin: String, username: String, password: String) = perform {
        val origin = serverOrigin(rawOrigin) ?: throw IOException("Enter a valid HTTPS server address.")
        if (isLoopback(java.net.URI(origin).host)) throw IOException("Localhost points to this phone. Use the server hostname.")
        client?.clearSession()
        val api = ServerClient(origin, sessionStore)
        val status = JSONObject(api.request("/api/auth/login", "POST",
            JSONObject().put("username", username).put("password", password)))
        if (!status.optBoolean("authenticated")) throw IOException("Sign-in was not accepted.")
        client = api
        preferences.edit().putString("server_origin", origin).putBoolean("server_detached", false).remove("bypass_tls").remove("trusted_ca").commit()
        stopWatching()
        update { it.copy(origin = origin, trustedCa = null, quality = storedQuality(origin, "manual", 0)) }
        readAccount(JSONObject(api.request("/api/auth/status")))
        if (state.value.mustChangePassword) return@perform
        val profiles = api.profiles()
        update { it.copy(profiles = profiles) }
    }

    /** Native clients accept an instance CA before sending its PIN or saving a session. */
    fun signInWithPIN(origin: String, username: String, pin: String, trustedCa: String, serverName: String = "AlreadyOn", acceptNewCa: Boolean = false) = perform {
        val normalized = serverOrigin(origin) ?: throw IOException("Invalid local server address.")
        if (acceptNewCa && normalized != state.value.origin) throw IOException("Select the saved server before accepting its new CA.")
        if (username.isBlank() || pin.length !in 6..12 || pin.any { it !in '0'..'9' }) throw IOException("Enter your username and 6–12 digit TV Pairing PIN.")
        if (normalized == state.value.origin && state.value.trustedCa != null && !sameServerTrust(state.value.trustedCa, trustedCa) && !acceptNewCa) {
            throw IOException("The server CA changed. Review and accept the new CA before connecting.")
        }
        client?.clearSession()
        if (acceptNewCa) sessionStore.clear(normalized)
        val api = ServerClient(normalized, sessionStore, trustedCa = trustedCa)
        if (acceptNewCa) {
            preferences.edit().putString("trusted_ca", trustedCa).commit()
            client = null
            update { it.copy(trustedCa = trustedCa, trustIssue = false) }
        }
        val status = JSONObject(api.request("/api/auth/tv-login", "POST", JSONObject().put("username", username.trim()).put("pin", pin)))
        if (!status.optBoolean("authenticated")) throw IOException("TV Pairing PIN was not accepted.")
        client = api
        preferences.edit().putString("server_origin", normalized).putBoolean("server_detached", false).remove("bypass_tls")
            .putString("trusted_ca", trustedCa).putString("server_name", serverName).commit()
        stopWatching()
        update { it.copy(origin = normalized, serverName = serverName, trustedCa = trustedCa, quality = storedQuality(normalized, "manual", 0)) }
        readAccount(status)
        val profiles = api.profiles()
        update { it.copy(profiles = profiles) }
    }

    /** Account restrictions take precedence over profile and playback navigation. */
    private fun readAccount(status: JSONObject) = update { it.copy(
        signedIn = status.optBoolean("authenticated"), username = status.optString("username"),
        role = status.optString("role", "viewer"), mustChangePassword = status.optBoolean("mustChangePassword"),
        passwordLocked = status.optBoolean("passwordLocked", true)) }

    fun dismissTrustIssue() = update { it.copy(trustIssue = false) }

    fun reviewServerTrust() {
        stopWatching()
        update { it.copy(signedIn = false, trustIssue = false, error = null, settings = null, profile = null) }
    }

    /** Replacing saved trust requires an explicit user action; never retry under a new CA silently. */
    fun acceptServerTrust(certificate: String) = perform {
        val normalized = serverOrigin(state.value.origin) ?: throw IOException("Invalid local server address.")
        // Validate the replacement before persisting it. Reauthentication runs separately.
        ServerClient(normalized, sessionStore, certificate)
        preferences.edit().putString("trusted_ca", certificate).commit()
        client = null
        update { it.copy(trustedCa = certificate, trustIssue = false, error = null) }
        update { it.copy(notice = "New server CA accepted. Connect with your username and PIN.") }
    }

    private fun handleFailure(error: Exception) {
        if (isServerTrustFailure(error)) {
            stopWatching()
            update { it.copy(trustIssue = true, signedIn = false, profile = null, settings = null) }
        }
        if (error is ServerFailure && error.sessionExpired) expireSession()
        if (error is ServerFailure && error.code == "password_change_required") {
            stopWatching()
            update { it.copy(mustChangePassword = true, settings = null, profile = null, profiles = emptyList(), channels = emptyList()) }
        }
    }

    /** Screen-owned polling is cancelled on exit; use the existing authenticated client. */
    suspend fun dashboardRequest(path: String): String {
        val api = client ?: throw IOException("Sign in to view Dashboard.")
        try { return api.request(path) }
        catch (e: Exception) {
            if (client === api) handleFailure(e)
            throw e
        }
    }

    fun openSettings(screen: String) {
        if (screen in listOf("account", "admin") && (!state.value.signedIn || state.value.profile?.role != "admin" || state.value.mustChangePassword)) return
        stopWatching()
        update { it.copy(settings = screen, error = null, notice = null) }
    }

    fun setReleaseCycle(cycle: ReleaseCycle) {
        if (!state.value.signedIn || state.value.profile?.role != "admin" || state.value.mustChangePassword) return
        if (!updatePreferences.edit().putString("release_cycle", cycle.name).commit()) {
            update { it.copy(error = "Could not save the update cycle. Try again.") }
            return
        }
        mutableReleaseCycle.value = cycle
    }

    private suspend fun profileAdminClient(target: Long? = null): ServerClient {
        val current = state.value
        if (!current.signedIn || current.mustChangePassword || current.profile?.role != "admin")
            throw ServerFailure(403, "Select an Admin profile to manage settings.")
        val api = requireNotNull(client)
        val profiles = api.profiles()
        applyManagedProfiles(profiles)
        if (state.value.profile?.role != "admin") throw ServerFailure(403, "This profile no longer has the Admin role.")
        if (target != null && profiles.none { it.id == target }) throw ServerFailure(404, "This profile is no longer available.")
        return api
    }

    private fun applyManagedProfiles(profiles: List<ViewerProfile>) {
        val previous = state.value.profile
        val current = profiles.find { it.id == previous?.id }
        update { it.copy(profiles = profiles, profile = current) }
        if (previous != null && current == null) changeProfile()
        else if (state.value.settings == "admin" && current?.role != "admin") closeSettings()
    }

    fun createManagedProfile(name: String, role: String, tier: String, onSaved: () -> Unit = {}) = perform {
        val api = profileAdminClient()
        api.request("/api/profiles", "POST", JSONObject().put("name", name.trim()).put("role", role).put("audienceTier", tier))
        applyManagedProfiles(api.profiles())
        update { it.copy(notice = "Profile created.") }
        onSaved()
    }

    fun updateManagedProfile(id: Long, patch: JSONObject, onSaved: () -> Unit = {}) = perform {
        val api = profileAdminClient(id)
        api.request("/api/profiles/$id", "PATCH", patch)
        applyManagedProfiles(api.profiles())
        update { it.copy(notice = "Profile saved.") }
        onSaved()
    }

    fun deleteManagedProfile(id: Long, onDeleted: () -> Unit = {}) = perform {
        val api = profileAdminClient(id)
        api.request("/api/profiles/$id", "DELETE")
        applyManagedProfiles(api.profiles())
        update { it.copy(notice = "Profile deleted.") }
        onDeleted()
    }

    fun resetManagedProfilePin(id: Long, onReset: () -> Unit = {}) = perform {
        val api = profileAdminClient(id)
        api.request("/api/profiles/$id/pin", "DELETE")
        applyManagedProfiles(api.profiles())
        update { it.copy(notice = "Profile PIN reset.") }
        onReset()
    }
    fun closeSettings() {
        update { it.copy(settings = null, error = null, notice = null) }
        enterGuide()
    }

    /** Every guide entry re-reads server state so another device’s successful tune wins. */
    fun enterGuide() {
        guideEntry?.cancel()
        guideEntry = viewModelScope.launch {
            // Do not lose navigation restoration when a periodic guide request is already running.
            action?.join()
            perform {
                val current = state.value.profile ?: return@perform
                if (state.value.settings != null) return@perform
                val api = requireNotNull(client)
                val profile = api.profiles().find { it.id == current.id } ?: return@perform
                val channels = api.guide(profile)
                update { it.copy(profile = profile, channels = channels, muted = !BuildConfig.IS_TV, paused = false) }
                restoreChannel(profile, channels)
            }
        }
    }

    /** Rename first; retain the successful name if a subsequent password update fails. */
    fun saveAccount(current: String, username: String, password: String, confirmation: String) = perform {
        val api = requireNotNull(client)
        if (state.value.passwordLocked) throw ServerFailure(403, "This account is locked.")
        if (password != confirmation || (password.isNotEmpty() && password.length < 4))
            throw ServerFailure(400, "New passwords must match and contain at least four characters.")
        if (state.value.mustChangePassword && password.isEmpty()) throw ServerFailure(400, "Enter a new password.")
        if (!state.value.mustChangePassword && username.trim() != state.value.username) {
            val result = JSONObject(api.request("/api/auth/username", "POST", JSONObject().put("currentPassword", current).put("newUsername", username.trim())))
            update { it.copy(username = result.getString("username")) }
        }
        if (password.isNotEmpty()) api.request("/api/auth/password", "POST", JSONObject().put("currentPassword", current).put("newPassword", password))
        val forced = state.value.mustChangePassword
        readAccount(JSONObject(api.request("/api/auth/status")))
        if (forced) {
            val profiles = api.profiles()
            update { it.copy(profiles = profiles) }
        }
        update { it.copy(notice = "Changes saved.") }
    }

    /** Save only changed fields; unrelated edits from other clients remain intact. */
    fun saveProfile(patch: JSONObject, upload: ByteArray? = null, keepOpen: Boolean = false, onSaved: (ViewerProfile) -> Unit = {}) = perform {
        update { it.copy(notice = null) }
        val api = requireNotNull(client)
        val profile = state.value.profile ?: return@perform
        if (patch.length() > 0) api.request("/api/profiles/${profile.id}", "PATCH", patch)
        if (upload != null) api.request("/api/profiles/${profile.id}/icon", "POST", upload = upload)
        val profiles = api.profiles()
        val stayInSettings = keepOpen && state.value.settings == "profile"
        update { it.copy(profiles = profiles, profile = profiles.find { p -> p.id == profile.id }, settings = if (stayInSettings) it.settings else null, notice = if (stayInSettings) "Changes saved." else it.notice) }
        val updated = state.value.profile ?: return@perform
        if (stayInSettings) { onSaved(updated); return@perform }
        val channels = api.guide(updated)
        update { it.copy(channels = channels) }
        restoreChannel(updated, channels)
    }

    /** PIN actions apply immediately, independently of the settings draft, like the WebUI. */
    fun savePin(pin: String?) = perform {
        val profile = state.value.profile ?: return@perform
        requireNotNull(client).request("/api/profiles/${profile.id}/pin", if (pin == null) "DELETE" else "PUT",
            pin?.let { JSONObject().put("pin", it) })
        val profiles = requireNotNull(client).profiles()
        update { it.copy(profiles = profiles, profile = profiles.find { p -> p.id == profile.id }, notice = "PIN updated.") }
    }

    fun selectProfile(profile: ViewerProfile, pin: String) = perform {
        val api = requireNotNull(client)
        if (profile.hasPin) {
            val result = JSONObject(api.request("/api/profiles/${profile.id}/verify-pin", "POST", JSONObject().put("pin", pin)))
            if (!result.optBoolean("valid")) throw IOException("Profile PIN was not accepted.")
        }
        // The chooser can outlive a tune on another device; refresh history at selection time.
        val profiles = api.profiles()
        val current = profiles.find { it.id == profile.id } ?: throw IOException("Profile is no longer available.")
        val channels = api.guide(current)
        preferences.edit().putLong("profile_id", current.id).apply()
        update { it.copy(profile = current, profiles = profiles, channels = channels) }
        restoreChannel(current, channels)
    }

    private fun restoreChannel(profile: ViewerProfile, channels: List<GuideChannel>) {
        subtitleOverride = false
        preferredSubtitle = null
        update { it.copy(muted = !BuildConfig.IS_TV, paused = false, audioIndex = null, audioFileId = null, subtitleIndex = null, subtitleFileId = null) }
        (channels.find { it.id == profile.lastChannel && it.programs.isNotEmpty() }
            ?: channels.firstOrNull { it.programs.isNotEmpty() })?.let { watch(it, restart = true) }
    }
    internal fun maximumQuality(): Int {
        val video = decoderCapabilities().getJSONArray("video")
        return listOf(2160, 1080, 720, 480, 360).firstOrNull { rung ->
            (0 until video.length()).any { i ->
                val spec = video.getJSONObject(i)
                spec.optInt("height") >= rung && spec.optInt("width") >= (rung * 16 / 9 and -2)
            }
        } ?: autoMinimumHeight
    }

    private fun learnedStartup(): Int = normalizeQualityPreference(
        storedQuality(state.value.origin, "learned", autoStartHeight), autoStartHeight, autoMinimumHeight, maximumQuality())

    private fun learnQuality(media: PhonePlayback) {
        val current = state.value
        if (!current.playbackReady || current.playback?.revision != media.revision || media.qualityGeneration != qualityGeneration) return
        if (decodedRevision != media.revision) return
        val maximum = maximumQuality()
        val learned = successfulQualityRung(decodedOutputHeight, media.sourceRungHeight, media.qualityRequest,
            media.serverLimited, media.hdrOutput, autoMinimumHeight, maximum, learnedStartup(),
            ladderMain = if (media.hasQualityLadder) media.outputRungHeight else 0) ?: return
        qualityPreferences.edit().putInt("learned:${current.origin}", learned).apply()
        autoHeight = learned
    }

    fun setQuality(height: Int) {
        val previous = state.value.playback
        val quality = normalizeQualityPreference(height, 0, autoMinimumHeight, maximumQuality())
        qualityGeneration++
        if (quality == 0) autoHeight = learnedStartup()
        qualityPreferences.edit().putInt("manual:${state.value.origin}", quality).apply()
        update { it.copy(quality = quality, error = null) }
        if (previous != null && viewing?.isActive == true) {
            manualQualityRequest = state.value.quality
            adaptiveRequest = null
            autoQuality.reset(newWatch = true)
            playbackWake.trySend(Unit)
            return
        }
        state.value.channel?.let { watch(it, restart = true, manualFrom = previous) }
    }

    fun clearQualityNotice(revision: Long) {
        update { if (it.playback?.revision == revision) it.copy(qualityNotice = null) else it }
    }
    fun setAudio(track: PhoneTrack) {
        if (state.value.profile?.subtitleMode == "other_audio") {
            subtitleOverride = false
            preferredSubtitle = null
            update { it.copy(subtitleFileId = null) }
        }
        update { it.copy(audioIndex = track.index, audioFileId = it.playback?.mediaFileId) }
        state.value.channel?.let { watch(it, restart = true) }
    }
    fun setSubtitle(index: Int?) {
        subtitleOverride = true
        preferredSubtitle = state.value.playback?.subtitleTracks?.find { it.index == index }
        update { it.copy(subtitleIndex = index, subtitleFileId = it.playback?.mediaFileId) }
    }

    /** Circular neighbours follow visible guide order without changing player settings. */
    fun stepChannel(direction: Int) {
        val current = state.value.channel ?: return
        nextPlayableChannel(state.value.channels, current.id, direction)?.let { watch(it, restart = true) }
    }

    private fun selectedSubtitle(media: PhonePlayback, profile: ViewerProfile): Int? {
        if (state.value.subtitleFileId == media.mediaFileId) return state.value.subtitleIndex
        if (subtitleOverride) {
            val preferred = preferredSubtitle ?: return null // Explicit Off survives new media.
            // Track indices belong to a file. Match the choice, then its language on the new file.
            return (media.subtitleTracks.find { it.label == preferred.label }
                ?: media.subtitleTracks.find { it.language == preferred.language && it.language != "und" })?.index
        }
        return profileSubtitle(media, profile)
    }

    /** Poll shared preferences without retuning for names, avatars or another device's channel.
     * Explicit playback-track choices stay local; changed profile defaults apply automatically.
     */
    suspend fun refreshProfilesOnEntry() {
        action?.join()
        refreshProfiles()
        action?.join()
    }

    fun refreshProfiles() = perform {
        val api = client ?: return@perform
        if (!state.value.signedIn) return@perform
        val current = state.value.profile
        val profiles = api.profiles()
        val updated = profiles.find { it.id == current?.id }
        if (current != null && updated == null) {
            stopWatching()
            preferences.edit().remove("profile_id").apply()
        }
        val channels = if (current != null && updated != null && current.tier != updated.tier) api.guide(updated) else state.value.channels
        val leaveAdminSettings = state.value.settings == "admin" && updated?.role != "admin"
        update { it.copy(profiles = profiles, profile = updated, channels = if (current != null && updated == null) emptyList() else channels,
            settings = if (current != null && updated == null) null else it.settings) }
        if (leaveAdminSettings) closeSettings()
        if (updated != null && state.value.channel != null && channels.none { it.id == state.value.channel?.id }) {
            stopWatching()
        }
        val defaultsChanged = current != null && updated != null &&
            (current.language != updated.language || current.subtitleMode != updated.subtitleMode || current.subtitleLanguage != updated.subtitleLanguage)
        if (defaultsChanged) {
            if (!subtitleOverride) update { it.copy(subtitleFileId = null) }
            state.value.channel?.let { watch(it, restart = true) }
        }
    }

    fun noteGuideNavigation() {
        val deadline = SystemClock.elapsedRealtime() + GUIDE_NAVIGATION_PAUSE_MS
        mutableGuideNavigationDeadline.value = deadline
        guideNavigationResume?.cancel()
        guideNavigationResume = viewModelScope.launch {
            delay(guideNavigationRemaining(deadline, SystemClock.elapsedRealtime()))
            if (mutableGuideNavigationDeadline.value == deadline) {
                mutableGuideNavigationDeadline.value = 0L
                refreshGuide()
            }
        }
    }

    fun resetGuideNavigation() {
        guideNavigationResume?.cancel()
        mutableGuideNavigationDeadline.value = 0L
        nextGuideRefresh = 0L
    }

    fun refreshGuide() {
        if (mutableGuideNavigationDeadline.value != 0L || SystemClock.elapsedRealtime() < nextGuideRefresh) return
        perform {
            val profile = state.value.profile ?: return@perform
            nextGuideRefresh = SystemClock.elapsedRealtime() + GUIDE_REFRESH_INTERVAL_MS
            val channels = requireNotNull(client).guide(profile)
            if (mutableGuideNavigationDeadline.value == 0L) update { it.copy(channels = channels) }
        }
    }

    fun changeProfile() {
        stopWatching()
        preferences.edit().remove("profile_id").apply()
        update { it.copy(profile = null, channels = emptyList(), settings = null, error = null) }
    }

    /** Sign out locally before sending the best-effort revocation to the current server. */
    fun logout() = perform {
        val origin = serverOrigin(state.value.origin)
        val api = client?.takeIf { it.origin == origin }
        val playback = viewing
        stopWatching()
        resetGuideNavigation()
        client = null
        val cleared = api?.forgetSavedSession() ?: origin?.let(sessionStore::clear) ?: true
        val saved = preferences.edit().remove("profile_id").putBoolean("server_detached", true).commit()
        update { PhoneState(origin = it.origin, serverName = it.serverName, trustedCa = it.trustedCa, quality = it.quality,
            busy = it.busy, error = if (cleared && saved) null else "Could not save sign-out on this device.") }
        try {
            withTimeoutOrNull(5000) { playback?.join() }
            api?.revokeSession()
        } finally {
            api?.clearSession()
        }
    }

    private var activityViewerId: String? = null
    private var activityWatch = 0L
    private var lastQualityChange: String? = null
    private var pendingManualQuality: Long? = null
    @Volatile private var serverCeiling = 0

    fun watch(channel: GuideChannel, restart: Boolean = false, recovering: Boolean = false, manualFrom: PhonePlayback? = null) {
        // Opening an already playing channel must not tear down its lease and buffer again.
        if (!restart && state.value.channel?.id == channel.id && state.value.playback != null) return
        val api = client ?: return
        val profile = state.value.profile ?: return
        if (state.value.mustChangePassword || state.value.settings != null) return
        reconnecting?.cancel()
        reconnecting = null
        recoveryTune = recovering
        autoHeight = learnedStartup()
        serverCeiling = 0
        update { it.copy(quality = normalizeQualityPreference(it.quality, 0, autoMinimumHeight, maximumQuality())) }
        adaptiveRequest = null
        manualQualityRequest = null
        playbackWake.tryReceive()
        autoQuality.reset(newWatch = true)
        val requestedAt = SystemClock.elapsedRealtime()
        if (state.value.channel?.id != channel.id || viewing?.isActive != true) {
            activityViewerId = null
            lastQualityChange = null
        }
        val viewerId = activityViewerId ?: UUID.randomUUID().toString().also { activityViewerId = it }
        val watchId = ++activityWatch
        pendingManualQuality = null
        val previous = viewing
        previous?.cancel()
        update { it.copy(channel = channel, playback = null, pendingPlayback = null, playbackReady = false, qualityNotice = null,
            playbackConnection = PlaybackConnection.CONNECTED, freeingCapacity = false, error = null) }
        viewing = viewModelScope.launch {
            previous?.join()
            var activityStarted = false
            try {
                suspend fun release(token: String) = withContext(NonCancellable) {
                    try { withTimeout(5000) { api.request("/api/playback/sessions", "DELETE", JSONObject().put("channelId", channel.id).put("token", token)) } }
                    catch (_: Exception) { /* Failed releases expire with the viewer lease. */ }
                }
                suspend fun prepare(ceiling: Int, timeoutMs: Long, replacement: Boolean = false, replacementToken: String? = null, decision: NativeAutoDecision? = null): Triple<String, PhonePlayback, Long>? {
                    val requestedMode = state.value.quality
                    val generation = qualityGeneration
                    val requestedHeight = if (requestedMode == 0) ceiling else requestedMode
                    var token: String? = null
                    var ready = false
                    try {
                        // Finish issuance before cancellation so every issued token is known and revocable.
                        token = withContext(NonCancellable) {
                            JSONObject(api.request("/api/playback/sessions", "POST", JSONObject().put("channelId", channel.id))).getString("token")
                        }
                        val caps = JSONObject(decoderCapabilities().toString()).put("clientKind", if (BuildConfig.IS_TV) "tv" else "phone")
                        if (bandwidthClient === api && SystemClock.elapsedRealtime() - bandwidthAt < 120_000) {
                            caps.put("mbps", playbackMbps)
                        }
                        if (requestedMode == 0) caps.put("autoMaxHeight", ceiling).put("autoReplacement", replacement)
                        val body = JSONObject().put("token", token).put("profileId", profile.id)
                            .put("audioLanguage", profile.language)
                            .put("maxHeight", requestedMode)
                            .put("capabilities", caps)
                        if (replacement && replacementToken != null) body.put("replacementToken", replacementToken)
                        if (decision != null) body.put("autoDecision", decision.toJson())
                        if (state.value.audioIndex != null && state.value.audioFileId != null) body
                            .put("audioTrackIndex", state.value.audioIndex).put("audioMediaFileId", state.value.audioFileId)
                        var tune = JSONObject(api.request("/api/channels/${channel.id}/tune", "POST", body))
                        val started = SystemClock.elapsedRealtime()
                        while (!tune.getBoolean("ready")) {
                            if (SystemClock.elapsedRealtime() - started > timeoutMs) throw IOException("Playback did not become ready. Try again.")
                            delay(if (BuildConfig.IS_TV) 200 else 1000)
                            tune = status(api, channel.id, token)
                        }
                        if (android.util.Log.isLoggable(PLAYBACK_LOG_TAG, android.util.Log.DEBUG)) android.util.Log.d(PLAYBACK_LOG_TAG, "Tune ready preparationMs=${SystemClock.elapsedRealtime()-requestedAt} mode=${tune.getJSONObject("plan").getString("mode")} requestedMode=${if (requestedMode == 0) "auto" else "manual"} requestedHeight=$requestedHeight autoCeiling=${if (requestedMode == 0) ceiling else 0}")
                        val now = Instant.parse(tune.getString("serverTime"))
                        val end = Instant.parse(tune.getString("entryEndsAt"))
                        val delaySeconds = tune.optDouble("presentationDelaySeconds", 3.0)
                        val remainingMs = (end.toEpochMilli() - now.toEpochMilli() + delaySeconds * 1000).toLong()
                        if (remainingMs <= 0) return null
                        val direct = tune.getJSONObject("plan").getString("mode") == "direct"
                        val sourcePosition = (now.toEpochMilli() - Instant.parse(tune.getString("entryStartsAt")).toEpochMilli()) / 1000.0 +
                            tune.optDouble("sourceOffsetSeconds") - delaySeconds
                        val offset = if (direct) sourcePosition else sourcePosition - tune.optDouble("streamOffsetSeconds")
                        val media = PhonePlayback(api.mediaURL(tune.getString("url"), channel.id),
                            tune.optJSONObject("program")?.optString("title") ?: channel.name,
                            (offset.coerceAtLeast(0.0) * 1000).toLong(), ++serial,
                            if (direct || tune.optString("hlsOrigin").isBlank()) null else
                                Instant.parse(tune.getString("hlsOrigin")).toEpochMilli() + (offset * 1000).toLong(),
                            requestedAt = requestedAt,
                            seriesTitle = tune.optJSONObject("program")?.takeIf { it.optString("mediaType") == "episode" }?.optString("seriesTitle").orEmpty(),
                            episodeLabel = tune.optJSONObject("program")?.takeIf { it.optString("mediaType") == "episode" && it.has("episodeNumber") }?.let {
                                "S${it.optInt("seasonNumber").toString().padStart(2, '0')}E${it.optInt("episodeNumber").toString().padStart(2, '0')} - "
                            }.orEmpty(),
                            mediaFileId = tune.optLong("mediaFileId", -1), sourceHeight = tune.optInt("sourceHeight", 720),
                            hdrOutput = tune.optJSONObject("details")?.optJSONObject("outputVideo")
                                ?.optString("dynamicRange")?.let { it.isNotEmpty() && it != "SDR" } == true,
                            selectedAudioIndex = tune.getJSONObject("plan").optInt("audioTrackIndex", -1).takeIf { it >= 0 },
                            audioTracks = phoneTracks(tune.optJSONArray("audioTracks")), subtitleTracks = phoneTracks(tune.optJSONArray("subtitles")),
                            sourceRungHeight = tune.optJSONObject("details")?.optJSONObject("sourceVideo")?.let {
                                qualityRungHeight(it.optInt("width"), it.optInt("height")).takeIf { height -> height > 0 }
                            } ?: tune.optInt("sourceHeight", 0),
                            outputRungHeight = tune.getJSONObject("plan").takeUnless { it.optBoolean("videoCopy") }?.let {
                                qualityRungHeight(it.optInt("width"), it.optInt("height"))
                            } ?: tune.optJSONObject("details")?.optJSONObject("outputVideo")?.let {
                                qualityRungHeight(it.optInt("width"), it.optInt("height"))
                            } ?: 0,
                            streamOffsetSeconds = if (direct) 0.0 else tune.optDouble("streamOffsetSeconds"),
                            entryStartsAt = tune.getString("entryStartsAt"), reportsQualityChange = tune.optBoolean("reportsQualityChange"),
                            serverLimited = tune.getJSONObject("plan").optBoolean("serverLimited"),
                            qualityRequest = requestedHeight, qualityGeneration = generation,
                            hasQualityLadder = tune.getJSONObject("plan").optInt("lowHeight") > 0,
                            serverCeiling = tune.optInt("serverCeiling"),
                            trustedCa = state.value.trustedCa, hlsOriginMs = tune.optString("hlsOrigin").takeIf { it.isNotBlank() }?.let { Instant.parse(it).toEpochMilli() })
                        ready = true
                        return Triple(token, media, remainingMs)
                    } finally {
                        if (!ready) token?.let { release(it) }
                    }
                }
                var compareManualQuality = manualFrom != null
                while (true) {
                    // Absorb a just-released conversion's teardown during channel changes only.
                    val initial = whileCapacityBusy { prepare(autoHeight, 90_000) }
                    val (initialToken, initialMedia, remainingMs) = initial ?: continue
                    var token = initialToken
                    var media = initialMedia
                    serverCeiling = media.serverCeiling
                    // A stream admitted, joined or lowered under a server ceiling may rise again.
                    var shared = media.serverCeiling > 0
                    var raisedFor: Int? = null
                    try {
                        if (compareManualQuality && manualFrom != null && manualFrom.entryStartsAt == media.entryStartsAt &&
                            manualFrom.mediaFileId == media.mediaFileId &&
                            (manualFrom.outputRungHeight.takeIf { it > 0 } ?: manualFrom.sourceRungHeight) !=
                            (media.outputRungHeight.takeIf { it > 0 } ?: media.sourceRungHeight)) {
                            pendingManualQuality = media.revision
                        }
                        compareManualQuality = false
                        autoQuality.reset()
                        adaptiveRequest = null
                        update { it.copy(playback = media, playbackReady = false, qualityNotice = qualityDowngradeMessage(it.quality, media),
                            profile = it.profile?.copy(lastChannel = channel.id),
                            subtitleIndex = selectedSubtitle(media, state.value.profile ?: profile),
                            subtitleFileId = media.mediaFileId) }
                        activityStarted = true
                        reportActivity(api, viewerId, channel.id, token, profile.id, state.value.paused, lastQualityChange.takeIf { media.reportsQualityChange })
                        val boundary = SystemClock.elapsedRealtime() + remainingMs
                        var lastStatusAt = SystemClock.elapsedRealtime()
                        while (SystemClock.elapsedRealtime() < boundary) {
                            withTimeoutOrNull(minOf(5_000, (boundary - SystemClock.elapsedRealtime()).coerceAtLeast(1))) {
                                playbackWake.receive()
                            }
                            val elapsed = SystemClock.elapsedRealtime()
                            if (elapsed < boundary) {
                                reportActivity(api, viewerId, channel.id, token, profile.id, state.value.paused, lastQualityChange.takeIf { media.reportsQualityChange })
                                val manual = manualQualityRequest
                                manualQualityRequest = null
                                if (manual != null) {
                                    val next = try { prepare(autoHeight, 8_000, replacement = true, replacementToken = token) }
                                    catch (error: CancellationException) { throw error }
                                    catch (error: Exception) {
                                        update { it.copy(error = safeError(error)) }
                                        null
                                    }
                                    if (next != null) {
                                        val (nextToken, nextMedia, _) = next
                                        var promoted = false
                                        try {
                                            if (state.value.quality == manual && nextMedia.qualityGeneration == qualityGeneration) {
                                                update { it.copy(qualityNotice = qualityDowngradeMessage(manual, nextMedia), error = null) }
                                                if (nextMedia.entryStartsAt == media.entryStartsAt && nextMedia.mediaFileId == media.mediaFileId &&
                                                    nextMedia.outputRungHeight == media.outputRungHeight) {
                                                    autoQuality.reset(newWatch = true)
                                                    media = media.copy(qualityRequest = nextMedia.qualityRequest,
                                                        qualityGeneration = nextMedia.qualityGeneration, serverLimited = nextMedia.serverLimited)
                                                    update { it.copy(playback = media) }
                                                    learnQuality(media)
                                                } else {
                                                    preparedRevision = null
                                                    update { it.copy(pendingPlayback = nextMedia) }
                                                    val prepared = withTimeoutOrNull(6000) {
                                                        while (preparedRevision != nextMedia.revision) delay(50)
                                                        true
                                                    } == true
                                                    if (!prepared) throw IOException("Playback did not become ready. Try again.")
                                                    if (state.value.quality == manual && nextMedia.qualityGeneration == qualityGeneration) {
                                                        val oldToken = token
                                                        token = nextToken
                                                        media = nextMedia
                                                        lastQualityChange = "user"
                                                        autoQuality.reset(newWatch = true)
                                                        update { it.copy(playback = nextMedia, pendingPlayback = null, playbackReady = true) }
                                                        decodedRevision = nextMedia.revision
                                                        decodedOutputHeight = preparedOutputHeight
                                                        learnQuality(nextMedia)
                                                        promoted = true
                                                        release(oldToken)
                                                    }
                                                }
                                            }
                                        } catch (error: CancellationException) { throw error }
                                        catch (error: Exception) { update { it.copy(error = safeError(error)) } }
                                        finally {
                                            if (!promoted) {
                                                update { if (it.pendingPlayback?.revision == nextMedia.revision) it.copy(pendingPlayback = null) else it }
                                                release(nextToken)
                                            }
                                        }
                                    }
                                }
                                val adaptive = adaptiveRequest
                                adaptiveRequest = null
                                if (adaptive != null && state.value.quality == 0 && !state.value.paused) {
                                    val (nextHeight, decision) = adaptive
                                    var unavailable = false
                                    val next = try { prepare(nextHeight, 8_000, replacement = true, replacementToken = token, decision = decision) }
                                    catch (error: CancellationException) { throw error }
                                    catch (error: Exception) { // Keep the working rendition if the candidate cannot start.
                                        unavailable = error is ServerFailure && error.code == "quality_unavailable"
                                        null
                                    }
                                    val sameProgram = next?.second?.takeIf { it.entryStartsAt == media.entryStartsAt && it.mediaFileId == media.mediaFileId }
                                    if (decision.reason == "healthy") {
                                        refusedUpgradeLimit(nextHeight, media.outputRungHeight, unavailable, sameProgram?.outputRungHeight)
                                            ?.let { autoProgramLimit = programKey(media) to it }
                                    }
                                    var adopted = false
                                    if (next != null) {
                                        val (nextToken, nextMedia, _) = next
                                        if (nextMedia.entryStartsAt == media.entryStartsAt && nextMedia.mediaFileId == media.mediaFileId &&
                                            (nextHeight - media.outputRungHeight) * (nextMedia.outputRungHeight - media.outputRungHeight) > 0 && state.value.quality == 0 && nextMedia.qualityGeneration == qualityGeneration) {
                                            preparedRevision = null
                                            var promoted = false
                                            try {
                                                update { it.copy(pendingPlayback = nextMedia) }
                                                val prepared = withTimeoutOrNull(6000) {
                                                    while (preparedRevision != nextMedia.revision) delay(50)
                                                    true
                                                } == true
                                                if (prepared && !state.value.paused && state.value.quality == 0 && nextMedia.qualityGeneration == qualityGeneration) {
                                                    val oldToken = token
                                                    token = nextToken
                                                    val raised = nextMedia.outputRungHeight > media.outputRungHeight
                                                    lastQualityChange = when {
                                                        raised && decision.reason == "healthy" -> "increased"
                                                        !raised && decision.reason != "healthy" -> decision.reason
                                                        else -> "undetermined"
                                                    }
                                                    media = nextMedia
                                                    autoHeight = nextHeight
                                                    autoQuality.reset()
                                                    adaptiveRequest = null
                                                    update { it.copy(playback = nextMedia, pendingPlayback = null, playbackReady = true) }
                                                    decodedRevision = nextMedia.revision
                                                    decodedOutputHeight = preparedOutputHeight
                                                    learnQuality(nextMedia)
                                                    promoted = true
                                                    adopted = true
                                                    release(oldToken)
                                                }
                                            } finally {
                                                if (!promoted) {
                                                    update { if (it.pendingPlayback?.revision == nextMedia.revision) it.copy(pendingPlayback = null) else it }
                                                    release(nextToken)
                                                }
                                            }
                                        } else release(nextToken)
                                    }
                                    if (Log.isLoggable(PLAYBACK_LOG_TAG, Log.DEBUG)) {
                                        Log.d(PLAYBACK_LOG_TAG, "Auto replacement requested=$nextHeight " +
                                            "reason=${decision.reason} candidate=${next?.second?.outputRungHeight} adopted=$adopted")
                                    }
                                    if (decision.reason == "healthy" && !adopted) autoQuality.upgradeFailed()
                                }
                                if (elapsed - lastStatusAt >= (if (state.value.quality == 0 && media.outputRungHeight > 0) 5000 else 10000)) {
                                    serverCeiling = status(api, channel.id, token).optInt("serverCeiling")
                                    lastStatusAt = elapsed
                                    val manual = state.value.quality
                                    if (serverCeiling > 0) shared = true
                                    val target = sharedQualityTarget(serverCeiling, media.outputRungHeight, manual, shared, raisedFor)
                                    if (target != null && !state.value.paused) {
                                        val lowering = target < media.outputRungHeight
                                        if (!lowering) raisedFor = serverCeiling
                                        if (lowering) update { it.copy(qualityNotice = "Sharing the server with another viewer. Lowering quality to ${qualityLabel(target)}…") }
                                        // The server clamps a manual choice to its ceiling; Auto asks for the ceiling itself.
                                        val next = try { prepare(if (manual == 0) target else autoHeight, 8_000, replacement = true, replacementToken = token) }
                                        catch (error: CancellationException) { throw error }
                                        catch (_: Exception) { null }
                                        var adopted = false
                                        if (next != null) {
                                            val (nextToken, nextMedia, _) = next
                                            var promoted = false
                                            try {
                                                if (nextMedia.entryStartsAt == media.entryStartsAt && nextMedia.mediaFileId == media.mediaFileId &&
                                                    (target - media.outputRungHeight) * (nextMedia.outputRungHeight - media.outputRungHeight) > 0 &&
                                                    state.value.quality == manual && nextMedia.qualityGeneration == qualityGeneration) {
                                                    preparedRevision = null
                                                    update { it.copy(pendingPlayback = nextMedia) }
                                                    val prepared = withTimeoutOrNull(6000) {
                                                        while (preparedRevision != nextMedia.revision) delay(50)
                                                        true
                                                    } == true
                                                    if (prepared && state.value.quality == manual && nextMedia.qualityGeneration == qualityGeneration) {
                                                        val oldToken = token
                                                        token = nextToken
                                                        media = nextMedia
                                                        serverCeiling = nextMedia.serverCeiling
                                                        if (manual == 0) autoHeight = nextMedia.outputRungHeight
                                                        lastQualityChange = "shared_capacity"
                                                        autoQuality.reset(newWatch = true)
                                                        adaptiveRequest = null
                                                        update { it.copy(playback = nextMedia, pendingPlayback = null, playbackReady = true) }
                                                        decodedRevision = nextMedia.revision
                                                        decodedOutputHeight = preparedOutputHeight
                                                        promoted = true
                                                        adopted = true
                                                        release(oldToken)
                                                    }
                                                }
                                            } finally {
                                                if (!promoted) {
                                                    update { if (it.pendingPlayback?.revision == nextMedia.revision) it.copy(pendingPlayback = null) else it }
                                                    release(nextToken)
                                                }
                                            }
                                        }
                                        if (lowering && adopted) raisedFor = null
                                        if (lowering && !adopted) update { it.copy(qualityNotice = null) }
                                        if (Log.isLoggable(PLAYBACK_LOG_TAG, Log.DEBUG)) {
                                            Log.d(PLAYBACK_LOG_TAG, "Shared capacity target=$target ceiling=$serverCeiling " +
                                                "candidate=${next?.second?.outputRungHeight} adopted=$adopted")
                                        }
                                    }
                                }
                            }
                        }
                        update { it.copy(playback = null, playbackReady = false) }
                    } finally {
                        release(token)
                    }
                }
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                currentCoroutineContext().ensureActive()
                handleFailure(e)
                if (e is ServerFailure && e.code == "stream_capacity") {
                    // A full server stays idle until the viewer chooses a channel again.
                    update { it.copy(playback = null, pendingPlayback = null, playbackReady = false,
                        playbackConnection = PlaybackConnection.AT_CAPACITY, error = null) }
                } else if (!recoveryTune && state.value.channel?.id == channel.id && playbackConnectionLost(e)) {
                    reconnectPlayback()
                } else update { it.copy(playback = null, error = safeError(e)) }
            } finally {
                // A same-channel restart retains the activity row and its history.
                if (activityStarted && (activityWatch == watchId || activityViewerId != viewerId)) {
                    withContext(NonCancellable) { endActivity(api, viewerId) }
                }
            }
        }
    }

    // Absorbs a just-released conversion's teardown, and waits while the server
    // lowers another viewer's stream to make room for this one.
    private suspend fun <T> whileCapacityBusy(prepare: suspend () -> T): T {
        val started = SystemClock.elapsedRealtime()
        var makingRoomSeen = false
        try {
            while (true) {
                try {
                    return prepare()
                } catch (failure: ServerFailure) {
                    val wait = capacityRetryDelayMs(failure.code, failure.makingRoom, makingRoomSeen,
                        SystemClock.elapsedRealtime() - started) ?: throw failure
                    makingRoomSeen = makingRoomSeen || failure.makingRoom
                    if (failure.makingRoom) update { it.copy(freeingCapacity = true) }
                    delay(wait)
                }
            }
        } finally {
            if (makingRoomSeen) update { it.copy(freeingCapacity = false) }
        }
    }

    fun playbackStarted(revision: Long, width: Int, height: Int) {
        if (state.value.playback?.revision == revision) {
            if (width > 0 && height > 0) {
                decodedRevision = revision
                decodedOutputHeight = qualityRungHeight(width, height)
            }
            recoveryTune = false
            if (pendingManualQuality == revision) {
                lastQualityChange = "user"
                pendingManualQuality = null
            }
            update { it.copy(playbackReady = true) }
            state.value.playback?.let(::learnQuality)
        }
    }

    // Backgrounding releases the lease but retains channel choice for a fresh live tune on return.
    fun suspendWatching() {
        viewing?.cancel()
        reconnecting?.cancel()
        reconnecting = null
        update { it.copy(playback = null, pendingPlayback = null) }
    }
    fun resumeWatching() {
        if (state.value.playbackConnection == PlaybackConnection.RECONNECTING) {
            reconnectPlayback()
            return
        }
        if (state.value.playbackConnection == PlaybackConnection.OFFLINE ||
            state.value.playbackConnection == PlaybackConnection.AT_CAPACITY) return
        if (viewing?.isActive != true && state.value.profile != null && state.value.settings == null) enterGuide()
    }

    fun stopWatching() {
        viewing?.cancel()
        reconnecting?.cancel()
        reconnecting = null
        update { it.copy(channel = null, playback = null, pendingPlayback = null, paused = false, qualityNotice = null,
            playbackConnection = PlaybackConnection.CONNECTED) }
    }

    fun togglePause() {
        val resume = state.value.paused
        update { it.copy(paused = !it.paused) }
        // Resume rejoins the server's current schedule rather than playing behind live time.
        if (resume) state.value.channel?.let { watch(it, restart = true) }
    }
    fun retryPlayback() {
        val channel = state.value.channel ?: return
        update { it.copy(paused = false) }
        watch(channel, restart = true)
    }

    private fun playbackConnectionLost(error: Exception): Boolean = when (error) {
        is ServerFailure -> error.code == "playback_session_invalid" ||
            (error.code.isEmpty() && error.status in setOf(502, 503, 504))
        is PlaybackException -> error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED ||
            error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT ||
            // Media requests carry playback grants, which may be invalid after a server restart.
            generateSequence(error.cause) { it.cause }.filterIsInstance<HttpDataSource.InvalidResponseCodeException>()
                .any { it.responseCode in setOf(401, 502, 503, 504) }
        else -> error is java.net.SocketException || error is java.net.UnknownHostException || error is java.io.EOFException ||
            error is java.io.InterruptedIOException
    }

    fun reconnectPlayback() {
        if (reconnecting?.isActive == true) return
        val channel = state.value.channel ?: return
        val api = client ?: return
        viewing?.cancel()
        update { it.copy(playback = null, pendingPlayback = null, playbackReady = false, paused = false,
            playbackConnection = PlaybackConnection.RECONNECTING, error = null) }
        reconnecting = viewModelScope.launch {
            repeat(5) { attempt ->
                val startedAt = SystemClock.elapsedRealtime()
                try {
                    if (JSONObject(api.request("/healthz", timeoutMs = 4000)).optString("status") == "ok") {
                        reconnecting = null
                        watch(channel, restart = true, recovering = true)
                        return@launch
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    if (isServerTrustFailure(e)) {
                        handleFailure(e)
                        return@launch
                    }
                }
                if (attempt < 4) delay((5000 - (SystemClock.elapsedRealtime() - startedAt)).coerceAtLeast(0))
            }
            update { it.copy(playbackConnection = PlaybackConnection.OFFLINE) }
        }
    }

    // Physical phone buttons control output volume; the player controls only mute.
    fun toggleMute() {
        if (!BuildConfig.IS_TV) update { it.copy(muted = !it.muted) }
    }

    fun playerFailed(revision: Long, error: Exception? = null, keepChannel: Boolean = false) {
        if (state.value.playback?.revision != revision) return
        if (error != null) {
            handleFailure(error)
            if (state.value.trustIssue) return
            if (!recoveryTune && playbackConnectionLost(error)) {
                reconnectPlayback()
                return
            }
        }
        if (keepChannel) {
            viewing?.cancel()
            update { it.copy(playback = null, playbackReady = false, paused = false,
                error = "The phone could not play this stream. Tap Play to try again.") }
        } else {
            stopWatching()
            update { it.copy(error = "The phone could not play this stream. Select the channel to try again.") }
        }
    }

    private suspend fun status(api: ServerClient, channel: Long, token: String): JSONObject =
        JSONObject(api.request("/api/playback/status", "POST", JSONObject().put("channelId", channel).put("token", token), timeoutMs = 4000))

    private suspend fun reportActivity(api: ServerClient, viewerId: String, channel: Long, token: String,
        profileId: Long, paused: Boolean, qualityChange: String?) {
        withTimeoutOrNull(4000) {
            try {
                api.request("/api/playback/activity", "POST", JSONObject()
                    .put("viewerId", viewerId).put("channelId", channel).put("token", token)
                    .put("profileId", profileId).put("paused", paused)
                    .put("appVersion", BuildConfig.VERSION_NAME).put("qualityChange", qualityChange))
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
            }
        }
    }

    private suspend fun endActivity(api: ServerClient, viewerId: String) {
        withTimeoutOrNull(5000) {
            try {
                api.request("/api/playback/activity", "DELETE", JSONObject().put("viewerId", viewerId))
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
            }
        }
    }

    /** Probe the media decoder and require a display HDR mode before advertising HDR. */
    private fun decoderCapabilities(): JSONObject {
        if (capabilities != null && SystemClock.elapsedRealtime() - capabilityTime < 86_400_000) return capabilities!!
        val codecs = MediaCodecList(MediaCodecList.REGULAR_CODECS)
        val video = JSONArray()
        val audio = JSONArray()
        for (candidate in androidVideoCapabilitySpecs(includeUhd = true)) {
            val (width, height, level, profile, profileName, fps, bitrate) = candidate
            val format = MediaFormat.createVideoFormat("video/avc", width, height).apply {
                setInteger(MediaFormat.KEY_FRAME_RATE, fps)
                setInteger(MediaFormat.KEY_PROFILE, profile)
                setInteger(MediaFormat.KEY_LEVEL, level)
                setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            }
            if (codecs.findDecoderForFormat(format) != null) video.put(JSONObject().put("codec", "h264")
                .put("profile", profileName).put("level", androidAvcLevel(level))
                .put("width", width).put("height", height).put("fps", fps).put("bitrate", bitrate)
                .put("pixelFormat", "yuv420p"))
        }
        val hdrTypes = getApplication<Application>().getSystemService(DisplayManager::class.java)
            ?.getDisplay(Display.DEFAULT_DISPLAY)?.hdrCapabilities?.supportedHdrTypes ?: intArrayOf()
        for ((type, transfer, description) in listOf(
            Triple(Display.HdrCapabilities.HDR_TYPE_HDR10, MediaFormat.COLOR_TRANSFER_ST2084, "smpte2084"),
            Triple(Display.HdrCapabilities.HDR_TYPE_HLG, MediaFormat.COLOR_TRANSFER_HLG, "arib-std-b67")
        )) {
            if (type !in hdrTypes) continue
            for ((width, height) in listOf(3840 to 2160, 1920 to 1080)) {
                val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, width, height).apply {
                    setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10)
                    setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT2020)
                    setInteger(MediaFormat.KEY_COLOR_TRANSFER, transfer)
                    setInteger(MediaFormat.KEY_FRAME_RATE, 30)
                    setInteger(MediaFormat.KEY_BIT_RATE, 25_000_000)
                }
                if (codecs.findDecoderForFormat(format) != null) video.put(JSONObject()
                    .put("codec", "hevc").put("profile", "Main 10").put("level", if (height == 2160) 153 else 123)
                    .put("width", width).put("height", height).put("fps", 30).put("bitrate", 25_000_000)
                    .put("pixelFormat", "yuv420p10le").put("container", "mp4").put("colorTransfer", description))
            }
        }
        if (codecs.findDecoderForFormat(MediaFormat.createAudioFormat("audio/mp4a-latm", 48000, 2).apply { setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC); setInteger(MediaFormat.KEY_BIT_RATE, 192000) }) != null) {
            audio.put(JSONObject().put("codec", "aac").put("channels", 2).put("sampleRate", 48000).put("bitrate", 192000).put("profile", "LC").put("hls", true))
        }
        // MP4 permits direct HDR when video, audio and the connection all support the source.
        capabilities = JSONObject().put("hls", true).put("containers", JSONArray().put("mp4")).put("video", video).put("audio", audio).put("mbps", 0)
        capabilityTime = SystemClock.elapsedRealtime()
        return capabilities!!
    }
}

internal data class AndroidVideoCapabilitySpec(
    val width: Int,
    val height: Int,
    val codecLevel: Int,
    val codecProfile: Int,
    val profile: String,
    val fps: Int,
    val bitrate: Int,
)

internal fun androidVideoCapabilitySpecs(includeUhd: Boolean): List<AndroidVideoCapabilitySpec> = buildList {
    if (includeUhd) add(AndroidVideoCapabilitySpec(3840, 2160, MediaCodecInfo.CodecProfileLevel.AVCLevel52,
        MediaCodecInfo.CodecProfileLevel.AVCProfileHigh, "High", 30, 25_000_000))
    add(AndroidVideoCapabilitySpec(1920, 1080, MediaCodecInfo.CodecProfileLevel.AVCLevel42,
        MediaCodecInfo.CodecProfileLevel.AVCProfileHigh, "High", 60, 12_000_000))
    add(AndroidVideoCapabilitySpec(1280, 720, MediaCodecInfo.CodecProfileLevel.AVCLevel31,
        MediaCodecInfo.CodecProfileLevel.AVCProfileConstrainedBaseline, "Constrained Baseline", 30, 5_000_000))
    add(AndroidVideoCapabilitySpec(640, 360, MediaCodecInfo.CodecProfileLevel.AVCLevel3,
        MediaCodecInfo.CodecProfileLevel.AVCProfileConstrainedBaseline, "Constrained Baseline", 30, 1_500_000))
}

internal fun androidAvcLevel(level: Int): Int = when (level) {
    MediaCodecInfo.CodecProfileLevel.AVCLevel52 -> 52
    MediaCodecInfo.CodecProfileLevel.AVCLevel42 -> 42
    MediaCodecInfo.CodecProfileLevel.AVCLevel31 -> 31
    MediaCodecInfo.CodecProfileLevel.AVCLevel3 -> 30
    else -> 31
}

/** Avoid reflecting TLS exceptions or request URLs, which can contain scoped media tokens. */
internal fun safeError(e: Exception): String = when (e) {
    is ServerFailure -> e.message ?: "The server refused the request."
    is javax.net.ssl.SSLException -> "TLS verification failed. Check the server hostname and certificate trust."
    is java.net.UnknownHostException -> "The server hostname could not be found."
    else -> "Could not connect or read the server response. Check the address and network, then try again."
}

/** Media track tags may use ISO 639-2 while profile preferences use ISO 639-1. */
