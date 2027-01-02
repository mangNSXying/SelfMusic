import 'package:flutter/material.dart';

import 'app_metrics.dart';
import 'app_surfaces.dart';
import '../theme/app_spacing.dart';
import '../widgets/app_icons.dart';

/// 模块化主题核心：基于语义化颜色 token 生成 ThemeData。
///
/// - 默认浅色背景 `#FEFEFE` + teal 强调色 `#00A098`（对应参考图 UI 效果）。
/// - 支持运行时自定义背景色、强调色、亮暗模式，无需重建编译器即可实时生效。
class AppColorPalette {
  final Color background;
  final Color surface;

  /// 输入框/搜索框底色：在 [surface] 上再淡一档。
  ///
  /// [surface] 带约 5% 强调色，小面积看着清爽，但输入框面积大、又是浅底上的
  /// 一整块，那个色相会明显偏绿/偏主题色。这里把强调色降到约 2%（深色约一半），
  /// 保留一点整体感又不抢眼。
  final Color fieldSurface;
  final Color accent;
  final Color onAccent;
  final Color textPrimary;
  final Color textSecondary;
  final Color divider;

  /// 结构描边：区域边界、卡片外框、表格冻结列/表头线。
  final Color hairline;

  const AppColorPalette({
    required this.background,
    required this.surface,
    required this.fieldSurface,
    required this.accent,
    required this.onAccent,
    required this.textPrimary,
    required this.textSecondary,
    required this.divider,
    required this.hairline,
  });

  /// 从 seed 色派生完整的语义化配色。
  /// [background] 为空时由 seed 自动生成极浅的浅色背景（亮模式）。
  factory AppColorPalette.derive({
    required Color accent,
    Color? background,
    Brightness brightness = Brightness.light,
    bool pureDark = false,
  }) {
    final hsl = HSLColor.fromColor(accent);
    final isLight = brightness == Brightness.light;
    // 纯净深色：深色模式下所有大面积深色底（背景/面板/输入框）统一压成纯黑；
    // 描边、分割线与文字仍沿用原有语义色，避免纯黑把层次全部吃掉。
    final isPureDark = !isLight && pureDark;

    final bg = isPureDark
        ? Colors.black
        : background ??
            (isLight
                ? HSLColor.fromAHSL(1, hsl.hue, 0.30, 0.985).toColor()
                : HSLColor.fromAHSL(1, hsl.hue, 0.25, 0.08).toColor());

    final surface = isPureDark
        ? Colors.black
        : isLight
            ? Color.alphaBlend(
                Color.alphaBlend(accent.withValues(alpha: 0.05), Colors.white),
                bg)
            : Color.alphaBlend(accent.withValues(alpha: 0.08), bg);

    // 输入框比面板再淡一档：强调色 5% → 2%（深色 8% → 4%）。
    final fieldSurface = isPureDark
        ? Colors.black
        : isLight
            ? Color.alphaBlend(accent.withValues(alpha: 0.02), Colors.white)
            : Color.alphaBlend(accent.withValues(alpha: 0.04), bg);

    final onAccent = isLight ? Colors.white : const Color(0xFF00190F);

    final textPrimary =
        isLight ? const Color(0xFF1A1C1B) : const Color(0xFFF2F5F4);
    final textSecondary =
        isLight ? const Color(0xFF6B7270) : const Color(0xFF9BA5A1);
    final divider = isLight ? const Color(0xFFE4E9E7) : const Color(0xFF2A3330);
    // 结构描边沿用原来的中性色：这轮只加阴影/弱化线，不改配色。
    final hairline = divider;

    return AppColorPalette(
      background: bg,
      surface: surface,
      fieldSurface: fieldSurface,
      accent: accent,
      onAccent: onAccent,
      textPrimary: textPrimary,
      textSecondary: textSecondary,
      divider: divider,
      hairline: hairline,
    );
  }
}

/// 主导航 Section（顶栏下层导航）。
enum NavSection {
  playlists('歌单', Icons.queue_music, AppIconData.queueMusicFilled),
  liked('喜欢', Icons.favorite, AppIconData.heartFilled),
  sources('播放源', Icons.storage, AppIconData.storageFilled),
  songs('歌曲', Icons.music_note, AppIconData.musicNoteFilled),
  albums('专辑', Icons.album, AppIconData.albumFilled),
  artists('歌手', Icons.person, AppIconData.personFilled);

  const NavSection(this.label, this.icon, [this.appIcon]);
  final String label;

  /// Material 图标兜底（未替换项继续使用）。
  final IconData icon;

  /// 统一矢量图标；非空时渲染优先。
  final AppIconData? appIcon;
}

