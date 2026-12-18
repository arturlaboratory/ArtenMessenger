import 'dart:io';
import 'package:flutter/material.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../utils/theme.dart';
import '../utils/app_cache_manager.dart';

class AudioPlayerWidget extends StatefulWidget {
  final String url;
  const AudioPlayerWidget({super.key, required this.url});

  static Future<void> stopAll() async {
    if (_AudioPlayerWidgetState.activePlayer != null) {
      await _AudioPlayerWidgetState.activePlayer!.stopPlayer();
      _AudioPlayerWidgetState.activePlayer = null;
    }
  }

  @override
  State<AudioPlayerWidget> createState() => _AudioPlayerWidgetState();
}

class _AudioPlayerWidgetState extends State<AudioPlayerWidget> {
  static _AudioPlayerWidgetState? activePlayer;

  AudioPlayer _player = AudioPlayer();
  PlayerState _state = PlayerState.stopped;
  Duration _duration = Duration.zero;
  Duration _position = Duration.zero;
  
  bool _isSourceSet = false;
  bool _isLoading = false;
  double? _dragProgress;

  @override
  void initState() {
    super.initState();
    _initPlayerListeners();
  }
  
  void _initPlayerListeners() {
    _player.onPlayerStateChanged.listen((s) {
      if (mounted) setState(() => _state = s);
      if (s == PlayerState.playing) {
        WakelockPlus.enable();
      } else {
        WakelockPlus.disable();
      }
    });
    _player.onDurationChanged.listen((d) {
      if (mounted) setState(() => _duration = d);
    });
    _player.onPositionChanged.listen((p) {
      if (mounted && _dragProgress == null) setState(() => _position = p);
    });
    _player.onPlayerComplete.listen((_) => _handleCompletion());
  }

  Future<void> _handleCompletion() async {
    // ХАРД-РЕСЕТ ПЛЕЕРА НА ANDROID
    // Предотвращает зависание ExoPlayer при попытке перемотки после завершения трека
    if (mounted) {
      setState(() {
        _position = Duration.zero;
        _state = PlayerState.completed;
        _dragProgress = null;
        _isSourceSet = false; // Заставит переинициализировать источник при следующем Play
      });
      await _player.dispose();
      _player = AudioPlayer();
      _initPlayerListeners();
    }
  }

