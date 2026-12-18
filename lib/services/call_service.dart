import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../main.dart' show flutterLocalNotificationsPlugin, pushCallScreenIfNeeded;
import '../utils/constants.dart';
import '../services/db_service.dart';
import '../models/chat.dart';
import '../utils/globals.dart';
import '../widgets/audio_player_widget.dart';
import 'package:path_provider/path_provider.dart';
import '../services/media_sync_service.dart';
import '../utils/api_client.dart';
import 'package:provider/provider.dart';

enum CallStatus { idle, requesting, ringing, connected, reconnecting, missed }

class CallService extends ChangeNotifier {
  static const _tag = '[CallService]';
  static const _systemChannel = MethodChannel('ru.arturnet.mess/system');

  CallStatus status = CallStatus.idle;
  String? callId;
  String? caller;
  String? callerName;
  String? target;
  bool isIncoming = false;
  bool hasVideo = false;
  bool isIceConnected = false;

  bool micMuted = false;
  bool camMuted = false;
  bool speakerOn = false;
  bool remoteCamMuted = false;
  bool swapped = false;

  String quality = 'HD';
  String face = 'user';
  bool screenShare = false;

  RTCVideoRenderer localRenderer = RTCVideoRenderer();
  RTCVideoRenderer remoteRenderer = RTCVideoRenderer();

  Map<String, dynamic>? offerData;
  Function(Map<String, dynamic>)? _wsSend;
  String _authToken = '';
  String _myUsername = '';

  RTCPeerConnection? _pc;
  MediaStream? _localStream;
  RTCSessionDescription? _localOffer;

  List<Map<String, dynamic>>? _rtcConfig;
  Future<List<Map<String, dynamic>>>? _rtcConfigFuture;
  final List<RTCIceCandidate> _pendingCandidates = [];
  final Set<String> _processedCandidateKeys = {};
  final List<RTCIceCandidate> _localIceCandidates = [];
  final Set<String> _finishedCalls = {};

  bool _renderersInitialized = false;
  bool get isRenderersInitialized => _renderersInitialized;

  MediaRecorder? _recorder;
  String? _recordPath;
  bool _isRecording = false;

  Timer? _offerRetryTimer;
  Timer? _pingTimer;
  Timer? _reconnTmr;
  Timer? _iceFailTimer;
  Timer? _callTimeoutTimer;
  Timer? _mediaCheckTimer;
  Timer? _iceTimeoutTimer;
  Timer? _callKeepAliveTimer;
  Timer? _endWatchdogTimer;
  DateTime? _unhealthySince;
  // true, если пользователь сам нажал «Принять» (ответил) на входящий.
  bool _userAccepted = false;
  int retryN = 0;

  bool _isAcceptPending = false;
  bool _isRemoteDescriptionSet = false;
  int callKey = 0;
  bool _callActionInProgress = false;
  DateTime? _lastOfferSentTime;
  DateTime? _connectedAt;
  bool _requestedIceRestart = false;

  DateTime? get connectedAt => _connectedAt;

  int _lastTxBytes = 0;
  int _lastRxBytes = 0;
  String _lastRemoteIp = '';
  String _lastLocalIp = '';
  String _lastConnType = '';

  bool get isActionInProgress => _callActionInProgress;
  bool get isReadyToAccept => offerData != null;
  bool get isAcceptPending => _isAcceptPending;

  bool get isConnecting => false;

  Future<void> _uploadCallRecord(String? path, String? cid, String role) async {
    if (path == null || cid == null) return;
    final file = File(path);
    if (!await file.exists()) return;

    // Сразу добавляем в оффлайн-очередь
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList('pending_call_records') ?? [];
    final data = jsonEncode({'call_id': cid, 'role': role, 'path': path});
    if (!list.contains(data)) {
      list.add(data);
      await prefs.setStringList('pending_call_records', list); // <-- ИСПРАВЛЕНИЕ ЗДЕСЬ
    }
    
    // Пытаемся выгрузить
    processPendingCallRecords();
  }

  bool _isProcessingRecords = false;
  
