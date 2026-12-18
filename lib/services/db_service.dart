import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';
import '../models/chat.dart';
import '../models/message.dart';

class DbService {
  static final DbService _instance = DbService._internal();
  factory DbService() => _instance;
  DbService._internal();

  Database? _db;

  Future<Database> get db async {
    if (_db != null) return _db!;
    _db = await _initDb();
    return _db!;
  }

  Future<Database> _initDb() async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, 'messenger.db');
    return await openDatabase(
      path,
      version: 5,
      onCreate: _createTables,
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 4) {
          await db.execute('DROP TABLE IF EXISTS chats');
          await db.execute('DROP TABLE IF EXISTS messages');
          await db.execute('DROP TABLE IF EXISTS pending_actions');
        }
        await _createTables(db, newVersion);
        if (oldVersion < 5) {
          // Миграция v5: в кэше могли остаться «ложно прочитанные» сообщения
          // (см. баг с синими галочками). Чистим только серверный кэш — всё, что
          // ещё не отправлено (is_pending / is_edit_pending), остаётся нетронутым.
          // Актуальные статусы заново подтянутся с сервера при открытии чата.
          await db.execute(
            'DELETE FROM messages WHERE COALESCE(is_pending, 0) = 0 AND COALESCE(is_edit_pending, 0) = 0',
          );
        }
      },
    );
  }

  Future<void> _createTables(Database db, int version) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS chats (
        contact TEXT PRIMARY KEY,
        last_msg TEXT,
        last_time TEXT,
        last_sender TEXT,
        unread INTEGER,
        avatar TEXT,
        is_online INTEGER,
        display_name TEXT,
        nickname TEXT,
        last_read INTEGER,
        typing INTEGER,
        typing_text TEXT,
        typing_status TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS messages (
        id INTEGER PRIMARY KEY,
        client_id TEXT,
        sender TEXT,
        receiver TEXT,
        text TEXT,
        media_url TEXT,
        media_type TEXT,
        reply_to_id INTEGER,
        timestamp TEXT,
        is_read INTEGER,
        is_delivered INTEGER,
        is_edited INTEGER,
        is_deleted INTEGER,
        delivered_at TEXT,
        read_at TEXT,
        is_pending INTEGER,
        is_edit_pending INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS pending_actions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        type TEXT NOT NULL,
        msg_id INTEGER NOT NULL,
        target TEXT NOT NULL,
        payload TEXT,
        created_at TEXT
      )
    ''');
  }

  Future<void> saveChats(List<Chat> chats) async {
    final database = await db;
    final batch = database.batch();
    batch.delete('chats'); // <-- Очищаем кэш от удаленных "призраков"
    for (var chat in chats) {
      batch.insert('chats', chat.toDbMap(), conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<List<Chat>> getChats() async {
    final database = await db;
    final maps = await database.query('chats', orderBy: 'last_time DESC');
    return maps.map((m) => Chat.fromDbMap(m)).toList();
  }

  // Статусы доставки/прочтения могут только «расти»: delivered -> read.
  // Раньше любой ответ сервера (в том числе устаревший, пришедший позже
  // свежего события `read`) через ConflictAlgorithm.replace затирал более
  // новый локальный статус, из-за чего галочки мигали синим и возвращались
  // в серый. Теперь при записи мы берём максимум из «старого» и «нового».
  static void _mergeStatus(Map<String, dynamic> map, Map<String, Object?> old) {
    final oldRead = old['is_read'] == 1;
    final oldDelivered = old['is_delivered'] == 1;
    if (oldRead) {
      map['is_read'] = 1;
      map['is_delivered'] = 1;
    } else if (oldDelivered) {
      map['is_delivered'] = 1;
    }
  }

  Future<void> saveMessages(List<Message> messages) async {
    if (messages.isEmpty) return;
    final database = await db;
    await database.transaction((txn) async {
      final existing = <int, Map<String, Object?>>{};
      const chunkSize = 400; // лимит SQLite на число переменных в запросе
      for (var i = 0; i < messages.length; i += chunkSize) {
        final end = (i + chunkSize < messages.length) ? i + chunkSize : messages.length;
        final ids = messages.sublist(i, end).map((m) => m.id).toList();
        final rows = await txn.query(
          'messages',
          columns: ['id', 'is_read', 'is_delivered'],
          where: 'id IN (${List.filled(ids.length, '?').join(',')})',
          whereArgs: ids,
        );
        for (final r in rows) {
          final id = r['id'];
          if (id is int) existing[id] = r;
        }
      }
      final batch = txn.batch();
      for (final msg in messages) {
        final map = msg.toDbMap();
        final old = existing[msg.id];
        if (old != null) _mergeStatus(map, old);
        batch.insert('messages', map, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> saveMessage(Message msg) async {
    final database = await db;
    await database.transaction((txn) async {
      final map = msg.toDbMap();
      final rows = await txn.query(
        'messages',
        columns: ['is_read', 'is_delivered'],
        where: 'id = ?',
        whereArgs: [msg.id],
        limit: 1,
      );
      if (rows.isNotEmpty) _mergeStatus(map, rows.first);
      await txn.insert('messages', map, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<List<Message>> getMessages(String myUsername, String contact, {int limit = 50, int? beforeId, int? afterId}) async {
    final database = await db;
    String where = '((sender = ? AND receiver = ?) OR (sender = ? AND receiver = ?)) AND is_deleted = 0 AND is_pending = 0';
    List<dynamic> whereArgs = [myUsername, contact, contact, myUsername];

    if (beforeId != null) {
      where += ' AND id < ?';
      whereArgs.add(beforeId);
    }
    if (afterId != null) {
      where += ' AND id > ?';
      whereArgs.add(afterId);
    }

    final maps = await database.query(
      'messages',
      where: where,
      whereArgs: whereArgs,
      orderBy: afterId != null ? 'timestamp ASC' : 'timestamp DESC',
      limit: limit,
    );
    final result = maps.map((m) => Message.fromDbMap(m)).toList();
    if (afterId != null) {
      result.sort((a, b) => b.timestamp.compareTo(a.timestamp));
    }
    return result;
  }

  Future<List<Message>> getPendingMessagesFor(String myUsername, String contact) async {
    final database = await db;
    final maps = await database.query(
      'messages',
      where: 'is_pending = 1 AND ((sender = ? AND receiver = ?) OR (sender = ? AND receiver = ?))',
      whereArgs: [myUsername, contact, contact, myUsername],
      orderBy: 'timestamp DESC',
    );
    return maps.map((m) => Message.fromDbMap(m)).toList();
  }

  Future<Message?> getFirstMessageOnOrAfter(String myUsername, String contact, String isoDateUtc) async {
    final database = await db;
    final maps = await database.query(
      'messages',
      where: '((sender = ? AND receiver = ?) OR (sender = ? AND receiver = ?)) AND is_deleted = 0 AND is_pending = 0 AND timestamp >= ?',
      whereArgs: [myUsername, contact, contact, myUsername, isoDateUtc],
      orderBy: 'timestamp ASC',
      limit: 1,
    );
    if (maps.isEmpty) return null;
    return Message.fromDbMap(maps.first);
  }

  Future<void> deleteMessage(int id) async {
    final database = await db;
    await database.delete('messages', where: 'id = ?', whereArgs: [id]);
  }

  Future<void> deleteMessages(List<int> ids) async {
    if (ids.isEmpty) return;
    final database = await db;
    final batch = database.batch();
    for (final id in ids) {
      batch.delete('messages', where: 'id = ?', whereArgs: [id]);
    }
    await batch.commit(noResult: true);
  }

  Future<void> deletePendingMessageById(int id) async {
    final database = await db;
    await database.delete('messages', where: 'id = ? AND is_pending = 1', whereArgs: [id]);
  }

  Future<List<Message>> getPendingMessages() async {
    final database = await db;
    final maps = await database.query('messages', where: 'is_pending = 1', orderBy: 'timestamp ASC');
    return maps.map((m) => Message.fromDbMap(m)).toList();
  }

  Future<void> clearCache() async {
    final database = await db;
    await database.delete('chats');
    await database.delete('messages');
    // Иначе отложенные del/edit старого аккаунта уйдут от имени нового
    await database.delete('pending_actions');
  }

  Future<void> queuePendingAction(String type, int msgId, String target, {String? payload}) async {
    final database = await db;
    await database.insert('pending_actions', {
      'type': type,
      'msg_id': msgId,
      'target': target,
      'payload': payload,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  Future<List<Map<String, dynamic>>> getPendingActions() async {
    final database = await db;
    return database.query('pending_actions', orderBy: 'id ASC');
  }

  Future<void> deletePendingAction(int id) async {
    final database = await db;
    await database.delete('pending_actions', where: 'id = ?', whereArgs: [id]);
  }

  Future<void> deletePendingActionsForMsg(int msgId, {String? type}) async {
    final database = await db;
    if (type != null) {
      await database.delete('pending_actions', where: 'msg_id = ? AND type = ?', whereArgs: [msgId, type]);
    } else {
      await database.delete('pending_actions', where: 'msg_id = ?', whereArgs: [msgId]);
    }
  }
}
