import 'dart:io';
import 'dart:ui';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show Factory;
import 'package:flutter/gestures.dart';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_widget_from_html/flutter_widget_from_html.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:provider/provider.dart';

import '../models/message.dart';
import '../utils/theme.dart';
import '../utils/helpers.dart';
import '../utils/app_cache_manager.dart';
import '../utils/constants.dart';
import '../services/auth_service.dart';
import '../services/ws_service.dart';
import '../services/call_service.dart';
import '../services/media_sync_service.dart';
import '../services/chat_service.dart';
import '../main.dart' show pushCallScreenIfNeeded;
import 'audio_player_widget.dart';
import 'video_player_widget.dart';

// ============================================================================
//  КЭШИРОВАННЫЙ ПАРСЕР ТЕКСТА
// ============================================================================

enum ChunkType { markdown, html, embed }

class MessageChunk {
  final ChunkType type;
  final String content;
  final String? embedUrl;
  final double? embedHeight;
  final _EmbedKind? embedKind;

  MessageChunk(this.type, this.content, {this.embedUrl, this.embedHeight, this.embedKind});
}

// Глобальный LRU-кэш для парсинга сообщений (устраняет лаги при скроллинге!)
final Map<String, List<MessageChunk>> _chunkCache = {};
const int _maxCache = 300;

List<MessageChunk> _parseMessageText(String text, bool allowHtml) {
  final cacheKey = '${allowHtml}_$text';
  if (_chunkCache.containsKey(cacheKey)) {
    return _chunkCache[cacheKey]!;
  }

  final List<MessageChunk> result = [];

  // ИСПРАВЛЕНИЕ: Если у отправителя НЕТ прав на HTML —
  // не парсим iframe, YouTube и Telegram в интерактивные виджеты!
  // Отображаем сообщение строго как обычный текст/ссылки.
  if (!allowHtml) {
    result.add(MessageChunk(ChunkType.markdown, text));
    _chunkCache[cacheKey] = result;
    return result;
  }

  final RegExp embedRegExp = RegExp(
    r'(<iframe[\s\S]*?<\/iframe>)|(https?:\/\/(?:www\.)?(?:youtube\.com\/watch\?v=|youtu\.be\/|youtube\.com\/embed\/)[a-zA-Z0-9_-]{11}[^\s]*)|(https?:\/\/t\.me\/[a-zA-Z0-9_]+\/\d+[^\s]*)',
    caseSensitive: false,
  );

  final RegExp htmlExp = RegExp(
    r'<([a-zA-Z][a-zA-Z0-9]*)\b[^>]*>[\s\S]*?<\/\1>|<[a-zA-Z][a-zA-Z0-9]*\b[^>]*\/?>',
    caseSensitive: false,
  );

  void parseTextOrHtml(String str) {
    if (!allowHtml) {
      if (str.trim().isNotEmpty) result.add(MessageChunk(ChunkType.markdown, str));
      return;
    }
    
    final matches = htmlExp.allMatches(str);
    if (matches.isEmpty) {
      if (str.trim().isNotEmpty) result.add(MessageChunk(ChunkType.markdown, str));
      return;
    }

    int lastIdx = 0;
    for (final m in matches) {
      if (m.start > lastIdx) {
        final pre = str.substring(lastIdx, m.start);
        if (pre.trim().isNotEmpty) result.add(MessageChunk(ChunkType.markdown, pre));
      }
      result.add(MessageChunk(ChunkType.html, m.group(0)!));
      lastIdx = m.end;
    }
    if (lastIdx < str.length) {
      final post = str.substring(lastIdx);
      if (post.trim().isNotEmpty) result.add(MessageChunk(ChunkType.markdown, post));
    }
  }

  final embedMatches = embedRegExp.allMatches(text);
  if (embedMatches.isEmpty) {
    parseTextOrHtml(text);
  } else {
    int lastIndex = 0;
    for (final match in embedMatches) {
      if (match.start > lastIndex) {
        parseTextOrHtml(text.substring(lastIndex, match.start));
      }
      
      final matchedString = match.group(0)!;
      String url = '';
      double height = 220;
      _EmbedKind? kind;

      if (match.group(1) != null) {
        final srcMatch = RegExp(r'src=["\u0027]([^"\u0027]+)["\u0027]').firstMatch(matchedString);
        url = srcMatch?.group(1)?.replaceAll('&amp;', '&') ?? '';
        final hMatch = RegExp(r'height=["\u0027]?(\d+)').firstMatch(matchedString);
        height = double.tryParse(hMatch?.group(1) ?? '250') ?? 250;
        kind = _EmbedKind.other;
      } else if (match.group(2) != null) {
        url = matchedString;
        height = 202;
        kind = _EmbedKind.youtube;
      } else if (match.group(3) != null) {
        url = matchedString;
        height = 500;
        kind = _EmbedKind.telegram;
      }
      
      if (url.isNotEmpty) {
        result.add(MessageChunk(ChunkType.embed, matchedString, embedUrl: url, embedHeight: height, embedKind: kind));
      }
      lastIndex = match.end;
    }
    if (lastIndex < text.length) {
      parseTextOrHtml(text.substring(lastIndex));
    }
  }

  _chunkCache[cacheKey] = result;
  if (_chunkCache.length > _maxCache) {
    _chunkCache.remove(_chunkCache.keys.first);
  }
  return result;
}

// ============================================================================
//  EMBEDS (YouTube / Telegram / OpenStreetMap / произвольный <iframe>)
// ============================================================================

enum _EmbedKind { youtube, telegram, other }

class CustomEmbedWebView extends StatefulWidget {
  final String url;
  final double initialHeight;
  final double? aspectRatio;

  const CustomEmbedWebView({
    super.key,
    required this.url,
    this.initialHeight = 220,
    this.aspectRatio,
  });

  @override
  State<CustomEmbedWebView> createState() => _CustomEmbedWebViewState();
}

class _CustomEmbedWebViewState extends State<CustomEmbedWebView> {
  // ИСПРАВЛЕНИЕ: Глобальный кэш контроллеров WebViews. Предотвращает перезагрузку 
  // iframe (моргание) при добавлении новых сообщений снизу чата.
  static final Map<String, WebViewController> _controllerCache = {};
  static final Map<String, double> _aspectRatioCache = {};
  static const int _maxCacheSize = 15;

