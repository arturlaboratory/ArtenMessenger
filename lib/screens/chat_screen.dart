import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:image_picker/image_picker.dart';
import 'package:file_picker/file_picker.dart';
import 'package:record/record.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'package:wakelock_plus/wakelock_plus.dart'; 
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:url_launcher/url_launcher.dart';

import '../main.dart' show flutterLocalNotificationsPlugin, pushCallScreenIfNeeded;
import '../services/auth_service.dart';
import '../services/ws_service.dart';
import '../services/chat_service.dart';
import '../services/media_sync_service.dart';
import '../services/call_service.dart';
import '../services/db_service.dart';
import '../services/notification_service.dart' show activeChat, appInForeground;
import '../models/message.dart';
import '../models/chat.dart';
import '../utils/theme.dart';
import '../utils/constants.dart';
import '../utils/helpers.dart';
import '../utils/api_client.dart';
import '../widgets/avatar_widget.dart';
import '../widgets/message_bubble.dart';
import '../utils/app_cache_manager.dart';
import '../widgets/audio_player_widget.dart';
import '../widgets/media_viewer.dart';
import 'package:camera/camera.dart';
import 'in_app_camera_screen.dart';

class AttachedFile {
  final File file;
  final String ext;
  final String mimeType;
  AttachedFile(this.file, this.ext, this.mimeType);
}

class ChatScreen extends StatefulWidget {
  final String contact;
  final List<dynamic>? sharedFiles; 
  final String? sharedText;
  
  const ChatScreen({super.key, required this.contact, this.sharedFiles, this.sharedText});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
  late WsService _wsService;
  late AuthService _authService;
  late ChatService _chatService;
  late MediaSyncService _mediaSync;
  late String _myUsername;

  final ItemScrollController _itemScrollCtrl = ItemScrollController();
  final ItemPositionsListener _itemPositionsListener = ItemPositionsListener.create();

  final _textCtrl = TextEditingController();
  final _focusNode = FocusNode();
  final _picker = ImagePicker();
  final _audioRecorder = AudioRecorder();

  List<Message> _msgs = [];
  bool _loadingMore = false;
  bool _noMore = false;
  bool _offlineEnd = false;
  bool _msgsLoaded = false;
  bool _wasConnected = false;
  bool _atBottom = true;
  int _unreadWhileUp = 0;
  int _lastReadIdOnOpen = 0;
  int _firstUnreadIdWhileUp = 0;
  int _msgCounter = 0;

  // Последняя известная высота системной клавиатуры (viewInsets.bottom в логических
  // пикселях). Используется в didChangeMetrics() для надёжного определения момента
  // появления клавиатуры, независимо от того, что его вызвало (фокус на поле ввода,
  // возврат на экран с уже установленным фокусом и т.п.).
  double _lastBottomInset = 0;

  bool _hasNewer = false;

  int? _highlightedMsgId;
  final Map<int, GlobalKey> _msgKeys = {};
  bool _isJumping = false;
  int _currentJumpId = 0;

  Message? _replyMsg;
  Message? _editMsg;
  // Защита от повторного нажатия кнопки отправки, пока идёт загрузка нового
  // медиа при замене (сжатие + upload асинхронны и занимают время). Без этого
  // флага второй клик запускал параллельный вызов _sendMsg(), из-за чего
  // возникала гонка: два showDialog/два upload одного файла, преждевременный
  // сброс _editMsg одним из вызовов, и в итоге файл на следующий клик
  // отправлялся уже как обычное новое сообщение вместо замены.
  bool _isSendingEditMedia = false;
  final Map<int, Message> _replyCache = {};
  final List<int> _replyFetchQueue = [];
  bool _isFetchingReplyQueue = false;
  final Set<int> _fetchingReplies = {};

  bool _recording = false;
  int _recSeconds = 0;
  Timer? _recTimer;
  String? _recPath;

  Timer? _typingTimer;
  Timer? _typingTextDebounce;

  bool _showLivePreview = false;
  String _livePreviewText = '';
  String _livePreviewStatus = '';
  Timer? _livePreviewTimer;

  Chat? _chatMeta;
  bool _contactCanHtml = false;
  bool _myCanHtml = false;

  final Map<int, bool> _selectedMsgs = {};
  bool get _selectionMode => _selectedMsgs.isNotEmpty;

  final List<AttachedFile> _attachments = [];
  bool _compressMedia = true;