/// 侧边栏设置分区条目。
enum SettingsItem {
  appearance('界面', Icons.palette_outlined),
  playback('播放', Icons.play_circle_outline, AppIconData.playCircleOutline),
  songs('歌曲', Icons.library_music_outlined),
  storage('存储', Icons.storage_outlined, AppIconData.storage),
  network('网络', Icons.dns_outlined, AppIconData.server),
  system('系统', Icons.settings_outlined);

  const SettingsItem(this.label, this.icon, [this.appIcon]);
  final String label;
  final IconData icon;

  /// 统一矢量图标；非空时渲染优先。
  final AppIconData? appIcon;
}

class AppTheme {
  /// 默认强调色（teal，对应参考图）。
  static const Color defaultAccent = Color(0xFF00A098);

  /// 默认背景色（近白，对应参考图）。
  static const Color defaultBackground = Color(0xFFFEFEFE);

  /// 预置配色盘，供设置界面选择。
  static const List<Color> accentPalette = [
    Color(0xFF00A098), // teal（默认）
    Color(0xFF7C4DFF), // 紫
    Color(0xFF43A047), // 绿
    Color(0xFF1E88E5), // 蓝
    Color(0xFFFB8C00), // 橙
    Color(0xFFE91E63), // 粉
    Color(0xFF00838F), // 青
    Color(0xFF6D4C41), // 棕
  ];

  /// 语义化颜色 token（缓存，颜色变化时才重建）。
  final AppColorPalette palette;

  /// 生成的完整 Material ThemeData。
  final ThemeData themeData;

  /// 用于序列化到 storage 的强调色（十进制）。
  final int accentValue;

  /// 是否自动派生背景（未手动指定 background）。
  final bool customBackground;

  /// 全局字体家族（null=平台默认）；用于主题缓存失效判断。
  final String? fontFamily;

  /// 深色模式是否使用纯黑底（设置 → 界面 → 主题 → 纯净深色）。
  final bool pureDark;

  AppTheme._({
    required this.palette,
    required this.themeData,
    required this.accentValue,
    required this.customBackground,
    required this.fontFamily,
    required this.pureDark,
  });

  /// 构建完整主题。
  ///
  /// [fontFamily] 为自定义字体时统一应用到 Material 文本主题；null 保持平台默认。
  /// 缺字由引擎按系统字体回退，不需要额外 fallback 列表。
  factory AppTheme.build({
    Color accent = defaultAccent,
    Color? background,
    Brightness brightness = Brightness.light,
    String? fontFamily,
    bool pureDark = false,
  }) {
    final pal = AppColorPalette.derive(
      accent: accent,
      background: background,
      brightness: brightness,
      pureDark: pureDark,
    );

    var colorScheme = ColorScheme.fromSeed(
      seedColor: accent,
      brightness: brightness,
      primary: pal.accent,
      onPrimary: pal.onAccent,
      surface: pal.surface,
      onSurface: pal.textPrimary,
      // 关键一步：全站 25 处手写 `cs.outlineVariant` 边框靠这里一次性收敛到
      // 统一 hairline。不覆写时它是 seed 派生色，与主题的 `pal.divider`
      // 是两个不相干的中性色——同一件视觉工作写了七八个值。
      outline: pal.hairline,
      outlineVariant: pal.hairline,
      // 次要前景色同理：不覆写时它是 seed 派生色，实测与 `onSurface`
      // 几乎同色，导致「副标题/说明行」看起来和主信息一样重。
      // 统一到调色板里显式定义的 `textSecondary`（浅色 #6B7270 / 深色 #9BA5A1）。
      onSurfaceVariant: pal.textSecondary,
    );

    final isPureDarkMode = brightness == Brightness.dark && pureDark;
    if (isPureDarkMode) {
      // Material 的弹窗/菜单/底部弹层取 surfaceContainer*，不一起压黑会残留
      // 深色浮层；surfaceTint 也会在高程叠加时把纯黑染回主题色。
      colorScheme = colorScheme.copyWith(
        surface: Colors.black,
        surfaceTint: Colors.transparent,
        surfaceContainerLowest: Colors.black,
        surfaceContainerLow: Colors.black,
        surfaceContainer: Colors.black,
        surfaceContainerHigh: Colors.black,
        surfaceContainerHighest: Colors.black,
      );
    }
    // 纯黑浮层与纯黑背景同色，阴影也是黑上加黑；补一条 hairline 描边，
    // 否则弹窗/菜单/底部弹层在空内容区上看不出边界。
    final floatingSide =
        isPureDarkMode ? BorderSide(color: pal.hairline) : BorderSide.none;

    // 全 App 按钮统一 12px 圆角矩形（与卡片/输入框一致），不再使用
    // Material 3 默认的胶囊形；文字按钮也统一高度，避免同一行里
    // TextButton(40) + IconButton(48) 高低不齐。
    final buttonShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(kButtonRadius),
    );
    const buttonPadding = EdgeInsets.symmetric(horizontal: kSpace16);
    const buttonSize = Size(64, kButtonHeight);
    final outlinedButtonStyle = OutlinedButton.styleFrom(
      minimumSize: buttonSize,
      padding: buttonPadding,
      shape: buttonShape,
    ).copyWith(
      side: WidgetStateProperty.resolveWith((states) {
        final disabled = states.contains(WidgetState.disabled);
        return BorderSide(
          color: disabled
              ? pal.textSecondary.withValues(alpha: 0.24)
              : pal.accent.withValues(alpha: 0.5),
        );
      }),
    );

