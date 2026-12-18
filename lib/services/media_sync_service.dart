import 'dart:io';
import 'dart:async';
import 'dart:collection';
import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:video_compress/video_compress.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart'; 
import '../main.dart' show flutterLocalNotificationsPlugin;
import '../utils/constants.dart';
import '../utils/api_client.dart';
import '../utils/app_cache_manager.dart';

class _VideoCompressionLock {
  static bool isCompressing = false;
  static final Queue<Future<void> Function()> _queue = Queue();

  static Future<T> run<T>(Future<T> Function() task) async {
    if (!isCompressing) {
      isCompressing = true;
      try { return await task(); } finally { _next(); }
    }
    final completer = Completer<T>();
    _queue.add(() async {
      try { completer.complete(await task()); } catch (e) { completer.completeError(e); } finally { _next(); }
    });
    return completer.future;
  }

  static void _next() {
    if (_queue.isNotEmpty) {
      isCompressing = true;
      _queue.removeFirst()();
    } else {
      isCompressing = false;
    }
  }
}

class MediaSyncService extends ChangeNotifier {
  Map<int, double> uploadProgresses = {};
  Map<String, double> downloadProgresses = {};
  Map<int, double?> compressionProgresses = {}; 
  
  Map<String, double> fileUploadProgresses = {};
  Map<String, double?> fileCompressionProgresses = {};
  Set<String> completedFiles = {};
  
  final Map<int, CancelToken> _uploadTokens = {};
  final Map<String, CancelToken> _downloadTokens = {};
  final Map<int, Subscription> _videoCompressSubs = {};
  final Set<int> _cancelledMsgIds = {};
  
  int _activeUploads = 0;
  int _activeDownloads = 0;
  DateTime _lastFgUpdate = DateTime.now().subtract(const Duration(seconds: 1));
  Timer? _fgStopTimer; // ДОБАВЛЕНО: Таймер для задержки выключения

  // Вызывается «в огонь и забыл» — любое исключение (например запрет старта
  // foreground-сервиса из фона на Android 12+) не должно уходить в unhandled.
  Future<void> _updateForegroundService() async {
    try {
      await _updateForegroundServiceImpl();
    } catch (e) {
      debugPrint('MediaSync foreground service error: $e');
    }
  }

  Future<void> _updateForegroundServiceImpl() async {
    if (!Platform.isAndroid) return;
    final androidPlugin = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    if (androidPlugin == null) return;
    
    if (_activeUploads > 0 || _activeDownloads > 0 || compressionProgresses.isNotEmpty) {
      _fgStopTimer?.cancel(); // Отменяем выключение, если пошел следующий файл
      
      double totalProgress = 0;
      int totalItems = uploadProgresses.length + downloadProgresses.length + compressionProgresses.length;
      
      if (totalItems > 0) {
        double upProgress = uploadProgresses.values.fold(0.0, (a, b) => a + b);
        double dlProgress = downloadProgresses.values.fold(0.0, (a, b) => a + b);
        double cmpProgress = compressionProgresses.values.where((v) => v != null).fold(0.0, (a, b) => a + (b ?? 0.0));
        totalProgress = (upProgress + dlProgress + cmpProgress) / totalItems;
      }
      
      int progressPct = (totalProgress * 100).toInt().clamp(0, 100);
      String title = 'Синхронизация медиа';
      if (compressionProgresses.isNotEmpty) {
        title = 'Сжатие видео...';
      } else if (_activeUploads > 0) {
        title = 'Отправка файлов...';
      } else if (_activeDownloads > 0) {
        title = 'Загрузка файлов...';
      }

      await androidPlugin.startForegroundService(
        777777, 
        title, 
        'Выполнено: $progressPct%',
        notificationDetails: AndroidNotificationDetails(
          'upload_channel', 
          'Синхронизация файлов', 
          importance: Importance.low, 
          priority: Priority.low, 
          ongoing: true, 
          onlyAlertOnce: true, 
          showProgress: true, 
          maxProgress: 100, 
          progress: progressPct, 
          icon: '@drawable/ic_notification'
        ),
        payload: 'sync',
      );
    } else {
      // ПЛАВНОЕ ОТКЛЮЧЕНИЕ: Ждем 2 секунды перед тем как снять защиту Foreground Service
      _fgStopTimer?.cancel();
      _fgStopTimer = Timer(const Duration(seconds: 2), () async {
        await androidPlugin.stopForegroundService();
        await flutterLocalNotificationsPlugin.cancel(777777);
      });
    }
  }

