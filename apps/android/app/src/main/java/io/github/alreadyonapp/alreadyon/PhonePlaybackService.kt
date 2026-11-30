package io.github.alreadyonapp.alreadyon

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.os.IBinder

private const val PLAYBACK_NOTIFICATION_ID = 1

/** Keeps the phone's current player and live lease running when its window is hidden. */
class PhonePlaybackService : Service() {
    override fun onBind(intent: Intent): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val channel = "phone_playback"
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(channel, getString(R.string.playback_notification_channel), NotificationManager.IMPORTANCE_LOW),
        )
        val openGuide = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val contentIntent = PendingIntent.getActivity(this, 0, openGuide, PendingIntent.FLAG_IMMUTABLE)
        val notification = Notification.Builder(this, channel)
            .setSmallIcon(R.drawable.pip_play)
            .setContentTitle(getString(R.string.app_name))
            .setContentText(getString(R.string.playback_notification_text))
            .setCategory(Notification.CATEGORY_TRANSPORT)
            .setContentIntent(contentIntent)
            .setOngoing(true)
            .build()
        startForeground(PLAYBACK_NOTIFICATION_ID, notification)
        // A killed process no longer has an active player or lease to protect.
        return START_NOT_STICKY
    }
}
