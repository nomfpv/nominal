package app.nominal.remote

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/** Keeps the process, and with it the connection to the computer, while the app is not on the screen. */
class StayConnected : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = notification(intent?.getStringExtra(TEXT).orEmpty())
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            } else {
                startForeground(ID, notification)
            }
        } catch (_: IllegalStateException) {
            // Started again by the system at a time when it isn't allowed
            stopSelf()
            return START_NOT_STICKY
        }
        // After the process was ended by the system there is no window yet: the engine connects without one
        (application as App).engine
        return START_STICKY
    }

    private fun notification(text: String): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        val german = resources.configuration.locales[0].language == "de"
        val name = if (german) "Verbindung" else "Connection"
        manager.createNotificationChannel(NotificationChannel(CHANNEL, name, NotificationManager.IMPORTANCE_MIN))
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_note)
            .setContentTitle("nominal")
            .setContentText(text.ifEmpty { if (german) "Verbunden bleiben" else "Staying connected" })
            .setContentIntent(open)
            .setOngoing(true)
            .setShowWhen(false)
            .build()
    }

    companion object {
        private const val ID = 1
        private const val CHANNEL = "connection"
        private const val TEXT = "text"

        fun start(context: Context, text: String): Boolean = runCatching {
            context.startForegroundService(Intent(context, StayConnected::class.java).putExtra(TEXT, text))
        }.isSuccess
    }
}