  void _throttledFgUpdate() {
    final now = DateTime.now();
    if (now.difference(_lastFgUpdate).inMilliseconds > 500) {
      _lastFgUpdate = now;
      _updateForegroundService();
    }
  }

  Future<String?> uploadFile(File file, {int? msgId, String? fileKey}) async {
    if (msgId != null && _cancelledMsgIds.contains(msgId)) return null;
    
    final key = fileKey ?? file.path;
    
    if (msgId != null) { uploadProgresses[msgId] = 0.0; fileUploadProgresses[key] = 0.0; _uploadTokens[msgId] = CancelToken(); notifyListeners(); }
    _activeUploads++;
    _updateForegroundService();
    
    try {
      final formData = FormData.fromMap({'file': await MultipartFile.fromFile(file.path, filename: file.path.split('/').last)});
      // receiveTimeout по умолчанию 15 с: на больших файлах сервер отвечает позже ->
      // загрузка считалась неудачной и уходила в повтор (дубли файлов на сервере).
      final resp = await ApiClient().dio.post('/api/upload', data: formData, cancelToken: msgId != null ? _uploadTokens[msgId] : null,
        options: Options(sendTimeout: const Duration(minutes: 30), receiveTimeout: const Duration(minutes: 5)),
        onSendProgress: (sent, total) {
        if (total > 0 && msgId != null) { uploadProgresses[msgId] = sent / total; fileUploadProgresses[key] = sent / total; _throttledFgUpdate(); notifyListeners(); }
      });
      
      if (resp.statusCode == 200) {
        completedFiles.add(key);
        notifyListeners();
        
        final size = await file.length();
        final p = await SharedPreferences.getInstance();
        final tx = p.getInt('tx_bytes') ?? 0;
        await p.setInt('tx_bytes', tx + size);

        return resp.data['url'] as String?;
      }
    } catch (_) {
    } finally {
      _activeUploads = (_activeUploads - 1).clamp(0, 999);
      if (msgId != null) { uploadProgresses.remove(msgId); _uploadTokens.remove(msgId); }
      _updateForegroundService();
      notifyListeners();
    }
    return null;
  }

  Future<File> compressImage(File original, {int? msgId}) async {
    // ИСПРАВЛЕНИЕ: Защита GIF анимаций от превращения в статичный JPG
    if (original.path.toLowerCase().endsWith('.gif') || original.path.toLowerCase().endsWith('.webp')) {
      return original;
    }

    if (msgId != null && _cancelledMsgIds.contains(msgId)) return original;
    if (msgId != null) {
      compressionProgresses[msgId] = null; 
      fileCompressionProgresses[original.path] = null;
      notifyListeners();
      _updateForegroundService();
    }
    try {
      final originalSize = await original.length();
      final dir = await getTemporaryDirectory();
      final baseName = p.basenameWithoutExtension(original.path);
      final targetPath = p.join(dir.path, 'cmp_${DateTime.now().millisecondsSinceEpoch}_$baseName.jpg');

      final result = await FlutterImageCompress.compressAndGetFile(
        original.absolute.path,
        targetPath,
        quality: 70,
        minWidth: 1600,
        minHeight: 1600,
        keepExif: false,
      );
      if (result == null) return original;

      final compressedFile = File(result.path);
      if (!await compressedFile.exists() || await compressedFile.length() >= originalSize) {
        if (await compressedFile.exists()) { try { await compressedFile.delete(); } catch (_) {} }
        return original;
      }
      return compressedFile;
    } catch (_) {
      return original;
    } finally {
      if (msgId != null) {
        compressionProgresses.remove(msgId);
        notifyListeners();
        _updateForegroundService();
      }
    }
  }

