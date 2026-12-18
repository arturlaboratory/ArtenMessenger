class User {
  final String username;
  String displayName;
  String nickname;
  String avatar;
  bool isOnline;
  DateTime? lastSeen;
  bool isAdmin;
  bool isFrozen;
  bool canCall;
  bool canEdit;
  bool canHtml;
  bool canPreview;

  User({
    required this.username,
    this.displayName = '',
    this.nickname = '',
    this.avatar = '',
    this.isOnline = false,
    this.lastSeen,
    this.isAdmin = false,
    this.isFrozen = false,
    this.canCall = true,
    this.canEdit = false,
    this.canHtml = false,
    this.canPreview = false,
  });

  factory User.fromJson(Map<String, dynamic> j) {
    return User(
      username: j['username'] ?? '',
      displayName: j['display_name'] ?? j['displayName'] ?? '',
      nickname: j['nickname'] ?? '',
      avatar: j['avatar'] ?? '',
      isOnline: j['is_online'] == true,
      isAdmin: j['is_admin'] == true || j['isAdmin'] == true,
      isFrozen: j['is_frozen'] == true,
      canCall: j['can_call'] != false && j['canCall'] != false,
      canEdit: j['can_edit'] == true || j['canEdit'] == true,
      canHtml: j['can_html'] == true || j['canHtml'] == true || j['canHTML'] == true,
      canPreview: j['can_preview'] == true || j['canPreview'] == true,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'username': username,
      'display_name': displayName,
      'nickname': nickname,
      'avatar': avatar,
      'is_online': isOnline,
      'is_admin': isAdmin,
      'is_frozen': isFrozen,
      'can_call': canCall,
      'can_edit': canEdit,
      'can_html': canHtml,
      'can_preview': canPreview,
    };
  }

  String get effectiveName =>
      nickname.isNotEmpty ? nickname : (displayName.isNotEmpty ? displayName : username);

  String avatarUrl(String baseUrl) {
    if (avatar.isEmpty) return ''; 
    if (avatar.startsWith('http')) return avatar;
    if (!avatar.startsWith('/')) return '$baseUrl/$avatar';
    return '$baseUrl$avatar';
  }
}