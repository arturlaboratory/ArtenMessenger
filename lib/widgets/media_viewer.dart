import 'dart:io';
import 'dart:ui';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:video_player/video_player.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../models/message.dart';
import '../utils/theme.dart';
import '../utils/app_cache_manager.dart';

class MediaViewer extends StatefulWidget {
  final List<Message>? mediaMessages;
  final int initialIndex;
  final String? url;
  final String? type; 
  final String baseUrl;
  
  const MediaViewer({
    super.key, 
    this.mediaMessages, 
    this.initialIndex = 0,
    this.url, 
    this.type,
    this.baseUrl = '',
  });

  @override
  State<MediaViewer> createState() => _MediaViewerState();
}

class _MediaViewerState extends State<MediaViewer> {
  late PageController _pageCtrl;
  bool _showControls = true;
  int _currentIndex = 0;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    _pageCtrl = PageController(initialPage: widget.initialIndex);
  }

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  void _toggleControls() {
    setState(() => _showControls = !_showControls);
  }

  String _resolveUrl(String rawUrl, bool isLocal) {
    if (isLocal) return rawUrl.replaceAll('?compress=true', '');
    return rawUrl.startsWith('/') ? '${widget.baseUrl}$rawUrl' : rawUrl;
  }

  @override
  Widget build(BuildContext context) {
    final msgs = widget.mediaMessages ?? [];
    
    bool isCurrentImage = msgs.isNotEmpty ? msgs[_currentIndex].isImage : (widget.type == 'image');
    
    final topControls = Positioned(
      top: 0, left: 0, right: 0,
      child: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter, end: Alignment.bottomCenter,
            colors: [Colors.black.withValues(alpha: 0.6), Colors.transparent],
          ),
        ),
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back, color: Colors.white), 
                  onPressed: () => Navigator.pop(context)
                ),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.share, color: Colors.white), 
                  onPressed: () {
                    final isLocalContext = msgs.isNotEmpty ? msgs[_currentIndex].isPending : (widget.url != null && !widget.url!.startsWith('http') && !widget.url!.startsWith('/media/'));
                    final rawUrl = widget.url ?? (msgs.isNotEmpty ? msgs[_currentIndex].mediaUrl : '');
                    if (rawUrl.isEmpty) return;

                    final resolvedUrl = _resolveUrl(rawUrl, isLocalContext);
                    
                    if (isLocalContext || File(resolvedUrl).existsSync()) {
                      Share.shareXFiles([XFile(resolvedUrl)]);
                    } else {
                      Share.share(resolvedUrl);
                    }
                  }
                ),
                IconButton(
                  icon: const Icon(Icons.open_in_browser, color: Colors.white), 
                  onPressed: () async {
                    final isLocalContext = msgs.isNotEmpty ? msgs[_currentIndex].isPending : (widget.url != null && !widget.url!.startsWith('http') && !widget.url!.startsWith('/media/'));
                    if (isLocalContext) return; 
                    
                    final rawUrl = widget.url ?? (msgs.isNotEmpty ? msgs[_currentIndex].mediaUrl : '');
                    if (rawUrl.isNotEmpty) {
                      final uri = Uri.parse(_resolveUrl(rawUrl, false));
                      if (await canLaunchUrl(uri)) launchUrl(uri, mode: LaunchMode.externalApplication);
                    }
                  }
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (widget.url != null && widget.mediaMessages == null) {
      final bool isLocalStr = !widget.url!.startsWith('http') && !widget.url!.startsWith('/media/');
      final String resolvedSingleUrl = _resolveUrl(widget.url!, isLocalStr);

      return Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          children: [
            if (widget.type == 'image')
              PhotoView(
                imageProvider: isLocalStr 
                  ? FileImage(File(resolvedSingleUrl)) as ImageProvider
                  : CachedNetworkImageProvider(resolvedSingleUrl, cacheManager: AppCacheManager.instance),
                minScale: PhotoViewComputedScale.contained,
                maxScale: PhotoViewComputedScale.covered * 4,
                onTapUp: (_, __, ___) => _toggleControls(),
                loadingBuilder: (_, event) => Center(
                  child: CircularProgressIndicator(
                    value: event?.expectedTotalBytes != null ? event!.cumulativeBytesLoaded / event.expectedTotalBytes! : null, 
                    color: AppColors.green3,
                    strokeWidth: 2,
                  ),
                ),
              )
            else
              _VideoViewer(url: resolvedSingleUrl, isLocal: isLocalStr),
              
            if (_showControls && isCurrentImage) topControls,
          ],
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          PhotoViewGallery.builder(
            scrollPhysics: const BouncingScrollPhysics(),
            itemCount: msgs.length,
            pageController: _pageCtrl,
            onPageChanged: (idx) => setState(() => _currentIndex = idx),
            loadingBuilder: (context, event) => Center(
              child: CircularProgressIndicator(
                value: event?.expectedTotalBytes != null 
                    ? event!.cumulativeBytesLoaded / event.expectedTotalBytes! 
                    : null, 
                color: AppColors.green3,
                strokeWidth: 2,
              ),
            ),
            builder: (BuildContext context, int index) {
              final m = msgs[index];
              final isLocal = m.isPending;
              final url = _resolveUrl(m.mediaUrl, isLocal);
              
              if (m.isImage) {
                return PhotoViewGalleryPageOptions(
                  imageProvider: isLocal
                      ? FileImage(File(url)) as ImageProvider
                      : CachedNetworkImageProvider(url, cacheManager: AppCacheManager.instance),
                  minScale: PhotoViewComputedScale.contained,
                  maxScale: PhotoViewComputedScale.covered * 4,
                  onTapUp: (_, __, ___) => _toggleControls(),
                  errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.broken_image, color: Colors.grey)),
                );
              }
              
              return PhotoViewGalleryPageOptions.customChild(
                child: _VideoViewer(url: url, isLocal: isLocal),
                disableGestures: true,
              );
            },
          ),
          if (_showControls && isCurrentImage) topControls,
        ],
      ),
    );
  }
}

