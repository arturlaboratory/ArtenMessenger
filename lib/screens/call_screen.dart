import 'dart:async';
import 'dart:ui' show FontFeature, ImageFilter;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/call_service.dart';
import '../services/chat_service.dart';
import '../models/chat.dart';
import '../utils/constants.dart';
import '../utils/globals.dart';
import '../main.dart' show flutterLocalNotificationsPlugin;

class CallScreen extends StatefulWidget {
  const CallScreen({super.key});

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> with TickerProviderStateMixin {
  Timer? _durationTimer;
  int _durationSecs = 0;
  bool _isPopped = false;
  late final CallService _cs;

  late AnimationController _pulseCtrl;
  late Animation<double> _pulseWave1;
  late Animation<double> _pulseWave2;
  late Animation<double> _pulseWave3;

  // Состояние сворачивания панели: true - компактный мини-док, false - расширенная панель
  bool _isControlsMinimized = false;
  Timer? _autoMinimizeTimer;
  bool _autoArmed = false;

  // Нормализованные координаты PiP (1.0 = правый край, 0.0 = самый верх)
  // По умолчанию окно ВСЕГДА в правом верхнем углу
  double _pipNormX = 1.0;
  double _pipNormY = 0.0;

  bool? _large;

  @override
  void initState() {
    super.initState();

    flutterLocalNotificationsPlugin.cancel(888888);
    Future.delayed(const Duration(milliseconds: 600), () {
      flutterLocalNotificationsPlugin.cancel(888888);
    });

    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    )..repeat();

    _pulseWave1 = Tween<double>(begin: 0.9, end: 1.5).animate(
      CurvedAnimation(parent: _pulseCtrl, curve: const Interval(0.0, 0.7, curve: Curves.easeOutCubic)),
    );
    _pulseWave2 = Tween<double>(begin: 0.9, end: 1.85).animate(
      CurvedAnimation(parent: _pulseCtrl, curve: const Interval(0.2, 0.9, curve: Curves.easeOutCubic)),
    );
    _pulseWave3 = Tween<double>(begin: 0.9, end: 2.2).animate(
      CurvedAnimation(parent: _pulseCtrl, curve: const Interval(0.4, 1.0, curve: Curves.easeOutCubic)),
    );

    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);

    _cs = context.read<CallService>();
    _cs.addListener(_onCallStateChanged);

