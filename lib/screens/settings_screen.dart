import '../utils/permission_guard.dart';
import 'dart:async';
import 'dart:io';
import 'dart:ui';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:image_picker/image_picker.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:open_file/open_file.dart';
import 'package:crypto/crypto.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../services/auth_service.dart';
import '../services/ws_service.dart';
import '../services/chat_service.dart';
import '../services/media_sync_service.dart';
import '../services/db_service.dart';
import '../models/auth_session.dart';
import '../utils/theme.dart';
import '../utils/constants.dart';
import '../utils/helpers.dart';
import '../utils/app_cache_manager.dart';
import '../utils/api_client.dart';
import '../widgets/avatar_widget.dart';
import 'home_screen.dart';
import 'login_screen.dart';
import '../main.dart' show flutterLocalNotificationsPlugin;

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  int _tab = 0;
  final _displayNameCtrl = TextEditingController();
  final _picker = ImagePicker();
  List<AuthSession> _sessions = [];
  bool _sessionsLoading = false;
  int _maxMb = 100;
  int _sessionMaxDays = 1095;
  int _inactivityDays = 0;
  bool _recordCalls = false;
  bool _compress = true;
  String _stunUrl = '';
  String _turnUrl = '';
  String _turnUser = '';
  String _turnPass = '';
  final bool _srvLoading = false;
  String _cacheSizeStr = 'Вычисление...';

  String _appName = 'Messenger';
  String _appVersion = '...';
  String _buildNumber = '...';

  bool _isCheckingForUpdate = false;
  int? _patchVersion;
  final _shorebirdUpdater = ShorebirdUpdater();

  bool _optLoudspeaker = false;
  bool _optLargeButtons = false;
  bool _optFullscreenCalls = false;
  bool _optAutoAnswer = false;

  // Для APK обновлений
  String? _serverApkVersion;
  String? _serverApkUrl;
  String? _serverApkHash;
  int _skipUntil = 0;
  bool _optOutUpdates = false;
  Timer? _skipTimer;
  String _skipTimeLeft = '';

  @override
  void initState() {
    super.initState();
    _startSkipTimer();
    _loadLocalPrefs();
    _loadProfile();
    _loadSessions();
    _loadServerSettings();
    _calcCache();
    _loadAppInfo();
    _loadPatchVersion();
  }

  void _startSkipTimer() {
    _skipTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_skipUntil > 0) {
        final diff = DateTime.fromMillisecondsSinceEpoch(_skipUntil).difference(DateTime.now());
        if (diff.isNegative) {
          setState(() { _skipUntil = 0; _skipTimeLeft = ''; });
        } else {
          setState(() {
            _skipTimeLeft = '${diff.inDays}д ${diff.inHours % 24}ч ${diff.inMinutes % 60}м';
          });
        }
      }
    });
  }

  @override
  void dispose() {
    _displayNameCtrl.dispose();
    _skipTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadLocalPrefs() async {
    final p = await SharedPreferences.getInstance();
    
    // Зачищаем установленный APK файл при входе в настройки
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final currentVer = packageInfo.version;
      final downloadedVer = p.getString('downloaded_apk_version');
      if (downloadedVer != null && !_isVersionGreater(downloadedVer, currentVer)) {
        await _deleteAllDownloadedApks();
        await p.remove('downloaded_apk_version');
        await p.remove('downloaded_apk_hash');
        await p.remove('downloaded_apk_url');
      }
    } catch (_) {}

    // Тянем инфу с сервера для всех пользователей
    try {
      final res = await ApiClient().dio.get('/api/server_settings');
      final data = res.data as Map<String, dynamic>;
      _serverApkVersion = data['apk_version']?.toString();
      _serverApkUrl = data['apk_url']?.toString();
      _serverApkHash = data['apk_hash']?.toString();
    } catch (_) {}

    if (mounted) {
      setState(() {
        _optLoudspeaker = p.getBool('opt_loudspeaker') ?? false;
        _optLargeButtons = p.getBool('opt_large_buttons') ?? false;
        _optFullscreenCalls = p.getBool('opt_fullscreen') ?? false;
        _optAutoAnswer = p.getBool('opt_auto_answer') ?? false;
        
        _skipUntil = p.getInt('skip_update_until') ?? 0;
        _optOutUpdates = p.getBool('opt_out_updates') ?? false;
      });
    }
  }

  // Скопированная из home_screen проверка
  bool _isVersionGreater(String serverVer, String currentVer) {
    try {
      List<int> sParts = serverVer.split('.').map((e) => int.tryParse(e) ?? 0).toList();
      List<int> cParts = currentVer.split('.').map((e) => int.tryParse(e) ?? 0).toList();
      int len = math.max(sParts.length, cParts.length);
      for (int i = 0; i < len; i++) {
        int s = i < sParts.length ? sParts[i] : 0;
        int c = i < cParts.length ? cParts[i] : 0;
        if (s > c) return true;
        if (s < c) return false;
      }
    } catch (_) {}
    return false;
  }

  Future<bool> _verifyApkHash(File file, String expectedHash) async {
    final cleanExpected = expectedHash.trim().toLowerCase();
    try {
      if (!await file.exists()) return false;
      final len = await file.length();
      if (len < 1024 * 1024) return false;

      final raf = await file.open();
      final header = await raf.read(4);
      await raf.close();
      if (header.length < 4 || header[0] != 0x50 || header[1] != 0x4B || header[2] != 0x03 || header[3] != 0x04) {
        return false;
      }

      if (cleanExpected.isEmpty) return true;
      final digest = await sha256.bind(file.openRead()).first;
      final actualHash = digest.toString().toLowerCase().trim();
      return actualHash == cleanExpected;
    } catch (_) {
      return false;
    }
  }

  // Запуск установщика с гарантированным запросом разрешения
  Future<void> _installApk(String filePath) async {
    final file = File(filePath);
    if (!await file.exists() || await file.length() == 0) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Файл обновления не найден'), backgroundColor: AppColors.red2));
      return;
    }

    if (Platform.isAndroid) {
      final installPermission = await Permission.requestInstallPackages.status;
      if (!installPermission.isGranted) {
        final res = await Permission.requestInstallPackages.request();
        if (!res.isGranted) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Разрешите установку приложений в настройках'), backgroundColor: AppColors.red2));
          await openAppSettings();
          return;
        }
      }

      // Пытаемся запустить фоновую установку через системный PackageInstaller
      try {
        const channel = MethodChannel('ru.arturnet.mess/system');
        final dynamic res = await channel.invokeMethod('installPackage', {'path': filePath});
        if (res == true) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Установка обновления...')));
          return;
        }
      } catch (_) {}
    }

    // Резервный запуск через системное окно файлов
    final result = await OpenFile.open(
      filePath, 
      type: 'application/vnd.android.package-archive',
    );
    
    if (result.type != ResultType.done && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Ошибка запуска установки: ${result.message}'), backgroundColor: AppColors.red2));
    }
  }

  // Асинхронное удаление всех скачанных APK с диска
  Future<void> _deleteAllDownloadedApks() async {
    try {
      Directory? dir;
      if (Platform.isAndroid) dir = await getExternalStorageDirectory();
      dir ??= await getApplicationSupportDirectory();
      final entities = await dir.list().toList();
      for (var f in entities) {
        if (f is File && f.path.endsWith('.apk')) {
          try { await f.delete(); } catch (_) {}
        }
      }
    } catch (_) {}
  }

  void _showUpdateDialog(String version, String url, String serverHash) async {
    final prefs = await SharedPreferences.getInstance();
    
    Directory? dir;
    if (Platform.isAndroid) dir = await getExternalStorageDirectory();
    dir ??= await getApplicationSupportDirectory();
    
    final savePath = '${dir.path}/ArturMessenger_v$version.apk';
    final file = File(savePath);
    
    final savedVer = prefs.getString('downloaded_apk_version');
    final savedHash = prefs.getString('downloaded_apk_hash');
    final savedUrl = prefs.getString('downloaded_apk_url');

    bool shouldDelete = false;
    if (await file.exists()) {
      if (savedVer != version) shouldDelete = true;
      if (savedUrl != null && savedUrl != url) shouldDelete = true;
      if (serverHash.trim().isNotEmpty && (savedHash != serverHash.trim() || !(await _verifyApkHash(file, serverHash)))) {
        shouldDelete = true;
      }
    }

    if (shouldDelete) {
      try { await file.delete(); } catch (_) {}
      await prefs.remove('downloaded_apk_version');
      await prefs.remove('downloaded_apk_hash');
      await prefs.remove('downloaded_apk_url');
    }

    bool isAlreadyDownloaded = await file.exists() && 
                               await file.length() > 0 &&
                               await _verifyApkHash(file, serverHash);
                               
    bool isDownloading = false;
    double progress = 0.0;
    CancelToken? cancelToken;

    if (!mounted) return;

    showDialog(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black.withValues(alpha: 0.85),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          return AlertDialog(
            backgroundColor: AppColors.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24), side: const BorderSide(color: AppColors.border2)),
            title: const Row(
              children: [
                Icon(Icons.system_update_rounded, color: AppColors.green4, size: 28),
                SizedBox(width: 12),
                Expanded(child: Text('Обновление', style: TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 18))),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isAlreadyDownloaded 
                    ? 'Обновление v$version успешно проверено и готово к установке.'
                    : 'Новая версия мессенджера (v$version). Нажмите кнопку ниже для загрузки.',
                  style: const TextStyle(color: AppColors.txt2, fontSize: 14, height: 1.4),
                ),
                if (isDownloading) ...[
                  const SizedBox(height: 24),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: LinearProgressIndicator(
                      value: progress,
                      backgroundColor: AppColors.surface2,
                      color: AppColors.green4,
                      minHeight: 8,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text('Загрузка: ${(progress * 100).toInt()}%', style: const TextStyle(color: AppColors.green4, fontSize: 12, fontWeight: FontWeight.bold)),
                ]
              ],
            ),
            actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            actions: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.green4,
                      foregroundColor: AppColors.bg,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    ),
                    onPressed: isDownloading ? null : () async {
                      if (isAlreadyDownloaded) {
                        Navigator.pop(ctx);
                        await _installApk(savePath);
                      } else {
                        setModalState(() => isDownloading = true);
                        cancelToken = CancelToken();
                        final androidPlugin = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
                        
                        try {
                          // ИСПРАВЛЕНИЕ: Создаем папку, если Android её удалил
                          if (!await file.parent.exists()) {
                            await file.parent.create(recursive: true);
                          }
                          if (file.existsSync()) { try { file.deleteSync(); } catch (_) {} }
                          
                          String fullUrl = url.trim();
                          if (!fullUrl.startsWith('http://') && !fullUrl.startsWith('https://')) {
                            if (!fullUrl.startsWith('/')) fullUrl = '/$fullUrl';
                            fullUrl = '${AppConstants.baseUrl}$fullUrl';
                          }

                          await ApiClient().dio.download(
                            fullUrl, savePath,
                            cancelToken: cancelToken,
                            deleteOnError: true,
                            onReceiveProgress: (rec, total) async {
                              if (total > 0) {
                                final p = rec / total;
                                setModalState(() => progress = p);
                              }
                            }
                          );
                          
                          await androidPlugin?.stopForegroundService();
                          await flutterLocalNotificationsPlugin.cancel(999999);

                          if (!(await _verifyApkHash(file, serverHash))) {
                            if (file.existsSync()) file.deleteSync();
                            await prefs.remove('downloaded_apk_version');
                            await prefs.remove('downloaded_apk_hash');
                            await prefs.remove('downloaded_apk_url');
                            setModalState(() => isDownloading = false);
                            if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Ошибка: Файл поврежден (хэш не совпадает)'), backgroundColor: AppColors.red2));
                            return;
                          }
                          
                          await prefs.setString('downloaded_apk_version', version);
                          await prefs.setString('downloaded_apk_hash', serverHash.trim());
                          await prefs.setString('downloaded_apk_url', url);
                          
                          setModalState(() {
                            isDownloading = false;
                            isAlreadyDownloaded = true;
                          });
                          
                          Navigator.pop(ctx);
                          await _installApk(savePath);
                        } catch (e) {
                          if (file.existsSync()) { try { file.deleteSync(); } catch (_) {} }
                          await prefs.remove('downloaded_apk_version');
                          await prefs.remove('downloaded_apk_hash');
                          await prefs.remove('downloaded_apk_url');
                          await androidPlugin?.stopForegroundService();
                          await flutterLocalNotificationsPlugin.cancel(999999);
                          
                          if (!cancelToken!.isCancelled) {
                            setModalState(() => isDownloading = false);
                            // Показываем точную ошибку (например, 404 если файл удален на сервере)
                            if (mounted) showSnackBar(context, 'Ошибка скачивания: $e', isError: true);
                          }
                        }
                      }
                    },
                    child: Text(isAlreadyDownloaded ? 'УСТАНОВИТЬ' : 'ОБНОВИТЬ', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                  ),
                  const SizedBox(height: 10),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.red2,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
                    ),
                    onPressed: () {
                      if (isDownloading) {
                        cancelToken?.cancel();
                        if (file.existsSync()) { try { file.deleteSync(); } catch (_) {} }
                        flutterLocalNotificationsPlugin.cancel(999999);
                      }
                      Navigator.pop(ctx);
                    },
                    child: const Text('ЗАКРЫТЬ', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  ),
                ],
              ),
            ],
          );
        }
      )
    );
  }

  Future<void> _loadAppInfo() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (mounted) {
        setState(() {
          _appName = info.appName;
          _appVersion = info.version;
          _buildNumber = info.buildNumber;
        });
      }
    } catch (_) {}
  }

  Future<void> _loadPatchVersion() async {
    try {
      if (_shorebirdUpdater.isAvailable) {
        final patch = await _shorebirdUpdater.readCurrentPatch();
        if (mounted && patch != null) {
          setState(() => _patchVersion = patch.number);
        }
      }
    } catch (_) {}
  }

  Future<void> _checkForUpdates() async {
    setState(() => _isCheckingForUpdate = true);
    try {
      if (!_shorebirdUpdater.isAvailable) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('OTA-обновления доступны только в релизной сборке Shorebird'),
            backgroundColor: AppColors.surface2,
          ));
        }
        return;
      }

      final status = await _shorebirdUpdater.checkForUpdate();
      if (status == UpdateStatus.outdated) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Доступно обновление! Скачиваем...'),
            backgroundColor: AppColors.surface2,
          ));
        }
        await _shorebirdUpdater.update();
        if (mounted) {
          _showRestartDialog();
        }
      } else if (status == UpdateStatus.restartRequired) {
        if (mounted) {
          _showRestartDialog();
        }
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('У вас самая актуальная версия'),
            backgroundColor: AppColors.surface2,
          ));
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Ошибка обновления: $e'),
          backgroundColor: AppColors.red,
        ));
      }
    } finally {
      if (mounted) setState(() => _isCheckingForUpdate = false);
    }
  }

  void _showRestartDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text('Обновление готово', style: TextStyle(color: AppColors.white)),
        content: const Text(
          'Патч успешно загружен. Чтобы применить новый код, необходимо жестко перезапустить приложение.',
          style: TextStyle(color: AppColors.txt2),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Позже', style: TextStyle(color: AppColors.txt3)),
          ),
          ElevatedButton(
            onPressed: () {
              if (Platform.isAndroid) {
                exit(0); 
              } else {
                SystemNavigator.pop();
              }
            },
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.green4),
            child: const Text('Перезапустить', style: TextStyle(color: AppColors.bg)),
          ),
        ],
      ),
    );
  }

  Future<void> _calcCache() async {
    final size = await AppCacheManager.getCacheSize();
    if (mounted) {
      setState(() => _cacheSizeStr = DateHelpers.formatFileSize(size));
    }
  }

  Future<void> _loadProfile() async {
    final auth = context.read<AuthService>();
    await auth.fetchMe();
    if (mounted && auth.me != null) {
      _displayNameCtrl.text = auth.me!.displayName;
    }
  }

  Future<void> _loadSessions() async {
    setState(() => _sessionsLoading = true);
    final auth = context.read<AuthService>();
    final list = await auth.getSessions();
    if (mounted) {
      setState(() {
        _sessions = list;
        _sessionsLoading = false;
      });
    }
  }

  Future<void> _loadServerSettings() async {
    final auth = context.read<AuthService>();
    return; // админка только в веб-версии
    final data = await auth.getServerSettings();
    if (mounted && data.isNotEmpty) {
      setState(() {
        _maxMb = (data['max_upload_mb'] as num?)?.toInt() ?? 100;
        _sessionMaxDays = (data['session_max_days'] as num?)?.toInt() ?? 1095;
        _inactivityDays = (data['inactivity_days'] as num?)?.toInt() ?? 0;
        _recordCalls = data['record_calls'] == true;
        _compress = data['compress'] != false; // По умолчанию true
        _stunUrl = data['stun_url'] ?? '';
        _turnUrl = data['turn_url'] ?? '';
        _turnUser = data['turn_user'] ?? '';
        _turnPass = data['turn_pass'] ?? '';
      });
    }
  }

  Future<void> _saveProfile() async {
    final auth = context.read<AuthService>();
    await auth.updateProfile(displayName: _displayNameCtrl.text.trim());
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Профиль сохранён'),
          backgroundColor: AppColors.surface2));
    }
  }

  Future<void> _uploadAvatar() async {
    final file = await _picker.pickImage(source: ImageSource.gallery, imageQuality: 85);
    if (file == null) return;
    final auth = context.read<AuthService>();
    final mediaSync = context.read<MediaSyncService>();
    try {
      final url = await mediaSync.uploadFile(File(file.path));
      if (url != null) {
        await auth.updateProfile(avatar: url);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('Аватар обновлён'),
              backgroundColor: AppColors.surface2));
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('Ошибка: $e'),
            backgroundColor: AppColors.red));
      }
    }
  }

  Future<void> _logout() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text('Выход', style: TextStyle(color: AppColors.white)),
        content: const Text('Выйти из аккаунта?', style: TextStyle(color: AppColors.txt2)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Отмена', style: TextStyle(color: AppColors.txt3))),
          ElevatedButton(onPressed: () => Navigator.pop(context, true), style: ElevatedButton.styleFrom(backgroundColor: AppColors.red), child: const Text('Выйти', style: TextStyle(color: Colors.white))),
        ],
      ),
    );
    if (confirmed != true) return;
    
    final p = await SharedPreferences.getInstance();
    await p.setInt('tx_bytes', 0);
    await p.setInt('rx_bytes', 0);
    await p.setInt('p2p_tx_bytes', 0);
    await p.setInt('p2p_rx_bytes', 0);

    if (mounted) context.read<ChatService>().clearChats();
    await context.read<AuthService>().logout();
    context.read<WsService>().disconnect();
    
    if (mounted) {
      Navigator.of(context).pushAndRemoveUntil(MaterialPageRoute(builder: (_) => const LoginScreen()), (_) => false);
    }
  }



  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthService>();
    final isAdmin = auth.me?.isAdmin ?? false;
    
    final tabs = [
      _buildProfileTab(auth),
      _buildCustomizationTab(), // 1
      _buildSessionsTab(auth),
      _buildStorageTab(),
      _buildAppInfoTab(),
      _buildNetworkStatsTab(), 
      const SingleChildScrollView(padding: EdgeInsets.all(16), child: PermissionsPanel()),
    ];

    return Scaffold(
      backgroundColor: Colors.transparent,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: AppColors.panel.withValues(alpha: 0.85),
        elevation: 0,
        flexibleSpace: ClipRect(
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
            child: Container(color: Colors.transparent),
          ),
        ),
        title: const Text('Настройки', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
        leading: IconButton(icon: const Icon(Icons.arrow_back_rounded, size: 26), onPressed: () => Navigator.pop(context)),
      ),
      body: Stack(
        children: [
          Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                colors: [Color(0xFF1A110B), Color(0xFF0E0B09), Color(0xFF140C07)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
            ),
          ),
          SafeArea(
            child: Column(
              children: [
                Container(
                  margin: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _tabBtn('Профиль', 0),
                        _tabBtn('Звонки', 1),
                        _tabBtn('Устройства', 2),
                        _tabBtn('Данные', 3),
                        _tabBtn('Приложение', 4),
                        _tabBtn('Сеть', 5), 
                        _tabBtn('Разрешения', 6),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: IndexedStack(
                    index: _tab,
                    children: tabs,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _tabBtn(String label, int idx) {
    final active = _tab == idx;
    return GestureDetector(
      onTap: () => setState(() => _tab = idx),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        margin: const EdgeInsets.only(right: 8),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
        decoration: BoxDecoration(
          color: active ? AppColors.green4.withValues(alpha: 0.2) : AppColors.surface.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: active ? AppColors.green4 : Colors.transparent),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? AppColors.green4 : AppColors.txt2,
            fontSize: 14,
            fontWeight: active ? FontWeight.bold : FontWeight.w600,
          ),
        ),
      ),
    );
  }

  Widget _buildGlassCard({required Widget child}) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
        child: Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: AppColors.surface.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: Colors.white.withValues(alpha: 0.05)),
          ),
          child: child,
        ),
      ),
    );
  }

  Widget _buildProfileTab(AuthService auth) {
    if (auth.me == null) return const Center(child: CircularProgressIndicator(color: AppColors.green4));
    final me = auth.me!;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildGlassCard(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Stack(
                  children: [
                    AvatarWidget(username: me.username, avatarUrl: me.avatarUrl(AppConstants.baseUrl), size: 88, radius: 44),
                    Positioned(
                      bottom: 0, right: 0,
                      child: GestureDetector(
                        onTap: _uploadAvatar,
                        child: Container(width: 32, height: 32, decoration: BoxDecoration(color: AppColors.green4, shape: BoxShape.circle, border: Border.all(color: AppColors.bg, width: 3)), child: const Icon(Icons.camera_alt_rounded, color: Colors.white, size: 16)),
                      ),
                    ),
                  ],
                ),
                const SizedBox(width: 20),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _label('ИМЯ ПОЛЬЗОВАТЕЛЯ'),
                      Text(me.displayName.isNotEmpty ? me.displayName : '—', style: const TextStyle(color: AppColors.white, fontSize: 18, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 12),
                      _label('USERNAME'),
                      Text('@${me.username}', style: const TextStyle(color: AppColors.green4, fontSize: 15, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 20),
                      _label('ИЗМЕНИТЬ ИМЯ'),
                      const SizedBox(height: 8),
                      TextField(controller: _displayNameCtrl, style: const TextStyle(color: AppColors.txt), decoration: InputDecoration(hintText: me.username, filled: true, fillColor: AppColors.surface2, border: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: BorderSide.none))),
                      const SizedBox(height: 16),
                      SizedBox(width: double.infinity, height: 48, child: ElevatedButton(onPressed: _saveProfile, child: const Text('Сохранить'))),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (me.isAdmin) ...[
            const SizedBox(height: 16),
            _sectionTitle('ПРАВА ДОСТУПА'),
            _buildGlassCard(
              child: Wrap(
                spacing: 10, runSpacing: 10,
                children: [
                  _badge('ADMIN', AppColors.green4.withValues(alpha: 0.2), AppColors.green4, AppColors.green4),
                  if (me.canCall) _badge('ЗВОНКИ', AppColors.surface2, Colors.transparent, AppColors.txt),
                  if (me.canEdit) _badge('ПРАВКА', AppColors.surface2, Colors.transparent, AppColors.txt),
                  if (me.canHtml) _badge('HTML', AppColors.surface2, Colors.transparent, AppColors.txt),
                  if (me.canPreview) _badge('PREVIEW', AppColors.surface2, Colors.transparent, AppColors.txt),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCustomizationTab() {
    Widget customSwitch({required String title, required String subtitle, required bool value, required Function(bool) onChanged}) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: const TextStyle(color: AppColors.txt, fontSize: 16)),
                  const SizedBox(height: 2),
                  Text(subtitle, style: const TextStyle(color: AppColors.txt3, fontSize: 12)),
                ],
              ),
            ),
            Switch(
              value: value,
              activeThumbColor: AppColors.green4,
              onChanged: onChanged,
            ),
          ],
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _buildGlassCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(children: [Icon(Icons.palette_rounded, color: AppColors.green4, size: 28), SizedBox(width: 12), Text('Кастомизация звонков', style: TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 18))]),
              const SizedBox(height: 16),
              customSwitch(
                title: 'Громкая связь',
                subtitle: 'Включать динамик по умолчанию',
                value: _optLoudspeaker,
                onChanged: (v) async {
                  setState(() => _optLoudspeaker = v);
                  final p = await SharedPreferences.getInstance();
                  p.setBool('opt_loudspeaker', v);
                },
              ),
              const Divider(color: AppColors.border2, height: 1),
              customSwitch(
                title: 'Большие кнопки',
                subtitle: 'Режим бабушкофона во время звонка',
                value: _optLargeButtons,
                onChanged: (v) async {
                  setState(() => _optLargeButtons = v);
                  final p = await SharedPreferences.getInstance();
                  p.setBool('opt_large_buttons', v);
                },
              ),
              const Divider(color: AppColors.border2, height: 1),
              customSwitch(
                title: 'Полноэкранные звонки',
                subtitle: 'Открывать поверх других окон (требует прав)',
                value: _optFullscreenCalls,
                onChanged: (v) async {
                  bool finalValue = v;
                  if (v) {
                    const channel = MethodChannel('ru.arturnet.mess/system');
                    // Если разрешение не дано, Android вернет false и откроет настройки.
                    final granted = await channel.invokeMethod<bool>('requestOverlayPermission') ?? false;
                    try {
                      final androidPlugin = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
                      if (androidPlugin != null) await androidPlugin.requestFullScreenIntentPermission();
                    } catch (_) {}
                    
                    if (!granted) {
                      finalValue = false; // Откатываем ползунок обратно, если нет прав
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Разрешите отображение поверх окон и попробуйте снова')));
                      }
                    }
                  }
                  
                  final p = await SharedPreferences.getInstance();
                  setState(() {
                    _optFullscreenCalls = finalValue;
                    // Если выключили полный экран, принудительно выключаем и автоответ
                    if (!finalValue) _optAutoAnswer = false; 
                  });
                  await p.setBool('opt_fullscreen', finalValue);
                  if (!finalValue) await p.setBool('opt_auto_answer', false);
                },
              ),
              const Divider(color: AppColors.border2, height: 1),
              customSwitch(
                title: 'Автоответ',
                subtitle: 'Работает только с полноэкранными звонками',
                value: _optAutoAnswer,
                onChanged: (v) async {
                  if (v && !_optFullscreenCalls) {
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Сначала включите "Полноэкранные звонки"')));
                    return; // Не даем включить автоответ
                  }
                  setState(() => _optAutoAnswer = v);
                  final p = await SharedPreferences.getInstance();
                  p.setBool('opt_auto_answer', v);
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildAppInfoTab() {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          const SizedBox(height: 20),
          Container(width: 100, height: 100, decoration: BoxDecoration(color: AppColors.surface2, shape: BoxShape.circle, border: Border.all(color: AppColors.green4, width: 2)), child: const Icon(Icons.forum_rounded, size: 50, color: AppColors.green4)),
          const SizedBox(height: 16),
          Text(_appName, style: const TextStyle(color: AppColors.white, fontSize: 22, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Text('Версия: $_appVersion+$_buildNumber', style: const TextStyle(color: AppColors.txt2, fontSize: 16)),
          if (_patchVersion != null) ...[
            const SizedBox(height: 6),
            Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4), decoration: BoxDecoration(color: AppColors.green4.withValues(alpha: 0.2), borderRadius: BorderRadius.circular(14)), child: Text('OTA патч: #$_patchVersion', style: const TextStyle(color: AppColors.green4, fontSize: 12, fontWeight: FontWeight.bold))),
          ],
          const SizedBox(height: 32),
          _buildGlassCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(children: [Icon(Icons.system_update_alt_rounded, color: AppColors.green4, size: 28), SizedBox(width: 12), Text('Shorebird OTA', style: TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 18))]),
                const SizedBox(height: 12),
                const Text('Установка минорных патчей без скачивания APK.', style: TextStyle(color: AppColors.txt2, fontSize: 13, height: 1.4)),
                const SizedBox(height: 16),
                SizedBox(width: double.infinity, height: 44, child: ElevatedButton(onPressed: _isCheckingForUpdate ? null : _checkForUpdates, child: _isCheckingForUpdate ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2)) : const Text('Проверить патчи'))),
              ],
            ),
          ),
          const SizedBox(height: 16),
          
          // НОВЫЙ БЛОК: ОБНОВЛЕНИЯ ПРИЛОЖЕНИЯ (APK)
          if (Platform.isAndroid)
            _buildGlassCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(children: [Icon(Icons.android_rounded, color: AppColors.blue, size: 28), SizedBox(width: 12), Text('Обновление приложения', style: TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 18))]),
                  const SizedBox(height: 16),
                  
                  if (_optOutUpdates) ...[
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(color: AppColors.red.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(14), border: Border.all(color: AppColors.red.withValues(alpha: 0.3))),
                      child: const Row(
                        children: [
                          Icon(Icons.block, color: AppColors.red2, size: 20),
                          SizedBox(width: 10),
                          Expanded(child: Text('Вы отказались от получения обновлений.', style: TextStyle(color: AppColors.red2, fontSize: 13))),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity, height: 44,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(backgroundColor: AppColors.blue, foregroundColor: Colors.white),
                        onPressed: () async {
                          final p = await SharedPreferences.getInstance();
                          await p.setBool('opt_out_updates', false);
                          setState(() => _optOutUpdates = false);
                        },
                        child: const Text('Возобновить получение'),
                      ),
                    ),
                  ] else ...[
                    _infoRow('Текущая версия', _appVersion),
                    const Divider(color: AppColors.border2, height: 24),
                    
                    if (_serverApkVersion != null && _serverApkVersion!.isNotEmpty) ...[
                      _infoRow('Версия на сервере', _serverApkVersion!),
                      if (_serverApkHash != null && _serverApkHash!.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('SHA-256: ', style: TextStyle(color: AppColors.txt3, fontSize: 12)),
                            Expanded(child: Text(_serverApkHash!, style: const TextStyle(color: AppColors.txt2, fontSize: 10, fontFamily: 'monospace'))),
                          ],
                        ),
                      ],
                      if (_serverApkUrl != null && _serverApkUrl!.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        GestureDetector(
                          onTap: () async {
                            final fullUrl = _serverApkUrl!.startsWith('/') ? '${AppConstants.baseUrl}$_serverApkUrl' : _serverApkUrl!;
                            final uri = Uri.parse(fullUrl);
                            if (await canLaunchUrl(uri)) launchUrl(uri, mode: LaunchMode.externalApplication);
                          },
                          child: const Text('Скачать файл вручную', style: TextStyle(color: AppColors.blue, fontSize: 13, decoration: TextDecoration.underline)),
                        ),
                      ],
                      const SizedBox(height: 16),
                      
                      if (_isVersionGreater(_serverApkVersion!, _appVersion))
                        SizedBox(
                          width: double.infinity, height: 44,
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(backgroundColor: AppColors.red2, foregroundColor: Colors.white),
                            onPressed: () async {
                              Directory? dir;
                              if (Platform.isAndroid) dir = await getExternalStorageDirectory();
                              dir ??= await getApplicationSupportDirectory();
                              final savePath = '${dir.path}/ArturMessenger_v$_serverApkVersion.apk';
                              final file = File(savePath);

                              // Если файл уже скачан и проверен — устанавливаем
                              if (await file.exists() && await _verifyApkHash(file, _serverApkHash ?? '')) {
                                await _installApk(savePath);
                              } else {
                                // Если не скачан или был отменен крестиком — запускаем фоновую загрузку и выходим на главный экран
                                HomeScreen.triggerUpdateDownload?.call();
                                if (mounted) {
                                  Navigator.pop(context);
                                }
                              }
                            },
                            child: const Text('УСТАНОВИТЬ ДОСТУПНОЕ ОБНОВЛЕНИЕ'),
                          ),
                        )
                      else
                        const Center(child: Text('У вас установлена последняя версия', style: TextStyle(color: AppColors.green4, fontSize: 13, fontWeight: FontWeight.bold))),
                        
                    ] else ...[
                      const Center(child: Text('Сервер не предоставляет обновлений', style: TextStyle(color: AppColors.txt3, fontSize: 13))),
                    ],
                    
                    if (_skipUntil > 0) ...[
                      const SizedBox(height: 16),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(color: AppColors.yellow.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(14), border: Border.all(color: AppColors.yellow.withValues(alpha: 0.3))),
                        child: Column(
                          children: [
                            Text('Вы пропустили обновление на:', style: const TextStyle(color: AppColors.txt2, fontSize: 12)),
                            const SizedBox(height: 4),
                            Text(_skipTimeLeft, style: const TextStyle(color: AppColors.yellow, fontSize: 16, fontWeight: FontWeight.bold, fontFamily: 'monospace')),
                            const SizedBox(height: 12),
                            SizedBox(
                              width: double.infinity, height: 36,
                              child: ElevatedButton(
                                style: ElevatedButton.styleFrom(backgroundColor: AppColors.surface2, foregroundColor: AppColors.txt),
                                onPressed: () async {
                                  final p = await SharedPreferences.getInstance();
                                  await p.setInt('skip_update_until', 0);
                                  setState(() => _skipUntil = 0);
                                },
                                child: const Text('Отменить пропуск'),
                              ),
                            )
                          ],
                        ),
                      ),
                    ],
                    
                    const SizedBox(height: 24),
                    Center(
                      child: GestureDetector(
                        onTap: () async {
                          final confirm = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              backgroundColor: AppColors.surface,
                              title: const Text('Внимание', style: TextStyle(color: AppColors.white)),
                              content: const Text('Вы точно хотите отказаться от получения обновлений? Вы не будете получать новые функции и исправления ошибок.', style: TextStyle(color: AppColors.txt2)),
                              actions: [
                                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена', style: TextStyle(color: AppColors.txt3))),
                                ElevatedButton(
                                  style: ElevatedButton.styleFrom(backgroundColor: AppColors.red2),
                                  onPressed: () => Navigator.pop(ctx, true),
                                  child: const Text('Да, отказаться'),
                                )
                              ]
                            )
                          );
                          if (confirm == true) {
                            final p = await SharedPreferences.getInstance();
                            await p.setBool('opt_out_updates', true);
                            await p.setInt('skip_update_until', 0); // СБРОС ТАЙМЕРА В НОЛЬ
                            await p.remove('downloaded_apk_version');
                            await p.remove('downloaded_apk_hash');
                            await p.remove('downloaded_apk_url');
                            await _deleteAllDownloadedApks(); // Очищаем диск от APK
                            setState(() {
                              _optOutUpdates = true;
                              _skipUntil = 0;
                              _skipTimeLeft = '';
                            });
                          }
                        },
                        child: const Text('Отказаться от получения обновлений', style: TextStyle(color: AppColors.txt3, fontSize: 12, decoration: TextDecoration.underline)),
                      ),
                    )
                  ],
                ],
              ),
            ),
          const SizedBox(height: 16),
          _buildGlassCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(children: [Icon(Icons.info_outline_rounded, color: AppColors.green4, size: 28), SizedBox(width: 12), Text('Среда выполнения', style: TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 18))]),
                const SizedBox(height: 16),
                _infoRow('Система обновлений', 'Shorebird Code Push'),
                const Divider(color: AppColors.border2, height: 24),
                _infoRow('Платформа', Platform.isAndroid ? 'Android' : (Platform.isIOS ? 'iOS' : 'Web/Desktop')),
                const Divider(color: AppColors.border2, height: 24),
                _infoRow('Движок UI', 'Flutter'),
              ],
            ),
          ),
          const SizedBox(height: 20),
        ],
      ),
    );
  }

  Widget _buildNetworkStatsTab() {
    return FutureBuilder(
      future: SharedPreferences.getInstance(),
      builder: (context, snapshot) {
        if (!snapshot.hasData) return const Center(child: CircularProgressIndicator(color: AppColors.green4));
        final p = snapshot.data as SharedPreferences;
        final tx = p.getInt('tx_bytes') ?? 0;
        final rx = p.getInt('rx_bytes') ?? 0;
        final p2pTx = p.getInt('p2p_tx_bytes') ?? 0;
        final p2pRx = p.getInt('p2p_rx_bytes') ?? 0;
        
        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              _buildGlassCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(children: [Icon(Icons.cloud_queue_rounded, color: AppColors.green4, size: 28), SizedBox(width: 12), Text('Сервер (HTTP/WS)', style: TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 18))]),
                    const SizedBox(height: 16),
                    _infoRow('Домен', AppConstants.baseUrl.replaceAll('https://', '')),
                    const Divider(color: AppColors.border2, height: 24),
                    _infoRow('Отправлено', DateHelpers.formatFileSize(tx)),
                    const Divider(color: AppColors.border2, height: 24),
                    _infoRow('Получено', DateHelpers.formatFileSize(rx)),
                  ]
                )
              ),
              const SizedBox(height: 16),
              _buildGlassCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(children: [Icon(Icons.wifi_tethering_rounded, color: AppColors.blue, size: 28), SizedBox(width: 12), Text('WebRTC (P2P/TURN)', style: TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 18))]),
                    const SizedBox(height: 16),
                    _infoRow('Отправлено', DateHelpers.formatFileSize(p2pTx)),
                    const Divider(color: AppColors.border2, height: 24),
                    _infoRow('Получено', DateHelpers.formatFileSize(p2pRx)),
                  ]
                )
              ),
              const SizedBox(height: 24),
              SizedBox(
                width: double.infinity, height: 48,
                child: ElevatedButton(
                  onPressed: () { p.setInt('tx_bytes', 0); p.setInt('rx_bytes', 0); p.setInt('p2p_tx_bytes', 0); p.setInt('p2p_rx_bytes', 0); setState((){}); },
                  style: ElevatedButton.styleFrom(backgroundColor: AppColors.red.withValues(alpha: 0.15), foregroundColor: AppColors.red),
                  child: const Text('Сбросить статистику'),
                ),
              )
            ]
          )
        );
      }
    );
  }

  Widget _buildSessionsTab(AuthService auth) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
          child: Row(
            children: [
              const Text('АКТИВНЫЕ СЕАНСЫ', style: TextStyle(color: AppColors.txt2, fontSize: 13, fontWeight: FontWeight.bold, letterSpacing: 1)),
              const Spacer(),
              TextButton(onPressed: _logout, style: TextButton.styleFrom(foregroundColor: AppColors.red), child: const Text('ВЫЙТИ ИЗ АККАУНТА', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold))),
            ],
          ),
        ),
        Expanded(
          child: _sessionsLoading
              ? const Center(child: CircularProgressIndicator(color: AppColors.green4, strokeWidth: 2.5))
              : RefreshIndicator(
                  onRefresh: _loadSessions, color: AppColors.green4,
                  child: ListView.builder(padding: const EdgeInsets.symmetric(horizontal: 16), itemCount: _sessions.length, itemBuilder: (_, i) => _sessionItem(_sessions[i], auth)),
                ),
        ),
      ],
    );
  }

  Widget _buildStorageTab() {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildGlassCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(children: [Icon(Icons.storage_rounded, color: AppColors.green4, size: 28), SizedBox(width: 12), Text('Кэш приложения', style: TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 18))]),
                const SizedBox(height: 12),
                const Text('Медиафайлы и сообщения занимают:', style: TextStyle(color: AppColors.txt2, fontSize: 14)),
                const SizedBox(height: 8),
                Text(_cacheSizeStr, style: const TextStyle(color: AppColors.green4, fontSize: 28, fontWeight: FontWeight.w900)),
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity, height: 52,
                  child: ElevatedButton(
                    onPressed: () async {
                      setState(() => _cacheSizeStr = 'Очистка...');
                      await AppCacheManager.clearCache();
                      await DbService().clearCache();
                      MediaLayoutCache.instance.clear();
                      await Future.delayed(const Duration(milliseconds: 300)); 
                      await _calcCache();
                      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Кэш очищен')));
                    },
                    style: ElevatedButton.styleFrom(backgroundColor: AppColors.red.withValues(alpha: 0.15), foregroundColor: AppColors.red),
                    child: const Text('Очистить кэш'),
                  ),
                ),
                const SizedBox(height: 12),
                const Text('Внимание: это удалит скачанные фото и видео с устройства, но они останутся на сервере.', style: TextStyle(color: AppColors.txt3, fontSize: 12), textAlign: TextAlign.center),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _sessionItem(AuthSession s, AuthService auth) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      child: _buildGlassCard(
        child: Row(
          children: [
            Container(padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: s.isCurrent ? AppColors.green4.withValues(alpha: 0.2) : AppColors.surface2, borderRadius: BorderRadius.circular(16)), child: Icon(s.isApiToken ? Icons.key_rounded : _deviceIcon(s.device), color: s.isCurrent ? AppColors.green4 : AppColors.txt2, size: 28)),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [Flexible(child: Text('${s.device} / ${s.browser}', style: const TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 15), overflow: TextOverflow.ellipsis))]),
                  const SizedBox(height: 4),
                  if (s.appVersion != null && s.appVersion!.isNotEmpty) 
                    Text('Клиент: v${s.appVersion}${s.otaPatch != null && s.otaPatch!.isNotEmpty ? ' (OTA: ${s.otaPatch})' : ''}', style: const TextStyle(color: AppColors.blue, fontSize: 11, fontWeight: FontWeight.bold)),
                  Text('IP: ${s.ip.isNotEmpty ? s.ip : '—'}', style: const TextStyle(color: AppColors.blue, fontSize: 10, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 4),
                  Text('Вход: ${DateHelpers.formatDateTime(s.createdAt)}', style: const TextStyle(color: AppColors.txt3, fontSize: 11)),
                  Text('Активен: ${DateHelpers.formatDateTime(s.lastActive)}', style: const TextStyle(color: AppColors.green4, fontSize: 11)),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      if (s.isCurrent) Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4), decoration: BoxDecoration(color: AppColors.green4.withValues(alpha: 0.2), borderRadius: BorderRadius.circular(14)), child: const Text('ЭТО УСТРОЙСТВО', style: TextStyle(color: AppColors.green4, fontSize: 10, fontWeight: FontWeight.bold))),
                      if (s.isApiToken) ...[const SizedBox(width: 8), Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4), decoration: BoxDecoration(color: AppColors.blue.withValues(alpha: 0.2), borderRadius: BorderRadius.circular(14)), child: const Text('API ТОКЕН', style: TextStyle(color: AppColors.blue, fontSize: 10, fontWeight: FontWeight.bold)))],
                    ],
                  ),
                ],
              ),
            ),
            if (s.isCurrent)
              IconButton(icon: Icon(s.pushEnabled ? Icons.notifications_active_rounded : Icons.notifications_off_rounded, color: s.pushEnabled ? AppColors.green4 : AppColors.txt3, size: 24), onPressed: () async { await auth.setPushEnabled(!s.pushEnabled); _loadSessions(); })
            else
              IconButton(icon: const Icon(Icons.delete_outline_rounded, color: AppColors.red, size: 24), onPressed: () async { await auth.deleteSession(s.token); _loadSessions(); }),
          ],
        ),
      ),
    );
  }

  IconData _deviceIcon(String device) {
    if (device.contains('Android') || device.contains('iPhone') || device.contains('iPad')) return Icons.phone_android_rounded;
    return Icons.desktop_windows_rounded;
  }






  Widget _srvSetting({required String title, required String subtitle, required int value, required void Function(int) onChanged, required int min, required int max}) {
    final ctrl = TextEditingController(text: value.toString());
    return Row(
      children: [
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(title, style: const TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 15)), const SizedBox(height: 4), Text(subtitle, style: const TextStyle(color: AppColors.txt3, fontSize: 12))])),
        const SizedBox(width: 16),
        SizedBox(width: 80, child: TextField(controller: ctrl, keyboardType: TextInputType.number, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.green4, fontWeight: FontWeight.bold, fontSize: 16), decoration: InputDecoration(filled: true, fillColor: AppColors.surface2, contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12), border: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: BorderSide.none)), onChanged: (v) { final n = int.tryParse(v); if (n != null && n >= min && n <= max) onChanged(n); })),
      ],
    );
  }

  Widget _sectionTitle(String t) => Padding(padding: const EdgeInsets.only(bottom: 12, left: 4), child: Text(t, style: const TextStyle(color: AppColors.txt2, fontSize: 13, fontWeight: FontWeight.bold, letterSpacing: 1)));
  Widget _label(String t) => Padding(padding: const EdgeInsets.only(bottom: 4), child: Text(t, style: const TextStyle(color: AppColors.txt3, fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 1)));
  Widget _infoRow(String label, String value) => Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [Text(label, style: const TextStyle(color: AppColors.txt3, fontSize: 14)), Text(value, style: const TextStyle(color: AppColors.white, fontSize: 14, fontWeight: FontWeight.w600))]);
  Widget _badge(String text, Color bg, Color border, Color textColor) => Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(14), border: Border.all(color: border)), child: Text(text, style: TextStyle(color: textColor, fontSize: 11, fontWeight: FontWeight.bold)));
}