  Future<File> compressVideo(File original, int msgId) async {
    if (_cancelledMsgIds.contains(msgId)) return original;
    
    return _VideoCompressionLock.run(() async {
      int attempts = 0;
      const int maxAttempts = 3;

      while (attempts < maxAttempts) {
        if (_cancelledMsgIds.contains(msgId)) return original;
        attempts++;

        Timer? stallWatchdog;
        double lastObservedProgress = -1.0;
        int stallDurationSec = 0;
        bool wasStalled = false;

        try {
          // Сбрасываем шкалу на 0% при каждой новой попытке
          compressionProgresses[msgId] = 0.0;
          fileCompressionProgresses[original.path] = 0.0;
          notifyListeners();
          _updateForegroundService();

          _videoCompressSubs[msgId]?.unsubscribe();
          _videoCompressSubs[msgId] = VideoCompress.compressProgress$.subscribe((progress) {
            if (_cancelledMsgIds.contains(msgId)) return;
            compressionProgresses[msgId] = progress / 100.0;
            fileCompressionProgresses[original.path] = progress / 100.0;
            _throttledFgUpdate();
            notifyListeners();
          });

          // Сторож зависания: если прогресс не меняется 8 секунд
          stallWatchdog = Timer.periodic(const Duration(seconds: 1), (timer) {
            final current = compressionProgresses[msgId] ?? 0.0;
            if ((current - lastObservedProgress).abs() < 0.001) {
              stallDurationSec++;
              if (stallDurationSec >= 8) {
                timer.cancel();
                wasStalled = true;
                debugPrint('VideoCompress: Зависание на ${(current * 100).toInt()}%. Перезапуск попытки $attempts/$maxAttempts...');
                try { VideoCompress.cancelCompression(); } catch (_) {}
              }
            } else {
              lastObservedProgress = current;
              stallDurationSec = 0;
            }
          });

          // Запуск сжатия с таймаутом
          final info = await VideoCompress.compressVideo(
            original.path,
            quality: VideoQuality.Res960x540Quality, 
            deleteOrigin: false,
            includeAudio: true,
            frameRate: 30,
          ).timeout(const Duration(minutes: 20), onTimeout: () {
            wasStalled = true;
            try { VideoCompress.cancelCompression(); } catch (_) {}
            return null;
          });

          stallWatchdog.cancel();

          // Если успешно сжали файл
          if (info != null && info.file != null) {
            final compressedFile = info.file!;
            final originalSize = await original.length();
            
            if (await compressedFile.exists() && await compressedFile.length() < originalSize) {
              final dir = await getTemporaryDirectory();
              final baseName = p.basenameWithoutExtension(original.path);
              final safePath = p.join(dir.path, 'cmp_safe_${DateTime.now().millisecondsSinceEpoch}_$baseName.mp4');
              return await compressedFile.copy(safePath);
            }
          }

          // Если произошел клинч из-за другого плеера — даем кодеку 1.5 сек на сброс и перезапускаем
          if (wasStalled && attempts < maxAttempts && !_cancelledMsgIds.contains(msgId)) {
            await Future.delayed(const Duration(milliseconds: 1500));
            continue; // Идем на следующую попытку сжатия
          }

          return original;
        } catch (e) {
          debugPrint('VideoCompress error on attempt $attempts: $e');
          if (attempts < maxAttempts && !_cancelledMsgIds.contains(msgId)) {
            await Future.delayed(const Duration(milliseconds: 1500));
            continue; // Идем на следующую попытку сжатия
          }
          return original;
        } finally {
          stallWatchdog?.cancel();
          _videoCompressSubs[msgId]?.unsubscribe();
          _videoCompressSubs.remove(msgId);
          compressionProgresses.remove(msgId);
          notifyListeners();
          _updateForegroundService();
        }
      }

      return original;
    });
  }
void cancelSingleFile(String fileKey, int msgId) {
    bool stateChanged = false;
    
    // Если файл в процессе загрузки
    if (fileUploadProgresses.containsKey(fileKey)) {
      if (_uploadTokens.containsKey(msgId)) {
        // Мы прерываем текущий HTTP запрос
        _uploadTokens[msgId]?.cancel();
        _uploadTokens.remove(msgId);
        
        _activeUploads = (_activeUploads - 1).clamp(0, 999);
        stateChanged = true;
      }
      fileUploadProgresses.remove(fileKey);
    }
    
    // Если файл в процессе сжатия
    if (fileCompressionProgresses.containsKey(fileKey)) {
      if (_videoCompressSubs.containsKey(msgId)) {
        _videoCompressSubs[msgId]?.unsubscribe();
        _videoCompressSubs.remove(msgId);
        try { VideoCompress.cancelCompression(); } catch (_) {}
      }
      fileCompressionProgresses.remove(fileKey);
      stateChanged = true;
    }

    if (stateChanged) {
      _updateForegroundService();
      notifyListeners();
    }
  }
  