    if (_cs.status == CallStatus.connected && _cs.isIceConnected) {
      _startTimer();
    }
    if (_cs.status == CallStatus.idle || _cs.status == CallStatus.missed) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _popScreen());
    }

    SharedPreferences.getInstance().then((p) {
      if (mounted) setState(() => _large = p.getBool('opt_large_buttons') ?? false);
    });
  }

  void _onCallStateChanged() {
    if (!mounted || _isPopped) return;
    final cs = context.read<CallService>();

    if (cs.status == CallStatus.connected && cs.isIceConnected) {
      _startTimer();
      if (_pulseCtrl.isAnimating) _pulseCtrl.stop();
      if (!_autoArmed) {
        _autoArmed = true;
        _resetAutoMinimize();
      }
    } else if (cs.status == CallStatus.reconnecting) {
      _autoArmed = false;
      _autoMinimizeTimer?.cancel();
      if (_isControlsMinimized) setState(() => _isControlsMinimized = false);
    } else if (cs.status == CallStatus.idle || cs.status == CallStatus.missed) {
      _popScreen();
    }
  }

  void _startTimer() {
    _durationTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final cs = context.read<CallService>();
      if (cs.connectedAt != null) {
        setState(() {
          _durationSecs = DateTime.now().difference(cs.connectedAt!).inSeconds;
        });
      } else {
        setState(() => _durationSecs++);
      }
    });
  }

  void _resetAutoMinimize() {
    _autoMinimizeTimer?.cancel();
    if (_cs.hasVideo && _cs.status == CallStatus.connected) {
      _autoMinimizeTimer = Timer(const Duration(seconds: 6), () {
        if (mounted && _cs.status == CallStatus.connected && !_isControlsMinimized) {
          setState(() => _isControlsMinimized = true);
        }
      });
    }
  }

  void _toggleControlsMinimized() {
    if (_cs.status != CallStatus.connected) return;
    setState(() => _isControlsMinimized = !_isControlsMinimized);
    if (!_isControlsMinimized) {
      _resetAutoMinimize();
    } else {
      _autoMinimizeTimer?.cancel();
    }
  }

  void _popScreen() {
    if (_isPopped) return;
    _isPopped = true;

    try { const MethodChannel('ru.arturnet.mess/system').invokeMethod('clearOverLockscreen'); } catch (_) {}
    try { const MethodChannel('ru.arturnet.mess/system').invokeMethod('restoreSystemUI'); } catch (_) {}

    SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values).then((_) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    });
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      navigatorKey.currentState?.popUntil((route) => route.settings.name != '/call');
    });
  }

  String _fmtDuration() {
    final m = _durationSecs ~/ 60;
    final s = _durationSecs % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  @override
  void dispose() {
    _cs.removeListener(_onCallStateChanged);
    _durationTimer?.cancel();
    _autoMinimizeTimer?.cancel();
    _pulseCtrl.dispose();

    try { const MethodChannel('ru.arturnet.mess/system').invokeMethod('restoreSystemUI'); } catch (_) {}

    SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values).then((_) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    });
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarIconBrightness: Brightness.light,
      systemNavigationBarContrastEnforced: false,
    ));

    super.dispose();
  }

  // --- ДИЗАЙН И ЦВЕТОВАЯ ПАЛИТРА ---
  static const _bgStart = Color(0xFF0F1418);
  static const _bgEnd = Color(0xFF05070A);
  static const _accent = Color(0xFF22C55E); // Изумрудный
  static const _accentWarm = Color(0xFFE0590F); // Фирменный тёплый оттенок
  static const _red = Color(0xFFEF4444); // Рубиновый красный
  static const _glassBg = Color(0x3D1E293B);
  static const _glassBorder = Color(0x28FFFFFF);
  static const _glassHighlight = Color(0x18FFFFFF);

  @override
  Widget build(BuildContext context) {
    final cs = context.watch<CallService>();
    final peer = cs.target ?? cs.caller ?? '';
    final chat = context.read<ChatService>().chats.firstWhere(
      (c) => c.contact.toLowerCase() == peer.toLowerCase(),
      orElse: () => Chat(contact: peer),
    );

    var name = cs.callerName ?? peer;
    if (chat.displayName.isNotEmpty || chat.nickname.isNotEmpty) name = chat.effectiveName;
    final raw = chat.avatar.isNotEmpty ? '${AppConstants.baseUrl}${chat.avatar}' : '';
    final avatar = raw.contains('/api/avatar') ? '' : raw;

    final live = cs.status == CallStatus.connected;
    final video = cs.hasVideo && cs.isRenderersInitialized && live;
    final remoteVideo = video && !(cs.swapped ? cs.camMuted : cs.remoteCamMuted);
    final answering = cs.isIncoming && cs.status == CallStatus.ringing && !cs.isActionInProgress && !cs.isAcceptPending;

    // Профессиональные телекоммуникационные статусы
    final statusText = switch (cs.status) {
      CallStatus.requesting => cs.isIncoming ? 'Установление соединения…' : 'Инициализация вызова…',
      CallStatus.ringing => cs.isIncoming
          ? (cs.isAcceptPending ? 'Подключение…' : (cs.hasVideo ? 'Входящий видеовызов' : 'Входящий аудиовызов'))
          : 'Ожидание ответа…',
      CallStatus.reconnecting => 'Восстановление соединения…',
      CallStatus.connected => cs.isIceConnected ? _fmtDuration() : 'Синхронизация медиапотока…',
      _ => 'Вызов завершён',
    };

    return PopScope(
      canPop: cs.status == CallStatus.idle || cs.status == CallStatus.missed,
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: OrientationBuilder(
            builder: (context, orientation) {
              final isLandscape = orientation == Orientation.landscape;

              return GestureDetector(
                onTap: _toggleControlsMinimized,
                behavior: HitTestBehavior.translucent,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    // 1. ФОНОВОЕ ДЕКОРАТИВНОЕ СВЕЧЕНИЕ
                    _buildBackgroundAmbient(),

                    // 2. ОСНОВНОЙ ВИДЕОПОТОК (Строго оригинальные пропорции без обрезки)
                    if (remoteVideo)
                      RTCVideoView(
                        cs.swapped ? cs.localRenderer : cs.remoteRenderer,
                        key: ValueKey('bg_${cs.callKey}'),
                        mirror: cs.swapped && cs.face == 'user',
                        objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                      ),

                    if (!remoteVideo)
                      _buildAudioModeCenter(name, avatar, statusText, !live, isLandscape),

                    // 4. ВЕРХНИЙ ХЕДЕР (Ограничен по ширине, чтобы не перехватывать жесты)
                    Positioned(
                      top: 0,
                      left: 0,
                      child: _buildFloatingHeader(cs, remoteVideo ? name : null, statusText),
                    ),

                    // 5. ПАНЕЛЬ КНОПОК (Снизу или справа)
                    if (isLandscape)
                      Align(
                        alignment: Alignment.centerRight,
                        child: _buildLandscapeControls(cs, answering),
                      )
                    else
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: _buildPortraitControls(cs, answering),
                      ),

                    // 6. PiP С КАМЕРОЙ ПОЛЬЗОВАТЕЛЯ (Размещен ПОСЛЕДНИМ для наивысшего приоритета касаний)
                    if (video) _buildAdaptivePip(cs, isLandscape),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  // --- АТМОСФЕРНЫЙ ДЕКОРАТИВНЫЙ ФОН ---
  Widget _buildBackgroundAmbient() {
    return const DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(center: Alignment(0, -0.2), radius: 1.2, colors: [_bgStart, _bgEnd]),
      ),
    );
  }

  Widget _buildFloatingHeader(CallService cs, String? name, String status) {
    final appName = context.findAncestorWidgetOfExactType<MaterialApp>()?.title ?? '';
    final active = cs.status == CallStatus.connected || cs.status == CallStatus.reconnecting;
    final title = active
        ? (cs.hasVideo ? 'Видеозвонок' : 'Аудиозвонок')
        : (cs.isIncoming ? 'Входящий звонок' : 'Исходящий звонок');
    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 230),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title.toUpperCase(), style: const TextStyle(color: _accent, fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 1.8)),
              Text(appName, style: const TextStyle(color: Colors.white54, fontSize: 12)),
              if (name != null) ...[
                const SizedBox(height: 8),
                Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w600)),
                Text(status, style: const TextStyle(color: Colors.white70, fontSize: 13, fontFeatures: [FontFeature.tabularFigures()])),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAudioModeCenter(String name, String avatar, String status, bool pulse, bool isLandscape) {
    final avatarSize = isLandscape ? 104.0 : 132.0;

    return Padding(
      padding: isLandscape ? const EdgeInsets.fromLTRB(16, 64, 112, 12) : const EdgeInsets.fromLTRB(16, 80, 16, 230),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              width: avatarSize * 2,
              height: avatarSize * 2,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  if (pulse) ...[
                    AnimatedBuilder(
                      animation: _pulseCtrl,
                      builder: (_, __) => Container(
                        width: avatarSize * _pulseWave3.value,
                        height: avatarSize * _pulseWave3.value,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: _accentWarm.withValues(alpha: (1.0 - _pulseCtrl.value).clamp(0.0, 0.4)),
                            width: 1.5,
                          ),
                        ),
                      ),
                    ),
                    AnimatedBuilder(
                      animation: _pulseCtrl,
                      builder: (_, __) => Container(
                        width: avatarSize * _pulseWave2.value,
                        height: avatarSize * _pulseWave2.value,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: _accent.withValues(alpha: (1.0 - _pulseCtrl.value).clamp(0.0, 0.5)),
                            width: 2.0,
                          ),
                        ),
                      ),
                    ),
                    AnimatedBuilder(
                      animation: _pulseCtrl,
                      builder: (_, __) => Container(
                        width: avatarSize * _pulseWave1.value,
                        height: avatarSize * _pulseWave1.value,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _accentWarm.withValues(alpha: (0.15 * (1.0 - _pulseCtrl.value))),
                        ),
                      ),
                    ),
                  ],
                  Container(
                    width: avatarSize,
                    height: avatarSize,
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: const LinearGradient(
                        colors: [_glassBorder, _glassHighlight],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.55),
                          blurRadius: 30,
                          spreadRadius: 4,
                          offset: const Offset(0, 10),
                        ),
                      ],
                    ),
                    child: ClipOval(
                      child: avatar.isNotEmpty
                          ? Image.network(
                              avatar,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => _buildInitials(name, avatarSize),
                            )
                          : _buildInitials(name, avatarSize),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 22),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Text(
                name,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: isLandscape ? 22 : 26,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.3,
                  shadows: [
                    Shadow(color: Colors.black.withValues(alpha: 0.6), blurRadius: 16, offset: const Offset(0, 4)),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              status,
              style: TextStyle(
                color: const Color(0xFF94A3B8),
                fontSize: isLandscape ? 13 : 14.5,
                fontWeight: FontWeight.w500,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInitials(String name, double size) {
    return Container(
      color: const Color(0xFF1E293B),
      alignment: Alignment.center,
      child: Text(
        name.isNotEmpty ? name.characters.first.toUpperCase() : '?',
        style: TextStyle(
          color: Colors.white,
          fontSize: size * 0.42,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  // --- PiP: ОРИГИНАЛЬНЫЕ ПРОПОРЦИИ И СВОБОДНЫЙ ВЕРХНИЙ КРАЙ ---
  Widget _buildAdaptivePip(CallService cs, bool isLandscape) {
    final off = cs.swapped ? cs.remoteCamMuted : cs.camMuted;
    final sz = MediaQuery.of(context).size;
    final safeArea = MediaQuery.of(context).padding;
    final pipRenderer = cs.swapped ? cs.remoteRenderer : cs.localRenderer;

    // Считываем оригинальные пропорции видеопотока
    double camRatio = pipRenderer.value.aspectRatio;
    if (camRatio <= 0.1 || camRatio.isNaN || camRatio.isInfinite) {
      camRatio = isLandscape ? (16 / 9) : (9 / 16);
    }

    // Рассчитываем точные размеры окошка под оригинальный аспект
    double pipW;
    double pipH;
    if (camRatio >= 1.0) {
      // Горизонтальный стрим камеры
      pipW = isLandscape ? 136.0 : 124.0;
      pipH = pipW / camRatio;
    } else {
      // Вертикальный стрим камеры
      pipH = isLandscape ? 116.0 : 144.0;
      pipW = pipH * camRatio;
    }

    // Границы перемещения: верхняя граница разблокирована полностью (safeArea.top + 10)
    final minX = safeArea.left + 12.0;
    final maxX = sz.width - safeArea.right - pipW - (isLandscape ? (_isControlsMinimized ? 64.0 : 96.0) : 12.0);
    final minY = safeArea.top + 10.0;
    final maxY = sz.height - safeArea.bottom - pipH - (isLandscape ? 12.0 : (_isControlsMinimized ? 74.0 : 140.0));

    final spanX = (maxX - minX).clamp(0.0, double.infinity);
    final spanY = (maxY - minY).clamp(0.0, double.infinity);

    // При _pipNormX = 1.0 и _pipNormY = 0.0 окно гарантированно в верхнем правом углу
    final actualX = minX + _pipNormX * spanX;
    final actualY = minY + _pipNormY * spanY;

    return Positioned(
      left: actualX,
      top: actualY,
      child: GestureDetector(
        onPanUpdate: (details) {
          setState(() {
            if (spanX > 0) {
              _pipNormX = (_pipNormX + details.delta.dx / spanX).clamp(0.0, 1.0);
            }
            if (spanY > 0) {
              _pipNormY = (_pipNormY + details.delta.dy / spanY).clamp(0.0, 1.0);
            }
          });
        },
        onTap: () {
          HapticFeedback.lightImpact();
          cs.toggleSwap();
        },
        child: Container(
          width: pipW,
          height: pipH,
          decoration: BoxDecoration(
            color: const Color(0xFF0F172A),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Colors.white.withValues(alpha: 0.28), width: 1.5),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.65),
                blurRadius: 22,
                offset: const Offset(0, 8),
              )
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: off
              ? Container(
                  color: const Color(0xFF1E293B),
                  child: const Center(
                    child: Icon(Icons.videocam_off_rounded, color: Color(0xFF94A3B8), size: 28),
                  ),
                )
              : AspectRatio(
                  aspectRatio: camRatio,
                  child: RTCVideoView(
                    pipRenderer,
                    key: ValueKey('pip_${cs.callKey}'),
                    mirror: !cs.swapped && cs.face == 'user',
                    objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                  ),
                ),
        ),
      ),
    );
  }

  // --- ПАНЕЛЬ КНОПОК ДЛЯ ПОРТРЕТНОЙ ОРИЕНТАЦИИ (СНИЗУ) ---
  Widget _buildPortraitControls(CallService cs, bool answering) {
    final h = _large == true ? 1.15 : 1.0;

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!_isControlsMinimized && cs.hasVideo && !cs.screenShare && cs.status == CallStatus.connected)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: _buildQualitySelector(cs),
              ),
            AnimatedCrossFade(
              duration: const Duration(milliseconds: 280),
              crossFadeState: _isControlsMinimized && !answering
                  ? CrossFadeState.showSecond
                  : CrossFadeState.showFirst,
              firstChild: _buildExpandedPortraitDock(cs, answering, h),
              secondChild: _buildMinimizedPortraitDock(cs),
            ),
          ],
        ),
      ),
    );
  }

  // Развернутый док в портрете
  Widget _buildExpandedPortraitDock(CallService cs, bool answering, double h) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(32),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 30, sigmaY: 30),
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 16, vertical: 16 * h),
          decoration: BoxDecoration(
            color: _glassBg,
            borderRadius: BorderRadius.circular(32),
            border: Border.all(color: _glassBorder, width: 1.2),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.45),
                blurRadius: 30,
                offset: const Offset(0, 10),
              ),
            ],
          ),
          child: answering
              ? _buildAnswerDeclineRow(cs, h)
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        _glassCircleButton(
                          icon: cs.micMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                          label: 'Микрофон',
                          isActive: cs.micMuted,
                          activeColor: Colors.white,
                          onTap: () {
                            HapticFeedback.lightImpact();
                            cs.toggleMic();
                          },
                        ),
                        _glassCircleButton(
                          icon: cs.speakerOn ? Icons.volume_up_rounded : Icons.volume_down_rounded,
                          label: 'Динамик',
                          isActive: cs.speakerOn,
                          activeColor: _accent,
                          onTap: () {
                            HapticFeedback.lightImpact();
                            cs.toggleSpeaker();
                          },
                        ),
                        if (cs.hasVideo)
                          _glassCircleButton(
                            icon: cs.camMuted ? Icons.videocam_off_rounded : Icons.videocam_rounded,
                            label: 'Камера',
                            isActive: cs.camMuted,
                            activeColor: Colors.white,
                            onTap: () {
                              HapticFeedback.lightImpact();
                              cs.toggleCam();
                            },
                          ),
                        if (cs.hasVideo)
                          _glassCircleButton(
                            icon: Icons.flip_camera_ios_rounded,
                            label: 'Камера ↺',
                            isActive: false,
                            onTap: () {
                              HapticFeedback.lightImpact();
                              cs.switchCamera();
                            },
                          ),
                      ],
                    ),
                    SizedBox(height: 14 * h),
                    _buildEndCallButton(cs, h),
                  ],
                ),
        ),
      ),
    );
  }

  // Компактный мини-док в портрете
  Widget _buildMinimizedPortraitDock(CallService cs) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(26),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 25, sigmaY: 25),
        child: Container(
          height: 52,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: _glassBg,
            borderRadius: BorderRadius.circular(26),
            border: Border.all(color: _glassBorder, width: 1.2),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.35),
                blurRadius: 20,
                offset: const Offset(0, 6),
              )
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                onTap: _toggleControlsMinimized,
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: const BoxDecoration(
                    color: Color(0x22FFFFFF),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.keyboard_arrow_up_rounded, color: Colors.white, size: 24),
                ),
              ),
              const SizedBox(width: 14),
              _miniActionButton(
                icon: cs.micMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                isActive: cs.micMuted,
                onTap: () {
                  HapticFeedback.lightImpact();
                  cs.toggleMic();
                },
              ),
              const SizedBox(width: 10),
              _miniActionButton(
                icon: cs.speakerOn ? Icons.volume_up_rounded : Icons.volume_down_rounded,
                isActive: cs.speakerOn,
                activeColor: _accent,
                onTap: () {
                  HapticFeedback.lightImpact();
                  cs.toggleSpeaker();
                },
              ),
              const SizedBox(width: 14),
              GestureDetector(
                onTap: () {
                  HapticFeedback.heavyImpact();
                  cs.endCall();
                },
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: const BoxDecoration(
                    color: _red,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.call_end_rounded, color: Colors.white, size: 20),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // --- ПАНЕЛЬ КНОПОК ДЛЯ ЛАНДШАФТНОЙ ОРИЕНТАЦИИ (СБОКУ СПРАВА) ---
  Widget _buildLandscapeControls(CallService cs, bool answering) {
    return SafeArea(
      left: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(0, 12, 16, 12),
        child: FittedBox(fit: BoxFit.scaleDown, child: AnimatedCrossFade(
          duration: const Duration(milliseconds: 280),
          crossFadeState: _isControlsMinimized && !answering
              ? CrossFadeState.showSecond
              : CrossFadeState.showFirst,
          firstChild: _buildExpandedLandscapeDock(cs, answering),
          secondChild: _buildMinimizedLandscapeDock(cs),
        )),
      ),
    );
  }

  Widget _buildExpandedLandscapeDock(CallService cs, bool answering) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(30),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 30, sigmaY: 30),
        child: Container(
          width: 80,
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            color: _glassBg,
            borderRadius: BorderRadius.circular(30),
            border: Border.all(color: _glassBorder, width: 1.2),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.5),
                blurRadius: 30,
                offset: const Offset(0, 8),
              )
            ],
          ),
          child: answering
              ? Column(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    _landscapeActionButton(
                      icon: cs.hasVideo ? Icons.videocam_rounded : Icons.call_rounded,
                      color: _accent,
                      onTap: () {
                        HapticFeedback.mediumImpact();
                        cs.acceptCall(video: cs.hasVideo);
                      },
                    ),
                    _landscapeActionButton(
                      icon: Icons.call_end_rounded,
                      color: _red,
                      onTap: () {
                        HapticFeedback.heavyImpact();
                        cs.rejectCall();
                      },
                    ),
                  ],
                )
              : Column(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    _glassCircleButton(
                      icon: cs.micMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                      label: '',
                      isActive: cs.micMuted,
                      activeColor: Colors.white,
                      onTap: () {
                        HapticFeedback.lightImpact();
                        cs.toggleMic();
                      },
                    ),
                    _glassCircleButton(
                      icon: cs.speakerOn ? Icons.volume_up_rounded : Icons.volume_down_rounded,
                      label: '',
                      isActive: cs.speakerOn,
                      activeColor: _accent,
                      onTap: () {
                        HapticFeedback.lightImpact();
                        cs.toggleSpeaker();
                      },
                    ),
                    if (cs.hasVideo)
                      _glassCircleButton(
                        icon: cs.camMuted ? Icons.videocam_off_rounded : Icons.videocam_rounded,
                        label: '',
                        isActive: cs.camMuted,
                        activeColor: Colors.white,
                        onTap: () {
                          HapticFeedback.lightImpact();
                          cs.toggleCam();
                        },
                      ),
                    if (cs.hasVideo)
                      _glassCircleButton(
                        icon: Icons.flip_camera_ios_rounded,
                        label: '',
                        isActive: false,
                        onTap: () {
                          HapticFeedback.lightImpact();
                          cs.switchCamera();
                        },
                      ),
                    _landscapeActionButton(
                      icon: Icons.call_end_rounded,
                      color: _red,
                      onTap: () {
                        HapticFeedback.heavyImpact();
                        cs.endCall();
                      },
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _buildMinimizedLandscapeDock(CallService cs) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(24),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 25, sigmaY: 25),
        child: Container(
          width: 50,
          padding: const EdgeInsets.symmetric(vertical: 14),
          decoration: BoxDecoration(
            color: _glassBg,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: _glassBorder, width: 1.2),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.35),
                blurRadius: 20,
                offset: const Offset(0, 6),
              )
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                onTap: _toggleControlsMinimized,
                child: Container(
                  width: 36,
                  height: 36,
                  decoration: const BoxDecoration(
                    color: Color(0x22FFFFFF),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.chevron_left_rounded, color: Colors.white, size: 24),
                ),
              ),
              const SizedBox(height: 12),
              _miniActionButton(
                icon: cs.micMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                isActive: cs.micMuted,
                onTap: () {
                  HapticFeedback.lightImpact();
                  cs.toggleMic();
                },
              ),
              const SizedBox(height: 10),
              _miniActionButton(
                icon: cs.speakerOn ? Icons.volume_up_rounded : Icons.volume_down_rounded,
                isActive: cs.speakerOn,
                activeColor: _accent,
                onTap: () {
                  HapticFeedback.lightImpact();
                  cs.toggleSpeaker();
                },
              ),
              const SizedBox(height: 12),
              GestureDetector(
                onTap: () {
                  HapticFeedback.heavyImpact();
                  cs.endCall();
                },
                child: Container(
                  width: 36,
                  height: 36,
                  decoration: const BoxDecoration(
                    color: _red,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.call_end_rounded, color: Colors.white, size: 18),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _miniActionButton({
    required IconData icon,
    required bool isActive,
    Color activeColor = Colors.white,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: isActive ? activeColor : const Color(0x22FFFFFF),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, color: isActive ? Colors.black : Colors.white, size: 18),
      ),
    );
  }

  Widget _landscapeActionButton({required IconData icon, required Color color, required VoidCallback onTap}) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 50,
        height: 50,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: color.withValues(alpha: 0.45),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Icon(icon, color: Colors.white, size: 24),
      ),
    );
  }

  // --- КНОПКИ ПРИНЯТИЯ И ОТКЛОНЕНИЯ ---
  Widget _buildAnswerDeclineRow(CallService cs, double h) {
    return Row(
      children: [
        Expanded(
          child: _actionButton(
            icon: Icons.call_end_rounded,
            label: 'Отклонить',
            color: _red,
            height: 54 * h,
            onTap: () {
              HapticFeedback.heavyImpact();
              cs.rejectCall();
            },
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: _actionButton(
            icon: cs.hasVideo ? Icons.videocam_rounded : Icons.call_rounded,
            label: 'Ответить',
            color: _accent,
            height: 54 * h,
            onTap: () {
              HapticFeedback.mediumImpact();
              cs.acceptCall(video: cs.hasVideo);
            },
          ),
        ),
      ],
    );
  }

  // --- КНОПКА ЗАВЕРШИТЬ ВЫЗОВ ---
  Widget _buildEndCallButton(CallService cs, double h) {
    return _actionButton(
      icon: Icons.call_end_rounded,
      label: 'Завершить вызов',
      color: _red,
      height: 52 * h,
      onTap: () {
        HapticFeedback.heavyImpact();
        cs.endCall();
      },
    );
  }

  Widget _actionButton({
    required IconData icon,
    required String label,
    required Color color,
    required double height,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Ink(
          height: height,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(
                color: color.withValues(alpha: 0.4),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: Colors.white, size: 24),
              const SizedBox(width: 10),
              Text(
                label,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.3,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // --- КРУГЛАЯ КНОПКА С СОСТОЯНИЕМ ---
  Widget _glassCircleButton({
    required IconData icon,
    required String label,
    required bool isActive,
    Color activeColor = _accent,
    required VoidCallback onTap,
  }) {
    final bgColor = isActive ? activeColor : const Color(0x24FFFFFF);
    final iconColor = isActive ? Colors.black : Colors.white;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(26),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: bgColor,
                shape: BoxShape.circle,
                border: Border.all(
                  color: isActive ? Colors.transparent : Colors.white.withValues(alpha: 0.15),
                  width: 1.2,
                ),
                boxShadow: isActive
                    ? [
                        BoxShadow(
                          color: activeColor.withValues(alpha: 0.4),
                          blurRadius: 16,
                          spreadRadius: 1,
                        )
                      ]
                    : [],
              ),
              child: Icon(icon, color: iconColor, size: 24),
            ),
          ),
        ),
        if (label.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            label,
            style: const TextStyle(
              color: Color(0xFF94A3B8),
              fontSize: 11,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ],
    );
  }

  // --- СЕЛЕКТОР КАЧЕСТВА ---
  Widget _buildQualitySelector(CallService cs) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: _glassBg,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: _glassBorder),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: ['MAX', 'HD', 'SD', 'LD'].map((q) {
              final isSel = cs.quality == q;
              return GestureDetector(
                onTap: () {
                  HapticFeedback.selectionClick();
                  cs.changeQuality(q);
                },
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  decoration: BoxDecoration(
                    color: isSel ? _accent.withValues(alpha: 0.25) : Colors.transparent,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: isSel ? _accent : Colors.transparent),
                  ),
                  child: Text(
                    q,
                    style: TextStyle(
                      color: isSel ? Colors.white : const Color(0xFF94A3B8),
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.5,
                    ),
                  ),
                ),
              );
            }).toList(),
          ),
        ),
      ),
    );
  }
}