  bool get _isActive {
    if (!mounted) return false;
    return ModalRoute.of(context)?.isCurrent == true;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    activeChat = widget.contact;
    appInForeground = true;
    SharedPreferences.getInstance().then((p) => p.setString('active_chat', widget.contact));
    
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _lastBottomInset = MediaQuery.of(context).viewInsets.bottom;
      }
    });

    _itemPositionsListener.itemPositions.addListener(_onScroll);

    // При получении фокуса на поле ввода держим низ чата привязанным к строке ввода.
    // Это быстрый "первый отклик"; основной и надёжный механизм — didChangeMetrics()
    // ниже, который ловит появление клавиатуры независимо от источника фокуса.
    _focusNode.addListener(() {
      if (_focusNode.hasFocus && _atBottom) {
        _snapToBottomForKeyboard();
      }
    });

    flutterLocalNotificationsPlugin.cancel(widget.contact.hashCode);

    _authService = context.read<AuthService>();
    _chatService = context.read<ChatService>();
    _mediaSync = context.read<MediaSyncService>();
    _wsService = context.read<WsService>();
    _wsService.send({'type': 'active_chat', 'target': widget.contact});
    
    _init();
  }

  Future<void> _init() async {
    if (widget.sharedText == null || widget.sharedText!.isEmpty) {
      await _loadDraft(); 
    }
    
    _chatMeta = _chatService.chats.firstWhere(
      (c) => c.contact.toLowerCase() == widget.contact.toLowerCase(),
      orElse: () => Chat(contact: widget.contact)
    );
    _myUsername = _authService.me?.username ?? '';
    
    _wsService.addListener2(_onWsMsg);
    _wsService.addListener(_onWsStateChange);
    _wasConnected = _wsService.connected;

    _myCanHtml = _authService.me?.canHtml ?? false;

    final localMsgs = await DbService().getMessages(_myUsername, widget.contact);
    final pendingMsgs = await DbService().getPendingMessagesFor(_myUsername, widget.contact);
    
    if (mounted) {
      setState(() {
        _msgs = [...pendingMsgs, ...localMsgs];
        _msgs.sort((a, b) { 
          int cmp = b.timestamp.compareTo(a.timestamp); 
          if (cmp == 0) return b.id.compareTo(a.id); 
          return cmp; 
        });
        _msgsLoaded = true;
        _setUnreadBoundary(localMsgs);
        if (localMsgs.length < 50 && !_wsService.hasInternet) _offlineEnd = true;
      });
      _checkMissingReplies(_msgs);
    }

    _chatService.getCanHtml(widget.contact).then((val) {
      if (mounted) setState(() => _contactCanHtml = val);
    });

    await _fetchRemoteMessages();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.sharedText != null && widget.sharedText!.isNotEmpty) {
        _textCtrl.text = widget.sharedText!;
      }
      if (widget.sharedFiles != null && widget.sharedFiles!.isNotEmpty) {
        _handleSharedFiles(widget.sharedFiles!);
      }
    });
  }

  void _cancelSingleMedia(Message msg, String urlToRemove) {
    if (!msg.isPending) return;
    
    List<String> paths = msg.mediaUrl.split('|');
    List<String> types = msg.mediaType.split('|');
    
    int idx = paths.indexOf(urlToRemove);
    if (idx == -1) {
      idx = paths.indexWhere((p) => p.replaceAll('?compress=true', '') == urlToRemove.replaceAll('?compress=true', ''));
    }
    
    if (idx != -1) {
      paths.removeAt(idx);
      if (idx < types.length) types.removeAt(idx);
      
      if (paths.isEmpty) {
        _deleteMessage(msg);
      } else {
        setState(() {
          msg.mediaUrl = paths.join('|');
          msg.mediaType = types.join('|');
        });
        DbService().saveMessage(msg);
        _chatService.updatedPendingUrls[msg.id] = msg.mediaUrl;
        
        final cleanPath = urlToRemove.replaceAll('?compress=true', '');
        _mediaSync.cancelSingleFile(urlToRemove, msg.id);
        _mediaSync.cancelSingleFile(cleanPath, msg.id);

        if (!cleanPath.startsWith('http') && !cleanPath.startsWith('/media/')) {
          final f = File(cleanPath);
          if (f.existsSync() && (cleanPath.contains('file_picker') || cleanPath.contains('image_picker') || cleanPath.contains('voice_') || cleanPath.contains('cmp_') || cleanPath.contains('share_') || cleanPath.contains('dl_') || cleanPath.contains('shared_uploads'))) {
            try { f.deleteSync(); } catch (_) {}
          }
        }
      }
    }
  }

  void _setUnreadBoundary(List<Message> msgsToCheck) {
    if (_lastReadIdOnOpen > 0) return; 
    final unreadIncoming = msgsToCheck.where((m) => !m.isRead && !_isMe(m.sender)).toList();
    if (unreadIncoming.isNotEmpty) {
      unreadIncoming.sort((a, b) => a.id.compareTo(b.id));
      setState(() { _lastReadIdOnOpen = unreadIncoming.first.id - 1; });
      Timer(const Duration(seconds: 5), () { if (mounted) setState(() => _lastReadIdOnOpen = 0); });
    } else if (_chatMeta != null && _chatMeta!.unread > 0) {
      final incoming = _msgs.where((m) => !_isMe(m.sender)).toList();
      if (incoming.length >= _chatMeta!.unread) { setState(() { _lastReadIdOnOpen = incoming[_chatMeta!.unread - 1].id - 1; }); } else if (incoming.isNotEmpty) { setState(() { _lastReadIdOnOpen = incoming.last.id - 1; }); }
      Timer(const Duration(seconds: 5), () { if (mounted) setState(() => _lastReadIdOnOpen = 0); });
    }
  }

  void _checkMissingReplies(List<Message> messages) {
    for (var m in messages) { if (m.replyToId != null) _queueReplyFetch(m.replyToId!); }
  }

  void _queueReplyFetch(int id) {
    if (_replyCache.containsKey(id) || _msgs.any((m) => m.id == id)) return;
    if (_fetchingReplies.contains(id) || _replyFetchQueue.contains(id)) return;
    _replyFetchQueue.add(id);
    _processReplyQueue();
  }

  Future<void> _processReplyQueue() async {
    if (_isFetchingReplyQueue) return;
    _isFetchingReplyQueue = true;
    while (_replyFetchQueue.isNotEmpty) { await _fetchSingleReply(_replyFetchQueue.removeAt(0)); }
    _isFetchingReplyQueue = false;
  }

  Future<void> _fetchSingleReply(int id) async {
    _fetchingReplies.add(id);
    try {
      final db = await DbService().db;
      final maps = await db.query('messages', where: 'id = ?', whereArgs: [id]);
      if (maps.isNotEmpty) {
        _replyCache[id] = Message.fromDbMap(maps.first);
        if (mounted) setState(() {}); return;
      }
      if (!_wsService.hasInternet) return;
      try {
        final list = await _chatService.loadMessages(_myUsername, widget.contact, afterId: id - 1);
        bool found = false;
        for (final m in list) {
          if (m.id == id) { _replyCache[id] = m; found = true; if (mounted) setState(() {}); break; }
        }
        if (!found) {
          _replyCache[id] = Message(id: id, sender: '?', receiver: '', text: 'Сообщение удалено', timestamp: DateTime.now(), isDeleted: true);
          if (mounted) setState(() {});
        }
      } catch (_) {}
    } finally { _fetchingReplies.remove(id); }
  }

  Future<void> _loadDraft() async {
    final prefs = await SharedPreferences.getInstance();
    final draft = prefs.getString('draft_${widget.contact}');
    if (draft != null && draft.isNotEmpty && _textCtrl.text.isEmpty) if (mounted) setState(() { _textCtrl.text = draft; });
  }

  Future<void> _saveDraft() async {
    final prefs = await SharedPreferences.getInstance();
    final text = _textCtrl.text.trim();
    if (text.isNotEmpty) await prefs.setString('draft_${widget.contact}', text); else await prefs.remove('draft_${widget.contact}');
  }

  @override
  void dispose() {
    _saveDraft(); // Гарантированное сохранение при уничтожении экрана
    try { if (activeChat != null && activeChat!.toLowerCase() == widget.contact.toLowerCase()) _wsService.send({'type': 'active_chat', 'target': ''}); } catch (_) {}
    WidgetsBinding.instance.removeObserver(this);
    // ФИКС: очищаем activeChat (память) и 'active_chat' (SharedPreferences)
    // только если они всё ещё указывают на ЭТОТ контакт. Если пока этот
    // экран уничтожался, другой ChatScreen (в т.ч. для того же контакта,
    // открытый через "Поделиться...") уже успел проставить своё значение —
    // мы не должны его затирать, иначе фоновый изолят решит, что чат закрыт,
    // и покажет пуш, хотя пользователь всё ещё внутри чата.
    if (activeChat != null && activeChat!.toLowerCase() == widget.contact.toLowerCase()) {
      activeChat = null;
    }
    SharedPreferences.getInstance().then((p) {
      final current = p.getString('active_chat');
      if (current != null && current.toLowerCase() == widget.contact.toLowerCase()) {
        p.remove('active_chat');
      }
    });
    _wsService.removeListener2(_onWsMsg);
    _wsService.removeListener(_onWsStateChange);
    _textCtrl.dispose();
    _focusNode.dispose();
    _audioRecorder.dispose();
    _recTimer?.cancel();
    _typingTimer?.cancel();
    _typingTextDebounce?.cancel();
    _livePreviewTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isActive) {
      _wsService.send({'type': 'active_chat', 'target': state == AppLifecycleState.resumed ? widget.contact : ''});
    }
    if (state == AppLifecycleState.resumed) {
      // Обновляем активный чат, только если этот экран сейчас реально
      // виден пользователю (верхний в стеке навигации), а не спрятан
      // под другим ChatScreen/диалогом. Без этой проверки нижний,
      // невидимый экземпляр ChatScreen мог перезаписывать activeChat
      // своим (устаревшим) контактом поверх реально открытого чата.
      if (!_isActive) return;
      appInForeground = true;
      activeChat = widget.contact;
      SharedPreferences.getInstance().then((p) => p.setString('active_chat', widget.contact));
      flutterLocalNotificationsPlugin.cancel(widget.contact.hashCode.abs());
      
      // ДОБАВЛЕННЫЙ КОД: Загружаем сообщения из локальной БД, чтобы поймать те, 
      // которые были получены и сохранены через HomeScreen в фоне или при запуске.
      DbService().getMessages(_myUsername, widget.contact).then((localMsgs) {
        if (mounted && localMsgs.isNotEmpty) {
          setState(() => _mergeMessages(localMsgs));
        }
      });

      setState(() {}); 
      _wsService.reconnectIfNeeded();
      
      // ИЗМЕНЕННЫЙ КОД: Теперь всегда пытаемся стянуть новые сообщения при разворачивании,
      // даже если статус сокета еще не успел переключиться.
      () async {
        await _fetchRemoteMessages();
        if (!mounted) return;
        if (_wsService.connected) {
          _chatService.syncPendingMessages(_wsService, _mediaSync);
          _chatService.syncPendingActions(_wsService);
        }
      }();
    } else if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.detached) {
      appInForeground = false;
      FocusManager.instance.primaryFocus?.unfocus();
      _saveDraft(); 
      AudioPlayerWidget.stopAll();
      if (_recording) _cancelRecording();
    }
  }

  // Срабатывает при любом изменении размеров окна, в т.ч. при появлении/скрытии
  // системной клавиатуры (изменение MediaQuery.viewInsets.bottom). Это единственный
  // надёжный способ поймать момент, когда клавиатура "наезжает" на список сообщений,
  // независимо от того, что именно вызвало её появление (тап в поле ввода,
  // возврат на экран с уже установленным фокусом, смена раскладки и т.д.).
  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!mounted) return;

    final view = WidgetsBinding.instance.platformDispatcher.views.first;
    final bottomInset = view.viewInsets.bottom / view.devicePixelRatio;

    final wasKeyboardClosed = _lastBottomInset < 50;
    final isKeyboardOpenNow = bottomInset >= 50;
    _lastBottomInset = bottomInset;

    // Реагируем только на переход "клавиатуры не было -> клавиатура появилась",
    // и только если пользователь и так был внизу чата.
    if (wasKeyboardClosed && isKeyboardOpenNow && _atBottom) {
      _snapToBottomForKeyboard();
    }
  }

  // Принудительно подтягивает список к последнему сообщению (index: 0) после
  // изменения высоты клавиатуры. Из-за особенностей ScrollablePositionedList
  // (reverse: true) список не переприкрепляется к низу сам по себе при resize
  // Scaffold-а, поэтому без этого последние сообщения оказываются под полем ввода.
  // Повторяем несколько раз подряд, т.к. анимация появления клавиатуры на разных
  // устройствах занимает разное время, а попасть нужно уже после того, как
  // Scaffold пересчитал доступную высоту body.
  void _snapToBottomForKeyboard() {
    for (final delayMs in [0, 80, 180, 320]) {
      Future.delayed(Duration(milliseconds: delayMs), () {
        if (!mounted || !_itemScrollCtrl.isAttached || !_atBottom) return;
        _itemScrollCtrl.jumpTo(index: 0, alignment: 0.0);
      });
    }
  }

  Future<void> _onWsStateChange() async {
    if (!mounted) return;
    if (_wsService.connected && !_wasConnected) {
      _wasConnected = true; 
      await _fetchRemoteMessages();
      if (!mounted) return;
      if (_offlineEnd) { setState(() => _offlineEnd = false); _loadOlder(); }
      _chatService.syncPendingMessages(_wsService, _mediaSync);
      _chatService.syncPendingActions(_wsService);
    } else { _wasConnected = _wsService.connected; }
  }

  Future<void> _fetchRemoteMessages({int retries = 1}) async {
    if (!_wsService.hasInternet) return;
    try {
      final remoteMsgs = await _chatService.loadMessages(_myUsername, widget.contact, markRead: false);
      if (!mounted) return;
      setState(() { if (remoteMsgs.isNotEmpty) { _setUnreadBoundary(remoteMsgs); _mergeMessages(remoteMsgs); } });
      if (_atBottom && _isActive) {
        Future.delayed(const Duration(milliseconds: 200), () {
          if (!mounted) return;
          _sendReadForNewestIncoming();
          _chatService.markChatRead(widget.contact);
        });
      }
    } catch (_) {
      // ДОБАВЛЕННЫЙ КОД: Автоматический повтор запроса через секунду при 
      // кратковременном сбое сети (характерно при открытии приложения по пушу).
      if (retries > 0 && mounted) {
        Future.delayed(const Duration(seconds: 1), () {
          if (mounted) _fetchRemoteMessages(retries: retries - 1);
        });
      }
    }
  }

  void _mergeMessages(List<Message> newMsgs) {
    if (newMsgs.isEmpty) return;
    
    final minId = newMsgs.map((m) => m.id).reduce((a, b) => a < b ? a : b);
    final maxId = newMsgs.map((m) => m.id).reduce((a, b) => a > b ? a : b);
    final newIds = newMsgs.map((m) => m.id).toSet();
    
    List<int> idsToDelete = [];
    _msgs.removeWhere((m) {
      if (!m.isPending && m.id >= minId && m.id <= maxId && !newIds.contains(m.id)) {
        idsToDelete.add(m.id);
        return true;
      }
      return false;
    });
    if (idsToDelete.isNotEmpty) {
      DbService().deleteMessages(idsToDelete);
    }

    bool changed = false;
    List<Message> toAdd = [];

    for (final newMsg in newMsgs) {
      final idx = _msgs.indexWhere((m) => m.id == newMsg.id);
      if (idx >= 0) {
        // Статусы только «растут»: устаревший ответ сервера (или чтение из БД,
        // обогнавшее свежий read) не должен откатывать прочитано -> доставлено.
        final old = _msgs[idx];
        newMsg.isRead = newMsg.isRead || old.isRead;
        newMsg.isDelivered = newMsg.isDelivered || old.isDelivered || newMsg.isRead;
        if (old.isRead != newMsg.isRead || old.isDelivered != newMsg.isDelivered || old.isEdited != newMsg.isEdited || old.text != newMsg.text || old.mediaUrl != newMsg.mediaUrl) {
          _msgs[idx] = newMsg; changed = true;
        }
      } else {
        if (_isMe(newMsg.sender)) {
          final pendingId = context.read<ChatService>().remoteUrlToPendingId[newMsg.mediaUrl];
          final pendingIdx = _msgs.indexWhere((m) => 
            m.isPending && (
              (newMsg.clientId.isNotEmpty && m.clientId == newMsg.clientId) ||
              (pendingId != null && m.id == pendingId) ||
              (m.mediaUrl.isNotEmpty && m.mediaUrl == newMsg.mediaUrl) ||
              (m.text.isNotEmpty && m.text == newMsg.text)
            )
          );
          if (pendingIdx >= 0) {
            final pMsg = _msgs[pendingIdx];
            _msgs.removeAt(pendingIdx); 
            DbService().deletePendingMessageById(pMsg.id);
            context.read<ChatService>().remoteUrlToPendingId.remove(newMsg.mediaUrl);
          }
        }
        toAdd.add(newMsg); changed = true; 
      }
    }
    
    if (changed) { 
      if (toAdd.isNotEmpty) _msgs.addAll(toAdd);
      _msgs.sort((a, b) { int cmp = b.timestamp.compareTo(a.timestamp); if (cmp == 0) return b.id.compareTo(a.id); return cmp; }); 
    }
    _checkMissingReplies(newMsgs);
  }

  void _addAttachment(File file, String ext) {
    String mimeType = 'application/octet-stream';
    final e = ext.toLowerCase();
    if (e == 'png') mimeType = 'image/png';
    else if (e == 'gif') mimeType = 'image/gif';
    else if (e == 'webp') mimeType = 'image/webp';
    else if (e == 'jpg' || e == 'jpeg') mimeType = 'image/jpeg';
    else if (['mp4','webm','mov'].contains(e)) mimeType = 'video/mp4';
    else if (['mp3','ogg','wav','m4a','aac'].contains(e)) mimeType = 'audio/mp4';
    
    setState(() {
      _attachments.add(AttachedFile(file, ext, mimeType));
    });
  }

  void _handleSharedFiles(List<dynamic> files) async {
    for (final dynamic item in files) {
      if (item is Map) {
        final path = item['path']?.toString() ?? '';
        if (path.isEmpty) continue;
        
        final file = File(path);
        if (await file.exists()) {
          String ext = 'bin';
          if (path.contains('.')) {
            ext = path.split('.').last.toLowerCase();
          }
          _addAttachment(file, ext);
        }
      }
    }
  }

  void _onWsMsg(Map<String, dynamic> data) {
    if (!mounted) return;
    final type = data['type'] as String? ?? '';

    final senderStr = data['sender'] as String? ?? '';
    final receiverStr = data['receiver'] as String? ?? data['target'] as String? ?? '';
    if (senderStr.isNotEmpty && receiverStr.isNotEmpty && _myUsername.isNotEmpty) {
      if (senderStr.toLowerCase() != _myUsername.toLowerCase() && receiverStr.toLowerCase() != _myUsername.toLowerCase()) {
        return;
      }
    }

    switch (type) {
      case 'auth_fail':
        _wsService.disconnect(); _chatService.clearChats(); _authService.logout();
        Navigator.of(context).pushNamedAndRemoveUntil('/login', (route) => false);
        break;
      case 'msg':
        final sender = data['sender'] as String? ?? '';
        final receiver = data['receiver'] as String? ?? '';
        final contact = sender.toLowerCase() == _myUsername.toLowerCase() ? receiver : sender;
        if (contact.toLowerCase() != widget.contact.toLowerCase()) return;
        final msg = Message.fromJson(data);

        flutterLocalNotificationsPlugin.cancel(widget.contact.hashCode.abs());

        final wasAtBottom = _atBottom;

        setState(() {
          final pendingId = _chatService.remoteUrlToPendingId[msg.mediaUrl];
          // Приоритет сопоставления: client_id -> id загрузки -> media_url -> текст
          // (текст только если сервер не вернул client_id), иначе одинаковые
          // сообщения подряд путались между собой.
          int pendingIdx = -1;
          if (msg.clientId.isNotEmpty) pendingIdx = _msgs.indexWhere((m) => m.isPending && m.clientId == msg.clientId);
          if (pendingIdx < 0 && pendingId != null) pendingIdx = _msgs.indexWhere((m) => m.isPending && m.id == pendingId);
          if (pendingIdx < 0 && msg.mediaUrl.isNotEmpty) pendingIdx = _msgs.indexWhere((m) => m.isPending && m.mediaUrl == msg.mediaUrl);
          if (pendingIdx < 0 && msg.clientId.isEmpty && msg.text.isNotEmpty) pendingIdx = _msgs.indexWhere((m) => m.isPending && m.text == msg.text);
          if (pendingIdx >= 0) {
            final pendingMsg = _msgs[pendingIdx]; 
            _msgs.removeAt(pendingIdx); 
            DbService().deletePendingMessageById(pendingMsg.id);
            _chatService.remoteUrlToPendingId.remove(msg.mediaUrl);
          }
          if (!_msgs.any((m) => m.id == msg.id)) {
            _msgs.insert(0, msg);
            _msgs.sort((a, b) { int cmp = b.timestamp.compareTo(a.timestamp); if (cmp == 0) return b.id.compareTo(a.id); return cmp; });
            if (!_isMe(msg.sender)) {
              if (appInForeground && _isActive) {
                if (wasAtBottom && !_hasNewer) { Future.microtask(() { if (!mounted) return; ws_readMsg(msg.id); _chatService.markChatRead(widget.contact); }); } 
                else { if (_unreadWhileUp == 0) _firstUnreadIdWhileUp = msg.id; _unreadWhileUp++; }
              }
              _showLivePreview = false; _livePreviewTimer?.cancel();
            }
          }
        });

        if (msg.replyToId != null) _queueReplyFetch(msg.replyToId!);

        if (wasAtBottom && !_hasNewer) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !_itemScrollCtrl.isAttached) return;
            _itemScrollCtrl.scrollTo(
              index: 0,
              alignment: 0.0,
              duration: const Duration(milliseconds: 150),
              curve: Curves.easeOutQuad,
            );
            setState(() {
              _atBottom = true;
            });
          });
        }
        break;
      case 'msg_failed':
        final text = data['text'] as String? ?? '';
        final mediaUrl = data['media_url'] as String? ?? '';
        final failedCid = (data['client_id'] ?? '').toString();
        setState(() {
          final pendingIdx = _msgs.lastIndexWhere((m) => 
            m.isPending && (
              (failedCid.isNotEmpty && m.clientId == failedCid) ||
              (mediaUrl.isNotEmpty && m.mediaUrl == mediaUrl) ||
              (m.text.isNotEmpty && m.text == text) ||
              (text.isEmpty && mediaUrl.isEmpty && m.text.isEmpty && m.mediaUrl.isEmpty)
            )
          );
          if (pendingIdx >= 0) {
            final pendingMsg = _msgs[pendingIdx]; 
            _msgs.removeAt(pendingIdx); 
            DbService().deletePendingMessageById(pendingMsg.id);
            _chatService.cancelPendingMessage(pendingMsg.id);
            String cleanPath = pendingMsg.mediaUrl.replaceAll('?compress=true', '');
            if (cleanPath.isNotEmpty && !cleanPath.startsWith('http') && !cleanPath.startsWith('/media/')) {
              final localFile = File(cleanPath);
              if (localFile.existsSync() && (cleanPath.contains('file_picker') || cleanPath.contains('image_picker') || cleanPath.contains('voice_') || cleanPath.contains('cmp_') || cleanPath.contains('share_') || cleanPath.contains('dl_') || cleanPath.contains('shared_uploads'))) try { localFile.deleteSync(); } catch (_) {}
            }
          }
        });
        showSnackBar(context, data['error'] ?? 'Ошибка отправки', isError: true);
        break;
      case 'edit':
        final id = (data['id'] as num?)?.toInt(); if (id == null) return;
        setState(() {
          final idx = _msgs.indexWhere((m) => m.id == id);
          if (idx >= 0) {
            _msgs[idx].text = data['text'] ?? _msgs[idx].text;
            
            // ДОБАВЛЕНО: обновляем время, если оно пришло от админа
            if (data['timestamp'] != null) {
              try {
                String s = data['timestamp'].toString();
                if (!s.contains('Z') && !s.contains('+') && s.length > 10) s = '${s}Z';
                _msgs[idx].timestamp = DateTime.parse(s).toLocal();
              } catch (_) {}
            }

            if (data.containsKey('media_url')) {
              final oldMediaUrl = _msgs[idx].mediaUrl; final newMediaUrl = data['media_url'] ?? '';
              if (oldMediaUrl.isNotEmpty && oldMediaUrl != newMediaUrl) {
                String cleanOldUrl = oldMediaUrl.replaceAll('?compress=true', '');
                final fullOldUrl = cleanOldUrl.startsWith('/') ? '${AppConstants.baseUrl}$cleanOldUrl' : cleanOldUrl;
                AppCacheManager.removeFileRobust(fullOldUrl);
                if (!cleanOldUrl.startsWith('http') && !cleanOldUrl.startsWith('/media/')) {
                  final localFile = File(cleanOldUrl);
                  if (localFile.existsSync() && (cleanOldUrl.contains('file_picker') || cleanOldUrl.contains('image_picker') || cleanOldUrl.contains('voice_') || cleanOldUrl.contains('cmp_') || cleanOldUrl.contains('share_') || cleanOldUrl.contains('dl_') || cleanOldUrl.contains('shared_uploads'))) try { localFile.deleteSync(); } catch (_) {}
                }
              }
              _msgs[idx].mediaUrl = newMediaUrl; _msgs[idx].mediaType = data['media_type'] ?? '';
            }
            _msgs[idx].isEdited = !(_authService.me?.isAdmin ?? false);
            _msgs[idx].isEditPending = false; 
            DbService().saveMessage(_msgs[idx]);
            
            // ДОБАВЛЕНО: пересортировываем список, чтобы сообщение улетело на правильную дату
            _msgs.sort((a, b) { int cmp = b.timestamp.compareTo(a.timestamp); if (cmp == 0) return b.id.compareTo(a.id); return cmp; });
          }
        });
        break;
      case 'del':
        final idDel = (data['id'] as num?)?.toInt(); if (idDel == null) return;
        setState(() {
          final msgIdx = _msgs.indexWhere((m) => m.id == idDel);
          if (msgIdx >= 0) {
            final msg = _msgs[msgIdx];
            if (msg.mediaUrl.isNotEmpty) {
              String cleanPath = msg.mediaUrl.replaceAll('?compress=true', '');
              // media_url может содержать несколько файлов через "|"
              for (final part in cleanPath.split('|')) {
                if (part.startsWith('/media/') || part.startsWith('http')) {
                  AppCacheManager.removeFileRobust(part.startsWith('/') ? '${AppConstants.baseUrl}$part' : part);
                }
              }
              if (!cleanPath.startsWith('http') && !cleanPath.startsWith('/media/')) {
                final localFile = File(cleanPath);
                if (localFile.existsSync() && (cleanPath.contains('file_picker') || cleanPath.contains('image_picker') || cleanPath.contains('voice_') || cleanPath.contains('cmp_') || cleanPath.contains('share_') || cleanPath.contains('dl_') || cleanPath.contains('shared_uploads'))) try { localFile.deleteSync(); } catch (_) {}
              }
            }
            _msgs.removeAt(msgIdx);
          }
          DbService().deleteMessage(idDel);
        });
        break;
      case 'read':
        final idRead = (data['id'] as num?)?.toInt(); if (idRead == null) return;
        // Решение «чьё это прочтение и к какому чату относится» принимает ChatService:
        // id сообщений сквозные для всех чатов, поэтому нельзя слепо помечать все
        // свои сообщения с id <= idRead (так галочки красились от чужих read-событий).
        _chatService.applyReadReceipt(data, _myUsername).then((peer) {
          if (!mounted || peer == null) return;
          if (peer.toLowerCase() != widget.contact.toLowerCase()) return;
          setState(() {
            for (final m in _msgs) {
              if (_isMe(m.sender) && !m.isPending && m.id <= idRead && !m.isRead) {
                m.isRead = true;
                m.isDelivered = true;
              }
            }
          });
        });
        break;
      case 'delivered':
        final idDeliv = (data['id'] as num?)?.toInt(); if (idDeliv == null) return;
        setState(() {
          final idx = _msgs.indexWhere((m) => m.id == idDeliv);
          if (idx >= 0 && !_msgs[idx].isDelivered) { _msgs[idx].isDelivered = true; DbService().saveMessage(_msgs[idx]); }
        });
        break;
      case 'presence':
        final user = data['user'] as String? ?? '';
        if (user.toLowerCase() == widget.contact.toLowerCase()) setState(() => _chatMeta?.isOnline = data['is_online'] == true);
        break;
      case 'typing_text':
        if ((data['sender'] as String? ?? '').toLowerCase() == widget.contact.toLowerCase()) {
          final text = data['text'] as String? ?? ''; final status = data['status'] as String? ?? '';
          setState(() { _chatMeta?.typing = true; _chatMeta?.typingText = text; _chatMeta?.typingStatus = status; });
          _typingTimer?.cancel(); _typingTimer = Timer(const Duration(seconds: 4), () { if (mounted) setState(() => _chatMeta?.typing = false); });
          if ((_authService.me?.canPreview == true || _authService.me?.isAdmin == true) && _isActive) {
            _livePreviewTimer?.cancel();
            if (text.isNotEmpty || status.isNotEmpty) {
              setState(() { _showLivePreview = true; _livePreviewText = text; _livePreviewStatus = status; });
              _livePreviewTimer = Timer(const Duration(seconds: 4), () { if (mounted) setState(() => _showLivePreview = false); });
            } else { setState(() => _showLivePreview = false); }
          }
        }
        break;
    }
  }

  // Квитанция «прочитано» должна ссылаться на НОВЕЙШЕЕ ВХОДЯЩЕЕ сообщение с
  // настоящим серверным id. Раньше отправлялся _msgs.first.id — id самого
  // нового сообщения в списке, а оно часто МОЁ собственное (или вообще pending
  // с id = epoch-миллисекунды). Такой read приходил обратно/собеседнику как
  // «прочитано до моего же сообщения» и ложно красил галочки в синий.
  void _sendReadForNewestIncoming() {
    int newest = 0;
    for (final m in _msgs) {
      if (_isMe(m.sender) || m.isPending) continue;
      if (m.id <= 0 || m.id > 100000000000) continue;
      if (m.id > newest) newest = m.id;
    }
    if (newest > 0) ws_readMsg(newest);
  }

  void ws_readMsg(int id) {
    if (id <= 0 || id > 100000000000) return;
    _wsService.send({'type': 'read', 'target': widget.contact, 'id': id});
    
    bool changed = false;
    for (final m in _msgs) {
      if (!_isMe(m.sender) && m.id <= id && !m.isRead) {
        m.isRead = true;
        DbService().saveMessage(m);
        changed = true;
      }
    }
    if (changed && mounted) {
      setState(() {});
    }
  }

  void _onScroll() {
    // Убрали _noMore, _loadingMore и _offlineEnd отсюда! Скролл должен отслеживаться ВСЕГДА!
    if (_isJumping || _msgs.isEmpty) return;
    
    final positions = _itemPositionsListener.itemPositions.value;
    if (positions.isEmpty) return;

    int minIdx = positions.map((e) => e.index).reduce(math.min);
    int maxIdx = positions.map((e) => e.index).reduce(math.max);

    bool isAtBottom = false;
    if (minIdx == 0) {
      try {
        final firstItem = positions.firstWhere((p) => p.index == 0);
        isAtBottom = firstItem.itemLeadingEdge <= 0.15;
      } catch (_) {}
    }

    if (_atBottom != isAtBottom) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          _atBottom = isAtBottom;
          if (_atBottom) {
            _unreadWhileUp = 0;
            _firstUnreadIdWhileUp = 0;
            _lastReadIdOnOpen = 0;
            _sendReadForNewestIncoming();
            _chatService.markChatRead(widget.contact);
          }
        });
      });
    }

    // Перенесли проверку _noMore и _offlineEnd строго сюда:
    // Подгрузка более новых сообщений (после перехода к старому сообщению)
    if (_hasNewer && !_loadingMore && minIdx <= 5) {
      _loadNewer();
    }

    if (!_loadingMore && !_noMore && !_offlineEnd && maxIdx >= _msgs.length - 15) {
      _loadOlder();
    }
  }

  Future<void> _loadOlder() async {
    if (_loadingMore || _noMore || _offlineEnd) return;
    
    final validMsgs = _msgs.where((m) => !m.isPending).toList();
    if (validMsgs.isEmpty) return; 
    
    setState(() => _loadingMore = true);
    try {
      final lastId = validMsgs.last.id;
      List<Message> older = [];
      if (_wsService.hasInternet) {
        older = await _chatService.loadMessages(_myUsername, widget.contact, beforeId: lastId);
        if (older.length < 50) _noMore = true;
      } else {
        older = await DbService().getMessages(_myUsername, widget.contact, beforeId: lastId, limit: 50);
        if (older.length < 50) _offlineEnd = true;
      }
      if (mounted && older.isNotEmpty) _mergeMessages(older);
    } catch (_) {
      if (mounted) setState(() => _offlineEnd = true);
    } finally {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  Future<void> _restorePendingMessages() async {
    final pendingMsgs = await DbService().getPendingMessagesFor(_myUsername, widget.contact);
    if (!mounted || pendingMsgs.isEmpty) return;

    bool changed = false;
    for (var p in pendingMsgs) {
      if (!_msgs.any((m) => m.id == p.id)) {
        _msgs.add(p);
        changed = true;
      }
    }
    
    if (changed) {
      setState(() {
        _msgs.sort((a, b) { 
          int cmp = b.timestamp.compareTo(a.timestamp); 
          if (cmp == 0) return b.id.compareTo(a.id); 
          return cmp; 
        });
      });
    }
  }

  void _scrollToBottom() async {
    if (_hasNewer) {
      setState(() { 
        _msgs.clear(); 
        _hasNewer = false; 
        _loadingMore = true; 
      });
      
      await _restorePendingMessages();
      
      await _fetchRemoteMessages(); 
      setState(() => _loadingMore = false);
      await Future.delayed(const Duration(milliseconds: 50));
    }
    
    if (_itemScrollCtrl.isAttached) {
      final positions = _itemPositionsListener.itemPositions.value;
      int minIdx = positions.isNotEmpty ? positions.map((e) => e.index).reduce(math.min) : 0;
      
      // Если мы далеко наверху (больше 6 сообщений) — мгновенно прыгаем на 0, чтобы скролл не завис по пути
      if (minIdx > 6) {
        _itemScrollCtrl.jumpTo(index: 0, alignment: 0.0);
      } else {
        await _itemScrollCtrl.scrollTo(
          index: 0,
          alignment: 0.0,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic
        );
      }
    }

    if (mounted) {
      setState(() {
        _atBottom = true;
        if (_unreadWhileUp > 0 && _isActive && !_hasNewer) {
          _lastReadIdOnOpen = _firstUnreadIdWhileUp > 0 ? _firstUnreadIdWhileUp - 1 : 0;
          _unreadWhileUp = 0;
          _firstUnreadIdWhileUp = 0;
          _sendReadForNewestIncoming();
          _chatService.markChatRead(widget.contact);
          
          Timer(const Duration(seconds: 5), () {
            if (mounted) setState(() => _lastReadIdOnOpen = 0);
          });
        }
      });
    }
  }

  Future<void> _loadNewer() async {
    if (_loadingMore || !_hasNewer) return;
    setState(() => _loadingMore = true);
    try {
      final newestId = _msgs.first.id;
      final newer = await _chatService.loadMessages(_myUsername, widget.contact, afterId: newestId);
      
      if (!mounted) return;
      if (newer.isEmpty || newer.length < 50) {
        setState(() { _hasNewer = false; });
        await _restorePendingMessages();
      }
      
      if (newer.isNotEmpty) {
        setState(() {
          _msgs.insertAll(0, newer);
          _msgs.sort((a, b) { int cmp = b.timestamp.compareTo(a.timestamp); if (cmp == 0) return b.id.compareTo(a.id); return cmp; });
        });
      }
    } catch (_) {}
    if (mounted) setState(() => _loadingMore = false);
  }

  Future<void> _jumpToMsg(int id, [Message? src]) async {
    final jumpId = ++_currentJumpId;
    _isJumping = true; 
    
    try {
      int idx = _msgs.indexWhere((m) => m.id == id);
      
      if (idx == -1) {
        List<Message> chunk = [];
        
        if (_wsService.hasInternet) {
           try {
             final older = await _chatService.loadMessages(_myUsername, widget.contact, beforeId: id + 1);
             final newer = await _chatService.loadMessages(_myUsername, widget.contact, afterId: id);
             chunk = [...newer, ...older];
           } catch (_) {}
        } else {
           final older = await DbService().getMessages(_myUsername, widget.contact, beforeId: id + 1, limit: 50);
           final newer = await DbService().getMessages(_myUsername, widget.contact, afterId: id, limit: 50);
           chunk = [...newer, ...older];
        }
        
        if (mounted && jumpId == _currentJumpId && chunk.isNotEmpty) {
           setState(() { 
             chunk.sort((a, b) => b.timestamp.compareTo(a.timestamp));
             _msgs = chunk; 
             _hasNewer = true; 
             _atBottom = false; 
           });
           await Future.delayed(const Duration(milliseconds: 50));
           idx = _msgs.indexWhere((m) => m.id == id);
        }
      }

      if (jumpId != _currentJumpId || !mounted) return;

      if (idx >= 0) {
        if (_itemScrollCtrl.isAttached) {
          _itemScrollCtrl.jumpTo(index: idx, alignment: 0.5);
          
          setState(() => _highlightedMsgId = id);
          Timer(const Duration(seconds: 4), () { 
            if (mounted && _highlightedMsgId == id) setState(() => _highlightedMsgId = null); 
          });
        }
      } else { 
        showSnackBar(context, 'Сообщение не найдено'); 
      }
    } finally { 
      if (jumpId == _currentJumpId) { 
        await Future.delayed(const Duration(milliseconds: 300));
        _isJumping = false; 
      } 
    }
  }

  void _openMediaViewer(Message initialMsg, [String? specificUrl]) {
    final List<Message> flattenedMedia = [];
    for (var m in _msgs.reversed) {
      if (m.hasMedia && (m.isImage || m.isVideo)) {
        if (m.mediaUrl.contains('|')) {
          final urls = m.mediaUrl.split('|');
          final types = m.mediaType.split('|');
          for (int i = 0; i < urls.length; i++) {
            final t = i < types.length ? types[i] : '';
            if (t.startsWith('image/') || t.startsWith('video/')) {
              flattenedMedia.add(Message(
                id: m.id, sender: m.sender, receiver: m.receiver, text: m.text,
                mediaUrl: urls[i], mediaType: t, timestamp: m.timestamp, isPending: m.isPending
              ));
            }
          }
        } else {
          flattenedMedia.add(m);
        }
      }
    }
    
    int initialIndex = 0;
    if (specificUrl != null) {
      initialIndex = flattenedMedia.indexWhere((m) => m.id == initialMsg.id && (m.mediaUrl == specificUrl || '${AppConstants.baseUrl}${m.mediaUrl}' == specificUrl));
    } else {
      initialIndex = flattenedMedia.indexWhere((m) => m.id == initialMsg.id);
    }
    if (initialIndex < 0) initialIndex = 0;
    
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => MediaViewer(
      mediaMessages: flattenedMedia, 
      initialIndex: initialIndex, 
      baseUrl: AppConstants.baseUrl
    )));
  }

  int _getOldestUnreadIdx() {
    final boundary = _lastReadIdOnOpen > 0 ? _lastReadIdOnOpen : (_firstUnreadIdWhileUp > 0 ? _firstUnreadIdWhileUp - 1 : 0);
    if (boundary == 0) return -1;
    
    for (int i = _msgs.length - 1; i >= 0; i--) {
      final m = _msgs[i];
      if (!_isMe(m.sender) && m.id > boundary) {
        return i;
      }
    }
    return -1;
  }

  bool _isFirstUnread(int idx) {
    return idx == _getOldestUnreadIdx();
  }

  void _showNicknameDialog() {
    final chat = _chatService.chats.firstWhere((c) => c.contact.toLowerCase() == widget.contact.toLowerCase(), orElse: () => Chat(contact: widget.contact));
    final ctrl = TextEditingController(text: chat.nickname);
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AppColors.surface, title: const Text('Личное имя', style: TextStyle(color: AppColors.white)),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Это имя будет видно только вам', style: TextStyle(color: AppColors.txt3, fontSize: 13)), const SizedBox(height: 16),
          TextField(controller: ctrl, style: const TextStyle(color: AppColors.txt), decoration: InputDecoration(hintText: widget.contact, filled: true, fillColor: AppColors.bg3, border: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: BorderSide.none)), autofocus: true),
        ]),
        actions: [
          TextButton(onPressed: () async { await _authService.updateNickname(widget.contact, null); final idx = _chatService.chats.indexWhere((c) => c.contact.toLowerCase() == widget.contact.toLowerCase()); if (idx >= 0) _chatService.chats[idx].nickname = ''; _chatService.notifyListeners(); if (mounted) Navigator.pop(context); }, child: const Text('Очистить', style: TextStyle(color: AppColors.red2))),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена', style: TextStyle(color: AppColors.txt3))),
          ElevatedButton(onPressed: () async { await _authService.updateNickname(widget.contact, ctrl.text.trim()); final idx = _chatService.chats.indexWhere((c) => c.contact.toLowerCase() == widget.contact.toLowerCase()); if (idx >= 0) _chatService.chats[idx].nickname = ctrl.text.trim(); _chatService.notifyListeners(); if (mounted) Navigator.pop(context); }, child: const Text('Сохранить')),
        ],
      ),
    );
  }

  void _deleteMessage(Message msg) {
    if (msg.isPending) {
      _mediaSync.cancelUpload(msg.id);
      _chatService.cancelPendingMessage(msg.id);
      setState(() => _msgs.removeWhere((m) => m.id == msg.id));
      DbService().deletePendingMessageById(msg.id);
      _chatService.updateChatLastMsgFromDb(widget.contact, _myUsername);
      if (msg.mediaUrl.isNotEmpty && !msg.mediaUrl.startsWith('http') && !msg.mediaUrl.startsWith('/media/')) {
        String cleanPath = msg.mediaUrl.replaceAll('?compress=true', '');
        final f = File(cleanPath);
        if (f.existsSync() && (cleanPath.contains('file_picker') || cleanPath.contains('image_picker') || cleanPath.contains('voice_') || cleanPath.contains('cmp_') || cleanPath.contains('share_') || cleanPath.contains('dl_') || cleanPath.contains('shared_uploads'))) try { f.deleteSync(); } catch (_) {}
      }
    } else {
      setState(() => _msgs.removeWhere((m) => m.id == msg.id));
      _chatService.deleteMessageGlobally(msg.id, _myUsername);
      DbService().queuePendingAction('del', msg.id, widget.contact);
      if (_wsService.connected) {
        _wsService.send({'type': 'del', 'id': msg.id, 'target': widget.contact});
        DbService().deletePendingActionsForMsg(msg.id, type: 'del');
      }
    }
  }

  void _copySelectedMessages() {
    final selected = _msgs.where((m) => _selectedMsgs.containsKey(m.id)).toList();
    selected.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    final List<String> texts = selected.where((m) => m.text.isNotEmpty).map((m) => m.text).toList();
    if (texts.isNotEmpty) { Clipboard.setData(ClipboardData(text: texts.join('\n\n'))); showSnackBar(context, 'Скопировано'); } else { showSnackBar(context, 'Нет текста для копирования'); }
    setState(() => _selectedMsgs.clear());
  }

  void _createPublicShareLink() async {
    final ids = _selectedMsgs.keys.toList();
    if (ids.isEmpty) return;
    try {
      final res = await ApiClient().dio.post('/api/share', data: {'ids': ids});
      final token = res.data['token'];
      final link = '${AppConstants.baseUrl}/share/$token';
      Clipboard.setData(ClipboardData(text: link));
      if (mounted) showSnackBar(context, 'Ссылка скопирована');
      setState(() => _selectedMsgs.clear());
    } catch (_) {
      if (mounted) showSnackBar(context, 'Ошибка создания ссылки', isError: true);
    }
  }

  void _showForwardDialog(List<Message> messages) {
    final chats = _chatService.chats;
    final selectedContacts = <String>{};
    String searchQuery = '';
    
    showModalBottomSheet(
      context: context, backgroundColor: AppColors.surface, isScrollControlled: true, shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (BuildContext ctx, StateSetter setModalState) {
            final filtered = chats.where((c) => c.effectiveName.toLowerCase().contains(searchQuery.toLowerCase())).toList();
            return SafeArea(
              child: SizedBox(
                height: MediaQuery.of(context).size.height * 0.75,
                child: Column(
                  children: [
                    Container(width: 40, height: 5, margin: const EdgeInsets.symmetric(vertical: 12), decoration: BoxDecoration(color: AppColors.border2, borderRadius: BorderRadius.circular(2.5))),
                    Padding(padding: const EdgeInsets.all(16.0), child: Text('Переслать (${messages.length})', style: const TextStyle(color: AppColors.white, fontSize: 18, fontWeight: FontWeight.bold))),
                    Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: TextField(style: const TextStyle(color: AppColors.txt), decoration: InputDecoration(hintText: 'Поиск чата...', prefixIcon: const Icon(Icons.search_rounded, color: AppColors.txt3),
filled: true, fillColor: AppColors.surface2, border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none)), onChanged: (v) => setModalState(() => searchQuery = v))),
                    const SizedBox(height: 12),
                    Expanded(
                      child: ListView.builder(
                        itemCount: filtered.length,
                        itemBuilder: (_, i) {
                          final c = filtered[i]; final isSel = selectedContacts.contains(c.contact);
                          return Material(color: Colors.transparent, child: ListTile(
                            leading: AvatarWidget(username: c.contact, avatarUrl: c.avatarUrl(AppConstants.baseUrl), radius: 24, size: 48),
                            title: Text(c.effectiveName, style: const TextStyle(color: AppColors.white, fontWeight: FontWeight.w600)),
                            trailing: isSel ? const Icon(Icons.check_circle_rounded, color: AppColors.green4) : const Icon(Icons.circle_outlined, color: AppColors.txt3),
                            onTap: () { setModalState(() { if (isSel) selectedContacts.remove(c.contact); else selectedContacts.add(c.contact); }); },
                          ));
                        }
                      )
                    ),
                    if (selectedContacts.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.all(16), decoration: const BoxDecoration(color: AppColors.surface2, border: Border(top: BorderSide(color: AppColors.border2))),
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(backgroundColor: AppColors.green4, minimumSize: const Size(double.infinity, 54), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24))),
                          onPressed: () { Navigator.pop(ctx); _forwardMessages(messages, selectedContacts.toList()); },
                          child: Text('Отправить (${selectedContacts.length})', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                        ),
                      )
                  ],
                ),
              ),
            );
          }
        );
      }
    );
  }

  void _forwardMessages(List<Message> msgsToForward, List<String> targets) {
    for (final target in targets) {
      for (final msg in msgsToForward) {
        final pending = Message(id: DateTime.now().millisecondsSinceEpoch + _msgCounter++, clientId: const Uuid().v4(), sender: _myUsername, receiver: target, text: msg.text, mediaUrl: msg.mediaUrl, mediaType: msg.mediaType, timestamp: DateTime.now(), isPending: true);
        _chatService.addPendingMessage(pending, _myUsername);
        if (target.toLowerCase() == widget.contact.toLowerCase()) {
          setState(() { _msgs.insert(0, pending); _msgs.sort((a, b) { int cmp = b.timestamp.compareTo(a.timestamp); if (cmp == 0) return b.id.compareTo(a.id); return cmp; }); });
        }
      }
    }
    if (targets.any((t) => t.toLowerCase() == widget.contact.toLowerCase()) && !_atBottom) _scrollToBottom();
    if (_wsService.connected) _chatService.syncPendingMessages(_wsService, _mediaSync);
    if (_selectionMode) setState(() => _selectedMsgs.clear());
    showSnackBar(context, 'Переслано');
  }

  void _sendMsg({bool silent = false}) async {
    String text = _textCtrl.text.trim();
    if (text.isEmpty && _editMsg == null && _attachments.isEmpty) return;

    String parsedMediaUrl = '';
    String parsedMediaType = '';

    if (_editMsg == null && _attachments.isEmpty) {
      final RegExp mediaRegExp = RegExp(r'(https?://[^\s]+)?/media/[^\s]+');
      final match = mediaRegExp.firstMatch(text);
      
      if (match != null) {
        String foundUrl = match.group(0)!;
        text = text.replaceFirst(foundUrl, '').replaceAll(RegExp(r'\s{2,}'), ' ').trim();
        
        if (foundUrl.startsWith('http')) {
          try {
            final uri = Uri.parse(foundUrl);
            parsedMediaUrl = uri.path; 
          } catch (_) {
            parsedMediaUrl = foundUrl;
          }
        } else {
          parsedMediaUrl = foundUrl;
        }

        String ext = parsedMediaUrl.split('.').last.toLowerCase();
        if (['jpg', 'jpeg', 'png', 'gif', 'webp'].contains(ext)) {
          parsedMediaType = 'image/jpeg';
        } else if (['mp4', 'webm', 'mov'].contains(ext)) {
          parsedMediaType = 'video/mp4';
        } else if (['mp3', 'ogg', 'wav', 'm4a', 'aac'].contains(ext)) {
          parsedMediaType = 'audio/mp4';
        } else {
          parsedMediaType = 'application/octet-stream';
        }
      }
    }

    if (_editMsg != null) {
      if (_attachments.isNotEmpty) {
        // Защита от двойного нажатия: пока идёт загрузка нового медиа, повторный
        // вызов _sendMsg() для этого же редактирования игнорируется, чтобы не
        // запускать два параллельных upload одного и того же сообщения.
        if (_isSendingEditMedia) return;
        _isSendingEditMedia = true;

        final editingMsg = _editMsg!;
        setState(() {
          final idx = _msgs.indexWhere((m) => m.id == editingMsg.id);
          if (idx >= 0) {
            _msgs[idx].isEditPending = true;
          }
        });

        // Показываем локальный (ещё не загруженный) файл прямо на пузыре сообщения —
        // это заставит MessageBubble нарисовать поверх него тот же прогресс-спиннер,
        // что и при обычной отправке, вместо старого медиа и вместо полноэкранного
        // showDialog, который блокировал чтение остального чата.
        final String localPreviewPath = _attachments.length == 1
            ? _attachments[0].file.path
            : _attachments.map((a) => a.file.path).join('|');
        _chatService.updatedPendingUrls[editingMsg.id] = localPreviewPath;
        setState(() {});

        List<String> finalUrls = [];
        List<String> finalTypes = [];
        try {
          for (final att in _attachments) {
            File fileToUpload = att.file;
            if (_compressMedia) {
              if (att.mimeType.startsWith('image/')) {
                fileToUpload = await _mediaSync.compressImage(att.file, msgId: editingMsg.id);
              } else if (att.mimeType.startsWith('video/')) {
                fileToUpload = await _mediaSync.compressVideo(att.file, editingMsg.id);
              }
              // После сжатия обновляем превью на сжатый файл, чтобы прогресс upload
              // считался для того же пути, что реально уходит на сервер.
              if (fileToUpload.path != att.file.path) {
                final updatedPaths = _attachments.length == 1
                    ? fileToUpload.path
                    : _attachments.map((a) => a.file.path == att.file.path ? fileToUpload.path : a.file.path).join('|');
                _chatService.updatedPendingUrls[editingMsg.id] = updatedPaths;
                if (mounted) setState(() {});
              }
            }
            final url = await _mediaSync.uploadFile(fileToUpload, msgId: editingMsg.id, fileKey: fileToUpload.path);
            if (url != null) {
              finalUrls.add(url);
              finalTypes.add(att.mimeType);
            }
          }
          if (finalUrls.isNotEmpty && mounted) {
            final combinedUrl = finalUrls.join('|');
            final combinedType = finalTypes.join('|');
            _wsService.send({'type': 'edit', 'id': editingMsg.id, 'text': text, 'target': widget.contact, 'media_url': combinedUrl, 'media_type': combinedType});
            setState(() {
              final idx = _msgs.indexWhere((m) => m.id == editingMsg.id);
              if (idx >= 0) {
                _msgs[idx].text = text; _msgs[idx].mediaUrl = combinedUrl; _msgs[idx].mediaType = combinedType; _msgs[idx].isEdited = !(_authService.me?.isAdmin ?? false); _msgs[idx].isEditPending = false; DbService().saveMessage(_msgs[idx]);
              }
            });
            _chatService.updateChatLastMsgLocally(widget.contact, text, editingMsg.id, _myUsername);
          } else if (mounted) {
            // Загрузка не удалась — снимаем индикатор "редактируется", чтобы
            // сообщение не зависло в состоянии ожидания навсегда.
            setState(() {
              final idx = _msgs.indexWhere((m) => m.id == editingMsg.id);
              if (idx >= 0) _msgs[idx].isEditPending = false;
            });
            showSnackBar(context, 'Не удалось заменить медиа', isError: true);
          }
        } finally {
          _chatService.updatedPendingUrls.remove(editingMsg.id);
          _isSendingEditMedia = false;
        }
      } else {
        _wsService.send({'type': 'edit', 'id': _editMsg!.id, 'text': text, 'target': widget.contact});
        DbService().queuePendingAction('edit', _editMsg!.id, widget.contact, payload: jsonEncode({'text': text}));
        if (_wsService.connected) {
          DbService().deletePendingActionsForMsg(_editMsg!.id, type: 'edit');
        }
        setState(() {
          final idx = _msgs.indexWhere((m) => m.id == _editMsg!.id);
          if (idx >= 0) { _msgs[idx].text = text; _msgs[idx].isEdited = !(_authService.me?.isAdmin ?? false); _msgs[idx].isEditPending = false; DbService().saveMessage(_msgs[idx]); }
        });
        _chatService.updateChatLastMsgLocally(widget.contact, text, _editMsg!.id, _myUsername);
      }
    } else {
      if (_attachments.isEmpty) {
        final clientId = const Uuid().v4();
        final pending = Message(id: DateTime.now().millisecondsSinceEpoch + _msgCounter++, clientId: clientId, sender: _myUsername, receiver: widget.contact, text: text, mediaUrl: parsedMediaUrl, mediaType: parsedMediaType, timestamp: DateTime.now(), isPending: true, replyToId: _replyMsg?.id);
        _chatService.addPendingMessage(pending, _myUsername);
        setState(() { _msgs.insert(0, pending); _msgs.sort((a, b) { int cmp = b.timestamp.compareTo(a.timestamp); if (cmp == 0) return b.id.compareTo(a.id); return cmp; }); });
        if (!_atBottom) _scrollToBottom();
        if (_wsService.connected) _chatService.syncPendingMessages(_wsService, _mediaSync, silent: silent);
      } else if (_attachments.length == 1) {
        final att = _attachments[0]; 
        String filePath = att.file.path;
        if (_compressMedia && (att.mimeType.startsWith('image/') || att.mimeType.startsWith('video/'))) {
           filePath += '?compress=true';
        }
        final pending = Message(id: DateTime.now().millisecondsSinceEpoch + _msgCounter++, clientId: const Uuid().v4(), sender: _myUsername, receiver: widget.contact, text: text, mediaUrl: filePath, mediaType: att.mimeType, timestamp: DateTime.now(), isPending: true, replyToId: _replyMsg?.id);
        _chatService.addPendingMessage(pending, _myUsername);
        setState(() { _msgs.insert(0, pending); _msgs.sort((a, b) { int cmp = b.timestamp.compareTo(a.timestamp); if (cmp == 0) return b.id.compareTo(a.id); return cmp; }); });
        if (!_atBottom) _scrollToBottom();
        if (_wsService.connected) _chatService.syncPendingMessages(_wsService, _mediaSync, silent: silent);
      } else {
        List<String> paths = [];
        List<String> types = [];
        
        for (final att in _attachments) {
          String filePath = att.file.path;
          if (_compressMedia && (att.mimeType.startsWith('image/') || att.mimeType.startsWith('video/'))) {
            filePath += '?compress=true';
          }
          paths.add(filePath);
          types.add(att.mimeType);
        }
        
        final combinedUrl = paths.join('|');
        final combinedType = types.join('|');
        final clientId = const Uuid().v4();
        
        final pending = Message(
          id: DateTime.now().millisecondsSinceEpoch + _msgCounter++,
          clientId: clientId, 
          sender: _myUsername, 
          receiver: widget.contact,
          text: text, 
          mediaUrl: combinedUrl, 
          mediaType: combinedType,
          timestamp: DateTime.now(), 
          isPending: true, 
          replyToId: _replyMsg?.id
        );
        
        _chatService.addPendingMessage(pending, _myUsername);
        
        setState(() { 
          _msgs.insert(0, pending); 
          _msgs.sort((a, b) { 
            int cmp = b.timestamp.compareTo(a.timestamp); 
            if (cmp == 0) return b.id.compareTo(a.id); 
            return cmp; 
          }); 
        });
        
        if (!_atBottom) {
          _scrollToBottom();
        }
        
        if (_wsService.connected) {
          _chatService.syncPendingMessages(_wsService, _mediaSync, silent: silent);
        }
      }
    }
    _textCtrl.clear(); _saveDraft(); _editMsg = null; _replyMsg = null; _attachments.clear(); _compressMedia = true; setState(() {});
  }

  void _onTextChanged(String v) {
    _typingTextDebounce?.cancel();
    _typingTextDebounce = Timer(const Duration(milliseconds: 300), () {
      if (!mounted) return; _wsService.send({'type': 'typing_text', 'target': widget.contact, 'text': v, 'status': 'typing'});
    });
  }

  Future<void> _pickFile() async {
    try {
      final result = await FilePicker.pickFiles(allowMultiple: true);
      if (!mounted || result == null) return;
      for (final f in result.files) { 
        if (f.path == null) continue; 
        _addAttachment(File(f.path!), f.extension ?? 'bin'); 
      }
    } catch (_) { 
      if (mounted) showSnackBar(context, 'Ошибка выбора файла', isError: true); 
    }
  }

  Future<void> _pickImage({bool camera = false}) async {
    try {
      if (camera) {
        final file = await _picker.pickImage(source: ImageSource.camera);
        if (file != null && mounted) {
          final ext = file.path.split('.').last.toLowerCase();
          _addAttachment(File(file.path), ext);
          _sendMsg(); 
        }
      } else {
        final files = await _picker.pickMultiImage();
        if (files.isNotEmpty && mounted) {
          for (var f in files) { 
            _addAttachment(File(f.path), f.path.split('.').last.toLowerCase()); 
          }
        }
      }
    } catch (_) { 
      if (mounted) showSnackBar(context, 'Ошибка выбора фото', isError: true); 
    }
  }

  void _showCameraSelection() {
    FocusScope.of(context).unfocus();
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (_) => SafeArea(
        child: Container(
          margin: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(24)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Text('Запись видеосообщения', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
              ),
              const Divider(height: 1, color: AppColors.border2),
              Material(
                color: Colors.transparent,
                child: ListTile(
                  leading: const Icon(Icons.camera_front_rounded, color: AppColors.green4),
                  title: const Text('Фронтальная камера', style: TextStyle(color: Colors.white)),
                  onTap: () { Navigator.pop(context); _openInAppCamera(CameraLensDirection.front); },
                ),
              ),
              const Divider(height: 1, color: AppColors.border2),
              Material(
                color: Colors.transparent,
                child: ListTile(
                  leading: const Icon(Icons.camera_rear_rounded, color: AppColors.green4),
                  title: const Text('Основная камера', style: TextStyle(color: Colors.white)),
                  onTap: () { Navigator.pop(context); _openInAppCamera(CameraLensDirection.back); },
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openInAppCamera(CameraLensDirection dir) async {
    final File? recordedFile = await Navigator.push(
      context,
      PageRouteBuilder(
        opaque: false,
        pageBuilder: (_, __, ___) => InAppCameraScreen(initialDirection: dir),
      ),
    );
    if (!mounted || recordedFile == null) return;
    _addAttachment(recordedFile, 'mp4');
    _sendMsg(); 
  }

  Future<void> _pickVideo({bool camera = false}) async {
    try {
      if (camera) {
        final File? recordedFile = await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const InAppCameraScreen()),
        );
        if (!mounted || recordedFile == null) return;
        _addAttachment(recordedFile, 'mp4');
        _sendMsg(); 
      } else {
        final result = await FilePicker.pickFiles(type: FileType.video, allowMultiple: true);
        if (!mounted || result == null) return;
        for (final f in result.files) {
          if (f.path == null) continue;
          _addAttachment(File(f.path!), f.extension ?? 'mp4');
        }
      }
    } catch (_) { 
      if (mounted) showSnackBar(context, 'Ошибка выбора видео', isError: true); 
    }
  }

  Future<void> _startRecording() async {
    if (_recording) return;
    try {
      final hasPermission = await _audioRecorder.hasPermission();
      if (!mounted) return;
      if (!hasPermission) { showSnackBar(context, 'Нет доступа к микрофону', isError: true); return; }
      final dir = await getTemporaryDirectory();
      _recPath = p.join(dir.path, 'voice_${DateTime.now().millisecondsSinceEpoch}.m4a');
      await _audioRecorder.start(const RecordConfig(encoder: AudioEncoder.aacLc), path: _recPath!);
      
      WakelockPlus.enable(); 
      
      _wsService.send({'type': 'typing_text', 'target': widget.contact, 'text': '', 'status': 'recording_audio'});
      setState(() { _recording = true; _recSeconds = 0; });
      _recTimer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() => _recSeconds++));
      HapticFeedback.mediumImpact();
    } catch (e) { if (mounted) showSnackBar(context, 'Ошибка записи: $e', isError: true); }
  }

  Future<void> _stopRecording() async {
    _recTimer?.cancel();
    final recSecs = _recSeconds;
    final path = await _audioRecorder.stop();
    
    WakelockPlus.disable(); 
    
    if (!mounted) return;
    setState(() => _recording = false);
    _wsService.send({'type': 'typing_text', 'target': widget.contact, 'text': '', 'status': ''});
    if (path != null && recSecs >= 1) {
      _addAttachment(File(path), 'm4a'); _sendMsg();
    } else if (path != null) {
      // случайное нажатие: запись короче секунды не отправляем
      try { File(path).deleteSync(); } catch (_) {}
    }
    HapticFeedback.mediumImpact();
  }

  Future<void> _cancelRecording() async {
    _recTimer?.cancel(); await _audioRecorder.cancel();
    
    WakelockPlus.disable(); 
    
    if (!mounted) return;
    setState(() => _recording = false);
    _wsService.send({'type': 'typing_text', 'target': widget.contact, 'text': '', 'status': ''});
  }

  void _showMsgMenu(Message msg) {
    final canEdit = (_isMe(msg.sender) && (_authService.me?.canEdit ?? false)) || (_authService.me?.isAdmin ?? false);
    showModalBottomSheet(
      context: context, backgroundColor: AppColors.surface,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(width: 40, height: 5, margin: const EdgeInsets.symmetric(vertical: 12), decoration: BoxDecoration(color: AppColors.border2, borderRadius: BorderRadius.circular(2.5))),
            Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.check_circle_outline_rounded, color: AppColors.green4), title: const Text('Выделить', style: TextStyle(color: AppColors.txt)), onTap: () { Navigator.pop(context); setState(() => _selectedMsgs[msg.id] = true); })),
            if (!msg.isPending) Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.share_rounded, color: AppColors.blue), title: const Text('Переслать', style: TextStyle(color: AppColors.txt)), onTap: () { Navigator.pop(context); _showForwardDialog([msg]); })),
            if (msg.text.isNotEmpty && !msg.isPending) Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.copy_rounded, color: AppColors.txt2), title: const Text('Копировать', style: TextStyle(color: AppColors.txt)), onTap: () { Clipboard.setData(ClipboardData(text: msg.text)); Navigator.pop(context); showSnackBar(context, 'Скопировано'); })),
            Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.reply_rounded, color: AppColors.green4), title: const Text('Ответить', style: TextStyle(color: AppColors.txt)), onTap: () { Navigator.pop(context); if (msg.isPending) { showSnackBar(context, 'Дождитесь отправки сообщения', isError: true); return; } setState(() => _replyMsg = msg); _focusNode.requestFocus(); })),
           if (canEdit) ...[
              const Divider(color: AppColors.border2, height: 1),
              Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.edit_rounded, color: AppColors.yellow), title: const Text('Редактировать текст', style: TextStyle(color: AppColors.txt)), onTap: () { Navigator.pop(context); if (msg.isPending) { showSnackBar(context, 'Дождитесь отправки сообщения', isError: true); return; } setState(() { _editMsg = msg; _textCtrl.text = msg.text; }); _focusNode.requestFocus(); })),
              if (msg.mediaUrl.isNotEmpty) Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.image_rounded, color: AppColors.blue), title: const Text('Заменить медиа', style: TextStyle(color: AppColors.txt)), onTap: () {
                Navigator.pop(context); 
                if (msg.isPending) { showSnackBar(context, 'Дождитесь отправки сообщения', isError: true); return; }
                setState(() { _editMsg = msg; _textCtrl.text = msg.text; });
                _showAttachMenu();
              })),
            ],
            if (canEdit || msg.isPending) ...[
              if (!canEdit) const Divider(color: AppColors.border2, height: 1),
              Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.delete_rounded, color: AppColors.red2), title: Text(msg.isPending ? 'Отменить отправку' : 'Удалить', style: const TextStyle(color: AppColors.red2)), onTap: () { Navigator.pop(context); _deleteMessage(msg); })),
            ],
          ],
        ),
      ),
    );
  }

  bool _isMe(String sender) => sender.toLowerCase() == _myUsername.toLowerCase();

  @override
  Widget build(BuildContext context) {
    context.watch<AuthService>(); 
    
    // ИСПРАВЛЕНИЕ 1: Следим за ChatService. Теперь после выхода из фона 
    // статус "в сети/офлайн" мгновенно обновится на актуальный.
    final chatService = context.watch<ChatService>();
    final freshMeta = chatService.chats.firstWhere(
      (c) => c.contact.toLowerCase() == widget.contact.toLowerCase(),
      orElse: () => _chatMeta ?? Chat(contact: widget.contact)
    );
    _chatMeta = freshMeta; // Обновляем ссылку, чтобы не терять локальные стейты

    final double maxBubbleWidth = MediaQuery.of(context).size.width * 0.82;

    return PopScope(
      canPop: true,
      onPopInvoked: (didPop) {
        // ИСПРАВЛЕНИЕ 2: Сохраняем черновик при системном жесте "Назад"
        _saveDraft();
        if (didPop && activeChat?.toLowerCase() == widget.contact.toLowerCase()) {
          activeChat = null;
          SharedPreferences.getInstance().then((p) => p.remove('active_chat'));
        }
      },
      child: Container(
        decoration: const BoxDecoration(gradient: AppColors.bgGradient),
        child: Scaffold(
        resizeToAvoidBottomInset: true, 
        backgroundColor: Colors.transparent, 
        appBar: _buildAppBar(freshMeta),
        body: SafeArea(
          bottom: false, 
          child: Stack(
            children: [
              Column(
                children: [
                  _buildNetworkBanner(),
                  Expanded(child: Stack(children: [ _buildMessageList(maxBubbleWidth), if (!_atBottom) Positioned(right: 12, bottom: 12, child: _buildScrollToBottomButton()) ])),
                  _buildLivePreview(),
                  if (_replyMsg != null || _editMsg != null) _buildActionBar(),
                  _buildInputBar(),
                ],
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }

  PreferredSizeWidget _buildAppBar(Chat chat) {
    String statusText = 'печатает...';
    if (chat.typingStatus == 'recording_audio') statusText = 'записывает голосовое...';
    else if (chat.typingStatus == 'recording_video') statusText = 'записывает видео...';
    else if (chat.typingStatus == 'uploading') statusText = 'отправляет файл...';

    bool canDeleteAll = true; bool hasTextToCopy = false; bool canForwardAll = true;

    if (_selectionMode) {
      final isAdmin = _authService.me?.isAdmin ?? false; final canEdit = _authService.me?.canEdit ?? false;
      for (final id in _selectedMsgs.keys) {
        final msgIdx = _msgs.indexWhere((m) => m.id == id);
        if (msgIdx >= 0) {
          final msg = _msgs[msgIdx];
          final canDeleteThis = (_isMe(msg.sender) && canEdit) || isAdmin;
          if (!canDeleteThis) canDeleteAll = false;
          if (msg.text.isNotEmpty && !msg.isPending) hasTextToCopy = true;
          if (msg.isPending) canForwardAll = false;
        }
      }
    }

    Widget titleContent; List<Widget> actionsContent;

    if (_selectionMode) {
      titleContent = Text('${_selectedMsgs.length} выбрано', style: const TextStyle(color: AppColors.white));
      actionsContent = [
        if (canForwardAll) IconButton(icon: const Icon(Icons.reply_rounded, color: AppColors.blue), onPressed: () { final selected = _msgs.where((m) => _selectedMsgs.containsKey(m.id)).toList(); selected.sort((a, b) => a.timestamp.compareTo(b.timestamp)); _showForwardDialog(selected); }),
        if (hasTextToCopy) IconButton(icon: const Icon(Icons.copy_rounded, color: AppColors.white), onPressed: _copySelectedMessages),
        IconButton(icon: const Icon(Icons.link_rounded, color: AppColors.green4), onPressed: _createPublicShareLink),
        if (canDeleteAll) IconButton(icon: const Icon(Icons.delete_rounded, color: AppColors.red2), onPressed: () { for (final id in _selectedMsgs.keys) { final msgIdx = _msgs.indexWhere((m) => m.id == id); if (msgIdx >= 0) _deleteMessage(_msgs[msgIdx]); } setState(() => _selectedMsgs.clear()); }),
      ];
    } else {
      titleContent = Row(
        children: [
          AvatarWidget(
            username: widget.contact, 
            avatarUrl: chat.avatarUrl(AppConstants.baseUrl), 
            size: 40, 
            radius: 20,
            onTap: () => _openChatDetails(),
          ), 
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
            Text(chat.effectiveName, style: const TextStyle(color: AppColors.white, fontWeight: FontWeight.bold, fontSize: 16), overflow: TextOverflow.ellipsis),
            Text(chat.typing ? statusText : (chat.isOnline ? 'в сети' : 'не в сети'), style: TextStyle(color: chat.typing || chat.isOnline ? AppColors.green4 : AppColors.txt3, fontSize: 13, fontStyle: chat.typing ? FontStyle.italic : FontStyle.normal)),
          ])),
        ],
      );
      actionsContent = [
        IconButton(icon: const Icon(Icons.search_rounded, size: 24), onPressed: () => _showMessageSearchSheet()),
        if (_authService.me?.canCall != false) ...[
          IconButton(icon: const Icon(Icons.phone_rounded, size: 24), onPressed: () => _startCall(false)),
          IconButton(icon: const Icon(Icons.videocam_rounded, size: 24), onPressed: () => _startCall(true)),
        ],
        IconButton(icon: const Icon(Icons.edit_rounded, size: 24), onPressed: _showNicknameDialog),
      ];
    }

    return AppBar(
      toolbarHeight: 64,
      backgroundColor: AppColors.surface2.withValues(alpha: 0.92), elevation: 0,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(bottom: Radius.circular(26)), side: BorderSide(color: Color(0x14FFFFFF))),
      flexibleSpace: ClipRect(child: BackdropFilter(filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20), child: Container(color: Colors.transparent))),
      leading: _selectionMode 
          ? IconButton(icon: const Icon(Icons.close_rounded), onPressed: () => setState(() => _selectedMsgs.clear())) 
          : IconButton(
              icon: const Icon(Icons.arrow_back_rounded), 
              onPressed: () {
                // ИСПРАВЛЕНИЕ 2: Сохраняем черновик при нажатии на стрелку в шапке
                _saveDraft();
                Navigator.of(context).pop();
              }
            ),
      title: titleContent, actions: actionsContent,
    );
  }

  void _showMessageSearchSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => _MessageSearchSheet(
        contact: widget.contact,
        onMessageSelected: (id, msg) {
          Navigator.pop(ctx);
          _jumpToMsg(id, msg);
        },
      ),
    );
  }

  void _openChatDetails() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => _ChatMediaSheet(
        contact: widget.contact,
        baseUrl: AppConstants.baseUrl,
      ),
    );
  }

  void _startCall(bool video) async {
    if (!_wsService.hasInternet || !_wsService.connected) {
      showSnackBar(context, 'Нет подключения к сети. Вызов невозможен.', isError: true);
      return;
    }
    final callService = context.read<CallService>();
    if (callService.status != CallStatus.idle || callService.isActionInProgress) { 
      showSnackBar(context, 'Дождитесь завершения действия', isError: true); 
      return; 
    }
    await callService.startCall(token: _authService.token!, contactUsername: widget.contact, video: video, wsSend: _wsService.send);
    if (mounted && callService.status != CallStatus.idle) {
      pushCallScreenIfNeeded();
    }
  }

  Widget _buildMessageList(double maxBubbleWidth) {
    return ScrollablePositionedList.builder(
      reverse: true, 
      itemScrollController: _itemScrollCtrl,
      itemPositionsListener: _itemPositionsListener,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16), 
      itemCount: _msgs.length + (_loadingMore || _offlineEnd || _noMore ? 1 : 0),
      itemBuilder: (_, i) {
        if (i == _msgs.length) {
          if (_loadingMore) return const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator(strokeWidth: 2.5, color: AppColors.green4)));
          if (_offlineEnd) return _buildOfflineEndIndicator();
          if (_noMore) return _buildStartOfChatIndicator();
          return const SizedBox.shrink();
        }
        final msgIdx = i; final msg = _msgs[msgIdx];
        final prevMsg = msgIdx < _msgs.length - 1 ? _msgs[msgIdx + 1] : null;
        final showDate = prevMsg == null || msg.timestamp.day != prevMsg.timestamp.day || msg.timestamp.month != prevMsg.timestamp.month;
        final isHighlighted = (!_isMe(msg.sender) && _lastReadIdOnOpen > 0 && msg.id > _lastReadIdOnOpen) || (!_isMe(msg.sender) && _firstUnreadIdWhileUp > 0 && msg.id >= _firstUnreadIdWhileUp) || _highlightedMsgId == msg.id;

        Key itemKey = _msgKeys.containsKey(msg.id) ? _msgKeys[msg.id]! : ValueKey(msg.id);
        final bool msgCanHtml = _isMe(msg.sender) ? (_authService.me?.canHtml ?? false) : _contactCanHtml;

        return Column(
          key: itemKey, crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (showDate) _buildDateSep(msg.timestamp), if (_isFirstUnread(msgIdx)) _buildUnreadSep(),
            _SwipeToReply(
              enabled: !(msgCanHtml && (msg.text.contains('<iframe') || msg.text.contains('t.me') || msg.text.contains('youtube'))),
              onReply: msg.isPending ? () { showSnackBar(context, 'Дождитесь отправки сообщения'); } : () => setState(() { _replyMsg = msg; _focusNode.requestFocus(); }),
              child: GestureDetector(
                onLongPress: () { HapticFeedback.mediumImpact(); if (_selectionMode) { setState(() { if (_selectedMsgs.containsKey(msg.id)) _selectedMsgs.remove(msg.id); else _selectedMsgs[msg.id] = true; }); } else { _showMsgMenu(msg); } },
                onTap: _selectionMode ? () => setState(() { if (_selectedMsgs.containsKey(msg.id)) _selectedMsgs.remove(msg.id); else _selectedMsgs[msg.id] = true; }) : null,
                child: MessageBubble(
                  message: msg, isMe: _isMe(msg.sender), canHtml: msgCanHtml,
                  replyMsg: msg.replyToId != null ? (_msgs.firstWhere((m) => m.id == msg.replyToId, orElse: () => _replyCache[msg.replyToId] ?? Message(id: 0, sender: '?', receiver: '', text: 'загрузка...', timestamp: DateTime.now()))) : null,
                  isSelected: _selectedMsgs.containsKey(msg.id), isHighlighted: isHighlighted,
                  onReply: () => setState(() { _replyMsg = msg; _focusNode.requestFocus(); }),
                  onEdit: () => setState(() { _editMsg = msg; _textCtrl.text = msg.text; _focusNode.requestFocus(); }),
                  onDelete: () => _deleteMessage(msg), 
                  onCancelMedia: (url) => _cancelSingleMedia(msg, url), 
                  onReplyTap: _jumpToMsg, onMediaTap: (m, url) => _openMediaViewer(m, url), meUsername: _myUsername, baseUrl: AppConstants.baseUrl,
                  maxWidth: maxBubbleWidth,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildOfflineEndIndicator() => GestureDetector(
    onTap: () {
      setState(() => _offlineEnd = false);
      _loadOlder();
    },
    child: Container(
      margin: const EdgeInsets.symmetric(vertical: 32, horizontal: 24), 
      padding: const EdgeInsets.all(24), 
      decoration: BoxDecoration(color: AppColors.surface2.withValues(alpha: 0.8), borderRadius: BorderRadius.circular(20)), 
      child: Column(
        children: const [
          Icon(Icons.cloud_off_rounded, color: AppColors.txt3, size: 40), 
          SizedBox(height: 16), 
          Text('Дальше только с сервера...', style: TextStyle(color: AppColors.txt, fontSize: 15, fontWeight: FontWeight.bold), textAlign: TextAlign.center), 
          SizedBox(height: 8), 
          Text('Ожидание сети. Нажмите для повтора', style: TextStyle(color: AppColors.txt3, fontSize: 13), textAlign: TextAlign.center)
        ]
      )
    )
  );

  Widget _buildStartOfChatIndicator() => Container(margin: const EdgeInsets.symmetric(vertical: 40), alignment: Alignment.center, child: Container(padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10), decoration: BoxDecoration(color: AppColors.surface2.withValues(alpha: 0.8), borderRadius: BorderRadius.circular(20)), child: const Text('ВЫ В НАЧАЛЕ ПЕРЕПИСКИ', style: TextStyle(color: AppColors.txt2, fontSize: 12, fontWeight: FontWeight.bold))));
  Widget _buildDateSep(DateTime dt) => Center(child: Container(margin: const EdgeInsets.symmetric(vertical: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6), decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.3), borderRadius: BorderRadius.circular(16)), child: Text('${dt.day.toString().padLeft(2,'0')} ${_getMonthName(dt.month)} ${dt.year}', style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w500))));
  String _getMonthName(int m) { const months = ['января','февраля','марта','апреля','мая','июня','июля','августа','сентября','октября','ноября','декабря']; return months[m - 1]; }
  
