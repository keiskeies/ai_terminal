import 'package:flutter/material.dart';
import 'constants.dart';

/// 焦点可见（WP5a）：只给 `focused` 状态返回 [overlayColor]，其余状态一律透明。
///
/// 鼠标/触摸路径下 Material 按钮的 overlay 原本被 `Colors.transparent` 关掉，
/// 这里保持非 focused 全透明 —— 悬停/按下的视觉与改前完全一致；只有键盘导航
/// （FocusHighlightMode.traditional）把焦点放上来时才出现焦点底。
WidgetStateProperty<Color> _focusOverlay(Color overlayColor) {
  return WidgetStateProperty.resolveWith((states) {
    return states.contains(WidgetState.focused)
        ? overlayColor
        : Colors.transparent;
  });
}

/// 焦点可见（WP5a）：`focused` 时返回 [ring] 色、宽 [kFocusRingWidth] 的焦点环，
/// 其余状态回落到 [resting]（null = 该按钮原本就没有描边）。
///
/// 颜色由调用方按深/浅主题传入，不写死色值；宽度统一走 [kFocusRingWidth]
/// （1px 基础描边 + 1px 强调）。非 focused 的返回值和改前逐态一致。
WidgetStateProperty<BorderSide?> _focusSide({
  required Color ring,
  BorderSide? resting,
}) {
  return WidgetStateProperty.resolveWith((states) {
    if (states.contains(WidgetState.focused)) {
      return BorderSide(color: ring, width: kFocusRingWidth);
    }
    return resting;
  });
}

