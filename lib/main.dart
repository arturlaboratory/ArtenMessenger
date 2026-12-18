import 'utils/permission_guard.dart';
import 'utils/net_config.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';
import 'dart:typed_data';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:provider/provider.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/io.dart';

import 'firebase_options.dart';
import 'screens/splash_screen.dart';
import 'screens/login_screen.dart';
import 'screens/home_screen.dart';
import 'screens/call_screen.dart';
import 'services/auth_service.dart';
import 'services/call_service.dart';
import 'services/chat_service.dart';
import 'services/media_sync_service.dart';
import 'services/ws_service.dart';
import 'services/notification_service.dart';
import 'services/db_service.dart';
import 'models/chat.dart';
import 'utils/app_cache_manager.dart';
import 'utils/theme.dart';
import 'utils/globals.dart';
import 'utils/constants.dart';
import 'utils/helpers.dart';

final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin = FlutterLocalNotificationsPlugin();
const String callChannelId = 'call_channel_v16';
bool _isNotificationActionProcessing = false;

Future<void> _createCallChannel() async {
  final plugin = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
  if (plugin != null) {
    await plugin.createNotificationChannel(const AndroidNotificationChannel(
      callChannelId, 'Входящие звонки', description: 'Уведомления о входящих звонках',
      importance: Importance.max, 
      playSound: false, 
      enableVibration: false, 
      ledColor: Color(0xFF4CAF50),
    ));
  }
}

@pragma('vm:entry-point')
void notificationTapBackground(NotificationResponse details) async {
  WidgetsFlutterBinding.ensureInitialized();
  await NetConfig.load();
  if (details.actionId == 'DECLINE') {
    final plugin = FlutterLocalNotificationsPlugin();
    await plugin.cancel(888888);

    // ФИКС: останавливаем нативный рингтон немедленно, не дожидаясь
    // основного изолята. Нативный листенер в MessagingService.onCreate()
    // следит за флагом "flutter.is_call_active" и сам вызывает
    // CallAudioManager.stopTone(), когда флаг становится false —
    // это единственный способ достучаться до рингтона из фонового
    // изолята, у которого нет MethodChannel к MainActivity (когда
    // приложение было полностью закрыто/убито системой).
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('is_call_active', false);
    } catch (e) { debugPrint('Background stopTone (prefs) error: $e'); }

    final payload = details.payload ?? '';
    if (payload.startsWith('incoming_call:')) {
      try {
        final jsonStr = payload.substring('incoming_call:'.length);
        final data = jsonDecode(jsonStr);

        // Доп. защита: помечаем звонок отменённым, чтобы повторный/
        // задублированный пуш "call" не перезапустил рингтон повторно.
        final callId = data['call_id']?.toString() ?? '';
        if (callId.isNotEmpty) {
          try {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setBool('cancelled_call_$callId', true);
          } catch (_) {}
        }

        final SendPort? sendPort = IsolateNameServer.lookupPortByName('call_action_port');
        if (sendPort != null) {
          sendPort.send({'action': 'decline', 'data': data});
          return;
        }
        const storage = FlutterSecureStorage();
        final token = await storage.read(key: 'auth_token') ?? '';
        if (token.isNotEmpty) {
          final ws = IOWebSocketChannel.connect(Uri.parse('${AppConstants.wsUrl}?token=${Uri.encodeComponent(token)}'));
          await ws.ready.timeout(const Duration(seconds: 4)).catchError((_) {});
          ws.sink.add(jsonEncode({'type': 'call_end', 'target': data['sender'], 'call_id': data['call_id']}));
          await Future.delayed(const Duration(seconds: 2));
          await ws.sink.close();
        }
      } catch (e) { debugPrint('Background decline error: $e'); }
    }
  }
}