Widget _buildNetworkBanner() {
    if (_wsService.connected) return const SizedBox.shrink();
    return AnimatedContainer(
      duration: const Duration(milliseconds: 300), width: double.infinity, padding: const EdgeInsets.symmetric(vertical: 6), color: AppColors.surface2, alignment: Alignment.center,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.txt2)), const SizedBox(width: 10),
          Text(_wsService.hasInternet ? 'Подключение...' : 'Ожидание сети...', style: const TextStyle(color: AppColors.txt2, fontSize: 13, fontWeight: FontWeight.w500)),
        ],
      ),
    );
  }

  Widget _buildScrollToBottomButton() {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        FloatingActionButton(mini: true, backgroundColor: AppColors.surface2, foregroundColor: AppColors.txt, elevation: 4, onPressed: _scrollToBottom, child: const Icon(Icons.keyboard_arrow_down_rounded, size: 28)),
        if (_unreadWhileUp > 0) Positioned(top: -4, right: -4, child: Container(padding: const EdgeInsets.all(5), decoration: BoxDecoration(color: AppColors.green4, shape: BoxShape.circle, border: Border.all(color: AppColors.surface2, width: 2)), child: Text(_unreadWhileUp > 99 ? '99+' : _unreadWhileUp.toString(), style: const TextStyle(color: AppColors.bg, fontSize: 11, fontWeight: FontWeight.bold)))),
      ],
    );
  }

  Widget _buildUnreadSep() {
    return Center(child: Container(margin: const EdgeInsets.symmetric(vertical: 16), padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8), decoration: BoxDecoration(gradient: LinearGradient(colors: [AppColors.green4.withValues(alpha: 0.8), AppColors.green2.withValues(alpha: 0.8)]), borderRadius: BorderRadius.circular(20)), child: const Text('НОВЫЕ СООБЩЕНИЯ', style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 1.5))));
  }
  Widget _buildLivePreview() {
    String statusText = 'печатает...';
    if (_livePreviewStatus == 'recording_audio') statusText = '🎤 записывает голосовое';
    else if (_livePreviewStatus == 'recording_video') statusText = '📹 записывает видео';
    else if (_livePreviewStatus == 'uploading') statusText = '📎 отправляет файл';
    return AnimatedSize(
      duration: const Duration(milliseconds: 250), curve: Curves.easeOutCubic,
      child: !_showLivePreview ? const SizedBox(width: double.infinity) : ClipRect(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
          child: Container(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12), decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.4)),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                AvatarWidget(username: widget.contact, avatarUrl: _chatMeta?.avatarUrl(AppConstants.baseUrl) ?? '', size: 36, radius: 18), const SizedBox(width: 12),
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12), decoration: BoxDecoration(color: AppColors.surface2.withValues(alpha: 0.8), borderRadius: const BorderRadius.only(topLeft: Radius.circular(16), topRight: Radius.circular(16), bottomRight: Radius.circular(16), bottomLeft: Radius.circular(4))),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(_chatMeta?.effectiveName ?? widget.contact, style: const TextStyle(color: AppColors.green4, fontSize: 13, fontWeight: FontWeight.bold)), const SizedBox(height: 4),
                        if (_livePreviewText.isNotEmpty) Text(_livePreviewText, style: TextStyle(color: AppColors.txt.withValues(alpha: 0.8), fontSize: 15, fontStyle: FontStyle.italic), maxLines: 3, overflow: TextOverflow.ellipsis) else Text(statusText, style: const TextStyle(color: AppColors.green4, fontSize: 14, fontStyle: FontStyle.italic)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildActionBar() {
    final msg = _editMsg ?? _replyMsg; if (msg == null) return const SizedBox.shrink();
    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10), decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.5)),
          child: Row(
            children: [
              Icon(_editMsg != null ? Icons.edit_rounded : Icons.reply_rounded, color: AppColors.green4, size: 24), const SizedBox(width: 12),
              Container(width: 3, height: 40, color: AppColors.green4, margin: const EdgeInsets.only(right: 12)),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_editMsg != null ? 'Редактирование' : 'Ответ ${msg.sender}', style: const TextStyle(color: AppColors.green4, fontSize: 13, fontWeight: FontWeight.bold)), const SizedBox(height: 4),
                    Text(msg.text.isNotEmpty ? msg.text : 'Медиа', style: const TextStyle(color: AppColors.txt2, fontSize: 14), overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
              IconButton(icon: const Icon(Icons.close_rounded, color: AppColors.txt3, size: 24), onPressed: () => setState(() { _replyMsg = null; _editMsg = null; _textCtrl.clear(); })),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAttachmentsPreview() {
    if (_attachments.isEmpty) return const SizedBox.shrink();
    final hasCompressible = _attachments.any((a) => a.mimeType.startsWith('image/') || a.mimeType.startsWith('video/'));
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasCompressible)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 8, 0),
            child: Row(
              children: [
                const Icon(Icons.compress_rounded, color: AppColors.txt3, size: 16),
                const SizedBox(width: 6),
                const Expanded(child: Text('Сжимать медиа', style: TextStyle(color: AppColors.txt3, fontSize: 12))),
                Switch(
                  value: _compressMedia,
                  onChanged: (v) => setState(() => _compressMedia = v),
                  activeThumbColor: AppColors.green4,
                ),
              ],
            ),
          ),
        Container(
          height: 88, padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: ListView.builder(
            scrollDirection: Axis.horizontal, itemCount: _attachments.length,
            itemBuilder: (context, index) {
              final att = _attachments[index]; final isImg = att.mimeType.contains('image'); final isVid = att.mimeType.contains('video'); final isAud = att.mimeType.contains('audio');
              return Stack(
                children: [
                  Container(
                    margin: const EdgeInsets.only(right: 12), width: 68, height: 68, decoration: BoxDecoration(color: AppColors.surface2, borderRadius: BorderRadius.circular(18)),
                    child: ClipRRect(borderRadius: BorderRadius.circular(18), child: isImg ? Image.file(att.file, fit: BoxFit.cover) : Icon(isVid ? Icons.videocam_rounded : (isAud ? Icons.music_note_rounded : Icons.insert_drive_file_rounded), color: AppColors.txt2, size: 32)),
                  ),
                  Positioned(top: 4, right: 16, child: GestureDetector(onTap: () => setState(() => _attachments.removeAt(index)), child: Container(padding: const EdgeInsets.all(4), decoration: const BoxDecoration(color: Colors.black87, shape: BoxShape.circle), child: const Icon(Icons.close_rounded, color: Colors.white, size: 16)))),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildInputBar() {
    return Container(
      color: Colors.transparent,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildAttachmentsPreview(),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
              child: _recording ? _buildRecordingBar() : _buildNormalInputBar(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRecordingBar() {
    final mins = _recSeconds ~/ 60; final secs = _recSeconds % 60;
    return Row(
      children: [
        TweenAnimationBuilder<double>(tween: Tween(begin: 0, end: 1), duration: const Duration(seconds: 1), builder: (c, val, child) => Opacity(opacity: val > 0.5 ? 1 : 0, child: child), child: Container(width: 12, height: 12, margin: const EdgeInsets.only(left: 12), decoration: const BoxDecoration(color: AppColors.red2, shape: BoxShape.circle))),
        const SizedBox(width: 16), Text('$mins:${secs.toString().padLeft(2, '0')}', style: const TextStyle(color: AppColors.white, fontSize: 18, fontWeight: FontWeight.bold, fontFamily: 'monospace')), const Spacer(),
        TextButton(onPressed: _cancelRecording, child: const Text('Отмена', style: TextStyle(color: AppColors.txt3, fontSize: 16))), const SizedBox(width: 8),
        GestureDetector(onTap: _stopRecording, child: Container(width: 48, height: 48, decoration: const BoxDecoration(gradient: AppColors.bubbleGradient, shape: BoxShape.circle), child: const Icon(Icons.send_rounded, color: Colors.white, size: 22))),
      ],
    );
  }

  Widget _buildNormalInputBar() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              color: AppColors.surface2.withValues(alpha: 0.92),
              borderRadius: BorderRadius.circular(28),
              border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.35), blurRadius: 18, offset: const Offset(0, 6))],
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(icon: const Icon(Icons.add_circle_outline_rounded, color: AppColors.txt3, size: 26), onPressed: _showAttachMenu),
                Expanded(
                  child: TextField(
                    controller: _textCtrl, focusNode: _focusNode, maxLines: 5, minLines: 1, textCapitalization: TextCapitalization.sentences, style: const TextStyle(color: AppColors.txt, fontSize: 16),
                    decoration: const InputDecoration(hintText: 'Сообщение', hintStyle: TextStyle(color: AppColors.txt3, fontSize: 16), border: InputBorder.none, enabledBorder: InputBorder.none, focusedBorder: InputBorder.none, filled: false, contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 12), isDense: true),
                    onChanged: _onTextChanged,
                  ),
                ),
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _textCtrl,
                  builder: (context, value, child) {
                    final hasText = value.text.isNotEmpty || _editMsg != null || _attachments.isNotEmpty;
                    if (!hasText) return Row(mainAxisSize: MainAxisSize.min, children: [IconButton(icon: const Icon(Icons.camera_alt_rounded, color: AppColors.txt3, size: 24), onPressed: () => _pickImage(camera: true))]);
                    return const SizedBox(width: 8);
                  }
                ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 8),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _textCtrl,
          builder: (context, value, child) {
            final hasText = value.text.isNotEmpty || _editMsg != null || _attachments.isNotEmpty;
            if (hasText) return _buildSendButton();
            else return Row(mainAxisSize: MainAxisSize.min, children: [GestureDetector(onTap: () => _showCameraSelection(), child: Container(width: 48, height: 48, decoration: const BoxDecoration(gradient: AppColors.bubbleGradient, shape: BoxShape.circle), child: const Icon(Icons.videocam_rounded, color: Colors.white, size: 24))), const SizedBox(width: 8), GestureDetector(onTap: () => showSnackBar(context, 'Удерживайте для записи голоса'), onLongPress: _startRecording, child: Container(width: 48, height: 48, decoration: const BoxDecoration(gradient: AppColors.bubbleGradient, shape: BoxShape.circle), child: const Icon(Icons.mic_rounded, color: Colors.white, size: 24)))]);
          }
        ),
      ],
    );
  }

  Widget _buildSendButton() {
    final bool disabled = _isSendingEditMedia;
    return GestureDetector(
      onTap: disabled ? null : () => _sendMsg(silent: false),
      onLongPress: disabled ? null : _showSilentSheet,
      child: Container(
        width: 48, height: 48,
        decoration: BoxDecoration(gradient: disabled ? null : AppColors.bubbleGradient, color: disabled ? AppColors.green4.withValues(alpha: 0.5) : null, shape: BoxShape.circle, boxShadow: [BoxShadow(color: AppColors.green4.withValues(alpha: 0.4), blurRadius: 14, offset: const Offset(0, 4))]),
        child: disabled
            ? const Padding(padding: EdgeInsets.all(14), child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white))
            : Icon(_editMsg != null ? Icons.check_rounded : Icons.send_rounded, color: Colors.white, size: 22),
      ),
    );
  }

  void _showAttachMenu() {
    showModalBottomSheet(
      context: context,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(width: 40, height: 5, margin: const EdgeInsets.symmetric(vertical: 12), decoration: BoxDecoration(color: AppColors.border2, borderRadius: BorderRadius.circular(2.5))),
            Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.image_rounded, color: AppColors.green4), title: const Text('Галерея (фото)'), onTap: () { Navigator.pop(context); _pickImage(); })),
            Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.videocam_rounded, color: AppColors.green4), title: const Text('Галерея (видео)'), onTap: () { Navigator.pop(context); _pickVideo(); })),
            Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.camera_alt_rounded, color: AppColors.green4), title: const Text('Камера (фото)'), onTap: () { Navigator.pop(context); _pickImage(camera: true); })),
            Material(color: Colors.transparent, child: ListTile(leading: const Icon(Icons.insert_drive_file_rounded, color: AppColors.green4), title: const Text('Файл'), onTap: () { Navigator.pop(context); _pickFile(); })),
          ],
        ),
      ),
    );
  }

  void _showSilentSheet() {
    showModalBottomSheet(
      context: context,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(width: 40, height: 5, margin: const EdgeInsets.symmetric(vertical: 12), decoration: BoxDecoration(color: AppColors.border2, borderRadius: BorderRadius.circular(2.5))),
            const Padding(padding: EdgeInsets.only(bottom: 8), child: Text('СПОСОБ ОТПРАВКИ', style: TextStyle(color: AppColors.txt3, fontSize: 12, letterSpacing: 2, fontWeight: FontWeight.bold))),
            Material(color: Colors.transparent, child: ListTile(leading: Container(width: 44, height: 44, decoration: BoxDecoration(color: AppColors.green4, borderRadius: BorderRadius.circular(22)), child: const Icon(Icons.send_rounded, color: Colors.white)), title: const Text('Отправить', style: TextStyle(fontWeight: FontWeight.bold)), subtitle: const Text('С уведомлением для собеседника', style: TextStyle(fontSize: 13)), onTap: () { Navigator.pop(context); _sendMsg(); })),
            const Divider(),
            Material(color: Colors.transparent, child: ListTile(leading: Container(width: 44, height: 44, decoration: BoxDecoration(color: AppColors.surface2, borderRadius: BorderRadius.circular(22), border: Border.all(color: AppColors.border2)), child: const Icon(Icons.notifications_off_rounded, color: AppColors.txt2)), title: const Text('Без звука', style: TextStyle(fontWeight: FontWeight.bold)), subtitle: const Text('Без push-уведомления', style: TextStyle(fontSize: 13)), onTap: () { Navigator.pop(context); _sendMsg(silent: true); })),
          ],
        ),
      ),
    );
  }
}