  static const String _userAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 9 Pro) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/128.0.0.0 Mobile Safari/537.36';

  static const String _heightChannel = 'ArturHeight';

  static const List<String> _allowedHosts = <String>[
    't.me',
    'telegram.me',
    'telegram.org',
    'youtube.com',
    'youtube-nocookie.com',
    'youtu.be',
    'ytimg.com',
    'gstatic.com',
    'openstreetmap.org',
  ];

  static final Set<Factory<OneSequenceGestureRecognizer>> _gesturesEager =
      <Factory<OneSequenceGestureRecognizer>>{
    Factory<EagerGestureRecognizer>(() => EagerGestureRecognizer()),
  };
  
  static final Set<Factory<OneSequenceGestureRecognizer>> _gesturesYouTube =
      <Factory<OneSequenceGestureRecognizer>>{
    Factory<TapGestureRecognizer>(() => TapGestureRecognizer()),
    Factory<HorizontalDragGestureRecognizer>(() => HorizontalDragGestureRecognizer()),
  };
  
  static final Set<Factory<OneSequenceGestureRecognizer>> _gesturesTelegram =
      <Factory<OneSequenceGestureRecognizer>>{
    Factory<TapGestureRecognizer>(() => TapGestureRecognizer()),
  };

  WebViewController? _controller;
  late _EmbedKind _kind;
  late String _targetUrl;
  String _targetHost = '';
  String _youtubeId = '';

  bool _activated = false;
  bool _loading = true;
  bool _failed = false;
  
  double? _dynamicAspectRatio;
  int _sizeUpdates = 0;

  @override
  void initState() {
    super.initState();
    _targetUrl = widget.url;

    final String lower = widget.url.toLowerCase();
    if (lower.contains('youtube.com') ||
        lower.contains('youtube-nocookie.com') ||
        lower.contains('youtu.be')) {
      _kind = _EmbedKind.youtube;
    } else if (lower.contains('t.me')) {
      _kind = _EmbedKind.telegram;
    } else {
      _kind = _EmbedKind.other;
    }

    if (_kind == _EmbedKind.youtube) {
      final m = RegExp(r'(?:embed\/|v=|youtu\.be\/)([a-zA-Z0-9_-]{11})').firstMatch(widget.url);
      _youtubeId = m?.group(1) ?? '';
      if (_youtubeId.isNotEmpty) {
        _targetUrl = 'https://www.youtube-nocookie.com/embed/$_youtubeId?enablejsapi=1&rel=0&playsinline=1&origin=${AppConstants.baseUrl}';
      }
    }

    _targetHost = Uri.tryParse(_targetUrl)?.host.toLowerCase() ?? '';

    // ИСПРАВЛЕНИЕ: Берем готовый iframe из кэша, если он там есть
    if (_controllerCache.containsKey(_targetUrl)) {
      _controller = _controllerCache[_targetUrl];
      if (_aspectRatioCache.containsKey(_targetUrl)) {
        _dynamicAspectRatio = _aspectRatioCache[_targetUrl];
      }
      _activated = true;
      _loading = false;
      _failed = false;
    } else {
      Future.delayed(const Duration(milliseconds: 350), () {
        if (mounted) _activate();
      });
    }
  }

  @override
  void dispose() {
    // ИСПРАВЛЕНИЕ: Уничтожаем iframe только если его вытеснили из кэша
    if (!_controllerCache.containsValue(_controller)) {
      final c = _controller;
      if (c != null) {
        try { c.loadRequest(Uri.parse('about:blank')); } catch (_) {}
      }
    }
    super.dispose();
  }

  bool _isAllowedHost(String host) {
    final h = host.toLowerCase();
    if (h.isEmpty) return false;
    if (_targetHost.isNotEmpty && (h == _targetHost || h.endsWith('.$_targetHost'))) return true;
    for (final allowed in _allowedHosts) {
      if (h == allowed || h.endsWith('.$allowed')) return true;
    }
    return false;
  }

  void _activate() {
    if (_activated) return;
    setState(() {
      _activated = true;
      _loading = true;
      _failed = false;
    });

    try {
      final controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(const Color(0x00000000))
        ..setUserAgent(_userAgent)
        ..enableZoom(false)
        ..addJavaScriptChannel(
          _heightChannel,
          onMessageReceived: (JavaScriptMessage message) => _onHeightMessage(message.message),
        )
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageStarted: (String url) {
              if (!mounted) return;
              if (!_loading || _failed) setState(() { _loading = true; _failed = false; });
            },
            onPageFinished: (String url) {
              if (!mounted) return;
              if (_loading) setState(() => _loading = false);
              _injectHeightReporter();
            },
            onWebResourceError: (WebResourceError error) {
              if (error.isForMainFrame == true && mounted) setState(() { _failed = true; _loading = false; });
            },
            onNavigationRequest: (NavigationRequest request) {
              if (!request.isMainFrame) return NavigationDecision.navigate;
              final uri = Uri.tryParse(request.url);
              if (uri == null) return NavigationDecision.prevent;

              final scheme = uri.scheme.toLowerCase();
              if (scheme == 'about' || scheme == 'data' || scheme == 'blob') return NavigationDecision.navigate;
              if ((scheme == 'http' || scheme == 'https') && _isAllowedHost(uri.host)) return NavigationDecision.navigate;

              launchUrl(uri, mode: LaunchMode.externalApplication).catchError((_) => false);
              return NavigationDecision.prevent;
            },
          ),
        );

      _controller = controller;
      
      // ИСПРАВЛЕНИЕ: Добавляем в кэш и чистим старые
      _controllerCache[_targetUrl] = controller;
      if (_controllerCache.length > _maxCacheSize) {
        final oldKey = _controllerCache.keys.first;
        final oldCtrl = _controllerCache.remove(oldKey);
        _aspectRatioCache.remove(oldKey);
        try { oldCtrl?.loadRequest(Uri.parse('about:blank')); } catch (_) {}
      }

      controller.loadRequest(Uri.parse(_targetUrl), headers: <String, String>{'Referer': AppConstants.baseUrl});
    } catch (_) {
      setState(() { _failed = true; _loading = false; });
    }
  }

  void _injectHeightReporter() {
    final c = _controller;
    if (c == null) return;
    const String js = '''
(function () {
  if (window.__arturHeight) return;
  window.__arturHeight = true;
  var last = '';
  function send() {
    try {
      var b = document.body;
      if (!b) return;
      var h = Math.ceil(b.getBoundingClientRect().height);
      var w = Math.ceil(b.getBoundingClientRect().width);
      if (w === 0) w = window.innerWidth;
      if (h > 0 && w > 0) {
        var current = w + ',' + h;
        if (current !== last) { last = current; $_heightChannel.postMessage(current); }
      }
    } catch (e) {}
  }
  send();
  if (window.ResizeObserver && document.body) new ResizeObserver(send).observe(document.body);
  window.addEventListener('load', send);
  setTimeout(send, 400);
  setTimeout(send, 1200);
})();
''';
    try { c.runJavaScript(js); } catch (_) {}
  }

  void _onHeightMessage(String raw) {
    if (!mounted || _kind == _EmbedKind.youtube) return; 

    final parts = raw.split(',');
    if (parts.length == 2) {
      final w = double.tryParse(parts[0]);
      final h = double.tryParse(parts[1]);
      if (w != null && h != null && h > 0) {
        if (_sizeUpdates >= 40) return;
        final targetRatio = w / h;
        final currentRatio = _dynamicAspectRatio ?? widget.aspectRatio ?? (w / widget.initialHeight);
        if ((targetRatio - currentRatio).abs() > 0.02) {
          _sizeUpdates++;
          _aspectRatioCache[_targetUrl] = targetRatio; // ИСПРАВЛЕНИЕ: Сохраняем высоту
          setState(() => _dynamicAspectRatio = targetRatio);
        }
      }
    }
  }

  void _reload() {
    final c = _controller;
    if (c == null) return;
    setState(() { _failed = false; _loading = true; });
    try { c.loadRequest(Uri.parse(_targetUrl), headers: <String, String>{'Referer': AppConstants.baseUrl}); } catch (_) {}
  }

  void _openExternal() {
    final uri = Uri.tryParse(widget.url);
    if (uri == null) return;
    launchUrl(uri, mode: LaunchMode.externalApplication).catchError((_) => false);
  }

  Set<Factory<OneSequenceGestureRecognizer>> get _gestures {
    switch (_kind) {
      case _EmbedKind.youtube: return _gesturesYouTube;
      case _EmbedKind.telegram: return _gesturesTelegram;
      case _EmbedKind.other: return _gesturesEager;
    }
  }

  Widget _buildFacade() {
    if (_kind == _EmbedKind.youtube) {
      final String thumb = 'https://img.youtube.com/vi/$_youtubeId/hqdefault.jpg';
      return Container(
        width: double.infinity,
        color: const Color(0xFF0F172A),
        child: Stack(
          fit: StackFit.expand,
          children: [
            CachedNetworkImage(
              imageUrl: thumb, fit: BoxFit.cover,
              fadeInDuration: const Duration(milliseconds: 120),
              placeholder: (_, __) => const ColoredBox(color: Color(0xFF0F172A)),
              errorWidget: (_, __, ___) => const ColoredBox(color: Color(0xFF0F172A)),
            ),
            const ColoredBox(color: Color(0x66000000)),
            const Center(child: CircularProgressIndicator(color: AppColors.green4, strokeWidth: 3)),
          ],
        ),
      );
    } else if (_kind == _EmbedKind.telegram) {
      return Container(
        width: double.infinity, color: const Color(0xFF17212B),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(padding: const EdgeInsets.all(16), decoration: const BoxDecoration(color: Color(0xFF2AABEE), shape: BoxShape.circle), child: const Icon(Icons.telegram, color: Colors.white, size: 48)),
            const SizedBox(height: 16),
            const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(color: Colors.white70, strokeWidth: 2.5)),
          ],
        ),
      );
    } else {
      return Container(
        width: double.infinity, color: const Color(0xFF0F172A),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: const [
            Icon(Icons.public, color: AppColors.txt3, size: 40),
            SizedBox(height: 16),
            SizedBox(width: 24, height: 24, child: CircularProgressIndicator(color: AppColors.txt3, strokeWidth: 2.5)),
          ],
        ),
      );
    }
  }

  Widget _buildError() {
    return Container(
      width: double.infinity, color: const Color(0xFF0F172A), alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline_rounded, color: AppColors.txt3, size: 28),
          const SizedBox(height: 12),
          const Padding(padding: EdgeInsets.symmetric(horizontal: 16), child: Text('Невозможно подключиться к сайту', style: TextStyle(color: AppColors.txt2, fontSize: 13), textAlign: TextAlign.center)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, children: [
            TextButton(onPressed: _reload, child: const Text('Обновить')),
            TextButton(onPressed: _openExternal, child: const Text('Открыть')),
          ]),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget content;
    if (!_activated) {
      content = _buildFacade();
    } else if (_failed || _controller == null) {
      content = _buildError();
    } else {
      content = Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(color: Color(0xFF0F172A)),
          WebViewWidget(controller: _controller!, gestureRecognizers: _gestures),
          if (_loading) const Center(child: SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5, color: AppColors.green4))),
        ],
      );
    }

    if (_kind == _EmbedKind.youtube) {
      return AspectRatio(aspectRatio: 16 / 9, child: content);
    }

    if (_dynamicAspectRatio != null) {
      return AspectRatio(aspectRatio: _dynamicAspectRatio!, child: content);
    }

    return SizedBox(height: widget.initialHeight, width: double.infinity, child: content);
  }
}