  void cancelUpload(int msgId) {
    _cancelledMsgIds.add(msgId);
    bool stateChanged = false;

    if (_uploadTokens.containsKey(msgId)) {
      _uploadTokens[msgId]?.cancel();
      _uploadTokens.remove(msgId);
      uploadProgresses.remove(msgId);
      _activeUploads = (_activeUploads - 1).clamp(0, 999);
      stateChanged = true;
    }

    if (compressionProgresses.containsKey(msgId)) {
      if (_videoCompressSubs.containsKey(msgId)) {
        _videoCompressSubs[msgId]?.unsubscribe();
        _videoCompressSubs.remove(msgId);
        try { VideoCompress.cancelCompression(); } catch (_) {}
      }
      compressionProgresses.remove(msgId);
      stateChanged = true;
    }

    if (stateChanged) {
      _updateForegroundService();
      notifyListeners();
    }
  }

  Future<void> downloadMediaGlobally(String url) async {
    if (_downloadTokens.containsKey(url)) return;
    _activeDownloads++;
    _downloadTokens[url] = CancelToken();
    downloadProgresses[url] = 0.0;
    _updateForegroundService();
    notifyListeners();
    
    try {
      final tempDir = await getTemporaryDirectory();
      final tempFile = File('${tempDir.path}/dl_${DateTime.now().millisecondsSinceEpoch}.tmp');
      final fullUrl = url.startsWith('/') ? '${AppConstants.baseUrl}$url' : url;

      await ApiClient().dio.download(fullUrl, tempFile.path, cancelToken: _downloadTokens[url], onReceiveProgress: (received, total) {
        if (total > 0 && _downloadTokens.containsKey(url)) { downloadProgresses[url] = received / total; _throttledFgUpdate(); notifyListeners(); }
      });

      if (_downloadTokens.containsKey(url)) {
        final size = await tempFile.length();
        final p = await SharedPreferences.getInstance();
        final rx = p.getInt('rx_bytes') ?? 0;
        await p.setInt('rx_bytes', rx + size);

        final stream = tempFile.openRead();
        
        String ext = 'bin';
        final uriPath = Uri.parse(url).path;
        if (uriPath.contains('.')) {
          ext = uriPath.split('.').last;
          if (ext.length > 10 || ext.contains('/')) ext = 'bin';
        }

        await AppCacheManager.instance.putFileStream(url, stream, fileExtension: ext);
        
        // Даем потоку время закрыться, чтобы ОС сняла блокировку файла перед удалением
        await Future.delayed(const Duration(milliseconds: 150)); 
        try { 
          if (tempFile.existsSync()) await tempFile.delete(); 
        } catch (_) {}
      }
    } catch (_) {
    } finally {
      if (_downloadTokens.containsKey(url)) {
        _activeDownloads = (_activeDownloads - 1).clamp(0, 999);
        _downloadTokens.remove(url);
        downloadProgresses.remove(url);
        _updateForegroundService();
        notifyListeners();
      }
    }
  }

  void cancelDownload(String url) {
    if (_downloadTokens.containsKey(url)) {
      _downloadTokens[url]?.cancel();
      _downloadTokens.remove(url);
      downloadProgresses.remove(url);
      _activeDownloads = (_activeDownloads - 1).clamp(0, 999);
      _updateForegroundService();
      notifyListeners();
    }
  }

  void clearAll() {
    final uTokens = _uploadTokens.values.toList();
    for (var t in uTokens) { t.cancel(); }
    
    final dTokens = _downloadTokens.values.toList();
    for (var t in dTokens) { t.cancel(); }
    
    try { VideoCompress.cancelCompression(); } catch (_) {}
    final subs = _videoCompressSubs.values.toList();
    for (var sub in subs) { sub.unsubscribe(); }
    
    _videoCompressSubs.clear();
    _uploadTokens.clear();
    _downloadTokens.clear();
    uploadProgresses.clear();
    downloadProgresses.clear();
    compressionProgresses.clear();
    _activeUploads = 0;
    _activeDownloads = 0;
    _cancelledMsgIds.clear();
    completedFiles.clear();
    _updateForegroundService();
    notifyListeners();
  }
}
