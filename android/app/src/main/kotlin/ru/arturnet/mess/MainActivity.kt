package ru.arturnet.mess

import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ActivityInfo
import android.content.pm.PackageInstaller
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.view.WindowManager
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterFragmentActivity() {
    companion object {
        const val CHANNEL = "ru.arturnet.mess/system"

        @Volatile
        var isVisible: Boolean = false

        @Volatile
        var isInstalling: Boolean = false

        // Общий метод установки, защищенный от дублирующих параллельных вызовов
        @Synchronized
        fun installApkDirectly(context: Context, file: File): Boolean {
            if (isInstalling) {
                android.util.Log.w("MainActivity", "Установка уже запущена, игнорируем дубликат")
                return true
            }

            if (!file.exists() || file.length() == 0L) return false

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (!context.packageManager.canRequestPackageInstalls()) {
                    android.util.Log.w("MainActivity", "canRequestPackageInstalls is FALSE")
                    return false
                }
            }

            isInstalling = true

            // МГНОВЕННО удаляем путь из SharedPreferences,
            // чтобы onDestroy или onTaskRemoved не создали вторую параллельную сессию
            try {
                val prefs = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                prefs.edit().remove("flutter.update_ready_path").apply()
            } catch (e: Exception) {}

            return try {
                val packageInstaller = context.packageManager.packageInstaller
                val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
                }
                val sessionId = packageInstaller.createSession(params)
                val session = packageInstaller.openSession(sessionId)

                file.inputStream().use { input ->
                    session.openWrite("package", 0, file.length()).use { output ->
                        input.copyTo(output)
                        session.fsync(output)
                    }
                }

                val intent = Intent(context, InstallResultReceiver::class.java).apply {
                    action = "ru.arturnet.mess.INSTALL_STATUS"
                }
                val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                } else {
                    PendingIntent.FLAG_UPDATE_CURRENT
                }
                val pendingIntent = PendingIntent.getBroadcast(context, sessionId, intent, flags)

                session.commit(pendingIntent.intentSender)
                session.close()
                true
            } catch (e: Exception) {
                isInstalling = false
                android.util.Log.e("MainActivity", "Install failed: ${e.message}")
                false
            }
        }
    }
    
    private var methodChannel: MethodChannel? = null
    private var proximityWakeLock: PowerManager.WakeLock? = null
    
    private var callPayload: String? = null
    private var initialDeepLink: String? = null

    private val intentHandler = Handler(Looper.getMainLooper())
    private var resetIntentRunnable: Runnable? = null

    private val screenOffReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == Intent.ACTION_SCREEN_OFF) {
                // Кнопка питания глушит только ВХОДЯЩИЙ рингтон. Гудки исходящего звонка
                // (requesting/ringing) должны играть, даже когда экран погас по датчику
                // приближения (enableProximity) — раньше он их убивал.
                CallAudioManager.stopIncomingRingtone()
            }
        }
    }

    override fun onResume() {
        super.onResume()
        isVisible = true
    }

    override fun onPause() {
        super.onPause()
        isVisible = false
    }

    private fun installApkSilently(file: File): Boolean {
        return installApkDirectly(this, file)
    }

    override fun onDestroy() {
        super.onDestroy()
        isVisible = false
        
        // ЕСЛИ ОБНОВЛЕНИЕ БЫЛО ЗАГРУЖЕНО: копируем и запускаем установку в фоне без зависания UI
        // (не при пересоздании Activity — иначе обновление ставилось бы посреди работы)
        if (!isChangingConfigurations) try {
            val prefs = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            val readyPath = prefs.getString("flutter.update_ready_path", null)
            if (readyPath != null) {
                val apkFile = File(readyPath)
                if (apkFile.exists()) {
                    Thread {
                        installApkSilently(apkFile)
                    }.start()
                }
            }
        } catch (e: Exception) {}

        try {
            unregisterReceiver(screenOffReceiver)
        } catch (e: Exception) {}
        
        resetIntentRunnable?.let { intentHandler.removeCallbacks(it) }
    }

    override fun onKeyDown(keyCode: Int, event: android.view.KeyEvent?): Boolean {
        if (keyCode == android.view.KeyEvent.KEYCODE_VOLUME_DOWN || 
            keyCode == android.view.KeyEvent.KEYCODE_VOLUME_UP) {
            
            if (CallAudioManager.isPlayingOrPending && CallAudioManager.currentToneType == "incoming") {
                CallAudioManager.stopTone()
                return true
            }
        }
        return super.onKeyDown(keyCode, event)
    }

    private fun scheduleIntentReset(targetIntent: Intent) {
        resetIntentRunnable?.let { intentHandler.removeCallbacks(it) }
        resetIntentRunnable = Runnable {
            if (targetIntent.action == Intent.ACTION_SEND || 
                targetIntent.action == Intent.ACTION_SEND_MULTIPLE || 
                targetIntent.action == Intent.ACTION_VIEW) {
                targetIntent.action = Intent.ACTION_MAIN
            }
        }
        intentHandler.postDelayed(resetIntentRunnable!!, 2000)
    }

    // ИНТЕЛЛЕКТУАЛЬНЫЙ ЧЕРНЫЙ СПИСОК АППАРАТНОГО АУДИО (AEC/NS)
    // Отключает проблемный чип Samsung ТОЛЬКО на моделях с заводским браком драйвера Android 12.
    // Все остальные смартфоны продолжают использовать полноценное аппаратное шумоподавление.
    private fun isHardwareAecBroken(): Boolean {
        // Проверяем только Samsung на базе Android 12 (API 31 / 32)
        if (!Build.MANUFACTURER.equals("samsung", ignoreCase = true)) return false
        if (Build.VERSION.SDK_INT != Build.VERSION_CODES.S && Build.VERSION.SDK_INT != 32) return false

        val device = Build.DEVICE.lowercase()
        val model = Build.MODEL.uppercase()

        // Линейка Galaxy S10 (Exynos 9820 / Snapdragon 855)
        val isS10 = device.startsWith("beyond") || 
                    model.contains("SM-G970") || // S10e
                    model.contains("SM-G973") || // S10
                    model.contains("SM-G975") || // S10+
                    model.contains("SM-G977")    // S10 5G

        // Линейка Galaxy Note 10 (Exynos 9825) с тем же аудио-чипом
        val isNote10 = device.startsWith("d1") || device.startsWith("d2") ||
                       model.contains("SM-N970") || // Note 10
                       model.contains("SM-N975") || // Note 10+
                       model.contains("SM-N976")

        return isS10 || isNote10
    }

    private fun configureAudioEngine() {
        if (isHardwareAecBroken()) {
            android.util.Log.w("MainActivity", "Обнаружен аппаратный баг аудио Samsung S10/Note10 (Android 12). Включаем программный фильтр Google.")
            try {
                val audioUtilsClass = Class.forName("org.webrtc.voiceengine.WebRtcAudioUtils")
                audioUtilsClass.getMethod("setWebRtcBasedAcousticEchoCanceler", Boolean::class.javaPrimitiveType)
                    .invoke(null, true)
                audioUtilsClass.getMethod("setWebRtcBasedNoiseSuppressor", Boolean::class.javaPrimitiveType)
                    .invoke(null, true)
                audioUtilsClass.getMethod("setWebRtcBasedAutomaticGainControl", Boolean::class.javaPrimitiveType)
                    .invoke(null, true)
            } catch (e: Throwable) {
                android.util.Log.w("MainActivity", "WebRTC reflection failed: ${e.message}")
            }
        } else {
            android.util.Log.i("MainActivity", "Аудио-драйвер устройства надежен. Используем аппаратное шумоподавление.")
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        try {
            startService(Intent(this, UpdateService::class.java))
        } catch (e: Exception) {}
        configureAudioEngine()
        val payload = intent.getStringExtra("payload")
        val isCall = payload != null && payload.startsWith("incoming_call:")
        
        if (isCall) {
            callPayload = payload
            requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_SENSOR
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                setShowWhenLocked(true)
                setTurnScreenOn(true)
            } else {
                @Suppress("DEPRECATION")
                window.addFlags(
                    WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
                )
            }
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }

        super.onCreate(savedInstanceState)
        
        val filter = IntentFilter(Intent.ACTION_SCREEN_OFF)
        ContextCompat.registerReceiver(
            this, 
            screenOffReceiver, 
            filter, 
            ContextCompat.RECEIVER_NOT_EXPORTED
        )

        if (intent.action == Intent.ACTION_VIEW) {
            initialDeepLink = intent.dataString
        }

        handleIntentData(intent)
        scheduleIntentReset(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)

        val payload = intent.getStringExtra("payload")
        val isCall = payload != null && payload.startsWith("incoming_call:")
        
        if (isCall) {
            callPayload = payload
            requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_SENSOR
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                setShowWhenLocked(true)
                setTurnScreenOn(true)
            } else {
                @Suppress("DEPRECATION")
                window.addFlags(
                    WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
                )
            }
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
        
        if (intent.action == Intent.ACTION_VIEW) {
            intent.dataString?.let { url ->
                methodChannel?.invokeMethod("onDeepLink", mapOf("url" to url))
            }
        }
        
        handleIntentData(intent)
        scheduleIntentReset(intent)
    }

    private fun handleIntentData(intent: Intent) {
        val action = intent.action ?: return
        when (action) {
            Intent.ACTION_SEND -> {
                dispatchWhenReady { handleShareIntent(intent) }
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                dispatchWhenReady { handleShareMultipleIntent(intent) }
            }
        }
    }

    private fun handleShareIntent(intent: Intent) {
        val channel = methodChannel ?: return
        val mimeType = intent.type ?: "*/*"

        if (mimeType == "text/plain") {
            val text = intent.getStringExtra(Intent.EXTRA_TEXT)
            if (!text.isNullOrEmpty()) {
                channel.invokeMethod("onShareText", mapOf("text" to text))
            }
            return
        }

        val uri: Uri? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(Intent.EXTRA_STREAM)
        }

        if (uri != null) {
            Thread {
                val path = getRealPathFromUri(uri)
                Handler(Looper.getMainLooper()).post {
                    if (path != null) {
                        channel.invokeMethod(
                            "onShareFiles",
                            mapOf("files" to listOf(mapOf("path" to path, "mime" to mimeType)))
                        )
                    }
                }
            }.start()
        }
    }

    private fun handleShareMultipleIntent(intent: Intent) {
        val channel = methodChannel ?: return
        val mimeType = intent.type ?: "*/*"

        val uris: ArrayList<Uri>? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
        }

        if (!uris.isNullOrEmpty()) {
            Thread {
                val files = uris.mapNotNull { uri ->
                    val path = getRealPathFromUri(uri) ?: return@mapNotNull null
                    mapOf("path" to path, "mime" to mimeType)
                }
                Handler(Looper.getMainLooper()).post {
                    if (files.isNotEmpty()) {
                        channel.invokeMethod("onShareFiles", mapOf("files" to files))
                    }
                }
            }.start()
        }
    }

    private fun dispatchWhenReady(action: () -> Unit) {
        val handler = Handler(Looper.getMainLooper())
        val maxAttempts = 50
        var attempts = 0
        val check = object : Runnable {
            override fun run() {
                if (methodChannel != null) {
                    action()
                } else if (++attempts < maxAttempts) {
                    handler.postDelayed(this, 100)
                }
            }
        }
        handler.post(check)
    }

    private fun getRealPathFromUri(uri: Uri): String? {
        return try {
            if (uri.scheme == "content") {
                val cr = contentResolver
                val mimeType = cr.getType(uri) ?: "application/octet-stream"
                val ext = mimeType.substringAfterLast("/").replace("jpeg", "jpg")
                val tmp = java.io.File(cacheDir, "share_${System.currentTimeMillis()}.$ext")
                cr.openInputStream(uri)?.use { input ->
                    tmp.outputStream().use { output -> input.copyTo(output) }
                }
                tmp.absolutePath
            } else {
                uri.path
            }
        } catch (e: Exception) {
            null
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        
        methodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "getCallPayload" -> {
                    result.success(callPayload)
                    callPayload = null
                }
                "getInitialDeepLink" -> {
                    result.success(initialDeepLink)
                    initialDeepLink = null
                }
                "startCallService" -> {
                    val video = call.argument<Boolean>("video") ?: false
                    val serviceIntent = Intent(this@MainActivity, CallForegroundService::class.java)
                    serviceIntent.putExtra("video", video)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        try {
                            startForegroundService(serviceIntent)
                        } catch (e: Exception) {
                            try { startService(serviceIntent) } catch (e2: Exception) {}
                        }
                    } else {
                        try { startService(serviceIntent) } catch (e: Exception) {}
                    }
                    result.success("OK")
                }
                "stopCallService" -> {
                    val serviceIntent = Intent(this@MainActivity, CallForegroundService::class.java)
                    stopService(serviceIntent)
                    result.success("OK")
                }
                "startTone" -> {
                    // ЖЕСТКО ПРИВЯЗЫВАЕМ АППАРАТНЫЕ КНОПКИ ГРОМКОСТИ К ДИНАМИКУ ТЕЛЕФОНА
                    volumeControlStream = android.media.AudioManager.STREAM_VOICE_CALL
                    
                    val type = call.argument<String>("type")
                    if (type != null) {
                        CallAudioManager.playTone(type, applicationContext)
                    }
                    result.success("OK")
                }
                "stopTone" -> {
                    // ВОЗВРАЩАЕМ КНОПКИ К УПРАВЛЕНИЮ ОБЫЧНЫМИ МЕДИА (МУЗЫКОЙ)
                    volumeControlStream = android.media.AudioManager.USE_DEFAULT_STREAM_TYPE
                    
                    CallAudioManager.stopTone()
                    result.success("OK")
                }
                "resetAudio" -> {
                    // ПРАВИЛЬНЫЙ СБРОС АУДИО (только при полном завершении звонка)
                    try {
                        val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            am.clearCommunicationDevice()
                        }
                        am.mode = AudioManager.MODE_NORMAL
                        CallAudioManager.releaseFocus(applicationContext)
                        am.isSpeakerphoneOn = false
                    } catch (e: Exception) {}
                    result.success("OK")
                }
                "setSpeakerphone" -> {
                    val enable = call.argument<Boolean>("enable") ?: false
                    try {
                        val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
                        am.mode = AudioManager.MODE_IN_COMMUNICATION
                        // Для Android 12+ (API 31+) используем официальный новый API setCommunicationDevice
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            if (enable) {
                                val speaker = am.availableCommunicationDevices.firstOrNull {
                                    it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                                }
                                if (speaker != null) {
                                    am.setCommunicationDevice(speaker)
                                }
                            } else {
                                am.clearCommunicationDevice()
                            }
                        }
                        @Suppress("DEPRECATION")
                        am.isSpeakerphoneOn = enable
                    } catch (e: Exception) {}
                    result.success("OK")
                }
                
                "installPackage" -> {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        val ok = installApkSilently(File(path))
                        result.success(ok)
                    } else {
                        result.error("NO_PATH", "Path is null", null)
                    }
                }
                "isFullScreenIntentGranted" -> {
                    // На Android 14+ (API 34) проверяем реальный системный статус права
                    if (Build.VERSION.SDK_INT >= 34) {
                        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
                        result.success(nm.canUseFullScreenIntent())
                    } else {
                        // На Android 13 и старше это право выдается автоматически при установке из Manifest
                        result.success(true)
                    }
                }
                "showOverLockscreen" -> {
                    requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_SENSOR
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                        setShowWhenLocked(true)
                        setTurnScreenOn(true)
                    } else {
                        @Suppress("DEPRECATION")
                        window.addFlags(
                            WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                            WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
                        )
                    }
                    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    result.success("OK")
                }
                "unlockScreen" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                        try {
                            val keyguardManager = getSystemService(Context.KEYGUARD_SERVICE) as android.app.KeyguardManager
                            keyguardManager.requestDismissKeyguard(this@MainActivity, null)
                        } catch (e: Exception) {}
                    } else {
                        window.addFlags(WindowManager.LayoutParams.FLAG_DISMISS_KEYGUARD)
                    }
                    result.success("OK")
                }
                "clearOverLockscreen" -> {
                    requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                        setShowWhenLocked(false)
                        setTurnScreenOn(false)
                    } else {
                        @Suppress("DEPRECATION")
                        window.clearFlags(
                            WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                            WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
                        )
                    }
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    window.clearFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN)

                    // Принудительно возвращаем системные панели (статус-бар и навигацию)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        window.insetsController?.show(android.view.WindowInsets.Type.systemBars())
                    } else {
                        @Suppress("DEPRECATION")
                        window.decorView.systemUiVisibility = (
                            android.view.View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                            android.view.View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
                            android.view.View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                        )
                    }
                    
                    try {
                        val keyguardManager = getSystemService(Context.KEYGUARD_SERVICE) as android.app.KeyguardManager
                        if (keyguardManager.isKeyguardLocked) {
                            moveTaskToBack(true)
                        }
                    } catch (e: Exception) {}
                    
                    result.success("OK")
                }
                "restoreSystemUI" -> {
                    requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                    window.clearFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        window.insetsController?.show(android.view.WindowInsets.Type.systemBars())
                    } else {
                        @Suppress("DEPRECATION")
                        window.decorView.systemUiVisibility = (
                            android.view.View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                            android.view.View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
                            android.view.View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                        )
                    }
                    result.success("OK")
                }
                "requestOverlayPermission" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        if (!Settings.canDrawOverlays(this@MainActivity)) {
                            val intent = Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName"))
                            startActivityForResult(intent, 1234)
                            result.success(false)
                        } else {
                            result.success(true)
                        }
                    } else {
                        result.success(true)
                    }
                }
                "bringToForeground" -> {
                    val keyguardManager = getSystemService(Context.KEYGUARD_SERVICE) as android.app.KeyguardManager
                    if (!keyguardManager.isKeyguardLocked) {
                        val intent = Intent(this@MainActivity, MainActivity::class.java).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
                        }
                        startActivity(intent)
                    }
                    result.success("OK")
                }
                "enableProximity" -> {
                    if (proximityWakeLock == null) {
                        val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
                        if (powerManager.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)) {
                            proximityWakeLock = powerManager.newWakeLock(
                                PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK,
                                "ArturMessenger:Proximity"
                            )
                        }
                    }
                    if (proximityWakeLock?.isHeld == false) {
                        proximityWakeLock?.acquire()
                    }
                    result.success("OK")
                }
                "disableProximity" -> {
                    if (proximityWakeLock?.isHeld == true) {
                        proximityWakeLock?.release()
                    }
                    result.success("OK")
                }
                else -> result.notImplemented()
            }
        }
    }
}