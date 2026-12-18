package ru.arturnet.mess

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

class CallForegroundService : Service() {
    companion object {
        const val CHANNEL_ID = "call_active_channel_v2"
        const val NOTIFICATION_ID = 1984
    }

    override fun onCreate() {
        super.onCreate()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Активный звонок",
                NotificationManager.IMPORTANCE_LOW
            )
            channel.description = "Уведомление об активном звонке"
            channel.setSound(null, null)
            channel.enableVibration(false)
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(channel)
        }
    }

    private fun has(permission: String): Boolean =
        ContextCompat.checkSelfPermission(this, permission) == PackageManager.PERMISSION_GRANTED

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val video = intent?.getBooleanExtra("video", false) ?: false
        val notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("ArturMessenger")
            .setContentText("Идет звонок...")
            .setSmallIcon(R.drawable.ic_notification)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setSound(null)
            .setVibrate(null)
            .build()

        // На Android 14+ тип сервиса должен соответствовать ВЫДАННЫМ разрешениям,
        // иначе startForeground бросает SecurityException (и приложение падает).
        var type = 0
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && has(Manifest.permission.RECORD_AUDIO)) {
            type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && video && has(Manifest.permission.CAMERA)) {
            type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
        }

        var started = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && type != 0) {
            try {
                startForeground(NOTIFICATION_ID, notification, type)
                started = true
            } catch (e: Exception) {
                android.util.Log.w("CallFgService", "typed startForeground failed: ${e.message}")
            }
        }
        if (!started) {
            try {
                startForeground(NOTIFICATION_ID, notification)
                started = true
            } catch (e: Exception) {
                android.util.Log.e("CallFgService", "startForeground failed: ${e.message}")
            }
        }
        if (!started) {
            stopSelf()
            return START_NOT_STICKY
        }

        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    // Убиваем сервис, если юзер смахнул приложение
    override fun onTaskRemoved(rootIntent: Intent?) {
        super.onTaskRemoved(rootIntent)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()
    }
}
