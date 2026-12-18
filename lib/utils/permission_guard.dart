import 'dart:async';
import 'dart:io';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../main.dart' show flutterLocalNotificationsPlugin;
import 'globals.dart' show navigatorKey;

class PermItem {
  final String id, title, hint;
  final IconData icon;
  final Permission? perm;
  const PermItem(this.id, this.title, this.hint, this.icon, this.perm);
}

/// Мягкие напоминания о разрешениях: никаких блокирующих окон.
/// Плашка выезжает сама, исчезает через несколько секунд и не возвращается
/// какое-то время. Любое разрешение можно выключить из напоминаний, а выдать
/// позже во вкладке «Разрешения» в настройках.
class PermissionGuard {
  static final items = <PermItem>[
    PermItem('notif', 'Уведомления', 'Сообщения и входящие звонки', Icons.notifications_rounded, Permission.notification),
    PermItem('mic', 'Микрофон', 'Звонки и голосовые сообщения', Icons.mic_rounded, Permission.microphone),
    PermItem('cam', 'Камера', 'Видеозвонки и съёмка', Icons.photo_camera_rounded, Permission.camera),
    PermItem('bt', 'Bluetooth', 'Гарнитура во время звонка', Icons.bluetooth_audio_rounded, Permission.bluetoothConnect),
    PermItem('fsi', 'Звонки на экране блокировки', 'Входящий вызов поверх заблокированного экрана', Icons.phone_callback_rounded, null),
    PermItem('batt', 'Работа в фоне', 'Без ограничений батареи пуши приходят надёжнее', Icons.battery_charging_full_rounded, Permission.ignoreBatteryOptimizations),
    PermItem('apk', 'Установка обновлений', 'Обновление приложения без магазина', Icons.system_update_rounded, Permission.requestInstallPackages),
  ];
  static DateTime _last = DateTime.fromMillisecondsSinceEpoch(0);
  static OverlayEntry? _entry;

  static Future<List<PermItem>> available() async {
    if (!Platform.isAndroid) return [];
    final sdk = (await DeviceInfoPlugin().androidInfo).version.sdkInt;
    return items.where((i) => i.id != 'bt' || sdk >= 31).toList();
  }

  static Future<bool> granted(PermItem i) async {
    if (i.id == 'fsi') {
      try {
        return await const MethodChannel('ru.arturnet.mess/system').invokeMethod<bool>('isFullScreenIntentGranted') ?? true;
      } catch (_) {
        return true;
      }
    }
    return i.perm != null && await i.perm!.isGranted;
  }

  static Future<void> request(PermItem i) async {
    if (i.id == 'fsi') {
      await flutterLocalNotificationsPlugin
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.requestFullScreenIntentPermission();
      return;
    }
    if (await i.perm!.isPermanentlyDenied) {
      await openAppSettings();
    } else if (i.id == 'notif') {
      await FirebaseMessaging.instance.requestPermission(alert: true, badge: true, sound: true);
    } else {
      await i.perm!.request();
    }
  }

  /// Просит всё недостающее по очереди: сначала системные диалоги, затем экраны настроек.
  static Future<void> requestAll() async {
    const settingsBased = {'fsi', 'batt', 'apk'};
    final list = await available();
    for (final i in [...list.where((e) => !settingsBased.contains(e.id)), ...list.where((e) => settingsBased.contains(e.id))]) {
      if (await granted(i)) continue;
      await request(i);
      if (i.id == 'fsi') await _waitResume();
    }
  }

  static Future<void> _waitResume() async {
    final o = _ResumeWaiter();
    WidgetsBinding.instance.addObserver(o);
    await o.done.future.timeout(const Duration(seconds: 90), onTimeout: () {});
    WidgetsBinding.instance.removeObserver(o);
  }

  /// Запуск приложения: один раз просим уведомления, остальное только напоминаем.
  static Future<void> onStart() async {
    if (!Platform.isAndroid) return;
    final p = await SharedPreferences.getInstance();
    if (!(p.getBool('perm_first') ?? false)) {
      await p.setBool('perm_first', true);
      await requestAll(); // первый запуск: все разрешения подряд, пользователь выдаёт их за один проход
      _last = DateTime.now(); // и сразу напоминать не нужно
      return;
    }
    await check();
  }

  /// Тихая проверка: не чаще раза в 6 часов, с учётом «Позже» и «Не напоминать».
  static Future<void> check() async {
    if (!Platform.isAndroid || DateTime.now().difference(_last).inHours < 6 || _entry != null) return;
    final p = await SharedPreferences.getInstance();
    if (!(p.getBool('perm_remind') ?? true)) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final miss = <PermItem>[];
    for (final i in await available()) {
      if (await granted(i)) continue;
      if (p.getBool('perm_mute_${i.id}') ?? false) continue;
      if (now < (p.getInt('perm_snooze_${i.id}') ?? 0)) continue;
      miss.add(i);
    }
    final os = navigatorKey.currentState?.overlay;
    if (miss.isEmpty || os == null) return;
    _last = DateTime.now();
    // каждое следующее напоминание реже: 1, 3, 7, 14 дней
    final n = p.getInt('perm_level') ?? 0;
    final days = [1, 3, 7, 14][n.clamp(0, 3)];
    await p.setInt('perm_level', n + 1);
    for (final i in miss) {
      await p.setInt('perm_snooze_${i.id}', now + days * 86400000);
    }
    late final Timer t;
    void close() {
      t.cancel();
      _entry?.remove();
      _entry = null;
    }
    t = Timer(const Duration(seconds: 10), close);
    _entry = OverlayEntry(builder: (c) => _Banner(names: miss.map((e) => e.title).join(', '), onClose: close, onOpen: () {
          close();
          openSheet();
        }));
    os.insert(_entry!);
  }