  @override
  void dispose() {
    if (activePlayer == this) activePlayer = null;
    _player.stop();
    _player.dispose();
    WakelockPlus.disable();
    super.dispose();
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Future<void> stopPlayer() async {
    await _player.stop();
    if (mounted) {
      setState(() {
        _position = Duration.zero;
        _state = PlayerState.stopped;
      });
    }
  }

  Future<void> _playTapped() async {
    if (_isLoading) return;
    
    if (_state == PlayerState.playing) {
      await _player.pause(); 
    } else {
      if (activePlayer != null && activePlayer != this) {
        await activePlayer!.stopPlayer(); 
      }
      activePlayer = this;

      if (!_isSourceSet) {
        setState(() => _isLoading = true);
        try {
          if (widget.url.startsWith('/')) {
            final localFile = File(widget.url);
            if (localFile.existsSync()) {
              await _player.setSourceDeviceFile(widget.url);
              _isSourceSet = true;
            }
          } else {
            var fileInfo = await AppCacheManager.instance.getFileFromCache(widget.url);
            if (fileInfo == null || !fileInfo.file.existsSync()) {
              fileInfo = await AppCacheManager.instance.downloadFile(widget.url);
            }
            if (!mounted) return; 
            if (fileInfo.file.existsSync()) {
              await _player.setSourceDeviceFile(fileInfo.file.path);
              _isSourceSet = true;
            } else {
              await _player.setSourceUrl(widget.url);
              _isSourceSet = true;
            }
          }
        } catch (e) {
          if (!mounted) return;
          await _player.setSourceUrl(widget.url);
          _isSourceSet = true;
        }
        if (mounted) setState(() => _isLoading = false);
      }
      
      try { await _player.resume(); } catch (_) {}
    }
  }

  @override
  Widget build(BuildContext context) {
    final isPlaying = _state == PlayerState.playing;
    final progress = _duration.inMilliseconds > 0
        ? _position.inMilliseconds / _duration.inMilliseconds
        : 0.0;

    return Container(
      height: 48,
      width: double.infinity,
      constraints: const BoxConstraints(minWidth: 190),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
      ),
      child: Row(
        children: [
          GestureDetector(
            onTap: _playTapped,
            child: Container(
              width: 48,
              height: 48,
              color: Colors.transparent, 
              alignment: Alignment.center,
              child: _isLoading 
                ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(color: AppColors.green4, strokeWidth: 2.5))
                : Icon(
                    isPlaying ? Icons.pause : Icons.play_arrow,
                    color: AppColors.txt,
                    size: 28,
                  ),
            ),
          ),
          Text(_fmt(_position), style: const TextStyle(color: AppColors.txt, fontSize: 11)),
          const SizedBox(width: 4),
          Expanded(
            child: SliderTheme(
              data: SliderThemeData(
                trackHeight: 2,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                activeTrackColor: AppColors.green4,
                inactiveTrackColor: Colors.white.withValues(alpha: 0.24),
                thumbColor: AppColors.green4,
                overlayColor: AppColors.green4.withValues(alpha: 0.2),
              ),
              child: Slider(
                value: (_dragProgress ?? progress).clamp(0.0, 1.0),
                onChangeStart: (v) {
                  setState(() => _dragProgress = v);
                },
                onChanged: (v) {
                  setState(() => _dragProgress = v);
                },
                onChangeEnd: (v) async {
                  if (_isLoading) return;
                  if (!_isSourceSet) {
                     setState(() => _dragProgress = null);
                     return;
                  }
                  
                  final targetMs = (v * _duration.inMilliseconds).round();
                  final safeMs = targetMs.clamp(0, _duration.inMilliseconds > 0 ? _duration.inMilliseconds : 0);
                  final pos = Duration(milliseconds: safeMs);
                  
                  try { await _player.seek(pos); } catch (_) {}
                  setState(() {
                     _position = pos;
                     _dragProgress = null;
                  });
                },
              ),
            ),
          ),
          const SizedBox(width: 4),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Text(_fmt(_duration), style: const TextStyle(color: AppColors.txt, fontSize: 11)),
          ),
        ],
      ),
    );
  }
}

class DualAudioPlayerWidget extends StatefulWidget {
  final String callerName;
  final String targetName;
  final String? callerAudioUrl;
  final String? targetAudioUrl;
  final int durationSec;

  const DualAudioPlayerWidget({
    super.key,
    required this.callerName,
    required this.targetName,
    this.callerAudioUrl,
    this.targetAudioUrl,
    required this.durationSec,
  });

  @override
  State<DualAudioPlayerWidget> createState() => _DualAudioPlayerWidgetState();
}

class _DualAudioPlayerWidgetState extends State<DualAudioPlayerWidget> {
  AudioPlayer _p1 = AudioPlayer(); // Caller
  AudioPlayer _p2 = AudioPlayer(); // Target
  
  bool _isPlaying = false;
  bool _isP1Playing = false;
  bool _isP2Playing = false;
  
  Duration _pos = Duration.zero;
  Duration _p1Pos = Duration.zero;
  Duration _p2Pos = Duration.zero;

  Duration _p1Dur = Duration.zero;
  Duration _p2Dur = Duration.zero;

  bool _isMasterMode = false;
  bool _sourceSet = false;
  bool _isLoading = false;
  
  double? _masterDragProgress;
  double? _p1DragProgress;
  double? _p2DragProgress;

  bool _wasMasterPlaying = false;
  bool _wasP1Playing = false;
  bool _wasP2Playing = false;

  @override
  void initState() {
    super.initState();
    _initContextAndListeners();
  }
  
