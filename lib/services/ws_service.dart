import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:web_socket_channel/io.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:shared_preferences/shared_preferences.dart'; // ДОБАВЛЕН ИМПОРТ
import '../utils/constants.dart';
import 'notification_service.dart' show activeChat, appInForeground;

typedef WsMessageCallback = void Function(Map<String, dynamic> data);

class WsService extends ChangeNotifier {
  static const _tag = '[WsService]';

  WebSocketChannel? _channel;
  Timer? _pingTimer;
  Timer? _pongTimer;
  Timer? _reconnectTimer;

  bool _connected  = false;
  bool _connecting = false;
  String? _token;
  int _reconnectAttempts = 0;

  bool _hasInternet = true;
  bool get hasInternet => _hasInternet;

  final List<WsMessageCallback> _listeners = [];
  final List<Map<String, dynamic>> _queue  = [];

  String? _pendingFcmToken;

  bool get connected  => _connected;
  bool get connecting => _connecting;

  WsService() {
    Connectivity().onConnectivityChanged.listen((List<ConnectivityResult> results) {
      final hasConn = !results.contains(ConnectivityResult.none);
      if (_hasInternet != hasConn) {
        _hasInternet = hasConn;
        notifyListeners();
        if (_hasInternet) {
          if (_channel != null) {
            _channel!.sink.close();
            _cleanup();
          }
          reconnectIfNeeded();
        } else {
          _cleanup();
        }
      }
    });
    Connectivity().checkConnectivity().then((List<ConnectivityResult> results) {
      _hasInternet = !results.contains(ConnectivityResult.none);
      notifyListeners();
    });
  }

  void addListener2(WsMessageCallback cb) {
    if (!_listeners.contains(cb)) {
      _listeners.add(cb);
    }
  }
  
  void removeListener2(WsMessageCallback cb) {
    _listeners.remove(cb);
  }

  void connect(String token) {
    _token = token;
    _reconnectAttempts = 0;
    _doConnect();
  }

  void reconnectIfNeeded() {
    if (!_connected && !_connecting && _token != null) {
      _doConnect();
    }
  }

  Future<void> _doConnect() async {
    if (_connecting || _connected || _token == null) return;
    if (!_hasInternet) return;

    _connecting = true;
    notifyListeners();

    IOWebSocketChannel? attempt;
    try {
      final uri = Uri.parse('${AppConstants.wsUrl}?token=${Uri.encodeComponent(_token!)}');
      final thisChannel = IOWebSocketChannel.connect(
        uri,
        pingInterval: const Duration(seconds: 20),
      );
      attempt = thisChannel;
      _channel = thisChannel;

      await thisChannel.ready.timeout(const Duration(seconds: 10));

      // Пока ждали, соединение могли отменить (_cleanup) или заменить новой попыткой.
      // Раньше здесь вешался второй listen на ЧУЖОЙ канал -> StateError -> разрыв
      // рабочего соединения.
      if (!_connecting || !identical(_channel, thisChannel)) {
        try { thisChannel.sink.close(); } catch (_) {}
        return;
      }

      thisChannel.stream.listen(
        (dynamic m) { if (identical(_channel, thisChannel)) _onMessage(m); },
        onError: (Object e) { if (identical(_channel, thisChannel)) _onError(e); },
        onDone: () { if (identical(_channel, thisChannel)) _onDone(); },
        cancelOnError: true,
      );

      _setConnected();
    } catch (e) {
      // Ошибка устаревшей попытки не должна трогать актуальное соединение
      if (attempt != null && !identical(_channel, attempt)) {
        try { attempt.sink.close(); } catch (_) {}
        return;
      }
      _onError(e);
    }
  }

  void disconnect() {
    _token = null;
    _cleanup();
  }

  void pauseConnection() {
    _cleanup();
  }

  /// Проверка, что сокет реально жив (а не «полуоткрыт» после смены сети/блокировки).
  /// Вызывается при возврате в приложение: шлём ping и, если pong не пришёл за 4 с,
  /// сразу пересоздаём соединение, не дожидаясь штатных 30 + 10 секунд.
  void verifyAlive() {
    if (_token == null) return;
    if (!_connected || _channel == null) {
      reconnectIfNeeded();
      return;
    }
    _pongTimer?.cancel();
    send({'type': 'ping'});
    _pongTimer = Timer(const Duration(seconds: 4), () {
      debugPrint('$_tag verifyAlive: pong не получен, переподключаемся');
      _cleanup();
      _reconnectAttempts = 0;
      _doConnect();
    });
  }

  void _cleanup() {
    _connecting = false;
    _connected  = false;
    _pingTimer?.cancel();
    _pongTimer?.cancel();
    _reconnectTimer?.cancel();
    _channel?.sink.close();
    _channel = null;
    notifyListeners();
  }

