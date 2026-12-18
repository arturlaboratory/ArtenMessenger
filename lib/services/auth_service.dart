import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';
import '../models/user.dart';
import '../models/auth_session.dart';
import '../utils/api_client.dart';
import '../utils/app_cache_manager.dart';
import 'db_service.dart';
import '../main.dart' show flutterLocalNotificationsPlugin;

class AuthService extends ChangeNotifier {
  final FlutterSecureStorage _storage = const FlutterSecureStorage();

  User? _me;
  String? _token;
  bool _loading = false;
  String? _error;

  AuthService({String? initialToken, String? initialMe}) {
    _token = initialToken;
    if (initialMe != null) {
      try { _me = User.fromJson(jsonDecode(initialMe)); } catch (_) {}
    }
  }

  User? get me => _me;
  String? get token => _token;
  bool get isAuthenticated => _token != null;
  bool get isLoggedIn => _token != null;
  bool get loading => _loading;
  String? get error => _error;

  void clearError() {
    _error = null;
    notifyListeners();
  }

  Future<bool> login(String username, String password) async {
    _loading = true;
    _error = null;
    notifyListeners();

    try {
      String appVer = '';
      String patchVer = '';
      try {
        final info = await PackageInfo.fromPlatform();
        appVer = '${info.version}+${info.buildNumber}';
        final shorebird = ShorebirdUpdater();
        if (shorebird.isAvailable) {
          final currentPatch = await shorebird.readCurrentPatch();
          if (currentPatch != null) patchVer = currentPatch.number.toString();
        }
      } catch (_) {}

      final res = await ApiClient().dio.post(
        '/api/login', 
        data: {
          'username': username,
          'password': password,
          'app_version': appVer,
          'ota_patch': patchVer,
        },
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );
      final tok = res.data['access_token'] as String?;
      
      if (tok != null && tok.isNotEmpty) {
        _token = tok;
        ApiClient().clearToken(); 
        await _storage.write(key: 'auth_token', value: tok);
        await fetchMe();
        await _registerFcmAfterLogin();
        _loading = false;
        notifyListeners();
        return true;
      }
    } on DioException catch (e) {
      _error = _parseError(e.response?.data, e.response?.statusCode ?? 500);
    } catch (e) {
      _error = 'Ошибка соединения';
    }

    _loading = false;
    notifyListeners();
    return false;
  }

  Future<Map<String, dynamic>?> getInviteInfo(String code) async {
    try {
      final res = await ApiClient().dio.get('/api/invite/info', queryParameters: {'code': code});
      return res.data as Map<String, dynamic>;
    } catch (_) { return null; }
  }

    Future<bool> loginWithInvite(String code) async {
    _loading = true;
    _error = null;
    notifyListeners();

    try {
      String appVer = '';
      String patchVer = '';
      try {
        final info = await PackageInfo.fromPlatform();
        appVer = '${info.version}+${info.buildNumber}';
        final shorebird = ShorebirdUpdater();
        if (shorebird.isAvailable) {
          final currentPatch = await shorebird.readCurrentPatch();
          if (currentPatch != null) patchVer = currentPatch.number.toString();
        }
      } catch (_) {}

      final res = await ApiClient().dio.post('/api/invite/use', data: {
        'code': code,
        'app_version': appVer,
        'ota_patch': patchVer,
      });
      final tok = res.data['access_token'] as String?;
      if (tok != null && tok.isNotEmpty) {
        _token = tok;
        ApiClient().clearToken();
        await _storage.write(key: 'auth_token', value: tok);
        await fetchMe();
        await _registerFcmAfterLogin();
        _loading = false;
        notifyListeners();
        return true;
      }
    } on DioException catch (e) {
      _error = _parseError(e.response?.data, e.response?.statusCode ?? 500);
    } catch (_) {
      _error = 'Ошибка соединения';
    }

    _loading = false;
    notifyListeners();
    return false;
  }