  void _initContextAndListeners() {
    final audioCtx = AudioContext(
      android: AudioContextAndroid(
        audioFocus: AndroidAudioFocus.none,
      ),
      iOS: AudioContextIOS(
        category: AVAudioSessionCategory.playback,
        options: {AVAudioSessionOptions.mixWithOthers},
      ),
    );
    _p1.setAudioContext(audioCtx);
    _p2.setAudioContext(audioCtx);

    _p1.onDurationChanged.listen((d) { if (mounted) setState(() => _p1Dur = d); });
    _p2.onDurationChanged.listen((d) { if (mounted) setState(() => _p2Dur = d); });

    _p1.onPositionChanged.listen((p) {
      if (mounted) setState(() { _p1Pos = p; if (_isMasterMode && _masterDragProgress == null) _pos = _maxPos(); });
    });
    _p2.onPositionChanged.listen((p) {
      if (mounted) setState(() { _p2Pos = p; if (_isMasterMode && _masterDragProgress == null) _pos = _maxPos(); });
    });
    
    _p1.onPlayerStateChanged.listen((s) => _handleStateChange());
    _p2.onPlayerStateChanged.listen((s) => _handleStateChange());
    
    _p1.onPlayerComplete.listen((_) => _checkCompletion());
    _p2.onPlayerComplete.listen((_) => _checkCompletion());
  }
  
  Future<void> _checkCompletion() async {
    if (_p1.state != PlayerState.playing && _p2.state != PlayerState.playing) {
       // ХАРД-РЕСЕТ ПЛЕЕРОВ ПРИ ЗАВЕРШЕНИИ ТРЕКОВ
       if (mounted) {
         setState(() {
           _pos = Duration.zero; _p1Pos = Duration.zero; _p2Pos = Duration.zero;
           _isPlaying = false; _isP1Playing = false; _isP2Playing = false;
           _masterDragProgress = null; _p1DragProgress = null; _p2DragProgress = null;
           _sourceSet = false;
         });
         await _p1.dispose();
         await _p2.dispose();
         _p1 = AudioPlayer();
         _p2 = AudioPlayer();
         _initContextAndListeners();
       }
    }
  }

  Duration _maxPos() {
    return _p1Pos > _p2Pos ? _p1Pos : _p2Pos;
  }

  void _handleStateChange() {
    if (!mounted) return;
    final p1s = _p1.state == PlayerState.playing;
    final p2s = _p2.state == PlayerState.playing;
    setState(() {
      _isP1Playing = p1s;
      _isP2Playing = p2s;
      _isPlaying = p1s || p2s;
    });
  }

  Future<void> _initSources() async {
    if (_sourceSet) return;
    setState(() => _isLoading = true);
    
    try {
      Future<void> loadOne(AudioPlayer p, String url) async {
        if (url.startsWith('/')) {
          await p.setSourceDeviceFile(url);
        } else {
          var fi = await AppCacheManager.instance.getFileFromCache(url);
          if (fi == null || !fi.file.existsSync()) {
            fi = await AppCacheManager.instance.downloadFile(url);
          }
          if (fi.file.existsSync()) {
            await p.setSourceDeviceFile(fi.file.path);
          } else {
            await p.setSourceUrl(url); 
          }
        }
      }
      
      final tasks = <Future>[];
      if (widget.callerAudioUrl != null) tasks.add(loadOne(_p1, widget.callerAudioUrl!));
      if (widget.targetAudioUrl != null) tasks.add(loadOne(_p2, widget.targetAudioUrl!));
      await Future.wait(tasks);
      
      _sourceSet = true;
    } catch (e) {
      debugPrint('DualPlayer load error: $e');
    }
    
    if (mounted) setState(() => _isLoading = false);
  }

  Future<void> _stopAll() async {
    await _p1.stop();
    await _p2.stop();
    if (mounted) setState(() {
      _pos = Duration.zero; _p1Pos = Duration.zero; _p2Pos = Duration.zero;
      _isPlaying = false; _isP1Playing = false; _isP2Playing = false;
      _masterDragProgress = null; _p1DragProgress = null; _p2DragProgress = null;
    });
  }

