import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'media_viewer.dart';

class AvatarWidget extends StatelessWidget {
  final String username;
  final String avatarUrl;
  final double size;
  final double radius;
  final VoidCallback? onTap; // <-- ДОБАВЛЕНО

  const AvatarWidget({
    super.key,
    required this.username,
    required this.avatarUrl,
    this.size = 50,
    this.radius = 25,
    this.onTap, // <-- ДОБАВЛЕНО
  });

  Color _colorFor(String name) {
    const colors = [
      Color(0xFFEA580C), Color(0xFFC2410C), Color(0xFFF97316),
      Color(0xFFD97706), Color(0xFFB45309), Color(0xFFE11D48),
      Color(0xFFBE185D), Color(0xFFDC2626), Color(0xFFF59E0B),
      Color(0xFF9A3412),
    ];
    if (name.isEmpty) return colors[0];
    int h = 0;
    for (final c in name.codeUnits) { h = (h * 31 + c) & 0xFFFFFFFF; }
    return colors[h.abs() % colors.length];
  }

  @override
  Widget build(BuildContext context) {
    final bool isSvgApi = avatarUrl.contains('/api/avatar');
    final bool hasValidUrl = avatarUrl.isNotEmpty && !isSvgApi;

    void Function()? effectiveOnTap;
    if (onTap != null) {
      effectiveOnTap = onTap;
    } else if (hasValidUrl) {
      effectiveOnTap = () {
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => MediaViewer(url: avatarUrl, type: 'image')
        ));
      };
    } else {
      effectiveOnTap = null;
    }

    return GestureDetector(
      onTap: effectiveOnTap,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: SizedBox(
          width: size,
          height: size,
          child: hasValidUrl
              ? CachedNetworkImage(
                  imageUrl: avatarUrl,
                  fit: BoxFit.cover,
                  memCacheWidth: (size * 3).toInt(),
                  placeholder: (_, __) => _fallback(),
                  errorWidget: (_, __, ___) => _fallback(),
                )
              : _fallback(),
        ),
      ),
    );
  }

  Widget _fallback() {
    final initial = username.isNotEmpty ? username[0].toUpperCase() : '?';
    return Container(
      decoration: BoxDecoration(gradient: LinearGradient(colors: [_colorFor(username).withValues(alpha: 0.85), _colorFor(username)], begin: Alignment.topLeft, end: Alignment.bottomRight)),
      alignment: Alignment.center,
      child: Text(
        initial,
        style: TextStyle(
          color: Colors.white,
          fontSize: size * 0.45,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
