import 'dart:async';
import 'dart:io';
import 'dart:ui';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' hide Priority;
import 'package:flutter/services.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:provider/provider.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:open_file/open_file.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:crypto/crypto.dart';

import '../main.dart' show flutterLocalNotificationsPlugin, pushCallScreenIfNeeded;
import '../services/auth_service.dart';
import '../services/ws_service.dart';
import '../services/chat_service.dart';
import '../services/call_service.dart';
import '../services/notification_service.dart';
import '../services/media_sync_service.dart';
import '../models/chat.dart';
import '../models/user.dart';
import '../utils/theme.dart';
import '../utils/helpers.dart';
import '../utils/constants.dart';
import '../utils/globals.dart';
import '../utils/api_client.dart';
import 'chat_screen.dart';
import 'settings_screen.dart';
import '../widgets/avatar_widget.dart';

class HeaderPhrase {
  final String text;
  final bool isGreen;
  final bool hasEarth;
  final bool hasLock;

  HeaderPhrase(this.text, {this.isGreen = false, this.hasEarth = false, this.hasLock = false});
}

class ArtenAnimatedHeader extends StatefulWidget {
  final bool isConnected;
  const ArtenAnimatedHeader({super.key, required this.isConnected});

  @override
  State<ArtenAnimatedHeader> createState() => _ArtenAnimatedHeaderState();
}

class _ArtenAnimatedHeaderState extends State<ArtenAnimatedHeader> with TickerProviderStateMixin {
  late List<HeaderPhrase> _phrases;
  int _phraseIndex = 0;
  String _currentText = "";
  
  Timer? _typeTimer;
  Timer? _pauseTimer;
  Timer? _cursorTimer;
  bool _cursorVisible = true;
  
  late Ticker _fanTicker;
  double _fanRotation = 0.0;
  double _targetFanSpeed = 0.0;
  double _currentFanSpeed = 0.0;

  late AnimationController _earthCtrl;

  bool _isLockClosed = false;
  bool _blinkRedCross = true;
  Timer? _blinkTimer;

  bool _isInitDone = false;

  bool get _isCurrentRouteSafe {
    if (!mounted || !_isInitDone) return false;
    try {
      final route = ModalRoute.of(context);
      return route == null || route.isCurrent;
    } catch (_) {
      return false;
    }
  }

