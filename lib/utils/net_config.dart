import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'api_client.dart';

class NetConfig {
  static const defaultMain = 'https://m.arturlab.com';
  static String main = defaultMain;
  static String base = defaultMain;
  static bool isCustom = false;
  static List<String> _domains = [];
  static Timer? _timer;
  static Future<void>? _run;

  /// Удалось ли в последней проверке связаться с сервером
  static bool reachable = true;

  /// Текст для заставки / уведомления, если адрес сервера изменился
  static final ValueNotifier<String> notice = ValueNotifier('');

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    isCustom = p.getBool('nc_is_custom') ?? false;

    if (isCustom) {
      final customUrl = p.getString('nc_custom_url');
      if (customUrl != null && customUrl.isNotEmpty) {
        base = customUrl;
        main = customUrl;
        ApiClient().updateBaseUrl(base);
        return;
      }
    }

    main = p.getString('nc_main') ?? defaultMain;
    base = p.getString('nc_base') ?? main;
    _domains = p.getStringList('nc_domains') ?? [];
    ApiClient().updateBaseUrl(base);
  }

  static Future<void> start() async {
    await load();
    unawaited(pick());
    _timer ??= Timer.periodic(const Duration(seconds: 15), (_) => pick());
  }

  static String normalizeUrl(String input) {
    var url = input.trim();
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'https://$url';
    }
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    return url;
  }

  static Future<void> setCustomServer(String rawUrl) async {
    final url = normalizeUrl(rawUrl);
    isCustom = true;
    base = url;
    main = url;
    reachable = true;
    ApiClient().updateBaseUrl(base);

    final p = await SharedPreferences.getInstance();
    await p.setBool('nc_is_custom', true);
    await p.setString('nc_custom_url', url);
    await p.setString('nc_base', url);
    await p.setString('nc_main', url);
  }

  static Future<void> resetToDefault() async {
    isCustom = false;
    base = defaultMain;
    main = defaultMain;
    ApiClient().updateBaseUrl(base);

    final p = await SharedPreferences.getInstance();
    await p.remove('nc_is_custom');
    await p.remove('nc_custom_url');
    await p.setString('nc_main', defaultMain);
    await p.setString('nc_base', defaultMain);

    await pick();
  }

  static Future<void> pick() => _run ??= _pick().whenComplete(() => _run = null);

  static Future<void> _pick() async {
    if (isCustom) {
      try {
        final r = await http.get(Uri.parse('$base/api/server_settings')).timeout(const Duration(seconds: 4));
        reachable = (r.statusCode >= 200 && r.statusCode < 500);
      } catch (_) {
        try {
          final r = await http.get(Uri.parse('$base/api/netconfig')).timeout(const Duration(seconds: 4));
          reachable = (r.statusCode == 200);
        } catch (_) {
          reachable = false;
        }
      }
      return;
    }

    for (final b in <String>{base, main, ..._domains.map((d) => 'https://$d')}) {
      try {
        final r = await http.get(Uri.parse('$b/api/netconfig')).timeout(const Duration(seconds: 3));
        if (r.statusCode != 200) continue;
        final j = jsonDecode(r.body);
        final list = List<String>.from(j['domains'] ?? []);
        final primary = (j['primary'] ?? '').toString();
        base = b;
        ApiClient().updateBaseUrl(base);
        if (primary.isNotEmpty && 'https://$primary' != main) {
          final old = main.replaceFirst('https://', '');
          if (!list.contains(old)) list.add(old);
          main = 'https://$primary';
          base = main;
          ApiClient().updateBaseUrl(base);
          notice.value = 'Адрес сервера обновлён: $primary';
        }
        reachable = true;
        _domains = list;
        final p = await SharedPreferences.getInstance();
        await p.setString('nc_main', main);
        await p.setString('nc_base', base);
        await p.setStringList('nc_domains', list);
        return;
      } catch (_) {}
    }
    reachable = false;
  }
}