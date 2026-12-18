package ru.arturnet.mess

import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.media.AudioManager
import android.media.RingtoneManager
import android.media.ToneGenerator
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.provider.Settings
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import org.json.JSONObject

object CallAudioManager {
    var toneGenerator: ToneGenerator? = null
    var ringtone: android.media.Ringtone? = null
    var vibrator: Vibrator? = null
    var toneHandler: Handler? = null
    var toneRunnable: Runnable? = null
    
    var isPlayingOrPending: Boolean = false
    var currentToneType: String? = null

    // Id входящего звонка, для которого сейчас играет рингтон (только тип "incoming").
    @Volatile var incomingCallId: String? = null
    private var incomingStartedAt: Long = 0L
    private var appCtx: Context? = null

    // Звонки, которые уже приняты/отклонены/отменены: повторный пуш "call"
    // с тем же id не должен снова запускать рингтон.
    private val endedCallIds = LinkedHashSet<String>()

    // "Поколение" тона: отложенные Runnable от старого тона не должны трогать новый.
    private var toneEpoch: Int = 0

    private const val PREFS_NAME = "FlutterSharedPreferences"

    private fun writeRingingState(context: Context, callId: String?) {
        try {
            val e = context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit()
            if (callId.isNullOrEmpty()) {
                e.remove("flutter.ringing_call_id")
                e.remove("flutter.ringing_since")
            } else {
                e.putString("flutter.ringing_call_id", callId)
                e.putLong("flutter.ringing_since", System.currentTimeMillis())
            }
            e.apply()
        } catch (ex: Exception) {}
    }

    @Synchronized
    fun markCallEnded(callId: String?) {
        if (callId.isNullOrEmpty()) return
        if (endedCallIds.size > 30) endedCallIds.clear()
        endedCallIds.add(callId)
    }

    // true — рингтон для этого звонка запускать НЕ надо.
    // Правило: звонит только тот, кто успел первым. Все остальные — "занято".
    @Synchronized
    fun shouldIgnoreIncomingCall(context: Context, callId: String): Boolean {
        if (callId.isEmpty()) return false
        val now = System.currentTimeMillis()

        // 1. Этот звонок уже завершён/принят/отклонён
        if (endedCallIds.contains(callId)) return true

        // 2. Уже звонит рингтон: тот же звонок (дубль пуша) или ДРУГОЙ (второй абонент)
        if (isPlayingOrPending && currentToneType == "incoming") {
            val ringingId = incomingCallId
            if (ringingId == callId) return true
            // Это состояние в памяти процесса и уже надёжно чистится через stopTone()
            // (в т.ч. каждые ~400 мс сторожем баннера ниже), поэтому короткое окно —
            // просто доп. подстраховка на маловероятный случай, если оба пути чистки
            // почему-то не сработали: устаревшее значение перестаёт мешать новым звонкам
            // быстро, а не полминуты.
            if (ringingId != null && now - incomingStartedAt < 20_000L) return true
        }

        // 3. Приложение (Dart) прямо сейчас ведёт/принимает ДРУГОЙ звонок
        try {
            val prefs = context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            if (prefs.getBoolean("flutter.is_call_active", false)) {
                val since = (prefs.all["flutter.call_active_since"] as? Number)?.toLong() ?: 0L
                val activeId = prefs.getString("flutter.active_call_id", "") ?: ""
                // CallService (Dart) обновляет call_active_since heartbeat'ом каждые 8 с,
                // пока звонок реально идёт, поэтому короткое окно НЕ обрывает долгий
                // разговор — а вот если Dart-cleanup не успел явно сбросить флаг
                // (гонка/фон/убитый процесс), значение перестаёт обновляться и быстро
                // устаревает само, вместо того чтобы долго "глушить" новый настоящий звонок.
                if (since > 0 && now - since < 20_000L && activeId != callId) {
                    return true
                }
            }
        } catch (e: Exception) {}

        return false
    }

    // Глушит ТОЛЬКО входящий рингтон. Гудки исходящего звонка не трогает.
    // callId — если задан, глушим только рингтон именно этого звонка.
    // minAgeMs — не глушим рингтон, который начал играть совсем недавно
    // (защита от запоздалых событий прошлого звонка).
    // Держим аудиофокус весь звонок: иначе после рингтона музыка возобновляется
    private var focusRequest: android.media.AudioFocusRequest? = null
    private var focusHeld = false

