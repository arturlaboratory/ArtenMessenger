import 'dart:io';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import '../models/chat.dart';
import '../models/message.dart';
import '../models/user.dart';
import '../utils/api_client.dart';
import '../utils/constants.dart';
import '../utils/app_cache_manager.dart';
import '../utils/helpers.dart';
import 'db_service.dart';
import 'ws_service.dart';
import 'media_sync_service.dart';
import '../services/notification_service.dart' show activeChat, appInForeground;

class ChatService extends ChangeNotifier {
  final Map<int, String> updatedPendingUrls = {};
  List<Chat> chats = [];
  Map<String, bool> canHtmlCache = {};
  
  final Map<String, int> remoteUrlToPendingId = {}; 
  
  final Set<int> _processingIds = {};
  bool _isSyncing = false;
  bool _syncRequested = false;

  void cancelPendingMessage(int id) {
    _processingIds.remove(id);
  }

  void clearChats() {
    updatedPendingUrls.clear();
    chats.clear();
    canHtmlCache.clear();
    remoteUrlToPendingId.clear();
    _isSyncing = false;
    _syncRequested = false;
    _processingIds.clear();
    notifyListeners();
  }

  Future<List<Map<String, dynamic>>> getChatMediaFiles(String contact, {String query = ''}) async {
    try {
      final res = await ApiClient().dio.get(
        '/api/chats_media/${Uri.encodeComponent(contact)}',
        queryParameters: query.isNotEmpty ? {'q': query} : null,
      );
      return List<Map<String, dynamic>>.from(res.data);
    } catch (_) {
      return [];
    }
  }
  
  Future<void> loadCachedChats() async {
    try {
      final localChats = await DbService().getChats();
      if (localChats.isNotEmpty) { chats = localChats; notifyListeners(); }
    } catch (_) {}
  }

  Future<void> loadChats() async {
    try {
      final localChats = await DbService().getChats();
      if (localChats.isNotEmpty) { chats = localChats; notifyListeners(); }
    } catch (_) {}
    try {
      final res = await ApiClient().dio.get('/api/chats');
      chats = (res.data as List).map((e) => Chat.fromJson(e)).toList();
      await DbService().saveChats(chats);
      notifyListeners();
    } catch (_) {}
  }

  bool updateChatFromMessage(Map<String, dynamic> msg, String myUsername) {
    final sender = msg['sender'] ?? '';
    final receiver = msg['receiver'] ?? '';
    final contact = sender.toLowerCase() == myUsername.toLowerCase() ? receiver : sender;
    final idx = chats.indexWhere((c) => c.contact.toLowerCase() == contact.toLowerCase());
    
    String text = (msg['text'] as String?)?.isNotEmpty == true ? msg['text']! : 'Вложение';
    if (msg['media_type'] == 'call') text = '☎ Звонок';
    
    bool isNew = false;
    if (idx >= 0) {
      chats[idx].lastMsg = text;
      chats[idx].lastTime = msg['timestamp'] ?? '';
      chats[idx].lastSender = sender;
      
      bool isCurrentActive = appInForeground && activeChat?.toLowerCase() == contact.toLowerCase();
      if (sender.toLowerCase() != myUsername.toLowerCase() && !isCurrentActive) {
        if (msg['is_read'] != true) {
          chats[idx].unread++;
        }
      }
      
      final chat = chats.removeAt(idx);
      chats.insert(0, chat);
    } else {
      chats.insert(0, Chat(contact: contact, lastMsg: text, lastTime: msg['timestamp'] ?? '', lastSender: sender, unread: sender.toLowerCase() != myUsername.toLowerCase() ? 1 : 0));
      isNew = true;
    }
    
    DbService().saveMessage(Message.fromJson(msg));
    DbService().saveChats(chats);
    notifyListeners();

    if (sender.toLowerCase() == myUsername.toLowerCase()) {
      DbService().getPendingMessagesFor(myUsername, receiver).then((pendingMsgs) {
        final pendingId = remoteUrlToPendingId[msg['media_url'] ?? ''];
        
        // Сопоставление по приоритету: client_id -> id загрузки -> media_url -> (только
        // если сервер не вернул client_id) текст. Раньше все условия шли через ИЛИ, и два
        // одинаковых сообщения ("ок", "ок") путали друг друга: удалялось не то pending.
        final cid = (msg['client_id'] ?? '').toString();
        int pendingIdx = -1;
        if (cid.isNotEmpty) pendingIdx = pendingMsgs.lastIndexWhere((m) => m.clientId == cid);
        if (pendingIdx < 0 && pendingId != null) pendingIdx = pendingMsgs.lastIndexWhere((m) => m.id == pendingId);
        final echoUrl = (msg['media_url'] ?? '').toString();
        if (pendingIdx < 0 && echoUrl.isNotEmpty) pendingIdx = pendingMsgs.lastIndexWhere((m) => m.mediaUrl == echoUrl);
        final echoText = (msg['text'] ?? '').toString();
        if (pendingIdx < 0 && cid.isEmpty && echoText.isNotEmpty) pendingIdx = pendingMsgs.lastIndexWhere((m) => m.text == echoText);
        
        if (pendingIdx >= 0) {
          _processingIds.remove(pendingMsgs[pendingIdx].id);
          DbService().deletePendingMessageById(pendingMsgs[pendingIdx].id);
          remoteUrlToPendingId.remove(msg['media_url']);
        }
      });
    }
    return isNew;
  }