class _SwipeToReply extends StatefulWidget {
  final Widget child;
  final VoidCallback onReply;
  final bool enabled;

  const _SwipeToReply({required this.child, required this.onReply, this.enabled = true});

  @override
  State<_SwipeToReply> createState() => _SwipeToReplyState();
}

class _SwipeToReplyState extends State<_SwipeToReply> with SingleTickerProviderStateMixin {
  double _dragExtent = 0.0;
  late AnimationController _controller;
  late Animation<double> _animation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 200));
    _animation = Tween<double>(begin: 0, end: 0).animate(_controller);
    _controller.addListener(() { setState(() { _dragExtent = _animation.value; }); });
  }

  @override
  void dispose() { _controller.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    return GestureDetector(
      onHorizontalDragUpdate: (details) {
        setState(() {
          _dragExtent += details.delta.dx;
          if (_dragExtent < -60) _dragExtent = -60;
          if (_dragExtent > 60) _dragExtent = 60;
        });
      },
      onHorizontalDragEnd: (details) {
        if (_dragExtent.abs() > 40) { widget.onReply(); HapticFeedback.lightImpact(); }
        _animation = Tween<double>(begin: _dragExtent, end: 0).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOut));
        _controller.forward(from: 0);
      },
      child: Stack(
        alignment: _dragExtent < 0 ? Alignment.centerRight : Alignment.centerLeft,
        children: [
          if (_dragExtent.abs() > 0)
            Positioned(
              right: _dragExtent < 0 ? 16 : null,
              left: _dragExtent > 0 ? 16 : null,
              child: Opacity(
                opacity: (_dragExtent.abs() / 60).clamp(0.0, 1.0),
                child: const Icon(Icons.reply_rounded, color: AppColors.green4, size: 24),
              ),
            ),
          Transform.translate(offset: Offset(_dragExtent, 0), child: widget.child),
        ],
      ),
    );
  }
}

