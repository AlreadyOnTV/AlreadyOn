package io.github.alreadyonapp.alreadyon

import android.content.Context
import android.os.SystemClock
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.common.C
import androidx.media3.common.Timeline
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import java.io.IOException

/** Native player with isolated media transport and no management cookies. */
@androidx.annotation.OptIn(UnstableApi::class)
internal fun createNativePlayer(
    context: Context, playback: PhonePlayback, model: PhoneModel, auto: Boolean,
    paused: Boolean, volume: Float, dropped: IntArray,
    isStaged: () -> Boolean, inPip: () -> Boolean, onRendered: () -> Unit,
): ExoPlayer {
    val authorized = playback.url.toHttpUrl()
    val mediaPrefix = authorized.encodedPath.substringBeforeLast('/') + "/"
    val token = authorized.queryParameter("token") ?: throw IOException("Media authorization is missing.")
    // Check every manifest/segment request; never follow redirects or send credentials to another host.
    val http = OkHttpClient.Builder().serverTls(authorized, playback.trustedCa).followRedirects(false).followSslRedirects(false)
        .addInterceptor { chain ->
            val original = chain.request()
            val url = original.url
            if (!sameOrigin(authorized, url) || !url.encodedPath.startsWith(mediaPrefix) ||
                url.username.isNotEmpty() || url.password.isNotEmpty()) throw IOException("Unexpected media route.")
            val actualToken = url.queryParameter("token")
            if (actualToken != null && actualToken != token) throw IOException("Unexpected media authorization.")
            val scoped = if (actualToken == null) url.newBuilder().addQueryParameter("token", token).build() else url
            chain.proceed(original.newBuilder().url(scoped).removeHeader("Cookie").removeHeader("Authorization").build())
        }.build()
    val sources = DefaultMediaSourceFactory(context).setDataSourceFactory(OkHttpDataSource.Factory(http))
    val builder = ExoPlayer.Builder(context).setMediaSourceFactory(sources)
    if (!BuildConfig.IS_TV) builder.setWakeMode(C.WAKE_MODE_NETWORK)
    val useAutoBuffer = auto && playback.outputRungHeight > 0
    if (useAutoBuffer || BuildConfig.IS_TV) builder.setLoadControl(DefaultLoadControl.Builder()
        .setBufferDurationsMs(if (useAutoBuffer) 3000 else 5000,
            if (useAutoBuffer) 5500 else 15000, 500, 1000)
        .setTargetBufferBytes(16 * 1024 * 1024).build())
    return builder.build().apply {
        val preparedAt = SystemClock.elapsedRealtime()
        addAnalyticsListener(object : AnalyticsListener {
            override fun onDroppedVideoFrames(eventTime: AnalyticsListener.EventTime, droppedFrames: Int, elapsedMs: Long) {
                dropped[0] += droppedFrames
            }
        })
        addListener(object : Player.Listener {
            private var firstFrame = false
            override fun onRenderedFirstFrame() {
                if (firstFrame) return
                firstFrame = true
                onRendered()
                if (isPlaying && !isStaged()) model.playbackStarted(playback.revision)
                if (android.util.Log.isLoggable(PLAYBACK_LOG_TAG, android.util.Log.DEBUG)) android.util.Log.d(PLAYBACK_LOG_TAG, "First frame revision=${playback.revision} playerMs=${SystemClock.elapsedRealtime()-preparedAt} tuneMs=${SystemClock.elapsedRealtime()-playback.requestedAt}")
            }
            override fun onIsPlayingChanged(isPlaying: Boolean) {
                if (firstFrame && isPlaying && !isStaged()) model.playbackStarted(playback.revision)
            }
            private var aligned = false
            private var bufferingAt: Long? = null
            override fun onPlaybackStateChanged(playbackState: Int) {
                if (playbackState == Player.STATE_BUFFERING) bufferingAt = SystemClock.elapsedRealtime()
                if (playbackState == Player.STATE_READY) bufferingAt?.let {
                    if (android.util.Log.isLoggable(PLAYBACK_LOG_TAG, android.util.Log.DEBUG)) android.util.Log.d(PLAYBACK_LOG_TAG, "Buffer ready revision=${playback.revision} durationMs=${SystemClock.elapsedRealtime()-it}")
                    bufferingAt = null
                }
                if (playbackState != Player.STATE_READY || aligned) return
                aligned = true
                // Map the server's muxer date onto the current sliding HLS window, not playlist zero.
                val window = Timeline.Window()
                if (!currentTimeline.isEmpty) {
                    currentTimeline.getWindow(currentMediaItemIndex, window)
                    val target = playback.hlsTargetMs
                    if (target != null && window.windowStartTimeMs != C.TIME_UNSET) {
                        var position = (target + SystemClock.elapsedRealtime() - playback.capturedAt - window.windowStartTimeMs).coerceAtLeast(0)
                        if (duration != C.TIME_UNSET) position = position.coerceAtMost((duration - 500).coerceAtLeast(0))
                        seekTo(position)
                    }
                }
            }
            override fun onPlayerError(error: PlaybackException) { if (!isStaged()) model.playerFailed(playback.revision, error, keepChannel = inPip()) }
        })
        // HLS positions are relative to its sliding window; align by date after the first timeline is ready.
        setMediaItem(MediaItem.fromUri(playback.url), if (playback.hlsTargetMs != null) C.TIME_UNSET else playback.startMs)
        prepare()
        playWhenReady = !paused
        this.volume = volume
    }
}