  bool addPendingMessage(Message msg, String myUsername) {
    DbService().saveMessage(msg);
    final contact = msg.receiver;
    final idx = chats.indexWhere((c) => c.contact.toLowerCase() == contact.toLowerCase());
    
    String text = msg.text.isNotEmpty ? msg.text : 'Вложение';
    if (msg.mediaType == 'call') text = '☎ Звонок';
    
    bool isNew = false;
    if (idx >= 0) {
      chats[idx].lastMsg = text;
      chats[idx].lastTime = msg.timestamp.toUtc().toIso8601String();
      chats[idx].lastSender = msg.sender;
      final chat = chats.removeAt(idx);
      chats.insert(0, chat);
    } else {
      chats.insert(0, Chat(contact: contact, lastMsg: text, lastTime: msg.timestamp.toUtc().toIso8601String(), lastSender: msg.sender, unread: 0));
      isNew = true;
    }
    DbService().saveChats(chats);
    notifyListeners();
    return isNew;
  }

  void markChatRead(String contact) {
    final idx = chats.indexWhere((c) => c.contact.toLowerCase() == contact.toLowerCase());
    if (idx >= 0 && chats[idx].unread > 0) { chats[idx].unread = 0; DbService().saveChats(chats); notifyListeners(); }
  }

  void updateLastRead(String contact) {
    final idx = chats.indexWhere((c) => c.contact.toLowerCase() == contact.toLowerCase());
    if (idx >= 0) { chats[idx].lastRead = true; DbService().saveChats(chats); notifyListeners(); }
  }

  Future<void> markMessageDelivered(int id) async {
    // Одним UPDATE и только «вверх»: delivered никогда не откатывается.
    final db = await DbService().db;
    await db.update(
      'messages',
      {'is_delivered': 1},
      where: 'id = ? AND COALESCE(is_delivered, 0) = 0',
      whereArgs: [id],
    );
  }

  // id > этого порога — локальный pending-id (DateTime.now().millisecondsSinceEpoch),
  // а не настоящий id сообщения с сервера. В квитанциях прочтения он недопустим.
  static const int _maxServerMessageId = 100000000000;