class _ChatMediaSheet extends StatefulWidget {
  final String contact;
  final String baseUrl;

  const _ChatMediaSheet({required this.contact, required this.baseUrl});

  @override
  State<_ChatMediaSheet> createState() => _ChatMediaSheetState();
}

class _ChatMediaSheetState extends State<_ChatMediaSheet> {
  List<Map<String, dynamic>> _files = [];
  bool _loading = true;
  final _searchCtrl = TextEditingController();
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _loadFiles('');
  }

  void _loadFiles(String q) async {
    setState(() => _loading = true);
    final chatService = context.read<ChatService>();
    final files = await chatService.getChatMediaFiles(widget.contact, query: q);
    if (mounted) {
      setState(() {
        _files = files;
        _loading = false;
      });
    }
  }

  void _onSearch(String val) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 500), () => _loadFiles(val));
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _debounce?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return BackdropFilter(
      filter: ImageFilter.blur(sigmaX: 15, sigmaY: 15),
      child: Container(
        height: MediaQuery.of(context).size.height * 0.85,
        decoration: BoxDecoration(
          color: AppColors.surface.withValues(alpha: 0.85),
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          border: Border.all(color: Colors.white.withValues(alpha: 0.05)),
        ),
        child: Column(
          children: [
            Container(width: 40, height: 5, margin: const EdgeInsets.only(top: 12, bottom: 16), decoration: BoxDecoration(color: AppColors.border2, borderRadius: BorderRadius.circular(2.5))),
            const Text('Вложения', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
            
            Padding(
              padding: const EdgeInsets.all(16.0),
              child: TextField(
                controller: _searchCtrl,
                onChanged: _onSearch,
                style: const TextStyle(color: AppColors.txt),
                decoration: InputDecoration(
                  hintText: 'Поиск по имени...',
                  prefixIcon: const Icon(Icons.search, color: AppColors.txt3),
                  filled: true,
                  fillColor: AppColors.surface2.withValues(alpha: 0.5),
                  contentPadding: const EdgeInsets.symmetric(vertical: 0),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                ),
              ),
            ),

            Expanded(
              child: _loading 
                ? const Center(child: CircularProgressIndicator(color: AppColors.green4))
                : _files.isEmpty 
                  ? const Center(child: Text('Ничего не найдено', style: TextStyle(color: AppColors.txt3)))
                  : ListView.builder(
                      itemCount: _files.length,
                      itemBuilder: (ctx, i) {
                        final file = _files[i];
                        final rawUrl = file['url'] as String;
                        final url = rawUrl.startsWith('/') ? '${widget.baseUrl}$rawUrl' : rawUrl;
                        final name = file['name'] as String;
                        final sizeStr = DateHelpers.formatFileSize(file['size'] as num?);
                        final dateStr = DateHelpers.formatDateTime(file['timestamp'] as String?);
                        final type = file['type'] as String;

                        final isImg = type.contains('image');
                        final isVid = type.contains('video');

                        return ListTile(
                          leading: ClipRRect(
                            borderRadius: BorderRadius.circular(14),
                            child: Container(
                              width: 48, height: 48,
                              color: AppColors.surface2,
                              child: isImg 
                                ? CachedNetworkImage(imageUrl: url, fit: BoxFit.cover, memCacheWidth: 150)
                                : Icon(
                                    isVid ? Icons.videocam : Icons.insert_drive_file, 
                                    color: isVid ? AppColors.blue : AppColors.txt3, 
                                    size: 28
                                  )
                            ),
                          ),
                          title: Text(name, style: const TextStyle(color: Colors.white, fontSize: 14), maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text('$sizeStr • $dateStr', style: const TextStyle(color: AppColors.txt3, fontSize: 12)),
                          trailing: IconButton(
                            icon: const Icon(Icons.download, color: AppColors.green4),
                            iconSize: 24,
                            onPressed: () async {
                              final uri = Uri.parse(url);
                              if (await canLaunchUrl(uri)) launchUrl(uri, mode: LaunchMode.externalApplication);
                            },
                          ),
                          onTap: () {
                            if (isImg || isVid) {
                              Navigator.push(context, MaterialPageRoute(builder: (_) => MediaViewer(
                                url: url, type: isImg ? 'image' : 'video'
                              )));
                            } else {
                              final uri = Uri.parse(url);
                              canLaunchUrl(uri).then((can) {
                                if(can) launchUrl(uri, mode: LaunchMode.externalApplication);
                              });
                            }
                          },
                        );
                      }
                    ),
            )
          ],
        ),
      ),
    );
  }
}