  Future<void> _toggleMaster() async {
    if (_isLoading) return;
    
    _isMasterMode = true;
    if (_isPlaying) {
      await _p1.pause(); 
      await _p2.pause();
    } else {
      await AudioPlayerWidget.stopAll();
      if (!_sourceSet) await _initSources();
      if (!mounted) return;
      
      try { if (widget.callerAudioUrl != null) await _p1.resume(); } catch (_) {}
      try { if (widget.targetAudioUrl != null) await _p2.resume(); } catch (_) {}
    }
  }

  Future<void> _toggleSingle(int playerNum) async {
    if (_isLoading) return;
    
    _isMasterMode = false;
    final targetPlayer = playerNum == 1 ? _p1 : _p2;
    final otherPlayer = playerNum == 1 ? _p2 : _p1;
    final targetIsPlaying = playerNum == 1 ? _isP1Playing : _isP2Playing;

    await otherPlayer.pause();

    if (targetIsPlaying) {
      await targetPlayer.pause();
    } else {
      await AudioPlayerWidget.stopAll();
      if (!_sourceSet) await _initSources();
      if (!mounted) return;
      
      try { await targetPlayer.resume(); } catch (_) {}
    }
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Widget _buildTrack(String name, bool isPlaying, Duration pos, double? dragProg, VoidCallback onToggle, Function(double) onSeekStart, Function(double) onSeek, Function(double) onSeekEnd) {
    final progress = widget.durationSec > 0 ? pos.inSeconds / widget.durationSec : 0.0;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          GestureDetector(
            onTap: onToggle,
            child: Container(
              width: 28, height: 28,
              decoration: BoxDecoration(color: AppColors.green4.withValues(alpha: 0.15), shape: BoxShape.circle),
              child: Icon(isPlaying ? Icons.pause : Icons.play_arrow, color: AppColors.green4, size: 16),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 55,
            child: Text(name, style: const TextStyle(color: AppColors.txt2, fontSize: 12, fontWeight: FontWeight.w800), overflow: TextOverflow.ellipsis),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderThemeData(trackHeight: 2, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6), overlayShape: const RoundSliderOverlayShape(overlayRadius: 12), activeTrackColor: AppColors.green4, inactiveTrackColor: Colors.white24, thumbColor: AppColors.green4),
              child: Slider(
                value: (dragProg ?? progress).clamp(0.0, 1.0),
                onChangeStart: onSeekStart,
                onChanged: onSeek,
                onChangeEnd: onSeekEnd,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _p1.dispose();
    _p2.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final maxDur = Duration(seconds: widget.durationSec);
    final masterProgress = widget.durationSec > 0 ? _pos.inSeconds / widget.durationSec : 0.0;

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.2), borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.white.withValues(alpha: 0.05))),
      child: Column(
        children: [
          Row(
            children: [
              GestureDetector(
                onTap: _toggleMaster,
                child: Container(
                  width: 38, height: 38,
                  decoration: BoxDecoration(color: AppColors.green4, shape: BoxShape.circle, boxShadow: [BoxShadow(color: AppColors.green4.withValues(alpha: 0.3), blurRadius: 8)]),
                  child: _isLoading 
                    ? const Padding(padding: EdgeInsets.all(8.0), child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5))
                    : Icon(_isPlaying ? Icons.pause : Icons.play_arrow, color: Colors.white, size: 24),
                ),
              ),
              const SizedBox(width: 10),
              Text(_fmt(_pos), style: const TextStyle(color: AppColors.txt2, fontSize: 11, fontFamily: 'monospace', fontWeight: FontWeight.bold)),
              Expanded(
                child: SliderTheme(
                  data: SliderThemeData(trackHeight: 3, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7), overlayShape: const RoundSliderOverlayShape(overlayRadius: 14), activeTrackColor: AppColors.green4, inactiveTrackColor: Colors.white24, thumbColor: AppColors.green4),
                  child: Slider(
                    value: (_masterDragProgress ?? masterProgress).clamp(0.0, 1.0), 
                    onChangeStart: (v) {
                      _wasMasterPlaying = _isPlaying;
                      setState(() => _masterDragProgress = v);
                      _p1.pause(); _p2.pause();
                    },
                    onChanged: (v) {
                      setState(() => _masterDragProgress = v);
                    },
                    onChangeEnd: (v) async {
                      if (_isLoading) return;
                      if (!_sourceSet) { setState(() => _masterDragProgress = null); return; }
                      
                      final targetMs = (v * widget.durationSec * 1000).round();
                      
                      final max1 = _p1Dur.inMilliseconds > 0 ? _p1Dur.inMilliseconds : targetMs;
                      final max2 = _p2Dur.inMilliseconds > 0 ? _p2Dur.inMilliseconds : targetMs;
                      
                      final safe1 = Duration(milliseconds: targetMs.clamp(0, max1));
                      final safe2 = Duration(milliseconds: targetMs.clamp(0, max2));
                      
                      try { if (widget.callerAudioUrl != null) await _p1.seek(safe1); } catch (_) {}
                      try { if (widget.targetAudioUrl != null) await _p2.seek(safe2); } catch (_) {}
                      
                      setState(() { _pos = Duration(milliseconds: targetMs); _masterDragProgress = null; });
                      
                      if (_isMasterMode && _wasMasterPlaying) {
                        try { if (widget.callerAudioUrl != null) await _p1.resume(); } catch (_) {}
                        try { if (widget.targetAudioUrl != null) await _p2.resume(); } catch (_) {}
                      }
                    }
                  ),
                ),
              ),
              Text(_fmt(maxDur), style: const TextStyle(color: AppColors.txt2, fontSize: 11, fontFamily: 'monospace', fontWeight: FontWeight.bold)),
            ],
          ),
          const Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Divider(height: 1, color: Colors.white12)),
          