  /// Применяет квитанцию «прочитано» (событие `read` из WebSocket или push).
  ///
  /// Возвращает ник собеседника, который прочитал МОИ сообщения, либо null,
  /// если событие к чужим/моим собственным статусам отношения не имеет
  /// (эхо моего же `read`, id чужого чата, pending-id и т.п.) — в этом случае
  /// ничего в БД не меняется.
  ///
  /// Главное отличие от старой markMessagesReadUpTo / обработчика в ChatScreen:
  ///  * id сообщений на сервере сквозные для ВСЕХ чатов, поэтому «id <= X» без
  ///    привязки к конкретной паре (я -> собеседник) помечал прочитанными
  ///    сообщения из других чатов;
  ///  * квитанция учитывается, только если опорное сообщение (id) — это МОЁ
  ///    исходящее сообщение. Если оно входящее, значит читал я сам (эхо);
  ///  * pending-сообщения (ещё не ушедшие на сервер) никогда не затрагиваются.
  Future<String?> applyReadReceipt(Map<String, dynamic> data, String myUsername) async {
    if (myUsername.isEmpty) return null;
    final id = (data['id'] as num?)?.toInt();
    if (id == null || id <= 0 || id > _maxServerMessageId) return null;
    final me = myUsername.toLowerCase();

    // Эхо моего же read (например, с другого моего устройства) — игнорируем.
    final evSender = (data['sender'] ?? data['reader'] ?? data['from'] ?? '').toString();
    if (evSender.isNotEmpty && evSender.toLowerCase() == me) return null;

    // Событие read с target != я — это эхо МОЕГО прочтения с другого устройства
    // (например, открыл чат в веб-клиенте). Собеседник тут ни при чём — раньше мои
    // исходящие ложно становились «прочитанными» (синие галочки без прочтения).
    final evTarget = (data['target'] ?? '').toString();
    if (evTarget.isNotEmpty && evTarget.toLowerCase() != me) return null;

    final db = await DbService().db;
    String peer = '';
    final anchor = await db.query(
      'messages',
      columns: ['sender', 'receiver'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (anchor.isNotEmpty) {
        final aSender = (anchor.first['sender'] as String?) ?? '';
        final aReceiver = (anchor.first['receiver'] as String?) ?? '';
        // Опорное сообщение не моё -> это я прочитал сообщение собеседника.
        if (aSender.toLowerCase() != me) return null;
        peer = aReceiver;
      } else {
        // ИСПРАВЛЕНИЕ: Если опорного сообщения еще нет в БД (гонка потоков), 
        // ни в коем случае не продолжаем! Это приводило к ошибочному 
        // закрашиванию СВОИХ исходящих сообщений синими галочками.
        return null;
      }
      if (peer.isEmpty || peer.toLowerCase() == me) return null;

    await db.update(
      'messages',
      {'is_read': 1, 'is_delivered': 1},
      where: 'id <= ? AND LOWER(sender) = ? AND LOWER(receiver) = ? '
          'AND COALESCE(is_pending, 0) = 0 AND COALESCE(is_read, 0) = 0',
      whereArgs: [id, me, peer.toLowerCase()],
    );
    return peer;
  }

  void updatePresence(String username, bool isOnline) {
    final idx = chats.indexWhere((c) => c.contact.toLowerCase() == username.toLowerCase());
    if (idx >= 0) { chats[idx].isOnline = isOnline; notifyListeners(); }
  }

  void setTyping(String contact, bool typing, {String? text, String? status}) {
    final idx = chats.indexWhere((c) => c.contact.toLowerCase() == contact.toLowerCase());
    if (idx >= 0) { chats[idx].typing = typing; chats[idx].typingText = text; chats[idx].typingStatus = status; notifyListeners(); }
  }

  Future<List<Message>> loadMessages(String myUsername, String contact, {int? beforeId, int? afterId, String? afterDate, bool markRead = false}) async {
    final params = <String, dynamic>{};
    if (beforeId != null) params['before_id'] = beforeId;
    if (afterId != null) params['after_id'] = afterId;
    if (afterDate != null) params['after_date'] = afterDate;
    if (markRead) params['mark_read'] = 1;
    
    final res = await ApiClient().dio.get('/api/messages/${Uri.encodeComponent(contact)}', queryParameters: params);
    final remoteMsgs = (res.data as List).map((e) => Message.fromJson(e)).toList();
    await DbService().saveMessages(remoteMsgs);
    return remoteMsgs;
  }

  Future<List<Message>> searchMessages(String contact, String query) async {
    try {
      final res = await ApiClient().dio.get('/api/search_messages', queryParameters: {'with': contact, 'q': query});
      return (res.data as List).map((e) => Message.fromJson(e)).toList();
    } catch (_) { return []; }
  }

  Future<bool> getCanHtml(String username) async {
    if (canHtmlCache.containsKey(username.toLowerCase())) return canHtmlCache[username.toLowerCase()]!;
    try {
      final res = await ApiClient().dio.get('/api/canhtml', queryParameters: {'user': username});
      final v = res.data['can_html'] == true;
      canHtmlCache[username.toLowerCase()] = v;
      return v;
    } catch (_) { return false; }
  }

  Future<List<User>> searchUsers(String query) async {
    try {
      final res = await ApiClient().dio.get('/api/search', queryParameters: {'q': query});
      return (res.data as List).map((e) => User.fromJson(e)).toList();
    } catch (_) { return []; }
  }

  void resetSync() {
    _processingIds.clear();
    _isSyncing = false;
    _syncRequested = false;
  }

  Future<void> syncPendingMessages(WsService ws, MediaSyncService mediaSync, {bool silent = false}) async {
    final pending = await DbService().getPendingMessages();
    final fastMessages = pending.where((m) {
      if (_processingIds.contains(m.id)) return false;
      String url = m.mediaUrl.replaceAll('?compress=true', '');
      bool needsUpload = url.isNotEmpty && !url.startsWith('/media/') && !url.startsWith('http');
      return !needsUpload; 
    }).toList();

    for (final msg in fastMessages) {
      if (!ws.connected) break;
      _processingIds.add(msg.id);
      
      _processSingleMessage(msg, ws, mediaSync, silent).catchError((_) {
        _processingIds.remove(msg.id);
      });
    }

    if (_isSyncing) {
      _syncRequested = true;
      return;
    }
    _isSyncing = true;
    try {
      do {
        _syncRequested = false;
        final pendingSlow = await DbService().getPendingMessages();
        final slowMessages = pendingSlow.where((m) {
          if (_processingIds.contains(m.id)) return false;
          String url = m.mediaUrl.replaceAll('?compress=true', '');
          bool needsUpload = url.isNotEmpty && !url.startsWith('/media/') && !url.startsWith('http');
          return needsUpload;
        }).toList();
        
        final pool = <Future>[];
        for (final msg in slowMessages) {
          if (!ws.connected) break;
          
          final currentPending = await DbService().getPendingMessages();
          if (!currentPending.any((m) => m.id == msg.id)) continue;

          _processingIds.add(msg.id);
          pool.add(_processSingleMessage(msg, ws, mediaSync, silent).catchError((_) {
            _processingIds.remove(msg.id);
          }));

          if (pool.length >= 3) {
            await Future.wait(pool);
            pool.clear();
          }
        }
        if (pool.isNotEmpty) {
          await Future.wait(pool);
        }
      } while (_syncRequested && ws.connected);
    } finally { 
      _isSyncing = false; 
    }
  }

  bool _isSyncingActions = false;

  Future<void> syncPendingActions(WsService ws) async {
    if (_isSyncingActions || !ws.connected) return;
    _isSyncingActions = true;
    try {
      final actions = await DbService().getPendingActions();
      for (final a in actions) {
        if (!ws.connected) break;
        final actionId = a['id'] as int;
        final type = a['type'] as String? ?? '';
        final msgId = a['msg_id'] as int;
        final target = a['target'] as String? ?? '';
        if (target.isEmpty) { await DbService().deletePendingAction(actionId); continue; }

        if (type == 'del') {
          ws.send({'type': 'del', 'id': msgId, 'target': target});
        } else if (type == 'edit') {
          Map<String, dynamic> extra = {};
          final payload = a['payload'] as String?;
          if (payload != null && payload.isNotEmpty) {
            try { extra = jsonDecode(payload) as Map<String, dynamic>; } catch (_) {}
          }
          ws.send({'type': 'edit', 'id': msgId, 'target': target, ...extra});
        }
        await DbService().deletePendingAction(actionId);
      }
    } catch (_) {
    } finally { _isSyncingActions = false; }
  }

  Future<void> _processSingleMessage(Message msg, WsService ws, MediaSyncService mediaSync, bool silent) async {
    try {
      if (!ws.connected) return;
      
      // Запоминаем оригинальные пути, чтобы по ним итерироваться
      List<String> originalPaths = msg.mediaUrl.split('|');
      List<String> originalTypes = msg.mediaType.split('|');
      List<String> finalUrls = [];
      bool allUploaded = true;

      for (int i = 0; i < originalPaths.length; i++) {
        String p = originalPaths[i];
        String t = i < originalTypes.length ? originalTypes[i] : '';

        // ПРОВЕРКА 1: Был ли файл удален пользователем до начала
        final currentMsgUrl = updatedPendingUrls[msg.id] ?? msg.mediaUrl;
        if (!currentMsgUrl.contains(p)) continue;
        
        bool shouldCompress = false;
        if (p.endsWith('?compress=true')) {
          shouldCompress = true;
          p = p.replaceAll('?compress=true', '');
        }

        if (p.isEmpty || p.startsWith('/media/') || p.startsWith('http')) {
          if (p.isNotEmpty) finalUrls.add(p);
          continue;
        }

        final file = File(p);
        if (await file.exists()) {
          bool uploaded = false; int attempts = 0;
          File fileToUpload = file;
          
          if (shouldCompress) {
            if (t.startsWith('video/')) {
              fileToUpload = await mediaSync.compressVideo(file, msg.id);
            } else if (t.startsWith('image/')) {
              fileToUpload = await mediaSync.compressImage(file, msgId: msg.id);
            }
            
            if (!_processingIds.contains(msg.id)) return; 
            
            // ПРОВЕРКА 2: Не удалили ли пока сжимался
            final postCompUrl = updatedPendingUrls[msg.id] ?? msg.mediaUrl;
            if (!postCompUrl.contains(originalPaths[i])) continue;

            // БЕЗОПАСНАЯ ПОДМЕНА ПУТИ: берем актуальный массив и меняем путь в нем
            List<String> livePaths = postCompUrl.split('|');
            int liveIdx = livePaths.indexOf(originalPaths[i]);
            if (liveIdx != -1) {
              livePaths[liveIdx] = fileToUpload.path;
              msg.mediaUrl = livePaths.join('|');
              updatedPendingUrls[msg.id] = msg.mediaUrl;
              notifyListeners();
              await DbService().saveMessage(msg); 
            }
          }
          
          while (attempts < 3 && !uploaded) {
            if (!_processingIds.contains(msg.id)) return; 

            final preUploadUrl = updatedPendingUrls[msg.id] ?? msg.mediaUrl;
            if (!preUploadUrl.contains(originalPaths[i]) && !preUploadUrl.contains(fileToUpload.path)) {
              uploaded = true; // Считаем успешным, чтобы цикл пошел дальше
              break;
            }

            attempts++;
            try {
              final uploadedUrl = await mediaSync.uploadFile(fileToUpload, msgId: msg.id, fileKey: fileToUpload.path);
              if (!_processingIds.contains(msg.id)) return;
              
              if (uploadedUrl != null) {
                  final postUploadUrl = updatedPendingUrls[msg.id] ?? msg.mediaUrl;
                  if (!postUploadUrl.contains(originalPaths[i]) && !postUploadUrl.contains(fileToUpload.path)) {
                    uploaded = true; 
                    break; 
                  }

                  finalUrls.add(uploadedUrl);
                  remoteUrlToPendingId[uploadedUrl] = msg.id;

                  List<String> livePaths = postUploadUrl.split('|');
                  int liveIdx = livePaths.indexOf(fileToUpload.path);
                  if (liveIdx == -1) liveIdx = livePaths.indexOf(originalPaths[i]);
                  if (liveIdx != -1) {
                    livePaths[liveIdx] = uploadedUrl;
                    msg.mediaUrl = livePaths.join('|');
                    updatedPendingUrls[msg.id] = msg.mediaUrl;
                    notifyListeners();
                    await DbService().saveMessage(msg);
                  }
                  
                  try {
                  final fullUrl = '${AppConstants.baseUrl}$uploadedUrl';
                  final stream = fileToUpload.openRead();
                  String ext = 'bin';
                  if (uploadedUrl.contains('.')) {
                    ext = uploadedUrl.split('.').last;
                    if (ext.length > 10 || ext.contains('/')) ext = 'bin';
                  }
                  await AppCacheManager.instance.putFileStream(fullUrl, stream, fileExtension: ext);
                } catch (_) {}

                try {
                  final name = fileToUpload.uri.pathSegments.last;
                  if (name.startsWith('cmp_') || name.startsWith('share_') || name.startsWith('voice_')) {
                    if (await fileToUpload.exists()) await fileToUpload.delete();
                  }
                  if (file.path != fileToUpload.path) {
                    final origName = file.uri.pathSegments.last;
                    if (origName.startsWith('share_') || origName.startsWith('voice_')) {
                       if (await file.exists()) await file.delete();
                    }
                  }
                } catch (_) {}

                uploaded = true;
              } else {
                if (!_processingIds.contains(msg.id)) return;

                final checkCancelUrl = updatedPendingUrls[msg.id] ?? msg.mediaUrl;
                if (!checkCancelUrl.contains(originalPaths[i]) && !checkCancelUrl.contains(fileToUpload.path)) {
                  uploaded = true;
                  break;
                }

                await Future.delayed(Duration(seconds: attempts * 2));
              }
            } catch (_) { 
              if (!_processingIds.contains(msg.id)) return;

              final checkErrorUrl = updatedPendingUrls[msg.id] ?? msg.mediaUrl;
              if (!checkErrorUrl.contains(originalPaths[i]) && !checkErrorUrl.contains(fileToUpload.path)) {
                uploaded = true;
                break;
              }

              await Future.delayed(Duration(seconds: attempts * 2)); 
            }
          } // end while attempts
          
          if (!uploaded) {
            final finalCheckUrl = updatedPendingUrls[msg.id] ?? msg.mediaUrl;
            if (finalCheckUrl.contains(originalPaths[i]) || finalCheckUrl.contains(fileToUpload.path)) {
              allUploaded = false;
            }
          }

        } else {
          await DbService().deletePendingMessageById(msg.id);
          return;
        }
      } // end for loop

      if (!allUploaded) return;
      if (!_processingIds.contains(msg.id) || !ws.connected) return;

      final actualMsgUrl = updatedPendingUrls[msg.id] ?? msg.mediaUrl;
      if (actualMsgUrl.isEmpty && msg.text.isEmpty) {
         await DbService().deletePendingMessageById(msg.id);
         return;
      }

      ws.send({
        'type': 'msg', 
        'target': msg.receiver, 
        'text': msg.text,
        'client_id': msg.clientId, 
        if (finalUrls.isNotEmpty) 'media_url': finalUrls.join('|'),
        if (msg.mediaType.isNotEmpty) 'media_type': msg.mediaType,
        if (msg.replyToId != null) 'reply_to_id': msg.replyToId,
        if (silent) 'silent': true,
      });

    } finally {
      _processingIds.remove(msg.id);
    }
  }

  Future<void> _removeFileRobust(String url) async {
    await Future.delayed(const Duration(milliseconds: 500));
    try {
      final fileInfo = await AppCacheManager.instance.getFileFromCache(url);
      if (fileInfo != null && fileInfo.file.existsSync()) await fileInfo.file.delete();
    } catch (_) {}
    try { await AppCacheManager.instance.removeFile(url); } catch (_) {}
  }

  // media_url у сообщения может содержать несколько файлов через "|".
  // Раньше весь список склеивался в один «адрес» и кэш реально не чистился.
  void _evictMediaCache(String mediaUrl, {String keep = ''}) {
    final keepSet = keep.replaceAll('?compress=true', '').split('|').toSet();
    for (final raw in mediaUrl.replaceAll('?compress=true', '').split('|')) {
      final part = raw.trim();
      if (part.isEmpty || keepSet.contains(part)) continue;
      if (!part.startsWith('/media/') && !part.startsWith('http')) continue; // локальный файл
      final fullUrl = part.startsWith('/') ? '${AppConstants.baseUrl}$part' : part;
      _removeFileRobust(fullUrl);
      MediaLayoutCache.instance.remove(fullUrl);
    }
  }

  Future<void> deleteMessageGlobally(int id, [String myUsername = '']) async {
    final db = await DbService().db;
    final maps = await db.query('messages', where: 'id = ?', whereArgs: [id]);
    String? contact;
    
    if (maps.isNotEmpty) {
      final msg = Message.fromDbMap(maps.first);
      if (msg.mediaUrl.isNotEmpty) _evictMediaCache(msg.mediaUrl);
      if (myUsername.isNotEmpty) contact = msg.sender.toLowerCase() == myUsername.toLowerCase() ? msg.receiver : msg.sender;
    }
    
    await DbService().deleteMessage(id);
    _processingIds.remove(id);
    if (contact != null && contact.isNotEmpty) await updateChatLastMsgFromDb(contact, myUsername);
  }

  Future<void> editMessageGlobally(Map<String, dynamic> data, bool isAdmin, [String myUsername = '']) async {
    final id = (data['id'] as num?)?.toInt();
    if (id == null) return;
    final db = await DbService().db;
    final maps = await db.query('messages', where: 'id = ?', whereArgs: [id]);
    if (maps.isNotEmpty) {
      final msg = Message.fromDbMap(maps.first);
      final newMediaUrl = data['media_url'] ?? '';
      
      if (msg.mediaUrl.isNotEmpty && msg.mediaUrl != newMediaUrl) {
        _evictMediaCache(msg.mediaUrl, keep: newMediaUrl.toString());
      }
      
      msg.text = data['text'] ?? msg.text;
      
      // ДОБАВЛЕНО: Сохраняем новое время в глобальную базу данных
      if (data['timestamp'] != null) {
        try {
          String s = data['timestamp'].toString();
          if (!s.contains('Z') && !s.contains('+') && s.length > 10) s = '${s}Z';
          msg.timestamp = DateTime.parse(s).toLocal();
        } catch (_) {}
      }

      msg.mediaUrl = newMediaUrl;
      msg.mediaType = data['media_type'] ?? msg.mediaType;
      msg.isEdited = !isAdmin;
      await DbService().saveMessage(msg);

      if (myUsername.isNotEmpty) {
        final contact = msg.sender.toLowerCase() == myUsername.toLowerCase() ? msg.receiver : msg.sender;
        await updateChatLastMsgFromDb(contact, myUsername);
      }
    }
  }

  Future<void> updateChatLastMsgLocally(String contact, String newText, int msgId, String myUsername) async {
    final chatIdx = chats.indexWhere((c) => c.contact.toLowerCase() == contact.toLowerCase());
    if (chatIdx >= 0) {
      final latest = await DbService().getMessages(myUsername, contact, limit: 1);
      if (latest.isNotEmpty && latest.first.id == msgId) {
        if (latest.first.mediaType == 'call') {
          chats[chatIdx].lastMsg = '☎ Звонок';
        } else {
          chats[chatIdx].lastMsg = newText.isNotEmpty ? newText : 'Вложение';
        }
        await DbService().saveChats(chats);
        notifyListeners();
      }
    }
  }

  Future<void> updateChatLastMsgFromDb(String contact, String myUsername) async {
    final chatIdx = chats.indexWhere((c) => c.contact.toLowerCase() == contact.toLowerCase());
    if (chatIdx >= 0) {
      final latest = await DbService().getMessages(myUsername, contact, limit: 1);
      if (latest.isNotEmpty) {
        if (latest.first.mediaType == 'call') {
          chats[chatIdx].lastMsg = '☎ Звонок';
        } else {
          chats[chatIdx].lastMsg = latest.first.text.isNotEmpty ? latest.first.text : 'Вложение';
        }
        chats[chatIdx].lastTime = latest.first.timestamp.toUtc().toIso8601String();
        chats[chatIdx].lastSender = latest.first.sender;
      } else {
        chats[chatIdx].lastMsg = ''; chats[chatIdx].lastTime = ''; chats[chatIdx].lastSender = '';
      }
      await DbService().saveChats(chats);
      notifyListeners();
    }
  }
}
