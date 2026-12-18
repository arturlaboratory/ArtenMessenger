import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../main.dart' show flutterLocalNotificationsPlugin;
import '../utils/constants.dart';
import '../utils/globals.dart';
import 'call_service.dart';

String? activeChat;
bool appInForeground = false;

class NotificationService extends ChangeNotifier {
  final _msgActionCtrl = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get messageActions => _msgActionCtrl.stream;

  bool _initialized = false;
  String? _authToken;
  
  String? pendingChatContact;
  Map<String, dynamic>? pendingShareAction;

  void emitMessageAction(Map<String, dynamic> action) {
    if (!_msgActionCtrl.hasListener) {
      final act = action['action'];
      if (act == 'share_files' || act == 'share_text') {
        pendingShareAction = action;
      } else if (act == 'open_chat') {
        pendingChatContact = action['contact'];
      }
    }
    _msgActionCtrl.add(action);
  }

  Future<void> showLocalNotificationForMessage({required String sender, required Map<String, dynamic> data}) async {
    if (appInForeground && activeChat != null && activeChat!.toLowerCase() == sender.toLowerCase()) {
      return;
    }
    await _showNotificationWithFetch(sender: sender, data: data);
  }

  Future<void> init(String token) async {
    _authToken = token;
    if (_initialized) return;
    // Помечаем СРАЗУ и подписываемся на onMessage ДО любых await: пока приложение на
    // переднем плане (в т.ч. поверх экрана блокировки), FCM-сообщения доставляются
    // только в onMessage. Если подписки ещё нет — call_end теряется безвозвратно.
    _initialized = true;

    FirebaseMessaging.onMessage.listen((RemoteMessage msg) async {
      final type = msg.data['type'] ?? 'msg';
      final sender = msg.data['sender'] ?? msg.data['from'] ?? msg.data['username'] ?? '';

      try {
        const storage = FlutterSecureStorage();
        final cachedMe = await storage.read(key: 'cached_me');
        if (cachedMe != null) {
          final meData = jsonDecode(cachedMe);
          if (meData['username']?.toString().toLowerCase() == sender.toLowerCase()) return;
        }
      } catch (_) {}

      if (type == 'call_end') {
        final String endedCallId = msg.data['call_id']?.toString() ?? '';
        final currentCtx = navigatorKey.currentContext;
        final CallService? cs = currentCtx?.read<CallService>();

        // Пуш "call_end" про ДРУГОЙ звонок (например, второй абонент, которому мы
        // ответили "занято", положил трубку) не должен гасить гудки, баннер и
        // lockscreen ТЕКУЩЕГО звонка.
        final bool isOtherCall = endedCallId.isNotEmpty && cs != null &&
            cs.callId != null && cs.callId != endedCallId;

        if (!isOtherCall) {
          flutterLocalNotificationsPlugin.cancel(888888);
          const channel = MethodChannel('ru.arturnet.mess/system');
          try { channel.invokeMethod('stopTone'); } catch (_) {}
          try { channel.invokeMethod('clearOverLockscreen'); } catch (_) {}
        }

        // Сервер на call_end шлёт и push (без поля "reason"), и сообщение по WebSocket
        // (с "reason": "busy"/"timeout"/...). Раньше push игнорировался, пока
        // WebSocket числился подключённым — но при плохой связи сокет бывает
        // «полуоткрытым»: connected == true, а данные давно не ходят. Тогда call_end
        // не доходил ни по одному каналу: экран блокировки очищался (код выше),
        // а CallService навсегда оставался в «Переподключение / Установка медиа».
        // Теперь push завершает ТЕКУЩИЙ звонок всегда. Дубль из WebSocket безопасен:
        // handleCallEnd() идемпотентен, а предупреждение «Линия занята» показывается
        // ещё до проверки status == idle, поэтому не теряется.
        if (cs != null && cs.callId != null && cs.callId == endedCallId) {
          cs.handleCallEnd(msg.data);
        }
        return;
      }

      if (type == 'call') return;
      if (msg.data['media_type'] == 'call') return;

      if (type == 'self_read') {
        if (sender.isNotEmpty) flutterLocalNotificationsPlugin.cancel(sender.hashCode.abs());
        return;
      }

      if (type == 'del' || type == 'edit' || type == 'read') {
        if ((type == 'del' || type == 'edit') && sender.isNotEmpty) {
          _updateNotificationIfActive(sender);
        }
        return;
      }

      if (appInForeground && activeChat != null && activeChat!.toLowerCase() == sender.toLowerCase()) {
        return;
      }
      
      _showNotificationWithFetch(sender: sender, data: msg.data);
    });

    try {
      await FirebaseMessaging.instance.requestPermission(alert: true, badge: true, sound: true);
    } catch (_) {}
  }

  void setAuthToken(String token) {
    _authToken = token;
  }