// Звонит ТОЛЬКО тот, кто успел первым. Все остальные входящие (пока идёт разговор
// или уже звонит другой вызов) сразу получают "Занято", а нам приходит
// уведомление "Пропущенный вызов". Вызывается из фонового изолята FCM.
Future<void> _rejectBusyInBackground(RemoteMessage message, String sender, String callId) async {
  // Если главный Flutter-изолят жив (а он жив: именно там сейчас показан экран
  // текущего звонка), отправляем "занято" через НЕГО, по уже открытому
  // WebSocket-соединению — и не трогаем сеть из фонового изолята вовсе.
  // Раньше здесь всегда открывалось ВТОРОЕ WS-соединение тем же токеном, а сервер
  // при новом соединении с тем же токеном закрывает старое — то есть рвал именно
  // то соединение, через которое пользователь мгновением позже нажимал
  // "Отклонить" для первого, уже идущего звонка, и это "Отклонить" терялось.
  final SendPort? mainIsolatePort = IsolateNameServer.lookupPortByName('call_action_port');
  if (mainIsolatePort != null) {
    mainIsolatePort.send({'action': 'send_busy_reject', 'data': message.data});
    return;
  }

  // Главного изолята нет (приложение полностью выгружено из памяти) — второго
  // звонящего звонка на экране быть не может, конкурировать не с чем,
  // временное соединение здесь безопасно.
  try {
    const storage = FlutterSecureStorage();
    final token = await storage.read(key: 'auth_token') ?? '';
    if (token.isNotEmpty && callId.isNotEmpty && sender.isNotEmpty) {
      final ws = IOWebSocketChannel.connect(Uri.parse('${AppConstants.wsUrl}?token=${Uri.encodeComponent(token)}'));
      await ws.ready.timeout(const Duration(seconds: 3));
      ws.sink.add(jsonEncode({'type': 'call_end', 'target': sender, 'call_id': callId, 'reason': 'busy'}));
      await Future.delayed(const Duration(milliseconds: 500));
      await ws.sink.close();
    }
  } catch (e) {
    debugPrint('Background busy reject WS error: $e');
  }

  try {
    if (sender.isEmpty) return;
    String n = message.data['nickname'] ?? '';
    String d = message.data['display_name'] ?? '';
    try {
      if (n.isEmpty || d.isEmpty) {
        await DbService().db.timeout(const Duration(seconds: 1));
        final chats = await DbService().getChats().timeout(const Duration(seconds: 1));
        final chat = chats.firstWhere((c) => c.contact.toLowerCase() == sender.toLowerCase(), orElse: () => Chat(contact: sender));
        if (n.isEmpty) n = chat.nickname;
        if (d.isEmpty) d = chat.displayName;
      }
    } catch (e) {
      debugPrint('Background DB lock avoided: $e');
    }
    final String title = n.isNotEmpty ? n : (d.isNotEmpty ? d : sender);

    const androidInit = AndroidInitializationSettings('@drawable/ic_notification');
    await flutterLocalNotificationsPlugin.initialize(
      const InitializationSettings(android: androidInit),
      onDidReceiveBackgroundNotificationResponse: notificationTapBackground,
    );
    await flutterLocalNotificationsPlugin.show(
      sender.hashCode.abs(),
      title,
      'Пропущенный вызов',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'missed_call_channel',
          'Пропущенные вызовы',
          importance: Importance.defaultImportance,
          color: Color(0xFFF44336),
        ),
      ),
      payload: 'chat:$sender',
    );
  } catch (e) {
    debugPrint('Background busy missed-call notification error: $e');
  }
}

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  WidgetsFlutterBinding.ensureInitialized();
  await NetConfig.load();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  final type = message.data['type'] ?? 'msg';
  final sender = message.data['sender'] ?? message.data['from'] ?? message.data['username'] ?? '';

  try {
    const storage = FlutterSecureStorage();
    final cachedMe = await storage.read(key: 'cached_me');
    if (cachedMe != null) {
      final meData = jsonDecode(cachedMe);
      if (meData['username']?.toString().toLowerCase() == sender.toLowerCase()) return;
    }
  } catch (_) {}

  if (type == 'self_read') {
    // Я прочитал чат на другом устройстве: только гасим уведомление, галочки НЕ трогаем
    if (sender.isNotEmpty) await flutterLocalNotificationsPlugin.cancel(sender.hashCode.abs());
    return;
  }

  if (type == 'del' || type == 'edit' || type == 'read') {
    final idStr = message.data['id'];
    
    if (idStr != null) {
      final id = int.tryParse(idStr.toString());
      if (id != null) {
        final db = await DbService().db;
        
        if (type == 'del') {
          await db.delete('messages', where: 'id = ?', whereArgs: [id]);
        } 
        else if (type == 'edit') {
          final newText = message.data['text'] ?? '';
          final newMediaUrl = message.data['media_url'] ?? '';
          final newMediaType = message.data['media_type'] ?? '';
          
          Map<String, dynamic> updates = {
            'text': newText, 
            'media_url': newMediaUrl, 
            'media_type': newMediaType, 
            'is_edited': 1
          };
          
          // ДОБАВЛЕНО: обновляем время в фоне (когда приложение убито)
          if (message.data['timestamp'] != null) {
             try {
               String s = message.data['timestamp'].toString();
               if (!s.contains('Z') && !s.contains('+') && s.length > 10) s = '${s}Z';
               updates['timestamp'] = DateTime.parse(s).toUtc().toIso8601String();
             } catch (_) {}
          }

          await db.update(
            'messages', 
            updates,
            where: 'id = ?', 
            whereArgs: [id]
          );
        } 
        else if (type == 'read') {
          // Push «read» = собеседник (sender) прочитал МОИ сообщения до id включительно.
          // Раньше тут стояло:
          //   UPDATE ... WHERE id <= ? AND (sender = ? OR receiver = ?)
          // — без привязки к паре «я -> собеседник» и без отсечения pending/чужих id,
          // из-за чего в БД ложно появлялись «прочитанные» сообщения, которые потом
          // сервер возвращал непрочитанными (синие галочки, мигающие и гаснущие).
          try {
            String me = '';
            try {
              const st = FlutterSecureStorage();
              final cm = await st.read(key: 'cached_me');
              if (cm != null) me = (jsonDecode(cm)['username'] ?? '').toString();
            } catch (_) {}

            if (me.isNotEmpty && sender.isNotEmpty && id > 0 && id < 100000000000) {
              bool applies = false; // нет опорного сообщения — не рискуем красить галочки
              final anchor = await db.query('messages', columns: ['sender'], where: 'id = ?', whereArgs: [id], limit: 1);
              // Если опорное сообщение известно, оно обязано быть МОИМ исходящим.
              if (anchor.isNotEmpty) {
                applies = ((anchor.first['sender'] as String?) ?? '').toLowerCase() == me.toLowerCase();
              }
              if (applies) {
                await db.update(
                  'messages',
                  {'is_read': 1, 'is_delivered': 1},
                  where: 'id <= ? AND LOWER(sender) = ? AND LOWER(receiver) = ? AND COALESCE(is_pending, 0) = 0 AND COALESCE(is_read, 0) = 0',
                  whereArgs: [id, me.toLowerCase(), sender.toLowerCase()],
                );
              }
            }
          } catch (e) {
            debugPrint('Background read receipt error: $e');
          }
          if (sender.isNotEmpty) {
            await flutterLocalNotificationsPlugin.cancel(sender.hashCode.abs());
          }
          return;
        }

        if ((type == 'del' || type == 'edit') && sender.isNotEmpty && Platform.isAndroid) {
          final androidPlugin = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
          if (androidPlugin != null) {
            try {
              final activeNotifs = await androidPlugin.getActiveNotifications();
              if (activeNotifs.any((n) => n.id == sender.hashCode.abs())) {
                const storage = FlutterSecureStorage();
                final token = await storage.read(key: 'auth_token') ?? '';
                if (token.isNotEmpty) {
                  final result = await NotificationService.fetchLatestMessages(token, sender);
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
            } catch (e) {
               debugPrint('Error updating notification: $e');
            }
          }
        }
      }
    }
    return;
  }

 if (type == 'call_end') {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    final String callId = (message.data['call_id'] ?? '').toString();
    final String activeCallId = prefs.getString('active_call_id') ?? '';
    final String bannerCallId = prefs.getString('last_notified_call_id') ?? '';

    // Флаг "идёт звонок" сбрасываем, только если пуш относится именно к этому звонку.
    // Раньше он сбрасывался безусловно: чужой call_end (второй абонент, которому
    // ответили "занято") обнулял состояние текущего звонка.
    if (callId.isEmpty || activeCallId.isEmpty || activeCallId == callId) {
      await prefs.setBool('is_call_active', false);
    }
    if (callId.isNotEmpty) {
      await prefs.setBool('cancelled_call_$callId', true);
    }

    // Баннер 888888 принадлежит последнему показанному звонку — чужой call_end его не трогает
    final bool touchesBanner = callId.isEmpty || bannerCallId.isEmpty || bannerCallId == callId;

    bool wasRinging = false;
    if (touchesBanner) {
      final androidPlugin = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
      if (androidPlugin != null) {
        try {
          final activeNotifs = await androidPlugin.getActiveNotifications();
          wasRinging = activeNotifs.any((n) => n.id == 888888);
        } catch (_) {}
      }
    }

    if (touchesBanner) {
      await flutterLocalNotificationsPlugin.cancel(888888);
    }

    if (wasRinging) {
      final sender = message.data['sender'] ?? 'Неизвестный';
      
      String n = message.data['nickname'] ?? '';
      String d = message.data['display_name'] ?? '';
      try {
        if (n.isEmpty || d.isEmpty) {
          await DbService().db.timeout(const Duration(seconds: 1));
          final chats = await DbService().getChats().timeout(const Duration(seconds: 1));
          final chat = chats.firstWhere((c) => c.contact.toLowerCase() == sender.toLowerCase(), orElse: () => Chat(contact: sender));
          if (n.isEmpty) n = chat.nickname;
          if (d.isEmpty) d = chat.displayName;
        }
      } catch (e) {
        debugPrint('Background DB lock avoided: $e');
      }
      String title = n.isNotEmpty ? n : (d.isNotEmpty ? d : sender);

      await flutterLocalNotificationsPlugin.show(
        sender.hashCode.abs(), title, 'Пропущенный вызов',
        const NotificationDetails(android: AndroidNotificationDetails('missed_call_channel', 'Пропущенные вызовы', importance: Importance.defaultImportance, color: Color(0xFFF44336))),
        payload: 'chat:$sender',
      );
    }
    
    final SendPort? sendPort = IsolateNameServer.lookupPortByName('call_action_port');
    if (sendPort != null) {
      sendPort.send({'action': 'end_call_from_push', 'data': message.data});
    }
    return;
  }

  final prefs = await SharedPreferences.getInstance();

if (type == 'call') {
    final currentCallId = message.data['call_id'] ?? '';

    // ОПТИМИЗАЦИЯ: Сначала делаем быструю проверку на отмену, ДО паузы
    if (currentCallId.isNotEmpty) {
      final callTimestamp = int.tryParse(currentCallId);
      if (callTimestamp != null && DateTime.now().millisecondsSinceEpoch - callTimestamp > 45000) {
        try { const MethodChannel('ru.arturnet.mess/system').invokeMethod('stopTone'); } catch (_) {}
        return; 
      }
      await prefs.reload();
      if (prefs.getBool('cancelled_call_$currentCallId') == true) {
        try { const MethodChannel('ru.arturnet.mess/system').invokeMethod('stopTone'); } catch (_) {}
        return;
      }
    }

    // Звонит ТОЛЬКО тот, кто успел первым. Если нативный рингтон уже играет для
    // ДРУГОГО звонка — этому сразу шлём "Занято" (без баннера и без задержки).
    if (currentCallId.isNotEmpty) {
      final String ringingId = prefs.getString('ringing_call_id') ?? '';
      final int ringingSince = prefs.getInt('ringing_since') ?? 0;
      if (ringingId.isNotEmpty &&
          ringingId != currentCallId &&
          ringingSince > 0 &&
          DateTime.now().millisecondsSinceEpoch - ringingSince < 20000) {
        await _rejectBusyInBackground(message, sender, currentCallId);
        return;
      }
    }

    // Паузу делаем ТОЛЬКО для актуального (живого) вызова, чтобы флаги успели записаться
    await Future.delayed(const Duration(milliseconds: 400));
    await prefs.reload();

    bool isCallActive = prefs.getBool('is_call_active') ?? false;
    if (isCallActive) {
      final since = prefs.getInt('call_active_since') ?? 0;
      // Окно короткое НЕ потому что разговор не может длиться дольше — CallService
      // обновляет call_active_since heartbeat'ом каждые 8 секунд, пока звонок реально
      // идёт, так что живой (даже долгий) звонок это окно никогда не "проскочит".
      if (since > 0 && DateTime.now().millisecondsSinceEpoch - since < 20000) {
        final String activeId = prefs.getString('active_call_id') ?? '';
        if (currentCallId.isNotEmpty && activeId == currentCallId) {
          // Это тот же самый звонок, который мы уже обрабатываем (скорее всего через WS).
          // Пропускаем отбой "занято" и идём дальше, чтобы показать уведомление (т.к. мы в фоне).
        } else {
          // Идёт ДРУГОЙ разговор — новому сразу "Занято".
          // (stopTone здесь НЕ вызываем: это убило бы гудки текущего звонка)
          await _rejectBusyInBackground(message, sender, currentCallId);
          return;
        }
      }
    }

    if (currentCallId.isNotEmpty) {
      // Тот же приём: если главный изолят жив, шлём "call_received" через его
      // WsService, не открывая второе конкурирующее WS-соединение тем же токеном.
      final SendPort? mainIsolatePort = IsolateNameServer.lookupPortByName('call_action_port');
      if (mainIsolatePort != null) {
        mainIsolatePort.send({
          'action': 'call_received_from_push',
          'data': {'sender': sender, 'call_id': currentCallId},
        });
      } else {
        const storage = FlutterSecureStorage();
        final token = await storage.read(key: 'auth_token') ?? '';
        if (token.isNotEmpty) {
          try {
            final ws = IOWebSocketChannel.connect(Uri.parse('${AppConstants.wsUrl}?token=${Uri.encodeComponent(token)}'));
            await ws.ready.timeout(const Duration(seconds: 3));
            ws.sink.add(jsonEncode({'type': 'call_received', 'target': sender, 'call_id': currentCallId}));
            await Future.delayed(const Duration(milliseconds: 500));
            await ws.sink.close();
          } catch (e) {
            debugPrint('Background WS call_received error: $e');
          }
        }
      }
    }

    final lastCallId = prefs.getString('last_notified_call_id') ?? '';
    final isRepeatCallId = currentCallId.isNotEmpty && currentCallId == lastCallId;

    String n = message.data['nickname'] ?? '';
    String d = message.data['display_name'] ?? '';

    try {
      if (n.isEmpty || d.isEmpty) {
        await DbService().db.timeout(const Duration(seconds: 1));
        final chats = await DbService().getChats().timeout(const Duration(seconds: 1));
        final chat = chats.firstWhere((c) => c.contact.toLowerCase() == sender.toLowerCase(), orElse: () => Chat(contact: sender));
        if (n.isEmpty) n = chat.nickname;
        if (d.isEmpty) d = chat.displayName;
      }
    } catch (e) {
      debugPrint('Background DB lock avoided: $e');
    }
    
    String title = n.isNotEmpty ? n : (d.isNotEmpty ? d : sender);

    const androidInit = AndroidInitializationSettings('@drawable/ic_notification');
    await flutterLocalNotificationsPlugin.initialize(const InitializationSettings(android: androidInit), onDidReceiveBackgroundNotificationResponse: notificationTapBackground);
    await _createCallChannel();

    if (isRepeatCallId) {
      bool notifAlreadyActive = false;
      final androidPluginCheck = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
      if (androidPluginCheck != null) {
        try {
          final activeNotifs = await androidPluginCheck.getActiveNotifications();
          notifAlreadyActive = activeNotifs.any((n) => n.id == 888888);
        } catch (_) {}
      }
      if (notifAlreadyActive) return;
    }
    if (currentCallId.isNotEmpty) {
      await prefs.setString('last_notified_call_id', currentCallId);
    }

   bool isVideo = message.data['video'] == 'true' || message.data['video'] == true;
    String bodyText = isVideo ? 'Входящий видеозвонок' : 'Входящий звонок';
    final androidDetails = AndroidNotificationDetails(
      callChannelId, 'Входящие звонки', importance: Importance.max, priority: Priority.max,
      fullScreenIntent: true, category: AndroidNotificationCategory.call, visibility: NotificationVisibility.public,
      ongoing: true, autoCancel: false, 
      playSound: false, 
      enableVibration: false, 
      additionalFlags: Int32List.fromList([4]),
      actions: [
        const AndroidNotificationAction('DECLINE', 'Отклонить', titleColor: Color(0xFFF44336), showsUserInterface: false, cancelNotification: true),
        AndroidNotificationAction('ACCEPT', isVideo ? 'Ответить с видео' : 'Принять', titleColor: const Color(0xFF4CAF50), showsUserInterface: true),
      ],
    );

    final payloadData = jsonEncode(message.data);
    
    await prefs.reload();
    if (currentCallId.isNotEmpty && prefs.getBool('cancelled_call_$currentCallId') == true) {
      try { const MethodChannel('ru.arturnet.mess/system').invokeMethod('stopTone'); } catch (_) {}
      return; 
    }

    await flutterLocalNotificationsPlugin.show(888888, title, bodyText, NotificationDetails(android: androidDetails), payload: 'incoming_call:$payloadData');

  } else {
    if (message.data['media_type'] == 'call') return;

    // ФИКС БАГА ФАНТОМНЫХ УВЕДОМЛЕНИЙ: Изолят фона запрашивает стейт UI-изолята
    await prefs.reload();
    final isAppInFg = prefs.getBool('app_in_foreground') ?? false;
    final bgActiveChat = prefs.getString('active_chat');
    if (isAppInFg && bgActiveChat != null && bgActiveChat.toLowerCase() == sender.toLowerCase()) {
      return; // Приложение активно и открыто на этом чате! Игнорируем пуш.
    }

    String n = message.data['nickname'] ?? '';
    String d = message.data['display_name'] ?? '';
    
    try {
      if (n.isEmpty || d.isEmpty) {
        await DbService().db.timeout(const Duration(seconds: 1));
        final chats = await DbService().getChats().timeout(const Duration(seconds: 1));
        final chat = chats.firstWhere((c) => c.contact.toLowerCase() == sender.toLowerCase(), orElse: () => Chat(contact: sender));
        if (n.isEmpty) n = chat.nickname;
        if (d.isEmpty) d = chat.displayName;
      }
    } catch (e) {
      debugPrint('Background DB lock avoided: $e');
    }
    
    String title = n.isNotEmpty ? n : (d.isNotEmpty ? d : sender);
    const storage = FlutterSecureStorage();
    
    debugPrint('[FCM_BG] Reading token from SecureStorage...');
    String token = '';
    try {
      token = await storage.read(key: 'auth_token') ?? '';
      debugPrint('[FCM_BG] Token read success. isEmpty: ${token.isEmpty}');
    } catch (e) {
      debugPrint('[FCM_BG] CRITICAL ERROR reading SecureStorage: $e');
    }
    
    String body = message.data['text'] ?? 'Новое сообщение';
    List<int> deliveredIds = [];
    if (token.isNotEmpty) {
      try {
        final result = await NotificationService.fetchLatestMessages(token, sender);
        if (result.ids != null && result.ids!.isNotEmpty) {
          if (result.title != sender) title = result.title;
          body = result.body;
          deliveredIds = result.ids!;
        }
      } catch (_) {}
    }
    const androidInit = AndroidInitializationSettings('@drawable/ic_notification');
    await flutterLocalNotificationsPlugin.initialize(const InitializationSettings(android: androidInit));
    
    await flutterLocalNotificationsPlugin.show(
      sender.hashCode.abs(), title, body,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'messages_channel', 'Сообщения', 
          importance: Importance.max, 
          priority: Priority.max, 
          visibility: NotificationVisibility.private,
          color: Color(0xFF22C55E),
          sound: RawResourceAndroidNotificationSound('notification'),
          playSound: true,
        )
      ),
      payload: 'chat:$sender',
    );
    if (deliveredIds.isNotEmpty && token.isNotEmpty) {
      await NotificationService.sendDeliveryReportStatic(token, deliveredIds);
    }
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await NetConfig.start();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent, statusBarIconBrightness: Brightness.light,
    systemNavigationBarColor: Colors.transparent, systemNavigationBarDividerColor: Colors.transparent, systemNavigationBarIconBrightness: Brightness.light,
    systemNavigationBarContrastEnforced: false,
  ));
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);
  await DbService().db;
  unawaited(AppCacheManager.enforceSizeLimit());
  unawaited(() async {
    try {
      final pendingMsgs = await DbService().getPendingMessages();
      final activePaths = pendingMsgs
          .map((m) => m.mediaUrl)
          .where((url) => url.isNotEmpty && !url.startsWith('http') && !url.startsWith('/media/'))
          .toList();
      await AppCacheManager.cleanupOrphanedTempFiles(activePaths);
    } catch (_) {}
  }());
  const androidInit = AndroidInitializationSettings('@drawable/ic_notification');
  const iosInit = DarwinInitializationSettings(requestAlertPermission: true, requestBadgePermission: true, requestSoundPermission: true);

  await flutterLocalNotificationsPlugin.initialize(
    const InitializationSettings(android: androidInit, iOS: iosInit),
    onDidReceiveNotificationResponse: (details) async {
      if (_isNotificationActionProcessing) return;
      _isNotificationActionProcessing = true;
      Future.delayed(const Duration(seconds: 2), () { _isNotificationActionProcessing = false; });
      final payload = details.payload ?? '';
      if (payload.startsWith('chat:')) {
        final contact = payload.substring(5);
        if (contact.isNotEmpty && navigatorKey.currentContext != null) {
          navigatorKey.currentContext!.read<NotificationService>().emitMessageAction({'action': 'open_chat', 'contact': contact});
        }
      } else if (payload.startsWith('incoming_call:')) {
        final jsonStr = payload.substring('incoming_call:'.length);
        if (navigatorKey.currentContext != null) {
          final ctx = navigatorKey.currentContext!;
          final data = jsonDecode(jsonStr);
          
          final callId = data['call_id']?.toString() ?? '';
          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          if (callId.isNotEmpty && prefs.getBool('cancelled_call_$callId') == true) {
            flutterLocalNotificationsPlugin.cancel(888888);
            return;
          }

          const storage = FlutterSecureStorage();
          final token = await storage.read(key: 'auth_token') ?? '';
          if (token.isNotEmpty) {
            ctx.read<CallService>().setAuthToken(token);
            ctx.read<CallService>().setMyUsername(ctx.read<AuthService>().me?.username ?? '');
            ctx.read<WsService>().connect(token);
          }
          if (details.actionId == 'DECLINE') {
            ctx.read<CallService>().rejectCallFromPush(data, ctx.read<WsService>().send);
          } else {
            bool isAccepting = details.actionId == 'ACCEPT';
            await ctx.read<CallService>().handleIncomingCallFromPush(data, ctx.read<WsService>().send, isAccepting: isAccepting);
            pushCallScreenIfNeeded();
          }
        }
      }
    },
    onDidReceiveBackgroundNotificationResponse: notificationTapBackground,
  );

  final plugin = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
  if (plugin != null) {
    await plugin.createNotificationChannel(const AndroidNotificationChannel(
      'messages_channel', 'Сообщения', 
      importance: Importance.max, 
      ledColor: Color(0xFF22C55E),
      sound: RawResourceAndroidNotificationSound('notification'),
      playSound: true,
    ));
    await plugin.createNotificationChannel(const AndroidNotificationChannel('missed_call_channel', 'Пропущенные вызовы', importance: Importance.defaultImportance, ledColor: Color(0xFFF44336)));
    await plugin.createNotificationChannel(const AndroidNotificationChannel('upload_channel', 'Загрузка файлов', importance: Importance.low, playSound: false, enableVibration: false));
    await _createCallChannel();
  }

  await FirebaseMessaging.instance.setForegroundNotificationPresentationOptions(alert: true, badge: true, sound: true);

  final NotificationAppLaunchDetails? launchDetails = await flutterLocalNotificationsPlugin.getNotificationAppLaunchDetails();
  String? initialCallPayload;
  String? initialCallAction;
  String? initialChatContact;

  if (launchDetails?.didNotificationLaunchApp ?? false) {
    final response = launchDetails!.notificationResponse;
    final payload = response?.payload;
    if (payload != null) {
      if (payload.startsWith('incoming_call:')) {
        initialCallPayload = payload.substring('incoming_call:'.length);
        initialCallAction = response?.actionId;
      } else if (payload.startsWith('chat:')) {
        initialChatContact = payload.substring(5);
      }
    }
  }

  const storage = FlutterSecureStorage();
  final token = await storage.read(key: 'auth_token');
  final cachedMe = await storage.read(key: 'cached_me');

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AuthService(initialToken: token, initialMe: cachedMe)),
        ChangeNotifierProvider(create: (_) => WsService()),
        ChangeNotifierProvider(create: (_) => ChatService()),
        ChangeNotifierProvider(create: (_) => MediaSyncService()),
        ChangeNotifierProvider(create: (_) => CallService()),
        // lazy: false + init(token) прямо здесь: подписка на FirebaseMessaging.onMessage
        // должна появиться сразу при старте, а не через секунды после fetchMe() на сплэше
        // (иначе call_end, пришедший в этот промежуток, терялся).
        ChangeNotifierProvider(
          lazy: false,
          create: (_) {
            final n = NotificationService();
            if (token != null && token.isNotEmpty) unawaited(n.init(token));
            return n;
          },
        ),
      ],
      child: ArturMessengerApp(
        initialCallPayload: initialCallPayload,
        initialCallAction: initialCallAction,
        initialChatContact: initialChatContact,
      ),
    ),
  );
}