  static void openSheet() {
    final c = navigatorKey.currentContext;
    if (c == null) return;
    showModalBottomSheet(
      context: c,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF241B15),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (_) => const SafeArea(child: SingleChildScrollView(padding: EdgeInsets.fromLTRB(16, 16, 16, 8), child: PermissionsPanel())),
    );
  }
}

class _ResumeWaiter with WidgetsBindingObserver {
  final done = Completer<void>();
  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed && !done.isCompleted) done.complete();
  }
}

class _Banner extends StatelessWidget {
  final String names;
  final VoidCallback onClose, onOpen;
  const _Banner({required this.names, required this.onClose, required this.onOpen});
  @override
  Widget build(BuildContext context) => Positioned(
        top: MediaQuery.of(context).padding.top + 8,
        left: 12,
        right: 12,
        child: TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: 1),
          duration: const Duration(milliseconds: 450),
          curve: Curves.easeOutBack,
          builder: (_, v, child) => Opacity(opacity: v.clamp(0.0, 1.0).toDouble(), child: Transform.translate(offset: Offset(0, -30 * (1 - v)), child: child)),
          child: Material(
            color: Colors.transparent,
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 10, 4, 10),
              decoration: BoxDecoration(
                color: const Color(0xEE241B15),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: const Color(0x55F97316)),
                boxShadow: const [BoxShadow(color: Color(0x88000000), blurRadius: 24, offset: Offset(0, 8))],
              ),
              child: Row(children: [
                const CircleAvatar(radius: 17, backgroundColor: Color(0xFFEA580C), child: Icon(Icons.shield_rounded, color: Colors.white, size: 18)),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    const Text('Часть функций отключена', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 14)),
                    Text(names, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Color(0xFFA99887), fontSize: 12)),
                  ]),
                ),
                TextButton(onPressed: onOpen, child: const Text('Настроить', style: TextStyle(color: Color(0xFFF97316), fontWeight: FontWeight.w700))),
                IconButton(onPressed: onClose, icon: const Icon(Icons.close_rounded, size: 18, color: Color(0xFFA99887))),
              ]),
            ),
          ),
        ),
      );
}

/// Список разрешений: используется и в нижней шторке, и во вкладке настроек.
class PermissionsPanel extends StatefulWidget {
  const PermissionsPanel({super.key});
  @override
  State<PermissionsPanel> createState() => _PanelState();
}

class _PanelState extends State<PermissionsPanel> with WidgetsBindingObserver {
  List<PermItem> _list = [];
  final Map<String, bool> _ok = {}, _mute = {};
  bool _remind = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) _load();
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    final list = await PermissionGuard.available();
    final ok = <String, bool>{};
    for (final i in list) {
      ok[i.id] = await PermissionGuard.granted(i);
    }
    if (!mounted) return;
    setState(() {
      _list = list;
      _ok..clear()..addAll(ok);
      _mute..clear()..addEntries(list.map((i) => MapEntry(i.id, p.getBool('perm_mute_${i.id}') ?? false)));
      _remind = p.getBool('perm_remind') ?? true;
    });
  }

  Future<void> _setMute(PermItem i, bool v) async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('perm_mute_${i.id}', v);
    _load();
  }

  @override
  Widget build(BuildContext context) {
    const grey = Color(0xFFA99887);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('Разрешения', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w800)),
      const SizedBox(height: 2),
      const Text('Все они необязательны: без них отключится только соответствующая функция.', style: TextStyle(color: grey, fontSize: 12)),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        activeThumbColor: const Color(0xFFF97316),
        title: const Text('Напоминать о разрешениях', style: TextStyle(color: Colors.white, fontSize: 14)),
        value: _remind,
        onChanged: (v) async {
          final p = await SharedPreferences.getInstance();
          await p.setBool('perm_remind', v);
          _load();
        },
      ),
      for (final i in _list)
        Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: const Color(0xFF1B140F), borderRadius: BorderRadius.circular(16)),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(i.icon, color: _ok[i.id] == true ? const Color(0xFF22C55E) : const Color(0xFFF97316)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(i.title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
                Text(i.hint, style: const TextStyle(color: grey, fontSize: 12)),
                if (_ok[i.id] != true)
                  Wrap(spacing: 8, children: [
                    TextButton(
                      style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10), minimumSize: const Size(0, 32)),
                      onPressed: () async {
                        await PermissionGuard.request(i);
                        _load();
                      },
                      child: const Text('Разрешить', style: TextStyle(color: Color(0xFFF97316), fontWeight: FontWeight.w700)),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10), minimumSize: const Size(0, 32)),
                      onPressed: () => _setMute(i, !(_mute[i.id] ?? false)),
                      child: Text((_mute[i.id] ?? false) ? 'Напоминать' : 'Не напоминать', style: const TextStyle(color: grey)),
                    ),
                  ]),
              ]),
            ),
            if (_ok[i.id] == true) const Icon(Icons.check_circle_rounded, color: Color(0xFF22C55E), size: 20),
          ]),
        ),
    ]);
  }
}