  @override
  void initState() {
    super.initState();
    
    _earthCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 2000))..repeat();

    _fanTicker = createTicker((elapsed) {
      if (mounted && _isCurrentRouteSafe) {
        setState(() {
          _currentFanSpeed += (_targetFanSpeed - _currentFanSpeed) * 0.05; 
          _fanRotation += _currentFanSpeed;
        });
      }
    });
    _fanTicker.start();
    
    _updatePhrases();
    if (!widget.isConnected) {
      _currentText = "Ожидание сети...";
    }
    
    _cursorTimer = Timer.periodic(const Duration(milliseconds: 500), (timer) {
      if (mounted && _isCurrentRouteSafe) setState(() => _cursorVisible = !_cursorVisible);
    });

    _blinkTimer = Timer.periodic(const Duration(milliseconds: 600), (timer) {
      if (mounted && _isCurrentRouteSafe) setState(() => _blinkRedCross = !_blinkRedCross);
    });
  }

  @override
  void didUpdateWidget(ArtenAnimatedHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isConnected != widget.isConnected) {
      _phraseIndex = 0;
      _updatePhrases();
      if (widget.isConnected) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _startTyping();
        });
      } else {
        _stopAll();
        _targetFanSpeed = 0.0; 
        setState(() { _currentText = "Ожидание сети..."; });
      }
    }
  }

  void _stopAll() {
    _typeTimer?.cancel();
    _pauseTimer?.cancel();
    _typeTimer = null;
    _pauseTimer = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isInitDone = true;
    if (!_isCurrentRouteSafe) {
      _stopAll();
      _targetFanSpeed = 0.0;
      setState(() {
        _currentText = "";
        _phraseIndex = 0;
      });
    } else if (widget.isConnected && _typeTimer == null && _pauseTimer == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _startTyping();
      });
    } else if (!widget.isConnected && _currentText.isEmpty) {
      setState(() { _currentText = "Ожидание сети..."; });
    }
  }

  void _updatePhrases() {
    _phrases = [
      HeaderPhrase("ARTEN Android"),
      HeaderPhrase("Облачный мессенджер"),
      HeaderPhrase("Приветствуем Вас!"),
      if (widget.isConnected) HeaderPhrase("Соединение зашифровано!"),
      if (widget.isConnected) HeaderPhrase("Передача данных...", hasEarth: true),
      if (widget.isConnected) HeaderPhrase("Безопасность (TLS SSL V3)", isGreen: true, hasLock: true),
      HeaderPhrase("Ваши чаты >>>")
    ];
    if (_phraseIndex >= _phrases.length) _phraseIndex = 0;
  }

  void _startTyping() {
    _stopAll();
    if (!mounted || !widget.isConnected || !_isCurrentRouteSafe) return;

    final targetPhrase = _phrases[_phraseIndex];
    int charIndex = 0;
    
    setState(() {
      _currentText = "";
      _isLockClosed = false;
      _targetFanSpeed = 0.8;
    });

    _pauseTimer = Timer(const Duration(milliseconds: 500), () {
      if (!mounted || !widget.isConnected || !_isCurrentRouteSafe) return;
      
      _typeTimer = Timer.periodic(const Duration(milliseconds: 40), (timer) {
        if (!mounted || !widget.isConnected || !_isCurrentRouteSafe) { timer.cancel(); return; }
        
        if (charIndex < targetPhrase.text.length) {
          setState(() { _currentText = targetPhrase.text.substring(0, charIndex + 1); });
          charIndex++;
        } else {
          timer.cancel();
          _typeTimer = null;
          setState(() => _targetFanSpeed = 0.01);

          if (targetPhrase.hasLock) {
            Future.delayed(const Duration(milliseconds: 500), () {
              if (mounted && _isCurrentRouteSafe) {
                HapticFeedback.lightImpact();
                setState(() => _isLockClosed = true);
              }
            });
          }
          _pauseTimer = Timer(const Duration(seconds: 3), _eraseAndNext);
        }
      });
    });
  }

  void _eraseAndNext() {
    _stopAll();
    if (!mounted || !widget.isConnected || !_isCurrentRouteSafe) return;
    
    _typeTimer = Timer.periodic(const Duration(milliseconds: 15), (timer) {
      if (!mounted || !widget.isConnected || !_isCurrentRouteSafe) { timer.cancel(); return; }
      
      if (_currentText.isNotEmpty) {
        setState(() { _currentText = _currentText.substring(0, _currentText.length - 1); });
      } else {
        timer.cancel();
        _typeTimer = null;
        _phraseIndex = (_phraseIndex + 1) % _phrases.length;
        _pauseTimer = Timer(const Duration(milliseconds: 300), _startTyping);
      }
    });
  }

  @override
  void dispose() {
    _stopAll();
    _cursorTimer?.cancel(); 
    _blinkTimer?.cancel();
    _fanTicker.dispose(); 
    _earthCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (widget.isConnected)
          Transform.rotate(
            angle: _fanRotation,
            child: Container(
              width: 22, height: 22,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: const SweepGradient(
                  colors: [
                    AppColors.green4, Colors.transparent, 
                    AppColors.green4, Colors.transparent, 
                    AppColors.green4, Colors.transparent
                  ],
                  stops: [0.0, 0.1, 0.33, 0.43, 0.66, 0.76],
                ),
                boxShadow: [
                  BoxShadow(
                    color: AppColors.green4.withValues(alpha: 0.8 * (_currentFanSpeed / 0.8).clamp(0.0, 1.0)), 
                    blurRadius: 16 * (_currentFanSpeed / 0.8).clamp(0.1, 1.0), 
                    spreadRadius: 2
                  )
                ]
              ),
            ),
          )
        else
          Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: 18, height: 18,
                decoration: const BoxDecoration(shape: BoxShape.circle, color: AppColors.txt3),
              ),
              AnimatedOpacity(
                opacity: _blinkRedCross ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 200),
                child: const Icon(Icons.close_rounded, color: AppColors.red2, size: 22),
              )
            ],
          ),
          
        const SizedBox(width: 12),

        Flexible(
          child: ClipRect(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    _currentText,
                    style: TextStyle(
                      fontSize: 16, 
                      fontWeight: FontWeight.w800, 
                      color: widget.isConnected && _phrases[_phraseIndex].isGreen ? AppColors.green4 : (widget.isConnected ? Colors.white : AppColors.txt2), 
                      letterSpacing: 0.5
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (widget.isConnected && _phrases[_phraseIndex].hasEarth && _currentText == _phrases[_phraseIndex].text)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: RotationTransition(
                      turns: _earthCtrl,
                      child: const Icon(Icons.public_rounded, color: AppColors.blue, size: 20),
                    ),
                  ),
                if (widget.isConnected && _phrases[_phraseIndex].hasLock && _currentText == _phrases[_phraseIndex].text)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 400),
                      transitionBuilder: (child, anim) => ScaleTransition(scale: anim, child: child),
                      child: Icon(
                        _isLockClosed ? Icons.lock_rounded : Icons.lock_open_rounded,
                        key: ValueKey(_isLockClosed),
                        color: AppColors.green4,
                        size: 20,
                      ),
                    ),
                  ),
                Opacity(
                  opacity: _cursorVisible ? 1.0 : 0.0,
                  child: const Text("|", style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: AppColors.green4)),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class HomeScreen extends StatefulWidget {
  static VoidCallback? triggerUpdateDownload;

  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  late WsService _wsService;
  late AuthService _authService;
  late ChatService _chatService;
  late CallService _callService;
  late NotificationService _notifService;

  StreamSubscription? _msgActionSub;
  bool _wsListenerAdded = false;
  bool _wasConnected = false;

  // ПЛАШКА ОБНОВЛЕНИЯ ВВЕРХУ ЭКРАНА
  bool _isUpdateDownloading = false;
  double _updateProgress = 0.0;
  bool _isUpdateReady = false;
  String _updateVersion = '';
  String? _updateSavePath;
  CancelToken? _updateCancelToken;

  void _ensureSystemUiRestored() {
    final cs = context.read<CallService>();
    if (cs.status == CallStatus.idle || cs.status == CallStatus.missed) {
      try { const MethodChannel('ru.arturnet.mess/system').invokeMethod('restoreSystemUI'); } catch (_) {}
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values).then((_) {
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      });
      SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarDividerColor: Colors.transparent,
        systemNavigationBarIconBrightness: Brightness.light,
        systemNavigationBarContrastEnforced: false,
      ));
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    appInForeground = true;
    _ensureSystemUiRestored();

    // Регистрация колбэка для удаленного запуска скачивания из экрана настроек
    HomeScreen.triggerUpdateDownload = () => _checkForApkUpdate(force: true);

    _wsService = context.read<WsService>();
    _authService = context.read<AuthService>();
    _chatService = context.read<ChatService>();
    _callService = context.read<CallService>();
    _notifService = context.read<NotificationService>();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _init();
      if (_notifService.pendingChatContact != null) { _openChat(_notifService.pendingChatContact!); _notifService.pendingChatContact = null; }
      if (_notifService.pendingShareAction != null) { _onMessageAction(_notifService.pendingShareAction!); _notifService.pendingShareAction = null; }
    });
  }

  void _checkReadyUpdateExists() {
    if (_isUpdateReady && _updateSavePath != null) {
      final f = File(_updateSavePath!);
      if (!f.existsSync() || f.lengthSync() < 1024 * 1024) {
        setState(() {
          _isUpdateReady = false;
          _updateSavePath = null;
        });
        SharedPreferences.getInstance().then((p) {
          p.remove('update_ready_path');
          p.remove('downloaded_apk_version');
        });
      }
    }
  }

  @override
  void dispose() {
    appInForeground = false;
    HomeScreen.triggerUpdateDownload = null;
    if (_wsListenerAdded) {
      _wsService.removeListener2(_onWsMessage);
      _wsService.removeListener(_onWsStateChange);
      _wsListenerAdded = false;
    }
    WidgetsBinding.instance.removeObserver(this);
    _msgActionSub?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) { 
      appInForeground = true; 
      _wsService.reconnectIfNeeded(); 
      _checkReadyUpdateExists(); // Скрывает кнопку, если кэш был очищен
      _ensureSystemUiRestored(); // Гарантированно восстанавливаем статус-бар и кнопки
    } else { 
      appInForeground = false; 
    }
  }

  Future<void> _init() async {
    if (!mounted) return;

    if (!_wsListenerAdded) {
      _wsService.addListener2(_onWsMessage);
      _wsService.addListener(_onWsStateChange);
      _wsListenerAdded = true;
    }

    if (!_wsService.connected && _authService.token != null) _wsService.connect(_authService.token!);

    if (_authService.token != null) {
      _notifService.setAuthToken(_authService.token!);
      _callService.setAuthToken(_authService.token!);
      _callService.setMyUsername(_authService.me?.username ?? '');
      _chatService.loadChats();
    }
    
    if (!mounted) return;
    await _msgActionSub?.cancel();
    _msgActionSub = _notifService.messageActions.listen((e) => _onMessageAction(e));
    _refreshFcmToken();
    
    // Запускаем проверку обновлений
    _checkForApkUpdate();
  }

  // --- ЛОГИКА ОБНОВЛЕНИЯ APK ---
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

  // Автоматическое удаление APK, если он уже успешно установлен
  Future<void> _cleanupInstalledApks(String currentVersion) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      Directory? dir;
      if (Platform.isAndroid) dir = await getExternalStorageDirectory();
      dir ??= await getApplicationSupportDirectory();
      
      final list = dir.listSync();
      for (var f in list) {
        if (f is File && (f.path.endsWith('.apk') || f.path.endsWith('.part'))) {
          final name = f.uri.pathSegments.last;
          final match = RegExp(r'ArturMessenger_v([\d\.]+)\.apk').firstMatch(name);
          if (match != null) {
            final apkVer = match.group(1)!;
            if (!_isVersionGreater(apkVer, currentVersion)) {
              try { f.deleteSync(); } catch (_) {}
            }
          }
        }
      }

      final downloadedVer = prefs.getString('downloaded_apk_version');
      if (downloadedVer != null && !_isVersionGreater(downloadedVer, currentVersion)) {
        await prefs.remove('downloaded_apk_version');
        await prefs.remove('downloaded_apk_hash');
        await prefs.remove('downloaded_apk_url');
      }
    } catch (_) {}
  }

  Future<void> _checkForApkUpdate({bool force = false}) async {
    if (!Platform.isAndroid) return;
    if (_callService.status != CallStatus.idle || 
        _notifService.pendingShareAction != null || 
        _notifService.pendingChatContact != null) {
      return;
    }

    try {
      final packageInfo = await PackageInfo.fromPlatform();
      await _cleanupInstalledApks(packageInfo.version);

      final prefs = await SharedPreferences.getInstance();
      if (!force) {
        final skipUntil = prefs.getInt('skip_update_until') ?? 0;
        if (DateTime.now().millisecondsSinceEpoch < skipUntil) return;
        if (prefs.getBool('opt_out_updates') == true) return;
      }

      final res = await ApiClient().dio.get('/api/server_settings');
      final data = res.data as Map<String, dynamic>;
      
      final serverVersion = data['apk_version']?.toString() ?? '';
      final apkUrl = data['apk_url']?.toString() ?? '';
      final apkHash = data['apk_hash']?.toString() ?? '';
      
      if (serverVersion.isEmpty || apkUrl.isEmpty) return;
      if (!_isVersionGreater(serverVersion, packageInfo.version)) return;

      Directory? dir = await getExternalStorageDirectory();
      dir ??= await getApplicationSupportDirectory();
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }

      final savePath = '${dir.path}/ArturMessenger_v$serverVersion.apk';
      final file = File(savePath);

      // Удаляем недокачанные куски прошлых сессий
      final partFile = File('$savePath.part');
      if (await partFile.exists()) {
        try { await partFile.delete(); } catch (_) {}
      }

      // Если файл уже скачан и полностью проверен
      if (await file.exists() && await _verifyApkHash(file, apkHash)) {
        if (!mounted) return;
        setState(() {
          _isUpdateReady = true;
          _updateVersion = serverVersion;
          _updateSavePath = savePath;
        });
        await prefs.setString('update_ready_path', savePath);
        return;
      } else if (await file.exists()) {
        try { await file.delete(); } catch (_) {}
      }

      // Запускаем фоновое скачивание
      _startBackgroundDownload(serverVersion, apkUrl, apkHash, savePath);

    } catch (e) {
      debugPrint('Background update check failed: $e');
    }
  }

  void _startBackgroundDownload(String version, String url, String serverHash, String savePath) async {
    final file = File(savePath);
    final partFile = File('$savePath.part');
    
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    if (await partFile.exists()) { try { await partFile.delete(); } catch (_) {} }
    if (await file.exists()) { try { await file.delete(); } catch (_) {} }

    _updateCancelToken = CancelToken();
    setState(() {
      _isUpdateDownloading = true;
      _updateProgress = 0.0;
      _updateVersion = version;
      _updateSavePath = savePath;
    });

    try {
      String fullUrl = url.trim();
      if (!fullUrl.startsWith('http://') && !fullUrl.startsWith('https://')) {
        if (!fullUrl.startsWith('/')) fullUrl = '/$fullUrl';
        fullUrl = '${AppConstants.baseUrl}$fullUrl';
      }

      // Скачиваем строго во временный .part файл
      await ApiClient().dio.download(
        fullUrl, 
        partFile.path,
        cancelToken: _updateCancelToken,
        onReceiveProgress: (rec, total) {
          if (total > 0 && mounted) {
            setState(() {
              _updateProgress = rec / total;
            });
          }
        },
      );

      // Проверяем целостность скачанного .part файла
      if (await _verifyApkHash(partFile, serverHash)) {
        if (await file.exists()) { try { await file.delete(); } catch (_) {} }
        await partFile.rename(savePath);

        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('update_ready_path', savePath);
        await prefs.setString('downloaded_apk_version', version);
        await prefs.setString('downloaded_apk_hash', serverHash.trim());
        await prefs.setString('downloaded_apk_url', url);

        if (mounted) {
          setState(() {
            _isUpdateDownloading = false;
            _isUpdateReady = true;
          });
        }
      } else {
        if (await partFile.exists()) { try { await partFile.delete(); } catch (_) {} }
        if (mounted) {
          setState(() => _isUpdateDownloading = false);
          showSnackBar(context, 'Ошибка: поврежденный файл обновления', isError: true);
        }
      }
    } catch (e) {
      if (_updateCancelToken?.isCancelled == true) {
        if (await partFile.exists()) { try { await partFile.delete(); } catch (_) {} }
        return;
      }

      debugPrint('Update download error: $e');
      if (await partFile.exists()) { try { await partFile.delete(); } catch (_) {} }
      if (mounted) {
        setState(() => _isUpdateDownloading = false);
        showSnackBar(context, 'Ошибка скачивания: $e', isError: true);
      }
    }
  }

  void _cancelDownload() {
    _updateCancelToken?.cancel();
    if (_updateSavePath != null) {
      final partFile = File('$_updateSavePath.part');
      final file = File(_updateSavePath!);
      if (partFile.existsSync()) { try { partFile.deleteSync(); } catch (_) {} }
      if (file.existsSync()) { try { file.deleteSync(); } catch (_) {} }
    }
    setState(() {
      _isUpdateDownloading = false;
      _updateProgress = 0.0;
    });
  }

  void _applyUpdateAndRestart() async {
    if (_updateSavePath == null) return;
    try {
      const channel = MethodChannel('ru.arturnet.mess/system');
      final dynamic res = await channel.invokeMethod('installPackage', {'path': _updateSavePath});
      final bool success = res == true;

      if (!success) {
        await OpenFile.open(_updateSavePath!, type: 'application/vnd.android.package-archive');
      } else {
        showSnackBar(context, 'Установка обновления...');
      }
    } catch (_) {
      await OpenFile.open(_updateSavePath!, type: 'application/vnd.android.package-archive');
    }
  }

  // Асинхронная проверка хэша и ZIP-структуры APK (защита от битых/недокачанных файлов)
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

  // Асинхронная очистка старых APK-файлов с диска
  Future<void> _cleanupOldApks(String currentPath) async {
    try {
      Directory? dir;
      if (Platform.isAndroid) dir = await getExternalStorageDirectory();
      dir ??= await getApplicationSupportDirectory();
      final entities = await dir.list().toList();
      for (var f in entities) {
        if (f is File && f.path.endsWith('.apk') && f.path != currentPath) {
          try { await f.delete(); } catch (_) {}
        }
      }
    } catch (_) {}
  }

  void _onWsStateChange() {
    if (!mounted) return;
    if (_wsService.connected && !_wasConnected) {
      if (_authService.token != null) {
        _chatService.loadChats();
        final mediaSync = context.read<MediaSyncService>();
        _chatService.syncPendingMessages(_wsService, mediaSync);
        _chatService.syncPendingActions(_wsService);
        
        _callService.processPendingCallRecords();
      }
    }
    _wasConnected = _wsService.connected;
  }

  Future<void> _refreshFcmToken() async {
    try {
      if (!mounted || _authService.token == null) return;
      final fcmToken = await FirebaseMessaging.instance.getToken();
      if (!mounted) return;
      if (fcmToken != null && fcmToken.isNotEmpty) {
        await _authService.registerFcmToken(fcmToken);
        if (!mounted) return;
        _wsService.send({'type': 'register_fcm', 'fcm_token': fcmToken});
      }
    } catch (_) {}
  }

   void _onWsMessage(Map<String, dynamic> data) {
    final type = data['type'] as String? ?? '';
    if (!mounted) return;
    
    final myUsername = _authService.me?.username ?? '';
    final senderStr = data['sender'] as String? ?? '';
    final receiverStr = data['receiver'] as String? ?? data['target'] as String? ?? '';

    if (senderStr.isNotEmpty && receiverStr.isNotEmpty && myUsername.isNotEmpty) {
      if (senderStr.toLowerCase() != myUsername.toLowerCase() && receiverStr.toLowerCase() != myUsername.toLowerCase()) {
        return;
      }
    }

    switch (type) {
      case 'msg':
        final isNew = _chatService.updateChatFromMessage(data, _authService.me?.username ?? '');
        if (isNew && _authService.token != null) _chatService.loadChats();
        
        final sender = data['sender'] as String? ?? '';
        final myUsername = _authService.me?.username ?? '';
        final mediaType = data['media_type'] as String? ?? '';
        if (sender.isNotEmpty && sender.toLowerCase() != myUsername.toLowerCase() && mediaType != 'call') {
          if (activeChat?.toLowerCase() != sender.toLowerCase()) {
            _notifService.showLocalNotificationForMessage(sender: sender, data: data);
          }
        }
        break;
      case 'del': 
        final id = (data['id'] as num?)?.toInt();
        if (id != null) _chatService.deleteMessageGlobally(id, _authService.me?.username ?? '');
        break;
      case 'edit': 
        final id = (data['id'] as num?)?.toInt();
        if (id != null) _chatService.editMessageGlobally(data, _authService.me?.isAdmin ?? false, _authService.me?.username ?? '');
        break;
      case 'self_read':
        final peerSr = (data['peer'] ?? '').toString();
        if (peerSr.isNotEmpty) _chatService.markChatRead(peerSr);
        break;
      case 'read':
        final target = data['target'] as String? ?? '';
        if (target.isNotEmpty && target.toLowerCase() != (_authService.me?.username ?? '').toLowerCase()) {
          _chatService.markChatRead(target);
        }
        final readId = (data['id'] as num?)?.toInt();
        if (readId != null) {
          _chatService.applyReadReceipt(data, _authService.me?.username ?? '').then((peer) {
            if (peer != null && mounted) _chatService.updateLastRead(peer);
          });
        }
        break;
      case 'delivered':
        final deliveredId = (data['id'] as num?)?.toInt();
        if (deliveredId != null) _chatService.markMessageDelivered(deliveredId);
        break;
      case 'presence':
        _chatService.updatePresence(data['user'] as String? ?? '', data['is_online'] == true);
        break;
      case 'typing':
      case 'typing_text':
        final sender = data['sender'] as String? ?? '';
        _chatService.setTyping(sender, true, text: data['text'], status: data['status']);
        Future.delayed(const Duration(seconds: 4), () { if (mounted) _chatService.setTyping(sender, false); });
        break;
      case 'profile_update':
        _authService.fetchMe();
        break;
      case 'auth_fail':
        _wsService.disconnect(); _chatService.clearChats(); _authService.logout();
        Navigator.of(context).pushNamedAndRemoveUntil('/login', (route) => false);
        break;
      case 'call_offer':
        _callService.handleIncomingOfferForeground(data, _wsService.send).then((_) {
          if (appInForeground && _callService.status != CallStatus.idle) {
            pushCallScreenIfNeeded();
          }
        });
        break;
      case 'call_received': _callService.handleCallReceived(); break;
      case 'call_answer': _callService.handleAnswer(data); break;
      case 'call_ice': _callService.handleIce(data); break;
      case 'call_end': _callService.handleCallEnd(data); break;
      case 'call_meta': _callService.handleMeta(data); break;
      case 'call_ping': _callService.handleCallPing(data); break;
      case 'peer_disconnected': _callService.handlePeerDisconnected(data['user'] as String? ?? ''); break;
    }
  }

  void _onMessageAction(Map<String, dynamic> action) {
    if (!mounted) return;
    
    final cs = context.read<CallService>();
    if (cs.status != CallStatus.idle && cs.status != CallStatus.missed) {
      showSnackBar(context, 'Сначала завершите текущий звонок');
      return;
    }

    final actionType = action['action'] as String? ?? '';
    if (actionType == 'open_chat') {
      final contact = action['contact'] as String? ?? '';
      if (contact.isNotEmpty && activeChat != contact) {
        navigatorKey.currentState?.popUntil((route) => route.settings.name == '/' || route.settings.name == '/home' || route.isFirst);
        _openChat(contact);
      }
    } else if (actionType == 'share_text') {
      _showShareDialog(text: action['text'] as String?);
    } else if (actionType == 'share_files') {
      _showShareDialog(files: action['files'] as List?);
    }
  }

  void _showShareDialog({String? text, List? files}) {
    showModalBottomSheet(
      context: context, backgroundColor: AppColors.surface, isScrollControlled: true,
      builder: (ctx) {
        final chats = _chatService.chats;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(width: 40, height: 5, margin: const EdgeInsets.symmetric(vertical: 12), decoration: BoxDecoration(color: AppColors.border2, borderRadius: BorderRadius.circular(2.5))),
              const Padding(padding: EdgeInsets.all(16.0), child: Text('Поделиться в...', style: TextStyle(color: AppColors.white, fontSize: 18, fontWeight: FontWeight.bold))),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true, itemCount: chats.length,
                  itemBuilder: (itemCtx, index) {
                    final chat = chats[index];
                    return ListTile(
                      leading: AvatarWidget(username: chat.contact, avatarUrl: chat.avatarUrl(AppConstants.baseUrl), radius: 24, size: 48),
                      title: Text(chat.effectiveName, style: const TextStyle(color: AppColors.white, fontWeight: FontWeight.w600)),
                      onTap: () {
                        Navigator.pop(ctx);
                        Future.delayed(const Duration(milliseconds: 250), () {
                          final alreadyOpenSameChat = activeChat != null &&
                              activeChat!.toLowerCase() == chat.contact.toLowerCase();
                          if (alreadyOpenSameChat) {
                            navigatorKey.currentState?.pushReplacement(MaterialPageRoute(
                              builder: (_) => ChatScreen(
                                contact: chat.contact,
                                sharedText: text,
                                sharedFiles: files,
                              ),
                            ));
                          } else {
                            navigatorKey.currentState?.push(MaterialPageRoute(
                              builder: (_) => ChatScreen(
                                contact: chat.contact,
                                sharedText: text,
                                sharedFiles: files,
                              ),
                            ));
                          }
                        });
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _openUserSearchSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => _UserSearchSheet(
        onUserSelected: (username, user) {
          Navigator.pop(ctx);
          _openChat(username, user);
        },
      ),
    );
  }

  void _openChat(String contact, [User? user]) {
    if (user != null) {
      final exists = _chatService.chats.any((c) => c.contact.toLowerCase() == contact.toLowerCase());
      if (!exists) {
        _chatService.chats.insert(0, Chat(contact: user.username, displayName: user.displayName, avatar: user.avatar, isOnline: user.isOnline));
        _chatService.notifyListeners();
      }
    }
    if (activeChat != null && activeChat!.toLowerCase() == contact.toLowerCase()) {
      return;
    }
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => ChatScreen(contact: contact)));
  }

 @override
  Widget build(BuildContext context) {
    final cs = context.watch<CallService>();
    if (cs.status != CallStatus.idle && cs.status != CallStatus.missed) {
      return const Scaffold(backgroundColor: Colors.black);
    }

    final wsConnected = context.watch<WsService>().connected;
    final me = context.watch<AuthService>().me;

    // Автоматическая проверка: если кэш был очищен в Настройках, плашка исчезнет
    _checkReadyUpdateExists();

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        // Если обновление готово — запускаем установку при выходе на рабочий стол
        if (_isUpdateReady && _updateSavePath != null) {
          final f = File(_updateSavePath!);
          if (f.existsSync() && f.lengthSync() > 1024 * 1024) {
            try {
              const channel = MethodChannel('ru.arturnet.mess/system');
              await channel.invokeMethod('installPackage', {'path': _updateSavePath});
            } catch (_) {}
          }
        }
        // Сворачиваем приложение на рабочий стол
        SystemNavigator.pop();
      },
      child: Scaffold(
        backgroundColor: Colors.transparent,
        extendBodyBehindAppBar: false,
        floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
        floatingActionButton: Container(
          decoration: BoxDecoration(
            gradient: AppColors.bubbleGradient,
            borderRadius: BorderRadius.circular(22),
            boxShadow: [BoxShadow(color: AppColors.green4.withValues(alpha: 0.5), blurRadius: 20, offset: const Offset(0, 8))],
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(22),
              onTap: _openUserSearchSheet,
              child: const Padding(padding: EdgeInsets.all(18), child: Icon(Icons.edit_rounded, color: Colors.white, size: 26)),
            ),
          ),
        ),
      body: Stack(
        children: [
          Container(decoration: const BoxDecoration(gradient: AppColors.bgGradient)),
          SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 14, 4),
                  child: Row(
                    children: [
                      Expanded(child: Align(alignment: Alignment.centerLeft, child: ArtenAnimatedHeader(isConnected: wsConnected))),
                      Material(
                        color: AppColors.surface2.withValues(alpha: 0.7),
                        shape: const CircleBorder(side: BorderSide(color: Color(0x14FFFFFF))),
                        child: IconButton(
                          icon: const Icon(Icons.settings_rounded, size: 22, color: AppColors.txt),
                          onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SettingsScreen())),
                        ),
                      ),
                      const SizedBox(width: 10),
                      GestureDetector(
                        onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SettingsScreen())),
                        child: Container(
                          padding: const EdgeInsets.all(2),
                          decoration: const BoxDecoration(gradient: AppColors.bubbleGradient, shape: BoxShape.circle),
                          child: AvatarWidget(username: me?.username ?? '', avatarUrl: me?.avatarUrl(AppConstants.baseUrl) ?? '', radius: 19, size: 38),
                        ),
                      ),
                    ],
                  ),
                ),
                if (_isUpdateDownloading)
                  Container(
                    margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    decoration: BoxDecoration(
                      color: AppColors.surface2,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: AppColors.border2),
                    ),
                    child: Row(
                      children: [
                        const SizedBox(
                          width: 16, height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.green4),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Загрузка обновления v$_updateVersion (${(_updateProgress * 100).toInt()}%)',
                                style: const TextStyle(color: AppColors.white, fontSize: 12, fontWeight: FontWeight.bold),
                              ),
                              const SizedBox(height: 4),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(2),
                                child: LinearProgressIndicator(
                                  value: _updateProgress,
                                  minHeight: 3,
                                  backgroundColor: AppColors.bg3,
                                  color: AppColors.green4,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        GestureDetector(
                          onTap: _cancelDownload,
                          child: Container(
                            padding: const EdgeInsets.all(4),
                            decoration: BoxDecoration(color: AppColors.bg3, shape: BoxShape.circle),
                            child: const Icon(Icons.close, size: 14, color: AppColors.txt3),
                          ),
                        ),
                      ],
                    ),
                  ),

                if (_isUpdateReady)
                  Container(
                    margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: AppColors.green4.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: AppColors.green4.withValues(alpha: 0.4)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.check_circle_rounded, color: AppColors.green4, size: 20),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Обновление v$_updateVersion готово',
                            style: const TextStyle(color: AppColors.white, fontSize: 12, fontWeight: FontWeight.bold),
                          ),
                        ),
                        ElevatedButton(
                          onPressed: _applyUpdateAndRestart,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppColors.green4,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                          ),
                          child: const Text('ПЕРЕЗАПУСТИТЬ', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800)),
                        ),
                      ],
                    ),
                  ),

                GestureDetector(
                  onTap: _openUserSearchSheet,
                  child: Container(
                    margin: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(20),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.2),
                          blurRadius: 10,
                          offset: const Offset(0, 4),
                        )
                      ]
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(20),
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                          decoration: BoxDecoration(
                            color: AppColors.surface2.withValues(alpha: 0.75),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: Colors.white.withValues(alpha: 0.1), width: 1),
                          ),
                          child: Row(
                            children: const [
                              Icon(Icons.search_rounded, color: AppColors.txt3, size: 22),
                              SizedBox(width: 12),
                              Text('Поиск или новый чат', style: TextStyle(color: AppColors.txt2, fontSize: 16, fontWeight: FontWeight.w500)),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: Consumer<ChatService>(
                    builder: (ctx, chatService, child) => _buildChatList(chatService.chats),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      ),
    );
  }

  Widget _buildChatList(List<Chat> chats) {
    if (chats.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(padding: const EdgeInsets.all(24), decoration: BoxDecoration(color: AppColors.surface.withValues(alpha: 0.5), shape: BoxShape.circle), child: Icon(Icons.chat_bubble_outline_rounded, size: 56, color: AppColors.green4.withValues(alpha: 0.5))),
            const SizedBox(height: 24),
            const Text('Нет активных чатов', style: TextStyle(color: AppColors.txt3, fontSize: 16, fontWeight: FontWeight.w500)),
          ],
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.only(top: 4, bottom: 110), itemCount: chats.length,
      itemBuilder: (ctx, i) {
        final chat = chats[i]; final bool hasUnread = chat.unread > 0;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
          child: Material(
            color: hasUnread ? AppColors.green4.withValues(alpha: 0.12) : AppColors.surface2.withValues(alpha: 0.55),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22), side: BorderSide(color: hasUnread ? AppColors.green4.withValues(alpha: 0.35) : Colors.white.withValues(alpha: 0.05))),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
          onTap: () => _openChat(chat.contact), highlightColor: AppColors.green4.withValues(alpha: 0.1), splashColor: AppColors.green4.withValues(alpha: 0.1),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                Stack(
                  children: [
                    AvatarWidget(username: chat.contact, avatarUrl: chat.avatarUrl(AppConstants.baseUrl), radius: 26, size: 52),
                    if (chat.isOnline) Positioned(bottom: 0, right: 0, child: Container(width: 16, height: 16, decoration: BoxDecoration(color: AppColors.green5, shape: BoxShape.circle, border: Border.all(color: AppColors.bg, width: 2.5)))),
                  ],
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Expanded(child: Text(chat.effectiveName, style: const TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.bold), overflow: TextOverflow.ellipsis)),
                              if (chat.lastTime.isNotEmpty) Text(DateHelpers.formatShortTime(chat.lastTime), style: TextStyle(color: hasUnread ? AppColors.green4 : AppColors.txt3, fontSize: 13, fontWeight: hasUnread ? FontWeight.w600 : FontWeight.normal)),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Expanded(child: Text(chat.typing ? 'печатает...' : chat.lastMsg, style: TextStyle(color: chat.typing ? AppColors.green4 : (hasUnread ? AppColors.txt : AppColors.txt2), fontSize: 14, fontStyle: chat.typing ? FontStyle.italic : FontStyle.normal), maxLines: 1, overflow: TextOverflow.ellipsis)),
                              if (hasUnread) ...[const SizedBox(width: 12), Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4), decoration: BoxDecoration(color: AppColors.green4, borderRadius: BorderRadius.circular(18)), child: Text('${chat.unread}', style: const TextStyle(color: AppColors.bg, fontSize: 12, fontWeight: FontWeight.bold)))],
                            ],
                          ),
                        ],
                      ),
                ),
              ],
            ),
          ),
        ),
          ),
        );
      },
    );
  }
}