bool _isPushingCall = false;

// Единая точка показа экрана звонка. Раньше эта же логика (проверить,
// не открыт ли уже /call, и запушить его без анимации) была отдельно
// скопирована в call_service.dart, home_screen.dart, chat_screen.dart
// и message_bubble.dart — из-за этого разные места отличались в мелочах
// (где-то не было защиты от двойного пуша, где-то не было повтора
// попыток, пока навигатор ещё не готов). Теперь все они вызывают эту
// функцию напрямую.
void pushCallScreenIfNeeded() {
  void attemptPush([int attempts = 0]) {
    if (_isPushingCall || attempts > 50) return;
    
    if (navigatorKey.currentContext == null || !navigatorKey.currentContext!.mounted) {
      Future.delayed(const Duration(milliseconds: 100), () => attemptPush(attempts + 1));
      return;
    }
    
    final navState = navigatorKey.currentState;
    if (navState == null) {
      Future.delayed(const Duration(milliseconds: 100), () => attemptPush(attempts + 1));
      return;
    }
    
    final cs = navigatorKey.currentContext!.read<CallService>();
    if (cs.status == CallStatus.idle) return;
    
    bool callScreenAlreadyOpen = false;
    navState.popUntil((route) {
      if (route.settings.name == '/call') callScreenAlreadyOpen = true;
      return true;
    });
    
    if (!callScreenAlreadyOpen) {
      _isPushingCall = true;
      navState.push(PageRouteBuilder(
        pageBuilder: (context, animation, secondaryAnimation) => const CallScreen(),
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        settings: const RouteSettings(name: '/call'),
      )).then((_) => _isPushingCall = false);
    }
  }
  
  attemptPush(0);
}