    @Synchronized
    fun holdFocus(context: Context) {
        if (focusHeld) return
        val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val req = android.media.AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                .setAudioAttributes(android.media.AudioAttributes.Builder()
                    .setUsage(android.media.AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SPEECH).build())
                .setOnAudioFocusChangeListener { }
                .build()
            focusRequest = req
            am.requestAudioFocus(req)
        } else {
            @Suppress("DEPRECATION")
            am.requestAudioFocus(null, AudioManager.STREAM_VOICE_CALL, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
        }
        focusHeld = true
    }

    @Synchronized
    fun releaseFocus(context: Context) {
        if (!focusHeld) return
        val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focusRequest?.let { am.abandonAudioFocusRequest(it) }
        } else {
            @Suppress("DEPRECATION")
            am.abandonAudioFocus(null)
        }
        focusRequest = null
        focusHeld = false
    }

    fun releaseFocusFor(context: Context, callId: String) {
        if (callId.isNotEmpty() && callId == incomingCallId) releaseFocus(context)
    }

    @Synchronized
    fun stopIncomingRingtone(callId: String? = null, minAgeMs: Long = 0L) {
        if (currentToneType != "incoming") return
        if (!callId.isNullOrEmpty() && incomingCallId != null && incomingCallId != callId) return
        if (minAgeMs > 0 && System.currentTimeMillis() - incomingStartedAt < minAgeMs) return
        stopTone()
    }

    private fun releaseToneGenerator() {
        val tg = toneGenerator
        toneGenerator = null
        try { tg?.stopTone() } catch (e: Exception) {}
        try { tg?.release() } catch (e: Exception) {}
    }

    // ИСПРАВЛЕНИЕ: Создаем ToneGenerator ОДИН раз за звонок, а не пересоздаем каждую секунду!
    // Это предотвращает исчерпание AudioTrack в Android AudioFlinger при быстром сбросе/перезвоне.
    private fun getOrCreateToneGenerator(): ToneGenerator? {
        if (toneGenerator == null) {
            try {
                val am = appCtx?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                if (am != null && am.mode == AudioManager.MODE_NORMAL) {
                    am.mode = AudioManager.MODE_IN_COMMUNICATION
                }
                toneGenerator = ToneGenerator(AudioManager.STREAM_VOICE_CALL, 100)
            } catch (e: Exception) {
                // Страховочный вариант: если голосовой поток заблокирован, играем через медиа
                try {
                    toneGenerator = ToneGenerator(AudioManager.STREAM_MUSIC, 100)
                } catch (e2: Exception) {
                    toneGenerator = null
                }
            }
        }
        return toneGenerator
    }

    private fun playPulse(toneType: Int, durationMs: Int) {
        try {
            val tg = getOrCreateToneGenerator()
            tg?.startTone(toneType, durationMs)
        } catch (e: Exception) {
            releaseToneGenerator()
        }
    }

    private fun startPulseLoop(epoch: Int, toneType: Int, durationMs: Int, periodMs: Long) {
        val handler = Handler(Looper.getMainLooper())
        toneHandler = handler
        val runnable = object : Runnable {
            override fun run() {
                synchronized(CallAudioManager) {
                    if (epoch != toneEpoch) return
                    playPulse(toneType, durationMs)
                }
                handler.postDelayed(this, periodMs)
            }
        }
        toneRunnable = runnable
        handler.post(runnable)
    }

    // "Сторож": следит за системным уведомлением о звонке (id 888888) и
    // глушит рингтон СРАЗУ, как только оно исчезает — неважно, по какой
    // причине (нажали "Отклонить"/"Принять" или смахнули). Работает
    // полностью нативно, без Flutter/MethodChannel/изолятов, поэтому
    // не зависит от того, жив ли Dart-движок приложения.
    private var notifWatchdogHandler: Handler? = null
    private var notifWatchdogRunnable: Runnable? = null

    private fun startNotificationWatchdog(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val notificationManager = context.applicationContext
            .getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        notifWatchdogHandler?.removeCallbacksAndMessages(null)
        notifWatchdogHandler = Handler(Looper.getMainLooper())

                var everSeenActive = false
        notifWatchdogRunnable = object : Runnable {
            override fun run() {
                try {
                    val stillActive = notificationManager.activeNotifications.any { it.id == 888888 }
                    if (stillActive) {
                        everSeenActive = true
                        // Баннер входящего звонка реально ещё виден — обновляем "с какого
                        // момента звоним" в prefs. Если по какой-то причине звонок всё же
                        // закончится в обход stopTone() (крайний редкий случай), значение
                        // просто перестанет обновляться и само устареет в течение
                        // нескольких секунд, а не будет много секунд ошибочно считать
                        // следующий НАСТОЯЩИЙ звонок "вторым одновременным".
                        if (currentToneType == "incoming") writeRingingState(context, incomingCallId)
                    } else if (everSeenActive && !MainActivity.isVisible) {
                        // Уведомление пропало, а приложение при этом НЕ на
                        // экране — значит, его скрыли снаружи (отклонили/
                        // свайпнули), а не сам экран звонка. Глушим тон.
                        // Если же приложение видно (открылся CallScreen),
                        // сам экран звонка прячет баннер по дизайну — тон
                        // должен продолжать играть, пока не решат в самом
                        // приложении (это уже надёжно делает Dart-код).
                        stopTone()
                        return
                    }
                } catch (e: Exception) {}
                notifWatchdogHandler?.postDelayed(this, 400)
            }
        }
        notifWatchdogHandler?.postDelayed(notifWatchdogRunnable!!, 400)
    }

    @Synchronized
    fun playTone(type: String, context: Context, callId: String? = null) {
        stopTone()
        appCtx = context.applicationContext // ИСПРАВЛЕНИЕ: Контекст сохраняем ВСЕГДА, в том числе для исходящих!
        isPlayingOrPending = true
        currentToneType = type
        if (type != "end") holdFocus(context.applicationContext)
        val epoch = toneEpoch
        when (type) {
            "requesting" -> startPulseLoop(epoch, ToneGenerator.TONE_SUP_RINGTONE, 100, 1000L)
            "reconnect" -> startPulseLoop(epoch, ToneGenerator.TONE_SUP_ERROR, 200, 1000L)
            "ringing" -> startPulseLoop(epoch, ToneGenerator.TONE_SUP_RINGTONE, 1000, 4000L)
            "end" -> {
                playPulse(ToneGenerator.TONE_PROP_PROMPT, 600)
                val endHandler = Handler(Looper.getMainLooper())
                toneHandler = endHandler
                // Освобождаем генератор после тона, но только если за это время не начался новый
                endHandler.postDelayed({
                    synchronized(CallAudioManager) {
                        if (epoch == toneEpoch) releaseToneGenerator()
                    }
                }, 900L)
            }
            "incoming" -> {
                incomingCallId = callId
                incomingStartedAt = System.currentTimeMillis()
                appCtx = context.applicationContext
                // Пишем "кто сейчас звонит" в общие prefs: Dart-часть (фоновый изолят
                // и WebSocket) по этому id понимает, что второй входящий надо
                // сразу отбить "занято".
                writeRingingState(context, callId)
                val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                val ringerMode = audioManager.ringerMode

                if (ringerMode == AudioManager.RINGER_MODE_NORMAL) {
                    try {
                        var uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                        if (uri == null) {
                            uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
                        }
                        ringtone = RingtoneManager.getRingtone(context.applicationContext, uri)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                            val attr = android.media.AudioAttributes.Builder()
                                .setUsage(android.media.AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SONIFICATION)
                                .build()
                            ringtone?.audioAttributes = attr
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            ringtone?.isLooping = true
                        }
                        ringtone?.play()
                    } catch (e: Exception) {
                        try {
                            toneGenerator = ToneGenerator(AudioManager.STREAM_RING, 100)
                            toneHandler = Handler(Looper.getMainLooper())
                            toneRunnable = object : Runnable {
                                override fun run() {
                                    toneGenerator?.startTone(ToneGenerator.TONE_CDMA_NETWORK_USA_RINGBACK, 2000)
                                    toneHandler?.postDelayed(this, 4000)
                                }
                            }
                            toneHandler?.post(toneRunnable!!)
                        } catch (ex: Exception) {}
                    }
                }

                if (ringerMode != AudioManager.RINGER_MODE_SILENT) {
                    try {
                        vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            val vibratorManager = context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager
                            vibratorManager.defaultVibrator
                        } else {
                            @Suppress("DEPRECATION")
                            context.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
                        }

                        val pattern = longArrayOf(0, 1000, 1000)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            val attr = android.media.AudioAttributes.Builder()
                                .setUsage(android.media.AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SONIFICATION)
                                .build()
                            vibrator?.vibrate(VibrationEffect.createWaveform(pattern, 0), attr)
                        } else {
                            @Suppress("DEPRECATION")
                            vibrator?.vibrate(pattern, 0)
                        }
                                        } catch (e: Exception) {}
                }

                startNotificationWatchdog(context)
            }
        }
    }

    @Synchronized
    fun stopTone() {
        // Останавливаем входящий рингтон — запоминаем, что этот звонок закончен,
        // чтобы повторный пуш с тем же id не запустил его снова
        if (currentToneType == "incoming") {
            markCallEnded(incomingCallId)
            appCtx?.let { writeRingingState(it, null) }
        }
        incomingCallId = null

        isPlayingOrPending = false
        currentToneType = null
        toneEpoch++

        notifWatchdogHandler?.removeCallbacksAndMessages(null)
        notifWatchdogHandler = null
        notifWatchdogRunnable = null

        toneHandler?.removeCallbacksAndMessages(null)
        toneHandler = null
        toneRunnable = null
        releaseToneGenerator()

        try {
            ringtone?.stop()
        } catch (e: Exception) {}
        ringtone = null

        try {
            vibrator?.cancel()
        } catch (e: Exception) {}
        vibrator = null
    }
}

