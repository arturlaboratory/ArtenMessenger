import 'dart:io';
import 'net_config.dart';

class AppConstants {
  // Change this to your server URL
  static String get baseUrl => NetConfig.base;
  static String get wsUrl => '${NetConfig.base.replaceFirst('http', 'ws')}/ws';

  // For HTTP (non-TLS) server, use:
  // static const String baseUrl = 'http://YOUR_IP:8000';
  // static const String wsUrl = 'ws://YOUR_IP:8000/ws';

  static const int wsReconnectDelay = 2000; // ms
  static const int wsPingInterval = 15000; // ms
  static const int wsPongTimeout = 35000; // ms
  static const int typingTimeout = 3000; // ms
  static const int maxUploadMbDefault = 100;
  static const int maxMessageLength = 16000;

  static String get userAgent {
    if (Platform.isAndroid) return 'ArturMessenger Android';
    if (Platform.isIOS) return 'ArturMessenger iPhone';
    return 'ArturMessenger Unknown';
  }
}
