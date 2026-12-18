import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:http/http.dart' as http;

import '../services/auth_service.dart';
import '../services/ws_service.dart';
import '../services/notification_service.dart';
import '../utils/theme.dart';
import '../utils/net_config.dart';
import '../utils/helpers.dart';
import 'home_screen.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen>
    with SingleTickerProviderStateMixin {
  final _loginCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final _inviteCtrl = TextEditingController();
  final _loginFocus = FocusNode();
  final _passFocus = FocusNode();
  final _inviteFocus = FocusNode();

  bool _obscure = true;
  bool _showInvite = false;
  Map<String, dynamic>? _inviteInfo;
  bool _inviteLoading = false;
  String? _inviteError;

  late AnimationController _fadeCtrl;
  late Animation<double> _fadeAnim;

  @override
  void initState() {
    super.initState();
    _fadeCtrl = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 600));
    _fadeAnim = CurvedAnimation(parent: _fadeCtrl, curve: Curves.easeOut);
    _fadeCtrl.forward();
  }

  @override
  void dispose() {
    _loginCtrl.dispose();
    _passCtrl.dispose();
    _inviteCtrl.dispose();
    _loginFocus.dispose();
    _passFocus.dispose();
    _inviteFocus.dispose();
    _fadeCtrl.dispose();
    super.dispose();
  }

  Future<void> _proceed() async {
    if (!mounted) return;
    final auth = context.read<AuthService>();
    final notif = context.read<NotificationService>();
    final ws = context.read<WsService>();

    await notif.init(auth.token ?? '');
    if (!mounted) return;

    try {
      final fcmToken = await FirebaseMessaging.instance.getToken();
      if (fcmToken != null && fcmToken.isNotEmpty) {
        await auth.registerFcmToken(fcmToken);
      }
      FirebaseMessaging.instance.onTokenRefresh.listen((token) {
        auth.registerFcmToken(token);
      });
    } catch (_) {}

    if (!mounted) return;

    ws.connect(auth.token!);

    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const HomeScreen()),
      (route) => false,
    );
  }

  Future<void> _login() async {
    FocusScope.of(context).unfocus();
    final auth = context.read<AuthService>();
    final ok = await auth.login(_loginCtrl.text.trim(), _passCtrl.text);
    if (ok && mounted) await _proceed();
  }

  Future<void> _checkInvite() async {
    String code = _inviteCtrl.text.trim();
    if (code.isEmpty) {
      setState(() => _inviteError = 'Введите код или ссылку инвайта');
      return;
    }

    if (code.contains('?invite=')) {
      final uri = Uri.tryParse(code);
      if (uri != null) {
        final param = uri.queryParameters['invite'];
        if (param != null && param.isNotEmpty) {
          code = param;
          _inviteCtrl.text = code;
        }
      }
    }

    FocusScope.of(context).unfocus();
    final auth = context.read<AuthService>();

    setState(() {
      _inviteLoading = true;
      _inviteError = null;
      _inviteInfo = null;
    });

    final info = await auth.getInviteInfo(code);

    if (!mounted) return;
    setState(() {
      _inviteLoading = false;
      if (info != null) {
        _inviteInfo = info;
      } else {
        _inviteError = 'Инвайт-код не найден или истёк';
      }
    });
  }

  Future<void> _useInvite() async {
    final auth = context.read<AuthService>();
    final ok = await auth.loginWithInvite(_inviteCtrl.text.trim());
    if (ok && mounted) {
      await _proceed();
    } else if (mounted) {
      setState(() => _inviteError = auth.error ?? 'Ошибка входа по инвайту');
    }
  }

  String _currentHostDisplay() {
    try {
      final uri = Uri.parse(NetConfig.base);
      final host = uri.host.isNotEmpty ? uri.host : NetConfig.base;
      if (uri.hasPort && uri.port != 80 && uri.port != 443) {
        return '$host:${uri.port}';
      }
      return host;
    } catch (_) {
      return NetConfig.base.replaceAll('https://', '').replaceAll('http://', '');
    }
  }

  List<TextSpan> _buildHostSpans() {
    final host = _currentHostDisplay();
    final parts = host.split('.');
    if (parts.length >= 2) {
      final tld = parts.removeLast();
      final domain = parts.removeLast();
      final sub = parts.join('.');
      return [
        if (sub.isNotEmpty) TextSpan(text: '$sub.'),
        TextSpan(text: domain, style: const TextStyle(color: AppColors.green4)),
        TextSpan(text: '.$tld'),
      ];
    }
    return [
      TextSpan(text: host, style: const TextStyle(color: AppColors.green4)),
    ];
  }

  void _openServerConfigSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _ServerConfigSheet(
        onServerChanged: () {
          context.read<AuthService>().clearError();
          setState(() {});
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthService>();

    return Scaffold(
      backgroundColor: AppColors.bg,
      body: Container(
        decoration: const BoxDecoration(gradient: AppColors.bgGradient),
        child: Stack(
          fit: StackFit.expand,
          children: [
            Positioned(
              top: -100,
              left: -50,
              child: Container(
                width: 300,
                height: 300,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: AppColors.green4.withValues(alpha: 0.1),
                  boxShadow: [
                    BoxShadow(
                      blurRadius: 120,
                      color: AppColors.green4.withValues(alpha: 0.1),
                    )
                  ],
                ),
              ),
            ),
            Positioned(
              bottom: -150,
              right: -50,
              child: Container(
                width: 350,
                height: 350,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color(0xFFFF6A00).withValues(alpha: 0.1),
                  boxShadow: [
                    BoxShadow(
                      blurRadius: 120,
                      color: const Color(0xFFFF6A00).withValues(alpha: 0.1),
                    )
                  ],
                ),
              ),
            ),
            BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 40, sigmaY: 40),
              child: Container(color: Colors.transparent),
            ),

            // Верхняя кнопка выбора сервера
            SafeArea(
              child: Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: const EdgeInsets.only(top: 8, right: 16),
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(22),
                      onTap: _openServerConfigSheet,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                        decoration: BoxDecoration(
                          color: AppColors.surface2.withValues(alpha: 0.8),
                          borderRadius: BorderRadius.circular(22),
                          border: Border.all(
                            color: NetConfig.isCustom
                                ? AppColors.yellow.withValues(alpha: 0.6)
                                : Colors.white.withValues(alpha: 0.1),
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.35),
                              blurRadius: 12,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              NetConfig.isCustom ? Icons.alt_route_rounded : Icons.dns_rounded,
                              size: 16,
                              color: NetConfig.isCustom ? AppColors.yellow : AppColors.green4,
                            ),
                            const SizedBox(width: 8),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 160),
                              child: Text(
                                _currentHostDisplay(),
                                style: TextStyle(
                                  color: NetConfig.isCustom ? AppColors.yellow : AppColors.txt,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 4),
                            const Icon(Icons.arrow_drop_down_rounded, size: 20, color: AppColors.txt3),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),

            FadeTransition(
              opacity: _fadeAnim,
              child: SafeArea(
                child: Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          width: 80,
                          height: 80,
                          decoration: BoxDecoration(
                            gradient: AppColors.bubbleGradient,
                            borderRadius: BorderRadius.circular(30),
                            boxShadow: [
                              BoxShadow(
                                color: AppColors.green4.withValues(alpha: 0.25),
                                blurRadius: 24,
                                offset: const Offset(0, 8),
                              ),
                            ],
                          ),
                          child: const Icon(Icons.bolt_rounded,
                              color: Colors.white, size: 46),
                        ),
                        const SizedBox(height: 24),
                        RichText(
                          textAlign: TextAlign.center,
                          text: TextSpan(
                            style: const TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.bold,
                              color: AppColors.white,
                              letterSpacing: 0.5,
                            ),
                            children: _buildHostSpans(),
                          ),
                        ),
                        const SizedBox(height: 40),

                        ClipRRect(
                          borderRadius: BorderRadius.circular(24),
                          child: BackdropFilter(
                            filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                            child: Container(
                              padding: const EdgeInsets.all(24),
                              decoration: BoxDecoration(
                                color: AppColors.surface.withValues(alpha: 0.6),
                                borderRadius: BorderRadius.circular(24),
                                border: Border.all(
                                    color: Colors.white.withValues(alpha: 0.05)),
                              ),
                              child: Column(
                                children: [
                                  Container(
                                    decoration: BoxDecoration(
                                      color: AppColors.bg.withValues(alpha: 0.5),
                                      borderRadius: BorderRadius.circular(16),
                                    ),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: _TabBtn(
                                            label: 'Войти',
                                            active: !_showInvite,
                                            onTap: () => setState(() => _showInvite = false),
                                          ),
                                        ),
                                        Expanded(
                                          child: _TabBtn(
                                            label: 'Инвайт',
                                            active: _showInvite,
                                            onTap: () => setState(() => _showInvite = true),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(height: 24),

                                  if (!_showInvite) ...[
                                    _buildTextField(
                                      controller: _loginCtrl,
                                      focusNode: _loginFocus,
                                      hint: 'Логин',
                                      icon: Icons.person_rounded,
                                      nextFocus: _passFocus,
                                    ),
                                    const SizedBox(height: 16),
                                    _buildTextField(
                                      controller: _passCtrl,
                                      focusNode: _passFocus,
                                      hint: 'Пароль',
                                      icon: Icons.lock_rounded,
                                      obscure: _obscure,
                                      onToggleObscure: () =>
                                          setState(() => _obscure = !_obscure),
                                      onSubmit: _login,
                                    ),
                                    if (auth.error != null) ...[
                                      const SizedBox(height: 16),
                                      _ErrorBanner(text: auth.error!),
                                    ],
                                    const SizedBox(height: 24),
                                    _buildPrimaryButton(
                                      label: 'Войти в аккаунт',
                                      loading: auth.loading,
                                      onTap: _login,
                                    ),
                                  ] else ...[
                                    _buildTextField(
                                      controller: _inviteCtrl,
                                      focusNode: _inviteFocus,
                                      hint: 'Код или ссылка',
                                      icon: Icons.vpn_key_rounded,
                                      onSubmit: _inviteInfo == null
                                          ? _checkInvite
                                          : _useInvite,
                                    ),
                                    if (_inviteError != null) ...[
                                      const SizedBox(height: 16),
                                      _ErrorBanner(text: _inviteError!),
                                    ],
                                    if (_inviteInfo != null) ...[
                                      const SizedBox(height: 16),
                                      _InviteInfoCard(info: _inviteInfo!),
                                    ],
                                    const SizedBox(height: 24),
                                    if (_inviteInfo == null)
                                      _buildPrimaryButton(
                                        label: 'Проверить код',
                                        loading: _inviteLoading,
                                        onTap: _checkInvite,
                                      )
                                    else
                                      _buildPrimaryButton(
                                        label: 'Присоединиться',
                                        loading: auth.loading,
                                        onTap: _useInvite,
                                        icon: Icons.login_rounded,
                                      ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTextField({
    required TextEditingController controller,
    required FocusNode focusNode,
    required String hint,
    required IconData icon,
    bool obscure = false,
    VoidCallback? onToggleObscure,
    FocusNode? nextFocus,
    VoidCallback? onSubmit,
  }) {
    return TextField(
      controller: controller,
      focusNode: focusNode,
      obscureText: obscure,
      style: const TextStyle(color: AppColors.txt, fontSize: 16),
      textInputAction:
          nextFocus != null ? TextInputAction.next : TextInputAction.done,
      onSubmitted: (_) {
        if (nextFocus != null) {
          FocusScope.of(context).requestFocus(nextFocus);
        } else {
          onSubmit?.call();
        }
      },
      decoration: InputDecoration(
        hintText: hint,
        prefixIcon: Icon(icon, color: AppColors.txt3, size: 22),
        suffixIcon: onToggleObscure != null
            ? IconButton(
                icon: Icon(
                  obscure ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                  color: AppColors.txt3,
                  size: 22,
                ),
                onPressed: onToggleObscure,
              )
            : null,
      ),
    );
  }

  Widget _buildPrimaryButton({
    required String label,
    required bool loading,
    required VoidCallback onTap,
    IconData? icon,
  }) {
    return Container(
      width: double.infinity,
      height: 54,
      decoration: BoxDecoration(
        gradient: loading ? null : AppColors.bubbleGradient,
        color: loading ? AppColors.surface2 : null,
        borderRadius: BorderRadius.circular(18),
        boxShadow: loading
            ? null
            : [
                BoxShadow(
                  color: AppColors.green4.withValues(alpha: 0.45),
                  blurRadius: 20,
                  offset: const Offset(0, 8),
                )
              ],
      ),
      child: ElevatedButton(
        onPressed: loading ? null : onTap,
        style: ElevatedButton.styleFrom(
          backgroundColor: Colors.transparent,
          shadowColor: Colors.transparent,
          foregroundColor: Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        ),
        child: loading
            ? const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
              )
            : Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (icon != null) ...[Icon(icon, size: 20), const SizedBox(width: 8)],
                  Text(
                    label,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.4,
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _TabBtn extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _TabBtn({
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        margin: const EdgeInsets.all(4),
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          color: active ? AppColors.green4.withValues(alpha: 0.9) : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
          boxShadow: active
              ? [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.2),
                    blurRadius: 4,
                    offset: const Offset(0, 2),
                  )
                ]
              : null,
        ),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: active ? Colors.white : AppColors.txt2,
            fontSize: 14,
            fontWeight: active ? FontWeight.bold : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  final String text;
  const _ErrorBanner({required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.red.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.red.withValues(alpha: 0.3)),
      ),
      child: Row(
        children: [
          const Icon(Icons.error_outline_rounded, color: AppColors.red, size: 20),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(color: AppColors.red, fontSize: 14),
            ),
          ),
        ],
      ),
    );
  }
}

class _InviteInfoCard extends StatelessWidget {
  final Map<String, dynamic> info;
  const _InviteInfoCard({required this.info});

  @override
  Widget build(BuildContext context) {
    final username = info['username']?.toString() ?? '';
    final displayName = info['display_name']?.toString() ?? username;
    final used = info['used_count']?.toString() ?? '0';
    final maxUses = info['max_uses']?.toString() ?? '∞';
    final remaining = info['remaining']?.toString() ?? '0';

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.green4.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.green4.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.check_circle_rounded, color: AppColors.green4, size: 20),
              const SizedBox(width: 8),
              const Text('Инвайт активен',
                  style: TextStyle(
                      color: AppColors.green4,
                      fontSize: 15,
                      fontWeight: FontWeight.bold)),
            ],
          ),
          const SizedBox(height: 12),
          RichText(
            text: TextSpan(
              style: const TextStyle(color: AppColors.txt, fontSize: 14, height: 1.4),
              children: [
                const TextSpan(text: 'Вход как: '),
                TextSpan(
                  text: displayName,
                  style: const TextStyle(color: AppColors.white, fontWeight: FontWeight.bold),
                ),
                TextSpan(text: ' (@$username)', style: const TextStyle(color: AppColors.txt2)),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Text('Доступно входов: $remaining из $maxUses (использовано: $used)',
              style: const TextStyle(color: AppColors.txt2, fontSize: 13)),
        ],
      ),
    );
  }
}

/// Красивое модальное окно выбора и тестирования сервера
class _ServerConfigSheet extends StatefulWidget {
  final VoidCallback onServerChanged;

  const _ServerConfigSheet({required this.onServerChanged});

  @override
  State<_ServerConfigSheet> createState() => _ServerConfigSheetState();
}

class _ServerConfigSheetState extends State<_ServerConfigSheet> {
  late final TextEditingController _urlCtrl;
  bool _testing = false;
  String? _testResult;
  bool _testSuccess = false;

  final List<({String title, String url, String subtitle})> _presets = const [
    (
      title: 'm.arturlab.com',
      url: 'https://m.arturlab.com',
      subtitle: 'Основной сервер',
    ),
    (
      title: 'mess.arturnet.ru',
      url: 'https://mess.arturnet.ru',
      subtitle: 'Зеркало',
    ),
  ];

  @override
  void initState() {
    super.initState();
    _urlCtrl = TextEditingController(text: NetConfig.base);
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  Future<void> _testConnection() async {
    final raw = _urlCtrl.text.trim();
    if (raw.isEmpty) return;

    final targetUrl = NetConfig.normalizeUrl(raw);
    setState(() {
      _testing = true;
      _testResult = null;
    });

    final stopwatch = Stopwatch()..start();
    bool ok = false;
    String statusNote = '';

    try {
      final res = await http.get(Uri.parse('$targetUrl/api/server_settings')).timeout(const Duration(seconds: 4));
      stopwatch.stop();
      if (res.statusCode >= 200 && res.statusCode < 500) {
        ok = true;
        statusNote = 'Доступен (${stopwatch.elapsedMilliseconds} мс)';
      } else {
        statusNote = 'HTTP ${res.statusCode} (${stopwatch.elapsedMilliseconds} мс)';
      }
    } catch (_) {
      try {
        final res2 = await http.get(Uri.parse('$targetUrl/api/netconfig')).timeout(const Duration(seconds: 4));
        stopwatch.stop();
        if (res2.statusCode == 200) {
          ok = true;
          statusNote = 'Доступен (${stopwatch.elapsedMilliseconds} мс)';
        } else {
          statusNote = 'Не удалось подключиться к серверу';
        }
      } catch (e) {
        stopwatch.stop();
        statusNote = 'Сервер недоступен или не отвечает';
      }
    }

    if (!mounted) return;
    setState(() {
      _testing = false;
      _testSuccess = ok;
      _testResult = statusNote;
    });
  }

  Future<void> _applyCustom() async {
    final raw = _urlCtrl.text.trim();
    if (raw.isEmpty) return;

    HapticFeedback.lightImpact();
    await NetConfig.setCustomServer(raw);
    widget.onServerChanged();
    if (mounted) Navigator.pop(context);
  }

  Future<void> _applyPreset(String url) async {
    HapticFeedback.lightImpact();
    _urlCtrl.text = url;
    if (url == NetConfig.defaultMain) {
      await NetConfig.resetToDefault();
    } else {
      await NetConfig.setCustomServer(url);
    }
    widget.onServerChanged();
    if (mounted) Navigator.pop(context);
  }

  Future<void> _resetDefault() async {
    HapticFeedback.mediumImpact();
    await NetConfig.resetToDefault();
    _urlCtrl.text = NetConfig.base;
    widget.onServerChanged();
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return BackdropFilter(
      filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
      child: Container(
        padding: EdgeInsets.only(bottom: bottomInset),
        decoration: BoxDecoration(
          color: AppColors.surface.withValues(alpha: 0.94),
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.6),
              blurRadius: 32,
              offset: const Offset(0, -8),
            )
          ],
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 44,
                    height: 5,
                    decoration: BoxDecoration(
                      color: AppColors.border2,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
                const SizedBox(height: 18),

                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: AppColors.green4.withValues(alpha: 0.15),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.dns_rounded, color: AppColors.green4, size: 24),
                    ),
                    const SizedBox(width: 14),
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Сервер подключения',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          SizedBox(height: 2),
                          Text(
                            'Выберите готовый или введите собственный хост',
                            style: TextStyle(color: AppColors.txt3, fontSize: 12.5),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                const Text(
                  'БЫСТРЫЙ ВЫБОР',
                  style: TextStyle(
                    color: AppColors.txt3,
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 1.2,
                  ),
                ),
                const SizedBox(height: 8),

                Row(
                  children: _presets.map((preset) {
                    final isCurrent = NetConfig.base == preset.url;
                    return Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(16),
                            onTap: () => _applyPreset(preset.url),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 200),
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                              decoration: BoxDecoration(
                                color: isCurrent
                                    ? AppColors.green4.withValues(alpha: 0.18)
                                    : AppColors.surface2,
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: isCurrent
                                      ? AppColors.green4
                                      : Colors.white.withValues(alpha: 0.06),
                                  width: isCurrent ? 1.4 : 1.0,
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          preset.title,
                                          style: TextStyle(
                                            color: isCurrent ? Colors.white : AppColors.txt2,
                                            fontWeight: FontWeight.bold,
                                            fontSize: 13,
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      if (isCurrent)
                                        const Icon(Icons.check_circle_rounded,
                                            color: AppColors.green4, size: 16),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    preset.subtitle,
                                    style: TextStyle(
                                      color: isCurrent ? AppColors.green4 : AppColors.txt3,
                                      fontSize: 11,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),

                const SizedBox(height: 20),
                const Text(
                  'АДРЕС СЕРВЕРА',
                  style: TextStyle(
                    color: AppColors.txt3,
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 1.2,
                  ),
                ),
                const SizedBox(height: 8),

                TextField(
                  controller: _urlCtrl,
                  style: const TextStyle(color: Colors.white, fontSize: 15),
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.done,
                  decoration: InputDecoration(
                    hintText: 'https://your-server.com',
                    prefixIcon: const Icon(Icons.link_rounded, color: AppColors.txt3, size: 22),
                    suffixIcon: _urlCtrl.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear_rounded, color: AppColors.txt3, size: 20),
                            onPressed: () {
                              _urlCtrl.clear();
                              setState(() {
                                _testResult = null;
                              });
                            },
                          )
                        : null,
                  ),
                  onChanged: (_) {
                    if (_testResult != null) {
                      setState(() {
                        _testResult = null;
                      });
                    }
                  },
                ),

                if (_testResult != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: (_testSuccess ? AppColors.green4 : AppColors.red).withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: (_testSuccess ? AppColors.green4 : AppColors.red).withValues(alpha: 0.3),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          _testSuccess ? Icons.check_circle_outline_rounded : Icons.error_outline_rounded,
                          size: 18,
                          color: _testSuccess ? AppColors.green4 : AppColors.red,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _testResult!,
                            style: TextStyle(
                              color: _testSuccess ? AppColors.green4 : AppColors.red,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],

                const SizedBox(height: 18),

                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 48,
                        child: OutlinedButton.icon(
                          onPressed: _testing ? null : _testConnection,
                          icon: _testing
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.txt),
                                )
                              : const Icon(Icons.speed_rounded, size: 20),
                          label: Text(_testing ? 'Проверка...' : 'Проверить'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppColors.txt,
                            side: const BorderSide(color: AppColors.border2),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: SizedBox(
                        height: 48,
                        child: ElevatedButton(
                          onPressed: _applyCustom,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppColors.green4,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                          ),
                          child: const Text('Применить', style: TextStyle(fontWeight: FontWeight.bold)),
                        ),
                      ),
                    ),
                  ],
                ),

                if (NetConfig.isCustom) ...[
                  const SizedBox(height: 10),
                  Center(
                    child: TextButton.icon(
                      onPressed: _resetDefault,
                      icon: const Icon(Icons.restore_rounded, size: 18, color: AppColors.txt3),
                      label: const Text(
                        'Сбросить на сервер по умолчанию',
                        style: TextStyle(color: AppColors.txt3, fontSize: 13),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}