  Future<void> _updateNotificationIfActive(String sender) async {
    if (!Platform.isAndroid || _authToken == null || _authToken!.isEmpty) return;
    try {
      final androidPlugin = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
      if (androidPlugin != null) {
        final activeNotifs = await androidPlugin.getActiveNotifications();
        if (activeNotifs.any((n) => n.id == sender.hashCode.abs())) {
          final result = await fetchLatestMessages(_authToken!, sender);
          if (result.ids != null) {
            if (result.ids!.isNotEmpty) {
              await flutterLocalNotificationsPlugin.show(
                sender.hashCode.abs(), result.title, result.body,
                const NotificationDetails(
                  android: AndroidNotificationDetails(
                    'messages_channel', 'Сообщения', 
                    importance: Importance.max, priority: Priority.max, 
                    visibility: NotificationVisibility.private,
                    color: Color(0xFF22C55E),
                    sound: RawResourceAndroidNotificationSound('notification'),
                    playSound: true,
                  )
                ),
                payload: 'chat:$sender',
              );
            } else {
              await flutterLocalNotificationsPlugin.cancel(sender.hashCode.abs());
            }
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _showNotificationWithFetch({required String sender, required Map<String, dynamic> data}) async {
    String n = data['nickname'] ?? '';
    String d = data['display_name'] ?? '';
    String title = n.isNotEmpty ? n : (d.isNotEmpty ? d : sender);
    
    // ИСПРАВЛЕНИЕ: Пытаемся вытащить максимум информации прямо из пуша на случай, 
    // если сеть так и не появится и fetchLatestMessages завершится ошибкой.
    String text = data['text'] ?? '';
    String media = data['media_type'] ?? '';
    String body = text.isNotEmpty ? text : (
      media.contains('audio') ? '🎤 Голосовое' : 
      media.contains('image') ? '🖼 Фото' : 
      media.contains('video') ? '🎬 Видео' : 
      (media.isNotEmpty ? '📎 Файл' : 'Новое сообщение')
    );
    
    List<int> deliveredIds = [];

    if (_authToken != null && _authToken!.isNotEmpty) {
      try {
        final result = await fetchLatestMessages(_authToken!, sender);
        if (result.ids != null && result.ids!.isNotEmpty) {
          title = result.title;
          body = result.body;
          deliveredIds = result.ids!;
        }
      } catch (_) {}
    }

    await flutterLocalNotificationsPlugin.show(
      sender.hashCode.abs(),
      title,
      body,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'messages_channel', 'Сообщения',
          importance: Importance.max,
          priority: Priority.max,
          visibility: NotificationVisibility.private,
          color: Color(0xFF22C55E),
          sound: RawResourceAndroidNotificationSound('notification'),
          playSound: true,
        ),
      ),
      payload: 'chat:$sender',
    );

    if (deliveredIds.isNotEmpty && _authToken != null) {
      sendDeliveryReportStatic(_authToken!, deliveredIds);
    }
  }

  static Future<({String title, String body, List<int>? ids})> fetchLatestMessages(String token, String fallbackSender) async {
    String title = fallbackSender;
    String body = 'Новое сообщение';
    List<int>? ids;

    debugPrint('[FCM_BG] START fetchLatestMessages. Token isEmpty: ${token.isEmpty}');

    for (int attempt = 1; attempt <= 3; attempt++) {
      try {
        debugPrint('[FCM_BG] Attempt $attempt: Sending GET request...');
        final resp = await http.get(
          Uri.parse('${AppConstants.baseUrl}/api/push/latest?token=${Uri.encodeComponent(token)}'),
          headers: {'Authorization': 'Bearer $token'},
        ).timeout(const Duration(seconds: 15));

        debugPrint('[FCM_BG] Attempt $attempt: HTTP Status: ${resp.statusCode}, Body: ${resp.body}');

        if (resp.statusCode == 200) {
          final allMessages = jsonDecode(resp.body) as List;
          
          final messages = allMessages.where((m) {
            final s = (m['sender'] ?? m['from'] ?? m['username'] ?? '').toString();
            return s.toLowerCase() == fallbackSender.toLowerCase();
          }).toList();

          ids = messages.map((m) => m['id'] as int).toList();
          debugPrint('[FCM_BG] Parsed ${messages.length} messages for $fallbackSender');

          if (messages.isNotEmpty) {
            final firstMsg = messages[0];
            
            String n = firstMsg['nickname'] ?? '';
            String d = firstMsg['display_name'] ?? '';
            title = n.isNotEmpty ? n : (d.isNotEmpty ? d : fallbackSender);
            
            if (messages.length == 1) {
              final text = firstMsg['text'] ?? '';
              final media = firstMsg['media_type'] ?? '';
              if (media == 'call') {
                body = '☎ Звонок';
              } else {
                body = text.isNotEmpty ? text : media.contains('audio') ? '🎤 Голосовое' : media.contains('image') ? '🖼 Фото' : media.contains('video') ? '🎬 Видео' : '📎 Файл';
              }
            } else {
              body = '${messages.length} новых сообщений';
            }
          }
          break; // Успешно загрузили, выходим
        }
      } catch (e, stack) {
        debugPrint('[FCM_BG] Exception on attempt $attempt: $e');
        if (attempt == 3) {
          debugPrint('[FCM_BG] Stacktrace: $stack');
          break; 
        }
        await Future.delayed(const Duration(seconds: 2));
      }
    } 
    return (title: title, body: body, ids: ids);
  }

  static Future<void> sendDeliveryReportStatic(String token, List<int> ids) async {
    // ИСПРАВЛЕНИЕ: Пытаемся отправить галочку 3 раза с интервалами, если сеть "моргает"
    for (int i = 0; i < 3; i++) {
      try {
        final resp = await http.post(
          Uri.parse('${AppConstants.baseUrl}/api/push/delivered'),
          headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer $token'},
          body: jsonEncode({'ids': ids}),
        ).timeout(const Duration(seconds: 10));
        
        if (resp.statusCode == 200) break; // Успешно отправлено
      } catch (_) {
        await Future.delayed(const Duration(seconds: 2)); // Пауза перед повтором
      }
    }
  }

  @override
  void dispose() {
    _msgActionCtrl.close();
    super.dispose();
  }
}