// ============================================================================
//  MESSAGE BUBBLE
// ============================================================================

class MessageBubble extends StatelessWidget {
  final Message message;
  final bool isMe;
  final bool canHtml;
  final Message? replyMsg;
  final bool isSelected;
  final bool isHighlighted;
  final VoidCallback? onReply;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;
  final void Function(String url)? onCancelMedia;
  final void Function(int id)? onReplyTap;
  final void Function(Message msg, String? specificUrl)? onMediaTap;
  final String meUsername;
  final String baseUrl;
  final double maxWidth;

  const MessageBubble({
    super.key,
    required this.message,
    required this.isMe,
    this.canHtml = false,
    this.replyMsg,
    this.isSelected = false,
    this.isHighlighted = false,
    this.onReply,
    this.onEdit,
    this.onDelete,
    this.onCancelMedia,
    this.onReplyTap,
    this.onMediaTap,
    this.meUsername = '',
    this.baseUrl = '',
    required this.maxWidth,
  });

  @override
  Widget build(BuildContext context) {
    if (message.isDeleted) return _buildDeleted();

    Widget innerBubble = _buildBubble(context);

    Widget bubble = Container(
      constraints: BoxConstraints(maxWidth: maxWidth),
      margin: EdgeInsets.only(top: 4, bottom: 4, left: isMe ? 64 : 0, right: isMe ? 0 : 64),
      child: isHighlighted 
        ? TweenAnimationBuilder<double>(
            key: ValueKey('hl_inner_${message.id}'),
            tween: Tween<double>(begin: 1.0, end: 0.0),
            duration: const Duration(seconds: 4),
            curve: Curves.easeOutCubic,
            builder: (context, value, child) {
              return Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(16),
                    topRight: const Radius.circular(16),
                    bottomLeft: Radius.circular(isMe ? 16 : 4),
                    bottomRight: Radius.circular(isMe ? 4 : 16)
                  ),
                  boxShadow: [
                    BoxShadow(color: AppColors.green5.withValues(alpha: 0.6 * value), blurRadius: 25 * value, spreadRadius: 4 * value),
                    BoxShadow(color: AppColors.blue.withValues(alpha: 0.3 * value), blurRadius: 15 * value, spreadRadius: -2 * value)
                  ],
                ),
                child: child,
              );
            },
            child: innerBubble,
          )
        : innerBubble,
    );

    if (isSelected) {
      return Container(
        color: AppColors.green4.withValues(alpha: 0.15),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        child: Align(alignment: isMe ? Alignment.centerRight : Alignment.centerLeft, child: bubble),
      );
    }

    if (isHighlighted) {
      return TweenAnimationBuilder<double>(
        key: ValueKey('hl_bg_${message.id}'),
        tween: Tween<double>(begin: 1.0, end: 0.0),
        duration: const Duration(seconds: 4),
        curve: Curves.easeOutCubic,
        builder: (context, value, child) {
          return Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 8),
            decoration: BoxDecoration(color: AppColors.green4.withValues(alpha: 0.12 * value)),
            child: Align(alignment: isMe ? Alignment.centerRight : Alignment.centerLeft, child: child),
          );
        },
        child: bubble,
      );
    }

    return Align(
      alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
      child: Padding(padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 8), child: bubble),
    );
  }

  Widget _buildDeleted() => Align(
    alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
    child: Container(
      margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(16)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: const [
          Icon(Icons.block, color: AppColors.txt3, size: 16),
          SizedBox(width: 8),
          Text('Сообщение удалено', style: TextStyle(color: AppColors.txt3, fontSize: 14, fontStyle: FontStyle.italic))
        ]
      )
    )
  );

  bool _isEmbedMsg(Message m) {
    if (!canHtml || m.text.isEmpty || m.hasMedia) return false;
    final chunks = _parseMessageText(m.text, canHtml);
    return chunks.length == 1 && chunks.first.type == ChunkType.embed;
  }

  Widget _buildBubble(BuildContext context) {
    final bool isSingleMedia = message.hasMedia && (message.isImage || message.isVideo) && !message.mediaUrl.contains('|');
    final bool isEmbed = _isEmbedMsg(message);

    if (isEmbed) {
      return Container(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: double.infinity,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                boxShadow: [
                  BoxShadow(color: Colors.black.withValues(alpha: 0.45), blurRadius: 18, offset: const Offset(0, 6)),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: _buildTextContent(),
              ),
            ),
            Container(
              margin: const EdgeInsets.only(top: 4),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: const Color(0xFF0F172A).withValues(alpha: 0.75),
                borderRadius: BorderRadius.circular(8),
              ),
              child: _buildMeta(),
            ),
          ],
        ),
      );
    }
    
    Widget content = Column(
      crossAxisAlignment: isSingleMedia ? CrossAxisAlignment.stretch : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (replyMsg != null)
          isSingleMedia ? Row(children: [Expanded(child: _buildReplyPreview(context))]) : _buildReplyPreview(context),
        if (message.hasMedia) _buildMedia(context),
        if (message.text.isNotEmpty && message.mediaType != 'call')
          isSingleMedia ? Row(children: [Expanded(child: _buildTextContent())]) : _buildTextContent(),
        const SizedBox(height: 2),
        isSingleMedia ? Align(alignment: Alignment.centerRight, child: _buildMeta()) : _buildMeta(),
      ],
    );

    if (isSingleMedia) {
      content = IntrinsicWidth(child: content);
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: isMe ? null : AppColors.bubbleIn,
        gradient: isMe ? AppColors.bubbleOutGradient : null,
        border: Border.all(
          color: isMe 
              ? AppColors.green4.withValues(alpha: 0.24) 
              : Colors.white.withValues(alpha: 0.08),
          width: 1.0,
        ),
        borderRadius: BorderRadius.only(
          topLeft: const Radius.circular(20),
          topRight: const Radius.circular(20),
          bottomLeft: Radius.circular(isMe ? 20 : 6),
          bottomRight: Radius.circular(isMe ? 6 : 20)
        ),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.35), blurRadius: 8, offset: const Offset(0, 2))],
      ),
      child: content,
    );
  }

  Widget _buildTextContent() {
    final text = message.text.trim();
    if (text.isEmpty) return const SizedBox.shrink();

    final chunks = _parseMessageText(text, canHtml);
    if (chunks.isEmpty) return const SizedBox.shrink();

    final List<Widget> children = [];
    for (final chunk in chunks) {
      if (chunk.type == ChunkType.markdown) {
        children.add(_renderMarkdown(chunk.content));
      } else if (chunk.type == ChunkType.html) {
        children.add(_renderHtml(chunk.content));
      } else if (chunk.type == ChunkType.embed) {
        children.add(Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: _renderEmbedBlock(chunk),
        ));
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }

  Widget _renderMarkdown(String text) {
    String processedText = _autoLink(text);
    return MarkdownBody(
      data: processedText, selectable: true,
      styleSheet: MarkdownStyleSheet(
        p: const TextStyle(color: AppColors.txt, fontSize: 15, height: 1.3),
        code: const TextStyle(color: AppColors.green4, fontSize: 13, fontFamily: 'monospace'),
        a: const TextStyle(color: AppColors.blue, decoration: TextDecoration.underline),
      ),
      onTapLink: (text, href, title) async {
        if (href != null) {
          final uri = Uri.parse(href);
          try { await launchUrl(uri, mode: LaunchMode.externalApplication); } catch (_) {}
        }
      },
    );
  }

  Widget _renderHtml(String text) {
    return HtmlWidget(
      text,
      textStyle: const TextStyle(color: AppColors.txt, fontSize: 15, height: 1.3),
      customStylesBuilder: (element) {
        if (element.localName == 'a') return {'color': '#53BDEB', 'text-decoration': 'underline'};
        if (element.localName == 'code') return {'color': '#EA580C', 'font-family': 'monospace', 'font-size': '13px'};
        return null;
      },
      onTapUrl: (url) async {
        final uri = Uri.parse(url);
        try { await launchUrl(uri, mode: LaunchMode.externalApplication); } catch (_) {}
        return true;
      },
    );
  }

  Widget _renderEmbedBlock(MessageChunk chunk) {
    Widget? actionButton;
    String url = chunk.embedUrl!;
    
    if (chunk.embedKind == _EmbedKind.youtube) {
      final ytIdMatch = RegExp(r'(?:v=|youtu\.be\/|embed\/)([a-zA-Z0-9_-]{11})').firstMatch(url);
      if (ytIdMatch != null) {
        final ytUrl = 'https://www.youtube.com/watch?v=${ytIdMatch.group(1)}';
        actionButton = _buildLinkButton(ytUrl, 'Смотреть на YouTube', const Color(0xFFCC0000));
      }
    } else if (chunk.embedKind == _EmbedKind.telegram) {
      final tgPathMatch = RegExp(r't\.me\/([a-zA-Z0-9_]+\/\d+)').firstMatch(url);
      if (tgPathMatch != null) {
        final tgUrl = 'https://t.me/${tgPathMatch.group(1)}';
        actionButton = _buildLinkButton(tgUrl, 'Продолжить в Telegram', const Color(0xFF2AABEE));
        
        if (!url.contains('dark=1')) url += '${url.contains('?') ? '&' : '?'}dark=1';
        if (!url.contains('userpic=')) url += '&userpic=0';
        if (!url.contains('embed=1')) url += '&embed=1';
      }
    }

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border2),
        color: const Color(0xFF0B141A),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.vertical(
              top: const Radius.circular(11),
              bottom: actionButton != null ? Radius.zero : const Radius.circular(11),
            ),
            child: CustomEmbedWebView(url: url, initialHeight: chunk.embedHeight!),
          ),
          if (actionButton != null) actionButton,
        ],
      ),
    );
  }

  Widget _buildLinkButton(String url, String text, Color bgColor) {
    return Material(
      color: bgColor,
      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(11)),
      child: InkWell(
        onTap: () async {
          final uri = Uri.parse(url);
          try { await launchUrl(uri, mode: LaunchMode.externalApplication); } catch (_) {}
        },
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(11)),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
          ),
        ),
      ),
    );
  }

  String _autoLink(String text) {
    final urlExp = RegExp(
      r'(?<![a-zA-Z0-9\-./@])'                 
      r'((?:[a-zA-Z0-9](?:[a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?\.)+' 
      r'[a-zA-Z]{2,24})'                        
      r'(?:/[a-zA-Z0-9_./?%&=#~+-]*)?'          
    );
    const fileExtensions = {
      'txt', 'doc', 'docx', 'pdf', 'xls', 'xlsx', 'ppt', 'pptx', 'zip', 'rar', '7z',
      'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'svg', 'heic',
      'mp3', 'mp4', 'wav', 'ogg', 'm4a', 'aac', 'mov', 'avi', 'mkv', 'webm',
      'apk', 'exe', 'dmg', 'iso', 'json', 'xml', 'csv', 'log',
    };
    final phoneExp = RegExp(r'(?<![\d/])(\+?[78][\s-]?\(?\d{3}\)?[\s-]?\d{3}[\s-]?\d{2}[\s-]?\d{2})(?!\d)');

    return text.splitMapJoin(
      RegExp(r'\[.*?\]\(.*?\)'), 
      onMatch: (m) => m.group(0)!,
      onNonMatch: (n) {
        var s = n;
        s = s.replaceAllMapped(urlExp, (match) {
          final url = match.group(0)!;
          if (url.startsWith('http')) return url; 
          final domainOnly = match.group(1) ?? url;
          final lastLabel = domainOnly.split('.').last.toLowerCase();
          if (fileExtensions.contains(lastLabel)) return url; 
          return '[$url](https://$url)';
        });
        s = s.replaceAllMapped(phoneExp, (match) {
          final phone = match.group(0)!;
          final cleanPhone = phone.replaceAll(RegExp(r'[^\d+]'), '');
          return '[$phone](tel:$cleanPhone)';
        });
        return s;
      }
    );
  }

  Widget _buildReplyPreview(BuildContext context) {
    final msg = replyMsg!;
    final urls = msg.mediaUrl.split('|');
    final types = msg.mediaType.split('|');
    final isAlbum = urls.length > 1;

    final firstUrl = urls.isNotEmpty ? urls.first.replaceAll('?compress=true', '') : '';
    final firstType = types.isNotEmpty ? types.first : '';

    final bool isFirstImg = firstType.startsWith('image/') || msg.isImage;
    final bool isFirstVid = firstType.startsWith('video/') || msg.isVideo;
    final bool hasMediaThumb = isFirstImg || isFirstVid;

    final bool isReplyLocal = msg.isPending && !firstUrl.startsWith('/media/') && !firstUrl.startsWith('http');
    final thumbUrl = firstUrl.startsWith('/') && !isReplyLocal ? '$baseUrl$firstUrl' : firstUrl;

        String replyText = msg.text;
    if (msg.mediaType == 'call') {
      replyText = '☎ Звонок';
    } else if (replyText.isEmpty) {
      if (isAlbum) replyText = 'Альбом (${urls.length})';
      else if (msg.isImage) replyText = 'Фотография';
      else if (msg.isVideo) replyText = 'Видео';
      else if (msg.isAudio) replyText = 'Голосовое';
      else replyText = 'Файл';
    }

    return GestureDetector(
      onTap: () => onReplyTap?.call(msg.id),
      child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.2),
          borderRadius: BorderRadius.circular(8),
          border: const Border(left: BorderSide(color: AppColors.green4, width: 4))
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isMe && msg.sender == meUsername ? 'Вы' : msg.sender,
                    style: const TextStyle(color: AppColors.green4, fontSize: 13, fontWeight: FontWeight.bold)
                  ),
                  const SizedBox(height: 2),
                  Text(
                    replyText,
                    style: const TextStyle(color: AppColors.txt2, fontSize: 14),
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1
                  ),
                ],
              ),
            ),
            if (hasMediaThumb && firstUrl.isNotEmpty) ...[
              const SizedBox(width: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: SizedBox(
                  width: 40,
                  height: 40,
                  child: isFirstImg
                    ? (isReplyLocal 
                        ? Image.file(File(firstUrl), fit: BoxFit.cover, errorBuilder: (c,e,s)=>const Icon(Icons.image, size: 20))
                        : CachedNetworkImage(imageUrl: thumbUrl, fit: BoxFit.cover, errorWidget: (c,u,e)=>const Icon(Icons.image, size: 20)))
                    : Container(color: Colors.black, child: const Icon(Icons.videocam, color: Colors.white, size: 20)),
                ),
              )
            ]
          ],
        ),
      ),
    );
  }

  Widget _buildMedia(BuildContext context) {
    String getSafeFileName(String path, bool isLocal) {
      final name = path.split('/').last;
      if (isLocal) return name; 
      try {
        return Uri.decodeComponent(name);
      } catch (_) {
        return name;
      }
    }

    if (message.mediaType == 'call') {
      Map<String, dynamic> stats = {};
      try { stats = jsonDecode(message.text); } catch (_) {}
      int dur = stats['dur'] ?? 0;
      bool isVideo = stats['video'] == true;
      String m = (dur ~/ 60).toString().padLeft(2, '0');
      String s = (dur % 60).toString().padLeft(2, '0');
      
      bool missed = dur == 0;
      Color cardColor = isMe ? Colors.black.withValues(alpha: 0.24) : Colors.white.withValues(alpha: 0.05);
      Color iconColor = missed ? const Color(0xFFFF5A5F) : (isMe ? Colors.white : AppColors.green5);
      
      String connType = stats['type'] ?? 'P2P';
      String localIp = stats['local_ip'] ?? '';
      String remoteIp = stats['remote_ip'] ?? '';
      String? callerAudio = stats['caller_audio'];
      String? targetAudio = stats['target_audio'];
      
      String ipDisplay = remoteIp;
      if (localIp.isNotEmpty && remoteIp.isNotEmpty) {
        ipDisplay = '$localIp ↔ $remoteIp';
      }
      if (ipDisplay.isEmpty) ipDisplay = '...';
      
      return GestureDetector(
        onTap: () async {
          final callService = context.read<CallService>();
          if (callService.status != CallStatus.idle) {
            showSnackBar(context, 'Завершите текущий звонок', isError: true);
            return;
          }
          final auth = context.read<AuthService>();
          final ws = context.read<WsService>();
          if (auth.token != null && ws.connected) {
            final target = isMe ? message.receiver : message.sender;
            await callService.startCall(
              token: auth.token!,
              contactUsername: target,
              video: isVideo,
              wsSend: ws.send
            );
            if (callService.status != CallStatus.idle) {
              pushCallScreenIfNeeded();
            }
          }
        },
        child: Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 6),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: cardColor,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white.withValues(alpha: 0.12))
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(color: (missed ? const Color(0xFFFF5A5F) : Colors.white).withValues(alpha: 0.20), shape: BoxShape.circle),
                    child: Icon(isVideo ? Icons.videocam_rounded : Icons.phone_rounded, color: iconColor, size: 24)
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          missed ? (isMe ? 'Не удалось подключиться' : 'Пропущенный звонок') : 'Звонок завершен',
                          style: TextStyle(color: isMe ? Colors.white : AppColors.txt, fontWeight: FontWeight.w700, fontSize: 14.5)
                        ),
                        if (!missed) Text('Длительность: $m:$s', style: TextStyle(color: isMe ? AppColors.onOutSoft : AppColors.txt2, fontSize: 12.5)),
                        Text('$connType соединение ($ipDisplay)', style: TextStyle(color: isMe ? AppColors.onOutFaint : AppColors.txt3, fontSize: 10.5)),
                      ]
                    ),
                  )
                ]
              ),
              if (callerAudio != null || targetAudio != null)
                GestureDetector(
                  onTap: () {}, // Перехватываем клик, чтобы не запустить звонок при взаимодействии со слайдером
                  child: DualAudioPlayerWidget(
                    callerName: isMe ? 'Вы' : message.sender,
                    targetName: isMe ? message.receiver : 'Вы',
                    callerAudioUrl: callerAudio != null ? (callerAudio.startsWith('/') ? '$baseUrl$callerAudio' : callerAudio) : null,
                    targetAudioUrl: targetAudio != null ? (targetAudio.startsWith('/') ? '$baseUrl$targetAudio' : targetAudio) : null,
                    durationSec: dur,
                  ),
                ),
            ],
          )
        )
      );
    }

    final actualUrl = context.watch<ChatService>().updatedPendingUrls[message.id] ?? message.mediaUrl;
    final isAlbum = actualUrl.contains('|');

    if (isAlbum) {
      final urls = actualUrl.split('|');
      final types = message.mediaType.split('|');
      
      List<Map<String, dynamic>> galleryData = [];
      List<Widget> listItems = [];

      final mediaSync = context.watch<MediaSyncService>();

      for (int i = 0; i < urls.length; i++) {
        final u = urls[i];
        final t = i < types.length ? types[i] : '';
        final isImg = t.startsWith('image/');
        final isVid = t.startsWith('video/');
        final isAud = t.startsWith('audio/');
        
        final isLocal = message.isPending && !u.startsWith('/media/') && !u.startsWith('http');
        
        final originalUrls = message.mediaUrl.split('|');
        final originalU = i < originalUrls.length ? originalUrls[i] : u;
        final cleanOriginalU = originalU.replaceAll('?compress=true', '');
        
        final fullUrl = u.startsWith('/') && !isLocal ? '$baseUrl$u' : u;

        if (isImg || isVid) {
          double? fileProgress;
          bool isCompressingFile = false;
          
          if (message.isPending) {
             final compProg = mediaSync.fileCompressionProgresses[cleanOriginalU];
             final upProg = mediaSync.fileUploadProgresses[u] ?? mediaSync.fileUploadProgresses[cleanOriginalU];

             if (compProg != null || (originalU.endsWith('?compress=true') && upProg == null)) {
               isCompressingFile = true;
               fileProgress = compProg;
             } else {
               fileProgress = upProg;
             }
          }

          galleryData.add({
             'u': u,
             'originalU': originalU,
             'cleanOriginalU': cleanOriginalU,
             'fullUrl': fullUrl,
             'isImg': isImg,
             'isLocal': isLocal,
             'isCompressingFile': isCompressingFile,
             'fileProgress': fileProgress,
          });
        } else {
          Widget itemWidget;
          if (isAud) {
            itemWidget = Padding(padding: const EdgeInsets.only(bottom: 8), child: AudioPlayerWidget(url: fullUrl));
          } else {
            String fileName = getSafeFileName(u, isLocal);
            itemWidget = GestureDetector(
              onTap: () async { if (!isLocal) { final uri = Uri.parse(fullUrl); try { await launchUrl(uri, mode: LaunchMode.externalApplication); } catch (_) {} } },
              child: Container(
                width: double.infinity, margin: const EdgeInsets.only(bottom: 8), padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.25), borderRadius: BorderRadius.circular(8)),
                child: Row(children: [const Icon(Icons.insert_drive_file_rounded, color: AppColors.txt2, size: 28), const SizedBox(width: 12), Expanded(child: Text(fileName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white)))])
              )
            );
          }

          if (message.isPending) {
            final uploadProgress = mediaSync.fileUploadProgresses[u] ?? mediaSync.fileUploadProgresses[cleanOriginalU];
            final isDone = mediaSync.completedFiles.contains(u) || mediaSync.completedFiles.contains(cleanOriginalU);
            
            itemWidget = Stack(
              alignment: Alignment.center,
              children: [
                Opacity(opacity: isDone ? 1.0 : 0.6, child: itemWidget),
                if (!isDone)
                  Positioned.fill(
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(isAud ? 24 : 8)),
                    )
                  ),
                if (!isDone)
                  GestureDetector(
                    onTap: () {
                      if (onCancelMedia != null) onCancelMedia!(originalU);
                      else if (onDelete != null) onDelete!();
                    },
                    child: Container(
                      width: 44, height: 44,
                      margin: const EdgeInsets.only(bottom: 8),
                      decoration: const BoxDecoration(color: Colors.black54, shape: BoxShape.circle),
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          CircularProgressIndicator(value: (uploadProgress != null && uploadProgress > 0) ? uploadProgress : null, color: AppColors.green4, strokeWidth: 3),
                          const Icon(Icons.close_rounded, color: Colors.white, size: 20),
                        ],
                      ),
                    ),
                  ),
              ],
            );
          }
          listItems.add(itemWidget);
        }
      }

      return ListenableBuilder(
        listenable: MediaLayoutCache.instance,
        builder: (context, child) {
          List<Widget> rowsWidgets = [];
          List<Map<String, dynamic>> currentRow = [];
          double currentRatioSum = 0;

          for (int i = 0; i < galleryData.length; i++) {
            final item = galleryData[i];
            final ratio = MediaLayoutCache.instance.getRatio(item['fullUrl']) ?? 1.0;
            
            currentRow.add({...item, 'ratio': ratio});
            currentRatioSum += ratio;

            double estimatedH = (maxWidth - (currentRow.length - 1) * 4.0) / currentRatioSum;

            if (estimatedH <= 200 || currentRow.length >= 3 || i == galleryData.length - 1) {
               List<Widget> rowChildren = [];
               for (int j = 0; j < currentRow.length; j++) {
                 final rowItem = currentRow[j];
                 
                 Widget mediaContent = rowItem['isImg'] 
                    ? (rowItem['isLocal'] 
                        ? Image.file(File(rowItem['cleanOriginalU']), fit: BoxFit.cover) 
                        : CachedNetworkImage(
                            imageUrl: rowItem['fullUrl'], fit: BoxFit.cover, memCacheWidth: 600,
                            imageBuilder: (context, imageProvider) {
                              imageProvider.resolve(const ImageConfiguration()).addListener(
                                ImageStreamListener((info, _) {
                                  final r = info.image.width / info.image.height;
                                  MediaLayoutCache.instance.saveRatio(rowItem['fullUrl'], r);
                                }),
                              );
                              return Image(image: imageProvider, fit: BoxFit.cover);
                            },
                          )
                      )
                    : VideoPlayerWidget(url: rowItem['fullUrl'], isLocal: rowItem['isLocal']);

                 if (message.isPending) {
                   final isDone = rowItem['u'].toString().startsWith('/media/') || rowItem['u'].toString().startsWith('http') || mediaSync.completedFiles.contains(rowItem['u']) || mediaSync.completedFiles.contains(rowItem['cleanOriginalU']);
                   final bool isCompressing = rowItem['isCompressingFile'] == true && !isDone;
                   final Color color = isCompressing ? AppColors.blue : AppColors.green4;
                   final double? prog = rowItem['fileProgress'] as double?;
                   
                   mediaContent = Stack(
                     fit: StackFit.expand,
                     children: [
                       Opacity(opacity: isDone ? 1.0 : 0.6, child: mediaContent),
                       if (!isDone) Container(color: Colors.black.withValues(alpha: 0.3)),
                       Center(
                         child: isDone
                           ? Container(
                               width: 36, height: 36,
                               decoration: const BoxDecoration(color: Colors.black54, shape: BoxShape.circle),
                               child: const Icon(Icons.check_rounded, color: AppColors.green4, size: 24),
                             )
                           : GestureDetector(
                               onTap: () {
                                 if (onCancelMedia != null) onCancelMedia!(rowItem['originalU']);
                                 else if (onDelete != null) onDelete!();
                               },
                               child: Container(
                                 width: 44, height: 44,
                                 decoration: const BoxDecoration(color: Colors.black54, shape: BoxShape.circle),
                                 child: Stack(
                                   alignment: Alignment.center,
                                   children: [
                                     CircularProgressIndicator(
                                       value: (prog != null && prog > 0) ? prog : null, 
                                       color: color, strokeWidth: 3
                                     ),
                                     const Icon(Icons.close_rounded, color: Colors.white, size: 20),
                                   ],
                                 ),
                               ),
                             ),
                       ),
                     ],
                   );
                 }

                 final cell = GestureDetector(
                   onTap: () => onMediaTap?.call(message, rowItem['fullUrl']), 
                   child: Container(
                     decoration: BoxDecoration(
                       color: Colors.black.withValues(alpha: 0.2),
                       borderRadius: BorderRadius.circular(8),
                       border: Border.all(color: Colors.white.withValues(alpha: 0.1), width: 1),
                     ),
                     child: ClipRRect(
                       borderRadius: BorderRadius.circular(7),
                       child: mediaContent,
                     ),
                   ),
                 );

                 rowChildren.add(
                   Expanded(
                     flex: (rowItem['ratio'] * 1000).toInt(),
                     child: AspectRatio(
                       aspectRatio: rowItem['ratio'],
                       child: cell,
                     )
                   )
                 );
                 if (j < currentRow.length - 1) rowChildren.add(const SizedBox(width: 4));
               }
               rowsWidgets.add(Row(children: rowChildren));
               if (i < galleryData.length - 1) rowsWidgets.add(const SizedBox(height: 4));

               currentRow = [];
               currentRatioSum = 0;
            }
          }

          return Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (rowsWidgets.isNotEmpty) ...rowsWidgets,
                if (rowsWidgets.isNotEmpty && listItems.isNotEmpty) const SizedBox(height: 8),
                if (listItems.isNotEmpty) ...listItems,
              ],
            )
          );
        }
      );
    }

    // Для одиночного файла
    final bool isLocal = message.isPending && !actualUrl.startsWith('/media/') && !actualUrl.startsWith('http');
    final originalU = message.mediaUrl;
    final cleanOriginalU = originalU.replaceAll('?compress=true', '');
    final url = actualUrl.startsWith('/') && !isLocal ? '$baseUrl$actualUrl' : actualUrl;

    return ListenableBuilder(
      listenable: MediaLayoutCache.instance,
      builder: (context, child) {
        Widget mediaWidget;

        if (message.isImage) {
          final cachedRatio = MediaLayoutCache.instance.getRatio(url);
          
          Widget imgWidget = isLocal 
            ? Image.file(File(cleanOriginalU), fit: BoxFit.contain)
            : CachedNetworkImage(
                imageUrl: url, cacheManager: AppCacheManager.instance, memCacheWidth: 800,
                fit: BoxFit.contain,
                placeholder: (_, __) => Container(height: 200, width: 200, color: Colors.transparent, child: const Center(child: CircularProgressIndicator(color: AppColors.green4))),
                errorWidget: (_, __, ___) => Container(height: 200, width: 200, color: Colors.transparent, child: const Icon(Icons.broken_image, color: AppColors.txt3)),
                imageBuilder: (context, imageProvider) {
                  imageProvider.resolve(const ImageConfiguration()).addListener(
                    ImageStreamListener((info, _) {
                      final ratio = info.image.width / info.image.height;
                      MediaLayoutCache.instance.saveRatio(url, ratio);
                    }),
                  );
                  return Image(image: imageProvider, fit: BoxFit.contain);
                },
              );

          mediaWidget = GestureDetector(
            onTap: () { if (!isLocal && onMediaTap != null) onMediaTap!(message, url); },
            child: Container(
              margin: const EdgeInsets.only(bottom: 6),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white.withValues(alpha: 0.1), width: 1),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(11),
                child: cachedRatio != null 
                    ? AspectRatio(aspectRatio: cachedRatio, child: imgWidget)
                    : ConstrainedBox(constraints: const BoxConstraints(maxHeight: 400), child: imgWidget),
              ),
            ),
          );
        } else if (message.isVideo) {
          mediaWidget = Container(
            margin: const EdgeInsets.only(bottom: 6),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.white.withValues(alpha: 0.1), width: 1),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(11),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 400),
                child: VideoPlayerWidget(url: url, isLocal: isLocal),
              ),
            ),
          );
        } else if (message.isAudio) {
          mediaWidget = Padding(padding: const EdgeInsets.only(bottom: 6), child: AudioPlayerWidget(url: url));
        } else {
          String fileName = getSafeFileName(actualUrl, isLocal);
          mediaWidget = GestureDetector(
            onTap: () async { if (!isLocal) { final uri = Uri.parse(url); try { await launchUrl(uri, mode: LaunchMode.externalApplication); } catch (_) {} } },
            child: Container(
              width: double.infinity, margin: const EdgeInsets.only(bottom: 6), padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.25), borderRadius: BorderRadius.circular(12)),
              child: Row(children: [const Icon(Icons.insert_drive_file_rounded, color: AppColors.txt2, size: 28), const SizedBox(width: 12), Expanded(child: Text(fileName, style: const TextStyle(color: AppColors.txt, fontSize: 15), overflow: TextOverflow.ellipsis))]),
            ),
          );
        }

        if (message.isPending) {
          final mediaSync = context.watch<MediaSyncService>();
          final compressProgress = mediaSync.compressionProgresses[message.id];
          final uploadProgress = mediaSync.fileUploadProgresses[actualUrl] ?? mediaSync.fileUploadProgresses[cleanOriginalU];
          final isDone = actualUrl.startsWith('/media/') || actualUrl.startsWith('http') || mediaSync.completedFiles.contains(actualUrl) || mediaSync.completedFiles.contains(cleanOriginalU);
          
          final isCompressing = compressProgress != null || (isLocal && originalU.endsWith('?compress=true') && uploadProgress == null && !isDone);
          final double? progress = isCompressing ? compressProgress : uploadProgress;
          final Color color = isCompressing ? AppColors.blue : AppColors.green4;

          return Stack(
            alignment: Alignment.center,
            children: [
              Opacity(opacity: isDone ? 1.0 : 0.6, child: mediaWidget),
              if (!isDone)
                ClipRRect(
                  borderRadius: BorderRadius.circular(message.isAudio ? 24 : 16),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
                    child: Container(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.5), 
                        borderRadius: BorderRadius.circular(message.isAudio ? 24 : 16),
                        border: Border.all(color: color.withValues(alpha: 0.3), width: 1.5),
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          GestureDetector(
                            onTap: () {
                              if (onCancelMedia != null) onCancelMedia!(originalU);
                              else if (onDelete != null) onDelete!();
                            },
                            child: Container(
                              width: 56, height: 56, decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.6), shape: BoxShape.circle),
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  CircularProgressIndicator(value: (progress != null && progress > 0) ? progress : null, color: color, backgroundColor: Colors.white24, strokeWidth: 3.5),
                                  const Icon(Icons.close_rounded, color: Colors.white, size: 24),
                                ],
                              ),
                            ),
                          ),
                          if (isCompressing) ...[
                            const SizedBox(height: 12),
                            const Text('Сжатие медиа...', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600, letterSpacing: 0.5)),
                          ]
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          );
        }
        return mediaWidget;
      }
    );
  }

  Widget _buildMeta() {
    return Row(
      mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.end,
      children: [
        if (message.isEdited || message.isEditPending) 
          Row(children: [
             Text('изменено ', style: TextStyle(color: isMe ? AppColors.onOutFaint : AppColors.txt3, fontSize: 11, fontStyle: FontStyle.italic)),
             if (message.isEditPending) Padding(
               padding: const EdgeInsets.only(right: 4),
               child: Icon(Icons.access_time_rounded, size: 10, color: isMe ? AppColors.onOutFaint : AppColors.txt3),
             ),
          ]),
        Text(DateHelpers.formatTime(message.timestamp.toLocal()), style: TextStyle(color: isMe ? AppColors.onOutSoft : AppColors.txt3, fontSize: 11, fontWeight: FontWeight.w500)),
        if (isMe) ...[const SizedBox(width: 4), _buildStatusIcon()],
      ],
    );
  }

  Widget _buildStatusIcon() {
    if (message.isPending || message.isEditPending) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onDelete,
        child: const Padding(
          padding: EdgeInsets.all(4),
          child: Icon(Icons.access_time_rounded, color: AppColors.onOutSoft, size: 14),
        ),
      );
    }
    else if (message.isRead) return const Icon(Icons.done_all_rounded, color: AppColors.readTick, size: 17);
    else if (message.isDelivered) return const Icon(Icons.done_all_rounded, color: AppColors.onOutSoft, size: 17);
    else return const Icon(Icons.done_rounded, color: AppColors.onOutFaint, size: 17);
  }
}
