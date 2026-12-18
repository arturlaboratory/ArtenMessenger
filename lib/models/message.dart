class Message {
  final int id;
  final String clientId;
  final String sender;
  final String receiver;
  String text;
  String mediaUrl;
  String mediaType;
  final int? replyToId;
  DateTime timestamp;
  bool isRead;
  bool isDelivered;
  bool isEdited;
  bool isDeleted;
  DateTime? deliveredAt;
  DateTime? readAt;
  bool isPending;
  bool isEditPending;

  Message({
    required this.id,
    this.clientId = '',
    required this.sender,
    required this.receiver,
    required this.text,
    this.mediaUrl = '',
    this.mediaType = '',
    this.replyToId,
    required this.timestamp,
    this.isRead = false,
    this.isDelivered = false,
    this.isEdited = false,
    this.isDeleted = false,
    this.deliveredAt,
    this.readAt,
    this.isPending = false,
    this.isEditPending = false,
  });

  factory Message.fromJson(Map<String, dynamic> j) {
    return Message(
      id: (j['id'] as num?)?.toInt() ?? 0,
      clientId: j['client_id'] ?? '',
      sender: j['sender'] ?? '',
      receiver: j['receiver'] ?? '',
      text: j['text'] ?? '',
      mediaUrl: j['media_url'] ?? '',
      mediaType: j['media_type'] ?? '',
      replyToId: (j['reply_to_id'] as num?)?.toInt(),
      timestamp: _parseDate(j['timestamp']),
      isRead: j['is_read'] == true,
      isDelivered: j['is_delivered'] == true,
      isEdited: j['is_edited'] == true,
      isDeleted: j['is_deleted'] == true,
      deliveredAt: j['delivered_at'] != null ? _parseDate(j['delivered_at']) : null,
      readAt: j['read_at'] != null ? _parseDate(j['read_at']) : null,
      isPending: j['is_pending'] == true || j['is_pending'] == 1,
      isEditPending: j['is_edit_pending'] == 1,
    );
  }

  Map<String, dynamic> toDbMap() {
    return {
      'id': id,
      'client_id': clientId,
      'sender': sender,
      'receiver': receiver,
      'text': text,
      'media_url': mediaUrl,
      'media_type': mediaType,
      'reply_to_id': replyToId,
      'timestamp': timestamp.toUtc().toIso8601String(),
      'is_read': isRead ? 1 : 0,
      'is_delivered': isDelivered ? 1 : 0,
      'is_edited': isEdited ? 1 : 0,
      'is_deleted': isDeleted ? 1 : 0,
      'delivered_at': deliveredAt?.toUtc().toIso8601String(),
      'read_at': readAt?.toUtc().toIso8601String(),
      'is_pending': isPending ? 1 : 0,
      'is_edit_pending': isEditPending ? 1 : 0,
    };
  }

  factory Message.fromDbMap(Map<String, dynamic> map) {
    return Message(
      id: map['id'] ?? 0,
      clientId: map['client_id'] ?? '',
      sender: map['sender'] ?? '',
      receiver: map['receiver'] ?? '',
      text: map['text'] ?? '',
      mediaUrl: map['media_url'] ?? '',
      mediaType: map['media_type'] ?? '',
      replyToId: map['reply_to_id'],
      timestamp: _parseDate(map['timestamp']),
      isRead: map['is_read'] == 1,
      isDelivered: map['is_delivered'] == 1,
      isEdited: map['is_edited'] == 1,
      isDeleted: map['is_deleted'] == 1,
      deliveredAt: map['delivered_at'] != null ? _parseDate(map['delivered_at']) : null,
      readAt: map['read_at'] != null ? _parseDate(map['read_at']) : null,
      isPending: map['is_pending'] == 1,
      isEditPending: map['is_edit_pending'] == 1,
    );
  }

  static DateTime _parseDate(dynamic v) {
    if (v == null) return DateTime.now();
    final s = v.toString();
    try {
      if (!s.contains('Z') && !s.contains('+') && s.length > 10) {
        return DateTime.parse('${s}Z').toLocal();
      }
      return DateTime.parse(s).toLocal();
    } catch (_) {
      return DateTime.now();
    }
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'client_id': clientId,
        'sender': sender,
        'receiver': receiver,
        'text': text,
        'media_url': mediaUrl,
        'media_type': mediaType,
        'reply_to_id': replyToId,
        'timestamp': timestamp.toUtc().toIso8601String(),
        'is_read': isRead,
        'is_delivered': isDelivered,
        'is_edited': isEdited,
        'is_deleted': isDeleted,
        'is_pending': isPending ? 1 : 0,
        'is_edit_pending': isEditPending ? 1 : 0,
      };

  bool get hasMedia => mediaUrl.isNotEmpty || mediaType == 'call';

  bool get isImage {
    if (mediaType.contains('image')) return true;
    final ext = mediaUrl.split('.').last.toLowerCase();
    return ['jpg', 'jpeg', 'png', 'gif', 'webp'].contains(ext);
  }

  bool get isAudio {
    if (mediaType.contains('audio')) return true;
    final ext = mediaUrl.split('.').last.toLowerCase();
    return ['mp3', 'ogg', 'wav', 'm4a', 'aac'].contains(ext);
  }

  bool get isVideo {
    if (isAudio) return false;
    if (mediaType.contains('video')) return true;
    final ext = mediaUrl.split('.').last.toLowerCase();
    return ['mp4', 'webm', 'mov'].contains(ext);
  }

  bool get isFile => mediaUrl.isNotEmpty && !isImage && !isVideo && !isAudio && mediaType != 'call';
}