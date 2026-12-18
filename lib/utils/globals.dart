import 'package:flutter/material.dart';

/// Глобальный ключ навигатора — используется в main.dart для маршрутизации
/// из обработчиков уведомлений и CallKit событий, которые работают вне
/// дерева виджетов (background handlers, static callbacks).
final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();