  Future<void> processPendingCallRecords() async {
    if (_isProcessingRecords) return;
    _isProcessingRecords = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList('pending_call_records') ?? [];
      if (list.isEmpty) return;

      final ctx = navigatorKey.currentContext;
      if (ctx == null) return;
      final mediaSync = ctx.read<MediaSyncService>();
      
      List<String> newList = List.from(list);

      for (final item in list) {
        try {
          final map = jsonDecode(item);
          final file = File(map['path']);
          if (!await file.exists()) {
            newList.remove(item); // Файла нет физически, удаляем из очереди
            continue;
          }
          
          final url = await mediaSync.uploadFile(file);
          if (url != null) {
            final res = await ApiClient().dio.post(
              '/api/calls/link_audio',
              data: {'call_id': map['call_id'], 'role': map['role'], 'url': url}
            );
            if (res.statusCode == 200 || res.statusCode == 201) {
              try { await file.delete(); } catch (_) {} // Успешно привязали, удаляем локально
              newList.remove(item);
            }
          }
        } catch (e) {
          debugPrint('Pending call record upload error: $e');
          // Если ошибка (нет сети), оставляем в очереди до следующего раза
        }
      }
      await prefs.setStringList('pending_call_records', newList); // <-- ИСПРАВЛЕНИЕ ЗДЕСЬ
    } finally {
      _isProcessingRecords = false;
    }
  }
  Future<void> init() async {
    if (!_renderersInitialized) {
      localRenderer = RTCVideoRenderer();
      remoteRenderer = RTCVideoRenderer();
      await localRenderer.initialize();
      await remoteRenderer.initialize();
      _renderersInitialized = true;
      notifyListeners();

      // Очистка накопившегося мусора: удаляем флаги отмененных звонков старше 24 часов
      try {
        final prefs = await SharedPreferences.getInstance();
        final keys = prefs.getKeys().where((k) => k.startsWith('cancelled_call_')).toList();
        final now = DateTime.now().millisecondsSinceEpoch;
        for (final key in keys) {
          final idStr = key.replaceFirst('cancelled_call_', '');
          final timestamp = int.tryParse(idStr);
          // 86400000 мс = 24 часа. Удаляем старые записи или те, которые не удалось распарсить
          if (timestamp == null || (now - timestamp > 86400000)) {
            await prefs.remove(key);
          }
        }
      } catch (e) {
        debugPrint('$_tag Cleanup old cancelled calls error: $e');
      }
    }
  }

  void setAuthToken(String token) {
    if (token.isNotEmpty) _authToken = token;
  }

  void setMyUsername(String username) {
    if (username.isNotEmpty) _myUsername = username;
  }

  // Пока звонок реально идёт (или звонит), раз в 8 секунд обновляет
  // call_active_since в prefs. Это единственный надёжный признак для
  // нативного/фонового кода, что "занято" — НЕ устарело: обычный долгий
  // разговор (дольше окна проверки) не должен считаться устаревшим, а если
  // heartbeat перестал обновляться (звонок реально завершился, но по какой-то
  // причине cleanup не успел явно сбросить флаг — гонка, фон, убитый процесс),
  // флаг сам "протухает" в течение ~20 секунд вместо того, чтобы много секунд
  // ошибочно считать любой НОВЫЙ звонок "вторым одновременным" и молча слать
  // его сразу в "Пропущенные", ни разу не позвонив.
  Timer? _activeHeartbeatTimer;

  void _startActiveHeartbeat() {
    _activeHeartbeatTimer?.cancel();
    _activeHeartbeatTimer = Timer.periodic(const Duration(seconds: 8), (_) {
      if (status == CallStatus.idle) {
        _activeHeartbeatTimer?.cancel();
        _activeHeartbeatTimer = null;
        return;
      }
      SharedPreferences.getInstance().then((p) {
        p.setInt('call_active_since', DateTime.now().millisecondsSinceEpoch);
      });
    });
  }

  void _markCallActive([String? id]) {
    SharedPreferences.getInstance().then((p) {
      p.setBool('is_call_active', true);
      p.setInt('call_active_since', DateTime.now().millisecondsSinceEpoch);
      // Нативный MessagingService по этому id понимает, что ИДЁТ ДРУГОЙ звонок,
      // и не включает рингтон для второго входящего.
      if (id != null && id.isNotEmpty) p.setString('active_call_id', id);
    });
    _startActiveHeartbeat();
    _startEndWatchdog();
    _callKeepAliveTimer?.cancel();
    _callKeepAliveTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (status != CallStatus.idle) {
        SharedPreferences.getInstance().then((p) {
          p.setInt('call_active_since', DateTime.now().millisecondsSinceEpoch);
        });
      } else {
        _callKeepAliveTimer?.cancel();
      }
    });
  }

  // Максимум, сколько звонок может непрерывно висеть в «нездоровом» состоянии
  // (Переподключение / Установка медиа / Соединение после ответа), прежде чем
  // мы его принудительно завершим.
  static const Duration _maxUnhealthy = Duration(seconds: 75);

  bool get _isUnhealthyState =>
      !_callActionInProgress &&
      (status == CallStatus.reconnecting ||
          (status == CallStatus.connected && !isIceConnected) ||
          (status == CallStatus.requesting && isIncoming && _userAccepted));

  // Сторож звонка. Работает ВСЁ время, пока звонок не idle, и закрывает два сценария,
  // из-за которых звонок мог «зависнуть» насовсем:
  //  1) call_end не дошёл до Dart (WebSocket «полуоткрыт», FCM-слушателя ещё нет,
  //     изолят спал), зато нативный MessagingService / фоновый изолят / onMessage
  //     успели записать флаг cancelled_call_<id> в SharedPreferences;
  //  2) связь/медиа не восстановились и ни один таймер ICE не довёл дело до конца.
  void _startEndWatchdog() {
    _endWatchdogTimer?.cancel();
    _endWatchdogTimer = Timer.periodic(const Duration(seconds: 3), (t) async {
      if (status == CallStatus.idle) {
        t.cancel();
        _endWatchdogTimer = null;
        _unhealthySince = null;
        return;
      }

      if (_isUnhealthyState) {
        _unhealthySince ??= DateTime.now();
        if (DateTime.now().difference(_unhealthySince!) > _maxUnhealthy) {
          debugPrint('$_tag Watchdog: звонок завис в состоянии $status, завершаем');
          _unhealthySince = null;
          _endWithBusyTone();
          return;
        }
      } else {
        _unhealthySince = null;
      }

      await _endIfCancelledFlagSet();
    });
  }

  Future<void> _endIfCancelledFlagSet() async {
    final id = callId;
    if (id == null || id.isEmpty || status == CallStatus.idle) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (callId == id && status != CallStatus.idle && prefs.getBool('cancelled_call_$id') == true) {
        debugPrint('$_tag Звонок $id уже отменён (флаг cancelled_call), завершаем');
        handleCallEnd({'call_id': id, 'reason': 'already_ended'});
      }
    } catch (_) {}
  }

  /// Публичная проверка при возврате в приложение: если пока мы были в фоне
  /// звонок закончился (push/нативная часть записали флаг), не показываем
  /// «зависший» экран звонка, а сразу его закрываем.
  Future<void> verifyCallStillAlive() async {
    if (status == CallStatus.idle || status == CallStatus.missed) return;
    await _endIfCancelledFlagSet();
  }

  void _startIncomingCallTimeout() {
    _callTimeoutTimer?.cancel();
    _callTimeoutTimer = Timer(const Duration(seconds: 45), () {
      if (status == CallStatus.ringing || status == CallStatus.requesting) {
        debugPrint('$_tag Incoming call timeout - no response or caller hung up');
        if (isIncoming) _showMissedCallNotification();
        _cleanup();
      }
    });
  }

  void _startOfferRequestPing() {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 2), (timer) async {
      if (status == CallStatus.requesting || status == CallStatus.ringing) {
        if (callId != null) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          if (prefs.getBool('cancelled_call_$callId') == true) {
            handleCallEnd({'call_id': callId, 'reason': 'already_ended'});
            return;
          }
        }
        
        if (offerData == null && _wsSend != null && caller != null) {
          _wsSend!({'type': 'call_ping', 'target': caller});
        }
      } else {
        _pingTimer?.cancel();
      }
    });
  }

  DateTime? _rtcConfigAt;

  Future<List<Map<String, dynamic>>> _getIceServers(String token) {
    if (_rtcConfig != null) {
      final at = _rtcConfigAt;
      // TURN-учётки временные: кэш в памяти живёт не вечно
      if (at != null && DateTime.now().difference(at) < const Duration(minutes: 20)) {
        return Future.value(_rtcConfig!);
      }
      _rtcConfig = null;
      _rtcConfigFuture = null;
    }
    return _rtcConfigFuture ??= _fetchIceServers(token);
  }

  Future<List<Map<String, dynamic>>> _fetchIceServers(String token) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final resp = await http.get(
        Uri.parse('${AppConstants.baseUrl}/api/rtc_config'),
        headers: {'Authorization': 'Bearer $token'},
      ).timeout(const Duration(seconds: 3));
      if (resp.statusCode == 200) {
        final parsed = jsonDecode(resp.body) as List;
        _rtcConfig = parsed.cast<Map<String, dynamic>>();
        _rtcConfigAt = DateTime.now();
        await prefs.setString('rtc_config_cache', resp.body);
        return _rtcConfig!;
      }
    } catch (_) {
    } finally {
      if (_rtcConfig == null) _rtcConfigFuture = null;
    }
    
    final cached = prefs.getString('rtc_config_cache');
    if (cached != null) {
      final parsed = jsonDecode(cached) as List;
      return parsed.cast<Map<String, dynamic>>();
    }

    return [{'urls': 'stun:stun.l.google.com:19302'}];
  }

  Future<void> _resolveCallerName(Map<String, dynamic> data) async {
    final s = data['sender'] as String? ?? '';
    String n = data['nickname'] ?? '';
    String d = data['display_name'] ?? '';

    if (n.isEmpty && d.isEmpty) {
      try {
        final chats = await DbService().getChats();
        final chat = chats.firstWhere(
          (c) => c.contact.toLowerCase() == s.toLowerCase(),
          orElse: () => Chat(contact: s),
        );
        n = chat.nickname;
        d = chat.displayName;
      } catch (_) {}
    }

    callerName = n.isNotEmpty ? n : (d.isNotEmpty ? d : s);
    notifyListeners();
  }

  void _showMissedCallNotification() {
    if (caller == null) return;
    const androidDetails = AndroidNotificationDetails(
      'missed_call_channel',
      'Пропущенные вызовы',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
      color: Color(0xFFF44336),
    );
    flutterLocalNotificationsPlugin.show(
      caller.hashCode,
      callerName ?? caller,
      'Пропущенный вызов',
      const NotificationDetails(android: androidDetails),
      payload: 'chat:$caller',
    );
  }

  // Гасит рингтон, баннер и lockscreen ТОЛЬКО если речь о текущем звонке
  // (или сейчас звонка нет вообще). Устаревший/отменённый ДРУГОЙ звонок
  // не должен глушить гудки и баннер того звонка, который идёт прямо сейчас.
  void _dismissIncomingUiFor(String staleCallId) {
    if (status != CallStatus.idle && callId != null && callId != staleCallId) return;
    try { _systemChannel.invokeMethod('stopTone'); } catch (_) {}
    flutterLocalNotificationsPlugin.cancel(888888);
    try { _systemChannel.invokeMethod('clearOverLockscreen'); } catch (_) {}
  }

  // Прямо сейчас (нативно) звонит рингтон ДРУГОГО входящего звонка?
  // Правило: звонит только тот, кто успел первым, остальным — сразу "занято".
  bool _isOtherCallRinging(SharedPreferences prefs, String newCallId) {
    if (newCallId.isEmpty) return false;
    final ringingId = prefs.getString('ringing_call_id') ?? '';
    if (ringingId.isEmpty || ringingId == newCallId) return false;
    final since = prefs.getInt('ringing_since') ?? 0;
    // Живой рингтон обновляет ringing_since вместе с пульсом звонка (см. Kotlin),
    // поэтому короткое окно достаточно и не даёт устаревшему значению долго мешать.
    return since > 0 && DateTime.now().millisecondsSinceEpoch - since < 20000;
  }

  final Set<String> _busyNotifiedCalls = {};

  // У нас уже идёт/звонит другой звонок: отбиваем второго абонента ("занято")
  // и показываем уведомление о пропущенном. Рингтон и баннер ТЕКУЩЕГО звонка не трогаем.
  void _rejectBusyIncoming(Map<String, dynamic> data, Function(Map<String, dynamic>) wsSend) {
    final id = data['call_id']?.toString() ?? '';
    final sender = data['sender']?.toString() ?? '';

    // "Занято" шлём на каждый ретрай оффера (вдруг предыдущее не дошло)
    wsSend({'type': 'call_end', 'target': data['sender'], 'call_id': id, 'reason': 'busy'});

    if (sender.isEmpty) return;
    // А уведомление о пропущенном — один раз на звонок
    if (id.isNotEmpty) {
      if (!_busyNotifiedCalls.add(id)) return;
      if (_busyNotifiedCalls.length > 50) {
        _busyNotifiedCalls.clear();
        _busyNotifiedCalls.add(id);
      }
    }
    _showMissedCallNotificationFor(sender, data);
  }

  // Публичный вход для главного изолята: вызывается из main.dart, когда во время
  // уже идущего/звонящего вызова приходит пуш о ВТОРОМ входящем (см. пункт
  // 'send_busy_reject' в _callActionPort). Второму абоненту "занято" отправляет
  // main.dart через уже подключённый WsService — здесь только уведомление
  // о пропущенном, с той же защитой от дублей, что и в _rejectBusyIncoming.
  void notifyMissedCallFromPush(Map<String, dynamic> data) {
    final sender = data['sender']?.toString() ?? '';
    if (sender.isEmpty) return;
    final id = data['call_id']?.toString() ?? '';
    if (id.isNotEmpty) {
      if (!_busyNotifiedCalls.add(id)) return;
      if (_busyNotifiedCalls.length > 50) {
        _busyNotifiedCalls.clear();
        _busyNotifiedCalls.add(id);
      }
    }
    _showMissedCallNotificationFor(sender, data);
  }

  Future<void> _showMissedCallNotificationFor(String sender, Map<String, dynamic> data) async {
    String n = data['nickname']?.toString() ?? '';
    String d = data['display_name']?.toString() ?? '';
    if (n.isEmpty && d.isEmpty) {
      try {
        final chats = await DbService().getChats();
        final chat = chats.firstWhere(
          (c) => c.contact.toLowerCase() == sender.toLowerCase(),
          orElse: () => Chat(contact: sender),
        );
        n = chat.nickname;
        d = chat.displayName;
      } catch (_) {}
    }
    final title = n.isNotEmpty ? n : (d.isNotEmpty ? d : sender);

    const androidDetails = AndroidNotificationDetails(
      'missed_call_channel',
      'Пропущенные вызовы',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
      color: Color(0xFFF44336),
    );
    flutterLocalNotificationsPlugin.show(
      sender.hashCode.abs(),
      title,
      'Пропущенный вызов',
      const NotificationDetails(android: androidDetails),
      payload: 'chat:$sender',
    );
  }

  void _startMediaCheck() {
    _mediaCheckTimer?.cancel();
    int zerosCount = 0;
    double lastBytes = 0;

    _mediaCheckTimer = Timer.periodic(const Duration(seconds: 2), (timer) async {
      if (status != CallStatus.connected || _pc == null) {
        timer.cancel();
        return;
      }
      try {
        final stats = await _pc!.getStats();
        double totalBytesReceived = 0;
        bool hasInbound = false;

        int tx = 0;
        int rx = 0;
        String remoteIp = '';
        String connType = '';

        for (var stat in stats) {
          if (stat.type == 'inbound-rtp') {
            hasInbound = true;
            final bytes = stat.values['bytesReceived'];
            if (bytes != null) totalBytesReceived += (bytes is num) ? bytes.toDouble() : double.tryParse(bytes.toString()) ?? 0;
          }
        }

        dynamic activePair;
        for (var stat in stats) {
          if (stat.type == 'candidate-pair' && (stat.values['state'] == 'succeeded' || stat.values['nominated'] == true)) {
            activePair = stat; break;
          }
        }

        for (var t in stats) {
          if (t.type != 'transport') continue;
          for (var p in stats) {
            if (p.id == t.values['selectedCandidatePairId']) activePair = p;
          }
        }
        tx = (activePair.values['bytesSent'] is num) ? (activePair.values['bytesSent'] as num).toInt() : int.tryParse(activePair.values['bytesSent']?.toString() ?? '0') ?? 0;
        rx = (activePair.values['bytesReceived'] is num) ? (activePair.values['bytesReceived'] as num).toInt() : int.tryParse(activePair.values['bytesReceived']?.toString() ?? '0') ?? 0;

        final localId = activePair.values['localCandidateId'];
        final remoteId = activePair.values['remoteCandidateId'];

        dynamic localCand; dynamic remoteCand;
        for (var stat in stats) {
          if (stat.id == localId) localCand = stat;
          if (stat.id == remoteId) remoteCand = stat;
        }

        final localRelay = localCand.values['candidateType'] == 'relay';
        final remoteRelay = remoteCand.values['candidateType'] == 'relay';
        String ipOf(c) => (c?.values['address'] ?? c?.values['ip'] ?? '').toString();
        remoteIp = remoteRelay ? 'через TURN' : ipOf(remoteCand);
        var own = localCand;
        if (localRelay) {
          own = null;
          for (var c in stats) {
            if (c.type == 'local-candidate' && c.values['candidateType'] == 'srflx') own = c;
          }
        }
        _lastLocalIp = ipOf(own).isEmpty ? 'скрыт' : ipOf(own);
        connType = localRelay || remoteRelay ? 'TURN' : 'DIRECT';

        if (tx > _lastTxBytes || rx > _lastRxBytes) {
          final diffTx = tx > _lastTxBytes ? tx - _lastTxBytes : 0;
          final diffRx = rx > _lastRxBytes ? rx - _lastRxBytes : 0;
          _lastTxBytes = tx; _lastRxBytes = rx;

          SharedPreferences.getInstance().then((p) {
            p.setInt('p2p_tx_bytes', (p.getInt('p2p_tx_bytes') ?? 0) + diffTx);
            p.setInt('p2p_rx_bytes', (p.getInt('p2p_rx_bytes') ?? 0) + diffRx);
          });
        }

        if (remoteIp.isNotEmpty) _lastRemoteIp = remoteIp;
        if (connType.isNotEmpty) _lastConnType = connType;

        if (!hasInbound || totalBytesReceived <= lastBytes) {
          zerosCount++;
        } else {
          zerosCount = 0;
        }
        lastBytes = totalBytesReceived;

        if (zerosCount >= 10) {
          debugPrint('$_tag Watchdog: No media flowing.');
          zerosCount = 0;
        }
      } catch (e) {
        debugPrint('$_tag _mediaCheckTimer error: $e');
      }
    });
  }

  void _startIceTimeout() {
    _iceTimeoutTimer?.cancel();
    // ИСПРАВЛЕНИЕ: Сокращаем таймаут с 15 до 6 секунд, чтобы звонок не висел вечно
    _iceTimeoutTimer = Timer(const Duration(seconds: 6), () {
      if ((status == CallStatus.connected || status == CallStatus.reconnecting) && !isIceConnected) {
        retryN++;
        if (retryN > 3) {
          debugPrint('$_tag ICE totally failed, ending call');
          _endWithBusyTone();
        } else {
          debugPrint('$_tag ICE timeout, restarting RTC');
          restartRTC();
        }
      }
    });
  }

  Future<void> startCall({
    required String contactUsername,
    required bool video,
    required String token,
    required Function(Map<String, dynamic>) wsSend,
  }) async {
    // Если прошлый звонок ещё дочищается (_cleanup асинхронный) — ждём его конца,
    // иначе "хвост" уборки сотрёт микрофон/PeerConnection/гудок уже нового звонка.
    final pendingCleanup = _cleanupCompleter?.future;
    if (pendingCleanup != null) await pendingCleanup;

    if (status != CallStatus.idle || _callActionInProgress) return;
    _callActionInProgress = true;
    notifyListeners();

    AudioPlayerWidget.stopAll();

    try {
      _markCallActive();

      await init();
      if (status != CallStatus.idle) return;

      var audioStatus = await Permission.microphone.status;
      if (!audioStatus.isGranted) {
        audioStatus = await Permission.microphone.request();
        if (!audioStatus.isGranted) {
           _callActionInProgress = false;
           // _markCallActive() уже поставил флаг «идёт звонок» — снимаем, иначе входящие
           // ~20 с будут отбиваться как «занято»
           SharedPreferences.getInstance().then((p) => p.setBool('is_call_active', false));
           final ctx = navigatorKey.currentContext;
           if (ctx != null) ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('Нужно разрешение на микрофон для звонка')));
           return;
        }
      }

      if (video) {
        var cameraStatus = await Permission.camera.status;
        if (!cameraStatus.isGranted) {
          cameraStatus = await Permission.camera.request();
          if (!cameraStatus.isGranted) {
             video = false;
             final ctx = navigatorKey.currentContext;
             if (ctx != null) ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('Камера недоступна, звонок переведен в аудио')));
          }
        }
      }

      _wsSend = wsSend;
      target = contactUsername;
      caller = null;
      callerName = null;
      hasVideo = video;
      isIncoming = false;
      callId = '${DateTime.now().millisecondsSinceEpoch}';
      _markCallActive(callId);
      final int myCallKey = ++callKey;
      status = CallStatus.requesting;

      micMuted = false;
      camMuted = false;
      remoteCamMuted = false;
      swapped = false;
      screenShare = false;
      isIceConnected = false;
      quality = 'HD';
      face = 'user';
      notifyListeners();

      final iceServers = await _getIceServers(token);
      if (myCallKey != callKey || status == CallStatus.idle) return;

      await _createPc(wsSend, iceServers);
      if (myCallKey != callKey || status == CallStatus.idle) {
        await _closePc();
        return;
      }

      try { _systemChannel.invokeMethod('startCallService', {'video': video}); } catch (_) {}

      await _getLocalMedia(video);
      if (myCallKey != callKey || status == CallStatus.idle) {
        try { _systemChannel.invokeMethod('stopCallService'); } catch (_) {}
        await _releaseLocalStream();
        await _closePc();
        return;
      }

      try { _systemChannel.invokeMethod('startTone', {'type': 'requesting'}); } catch (_) {}

      final constraints = {
        'offerToReceiveAudio': 1,
        'offerToReceiveVideo': hasVideo ? 1 : 0,
      };
      
      final offer = await _pc!.createOffer(constraints);
      await _pc!.setLocalDescription(offer);
      _localOffer = offer;

      void sendOffer(bool isRetry) {
        if (status == CallStatus.idle || _wsSend == null) return;
        _wsSend!({
          'type': 'call_offer',
          'target': contactUsername,
          'call_id': callId,
          'offer': {'sdp': offer.sdp, 'type': 'offer'},
          'video': video,
          'is_retry': isRetry,
        });

        for (var c in _localIceCandidates) {
          _wsSend!({
            'type': 'call_ice',
            'target': contactUsername,
            'call_id': callId,
            'candidate': {
              'candidate': c.candidate,
              'sdpMid': c.sdpMid,
              'sdpMLineIndex': c.sdpMLineIndex,
            },
          });
        }
      }

      sendOffer(false);

      _offerRetryTimer?.cancel();
      _offerRetryTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        if (status == CallStatus.requesting || status == CallStatus.ringing) {
          sendOffer(true);
        } else {
          _offerRetryTimer?.cancel();
        }
      });
      
      _callTimeoutTimer?.cancel();
      _callTimeoutTimer = Timer(const Duration(seconds: 60), () {
        if (status != CallStatus.connected) {
          _wsSend?.call({
            'type': 'call_end', 
            'call_id': callId, 
            'target': contactUsername,
            'local_ip': _lastLocalIp,
            'remote_ip': _lastRemoteIp,
            'conn_type': _lastConnType.isNotEmpty ? _lastConnType : 'P2P'
          });
          endCallLocal();
        }
      });

      await WakelockPlus.enable();
    } catch (e) {
      debugPrint('$_tag startCall error: $e');
      await _cleanup();
    } finally {
      _callActionInProgress = false;
      notifyListeners();
    }
  }

  Future<void> handleIncomingCallFromPush(
    Map<String, dynamic> data,
    Function(Map<String, dynamic>) wsSend,
    {bool isAccepting = false}
  ) async {
    // Если прошлый звонок ещё дочищается — ждём, иначе его "хвост" сотрёт состояние нового
    final pendingCleanup = _cleanupCompleter?.future;
    if (pendingCleanup != null) await pendingCleanup;

    final newCallId = data['call_id']?.toString() ?? '';
    if (newCallId.isNotEmpty) {
      final callTimestamp = int.tryParse(newCallId);
      if (callTimestamp != null) {
        if (DateTime.now().millisecondsSinceEpoch - callTimestamp > 45000) {
          // Устаревший звонок: гасим UI, только если он не мешает ДРУГОМУ идущему звонку
          _dismissIncomingUiFor(newCallId);
          return;
        }
      }
    }
    if (_finishedCalls.contains(newCallId)) {
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    
    if (!isAccepting && prefs.getBool('cancelled_call_$newCallId') == true) {
      _dismissIncomingUiFor(newCallId);
      return;
    }

    AudioPlayerWidget.stopAll();
    _wsSend = wsSend;

    if (_authToken.isNotEmpty) {
      _getIceServers(_authToken);
    }

    final glareSender = data['sender'] as String? ?? '';
    if (status == CallStatus.requesting && !isIncoming && callId != newCallId &&
        target != null && glareSender.isNotEmpty && target!.toLowerCase() == glareSender.toLowerCase() &&
        _myUsername.isNotEmpty) {
      if (_myUsername.toLowerCase().compareTo(glareSender.toLowerCase()) < 0) {
        return;
      }
      await _cleanup();
    } else if (((status != CallStatus.idle || _callActionInProgress) && callId != newCallId) ||
        _isOtherCallRinging(prefs, newCallId)) {
      // Уже идёт или звонит ДРУГОЙ звонок: звонит только тот, кто успел первым.
      // Второго сразу отбиваем "занято" + уведомление о пропущенном.
      // Баннер/рингтон/экран ТЕКУЩЕГО звонка не трогаем.
      _rejectBusyIncoming(data, wsSend);
      return;
    }

    if (callId == newCallId) {
      if (isAccepting && !_callActionInProgress && status != CallStatus.connected && status != CallStatus.reconnecting && _pc == null) {
        try { _systemChannel.invokeMethod('stopTone'); } catch (_) {}
        flutterLocalNotificationsPlugin.cancel(888888);
        acceptCall(video: data['video'] == true || data['video'] == 'true');
      }
      return;
    }

    _markCallActive(newCallId);

    callId = newCallId;
    callKey++;
    caller = data['sender'];
    callerName = caller;
    _resolveCallerName(data);

    target = null;
    hasVideo = data['video'] == true || data['video'] == 'true';
    isIncoming = true;
    offerData = null;
    status = CallStatus.ringing;

    micMuted = false;
    camMuted = false;
    remoteCamMuted = false;
    swapped = false;
    screenShare = false;
    isIceConnected = false;
    quality = 'HD';
    face = 'user';
    notifyListeners();

    pushCallScreenIfNeeded();

    try { _systemChannel.invokeMethod('showOverLockscreen'); } catch (_) {}
    
    _startIncomingCallTimeout();
    _startOfferRequestPing();
    wsSend({'type': 'call_received', 'target': caller});

    if (prefs.getBool('opt_fullscreen') == true) {
      try { _systemChannel.invokeMethod('bringToForeground'); } catch (_) {}
    }

    if (isAccepting) {
      try { _systemChannel.invokeMethod('stopTone'); } catch (_) {}
      flutterLocalNotificationsPlugin.cancel(888888);
      acceptCall(video: hasVideo);
    } else {
      if (prefs.getBool('opt_auto_answer') == true && prefs.getBool('opt_fullscreen') == true) {
        Future.delayed(const Duration(milliseconds: 1500), () {
          if (status == CallStatus.ringing || status == CallStatus.requesting) {
             acceptCall(video: hasVideo);
          }
        });
      }
    }
  }

  Future<void> handleIncomingOfferForeground(
    Map<String, dynamic> data,
    Function(Map<String, dynamic>) wsSend,
  ) async {
    // Если прошлый звонок ещё дочищается — ждём, иначе его "хвост" сотрёт состояние нового
    final pendingCleanup = _cleanupCompleter?.future;
    if (pendingCleanup != null) await pendingCleanup;

    final newCallId = data['call_id']?.toString() ?? '';
    if (newCallId.isNotEmpty) {
      final callTimestamp = int.tryParse(newCallId);
      if (callTimestamp != null) {
        if (DateTime.now().millisecondsSinceEpoch - callTimestamp > 45000) {
          // Устаревший звонок: гасим UI, только если он не мешает ДРУГОМУ идущему звонку
          _dismissIncomingUiFor(newCallId);
          return;
        }
      }
    }
    if (_finishedCalls.contains(newCallId)) return;

    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (prefs.getBool('cancelled_call_$newCallId') == true) {
      _dismissIncomingUiFor(newCallId);
      return;
    }

    AudioPlayerWidget.stopAll();

    _wsSend = wsSend;
    if (_authToken.isNotEmpty) {
      _getIceServers(_authToken);
    }

    final glareSender = data['sender'] as String? ?? '';
    if (status == CallStatus.requesting && !isIncoming && callId != newCallId &&
        target != null && glareSender.isNotEmpty && target!.toLowerCase() == glareSender.toLowerCase() &&
        _myUsername.isNotEmpty) {
      if (_myUsername.toLowerCase().compareTo(glareSender.toLowerCase()) < 0) {
        return;
      }
      await _cleanup();
    } else if (((status != CallStatus.idle || _callActionInProgress) && callId != newCallId) ||
        _isOtherCallRinging(prefs, newCallId)) {
      // Уже идёт или звонит ДРУГОЙ звонок: звонит только тот, кто успел первым.
      // Второго сразу отбиваем "занято" + уведомление о пропущенном.
      // Баннер/рингтон/экран ТЕКУЩЕГО звонка не трогаем.
      _rejectBusyIncoming(data, wsSend);
      return;
    }

    if (callId == newCallId) {
      hasVideo = data['video'] == true || data['video'] == 'true';
      
      if (data['offer'] != null) {
        offerData = data;
      } else if (offerData == null) {
        if (_wsSend != null) _wsSend!({'type': 'call_ping', 'target': caller});
        return;
      }

      if (_callActionInProgress) {
        return; 
      } else if (_isAcceptPending) {
        _processDelayedOffer();
      } else if (data['is_renegotiation'] == true) {
        _processSoftRenegotiation(data);
      } else if (status == CallStatus.connected || status == CallStatus.reconnecting) {
        if (data['is_retry'] == true && _connectedAt != null && DateTime.now().difference(_connectedAt!).inSeconds < 8 && !_requestedIceRestart) {
          return;
        }
        _requestedIceRestart = false;
        _processRetryOffer(data);
      } else {
        notifyListeners();
        if (status == CallStatus.ringing || status == CallStatus.requesting) {
          wsSend({'type': 'call_received', 'target': caller});
        }
      }
      return;
    }

    if (status != CallStatus.idle) return;

    _markCallActive(newCallId);

    callId = newCallId;
    callKey++; 
    caller = data['sender'];
    callerName = caller;

    target = null;
    hasVideo = data['video'] == true || data['video'] == 'true';
    isIncoming = true;
    offerData = data['offer'] != null ? data : null;
    status = CallStatus.ringing;

    micMuted = false;
    camMuted = false;
    remoteCamMuted = false;
    swapped = false;
    screenShare = false;
    isIceConnected = false;
    quality = 'HD';
    face = 'user';
    notifyListeners();

    _resolveCallerName(data);

    try { _systemChannel.invokeMethod('showOverLockscreen'); } catch (_) {}

    _startIncomingCallTimeout();
    _startOfferRequestPing();
    wsSend({'type': 'call_received', 'target': caller});

    if (offerData == null) {
      wsSend({'type': 'call_ping', 'target': caller});
    }

    if (prefs.getBool('opt_fullscreen') == true) {
      try { _systemChannel.invokeMethod('bringToForeground'); } catch (_) {}
    }
    if (prefs.getBool('opt_auto_answer') == true && prefs.getBool('opt_fullscreen') == true) {
      Future.delayed(const Duration(milliseconds: 1500), () {
        if (status == CallStatus.ringing || status == CallStatus.requesting) {
           acceptCall(video: hasVideo);
        }
      });
    }
  }

  void rejectCallFromPush(
    Map<String, dynamic> data,
    Function(Map<String, dynamic>) wsSend,
  ) {
    final rejectedId = data['call_id']?.toString() ?? '';
    final bool isOtherCall = rejectedId.isNotEmpty && callId != null && callId != rejectedId;

    final c = data['sender'];
    if (c != null) {
      wsSend({'type': 'call_end', 'target': c, 'call_id': data['call_id']});
    }

    // Отклонили звонок, который НЕ является текущим — текущий не завершаем и не глушим
    if (isOtherCall) return;

    try { _systemChannel.invokeMethod('stopTone'); } catch (_) {}
    flutterLocalNotificationsPlugin.cancel(888888);
    _cleanup();
  }

  Future<void> acceptCall({bool? video}) async {
    if (_callActionInProgress || status == CallStatus.connected || status == CallStatus.reconnecting || _pc != null) {
      return;
    }
    
    _callActionInProgress = true;
    _userAccepted = true;
    status = CallStatus.requesting;
    
    try { _systemChannel.invokeMethod('stopTone'); } catch (_) {}
    flutterLocalNotificationsPlugin.cancel(888888);
    
    notifyListeners();
    
    final int myCallKey = callKey;

    try {
      try { _systemChannel.invokeMethod('bringToForeground'); } catch (_) {}
      try { _systemChannel.invokeMethod('showOverLockscreen'); } catch (_) {}

      // Задержка нужна, только если приложение ещё не на экране
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        await Future.delayed(const Duration(milliseconds: 1500));
      }
      int waitMs = 0;
      while (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed && waitMs < 3000) {
        await Future.delayed(const Duration(milliseconds: 200));
        waitMs += 200;
      }

      if (myCallKey != callKey || status == CallStatus.idle) return;

      await init();

      if (offerData != null && offerData!['video'] != null) {
        hasVideo = offerData!['video'] == true || offerData!['video'] == 'true';
      } else if (video != null) {
        hasVideo = video;
      }

      var audioStatus = await Permission.microphone.status;
      if (!audioStatus.isGranted) {
        audioStatus = await Permission.microphone.request();
        if (!audioStatus.isGranted) {
           rejectCall();
           return;
        }
      }

      if (hasVideo) {
        var cameraStatus = await Permission.camera.status;
        if (!cameraStatus.isGranted) {
          cameraStatus = await Permission.camera.request();
          if (!cameraStatus.isGranted) {
            hasVideo = false;
          }
        }
      }

      try { _systemChannel.invokeMethod('startCallService', {'video': hasVideo}); } catch (_) {}

      final iceServers = await _getIceServers(_authToken);
      if (myCallKey != callKey || status == CallStatus.idle) return;

      await _createPc(_wsSend!, iceServers);
      if (myCallKey != callKey || status == CallStatus.idle) {
        await _closePc();
        return;
      }

      bool mediaAcquired = false;
      for (int i = 0; i < 8; i++) {
        try {
          await _getLocalMedia(hasVideo);
          mediaAcquired = true;
          break;
        } catch (e) {
          await Future.delayed(const Duration(milliseconds: 1000));
        }
      }
      
      if (!mediaAcquired) {
        throw Exception("Failed to acquire camera/mic after retries");
      }

      if (myCallKey != callKey || status == CallStatus.idle || _pc == null) {
        try { _systemChannel.invokeMethod('stopCallService'); } catch (_) {}
        await _releaseLocalStream();
        await _closePc();
        return;
      }

      if (offerData == null) {
        _isAcceptPending = true;
        status = CallStatus.requesting;
        notifyListeners();

        if (_wsSend != null && caller != null) {
          _wsSend!({'type': 'call_ping', 'target': caller});
        }

        _pingTimer?.cancel();
        _pingTimer = Timer.periodic(const Duration(seconds: 2), (_) {
          if (_isAcceptPending && _wsSend != null && caller != null) {
            _wsSend!({'type': 'call_ping', 'target': caller});
          } else {
            _pingTimer?.cancel();
          }
        });
        return;
      }

      await _processDelayedOffer();

    } catch (e, st) {
      debugPrint('$_tag acceptCall CRASH: $e\n$st');
      _callActionInProgress = false;
      _isAcceptPending = false;
      _userAccepted = false;
      // Без этого _pc оставался != null, и повторное «Принять» молча игнорировалось
      try { _systemChannel.invokeMethod('stopCallService'); } catch (_) {}
      try { await _releaseLocalStream(); } catch (_) {}
      try { await _closePc(); } catch (_) {}
      if (status == CallStatus.requesting || status == CallStatus.connected) {
         status = CallStatus.ringing;
      }
      notifyListeners();
    } finally {
      _callActionInProgress = false;
      notifyListeners();
    }
  }

  Future<void> _processDelayedOffer() async {
    if (status == CallStatus.idle || _pc == null || offerData == null || offerData!['offer'] == null) return;

    _pingTimer?.cancel();
    _isAcceptPending = false;

    try {
      bool offerHasVideo = offerData!['video'] == true || offerData!['video'] == 'true' || hasVideo;
      bool streamHasVideo = _localStream?.getVideoTracks().isNotEmpty == true;

      if (offerHasVideo && !streamHasVideo) {
        hasVideo = true;
        var cameraStatus = await Permission.camera.status;
        if (!cameraStatus.isGranted) cameraStatus = await Permission.camera.request();
        
        if (cameraStatus.isGranted) {
          if (_pc != null) {
            final senders = await _pc!.getSenders();
            for (var s in senders) { try { await _pc!.removeTrack(s); } catch (_) {} }
          }
          await _getLocalMedia(true);
        } else {
          hasVideo = false;
        }
      }

      final rawOffer = offerData!['offer'];
      final sdpString = rawOffer['sdp'] as String;
      final sdpType = rawOffer['type'] as String? ?? 'offer';

      await _pc!.setRemoteDescription(RTCSessionDescription(sdpString, sdpType));
      if (status == CallStatus.idle || _pc == null) return;

      _isRemoteDescriptionSet = true;

      final candidatesToProcess = List.of(_pendingCandidates);
      _pendingCandidates.clear();
      for (var c in candidatesToProcess) {
        try { await _pc!.addCandidate(c); } catch (_) {}
      }

      final constraints = {
        'offerToReceiveAudio': 1,
        'offerToReceiveVideo': hasVideo ? 1 : 0,
      };
      
      final answer = await _pc!.createAnswer(constraints);
      if (status == CallStatus.idle || _pc == null) return;

      await _pc!.setLocalDescription(answer);

      status = CallStatus.connected;
      _connectedAt = DateTime.now();
      try { _systemChannel.invokeMethod('stopTone'); } catch (_) {} 
      notifyListeners();
      _startIceTimeout();

      _wsSend!({
        'type': 'call_answer',
        'target': caller,
        'call_id': callId,
        'answer': {'sdp': answer.sdp, 'type': 'answer'},
      });
      
      offerData = null;
      await WakelockPlus.enable();

      int iceRetryCount = 0;
      Timer.periodic(const Duration(milliseconds: 1500), (timer) {
        if (status != CallStatus.connected || iceRetryCount >= 3) {
          timer.cancel();
          return;
        }
        iceRetryCount++;
        if (_wsSend != null) {
          for (var c in _localIceCandidates) {
            _wsSend!({
              'type': 'call_ice',
              'target': caller,
              'call_id': callId,
              'candidate': {
                'candidate': c.candidate,
                'sdpMid': c.sdpMid,
                'sdpMLineIndex': c.sdpMLineIndex,
              },
            });
          }
        }
      });
    } catch (e) {
      debugPrint('$_tag _processDelayedOffer error: $e');
      endCallLocal();
    }
  }

  void rejectCall() {
    if (status == CallStatus.idle) return;
    try { _systemChannel.invokeMethod('stopTone'); } catch (_) {}
    flutterLocalNotificationsPlugin.cancel(888888);

    if (_wsSend != null && callId != null) {
      final dest = isIncoming ? caller : target;
      if (dest != null && dest.isNotEmpty) {
        _wsSend!({
          'type': 'call_end', 
          'target': dest, 
          'call_id': callId,
          'local_ip': _lastLocalIp,
          'remote_ip': _lastRemoteIp,
          'conn_type': _lastConnType.isNotEmpty ? _lastConnType : 'P2P'
        });
      }
    }
    _cleanup();
  }

  void endCall() => rejectCall();

  void handleCallEnd([Map<String, dynamic>? data]) {
    final targetCallId = data?['call_id']?.toString();
    
    if (targetCallId != null && targetCallId.isNotEmpty) {
      SharedPreferences.getInstance().then((p) => p.setBool('cancelled_call_$targetCallId', true));
    }

    if (targetCallId != null && callId != null && targetCallId.toString() != callId) return;

    final reason = data?['reason'];
    if (reason == 'busy') {
      try {
        final ctx = navigatorKey.currentContext;
        if (ctx != null) {
          ScaffoldMessenger.of(ctx).clearSnackBars();
          ScaffoldMessenger.of(ctx).showSnackBar(
            SnackBar(
              duration: const Duration(seconds: 4),
              backgroundColor: const Color(0xFFF59E0B), // Оранжевый цвет (Amber)
              behavior: SnackBarBehavior.floating,
              margin: const EdgeInsets.all(16),
              elevation: 6,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              content: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.2),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(Icons.phone_in_talk_rounded, color: Colors.white, size: 24),
                  ),
                  const SizedBox(width: 16),
                  const Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Линия занята', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Colors.white)),
                        Text('Абонент сейчас разговаривает', style: TextStyle(fontSize: 13, color: Colors.white70)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        }
      } catch (_) {}
    }

    if (status == CallStatus.idle) return; 

    if (status == CallStatus.ringing || status == CallStatus.requesting) {
      if (isIncoming && !_userAccepted && reason != 'busy' && reason != 'already_ended' && reason != 'peer_disconnected') {
        _showMissedCallNotification();
      }
    }
    try { _systemChannel.invokeMethod('stopTone'); } catch (_) {}
    flutterLocalNotificationsPlugin.cancel(888888);
    _cleanup();
  }

  void handlePeerDisconnected(String disconnectedUser) {
    final peer = isIncoming ? caller : target;
    if (peer?.toLowerCase() != disconnectedUser.toLowerCase()) {
      if (caller?.toLowerCase() != disconnectedUser.toLowerCase() &&
          target?.toLowerCase() != disconnectedUser.toLowerCase()) {
        return;
      }
    }

    // Если звонок активен, обрыв вебсокета (интернета) у собеседника 
    // не должен моментально убивать вызов. Переводим в режим "Переподключение".
    if (status == CallStatus.connected) {
      status = CallStatus.reconnecting;
      isIceConnected = false;
      notifyListeners();
      try { _systemChannel.invokeMethod('startTone', {'type': 'reconnect'}); } catch (_) {}
      _scheduleReconnect();
    } 
    // Во время дозвона (requesting/ringing) ничего не делаем, 
    // ждем либо восстановления связи, либо истечения 60-секундного тайм-аута.
  }

  void _resendOfferAndIce(String? targetPeer) {
    if (_lastOfferSentTime != null && DateTime.now().difference(_lastOfferSentTime!).inMilliseconds < 2000) {
      return; 
    }
    _lastOfferSentTime = DateTime.now();

    if (_wsSend != null && callId != null && _localOffer != null) {
      _wsSend!({
        'type': 'call_offer',
        'target': targetPeer,
        'call_id': callId,
        'offer': {'sdp': _localOffer!.sdp, 'type': 'offer'},
        'video': hasVideo,
        'is_retry': true,
      });

      for (var c in _localIceCandidates) {
        _wsSend!({
          'type': 'call_ice',
          'target': targetPeer,
          'call_id': callId,
          'candidate': {
            'candidate': c.candidate,
            'sdpMid': c.sdpMid,
            'sdpMLineIndex': c.sdpMLineIndex,
          },
        });
      }
    }
  }

  void handleCallReceived() {
    if (status == CallStatus.requesting || status == CallStatus.ringing) {
      if (status == CallStatus.requesting) {
        status = CallStatus.ringing;
        notifyListeners();
        try { _systemChannel.invokeMethod('startTone', {'type': 'ringing'}); } catch (_) {}
      }
      if (!isIncoming) {
        _resendOfferAndIce(target);
      }
    }
  }

  void handleCallPing(Map<String, dynamic> data) {
    final targetCallId = data['call_id'];
    if (targetCallId != null && callId != null && targetCallId.toString() != callId) return;

    final sender = data['sender'] as String? ?? '';
    final forceRestart = data['force_restart'] == true;

    if (status != CallStatus.idle && (target == sender || caller == sender)) {
      if (forceRestart && !isIncoming) {
        _recreatePcAndOffer();
      } else if (!isIncoming) {
        _resendOfferAndIce(target);
      }
    }
  }

  Future<void> handleAnswer(Map<String, dynamic> data) async {
    final targetCallId = data['call_id'];
    if (targetCallId != null && callId != null && targetCallId.toString() != callId) return;

    try {
      final rawAnswer = data['answer'];
      final sdpString = rawAnswer['sdp'] as String;

      // ИСПРАВЛЕНИЕ: Удален преждевременный stopTone(). 
      // Писк переподключения не должен затыкаться до тех пор, 
      // пока аудиопоток физически не восстановится!

      if (_pc == null) return;

      final state = _pc!.signalingState;
      if (state == RTCSignalingState.RTCSignalingStateStable) return;

      await _pc!.setRemoteDescription(RTCSessionDescription(sdpString, 'answer'));
      _isRemoteDescriptionSet = true;

      final candidatesToProcess = List.of(_pendingCandidates);
      _pendingCandidates.clear();
      for (var c in candidatesToProcess) {
        try { await _pc!.addCandidate(c); } catch (_) {}
      }

      // СТАЛО: Останавливаем звук только при первичном дозвоне. При переподключении 
      // оставляем статус reconnecting, пока не сработает onIceConnectionState!
      if (status == CallStatus.requesting || status == CallStatus.ringing) {
        status = CallStatus.connected;
        _connectedAt = DateTime.now();
        try { _systemChannel.invokeMethod('stopTone'); } catch (_) {}
        notifyListeners();
      }
      _startIceTimeout();
    } catch (e) {
      debugPrint('$_tag handleAnswer error: $e');
    }
  }

  Future<void> _processSoftRenegotiation(Map<String, dynamic> data) async {
    if (_pc == null) return;
    try {
      if (_pc!.signalingState != RTCSignalingState.RTCSignalingStateStable) {
        return;
      }
      
      final rawOffer = data['offer'];
      await _pc!.setRemoteDescription(
        RTCSessionDescription(rawOffer['sdp'], rawOffer['type']),
      );

      final constraints = {
        'offerToReceiveAudio': 1,
        'offerToReceiveVideo': hasVideo ? 1 : 0,
      };
      final answer = await _pc!.createAnswer(constraints);
      await _pc!.setLocalDescription(answer);

      _wsSend!({
        'type': 'call_answer',
        'call_id': callId,
        'target': caller ?? target,
        'answer': {'sdp': answer.sdp, 'type': 'answer'},
      });
    } catch (e) {
      debugPrint('$_tag _processSoftRenegotiation error: $e');
    }
  }

  Future<void> _processRetryOffer(Map<String, dynamic> data) async {
    try {
      await _closePc();

      // ИСПРАВЛЕНИЕ 1: Свежие токены TURN для принимающей стороны
      final iceServers = await _fetchIceServers(_authToken);
      await _createPc(_wsSend!, iceServers);

      if (_localStream != null) {
        for (var t in _localStream!.getTracks()) {
          await _pc!.addTrack(t, _localStream!);
        }
      }

      final rawOffer = data['offer'];
      await _pc!.setRemoteDescription(
        RTCSessionDescription(rawOffer['sdp'], rawOffer['type']),
      );
      _isRemoteDescriptionSet = true;

      final candidatesToProcess = List.of(_pendingCandidates);
      _pendingCandidates.clear();
      for (var c in candidatesToProcess) {
        try { await _pc!.addCandidate(c); } catch (_) {}
      }

      final constraints = {
        'offerToReceiveAudio': 1,
        'offerToReceiveVideo': hasVideo ? 1 : 0,
      };
      
      final answer = await _pc!.createAnswer(constraints);
      await _pc!.setLocalDescription(answer);

      _wsSend!({
        'type': 'call_answer',
        'call_id': callId,
        'target': caller ?? target,
        'answer': {'sdp': answer.sdp, 'type': 'answer'},
      });

      _startIceTimeout();

      // ИСПРАВЛЕНИЕ 2: Принимающая сторона также досылает свои медленные TURN-кандидаты
      int resendCount = 0;
      Timer.periodic(const Duration(milliseconds: 1000), (timer) {
        if (status != CallStatus.reconnecting && status != CallStatus.connected || resendCount >= 3) {
          timer.cancel();
          return;
        }
        resendCount++;
        if (_wsSend != null) {
          for (var c in _localIceCandidates) {
            _wsSend!({
              'type': 'call_ice',
              'target': caller ?? target,
              'call_id': callId,
              'candidate': {
                'candidate': c.candidate,
                'sdpMid': c.sdpMid,
                'sdpMLineIndex': c.sdpMLineIndex,
              },
            });
          }
        }
      });
    } catch (e) {
      debugPrint('$_tag _processRetryOffer error: $e');
    }
  }

  Future<void> handleIce(Map<String, dynamic> data) async {
    final targetCallId = data['call_id'];
    if (targetCallId != null && callId != null && targetCallId.toString() != callId) return;

    try {
      final rawCandidate = data['candidate'];
      final candidate = rawCandidate['candidate'] as String;
      final sdpMid = rawCandidate['sdpMid']?.toString();
      final sdpMLineIndex = rawCandidate['sdpMLineIndex'] != null 
    ? (rawCandidate['sdpMLineIndex'] as num).toInt() 
    : 0;

      final rtcCandidate = RTCIceCandidate(candidate, sdpMid, sdpMLineIndex);
      final dedupKey = '$candidate|$sdpMid|$sdpMLineIndex';

      if (_processedCandidateKeys.contains(dedupKey)) return;
      _processedCandidateKeys.add(dedupKey);

      if (_pc == null || !_isRemoteDescriptionSet) {
        _pendingCandidates.add(rtcCandidate);
      } else {
        try { await _pc!.addCandidate(rtcCandidate); } catch (_) {}
      }
    } catch (e) {
      debugPrint('$_tag handleIce error: $e');
    }
  }

  void handleMeta(Map<String, dynamic> data) {
    final targetCallId = data['call_id'];
    if (targetCallId != null && callId != null && targetCallId.toString() != callId) return;

    if (data.containsKey('cam_off')) {
      remoteCamMuted = data['cam_off'] == true;
      notifyListeners();
    }
    if (data.containsKey('quality')) {
      final q = data['quality'] as String;
      if (quality != q) {
        changeQuality(q, broadcast: false);
      }
    }
  }

  void toggleMic() {
    micMuted = !micMuted;
    _localStream?.getAudioTracks().forEach((t) => t.enabled = !micMuted);
    notifyListeners();
  }

  void toggleCam() {
    camMuted = !camMuted;
    _localStream?.getVideoTracks().forEach((t) => t.enabled = !camMuted);
    _wsSend?.call({
      'type': 'call_meta',
      'target': caller ?? target,
      'call_id': callId,
      'cam_off': camMuted,
    });
    notifyListeners();
  }

  // Вызов нативного метода Android 12+ с фоллбэком на WebRTC
  Future<void> _setSpeakerphoneNative(bool enable) async {
    try {
      await _systemChannel.invokeMethod('setSpeakerphone', {'enable': enable});
    } catch (_) {}
    Helper.setSpeakerphoneOn(enable);
  }

  // ИСПРАВЛЕНИЕ: Каскадное принуждение Android использовать правильный динамик.
  void _enforceSpeakerRouting() {
    _setSpeakerphoneNative(speakerOn);
    for (final ms in [200, 600, 1200, 2000]) {
      Future.delayed(Duration(milliseconds: ms), () {
        if (status != CallStatus.idle) {
          _setSpeakerphoneNative(speakerOn);
        }
      });
    }
  }

  Future<void> toggleSpeaker() async {
    speakerOn = !speakerOn;
    await _setSpeakerphoneNative(speakerOn);
    if (speakerOn) {
      try { await _systemChannel.invokeMethod('disableProximity'); } catch (_) {}
    } else if (!hasVideo) {
      try { await _systemChannel.invokeMethod('enableProximity'); } catch (_) {}
    }
    notifyListeners();
  }

  void toggleSwap() {
    swapped = !swapped;
    notifyListeners();
  }

  Future<void> switchCamera() async {
    if (_localStream == null || !hasVideo || screenShare) return;
    try {
      final videoTrack = _localStream!.getVideoTracks().first;
      await Helper.switchCamera(videoTrack);
      face = face == 'user' ? 'environment' : 'user';
      notifyListeners();
    } catch (e) {
      debugPrint('switchCamera error: $e');
    }
  }

  Map<String, Map<String, dynamic>> _qualityConstraints() => {
    'MAX': {
      'mandatory': {'minWidth': '1920', 'minHeight': '1080', 'minFrameRate': '30'},
    },
    'HD': {
      'mandatory': {'minWidth': '1280', 'minHeight': '720', 'minFrameRate': '30'},
    },
    'SD': {
      'mandatory': {'minWidth': '640', 'minHeight': '480', 'minFrameRate': '30'},
    },
    'LD': {
      'mandatory': {'minWidth': '320', 'minHeight': '240', 'minFrameRate': '15'},
    },
  };

  Future<void> changeQuality(String q, {bool broadcast = true}) async {
    if (_localStream == null || !hasVideo || screenShare) return;
    if (_localStream!.getVideoTracks().isEmpty) return;
    if (quality == q) return;

    quality = q;
    notifyListeners();

    final map = _qualityConstraints();
    final constraints = <String, dynamic>{
      'audio': false,
      'video': {'facingMode': face, ...map[q]!},
    };

    try {
      final ns = await navigator.mediaDevices.getUserMedia(constraints);
      if (ns.getVideoTracks().isEmpty) return;
      
      final nv = ns.getVideoTracks()[0];
      final ov = _localStream!.getVideoTracks()[0];

      nv.enabled = !camMuted;

      if (_pc != null) {
        final senders = await _pc!.getSenders();
        final videoSenders = senders.where((s) => s.track?.kind == 'video');
        if (videoSenders.isNotEmpty) {
          await videoSenders.first.replaceTrack(nv);
        }
      }

      await _localStream!.removeTrack(ov);
      ov.stop();
      await _localStream!.addTrack(nv);

      if (localRenderer.srcObject?.id == _localStream?.id) {
        localRenderer.srcObject = null;
      }
      localRenderer.srcObject = _localStream;

      if (broadcast) {
        _wsSend?.call({
          'type': 'call_meta',
          'target': caller ?? target,
          'call_id': callId,
          'quality': q,
        });
      }
    } catch (e) {
      debugPrint('changeQuality error: $e');
    }
  }

  Future<void> _closePc() async {
    if (_pc == null) return;
    _pc!.onTrack = null;
    _pc!.onIceCandidate = null;
    _pc!.onIceConnectionState = null;
    final closing = _pc!;
    await closing.close();
    try { await closing.dispose(); } catch (_) {}
    _pc = null;
    _localIceCandidates.clear();
    _processedCandidateKeys.clear();
    _pendingCandidates.clear();
    _isRemoteDescriptionSet = false;
    isIceConnected = false;
    _mediaCheckTimer?.cancel();
    _iceTimeoutTimer?.cancel();
  }

  void _bindPC(Function(Map<String, dynamic>) wsSend) {
    _pc!.onIceCandidate = (candidate) {
      if (candidate.candidate == null) return;
      _localIceCandidates.add(candidate);
      wsSend({
        'type': 'call_ice',
        'target': caller ?? target,
        'call_id': callId,
        'candidate': {
          'candidate': candidate.candidate,
          'sdpMid': candidate.sdpMid,
          'sdpMLineIndex': candidate.sdpMLineIndex,
        },
      });
    };

    _pc!.onTrack = (event) {
      if (event.streams.isNotEmpty) {
        final stream = event.streams[0];
        if (remoteRenderer.srcObject?.id == stream.id) {
          remoteRenderer.srcObject = null;
        }
        remoteRenderer.srcObject = stream;
        
        // Применяем каскадное удержание динамика
        _enforceSpeakerRouting();
        
        notifyListeners();
      }
    };

    _pc!.onIceConnectionState = (state) async {
      debugPrint('$_tag ICE state: $state');

      if (state == RTCIceConnectionState.RTCIceConnectionStateDisconnected) {
        isIceConnected = false;
        if (status == CallStatus.connected) {
          status = CallStatus.reconnecting;
          notifyListeners();
          try { _systemChannel.invokeMethod('startTone', {'type': 'reconnect'}); } catch (_) {}
          _scheduleReconnect();
        }
      } else if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
                 state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        isIceConnected = true;
        _reconnTmr?.cancel();
        _iceFailTimer?.cancel();
        _iceTimeoutTimer?.cancel();
        retryN = 0;

        if (status == CallStatus.reconnecting || status == CallStatus.connected) {
          status = CallStatus.connected;
          try { _systemChannel.invokeMethod('stopTone'); } catch (_) {}
          _startMediaCheck();
          
          // ЗАПУСК ЗАПИСИ ЗВОНКА (если включено на сервере)
          if (!_isRecording && _localStream != null) {
            try {
              final res = await ApiClient().dio.get('/api/server_settings');
              if (res.data['record_calls'] == true) {
                final dir = await getTemporaryDirectory();
                _recordPath = '${dir.path}/call_rec_${DateTime.now().millisecondsSinceEpoch}.m4a';
                _recorder = MediaRecorder();
                await _recorder!.start(_recordPath!, audioChannel: RecorderAudioChannel.INPUT);
                _isRecording = true;
              }
            } catch (e) {
              debugPrint('Failed to start call recording: $e');
            }
          }
        }
        
        _enforceSpeakerRouting();
        
        notifyListeners();

      } else if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        isIceConnected = false;
        notifyListeners();
        _reconnTmr?.cancel(); 
        _iceFailTimer?.cancel();
        // ИСПРАВЛЕНИЕ: Также ускоряем перезапуск при ошибке туннеля
        _iceFailTimer = Timer(const Duration(seconds: 1), () {
          if (status != CallStatus.idle) {
            retryN++;
            if (retryN <= 3) {
              restartRTC();
            } else {
              _endWithBusyTone();
            }
          }
        });
      }
    };
  }

  void _scheduleReconnect() {
    _reconnTmr?.cancel();
    // ИСПРАВЛЕНИЕ: Меняем тайм-аут с 5 секунд на 1 секунду. 
    // Теперь переподключение будет запускаться мгновенно, не дожидаясь разрыва по тайм-ауту.
    _reconnTmr = Timer(const Duration(seconds: 1), () async {
      if (status != CallStatus.reconnecting) return;
      retryN++;
      if (retryN > 3) {
        _endWithBusyTone();
        return;
      }
      await restartRTC();
    });
  }

  void _endWithBusyTone() {
    final int keyAtStart = callKey;
    try { _systemChannel.invokeMethod('startTone', {'type': 'end'}); } catch (_) {}
    Timer(const Duration(milliseconds: 800), () {
      // За 800 мс мог начаться НОВЫЙ звонок — его не трогаем
      if (keyAtStart != callKey) return;
      rejectCall();
    });
  }

  Future<void> _createPc(
    Function(Map<String, dynamic>) wsSend,
    List<Map<String, dynamic>> iceServers,
  ) async {
    await _closePc();
    _pc = await createPeerConnection({
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
    });
    _bindPC(wsSend);
  }

  Future<void> _releaseLocalStream() async {
    if (_localStream == null) return;
    for (var track in _localStream!.getTracks()) {
      track.enabled = false;
      track.stop();
    }
    await _localStream!.dispose();
    _localStream = null;
  }

  Future<void> _getLocalMedia(bool video) async {
    final map = _qualityConstraints();

    final audioConstraints = <String, dynamic>{
      'echoCancellation': true,
      'noiseSuppression': true,
      'autoGainControl': true,
      'googEchoCancellation': true,
      'googEchoCancellation2': true,
      'googNoiseSuppression': true,
      'googNoiseSuppression2': true,
      'googAutoGainControl': true,
      'googAutoGainControl2': true,
      'googHighpassFilter': true,
      'googTypingNoiseDetection': true,
    };

    // Если это аудиозвонок, принудительно делаем звук Моно (1 канал).
    // Это радикально снижает битрейт и спасает от заиканий на плохом интернете (Edge/3G).
    if (!video) {
      audioConstraints['channelCount'] = 1;
    }

    final constraints = <String, dynamic>{
      'audio': audioConstraints,
      'video': video
          ? {
              'facingMode': face,
              ...map[quality]!,
            }
          : false,
    };

    try {
      await _releaseLocalStream();
      _localStream = await navigator.mediaDevices.getUserMedia(constraints);

      if (status == CallStatus.idle) {        for (var track in _localStream!.getTracks()) {
          track.stop();
        }
        _localStream = null;
        return;
      }

      for (var t in _localStream!.getAudioTracks()) {
        t.enabled = !micMuted;
      }
      for (var t in _localStream!.getVideoTracks()) {
        t.enabled = !camMuted;
      }

      final p = await SharedPreferences.getInstance();
      bool defaultLoud = p.getBool('opt_loudspeaker') ?? false;
      speakerOn = video || defaultLoud;
      _setSpeakerphoneNative(speakerOn);
      
      // ИСПРАВЛЕНИЕ: Страховочный дубль настройки динамика для видеозвонка.
      Future.delayed(const Duration(milliseconds: 800), () {
        if (status != CallStatus.idle) _setSpeakerphoneNative(speakerOn);
      });

      if (!video) {
        try { _systemChannel.invokeMethod('enableProximity'); } catch (_) {}
      }

      if (_pc != null) {
        for (var track in _localStream!.getTracks()) {
          await _pc!.addTrack(track, _localStream!);
        }
      }

      if (video) {
        if (localRenderer.srcObject?.id == _localStream?.id) {
          localRenderer.srcObject = null;
        }
        localRenderer.srcObject = _localStream;
      }

      notifyListeners();
    } catch (e) {
      rethrow;
    }
  }

  Future<void> restartRTC() async {
    if (status == CallStatus.idle) return;
    // ИСПРАВЛЕНИЕ: Гарантируем статус переподключения и непрерывный писк
    status = CallStatus.reconnecting;
    notifyListeners();
    try { _systemChannel.invokeMethod('startTone', {'type': 'reconnect'}); } catch (_) {}
    
    _startIceTimeout();
    try {
      if (!isIncoming) {
        await _recreatePcAndOffer();
      } else {
        _requestedIceRestart = true;
        _wsSend!({
          'type': 'call_ping',
          'call_id': callId,
          'target': caller,
          'force_restart': true,
        });
      }
    } catch (e) {
      debugPrint('$_tag restartRTC failed: $e');
    }
  }

  Future<void> _recreatePcAndOffer() async {
    await _closePc();

    // ИСПРАВЛЕНИЕ 1: Запрашиваем СВЕЖИЕ токены TURN с сервера в обход кэша
    final iceServers = await _fetchIceServers(_authToken);
    await _createPc(_wsSend!, iceServers);

    if (_localStream != null) {
      for (var t in _localStream!.getTracks()) {
        await _pc!.addTrack(t, _localStream!);
      }
    }

    final constraints = {
      'offerToReceiveAudio': 1,
      'offerToReceiveVideo': hasVideo ? 1 : 0,
      // ИСПРАВЛЕНИЕ 2: Обязательный флаг сброса ICE для переключения на TURN
      'iceRestart': true,
    };
    final offer = await _pc!.createOffer(constraints);
    await _pc!.setLocalDescription(offer);
    _localOffer = offer;

    _wsSend!({
      'type': 'call_offer',
      'call_id': callId,
      'target': target,
      'offer': {'sdp': offer.sdp, 'type': 'offer'},
      'video': hasVideo,
      'is_retry': true,
    });

    // ИСПРАВЛЕНИЕ 3: Каскадная досылка кандидатов (1с, 2с, 3с).
    // Медленный TURN-кандидат (relay) успеет выделиться и гарантированно долетит до собеседника!
    int resendCount = 0;
    Timer.periodic(const Duration(milliseconds: 1000), (timer) {
      if (status != CallStatus.reconnecting && status != CallStatus.connected || resendCount >= 3) {
        timer.cancel();
        return;
      }
      resendCount++;
      if (_wsSend != null) {
        for (var c in _localIceCandidates) {
          _wsSend!({
            'type': 'call_ice',
            'target': target,
            'call_id': callId,
            'candidate': {
              'candidate': c.candidate,
              'sdpMid': c.sdpMid,
              'sdpMLineIndex': c.sdpMLineIndex,
            },
          });
        }
      }
    });
  }

  bool get active => status != CallStatus.idle;
  bool get incoming => isIncoming;

  void endCallLocal() {
    if (status == CallStatus.idle) return;
    _cleanup();
  }

  // Текущая уборка звонка. Новый звонок (startCall / входящий) дожидается её конца.
  Completer<void>? _cleanupCompleter;

  Future<void> _cleanup() {
    final running = _cleanupCompleter;
    if (running != null) return running.future;
    if (status == CallStatus.idle && _callKeepAliveTimer == null) return Future.value();

    final c = Completer<void>();
    _cleanupCompleter = c;
    _cleanupImpl().catchError((Object e) {
      debugPrint('$_tag _cleanup error: $e');
    }).whenComplete(() {
      _cleanupCompleter = null;
      c.complete();
    });
    return c.future;
  }

  Future<void> _cleanupImpl() async {
    final String? endingCallId = callId;

    if (endingCallId != null) {
      _finishedCalls.add(endingCallId);
      if (_finishedCalls.length > 50) _finishedCalls.clear();
    }

    status = CallStatus.idle;
    callKey++;

    notifyListeners();

    try { _systemChannel.invokeMethod('stopTone'); } catch (_) {}
    try { _systemChannel.invokeMethod('disableProximity'); } catch (_) {}
    try { _systemChannel.invokeMethod('clearOverLockscreen'); } catch (_) {}
    try { _systemChannel.invokeMethod('stopCallService'); } catch (_) {}
    try { WakelockPlus.disable(); } catch (_) {}
    
    flutterLocalNotificationsPlugin.cancel(888888);

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('is_call_active', false);
      await prefs.remove('active_call_id');
      if (endingCallId != null && endingCallId.isNotEmpty) {
        await prefs.setBool('cancelled_call_$endingCallId', true);
      }
    } catch (_) {}

    _callKeepAliveTimer?.cancel();
    _callKeepAliveTimer = null;
    _endWatchdogTimer?.cancel();
    _endWatchdogTimer = null;
    _unhealthySince = null;
    _offerRetryTimer?.cancel();
    _offerRetryTimer = null;
    _activeHeartbeatTimer?.cancel();
    _activeHeartbeatTimer = null;
    _pingTimer?.cancel();
    _pingTimer = null;
    _reconnTmr?.cancel();
    _reconnTmr = null;
    _iceFailTimer?.cancel();
    _iceFailTimer = null;
    _iceTimeoutTimer?.cancel();
    _iceTimeoutTimer = null;
    _callTimeoutTimer?.cancel();
    _callTimeoutTimer = null;
    _mediaCheckTimer?.cancel();
    _mediaCheckTimer = null;
    _lastOfferSentTime = null;

    if (_isRecording && _recorder != null) {
      final path = _recordPath;
      final cid = callId;
      final role = isIncoming ? 'target' : 'caller';
      _isRecording = false;
      try {
        await _recorder!.stop();
        _uploadCallRecord(path, cid, role);
      } catch (_) {}
      _recorder = null;
    }

    try { await _releaseLocalStream(); } catch (e) { debugPrint('$_tag _releaseLocalStream error: $e'); }
    try { await _closePc(); } catch (e) { debugPrint('$_tag _closePc error: $e'); }
    
    // ИСПРАВЛЕНИЕ: Ждем полсекунды и сбрасываем звук ТОЛЬКО если мы
    // ДЕЙСТВИТЕЛЬНО находимся в режиме ожидания (не начали новый быстрый звонок).
    // Это предотвращает баг, когда очистка старого звонка ломает динамик нового.
    Future.delayed(const Duration(milliseconds: 500), () {
      if (status == CallStatus.idle) {
        try { _systemChannel.invokeMethod('resetAudio'); } catch (_) {}
      }
    });

    if (_renderersInitialized) {
      try { localRenderer.srcObject = null; } catch (_) {}
      try { remoteRenderer.srcObject = null; } catch (_) {}
      try { await localRenderer.dispose(); } catch (_) {}
      try { await remoteRenderer.dispose(); } catch (_) {}
      _renderersInitialized = false;
    }

    _localOffer = null;

    try {
      await WakelockPlus.disable();
    } catch (_) {}

    callId = null;
    callerName = null;
    retryN = 0;
    _userAccepted = false;
    _isAcceptPending = false;
    _callActionInProgress = false;
    _requestedIceRestart = false;
    
    _lastTxBytes = 0;
    _lastRxBytes = 0;
    _lastRemoteIp = '';
    _lastLocalIp = '';
    _lastConnType = '';

    micMuted = false;
    camMuted = false;
    remoteCamMuted = false;
    swapped = false;
    screenShare = false;
    speakerOn = false;
    isIceConnected = false;
    quality = 'HD';
    face = 'user';

    notifyListeners();
  }

  @override
  void dispose() {
    _cleanup();
    if (_renderersInitialized) {
      try { localRenderer.dispose(); } catch (_) {}
      try { remoteRenderer.dispose(); } catch (_) {}
    }
    super.dispose();
  }
}
