package ru.arturnet.mess

import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.IBinder
import java.io.File

class UpdateService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        super.onTaskRemoved(rootIntent)
        // Пользователь смахнул приложение из списка запущенных.
        // Копирование APK — тяжёлая операция, не блокируем главный поток.
        val appCtx = applicationContext
        Thread {
            try {
                val prefs = appCtx.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                val readyPath = prefs.getString("flutter.update_ready_path", null)
                if (readyPath != null) {
                    val apkFile = File(readyPath)
                    if (apkFile.exists()) {
                        MainActivity.installApkDirectly(appCtx, apkFile)
                    }
                }
            } catch (e: Exception) {
                e.printStackTrace()
            }
        }.start()
        stopSelf()
    }
}
