class Chat {
  final String contact;
  String lastMsg;
  String lastTime;
  String lastSender;
  int unread;
  String avatar;
  bool isOnline;
  String displayName;
  String nickname;
  bool typing;
  bool lastRead; 
  String? typingText;
  String? typingStatus;
  
  Chat({
    required this.contact,
    this.lastMsg = '',
    this.lastTime = '',
    this.lastSender = '',
    this.unread = 0,
    this.avatar = '',
    this.isOnline = false,
    this.displayName = '',
    this.nickname = '',
    this.typing = false,
    this.lastRead = false,
    this.typingText,
    this.typingStatus,
  });
  
  factory Chat.fromJson(Map<String, dynamic> j) {
    return Chat(
      contact: j['contact'] ?? '',
      lastMsg: j['last_msg'] ?? '',
      lastTime: j['last_time'] ?? '',
      lastSender: j['last_sender'] ?? '',
      unread: (j['unread'] as num?)?.toInt() ?? 0,
      avatar: j['avatar'] ?? '',
      isOnline: j['is_online'] == true,
      displayName: j['display_name'] ?? '',
      nickname: j['nickname'] ?? '',
      lastRead: j['last_read'] == true,
    );
  }
  
  Map<String, dynamic> toDbMap() {
    return {
      'contact': contact,
      'last_msg': lastMsg,
      'last_time': lastTime,
      'last_sender': lastSender,
      'unread': unread,
      'avatar': avatar,
      'is_online': isOnline ? 1 : 0,
      'display_name': displayName,
      'nickname': nickname,
      'last_read': lastRead ? 1 : 0,
      'typing': typing ? 1 : 0,
      'typing_text': typingText ?? '',
      'typing_status': typingStatus ?? '',
    };
  }
  
  factory Chat.fromDbMap(Map<String, dynamic> map) {
    return Chat(
      contact: map['contact'] ?? '',
      lastMsg: map['last_msg'] ?? '',
      lastTime: map['last_time'] ?? '',
      lastSender: map['last_sender'] ?? '',
      unread: map['unread'] ?? 0,
      avatar: map['avatar'] ?? '',
      isOnline: map['is_online'] == 1,
      displayName: map['display_name'] ?? '',
      nickname: map['nickname'] ?? '',
      lastRead: map['last_read'] == 1,
      typing: map['typing'] == 1,
      typingText: map['typing_text'],
      typingStatus: map['typing_status'],
    );
  }
  
  String get effectiveName =>
      nickname.isNotEmpty ? nickname : (displayName.isNotEmpty ? displayName : contact);
      
  String avatarUrl(String baseUrl) {
    if (avatar.isEmpty) return ''; 
    if (avatar.startsWith('http')) return avatar;
    if (!avatar.startsWith('/')) return '$baseUrl/$avatar';
    return '$baseUrl$avatar';
  }
}