class _VideoViewer extends StatefulWidget {
  final String url;
  final bool isLocal;
  const _VideoViewer({required this.url, this.isLocal = false});
  @override
  State<_VideoViewer> createState() => _VideoViewerState();
}

class _VideoViewerState extends State<_VideoViewer> {
  late VideoPlayerController _ctrl;
  bool _initialized = false;
  bool _showControls = true;
  bool _isFullscreen = false;
  double? _dragProgress;
  
  Timer? _hideTimer;
  bool _wasPlaying = false;
  bool _isSeekingOrReplaying = false;

  @override
  void initState() {
    super.initState();
    _initPlayer();
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && _ctrl.value.isPlaying) {
        setState(() => _showControls = false);
      }
    });
  }

  void _onVideoStateChanged() {
    if (!mounted) return;
    final val = _ctrl.value;
    
    if (val.isPlaying != _wasPlaying) {
      _wasPlaying = val.isPlaying;
      if (val.isPlaying) {
        WakelockPlus.enable();
        _startHideTimer();
      } else {
        WakelockPlus.disable();
        _hideTimer?.cancel();
        if (!_showControls) {
          setState(() => _showControls = true);
        }
      }
    }
  }

  Future<void> _initPlayer() async {
    try {
      if (widget.isLocal) {
        _ctrl = VideoPlayerController.file(File(widget.url));
      } else {
        final fileInfo = await AppCacheManager.instance.getFileFromCache(widget.url);
        if (fileInfo != null && fileInfo.file.existsSync()) {
          _ctrl = VideoPlayerController.file(fileInfo.file);
        } else {
          _ctrl = VideoPlayerController.networkUrl(Uri.parse(widget.url));
        }
      }
    } catch (e) {
      _ctrl = VideoPlayerController.networkUrl(Uri.parse(widget.url));
    }
    
    try {
      await _ctrl.initialize();
      if (mounted) {
        _ctrl.addListener(_onVideoStateChanged);
        setState(() => _initialized = true);
        _ctrl.play();
        _startHideTimer();
      }
    } catch (e) {
      debugPrint('Video init aborted or failed: $e');
    }
  }

  /// УНИВЕРСАЛЬНЫЙ ОБХОД БАГА ЗАВИСАНИЯ EXOPLAYER'а
  /// Если видео закончилось (дошло до EOF), ExoPlayer может уйти в бесконечную буферизацию
  /// и намертво зависнуть при попытке вызвать seekTo().
  /// Чтобы этого избежать, мы пересоздаем инстанс контроллера в фоне.
  Future<void> _safeSeekOrReplay(Duration position, {bool playAfter = true}) async {
    if (_isSeekingOrReplaying) return;

    final val = _ctrl.value;
    final durMs = val.duration.inMilliseconds;
    final posMs = val.position.inMilliseconds;
    
    // Считаем видео законченным, если позиция подошла к концу (в пределах 150мс)
    final isEnded = durMs > 0 && posMs >= (durMs - 150) && !val.isPlaying;

    if (isEnded) {
      // Хард-ресет контроллера, чтобы сбросить сломанный буфер
      setState(() { _isSeekingOrReplaying = true; });
      
      VideoPlayerController newCtrl;
      if (widget.isLocal) {
        newCtrl = VideoPlayerController.file(File(widget.url));
      } else {
        final fileInfo = await AppCacheManager.instance.getFileFromCache(widget.url);
        if (fileInfo != null && fileInfo.file.existsSync()) {
          newCtrl = VideoPlayerController.file(fileInfo.file);
        } else {
          newCtrl = VideoPlayerController.networkUrl(Uri.parse(widget.url));
        }
      }
      
      await newCtrl.initialize();
      if (!mounted) { newCtrl.dispose(); return; }
      
      final oldCtrl = _ctrl;
      setState(() => _ctrl = newCtrl);
      _ctrl.addListener(_onVideoStateChanged);
      
      if (position > Duration.zero) await _ctrl.seekTo(position);
      if (playAfter) {
        await _ctrl.play();
        _startHideTimer();
      }
      
      oldCtrl.removeListener(_onVideoStateChanged);
      oldCtrl.dispose();
      
      setState(() { _isSeekingOrReplaying = false; });
    } else {
      // Обычная перемотка, если видео еще играет и не сломалось в EOF
      setState(() { _isSeekingOrReplaying = true; });
      await _ctrl.seekTo(position);
      if (playAfter) {
        await _ctrl.play();
        _startHideTimer();
      }
      Future.delayed(const Duration(milliseconds: 500), () {
        if (mounted) setState(() => _isSeekingOrReplaying = false);
      });
    }
  }

  void _toggleFullscreen() {
    setState(() {
      _isFullscreen = !_isFullscreen;
      if (_isFullscreen) {
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
        SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
      } else {
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values);
        SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      }
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _ctrl.removeListener(_onVideoStateChanged);
    _ctrl.dispose();
    WakelockPlus.disable();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values);
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    if (!_initialized) return const Center(child: CircularProgressIndicator(color: AppColors.green3, strokeWidth: 2));
    
    return PopScope(
      canPop: !_isFullscreen,
      onPopInvoked: (didPop) {
        if (!didPop && _isFullscreen) {
          _toggleFullscreen();
          Future.delayed(const Duration(milliseconds: 100), () {
            if (mounted) Navigator.pop(context);
          });
        }
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          setState(() => _showControls = !_showControls);
          if (_showControls && _ctrl.value.isPlaying) {
            _startHideTimer();
          } else {
            _hideTimer?.cancel();
          }
        },
        child: Stack(
          alignment: Alignment.center,
          children: [
            Center(
              child: AspectRatio(
                aspectRatio: _ctrl.value.aspectRatio,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    VideoPlayer(_ctrl),
                    
                    // Кружок буферизации
                    ValueListenableBuilder(
                      valueListenable: _ctrl,
                      builder: (context, VideoPlayerValue value, child) {
                        final durMs = value.duration.inMilliseconds;
                        final posMs = value.position.inMilliseconds;
                        
                        // Если мы в самом конце видео, мы игнорируем ложную буферизацию
                        final isNearEnd = durMs > 0 && posMs >= (durMs - 150);

                        // Скрываем загрузку, если: не буферизируем, либо в конце, либо в процессе горячей перезагрузки плеера
                        if (!value.isBuffering || isNearEnd || _isSeekingOrReplaying) {
                          return const SizedBox.shrink();
                        }
                        
                        return ClipRRect(
                          borderRadius: BorderRadius.circular(16),
                          child: BackdropFilter(
                            filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
                              decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(16), border: Border.all(color: AppColors.green3.withValues(alpha: 0.5), width: 1.5)),
                              child: const Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  SizedBox(width: 36, height: 36, child: CircularProgressIndicator(color: AppColors.green4, strokeWidth: 3)),
                                  SizedBox(height: 16),
                                  Text('Загрузка...', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600, letterSpacing: 1.5, fontFamily: 'monospace')),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
            
            // Интерфейс контролов с плавной анимацией
            AnimatedOpacity(
              opacity: _showControls ? 1.0 : 0.0,
              duration: const Duration(milliseconds: 250),
              child: IgnorePointer(
                ignoring: !_showControls,
                child: Stack(
                  children: [
                    // Верхний бар
                    Positioned(
                      top: 0, left: 0, right: 0,
                      child: SafeArea(
                        child: Row(
                          children: [
                            IconButton(icon: const Icon(Icons.arrow_back, color: Colors.white), onPressed: () { if (_isFullscreen) _toggleFullscreen(); Navigator.pop(context); }),
                            const Spacer(),
                            IconButton(
                              icon: const Icon(Icons.share, color: Colors.white), 
                              onPressed: () {
                                if (widget.isLocal || File(widget.url).existsSync()) {
                                  Share.shareXFiles([XFile(widget.url)]);
                                } else {
                                  Share.share(widget.url);
                                }
                              }
                            ),
                            if (!widget.isLocal)
                              IconButton(icon: const Icon(Icons.open_in_browser, color: Colors.white), onPressed: () async { final uri = Uri.parse(widget.url); if (await canLaunchUrl(uri)) launchUrl(uri, mode: LaunchMode.externalApplication); }),
                          ],
                        ),
                      ),
                    ),
                    
                    // Центральная кнопка Play/Pause/Replay
                    Align(
                      alignment: Alignment.center,
                      child: ValueListenableBuilder(
                        valueListenable: _ctrl,
                        builder: (context, VideoPlayerValue value, child) {
                          final durMs = value.duration.inMilliseconds;
                          final posMs = value.position.inMilliseconds;
                          final isEnded = durMs > 0 && posMs >= (durMs - 150) && !value.isPlaying;

                          // Прячем кнопку Play во время реальной буферизации
                          if (value.isBuffering && !isEnded && !_isSeekingOrReplaying) {
                            return const SizedBox.shrink();
                          }
                          
                          return GestureDetector(
                            onTap: () async { 
                              if (isEnded) { 
                                await _safeSeekOrReplay(Duration.zero, playAfter: true);
                              } else { 
                                if (value.isPlaying) {
                                  _ctrl.pause();
                                } else {
                                  _ctrl.play();
                                }
                              } 
                            },
                            child: Container(
                              width: 64, height: 64,
                              decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.6), shape: BoxShape.circle, border: Border.all(color: Colors.white.withValues(alpha: 0.8), width: 2)),
                              child: Icon(isEnded ? Icons.replay : (value.isPlaying ? Icons.pause : Icons.play_arrow), color: Colors.white, size: 36),
                            ),
                          );
                        },
                      ),
                    ),
                    
                    // Нижний таймлайн
                    Positioned(
                      bottom: 0, left: 0, right: 0,
                      child: SafeArea(
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                          decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.transparent, Colors.black.withValues(alpha: 0.8)])),
                          child: ValueListenableBuilder(
                            valueListenable: _ctrl,
                            builder: (context, VideoPlayerValue value, child) {
                              final pos = value.position;
                              final dur = value.duration;
                              final progress = dur.inMilliseconds > 0 ? pos.inMilliseconds / dur.inMilliseconds : 0.0;

                              return Row(
                                children: [
                                  Text(_fmt(pos), style: const TextStyle(color: Colors.white, fontSize: 12)),
                                  Expanded(
                                    child: SliderTheme(
                                      data: SliderThemeData(trackHeight: 2, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6), activeTrackColor: AppColors.green4, inactiveTrackColor: Colors.white24, thumbColor: AppColors.green4),
                                      child: Slider(
                                        value: (_dragProgress ?? progress).clamp(0.0, 1.0),
                                        onChangeStart: (v) { 
                                          _hideTimer?.cancel();
                                          setState(() { _dragProgress = v; }); 
                                          _ctrl.pause(); 
                                        },
                                        onChanged: (v) { setState(() { _dragProgress = v; }); },
                                        onChangeEnd: (v) async { 
                                          int targetMs = (v * dur.inMilliseconds).round(); 
                                          await _safeSeekOrReplay(Duration(milliseconds: targetMs), playAfter: true);
                                          setState(() { _dragProgress = null; }); 
                                        },
                                      ),
                                    ),
                                  ),
                                  Text(_fmt(dur), style: const TextStyle(color: Colors.white, fontSize: 12)),
                                  IconButton(icon: Icon(_isFullscreen ? Icons.fullscreen_exit : Icons.fullscreen, color: Colors.white), onPressed: _toggleFullscreen),
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}