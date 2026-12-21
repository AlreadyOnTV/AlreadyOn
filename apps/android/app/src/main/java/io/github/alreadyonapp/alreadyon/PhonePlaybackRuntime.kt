package io.github.alreadyonapp.alreadyon

import android.content.Context
import android.content.Intent
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicLong

/** Keeps players and leases stable across programme and quality changes. */
@androidx.annotation.OptIn(UnstableApi::class)
internal class PhonePlaybackRuntime(
    private val context: Context,
    scope: CoroutineScope,
    private val model: PhoneModel,
    private val isVisible: () -> Boolean,
    private val inPip: () -> Boolean,
) {
    private class Stream(val player: ExoPlayer, val dropped: IntArray, val frames: AtomicLong)

    private val streams = mutableMapOf<Long, Stream>()
    private val mutablePlayers = MutableStateFlow<Map<Long, ExoPlayer>>(emptyMap())
    val players = mutablePlayers.asStateFlow()
    private val service = Intent(context, PhonePlaybackService::class.java)
    private var serviceStarted = false

    init {
        scope.launch {
            try {
                model.state.collect(::updatePlayback)
            } finally {
                streams.values.forEach { it.player.release() }
                streams.clear()
                mutablePlayers.value = emptyMap()
                if (serviceStarted) context.stopService(service)
            }
        }
        scope.launch {
            model.state.map { it.pendingPlayback?.revision }.distinctUntilChanged().collectLatest { revision ->
                if (revision == null) return@collectLatest
                val pending = model.state.value.pendingPlayback ?: return@collectLatest
                if (pending.revision != revision) return@collectLatest
                while (streams[revision] == null) delay(50)
                val stream = streams.getValue(revision)
                warmNativeReplacement(stream.player, pending, stream.frames::get) {
                    val active = model.state.value.playback
                    val outgoing = active?.let { streams[it.revision]?.player }
                    if (active == null || outgoing == null) null
                    else nativeSourceOffsetMs(outgoing, active)?.plus(outgoing.currentPosition)
                }
                model.adaptivePrepared(revision, stream.player.videoSize.width, stream.player.videoSize.height)
            }
        }
        scope.launch {
            model.state.map { it.playback?.revision }.distinctUntilChanged().collectLatest { revision ->
                if (revision == null) return@collectLatest
                while (true) {
                    delay(5_000)
                    sampleQuality(revision)
                }
            }
        }
    }

    fun onVisible() = updateService(model.state.value, visible = true)

    private fun updateService(state: PhoneState, visible: Boolean) {
        if (BuildConfig.IS_TV) return
        // Keep the service across live retunes, when the old item is gone and the replacement is still preparing.
        val watching = state.channel != null && state.settings == null && !state.paused &&
            (state.playback != null || state.error == null)
        if (watching && !serviceStarted && visible) {
            try {
                ContextCompat.startForegroundService(context, service)
                serviceStarted = true
            } catch (e: IllegalStateException) {
                // The activity may have become hidden before Android handled the start request.
                Log.w(PLAYBACK_LOG_TAG, "Could not start the playback service", e)
            }
        } else if (!watching && serviceStarted) {
            context.stopService(service)
            serviceStarted = false
        }
    }

    private fun updatePlayback(state: PhoneState) {
        updateService(state, visible = isVisible())
        val revisions = listOfNotNull(state.playback?.revision, state.pendingPlayback?.revision)
        for (revision in streams.keys.toList()) {
            if (revision !in revisions) streams.remove(revision)?.player?.release()
        }
        for (media in listOfNotNull(state.playback, state.pendingPlayback)) {
            fun isStaged() = model.state.value.pendingPlayback?.revision == media.revision
            val staged = state.pendingPlayback?.revision == media.revision
            val paused = state.paused || staged
            val volume = if (state.muted || staged) 0f else 1f
            val stream = streams.getOrPut(media.revision) {
                val dropped = intArrayOf(0)
                val frames = AtomicLong()
                val player = createNativePlayer(context, media, model, state.quality == 0, paused, volume,
                    dropped, ::isStaged, inPip, onVideoFrame = { frames.incrementAndGet() })
                Stream(player, dropped, frames)
            }
            if (!staged) stream.player.playWhenReady = !paused
            stream.player.volume = volume
        }
        mutablePlayers.value = streams.mapValues { it.value.player }
    }

    private fun sampleQuality(revision: Long) {
        val stream = streams[revision] ?: return
        if (isVisible()) {
            model.sampleAutoQuality(revision, stream.player.totalBufferedDuration,
                stream.player.playbackState == Player.STATE_BUFFERING, stream.dropped[0],
                stream.player.videoFormat?.frameRate?.takeIf { it > 0 } ?: 24f)
        }
        stream.dropped[0] = 0
    }
}
