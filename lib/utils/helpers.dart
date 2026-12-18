import 'package:flutter/material.dart';

class DateHelpers {
  static String formatTime(DateTime dt) {
    return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }

  static String formatDate(DateTime dt) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final msgDay = DateTime(dt.year, dt.month, dt.day);
    final diff = today.difference(msgDay).inDays;

    if (diff == 0) return 'сегодня';
    if (diff == 1) return 'вчера';

    const months = [
      'янв', 'фев', 'мар', 'апр', 'май', 'июн',
      'июл', 'авг', 'сен', 'окт', 'ноя', 'дек'
    ];
    return '${dt.day} ${months[dt.month - 1]} ${dt.year}';
  }

  static String formatDateTime(String? iso) {
    if (iso == null || iso.isEmpty) return '';
    try {
      final dt = DateTime.parse(
          iso.contains('Z') ? iso : '${iso}Z').toLocal();
      return '${dt.day.toString().padLeft(2, '0')}.${dt.month.toString().padLeft(2, '0')} '
          '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    } catch (_) {
      return iso;
    }
  }

  static String formatShortTime(String? iso) {
    if (iso == null || iso.isEmpty) return '';
    try {
      DateTime dt;
      final s = iso.trim();
      if (!s.contains('Z') && !s.contains('+') && s.length > 10) {
        dt = DateTime.parse('${s}Z').toLocal();
      } else {
        dt = DateTime.parse(s).toLocal();
      }
      
      final now = DateTime.now();
      final timeStr = '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
      
      if (dt.day == now.day && dt.month == now.month && dt.year == now.year) {
        return timeStr;
      }
      
      final yesterday = now.subtract(const Duration(days: 1));
      if (dt.day == yesterday.day && dt.month == yesterday.month && dt.year == yesterday.year) {
        return 'Вчера $timeStr';
      }
      
      final dateStr = '${dt.day.toString().padLeft(2, '0')}.${dt.month.toString().padLeft(2, '0')}';
      if (dt.year == now.year) {
        return '$dateStr $timeStr';
      }
      return '$dateStr.${dt.year.toString().substring(2)} $timeStr';
    } catch (_) {
      return '';
    }
  }

  static String formatFileSize(num? bytes) {
    if (bytes == null || bytes == 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    int i = 0;
    double v = bytes.toDouble();
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    return '${v.toStringAsFixed(1)} ${units[i]}';
  }
}

extension StringExtension on String {
  bool equalsIgnoreCase(String other) =>
      toLowerCase() == other.toLowerCase();
}

void showSnackBar(BuildContext context, String message, {bool isError = false}) {
  final overlay = Overlay.of(context);
  final entry = OverlayEntry(
    builder: (context) => Positioned(
      top: MediaQuery.of(context).padding.top + 10,
      left: 16,
      right: 16,
      child: Material(
        color: Colors.transparent,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: isError ? const Color(0xFFC94030) : const Color(0xFF1E1E1E),
            borderRadius: BorderRadius.circular(12),
            boxShadow: const [BoxShadow(color: Colors.black45, blurRadius: 10, offset: Offset(0, 4))],
          ),
          child: Text(message, style: const TextStyle(color: Colors.white, fontSize: 14)),
        ),
      ),
    ),
  );
  overlay.insert(entry);
  Future.delayed(const Duration(seconds: 3), () {
    if (entry.mounted) {
      entry.remove();
    }
  });
}

class MediaLayoutCache extends ChangeNotifier {
  static final MediaLayoutCache instance = MediaLayoutCache();
  final Map<String, double> _aspectRatios = {};

  void saveRatio(String url, double ratio) {
    if (_aspectRatios[url] != ratio) {
      _aspectRatios[url] = ratio;
      notifyListeners();
    }
  }

  double? getRatio(String url) => _aspectRatios[url];

  void remove(String url) {
    if (_aspectRatios.containsKey(url)) {
      _aspectRatios.remove(url);
      notifyListeners();
    }
  }

  void clear() {
    _aspectRatios.clear();
    notifyListeners();
  }
}