class ArturMessengerApp extends StatefulWidget {
  final String? initialCallPayload;
  final String? initialCallAction;
  final String? initialChatContact;

  const ArturMessengerApp({super.key, this.initialCallPayload, this.initialCallAction, this.initialChatContact});

  @override
  State<ArturMessengerApp> createState() => _ArturMessengerAppState();
}

class _ArturMessengerAppState extends State<ArturMessengerApp> with WidgetsBindingObserver {
  bool _initialShareProcessed = false;
  final ReceivePort _callActionPort = ReceivePort();
  bool _isInviteFlowActive = false;
  bool _isCheckingResumeCall = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    IsolateNameServer.removePortNameMapping('call_action_port');
    IsolateNameServer.registerPortWithName(_callActionPort.sendPort, 'call_action_port');
    _callActionPort.listen((message) {
      if (message is Map) {
        final ctx = navigatorKey.currentContext;
        if (ctx != null) {
          final data = message['data'];
          if (message['action'] == 'decline') {
            ctx.read<CallService>().rejectCallFromPush(data, ctx.read<WsService>().send);
          } else if (message['action'] == 'end_call_from_push') {
            ctx.read<CallService>().handleCallEnd(data);
          } else if (message['action'] == 'send_busy_reject') {
            // Пришло из фонового изолята FCM: там уже идёт/звонит наш вызов,
            // поэтому "занято" второму абоненту шлём здесь же, через уже
            // подключённый WsService, НЕ открывая второе WS-соединение с тем же
            // токеном (сервер рвёт по токену старое соединение при новом —
            // это и роняло "Отклонить" у активного вызова).
            final busySender = data?['sender'];
            if (busySender != null) {
              ctx.read<WsService>().send({
                'type': 'call_end',
                'target': busySender,
                'call_id': data?['call_id'],
                'reason': 'busy',
              });
            }
            if (data != null) ctx.read<CallService>().notifyMissedCallFromPush(data);
          } else if (message['action'] == 'call_received_from_push') {
            final rcvSender = data?['sender'];
            if (rcvSender != null) {
              ctx.read<WsService>().send({
                'type': 'call_received',
                'target': rcvSender,
                'call_id': data?['call_id'],
              });
            }
          }
        }
      }
    });