          if (widget.callerAudioUrl != null)
            _buildTrack(
              widget.callerName, _isP1Playing, _p1Pos, _p1DragProgress, 
              () => _toggleSingle(1),
              (v) { _wasP1Playing = _isP1Playing; setState(() => _p1DragProgress = v); _p1.pause(); },
              (v) { setState(() => _p1DragProgress = v); },
              (v) async {
                if (_isLoading) return;
                _isMasterMode = false;
                if (!_sourceSet) { setState(() => _p1DragProgress = null); return; }
                
                final targetMs = (v * widget.durationSec * 1000).round();
                final max1 = _p1Dur.inMilliseconds > 0 ? _p1Dur.inMilliseconds : targetMs;
                final safe1 = Duration(milliseconds: targetMs.clamp(0, max1));
                
                try { await _p1.seek(safe1); } catch (_) {}
                setState(() => _p1DragProgress = null);
                if (_wasP1Playing) { try { await _p1.resume(); } catch (_) {} }
              }
            ),
            
          if (widget.targetAudioUrl != null)
            _buildTrack(
              widget.targetName, _isP2Playing, _p2Pos, _p2DragProgress, 
              () => _toggleSingle(2),
              (v) { _wasP2Playing = _isP2Playing; setState(() => _p2DragProgress = v); _p2.pause(); },
              (v) { setState(() => _p2DragProgress = v); },
              (v) async {
                if (_isLoading) return;
                _isMasterMode = false;
                if (!_sourceSet) { setState(() => _p2DragProgress = null); return; }
                
                final targetMs = (v * widget.durationSec * 1000).round();
                final max2 = _p2Dur.inMilliseconds > 0 ? _p2Dur.inMilliseconds : targetMs;
                final safe2 = Duration(milliseconds: targetMs.clamp(0, max2));
                
                try { await _p2.seek(safe2); } catch (_) {}
                setState(() => _p2DragProgress = null);
                if (_wasP2Playing) { try { await _p2.resume(); } catch (_) {} }
              }
            ),
        ],
      ),
    );
  }
}
