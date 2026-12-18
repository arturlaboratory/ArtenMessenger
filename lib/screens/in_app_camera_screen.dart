import 'dart:io';
import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:camera/camera.dart';
import '../utils/theme.dart';

class InAppCameraScreen extends StatefulWidget {
  final CameraLensDirection initialDirection;
  
  const InAppCameraScreen({
    super.key, 
    this.initialDirection = CameraLensDirection.front
  });

  @override
  State<InAppCameraScreen> createState() => _InAppCameraScreenState();
}

class _InAppCameraScreenState extends State<InAppCameraScreen> {
  CameraController? _controller;
  List<CameraDescription> _cameras = [];
  bool _isRecording = false;
  int _selectedCameraIdx = 0;
  
  int _seconds = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _initCamera();
  }

  Future<void> _initCamera() async {
    _cameras = await availableCameras();
    if (_cameras.isNotEmpty) {
      _selectedCameraIdx = _cameras.indexWhere((c) => c.lensDirection == widget.initialDirection);
      if (_selectedCameraIdx == -1) _selectedCameraIdx = 0;
      await _setCamera(_selectedCameraIdx);
      _startRecording();
    }
  }

  Future<void> _setCamera(int idx) async {
    if (_controller != null) await _controller!.dispose();
    _controller = CameraController(
      _cameras[idx],
      ResolutionPreset.high,
      enableAudio: true,
    );
    try {
      await _controller!.initialize();
      if (mounted) setState(() {});
    } catch (e) {
      debugPrint('Camera error: $e');
    }
  }

  void _switchCamera() async {
    if (_cameras.length < 2) return;
    
    if (_isRecording) {
      _timer?.cancel();
      try {
        final file = await _controller!.stopVideoRecording();
        File(file.path).delete().catchError((_) {});
      } catch (_) {}
      setState(() { _isRecording = false; _seconds = 0; });
    }

    _selectedCameraIdx = (_selectedCameraIdx + 1) % _cameras.length;
    setState(() => _controller = null);
    
    await _setCamera(_selectedCameraIdx);
    await _startRecording();
  }

  Future<void> _startRecording() async {
    if (_controller == null || !_controller!.value.isInitialized) return;
    try {
      await _controller!.startVideoRecording();
      setState(() {
        _isRecording = true;
        _seconds = 0;
      });
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() => _seconds++);
      });
    } catch (e) {
      debugPrint('Start record error: $e');
    }
  }

  Future<void> _stopAndSend() async {
    if (_controller == null || !_controller!.value.isRecordingVideo) return;
    _timer?.cancel();
    try {
      final file = await _controller!.stopVideoRecording();
      setState(() => _isRecording = false);
      if (mounted) {
        Navigator.pop(context, File(file.path));
      }
    } catch (e) {
      debugPrint('Stop record error: $e');
      if (mounted) Navigator.pop(context, null);
    }
  }
  
  Future<void> _cancelRecording() async {
    // 1. Запоминаем ссылку на контроллер
    final ctrl = _controller;
    _timer?.cancel();

    // 2. Мгновенно закрываем экран для пользователя, предотвращая мерцание
    if (mounted) Navigator.pop(context, null);

    // 3. В фоне останавливаем запись и удаляем временный файл
    if (ctrl != null && ctrl.value.isRecordingVideo) {
      try {
        final file = await ctrl.stopVideoRecording();
        File(file.path).delete().catchError((_) {});
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller?.dispose();
    super.dispose();
  }
  
  String get _formattedTime {
    final m = (_seconds ~/ 60).toString().padLeft(2, '0');
    final s = (_seconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final isPortrait = MediaQuery.of(context).orientation == Orientation.portrait;
    
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Stack(
        children: [
          Positioned.fill(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 15, sigmaY: 15),
              child: Container(color: Colors.black.withValues(alpha: 0.6)),
            ),
          ),
          SafeArea(
            child: Column(
              children: [
                const SizedBox(height: 24),
                AnimatedOpacity(
                  opacity: _isRecording ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 300),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.white24)
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 10, height: 10,
                          decoration: const BoxDecoration(color: AppColors.red2, shape: BoxShape.circle),
                        ),
                        const SizedBox(width: 8),
                        Text(_formattedTime, style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold, fontFamily: 'monospace')),
                      ],
                    ),
                  ),
                ),
                
                const Spacer(),
                
                if (_controller != null && _controller!.value.isInitialized)
                  Flexible(
                    flex: 10,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(28),
                        child: AspectRatio(
                          aspectRatio: isPortrait 
                              ? 1 / _controller!.value.aspectRatio 
                              : _controller!.value.aspectRatio,
                          child: CameraPreview(_controller!),
                        ),
                      ),
                    ),
                  )
                else
                  const Center(child: CircularProgressIndicator(color: AppColors.green4)),

                const Spacer(),
                
                Padding(
                  padding: const EdgeInsets.only(bottom: 30, left: 32, right: 32),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      GestureDetector(
                        onTap: _cancelRecording,
                        child: Container(
                          width: 56, height: 56,
                          decoration: const BoxDecoration(color: AppColors.surface2, shape: BoxShape.circle),
                          child: const Icon(Icons.delete_outline_rounded, color: AppColors.red2, size: 28),
                        ),
                      ),
                      GestureDetector(
                        onTap: _stopAndSend,
                        child: Container(
                          width: 80, height: 80,
                          decoration: BoxDecoration(
                            color: AppColors.green4,
                            shape: BoxShape.circle,
                            boxShadow: [BoxShadow(color: AppColors.green4.withValues(alpha: 0.4), blurRadius: 15, spreadRadius: 2)],
                          ),
                          child: const Icon(Icons.send_rounded, color: Colors.white, size: 36),
                        ),
                      ),
                      GestureDetector(
                        onTap: _switchCamera,
                        child: Container(
                          width: 56, height: 56,
                          decoration: const BoxDecoration(color: AppColors.surface2, shape: BoxShape.circle),
                          child: const Icon(Icons.flip_camera_ios_rounded, color: Colors.white, size: 28),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}