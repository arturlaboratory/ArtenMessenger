import 'dart:typed_data';
import 'dart:collection';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:video_thumbnail/video_thumbnail.dart';
import '../services/media_sync_service.dart';
import '../utils/app_cache_manager.dart';
import '../utils/theme.dart';
import '../utils/helpers.dart'; // ДОБАВЛЕНО: для доступа к MediaLayoutCache
import 'media_viewer.dart';

// ИСПРАВЛЕНИЕ: Глобальная очередь для генерации миниатюр (предотвращает OOM и зависания UI при быстрой прокрутке сотен видео)
class _ThumbnailGeneratorQueue {
  static int _activeTasks = 0;
  static const int _maxConcurrent = 2;
  static final Queue<Future<void> Function()> _queue = Queue<Future<void> Function()>();

  static void addTask(Future<void> Function() task) {
    _queue.add(task);
    _processNext();
  }

  static Future<void> _processNext() async {
    if (_activeTasks >= _maxConcurrent || _queue.isEmpty) return;
    _activeTasks++;
    final task = _queue.removeFirst();
    try {
      await task();
    } finally {
      _activeTasks--;
      _processNext();
    }
  }
}

class VideoPlayerWidget extends StatefulWidget {
  final String url;
  final bool isLocal;
  const VideoPlayerWidget({super.key, required this.url, this.isLocal = false});

  @override
  State<VideoPlayerWidget> createState() => _VideoPlayerWidgetState();
}

class _VideoPlayerWidgetState extends State<VideoPlayerWidget> {
  static final LinkedHashMap<String, Uint8List> _thumbCache = LinkedHashMap<String, Uint8List>();
  static const int _maxCacheSize = 25; 
  
  Uint8List? _thumbData;
  bool _isCached = false;
  bool _wasDownloading = false;

  @override
  void initState() {
    super.initState();
    _checkIfCached();
  }

  Future<void> _checkIfCached() async {
    if (widget.isLocal) { if (mounted) setState(() => _isCached = true); _checkThumbCacheAndGenerate(); return; }
    try {
      final fileInfo = await AppCacheManager.instance.getFileFromCache(widget.url);
      if (mounted) { if (fileInfo != null && fileInfo.file.existsSync()) setState(() => _isCached = true); _checkThumbCacheAndGenerate(); }
    } catch (_) { if (mounted) _checkThumbCacheAndGenerate(); }
  }

  void _checkThumbCacheAndGenerate() {
    if (_thumbCache.containsKey(widget.url)) {
      _thumbData = _thumbCache[widget.url];
      _thumbCache.remove(widget.url); _thumbCache[widget.url] = _thumbData!;
      
      // Достаем соотношение сторон, если его вдруг нет в кэше
      if (MediaLayoutCache.instance.getRatio(widget.url) == null && _thumbData != null) {
        decodeImageFromList(_thumbData!).then((img) {
          MediaLayoutCache.instance.saveRatio(widget.url, img.width / img.height);
        });
      }
      
      if (mounted) setState(() {});
    } else { 
      // Добавляем задачу в ограниченную очередь
      _ThumbnailGeneratorQueue.addTask(() async {
        if (!mounted) return;
        await _generateThumb();
      });
    }
  }

  Future<void> _generateThumb() async {
    try {
      String videoPath = widget.url;
      if (!widget.isLocal && _isCached) {
        final fileInfo = await AppCacheManager.instance.getFileFromCache(widget.url);
        if (fileInfo != null && fileInfo.file.existsSync()) videoPath = fileInfo.file.path;
      }
      final uint8list = await VideoThumbnail.thumbnailData(video: videoPath, imageFormat: ImageFormat.JPEG, maxWidth: 400, quality: 75);
      if (mounted && uint8list != null) {
        if (_thumbCache.length >= _maxCacheSize) _thumbCache.remove(_thumbCache.keys.first);
        _thumbCache[widget.url] = uint8list;
        
        // Рассчитываем и сохраняем соотношение сторон для алгоритма альбома
        final img = await decodeImageFromList(uint8list);
        MediaLayoutCache.instance.saveRatio(widget.url, img.width / img.height);

        setState(() => _thumbData = uint8list);
      }
    } catch (_) {}
  }

