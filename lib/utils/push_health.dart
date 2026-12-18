import 'dart:async';
import 'package:firebase_messaging/firebase_messaging.dart';
import '../services/auth_service.dart';
import 'net_config.dart';

/// Периодически проверяет FCM-подписку и при проблеме переподписывается сама.
class PushHealth {
  static Timer? _t;
  static bool _listening = false;

  static void start(AuthService auth) {
    _t?.cancel();
    if (!_listening) {
      _listening = true;
      // основной адрес сменился: сразу заново регистрируем токен на новом сервере
      NetConfig.notice.addListener(() => check(auth));
    }
    check(auth);
    _t = Timer.periodic(const Duration(minutes: 30), (_) => check(auth));
  }

  static Future<void> check(AuthService auth) async {
    // нет связи с сервером: подписка тут ни при чём, токен не трогаем
    if (auth.token == null || !NetConfig.reachable) return;
    final m = FirebaseMessaging.instance;
    try {
      var t = await m.getToken();
      if (t == null || t.isEmpty) {
        await m.deleteToken(); // токен потерян: выпускаем новый
        t = await m.getToken();
      }
      if (t != null && t.isNotEmpty) await auth.registerFcmToken(t);
    } catch (_) {
      try {
        await m.deleteToken();
        final t = await m.getToken();
        if (t != null && t.isNotEmpty) await auth.registerFcmToken(t);
      } catch (_) {}
    }
  }
}