class MessagingService : FirebaseMessagingService() {
    private var prefsListener: SharedPreferences.OnSharedPreferenceChangeListener? = null

    override fun onCreate() {
        super.onCreate()
        val prefs = applicationContext.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        prefsListener = SharedPreferences.OnSharedPreferenceChangeListener { sharedPreferences, key ->
            if (key == "flutter.is_call_active") {
                val isActive = sharedPreferences.getBoolean(key, false)
                // Глушим только входящий рингтон и только если он играет не первые 1.5 с:
                // поздняя запись is_call_active=false от ПРОШЛОГО звонка не должна
                // убивать ни гудок нового исходящего, ни рингтон нового входящего
                if (!isActive) CallAudioManager.stopIncomingRingtone(null, 1500L)
            }
        }
        prefs.registerOnSharedPreferenceChangeListener(prefsListener)
    }

    override fun onDestroy() {
        super.onDestroy()
        val prefs = applicationContext.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        prefs.unregisterOnSharedPreferenceChangeListener(prefsListener)
    }

    override fun onMessageReceived(remoteMessage: RemoteMessage) {
        super.onMessageReceived(remoteMessage)

        val data = remoteMessage.data
        val type = data["type"]

        if (type == "call") {
            // Уже идёт/звонит другой звонок (или этот уже принят/отклонён) —
            // НЕ играем рингтон, не будим экран и не открываем Activity.
            // Звонит только тот, кто успел первым; второму "Занято" сразу отправляет
            // Dart-часть (по WebSocket или из фонового изолята).
            val pushCallId = data["call_id"] ?: ""
            if (CallAudioManager.shouldIgnoreIncomingCall(applicationContext, pushCallId)) {
                return
            }

            // Принудительно будим экран
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            @Suppress("DEPRECATION")
            val wakeLock = powerManager.newWakeLock(
                PowerManager.FULL_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP or PowerManager.ON_AFTER_RELEASE,
                "ArturMessenger:IncomingCallWakeLock"
            )
            wakeLock.acquire(3000)

            // Запускаем рингтон моментально
            CallAudioManager.playTone("incoming", applicationContext, pushCallId)

            val keyguardManager = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
            val isScreenAwake = powerManager.isInteractive
            val isLocked = keyguardManager.isKeyguardLocked

            val prefs = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            val isFullscreenAllowed = prefs.getBoolean("flutter.opt_fullscreen", false)

            if (!isScreenAwake || isLocked || isFullscreenAllowed) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    if (Settings.canDrawOverlays(this) || !isScreenAwake || isLocked) {
                        launchMainActivity(data)
                    }
                } else {
                    launchMainActivity(data)
                }
            }
        } else if (type == "call_end") {
            // Пуш может быть про ДРУГОЙ звонок — гудки текущего не трогаем,
            // глушим только рингтон именно этого звонка
            val endedId = data["call_id"] ?: ""
            CallAudioManager.markCallEnded(endedId)
            CallAudioManager.releaseFocusFor(applicationContext, endedId)
            CallAudioManager.stopIncomingRingtone(endedId)

            // Записываем отмену звонка в общие prefs. Нативная часть всегда получает этот
            // push, даже если Dart-слушателей FCM ещё/уже нет (холодный старт, подвисший
            // изолят, WebSocket «полуоткрыт»). Dart-сторона (CallService) по этому флагу
            // каждые ~3 с и при возврате в приложение понимает, что звонок уже закончен.
            if (endedId.isNotEmpty()) {
                try {
                    applicationContext
                        .getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                        .edit()
                        .putBoolean("flutter.cancelled_call_$endedId", true)
                        .apply()
                } catch (e: Exception) {}
            }
        }
    }

    private fun launchMainActivity(data: Map<String, String>) {
        try {
            val intent = Intent(this, MainActivity::class.java).apply {
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
                )
                val json = JSONObject(data as Map<*, *>).toString()
                putExtra("payload", "incoming_call:$json")
            }
            startActivity(intent)
        } catch (e: Exception) {
            e.printStackTrace()
        }
    }
}