  Future<void> logout() async {
    try { if (_token != null) await ApiClient().dio.post('/api/logout').timeout(const Duration(seconds: 5)); } catch (_) {}
    try { await FirebaseMessaging.instance.deleteToken(); } catch (_) {}

    try { await flutterLocalNotificationsPlugin.cancelAll(); } catch (_) {}

    await _storage.delete(key: 'auth_token');
    await _storage.delete(key: 'cached_me');
    _token = null;
    _me = null;
    ApiClient().clearToken(); 
    
    await DbService().clearCache();
    await AppCacheManager.clearCache();
    notifyListeners();
  }

  Future<void> fetchMe() async {
    if (_token == null) return;
    try {
      final res = await ApiClient().dio.get('/api/me');
      _me = User.fromJson(res.data);
      await _storage.write(key: 'cached_me', value: jsonEncode(_me!.toJson()));
      notifyListeners();
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        await logout();
      }
    }
  }

  Future<void> updateProfile({String? displayName, String? avatar}) async {
    final body = <String, dynamic>{};
    if (displayName != null) body['display_name'] = displayName;
    if (avatar != null) body['avatar'] = avatar;
    if (body.isEmpty) return;
    try {
      await ApiClient().dio.put('/api/profile', data: body);
      await fetchMe();
    } catch (_) {}
  }

  Future<void> updateNickname(String contact, String? nickname) async {
    try {
      await ApiClient().dio.put('/api/nickname', data: {'contact': contact, 'nickname': nickname ?? ''});
    } catch (_) {}
  }

  Future<Map<String, String>> getNicknames() async {
    try {
      final res = await ApiClient().dio.get('/api/nickname');
      final raw = res.data as Map<String, dynamic>;
      return raw.map((k, v) => MapEntry(k, v.toString()));
    } catch (_) { return {}; }
  }

  Future<void> registerFcmToken(String fcmToken) async {
    if (_token == null || fcmToken.isEmpty) return;
    try {
      await ApiClient().dio.post('/api/fcm/register', data: {'fcm_token': fcmToken});
    } catch (_) {}
  }

  Future<void> _registerFcmAfterLogin() async {
    try {
      final fcmToken = await FirebaseMessaging.instance.getToken();
      if (fcmToken != null && fcmToken.isNotEmpty) await registerFcmToken(fcmToken);
    } catch (_) {}
  }

  Future<List<AuthSession>> getSessions() async {
    try {
      final res = await ApiClient().dio.get('/api/sessions');
      return (res.data as List).map((e) => AuthSession.fromJson(e)).toList();
    } catch (_) { return []; }
  }

  Future<void> deleteSession(String sessionToken) async {
    try { await ApiClient().dio.delete('/api/sessions', queryParameters: {'token': sessionToken}); } catch (_) {}
  }

  Future<void> setPushEnabled(bool enabled) async {
    try { await ApiClient().dio.put('/api/sessions', data: {'push_enabled': enabled}); } catch (_) {}
  }

  Future<Map<String, dynamic>> getServerSettings() async {
    try {
      final res = await ApiClient().dio.get('/api/server_settings');
      return res.data as Map<String, dynamic>;
    } catch (_) { return {}; }
  }

  String _parseError(dynamic data, int statusCode) {
    if (statusCode == 401) return 'Неверный логин или пароль';
    if (statusCode == 403) return 'Аккаунт заблокирован';
    if (statusCode == 410) return 'Инвайт-код истёк или исчерпан';
    if (statusCode == 429) return 'Слишком много попыток входа';
    if (data is Map) return (data['error'] ?? data['detail'] ?? 'Ошибка входа').toString();
    return 'Ошибка входа';
  }

  // НОВЫЙ МЕТОД: Отправка актуальной версии и патча на сервер
  Future<void> updateSessionVersion() async {
    if (_token == null) return;
    try {
      final info = await PackageInfo.fromPlatform();
      final shorebird = ShorebirdUpdater();
      String patch = '';
      if (shorebird.isAvailable) {
        final currentPatch = await shorebird.readCurrentPatch();
        if (currentPatch != null) patch = currentPatch.number.toString();
      }

      await ApiClient().dio.put(
        '/api/sessions',
        data: {
          'app_version': '${info.version}+${info.buildNumber}',
          'ota_patch': patch,
        },
      );
    } catch (_) {}
  }
}
