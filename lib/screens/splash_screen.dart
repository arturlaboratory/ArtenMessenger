import '../utils/push_health.dart';
import '../utils/net_config.dart';
// --- START OF FILE lib/screens/splash_screen.dart ---
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import '../services/auth_service.dart';
import '../services/ws_service.dart';
import '../services/notification_service.dart';
import '../services/call_service.dart';
import '../services/chat_service.dart'; 
import '../utils/theme.dart';
import 'login_screen.dart';
import 'home_screen.dart';
import 'call_screen.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _animCtrl;
  late Animation<double> _fadeAnim;

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1000),
    );
    _fadeAnim = CurvedAnimation(parent: _animCtrl, curve: Curves.easeOut);
    _animCtrl.forward();
    _init();
  }
  
  Future<void> _warmUpProfileAndFcm(
    AuthService auth,
    NotificationService notifService,
  ) async {
    // Подписку на FCM делаем ДО сетевого fetchMe(): при плохой связи он может
    // висеть десятки секунд, и всё это время push call_end терялся бы.
    unawaited(notifService.init(auth.token ?? ''));

    await auth.fetchMe();
    if (!mounted) return;

    // ВЫЗОВ: Обновление версии клиента на сервере при каждом открытии
    unawaited(auth.updateSessionVersion());

    try {
      final fcmToken = await FirebaseMessaging.instance.getToken();
      if (fcmToken != null && fcmToken.isNotEmpty && auth.token != null) {
        await auth.registerFcmToken(fcmToken);
      }
      FirebaseMessaging.instance.onTokenRefresh.listen((token) {
        auth.registerFcmToken(token); // ИСПРАВЛЕНИЕ: Убрали if (mounted)
      });
    } catch (e) {
      debugPrint('[Splash] FCM token error: $e');
    }
  }

  Future<void> _init() async {
    await Future.delayed(const Duration(milliseconds: 800));
    if (!mounted) return;

    final auth = context.read<AuthService>();
    final callService = context.read<CallService>();
    final notifService = context.read<NotificationService>();

    // проверяем адрес сервера: если основной домен сменился, берём новый
    await NetConfig.pick().timeout(const Duration(seconds: 4), onTimeout: () {});
    await callService.init();

    if (auth.isLoggedIn) {
      PushHealth.start(auth);
      // ИСПРАВЛЕНИЕ: Мгновенно загружаем кэш чатов ДО отрисовки HomeScreen
      await context.read<ChatService>().loadCachedChats();

      context.read<WsService>().connect(auth.token!);
      if (!mounted) return;

      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const HomeScreen(), settings: const RouteSettings(name: '/home')),
        (route) => false,
      );

      if (callService.status != CallStatus.idle) {
        // Мгновенный переход без анимации выезжания
        Navigator.of(context).push(PageRouteBuilder(
          pageBuilder: (context, animation, secondaryAnimation) => const CallScreen(),
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          settings: const RouteSettings(name: '/call'),
        ));
      }

      unawaited(_warmUpProfileAndFcm(auth, notifService));

    } else {
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const LoginScreen()),
        (route) => false,
      );
    }
  }

  @override
  void dispose() {
    _animCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: Container(
        decoration: const BoxDecoration(gradient: AppColors.bgGradient),
        child: Stack(
          fit: StackFit.expand,
          children: [
            Positioned(
              top: -140, right: -120,
              child: Container(
                width: 380, height: 380,
                decoration: BoxDecoration(shape: BoxShape.circle, gradient: RadialGradient(colors: [const Color(0xFFFF7A1A).withValues(alpha: 0.35), Colors.transparent])),
              ),
            ),
            Positioned(
              bottom: -160, left: -120,
              child: Container(
                width: 400, height: 400,
                decoration: BoxDecoration(shape: BoxShape.circle, gradient: RadialGradient(colors: [const Color(0xFFC2410C).withValues(alpha: 0.3), Colors.transparent])),
              ),
            ),
            Center(
              child: FadeTransition(
                opacity: _fadeAnim,
                child: ScaleTransition(
                  scale: Tween<double>(begin: 0.92, end: 1).animate(_fadeAnim),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 104, height: 104,
                        decoration: BoxDecoration(
                          gradient: AppColors.bubbleGradient,
                          borderRadius: BorderRadius.circular(34),
                          boxShadow: [BoxShadow(color: AppColors.green4.withValues(alpha: 0.55), blurRadius: 50, offset: const Offset(0, 16))],
                        ),
                        child: const Icon(Icons.bolt_rounded, color: Colors.white, size: 58),
                      ),
                      const SizedBox(height: 30),
                      RichText(
                        text: const TextSpan(
                          style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800, color: AppColors.white, letterSpacing: 0.3),
                          children: [
                            TextSpan(text: 'm.'),
                            TextSpan(text: 'arturlab', style: TextStyle(color: AppColors.green5)),
                            TextSpan(text: '.com'),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      const Text('МЕССЕНДЖЕР', style: TextStyle(color: AppColors.txt3, fontSize: 11, fontWeight: FontWeight.w600, letterSpacing: 6)),
            ValueListenableBuilder<String>(
              valueListenable: NetConfig.notice,
              builder: (_, v, __) => v.isEmpty ? const SizedBox.shrink() : Padding(padding: const EdgeInsets.only(top: 12), child: Text(v, style: const TextStyle(color: AppColors.txt3, fontSize: 11))),
            ),
                      const SizedBox(height: 56),
                      const SizedBox(width: 120, child: ClipRRect(borderRadius: BorderRadius.all(Radius.circular(4)), child: LinearProgressIndicator(minHeight: 4, color: AppColors.green4, backgroundColor: AppColors.surface2))),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
// --- END OF FILE lib/screens/splash_screen.dart ---