  Future<void> _openViewer() async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => MediaViewer(url: widget.url, type: 'video')));
    _checkIfCached();
  }

  Widget _buildCenterOverlay(double? progress) {
    Widget content;

    if (_isCached) {
      content = GestureDetector(
        key: const ValueKey('cached_play'),
        onTap: _openViewer,
        child: Container(
          width: 56, height: 56,
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.6),
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white.withValues(alpha: 0.8), width: 2),
          ),
          child: const Padding(
            padding: EdgeInsets.only(left: 3),
            child: Icon(Icons.play_arrow, color: Colors.white, size: 32),
          ),
        ),
      );
    } else {
      Widget actionBtn;
      if (progress != null) {
        actionBtn = GestureDetector(
          key: const ValueKey('progress'),
          onTap: () => context.read<MediaSyncService>().cancelDownload(widget.url),
          child: Container(
            width: 48, height: 48,
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.6),
              shape: BoxShape.circle,
              border: Border.all(color: AppColors.green3.withValues(alpha: 0.5), width: 1.5),
              boxShadow: [BoxShadow(color: AppColors.green4.withValues(alpha: 0.2), blurRadius: 10, spreadRadius: 2)],
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                CircularProgressIndicator(
                  value: progress > 0 ? progress : null,
                  color: AppColors.green4,
                  backgroundColor: Colors.white24,
                  strokeWidth: 3,
                ),
                const Icon(Icons.close, color: Colors.white, size: 20),
              ],
            ),
          ),
        );
      } else {
        actionBtn = GestureDetector(
          key: const ValueKey('download'),
          onTap: () => context.read<MediaSyncService>().downloadMediaGlobally(widget.url),
          child: Container(
            width: 48, height: 48,
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.6),
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white.withValues(alpha: 0.8), width: 1.5),
            ),
            child: const Icon(Icons.download, color: Colors.white, size: 24),
          ),
        );
      }

      content = Row(
        key: const ValueKey('uncached_row'),
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            onTap: _openViewer,
            child: Container(
              width: 48, height: 48,
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.6),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white.withValues(alpha: 0.8), width: 1.5),
              ),
              child: const Padding(
                padding: EdgeInsets.only(left: 3),
                child: Icon(Icons.play_arrow, color: Colors.white, size: 26),
              ),
            ),
          ),
          const SizedBox(width: 16),
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 300),
            transitionBuilder: (child, animation) => FadeTransition(opacity: animation, child: ScaleTransition(scale: animation, child: child)),
            child: actionBtn,
          ),
        ],
      );
    }

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 400),
      transitionBuilder: (child, animation) => FadeTransition(opacity: animation, child: ScaleTransition(scale: animation, child: child)),
      child: content,
    );
  }

 @override
  Widget build(BuildContext context) {
    final mediaSync = context.watch<MediaSyncService>();
    final downloadProgress = mediaSync.downloadProgresses[widget.url];

    if (_wasDownloading && downloadProgress == null) {
      _wasDownloading = false;
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _checkIfCached(); });
    } else if (downloadProgress != null) {
      _wasDownloading = true;
    }

    Widget bgWidget;
    if (_thumbData != null) {
      bgWidget = Image.memory(_thumbData!, fit: BoxFit.cover); // Заменили на cover
    } else {
      // Пока миниатюра генерируется, показываем заглушку с базовым соотношением
      bgWidget = AspectRatio(
        aspectRatio: 16 / 9,
        child: Container(width: double.infinity, color: AppColors.bg3, child: const Icon(Icons.videocam, color: Colors.white24, size: 48)),
      );
    }

    return GestureDetector(
      onTap: _openViewer,
      child: Stack(
        alignment: Alignment.center,
        children: [
          bgWidget,
          Positioned.fill(child: Container(decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.2), borderRadius: BorderRadius.circular(3)))),
          _buildCenterOverlay(downloadProgress),
        ],
      ),
    );
  }
}