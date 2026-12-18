import 'dart:io';
import 'dart:convert';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_compress/video_compress.dart';
import 'package:shared_preferences/shared_preferences.dart';
class AppCacheManager {
  static const key = 'app_media_cache';
  static final CacheManager instance = CacheManager(
    Config(
      key,
      stalePeriod: const Duration(days: 30),
      maxNrOfCacheObjects: 10000,
    ),
  );

  static Future<int> getCacheSize() async {
    int totalSize = 0;
    
    try {
      final tempDir = await getTemporaryDirectory();
      Directory? extDir;
      if (Platform.isAndroid) extDir = await getExternalStorageDirectory();
      final suppDir = await getApplicationSupportDirectory();

      final searchDirs = [tempDir, if (extDir != null) extDir, suppDir];
      List<Future<int>> sizeFutures = [];

      for (var d in searchDirs) {
        if (!d.existsSync()) continue;
        final entities = await d.list(recursive: true, followLinks: false).toList();
        for (var entity in entities) {
          if (entity is File) {
            final path = entity.path;
            final name = entity.uri.pathSegments.last.toLowerCase();
            
            if (path.contains(key) || 
                path.contains('file_picker') || 
                path.contains('image_picker') || 
                path.contains('VideoCompress') || 
                path.contains('camera') ||
                name.endsWith('.apk') || // Учитываем APK обновления
                name.startsWith('cmp_') || 
                name.startsWith('share_') || 
                name.startsWith('voice_') || 
                name.startsWith('call_rec_') || 
                name.startsWith('dl_') || 
                name.startsWith('vid_') || 
                name.startsWith('cap_') || 
                name.endsWith('.mp4') || 
                name.endsWith('.jpg') || 
                name.endsWith('.jpeg')) {
              sizeFutures.add(entity.length().catchError((_) => 0));
            }
          }
        }
      }
      
      final sizes = await Future.wait(sizeFutures);
      totalSize = sizes.fold(0, (a, b) => a + b);
    } catch (_) {}
    return totalSize;
  }

  static Future<void> removeFileRobust(String url) async {
    await Future.delayed(const Duration(milliseconds: 500));
    try {
      final fileInfo = await instance.getFileFromCache(url);
      if (fileInfo != null && fileInfo.file.existsSync()) {
        await fileInfo.file.delete();
      }
    } catch (_) {}
    try {
      await instance.removeFile(url);
    } catch (_) {}
  }

  static Future<void> enforceSizeLimit() async {
    final tempDir = await getTemporaryDirectory();
    final cacheDir = Directory('${tempDir.path}/$key');
    if (!await cacheDir.exists()) return;

    // ИСПРАВЛЕНИЕ: Асинхронное чтение файлов
    final entities = await cacheDir.list(recursive: true).toList();
    final files = entities.whereType<File>().toList();
    if (files.isEmpty) return;

    int totalSize = 0;
    List<int> lengths = [];
    for (final f in files) {
      final len = await f.length().catchError((_) => 0);
      lengths.add(len);
      totalSize += len;
    }

    if (totalSize > 2 * 1024 * 1024 * 1024) {
      final indices = List<int>.generate(files.length, (i) => i)
        ..sort((a, b) =>
            files[a].lastModifiedSync().compareTo(files[b].lastModifiedSync()));
      for (final i in indices) {
        if (totalSize <= 1.5 * 1024 * 1024 * 1024) break; 
        totalSize -= lengths[i];
        try { await files[i].delete(); } catch (_) {}
      }
    }
  }

  static Future<void> clearCache() async {
    await instance.emptyCache();
    
    try { await VideoCompress.deleteAllCache(); } catch (_) {}

    try {
      final tempDir = await getTemporaryDirectory();
      Directory? extDir;
      if (Platform.isAndroid) extDir = await getExternalStorageDirectory();
      final suppDir = await getApplicationSupportDirectory();

      final cleanDirs = [tempDir, if (extDir != null) extDir, suppDir];

      for (var d in cleanDirs) {
        if (!d.existsSync()) continue;
        final entities = await d.list(recursive: true, followLinks: false).toList();
        for (var entity in entities) {
          if (entity is File) {
            final path = entity.path;
            final name = entity.uri.pathSegments.last.toLowerCase();
            
            bool shouldDelete = 
                path.contains(key) || 
                path.contains('file_picker') || 
                path.contains('image_picker') || 
                path.contains('VideoCompress') || 
                path.contains('camera') || 
                name.endsWith('.apk') || 
                name.endsWith('.part') || // Удаляем недокачанные куски обновлений
                name.startsWith('cmp_') ||
                name.startsWith('share_') || 
                name.startsWith('voice_') || 
                name.startsWith('call_rec_') || 
                name.startsWith('dl_') || 
                name.startsWith('vid_') || 
                name.startsWith('cap_') || 
                name.endsWith('.mp4') || 
                name.endsWith('.jpg') || 
                name.endsWith('.jpeg');
            
            if (shouldDelete) {
              try { await entity.delete(); } catch (_) {}
            }
          }
        }
      }

      // Сбрасываем метки скачанного обновления в SharedPreferences
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('update_ready_path');
        await prefs.remove('downloaded_apk_version');
        await prefs.remove('downloaded_apk_hash');
        await prefs.remove('downloaded_apk_url');
      } catch (_) {}
      
      final dirs = ['file_picker', 'image_picker', 'VideoCompress', key];
      for (var d in dirs) {
        final dir = Directory('${tempDir.path}/$d');
        if (await dir.exists()) {
          try { await dir.delete(recursive: true); } catch (_) {}
        }
      }
    } catch (_) {}
  }

  static Future<void> cleanupOrphanedTempFiles(List<String> activePendingPaths) async {
    try {
      final tempDir = await getTemporaryDirectory();
      final Set<String> safePaths = activePendingPaths.map((p) => p.replaceAll('?compress=true', '')).toSet();
      
      // Защищаем оффлайн-записи звонков от удаления
      final prefs = await SharedPreferences.getInstance();
      final pendingRecords = prefs.getStringList('pending_call_records') ?? [];
      for (final item in pendingRecords) {
        try {
          final map = jsonDecode(item);
          safePaths.add(map['path']);
        } catch (_) {}
      }

      final now = DateTime.now();

      final entities = await tempDir.list(recursive: true, followLinks: false).toList();
      for (var entity in entities) {
        if (entity is File) {
          final path = entity.path;
          
          // ЗАЩИТА: Строго игнорируем официальную папку кэша, чтобы не удалять сохраненные медиа!
          if (path.contains(AppCacheManager.key)) continue;

          final name = entity.uri.pathSegments.last.toLowerCase();
          
          bool isTargetFile = 
              path.contains('file_picker') || 
              path.contains('image_picker') || 
              path.contains('VideoCompress') || 
              path.contains('camera') || 
              name.startsWith('voice_') || 
              name.startsWith('call_rec_') || 
              name.startsWith('cmp_') ||
              name.startsWith('share_') || 
              name.startsWith('dl_') || 
              name.startsWith('vid_') || 
              name.startsWith('cap_') || 
              name.endsWith('.mp4') || 
              name.endsWith('.jpg') || 
              name.endsWith('.jpeg');
                              
          if (isTargetFile && !safePaths.contains(entity.path)) {
            try {
              final stat = await entity.stat();
              if (now.difference(stat.modified).inHours > 1) {
                await entity.delete();
              }
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }
}