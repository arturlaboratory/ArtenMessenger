import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/material.dart';

class AppColors {
  // ── Фон и поверхности: тёплый «угольный» с лёгким коричневым подтоном ──
  static const Color bg      = Color(0xFF0A0705);
  static const Color bg2     = Color(0xFF120D0A);
  static const Color bg3     = Color(0xFF1C1510);
  static const Color panel   = Color(0xFF17110D);
  static const Color surface = Color(0xFF120D0A);
  static const Color surface2= Color(0xFF1E1611);

  static const Color border  = Color(0xFF2E241C);
  static const Color border2 = Color(0xFF43342A);

  // ── Текст: повышенный контраст ──
  static const Color txt     = Color(0xFFFFF1E2);
  static const Color txt2    = Color(0xFFD2BFAE);
  static const Color txt3    = Color(0xFF9A8878);
  static const Color txtOnGreen = Color(0xFFFFFFFF);

  static const Color white   = Color(0xFFFFFFFF);
  static const Color blue    = Color(0xFF5CCBFF);
  static const Color yellow  = Color(0xFFFFC857);
  static const Color red     = Color(0xFFEF4444);
  static const Color red2    = Color(0xFFFF5470);

  // Насыщенный зелёный цвет для ответа на звонок
  static const Color callGreen = Color(0xFF22C55E);

  // ── Тёмно-оранжевая шкала (имена green* оставлены для совместимости) ──
  static const Color green1  = Color(0xFF5C1F07);
  static const Color green2  = Color(0xFF8A3009);
  static const Color green3  = Color(0xFFB63F0B);
  static const Color green4  = Color(0xFFE0590F);
  static const Color green5  = Color(0xFFFF8A3D);
  static const Color greenDim= Color(0xFF2A1308);

  // ── Пузыри сообщений ──
  static const Color bubbleIn = Color(0xFF241A14);
  static const Color bubbleOut = Color(0xFF381C12);

  // Глубокий, стильный темный терракотовый градиент для исходящих (не режет глаз, гармонирует с входящими)
  static const LinearGradient bubbleOutGradient = LinearGradient(
    colors: [Color(0xFF3E1E13), Color(0xFF2C140B)],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  static const Color accent  = Color(0xFFE0590F);

  // Текст/иконки поверх исходящего пузыря
  static const Color onOut      = Color(0xFFFFFFFF);
  static const Color onOutSoft  = Color(0xC7FFFFFF); // ~78% белого — время, подписи
  static const Color onOutFaint = Color(0x99FFFFFF); // ~60% белого
  static const Color readTick   = Color(0xFFA5E8FF); // «прочитано» красиво читается на темном фоне

  // Градиент для активных кнопок интерфейса (FAB, отправка, вход)
  static const LinearGradient bubbleGradient = LinearGradient(
    colors: [Color(0xFFD2540F), Color(0xFFB63F0B), Color(0xFF9A3409)],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  static const LinearGradient bgGradient = LinearGradient(
    colors: [Color(0xFF150D08), Color(0xFF0A0705), Color(0xFF110A06)],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );
}

class AppTheme {
  static final ThemeData darkTheme = ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    scaffoldBackgroundColor: AppColors.bg,
    primaryColor: AppColors.green4,
    colorScheme: const ColorScheme.dark(
      primary: AppColors.green4,
      secondary: AppColors.green4,
      surface: AppColors.surface,
      error: AppColors.red,
    ),
    fontFamily: 'Roboto',
    textTheme: const TextTheme(
      bodyLarge:  TextStyle(fontWeight: FontWeight.w500, letterSpacing: 0.2),
      bodyMedium: TextStyle(fontWeight: FontWeight.w500, letterSpacing: 0.2),
      titleMedium: TextStyle(fontWeight: FontWeight.w600, letterSpacing: 0.3),
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: AppColors.panel,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        color: AppColors.white,
        fontSize: 18,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.3,
      ),
      iconTheme: IconThemeData(color: AppColors.txt),
      actionsIconTheme: IconThemeData(color: AppColors.txt),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: AppColors.bg3,
      hintStyle: const TextStyle(color: AppColors.txt3, fontSize: 15),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(28), borderSide: BorderSide.none),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(28), borderSide: BorderSide.none),
      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: const BorderSide(color: AppColors.green4, width: 1.4)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: AppColors.green4,
        foregroundColor: Colors.white,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        textStyle: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
      ),
    ),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(foregroundColor: AppColors.green4)),
    dividerTheme: const DividerThemeData(color: AppColors.border2, thickness: 1),
    bottomSheetTheme: const BottomSheetThemeData(backgroundColor: AppColors.surface, shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(28)))),
    snackBarTheme: SnackBarThemeData(backgroundColor: AppColors.surface2, contentTextStyle: const TextStyle(color: AppColors.txt), behavior: SnackBarBehavior.floating, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
    dialogTheme: const DialogThemeData(backgroundColor: AppColors.surface, shape: RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(16))), titleTextStyle: TextStyle(color: AppColors.white, fontSize: 18, fontWeight: FontWeight.bold), contentTextStyle: TextStyle(color: AppColors.txt2, fontSize: 14)),
    listTileTheme: const ListTileThemeData(iconColor: AppColors.txt2, textColor: AppColors.txt),
    iconTheme: const IconThemeData(color: AppColors.txt2),
    pageTransitionsTheme: const PageTransitionsTheme(builders: {
      TargetPlatform.android: ZoomPageTransitionsBuilder(),
      TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
    }),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: AppColors.green4,
      foregroundColor: Colors.white,
      elevation: 6,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? Colors.white : AppColors.txt2),
      trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? AppColors.green4 : AppColors.bg3),
      trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
    ),
    sliderTheme: const SliderThemeData(activeTrackColor: AppColors.green4, thumbColor: AppColors.green5, inactiveTrackColor: AppColors.border2),
    progressIndicatorTheme: const ProgressIndicatorThemeData(color: AppColors.green4),
    chipTheme: ChipThemeData(backgroundColor: AppColors.bg3, selectedColor: AppColors.green2, labelStyle: const TextStyle(color: AppColors.txt), shape: const StadiumBorder(), side: BorderSide.none),
    cardTheme: CardThemeData(color: AppColors.surface2, elevation: 0, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22))),
    popupMenuTheme: PopupMenuThemeData(color: AppColors.surface2, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18))),
    textSelectionTheme: const TextSelectionThemeData(cursorColor: AppColors.green5, selectionColor: Color(0x55E0590F), selectionHandleColor: AppColors.green4),
    splashColor: const Color(0x22E0590F),
    highlightColor: const Color(0x11E0590F),
  );
}