  void _setConnected() {
    _connecting = false;
    _connected  = true;
    if (appInForeground && activeChat != null) {
      Future.delayed(const Duration(milliseconds: 200), () => send({'type': 'active_chat', 'target': activeChat}));
    }
    _reconnectAttempts = 0;
    
    if (_pendingFcmToken != null) {
      send({'type': 'fcm_token', 'token': _pendingFcmToken});
      _pendingFcmToken = null;
    }

    _flushQueue();
    _startPing();
    notifyListeners();
  }

  void _onError(dynamic error) {
    _cleanup();
    _scheduleReconnect();
  }

  void _onDone() {
    _cleanup();
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_token == null) return;
    _reconnectTimer?.cancel();
    _reconnectAttempts++;
    
    int baseDelayMs = math.pow(2, _reconnectAttempts).toInt() * 1000;
    int jitterMs = math.Random().nextInt(1000);
    int delayMs = (baseDelayMs + jitterMs).clamp(1000, 60000);
    
    _reconnectTimer = Timer(Duration(milliseconds: delayMs), _doConnect);
  }

  void _startPing() {
    _pingTimer?.cancel();
    _pongTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 30), (timer) {
      if (_connected && _channel != null) {
        send({'type': 'ping'});
        _pongTimer?.cancel();
        _pongTimer = Timer(const Duration(seconds: 10), () {
          _channel?.sink.close();
        });
      }
    });
  }

  void send(Map<String, dynamic> data) {
    if (!_connected || _channel == null) {
      final type = data['type'];
      if (type == 'msg' || type == 'typing_text') return;
      
      if (type is String && type.startsWith('call_')) {
        if (type == 'call_end' || type == 'call_ping' || type == 'call_received' || type == 'call_answer' || type == 'call_ice') {
          // ИСПРАВЛЕНИЕ: Удаляем дубликаты пингов из очереди при холодном старте
          if (type == 'call_ping' || type == 'call_received') {
            _queue.removeWhere((msg) => msg['type'] == type && msg['target'] == data['target']);
          }
          _queue.add(data);
          // ФИКС: если сокет закрыт (например, приложение было свернуто в фон,
          // пока звонков не было, и pauseConnection() разорвал соединение),
          // сообщение о звонке (в частности call_end при отклонении звонка
          // из уведомления в фоне) иначе навсегда останется висеть в очереди
          // и никогда не будет отправлено собеседнику. Поэтому сразу пытаемся
          // восстановить соединение — как только оно установится,
          // _setConnected() вызовет _flushQueue() и очередь уйдет на сервер.
          reconnectIfNeeded();
          return;
        }
        return;
      }
      
      _queue.add(data);
      return;
    }
    try {
      final msg = jsonEncode(data);
      _channel!.sink.add(msg);
      
      // ИСПРАВЛЕНИЕ: Подсчет отправленного трафика (вебсокеты)
      SharedPreferences.getInstance().then((p) {
        final tx = p.getInt('tx_bytes') ?? 0;
        p.setInt('tx_bytes', tx + msg.length);
      });

    } catch (e) {
      debugPrint('$_tag send error: $e');
    }
  }

  void _flushQueue() {
    if (_queue.isEmpty) return;
    final toSend = List<Map<String, dynamic>>.from(_queue);
    _queue.clear();
    for (final msg in toSend) {
      send(msg);
    }
  }

  void _onMessage(dynamic message) {
    try {
      final msgStr = message as String;
      
      // ИСПРАВЛЕНИЕ: Подсчет полученного трафика (вебсокеты)
      SharedPreferences.getInstance().then((p) {
        final rx = p.getInt('rx_bytes') ?? 0;
        p.setInt('rx_bytes', rx + msgStr.length);
      });

      final data = jsonDecode(msgStr) as Map<String, dynamic>;
      final type = data['type'] as String? ?? '';

      if (_connecting) {
        _setConnected();
      }

      if (type == 'pong') {
        _pongTimer?.cancel();
        return;
      }
      
      if (type == 'ping') {
        send({'type': 'pong'});
        return;
      }

      final currentListeners = List<WsMessageCallback>.from(_listeners);
      for (final cb in currentListeners) {
        cb(data);
      }
    } catch (e, st) {
      debugPrint('$_tag JSON parse error: $e\n$st');
    }
  }

  void setFcmToken(String fcmToken) {
    if (_connected) {
      send({'type': 'fcm_token', 'token': fcmToken});
    } else {
      _pendingFcmToken = fcmToken;
    }
  }

  @override
  void dispose() {
    disconnect();
    super.dispose();
  }
}