class AppTheme {
  static final ThemeData darkTheme = ThemeData.dark().copyWith(
    colorScheme: const ColorScheme.dark(
      primary: cBrand,
      onPrimary: cOnAccentDark,
      secondary: cGold,
      onSecondary: cOnAccentDark,
      error: cStatusError,
      onError: cOnAccentDark,
      surface: cCard,
      onSurface: cTextMain,
      surfaceContainerHighest: cSurface,
      outline: cBorder,
      outlineVariant: cHairline,
    ),
    scaffoldBackgroundColor: cBg,
    appBarTheme: const AppBarTheme(
      backgroundColor: cCard,
      elevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        color: cTextMain,
        fontSize: fTitle,
        fontWeight: FontWeight.w500,
        fontFamily: kFontFamily,
      ),
      iconTheme: IconThemeData(color: cTextSub),
      surfaceTintColor: Colors.transparent,
    ),
    cardTheme: CardThemeData(
      color: cCard,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rCard),
      ),
      surfaceTintColor: Colors.transparent,
    ),
    // v4 InstrumentField：canvas 底、1px line、方角 2；聚焦 1px run（外环由 InstrumentField 叠加）。
    //
    // 这里必须用深色 token：曾经整套照搬浅色（fillColor cBgLight #EDF0EE、
    // cBorderLightTheme、cBrandLight…），暗色模式下所有没显式写 fillColor 的
    // TextField（SFTP 文件编辑器最明显）都变成白底，焦点描边也是深蓝看不清。
    inputDecorationTheme: InputDecorationTheme(
      fillColor: cBg,
      filled: true,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(rInput),
        borderSide: const BorderSide(color: cBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(rInput),
        borderSide: const BorderSide(color: cBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(rInput),
        borderSide: const BorderSide(color: cBrand),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(rInput),
        borderSide: const BorderSide(color: cStatusError),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(rInput),
        borderSide: const BorderSide(color: cStatusError),
      ),
      // 垂直 8 + 行高约 16 = 32 高（桌面 InstrumentField 口径），不再用 12+12 的旧膨胀高度。
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      hintStyle: const TextStyle(
          color: cTextMuted,
          fontFamily: kFontFamily,
          fontFamilyFallback: kFontFallback),
    ),
    primaryTextTheme:
        ThemeData.dark().primaryTextTheme.apply(fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
    textTheme: ThemeData.dark()
        .textTheme
        .merge(const TextTheme(
          bodyMedium: TextStyle(
            color: cTextMain,
            fontSize: fBody,
            fontWeight: FontWeight.w500,
          ),
          bodySmall: TextStyle(
            color: cTextSub,
            fontSize: fSmall,
            fontWeight: FontWeight.w500,
          ),
          titleLarge: TextStyle(
              color: cTextMain,
              fontSize: fTitle,
              fontWeight: FontWeight.w700,
              letterSpacing: fTitle * kTrackingTitle),
        ))
        .apply(fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) return cBrandPressed;
          if (states.contains(WidgetState.hovered)) return cBrandHover;
          if (states.contains(WidgetState.disabled)) {
            return cBrand.withValues(alpha: 0.4);
          }
          return cBrand;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return cOnAccentDark.withValues(alpha: 0.6);
          }
          return cOnAccentDark;
        }),
        shape: WidgetStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(rButton)),
        ),
        padding: WidgetStateProperty.all(
          const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        ),
        elevation: WidgetStateProperty.all(0),
        minimumSize: WidgetStateProperty.all(const Size(0, 36)),
        // 焦点环取「品牌实心底上的前景色」：品牌青底上再画品牌青环看不见，
        // 所以用深色前景 cBg 做环。cBg vs cBrand ≈ 9.6:1（hover 6ADDD8 12.1:1、
        // pressed 2FA9A5 6.9:1），≥ 3:1。非 focused 无描边（原本就没有）。
        side: _focusSide(ring: cBg),
        overlayColor: _focusOverlay(cFocusOverlay),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          // 中性按钮：底 s4，hover 抬到 s3，press 落回 s2（v4 阶梯内的三级位移）。
          if (states.contains(WidgetState.pressed)) return cCardData;
          if (states.contains(WidgetState.hovered)) return cCardElevated;
          return cSurface;
        }),
        foregroundColor: WidgetStateProperty.all(cTextBody),
        shape: WidgetStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(rButton)),
        ),
        // 中性底（cSurface / hover #262B2B）上焦点环用品牌青 cBrand：
        // 非 focused 的分支与改前逐态一致（hovered → cBorderHover，其余 cBorder）。
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return const BorderSide(color: cBrand, width: kFocusRingWidth);
          }
          if (states.contains(WidgetState.hovered)) {
            return const BorderSide(color: cBorderHover);
          }
          return const BorderSide(color: cBorder);
        }),
        padding: WidgetStateProperty.all(
          const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        ),
        minimumSize: WidgetStateProperty.all(const Size(0, 36)),
        overlayColor: _focusOverlay(cFocusOverlay),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: cTextSub,
        side: const BorderSide(color: cBorder),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rButton),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        minimumSize: const Size(0, 36),
      ).copyWith(
        // focused：品牌青 2px 环 + 焦点底；非 focused：保留原 1px cBorder。
        side: _focusSide(ring: cBrand, resting: const BorderSide(color: cBorder)),
        // 非 focused 复刻 styleFrom 的默认 overlay（pressed 前景 10% / hovered 8%），
        // 焦点态改用焦点底，与选中底同档（14%）。
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) return cFocusOverlay;
          if (states.contains(WidgetState.pressed)) {
            return cTextSub.withValues(alpha: 0.1);
          }
          if (states.contains(WidgetState.hovered)) {
            return cTextSub.withValues(alpha: 0.08);
          }
          return Colors.transparent;
        }),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: cTextSub,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rButton),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        minimumSize: const Size(0, 32),
      ).copyWith(
        // TextButton 原本无描边（side 默认 null）；只在 focused 时画品牌青 2px 环。
        side: _focusSide(ring: cBrand),
        // 非 focused 复刻 styleFrom 默认 overlay（pressed 10% / hovered 8%）。
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) return cFocusOverlay;
          if (states.contains(WidgetState.pressed)) {
            return cTextSub.withValues(alpha: 0.1);
          }
          if (states.contains(WidgetState.hovered)) {
            return cTextSub.withValues(alpha: 0.08);
          }
          return Colors.transparent;
        }),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) return cCardElevated;
          if (states.contains(WidgetState.hovered)) return cSurface;
          return Colors.transparent;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return cTextMuted;
          if (states.contains(WidgetState.hovered)) return cTextBody;
          return cTextSub;
        }),
        shape: WidgetStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(rSmall)),
        ),
        minimumSize: WidgetStateProperty.all(const Size(32, 32)),
        // 图标按钮无实心底，2px 品牌青环在 cBg/cCard/cCardElevated/cSurface 上
        // 分别约 9.6 / 8.9 / 8.1 / 6.9:1，均 ≥ 3:1；非 focused 无描边。
        side: _focusSide(ring: cBrand),
        overlayColor: _focusOverlay(cFocusOverlay),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: cSurface,
      selectedColor: cBrand.withValues(alpha: 0.14),
      disabledColor: cSurface.withValues(alpha: 0.5),
      labelStyle: const TextStyle(
          color: cTextBody,
          fontSize: fMicro,
          fontWeight: FontWeight.w500,
          fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
      secondaryLabelStyle: const TextStyle(
          color: cBrand,
          fontSize: fMicro,
          fontWeight: FontWeight.w500,
          fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rXSmall),
        side: const BorderSide(color: cBorder),
      ),
      side: const BorderSide(color: cBorder),
      elevation: 0,
    ),
    tabBarTheme: const TabBarThemeData(
      dividerColor: cHairline,
      indicatorColor: cBrand,
      labelColor: cTextMain,
      unselectedLabelColor: cTextSub,
      labelStyle: TextStyle(
          fontSize: fSmall,
          fontWeight: FontWeight.w500,
          fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
      unselectedLabelStyle:
          TextStyle(fontSize: fSmall, fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
    ),
    floatingActionButtonTheme: const FloatingActionButtonThemeData(
      backgroundColor: cBrand,
      foregroundColor: cBg,
      elevation: 0,
      shape: CircleBorder(),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: cCardElevated,
        borderRadius: BorderRadius.circular(rFloat),
        border: Border.all(color: cBorderStrong),
      ),
      textStyle: const TextStyle(
          color: cTextMain, fontSize: fSmall, fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
    ),
    dividerTheme: const DividerThemeData(
      color: cHairline,
      thickness: 1,
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: cCardElevated,
      contentTextStyle:
          const TextStyle(color: cTextMain, fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rButton),
      ),
      behavior: SnackBarBehavior.floating,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: cCardElevated,
      // v4 浮层：s3 底 + 1px line-strong + r4；Material 自绘 elevation 归零（浮影在外层用 tc.shadowFloat）。
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rFloat),
        side: const BorderSide(color: cBorderStrong),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: cCard,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rLarge),
        side: const BorderSide(color: cBorderStrong),
      ),
      surfaceTintColor: Colors.transparent,
    ),
    // v4 开关（InstrumentSwitch 口径）：Material Switch 颜色统一走主题，组件内不再手改。
    // 关：轨 s3、滑块 t4；开：轨 accent（NVIDIA 绿）、滑块 onAccent；overlay 关闭（静止控件无涟漪动画）。
    switchTheme: SwitchThemeData(
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return cCardElevated.withValues(alpha: 0.5);
        }
        return states.contains(WidgetState.selected) ? cStatusOk : cCardElevated;
      }),
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return cTextMuted;
        return states.contains(WidgetState.selected) ? cOnAccentDark : cTextMuted;
      }),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) {
        return states.contains(WidgetState.selected)
            ? Colors.transparent
            : cBorder;
      }),
      overlayColor: WidgetStateProperty.all(Colors.transparent),
    ),
    listTileTheme: const ListTileThemeData(
      textColor: cTextMain,
      iconColor: cTextSub,
    ),
    expansionTileTheme: const ExpansionTileThemeData(
      iconColor: cTextSub,
      collapsedIconColor: cTextSub,
      textColor: cTextMain,
      collapsedTextColor: cTextMain,
    ),
  );

  static final ThemeData lightTheme = ThemeData.light().copyWith(
    colorScheme: const ColorScheme.light(
      primary: cBrandLight,
      onPrimary: cOnAccentLight,
      secondary: cGoldLight,
      onSecondary: cOnAccentLight,
      error: cStatusErrorLight,
      onError: cOnAccentLight,
      surface: cCardLight,
      onSurface: cTextMainLight,
      surfaceContainerHighest: cSurfaceLight,
      outline: cBorderLightTheme,
      outlineVariant: cHairlineLight,
    ),
    scaffoldBackgroundColor: cBgLight,
    appBarTheme: const AppBarTheme(
      backgroundColor: cCardLight,
      elevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        color: cTextMainLight,
        fontSize: fTitle,
        fontWeight: FontWeight.w500,
        fontFamily: kFontFamily,
      ),
      iconTheme: IconThemeData(color: cTextSubLight),
      surfaceTintColor: Colors.transparent,
    ),
    cardTheme: CardThemeData(
      color: cCardLight,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rCard),
      ),
      surfaceTintColor: Colors.transparent,
    ),
    inputDecorationTheme: InputDecorationTheme(
      fillColor: cSurfaceLight,
      filled: true,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(rInput),
        borderSide: const BorderSide(color: cBorderLightTheme),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(rInput),
        borderSide: const BorderSide(color: cBorderLightTheme),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(rInput),
        borderSide: const BorderSide(color: cBrandLight, width: 1.5),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(rInput),
        borderSide: const BorderSide(color: cStatusErrorLight),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(rInput),
        borderSide: const BorderSide(color: cStatusErrorLight, width: 1.5),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      hintStyle:
          const TextStyle(color: cTextMutedLight, fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
    ),
    primaryTextTheme:
        ThemeData.light().primaryTextTheme.apply(fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
    textTheme: ThemeData.light()
        .textTheme
        .merge(const TextTheme(
          bodyMedium: TextStyle(
            color: cTextMainLight,
            fontSize: fBody,
            fontWeight: FontWeight.w500,
          ),
          bodySmall: TextStyle(
            color: cTextSubLight,
            fontSize: fSmall,
            fontWeight: FontWeight.w500,
          ),
          titleLarge: TextStyle(
              color: cTextMainLight,
              fontSize: fTitle,
              fontWeight: FontWeight.w700,
              letterSpacing: fTitle * kTrackingTitle),
        ))
        .apply(fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) return cBrandLightPressed;
          if (states.contains(WidgetState.hovered)) return cBrandLightHover;
          if (states.contains(WidgetState.disabled)) {
            return cBrandLight.withValues(alpha: 0.4);
          }
          return cBrandLight;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return cOnAccentLight.withValues(alpha: 0.6);
          }
          return cOnAccentLight;
        }),
        shape: WidgetStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(rButton)),
        ),
        padding: WidgetStateProperty.all(
          const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        ),
        elevation: WidgetStateProperty.all(0),
        minimumSize: WidgetStateProperty.all(const Size(0, 36)),
        // 焦点环取品牌实心底上的前景色：浅色品牌底 cBrandLight 上的前景是白，
        // 白 vs cBrandLight ≈ 6.1:1（hover 6.3:1、pressed 8.2:1），≥ 3:1。
        // 非 focused 无描边（原本就没有）。
        side: _focusSide(ring: Colors.white),
        overlayColor: _focusOverlay(cFocusOverlayLight),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          // 浅色中性按钮：底 s4，hover 抬到 s2，press 落回 canvas。
          if (states.contains(WidgetState.pressed)) return cBgLight;
          if (states.contains(WidgetState.hovered)) return cCardDataLight;
          return cSurfaceLight;
        }),
        foregroundColor: WidgetStateProperty.all(cTextMainLight),
        shape: WidgetStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(rButton)),
        ),
        // 中性浅底上焦点环用深青 cBrandLight：对 cSurfaceLight/cardLight 约
        // 4.9~5.9:1，≥ 3:1。非 focused 逐态保持原位（hovered → cBorderLightHover，
        // 其余 cBorderLightTheme）。
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return const BorderSide(color: cBrandLight, width: kFocusRingWidth);
          }
          if (states.contains(WidgetState.hovered)) {
            return const BorderSide(color: cBorderLightHover);
          }
          return const BorderSide(color: cBorderLightTheme);
        }),
        padding: WidgetStateProperty.all(
          const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        ),
        minimumSize: WidgetStateProperty.all(const Size(0, 36)),
        overlayColor: _focusOverlay(cFocusOverlayLight),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: cTextSubLight,
        side: const BorderSide(color: cBorderLightTheme),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rButton),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        minimumSize: const Size(0, 36),
      ).copyWith(
        side:
            _focusSide(ring: cBrandLight, resting: const BorderSide(color: cBorderLightTheme)),
        // 非 focused 复刻 styleFrom 默认 overlay（pressed 10% / hovered 8%）。
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) return cFocusOverlayLight;
          if (states.contains(WidgetState.pressed)) {
            return cTextSubLight.withValues(alpha: 0.1);
          }
          if (states.contains(WidgetState.hovered)) {
            return cTextSubLight.withValues(alpha: 0.08);
          }
          return Colors.transparent;
        }),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: cTextSubLight,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rButton),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        minimumSize: const Size(0, 32),
      ).copyWith(
        side: _focusSide(ring: cBrandLight),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) return cFocusOverlayLight;
          if (states.contains(WidgetState.pressed)) {
            return cTextSubLight.withValues(alpha: 0.1);
          }
          if (states.contains(WidgetState.hovered)) {
            return cTextSubLight.withValues(alpha: 0.08);
          }
          return Colors.transparent;
        }),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) return cCardElevatedLight;
          if (states.contains(WidgetState.hovered)) return cSurfaceLight;
          return Colors.transparent;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return cTextMutedLight;
          if (states.contains(WidgetState.hovered)) return cTextMainLight;
          return cTextSubLight;
        }),
        shape: WidgetStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(rSmall)),
        ),
        minimumSize: WidgetStateProperty.all(const Size(32, 32)),
        side: _focusSide(ring: cBrandLight),
        overlayColor: _focusOverlay(cFocusOverlayLight),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: cSurfaceLight,
      selectedColor: cBrandLight.withValues(alpha: 0.12),
      disabledColor: cSurfaceLight.withValues(alpha: 0.5),
      labelStyle: const TextStyle(
          color: cTextMainLight,
          fontSize: fMicro,
          fontWeight: FontWeight.w500,
          fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
      secondaryLabelStyle: const TextStyle(
          color: cBrandLight,
          fontSize: fMicro,
          fontWeight: FontWeight.w500,
          fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rXSmall),
        side: const BorderSide(color: cBorderLightTheme),
      ),
      side: const BorderSide(color: cBorderLightTheme),
      elevation: 0,
    ),
    tabBarTheme: const TabBarThemeData(
      dividerColor: cHairlineLight,
      indicatorColor: cBrandLight,
      labelColor: cTextMainLight,
      unselectedLabelColor: cTextSubLight,
      labelStyle: TextStyle(
          fontSize: fSmall,
          fontWeight: FontWeight.w500,
          fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
      unselectedLabelStyle:
          TextStyle(fontSize: fSmall, fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
    ),
    floatingActionButtonTheme: const FloatingActionButtonThemeData(
      backgroundColor: cBrandLight,
      foregroundColor: Colors.white,
      elevation: 0,
      shape: CircleBorder(),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: cCardElevatedLight,
        borderRadius: BorderRadius.circular(rFloat),
        border: Border.all(color: cBorderStrongLight),
      ),
      textStyle: const TextStyle(
          color: cTextMainLight, fontSize: fSmall, fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
    ),
    dividerTheme: const DividerThemeData(
      color: cHairlineLight,
      thickness: 1,
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: cCardElevatedLight,
      contentTextStyle:
          const TextStyle(color: cTextMainLight, fontFamily: kFontFamily, fontFamilyFallback: kFontFallback),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rButton),
      ),
      behavior: SnackBarBehavior.floating,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: cCardElevatedLight,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rFloat),
        side: const BorderSide(color: cBorderStrongLight),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: cCardLight,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rLarge),
        side: const BorderSide(color: cBorderStrongLight),
      ),
      surfaceTintColor: Colors.transparent,
    ),
    switchTheme: SwitchThemeData(
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return cSurfaceLight.withValues(alpha: 0.5);
        }
        return states.contains(WidgetState.selected)
            ? cStatusOkLight
            : cCardElevatedLight;
      }),
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return cTextMutedLight;
        return states.contains(WidgetState.selected) ? cOnAccentLight : cTextSubLight;
      }),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) {
        return states.contains(WidgetState.selected)
            ? Colors.transparent
            : cBorderLightTheme;
      }),
      overlayColor: WidgetStateProperty.all(Colors.transparent),
    ),
    listTileTheme: const ListTileThemeData(
      textColor: cTextMainLight,
      iconColor: cTextSubLight,
    ),
    expansionTileTheme: const ExpansionTileThemeData(
      iconColor: cTextSubLight,
      collapsedIconColor: cTextSubLight,
      textColor: cTextMainLight,
      collapsedTextColor: cTextMainLight,
    ),
  );
}