    final surfaces = AppSurfaces.build(
      brightness: brightness,
      accent: accent,
      hairline: pal.hairline,
      raised: pal.surface,
    );

    final theme = ThemeData(
      useMaterial3: true,
      colorScheme: colorScheme,
      brightness: brightness,
      fontFamily: fontFamily,
      scaffoldBackgroundColor: pal.background,
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: buttonSize,
          padding: buttonPadding,
          shape: buttonShape,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: outlinedButtonStyle,
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: buttonSize,
          padding: buttonPadding,
          shape: buttonShape,
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: pal.surface,
        foregroundColor: pal.textPrimary,
        elevation: 0,
        centerTitle: false,
      ),
      dividerTheme: DividerThemeData(color: pal.divider, thickness: 1),
      // 卡片不再吃 M3 默认的 elevation 1 + primary 染色（那一层是 Material 的
      // 「阴影」，与本主题的 hairline + 统一阴影语言冲突）。统一为浮动面板：
      // 0 高度 + hairline 描边 + 由 [AppPanel] 提供的阴影。
      cardTheme: CardThemeData(
        elevation: 0,
        margin: EdgeInsets.zero,
        color: pal.surface,
        surfaceTintColor: Colors.transparent,
        shadowColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(kRadius16),
          side: BorderSide(color: pal.hairline),
        ),
      ),
      // 弹窗/菜单/底部弹层仍走 Material 默认表面与 M3 层高——这一轮只压缩
      // 圆角到应用语言（16 / 12 / 16），背景与阴影保持原样。
      dialogTheme: DialogThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(kRadius16),
          side: floatingSide,
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(kRadius12),
          side: floatingSide,
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(kRadius16),
          ),
          side: floatingSide,
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        // 输入框底色比面板再淡一档（见 AppColorPalette.fieldSurface）。
        fillColor: pal.fieldSurface,
        // 全站输入框提示语统一为次要文字：比输入内容更小更浅。
        //
        // 注意：提示语比输入文字小时，**该输入框必须显式给 `TextField.style`**。
        // Material 用输入文字的 font metrics 定位提示语，`style` 为 null 时
        // 回退到 `bodyLarge`（fontSize 为 null，实际落到引擎默认 14），
        // 与 13 号提示语的行高不一致，表现为"提示语偏下"。
        //
        // 仍有约 (字号差 × 1px) 的残差（实测输入 14 / 提示 13 差 1px），这是
        // "提示语更小"这项设计选择的固有代价；要归零只能让两者同字号。
        hintStyle: TextStyle(color: pal.textSecondary, fontSize: 13),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(kRadius12),
          borderSide: BorderSide(color: pal.divider),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(kRadius12),
          borderSide: BorderSide(color: pal.divider),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(kRadius12),
          borderSide: BorderSide(color: pal.accent, width: 1.5),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: pal.surface,
        indicatorColor: pal.accent.withValues(alpha: 0.15),
      ),
      // 列表行的形状与选中态统一在这里定：`ListTile` 的 hover/聚焦高亮与
      // 选中底色都由同一个 `shape` 裁剪，几何天然一致（此前选中态是行背后
      // 手绘的内缩卡片，与整行矩形的高亮对不上）。
      //
      // `contentPadding` 必须显式给成左右对称：Material 3 的默认值是
      // `EdgeInsetsDirectional.only(start: 16, end: 24)`——右边比左边多 8px
      // （M3 给 trailing 留的余量）。不抹平的话，列表的右边距会明显大于左边。
      listTileTheme: ListTileThemeData(
        iconColor: pal.textSecondary,
        textColor: pal.textPrimary,
        contentPadding: const EdgeInsets.symmetric(horizontal: kSpace16),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(kRadius12),
        ),
        selectedTileColor: pal.accent.withValues(alpha: 0.10),
      ),
      // 面的层次（描边/行线/浮起填充/阴影）统一挂在主题上：跟着
      // `ThemeProvider` 的缓存一起失效重建，调用点不手写颜色。
      extensions: <ThemeExtension<dynamic>>[surfaces],
    );

    return AppTheme._(
      palette: pal,
      themeData: theme,
      accentValue: accent.toARGB32(),
      customBackground: background != null,
      fontFamily: fontFamily,
      pureDark: pureDark,
    );
  }
}