class _MessageSearchSheet extends StatefulWidget {
  final String contact;
  final Function(int, Message) onMessageSelected;

  const _MessageSearchSheet({required this.contact, required this.onMessageSelected});

  @override
  State<_MessageSearchSheet> createState() => _MessageSearchSheetState();
}

class _MessageSearchSheetState extends State<_MessageSearchSheet> {
  final _searchCtrl = TextEditingController();
  List<Message> _results = [];
  bool _loading = false;
  Timer? _debounce;

  void _onSearch(String q) {
    _debounce?.cancel();
    if (q.isEmpty) {
      setState(() { _results = []; _loading = false; });
      return;
    }
    setState(() => _loading = true);
    _debounce = Timer(const Duration(milliseconds: 400), () async {
      final chatService = context.read<ChatService>();
      final res = await chatService.searchMessages(widget.contact, q);
      if (mounted) {
        setState(() { _results = res; _loading = false; });
      }
    });
  }

  Future<void> _pickDateAndJump() async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context, initialDate: now, firstDate: DateTime(2020), lastDate: now,
      locale: const Locale('ru'),
      builder: (context, child) => Theme(data: Theme.of(context).copyWith(colorScheme: const ColorScheme.dark(primary: AppColors.green4, onPrimary: Colors.white, surface: AppColors.surface, onSurface: AppColors.txt), dialogTheme: DialogThemeData(backgroundColor: AppColors.surface2)), child: child!),
    );
    if (date == null) return;

    setState(() { _loading = true; _results.clear(); _searchCtrl.clear(); });
    final targetLocal = DateTime(date.year, date.month, date.day);
    
    try {
      final chatService = context.read<ChatService>();
      final iso = targetLocal.toUtc().toIso8601String();
      final res = await chatService.loadMessages(context.read<AuthService>().me!.username, widget.contact, afterDate: iso);
      Message? target;
      if (res.isNotEmpty) {
        res.sort((a,b) => a.timestamp.compareTo(b.timestamp));
        target = res.first;
      } else {
        target = await DbService().getFirstMessageOnOrAfter(context.read<AuthService>().me!.username, widget.contact, iso);
      }
      
      if (!mounted) return;
      if (target != null) {
        widget.onMessageSelected(target.id, target);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('За эту дату сообщений нет'), backgroundColor: AppColors.red2));
      }
    } catch (_) { 
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Ошибка поиска'), backgroundColor: AppColors.red2));
    } finally { 
      if (mounted) setState(() => _loading = false); 
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _debounce?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    
    return BackdropFilter(
      filter: ImageFilter.blur(sigmaX: 15, sigmaY: 15),
      child: Container(
        height: MediaQuery.of(context).size.height * 0.85,
        padding: EdgeInsets.only(bottom: bottomInset),
        decoration: BoxDecoration(
          color: AppColors.surface.withValues(alpha: 0.85),
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          border: Border.all(color: Colors.white.withValues(alpha: 0.05)),
        ),
        child: Column(
          children: [
            Container(width: 40, height: 5, margin: const EdgeInsets.only(top: 12, bottom: 16), decoration: BoxDecoration(color: AppColors.border2, borderRadius: BorderRadius.circular(2.5))),
            const Text('Поиск в чате', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
            
            Padding(
              padding: const EdgeInsets.all(16.0),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _searchCtrl,
                      onChanged: _onSearch,
                      autofocus: true,
                      style: const TextStyle(color: AppColors.txt),
                      decoration: InputDecoration(
                        hintText: 'Текст сообщения...',
                        prefixIcon: const Icon(Icons.search, color: AppColors.txt3),
                        filled: true,
                        fillColor: AppColors.surface2.withValues(alpha: 0.5),
                        contentPadding: const EdgeInsets.symmetric(vertical: 0),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  GestureDetector(
                    onTap: _pickDateAndJump,
                    child: Container(
                      width: 48, height: 48,
                      decoration: BoxDecoration(
                        color: AppColors.surface2.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: const Icon(Icons.calendar_month_rounded, color: AppColors.green4),
                    ),
                  )
                ],
              ),
            ),

            Expanded(
              child: _loading 
                ? const Center(child: CircularProgressIndicator(color: AppColors.green4))
                : _searchCtrl.text.isEmpty
                  ? const Center(child: Text('Введите текст для поиска', style: TextStyle(color: AppColors.txt3)))
                  : _results.isEmpty 
                    ? const Center(child: Text('Ничего не найдено', style: TextStyle(color: AppColors.txt3)))
                    : ListView.builder(
                        itemCount: _results.length,
                        itemBuilder: (ctx, i) {
                          final m = _results[i];
                          return ListTile(
                            title: Text(m.text.isNotEmpty ? m.text : 'Вложение', maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(color: AppColors.txt, fontSize: 14)),
                            subtitle: Text(DateHelpers.formatDateTime(m.timestamp.toIso8601String()), style: const TextStyle(color: AppColors.txt3, fontSize: 12)),
                            onTap: () => widget.onMessageSelected(m.id, m),
                          );
                        }
                      ),
            )
          ],
        ),
      ),
    );
  }
}