    _setupNativeChannels();
    _requestCriticalPermissions();
    _setupShareIntent();
    _setupForegroundFCM();
    _handleInitialMessage();

    if (widget.initialCallPayload == null) _clearMessageNotifications();
    if (widget.initialCallPayload != null) _handleInitialCall(widget.initialCallPayload!, widget.initialCallAction);
    if (widget.initialChatContact != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        context.read<NotificationService>().pendingChatContact = widget.initialChatContact;
      });
    }
  }

  Future<void> _requestCriticalPermissions() async {
    await Future.delayed(const Duration(seconds: 3)); // дождёмся первого кадра
    await PermissionGuard.onStart();
  }

  void _dispatchShareAction(Map<String, dynamic> action) {
    if (navigatorKey.currentContext != null) {
      navigatorKey.currentContext!.read<NotificationService>().emitMessageAction(action);
    } else {
      Future.delayed(const Duration(milliseconds: 500), () => _dispatchShareAction(action));
    }
  }

  void _setupNativeChannels() async {
    const channel = MethodChannel('ru.arturnet.mess/system');
    channel.setMethodCallHandler((call) async {
      if (call.method == 'onDeepLink') {
        final url = call.arguments['url'] as String?;
        if (url != null) _handleDeepLink(url);
      } 
      else if (call.method == 'onShareText') {
        final text = call.arguments['text'] as String?;
        if (text != null) _dispatchShareAction({'action': 'share_text', 'text': text});
      } 
      else if (call.method == 'onShareFiles') {
        final files = call.arguments['files'] as List?;
        if (files != null) _dispatchShareAction({'action': 'share_files', 'files': files});
      }
    });

    try {
      final nativePayload = await channel.invokeMethod<String>('getCallPayload');
      if (nativePayload != null && nativePayload.startsWith('incoming_call:')) {
        _handleInitialCall(nativePayload.substring('incoming_call:'.length), null);
      }
      final deepLink = await channel.invokeMethod<String>('getInitialDeepLink');
      if (deepLink != null) _handleDeepLink(deepLink);
    } catch (_) {}
  }

  Future<void> _handleDeepLink(String url) async {
    if (url.startsWith('${AppConstants.baseUrl}/?invite=')) {
      final uri = Uri.parse(url);
      final code = uri.queryParameters['invite'];
      if (code != null && code.isNotEmpty) _showInviteFlow(code);
    }
  }

  Future<void> _showInviteFlow(String code) async {
    if (_isInviteFlowActive) return;
    _isInviteFlowActive = true;
    try {
      await Future.delayed(const Duration(milliseconds: 500));
      final ctx = navigatorKey.currentContext;
      if (ctx == null) return;
      
      bool isLoaderVisible = true;
      showDialog(context: ctx, barrierDismissible: false, builder: (_) => const Center(child: CircularProgressIndicator(color: AppColors.green3))).then((_) => isLoaderVisible = false);
      
      final auth = ctx.read<AuthService>();
      final info = await auth.getInviteInfo(code);
      
      if (isLoaderVisible && navigatorKey.currentState != null) navigatorKey.currentState!.pop();
      if (info == null) {
        final currentCtx = navigatorKey.currentContext;
        if (currentCtx != null && currentCtx.mounted) showSnackBar(currentCtx, 'Инвайт-код не найден или истёк', isError: true);
        return;
      }
      
      final targetUser = info['username']?.toString() ?? '';
      final displayName = info['display_name']?.toString() ?? targetUser;
      final isLogged = auth.isLoggedIn;
      final myUser = auth.me?.username ?? '';
      final isSameUser = isLogged && myUser.toLowerCase() == targetUser.toLowerCase();
      
      final currentCtx = navigatorKey.currentContext;
      if (currentCtx == null || !currentCtx.mounted) return;

      bool isPromptVisible = true;
      final result = await showDialog<bool>(
        context: currentCtx,
        barrierDismissible: true,
        builder: (dialogCtx) => AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text('Вход по приглашению', style: TextStyle(color: AppColors.white)),
          content: Text(isSameUser ? 'Вы уже вошли в аккаунт $displayName.' : (isLogged ? 'Сменить текущий аккаунт на $displayName?\nТекущий сеанс будет завершен.' : 'Войти в аккаунт $displayName?'), style: const TextStyle(color: AppColors.txt2)),
          actions: [
            if (!isSameUser) TextButton(onPressed: () => Navigator.pop(dialogCtx, false), child: const Text('Нет', style: TextStyle(color: AppColors.txt3))),
            ElevatedButton(onPressed: () => Navigator.pop(dialogCtx, true), style: ElevatedButton.styleFrom(backgroundColor: isSameUser ? AppColors.surface2 : AppColors.green2), child: Text(isSameUser ? 'ОК' : 'Да'))
          ]
        )
      ).then((val) { isPromptVisible = false; return val; });

      if (result != true || isSameUser) return;

      final finalCtx = navigatorKey.currentContext;
      if (finalCtx == null || !finalCtx.mounted) return;

      bool isLoginLoaderVisible = true;
      showDialog(context: finalCtx, barrierDismissible: false, builder: (_) => const Center(child: CircularProgressIndicator(color: AppColors.green3))).then((_) => isLoginLoaderVisible = false);
      
      if (isLogged) {
        await auth.logout();
        if (finalCtx.mounted) {
          finalCtx.read<WsService>().disconnect();
          finalCtx.read<ChatService>().clearChats();
        }
      }
      
      final ok = await auth.loginWithInvite(code);
      
      if (isLoginLoaderVisible && navigatorKey.currentState != null) navigatorKey.currentState!.pop();
      
      if (ok) {
        final postLoginCtx = navigatorKey.currentContext;
        if (postLoginCtx != null && postLoginCtx.mounted) {
          postLoginCtx.read<WsService>().connect(auth.token!);
          postLoginCtx.read<NotificationService>().init(auth.token!);
          Navigator.of(postLoginCtx).pushAndRemoveUntil(MaterialPageRoute(builder: (_) => const HomeScreen()), (route) => false);
        }
      } else {
        final errorCtx = navigatorKey.currentContext;
        if (errorCtx != null && errorCtx.mounted) showSnackBar(errorCtx, auth.error ?? 'Ошибка входа', isError: true);
      }
    } finally { _isInviteFlowActive = false; }
  }

  Future<void> _clearMessageNotifications() async {
    if (Platform.isAndroid) {
      final androidPlugin = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
      if (androidPlugin != null) {
        final activeNotifs = await androidPlugin.getActiveNotifications();
        for (final n in activeNotifs) {
          if (n.id != null && n.id != 888888) flutterLocalNotificationsPlugin.cancel(n.id!);
        }
      }
    }
  }

  bool _isProcessingInitialCall = false;

  void _handleInitialCall(String jsonStr, String? actionId) {
    if (_isProcessingInitialCall) return;
    _isProcessingInitialCall = true;

    int attempts = 0;
    void attemptProcess() async {
      final ctx = navigatorKey.currentContext;
      if (ctx == null) {
        if (++attempts > 100) { _isProcessingInitialCall = false; return; }
        Future.delayed(const Duration(milliseconds: 100), attemptProcess);
        return;
      }
      try {
      final data = jsonDecode(jsonStr);
      final callId = data['call_id']?.toString() ?? '';
      
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (callId.isNotEmpty && prefs.getBool('cancelled_call_$callId') == true) {
        flutterLocalNotificationsPlugin.cancel(888888);
        _isProcessingInitialCall = false;
        return;
      }

      final lastProcessedCall = prefs.getString('last_processed_call_id');
      if (callId.isNotEmpty && callId == lastProcessedCall) {
        _isProcessingInitialCall = false;
        return;
      }
      if (callId.isNotEmpty) {
        await prefs.setString('last_processed_call_id', callId);
      }

      flutterLocalNotificationsPlugin.cancel(888888);
      Future.delayed(const Duration(milliseconds: 500), () => flutterLocalNotificationsPlugin.cancel(888888));
      
      const channel = MethodChannel('ru.arturnet.mess/system');
      // Ошибочный вызов остановки рингтона убран
      
      const storage = FlutterSecureStorage();
      final token = await storage.read(key: 'auth_token') ?? '';
      if (token.isNotEmpty) {
        ctx.read<CallService>().setAuthToken(token);
        ctx.read<CallService>().setMyUsername(ctx.read<AuthService>().me?.username ?? '');
        ctx.read<WsService>().connect(token);
      }
      if (actionId == 'DECLINE') {
        ctx.read<CallService>().rejectCallFromPush(data, ctx.read<WsService>().send);
      } else {
        bool isAccepting = actionId == 'ACCEPT';
        await ctx.read<CallService>().handleIncomingCallFromPush(data, ctx.read<WsService>().send, isAccepting: isAccepting);
        pushCallScreenIfNeeded();
      }
      } catch (e) {
        debugPrint('Initial call processing error: $e');
      } finally {
        _isProcessingInitialCall = false;
      }
    }
    
    attemptProcess();
  }

  @override
  void dispose() {
    IsolateNameServer.removePortNameMapping('call_action_port');
    _callActionPort.close();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      PermissionGuard.check(); // мягкое напоминание, не чаще раза в 6 часов
      appInForeground = true;
      SharedPreferences.getInstance().then((p) => p.setBool('app_in_foreground', true));
      setState(() { _isCheckingResumeCall = true; });
      const channel = MethodChannel('ru.arturnet.mess/system');
      channel.invokeMethod<String>('getCallPayload').then((payload) {
        if (payload != null && payload.startsWith('incoming_call:')) {
          _handleInitialCall(payload.substring('incoming_call:'.length), null);
        }
        if (mounted) setState(() { _isCheckingResumeCall = false; });
      }).catchError((_) {
        if (mounted) setState(() { _isCheckingResumeCall = false; });
      });

      setState(() {});
      final cs = navigatorKey.currentContext?.read<CallService>();
      if (cs == null || cs.status == CallStatus.idle || cs.status == CallStatus.missed) {
        if (Platform.isAndroid) _clearMessageNotifications(); else flutterLocalNotificationsPlugin.cancelAll();
      } else {
        if (Platform.isAndroid) _clearMessageNotifications();
        flutterLocalNotificationsPlugin.cancel(888888);
        
        // Пока приложение было в фоне, звонок мог закончиться (push / нативная часть
        // записали флаг отмены). Сначала проверяем это и только потом решаем,
        // показывать ли экран звонка, — иначе пользователь видит «зависший» звонок.
        cs.verifyCallStillAlive().whenComplete(() => pushCallScreenIfNeeded());
      }
      final ctx = navigatorKey.currentContext;
      if (ctx != null) ctx.read<WsService>().verifyAlive();
    } else if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.detached) {
      appInForeground = false;
      SharedPreferences.getInstance().then((p) => p.setBool('app_in_foreground', false));
  
  // Глобально снимаем фокус при сворачивании
  FocusManager.instance.primaryFocus?.unfocus();
  
  final ctx = navigatorKey.currentContext;
  if (ctx != null) {
        final cs = ctx.read<CallService>();
        if (cs.status == CallStatus.idle || cs.status == CallStatus.missed) {
          ctx.read<WsService>().pauseConnection();
        }
      }
    }
  }

  void _setupShareIntent() {
    if (Platform.isAndroid) return; 
    
    ReceiveSharingIntent.instance.getMediaStream().listen((List<SharedMediaFile> files) {
      if (files.isNotEmpty) _processSharedFilesiOS(files);
    });
    
    ReceiveSharingIntent.instance.getInitialMedia().then((List<SharedMediaFile> files) {
      if (files.isNotEmpty && !_initialShareProcessed) {
        _initialShareProcessed = true;
        WidgetsBinding.instance.addPostFrameCallback((_) => _processSharedFilesiOS(files));
        ReceiveSharingIntent.instance.reset();
      }
    });
  }

  void _processSharedFilesiOS(List<SharedMediaFile> files) {
    if (files.isEmpty) return;
    final textFile = files.firstWhere((f) => f.type == SharedMediaType.text || f.type == SharedMediaType.url, orElse: () => SharedMediaFile(path: '', type: SharedMediaType.text));
    
    if (textFile.path.isNotEmpty) {
      if (textFile.path.startsWith('${AppConstants.baseUrl}/?invite=')) { _handleDeepLink(textFile.path); return; }
      if (textFile.path == AppConstants.baseUrl || textFile.path == '${AppConstants.baseUrl}/') return;
      _dispatchShareAction({'action': 'share_text', 'text': textFile.path});
    } else {
      final mapList = files.map((f) => {'path': f.path, 'mime': f.type.name}).toList();
      _dispatchShareAction({'action': 'share_files', 'files': mapList});
    }
  }

  void _setupForegroundFCM() {
    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      final sender = message.data['sender'] ?? '';
      if (sender.isNotEmpty && navigatorKey.currentContext != null) navigatorKey.currentContext!.read<NotificationService>().emitMessageAction({'action': 'open_chat', 'contact': sender});
    });
  }

  Future<void> _handleInitialMessage() async {
    final initial = await FirebaseMessaging.instance.getInitialMessage();
    if (initial != null) {
      final sender = initial.data['sender'] ?? '';
      if (sender.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (navigatorKey.currentContext != null) navigatorKey.currentContext!.read<NotificationService>().emitMessageAction({'action': 'open_chat', 'contact': sender});
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ArturMessenger',
      theme: AppTheme.darkTheme,
      navigatorKey: navigatorKey,
      debugShowCheckedModeBanner: false,
      builder: (context, child) {
        return Stack(
          children: [
            child!,
            if (_isCheckingResumeCall)
              const Directionality(
                textDirection: TextDirection.ltr,
                child: Scaffold(backgroundColor: Colors.black),
              ),
          ],
        );
      },
      locale: const Locale('ru'),
      supportedLocales: const [Locale('ru'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
     initialRoute: '/',
      routes: {
        '/': (context) => const SplashScreen(),
        '/login': (context) => const LoginScreen(),
        '/home': (context) => const HomeScreen(),
      },
      onGenerateRoute: (settings) {
        if (settings.name == '/call') {
          // ИСПРАВЛЕНИЕ: Мгновенное открытие окна звонка (без анимации выезда)
          // полностью исключает возможность увидеть старый экран чатов.
          return PageRouteBuilder(
            pageBuilder: (_, __, ___) => const CallScreen(),
            transitionDuration: Duration.zero,
            reverseTransitionDuration: Duration.zero,
            settings: settings,
          );
        }
        return null;
      },
    );
  }
}