class _UserSearchSheet extends StatefulWidget {
  final Function(String, User?) onUserSelected;

  const _UserSearchSheet({required this.onUserSelected});

  @override
  State<_UserSearchSheet> createState() => _UserSearchSheetState();
}

class _UserSearchSheetState extends State<_UserSearchSheet> {
  final _searchCtrl = TextEditingController();
  List<User> _results = [];
  bool _loading = false;
  Timer? _debounce;

  void _onSearch(String q) {
    _debounce?.cancel();
    if (q.isEmpty) {
      setState(() { _results = []; _loading = false; });
      return;
    }
    setState(() => _loading = true);
    _debounce = Timer(const Duration(milliseconds: 400), () async {
      final chatService = context.read<ChatService>();
      final res = await chatService.searchUsers(q);
      if (mounted) {
        setState(() { _results = res; _loading = false; });
      }
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _debounce?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    
    return BackdropFilter(
      filter: ImageFilter.blur(sigmaX: 15, sigmaY: 15),
      child: Container(
        height: MediaQuery.of(context).size.height * 0.85,
        padding: EdgeInsets.only(bottom: bottomInset),
        decoration: BoxDecoration(
          color: AppColors.surface.withValues(alpha: 0.85),
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          border: Border.all(color: Colors.white.withValues(alpha: 0.05)),
        ),
        child: Column(
          children: [
            Container(width: 40, height: 5, margin: const EdgeInsets.only(top: 12, bottom: 16), decoration: BoxDecoration(color: AppColors.border2, borderRadius: BorderRadius.circular(2.5))),
            const Text('Глобальный поиск', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
            
            Padding(
              padding: const EdgeInsets.all(16.0),
              child: TextField(
                controller: _searchCtrl,
                onChanged: _onSearch,
                autofocus: true,
                style: const TextStyle(color: AppColors.txt),
                decoration: InputDecoration(
                  hintText: 'Имя или логин пользователя...',
                  prefixIcon: const Icon(Icons.search, color: AppColors.txt3),
                  filled: true,
                  fillColor: AppColors.surface2.withValues(alpha: 0.5),
                  contentPadding: const EdgeInsets.symmetric(vertical: 0),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                ),
              ),
            ),

            Expanded(
              child: _loading 
                ? const Center(child: CircularProgressIndicator(color: AppColors.green4))
                : _searchCtrl.text.isEmpty
                  ? const Center(child: Text('Введите имя для поиска', style: TextStyle(color: AppColors.txt3)))
                  : _results.isEmpty 
                    ? const Center(child: Text('Пользователи не найдены', style: TextStyle(color: AppColors.txt3)))
                    : ListView.builder(
                        itemCount: _results.length,
                        itemBuilder: (ctx, i) {
                          final u = _results[i];
                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                            leading: Stack(
                              children: [
                                AvatarWidget(username: u.username, avatarUrl: u.avatarUrl(AppConstants.baseUrl), radius: 24, size: 48),
                                if (u.isOnline) Positioned(bottom: 0, right: 0, child: Container(width: 14, height: 14, decoration: BoxDecoration(color: AppColors.green5, shape: BoxShape.circle, border: Border.all(color: AppColors.surface, width: 2.5))))
                              ]
                            ),
                            title: Text(u.effectiveName, style: const TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                            subtitle: u.effectiveName != u.username ? Text('@${u.username}', style: const TextStyle(color: AppColors.txt3, fontSize: 14)) : null,
                            onTap: () => widget.onUserSelected(u.username, u),
                          );
                        }
                      ),
            )
          ],
        ),
      ),
    );
  }
}
