class AuthSession {
  final String token;
  final String device;
  final String browser;
  final String? appVersion;
  final String? otaPatch;
  final String ip;
  final String createdAt;
  final String lastActive;
  final bool pushEnabled;
  final bool isCurrent;
  final bool isApiToken;

  AuthSession({
    required this.token,
    this.device = '',
    this.browser = '',
    this.appVersion,
    this.otaPatch,
    this.ip = '',
    this.createdAt = '',
    this.lastActive = '',
    this.pushEnabled = true,
    this.isCurrent = false,
    this.isApiToken = false,
  });

  factory AuthSession.fromJson(Map<String, dynamic> j) {
    return AuthSession(
      token: j['token'] ?? '',
      device: j['device'] ?? '',
      browser: j['browser'] ?? '',
      appVersion: j['app_version'],
      otaPatch: j['ota_patch'],
      ip: j['ip'] ?? '',
      createdAt: j['created_at'] ?? '',
      lastActive: j['last_active'] ?? '',
      pushEnabled: j['push_enabled'] != false,
      isCurrent: j['is_current'] == true,
      isApiToken: j['is_api_token'] == true,
    );
  }
}