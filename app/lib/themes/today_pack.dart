// 「今日 Today」主题包 —— 按 Today（ai.today.android.app）主页截图还原的一套深色外观。
//
// 依据：re/today/ui/screen_02_Today.png + ui_02_Today.xml 的节点 bounds。
// 截图 1080×2424、密度约 2.75 → 逻辑宽 ≈ 393dp，据此换算出下列数值：
//   页面左右留白 48px ≈ 17.5dp      → shapes.gutter 18
//   卡片圆角     ≈ 60px ≈ 22dp       → shapes.cardRadius 22
//   卡片内边距   ≈ 52px ≈ 19dp       → shapes.bubblePadH 18
//   相邻卡片间距 ≈ 46px ≈ 17dp       → shapes.turnGap 16
//   主标题行高   ≈ 106px ≈ 38dp      → typography.headingScale 1.18 + headingWeight 800
//   正文行距     ≈ 77px/行 ≈ 28dp    → typography.readingLineHeight 1.66
//   CTA 胶囊     ≈ 353×131px ≈ 128×48dp → sendButtonShape circle + composerRadius 26
//
// 设计要点（都是 Today 观感的成因，不是随手调的）：
// 1. 背景是**竖向渐变**，不是纯色：顶部偏蓝 #12293C，越往下越接近黑 #08090C。
// 2. 卡片是**半透明深面**（比背景略亮）+ 极细描边，靠描边分层而不是靠投影。
// 3. 强调色是明亮的系统蓝，只出现在 CTA、板块图标、链接上，不铺满界面。
// 4. 标题极粗（800）且字号明显大于正文；正文行距宽松。
// 5. 语义色（成功绿 / 警告橙 / 错误红 / 信息青）用来区分各板块的图标色。
//
// 这个文件只声明数据，不引用 ui/：themes/ 目录被 state/、workshop/、validator 共用，
// 跨进 ui/ 会把依赖方向弄反（见 theme_pack.dart 顶部注释）。
import 'theme_pack.dart';

/// Today 主题的固定 id。`state/appearance_state.dart` 用它做出厂默认值，
/// 因此这里必须是一个合法的 theme id（小写 + 连字符）。
const String todayThemePackId = 'today';

/// 出厂默认外观：全新安装（从未写过任何外观偏好）落到这套主题。
/// 用户一旦选过配色来源（预设 / 自定义 / 壁纸取色），就不再兜底 ——
/// 见 appearance_state.dart 的 `_load()`。
const ThemePack todayPack = ThemePack(
  id: todayThemePackId,
  name: '今日 Today',
  titleZh: '今日 Today',
  titleEn: 'Today',
  description: '深蓝渐变、半透明深卡、极粗标题与一枚蓝色胶囊按钮。',
  tags: ['深色', '渐变', '卡片', '今日'],
  palette: ThemePaletteSpec(
    // seed 决定「跟随主题」的强调色底：取 CTA 蓝。
    seed: 0xFF3B92F0,
    seedDark: 0xFF3B92F0,
    tintHue: 210,
    tintChroma: 0.55,
    // 顶部蓝光 + 左下暖光都压得很淡：Today 的背景只有"一点颜色"，不是两团光斑。
    glowOpacity: 0.55,
    light: ThemeColorOverrides(
      // 浅色版是 Today 的"白天映照"，不是截图里的原样（截图只有深色）。
      // 目的只是让浅色模式不塌，配色关系（蓝强调 + 冷灰面）保持一致。
      backdropTop: 0xFFE8EFF6,
      backdropBottom: 0xFFF6F8FB,
      glowPrimary: 0xFFBFD8F0,
      glowSecondary: 0xFFEBDCC4,
      surface: 0xFFF7F9FC,
      onSurface: 0xFF0E1922,
      onSurfaceVariant: 0xFF4A5763,
      outline: 0xFF94A2B0,
      outlineVariant: 0xFFD3DDE7,
      primary: 0xFF1D77D0,
      onPrimary: 0xFFFFFFFF,
      primaryContainer: 0xFFD6E8FA,
      onPrimaryContainer: 0xFF0B3C6B,
      userBubble: 0xFF1D77D0,
      onUserBubble: 0xFFFFFFFF,
      userBubbleBorder: 0xFF1D77D0,
      assistantBubble: 0xFFFFFFFF,
      onAssistantBubble: 0xFF111C26,
      assistantBorder: 0xFFE1E8EF,
      codeWellBg: 0xFFEFF3F8,
      codeWellHeader: 0xFFE6ECF2,
      codeWellFg: 0xFF16222D,
      codeWellBorder: 0xFFD8E1EA,
      inlineCodeBg: 0xFFEAEFF5,
      inlineCodeFg: 0xFF12639E,
      link: 0xFF1667B8,
      heading: 0xFF0B1117,
      rule: 0xFFDCE4EC,
      composerFill: 0xFFFFFFFF,
      composerBorder: 0xFFDCE4EC,
      sendButton: 0xFF1D77D0,
      onSendButton: 0xFFFFFFFF,
      patternInk: 0xFF1D3A52,
      cardFill: 0xFFFFFFFF,
      chromeFill: 0xFFF3F7FB,
      sheetFill: 0xFFFFFFFF,
      hairline: 0xFFDCE4EC,
      textTertiary: 0xFF6C7A87,
      success: 0xFF1E8A63,
      warning: 0xFFC4761F,
      danger: 0xFFC8452F,
      info: 0xFF2C86A8,
      syntaxKeyword: 0xFF12639E,
      syntaxString: 0xFF2C7A4B,
      syntaxNumber: 0xFF9A5B14,
      syntaxComment: 0xFF7C8894,
      syntaxFunction: 0xFF6B3FA0,
      syntaxType: 0xFF1F6E7A,
    ),
    dark: ThemeColorOverrides(
      // ① 背景：竖向渐变，顶部偏蓝、底部近黑。这两个 token 决定整屏的第一印象。
      backdropTop: 0xFF12293C,
      backdropBottom: 0xFF08090C,
      glowPrimary: 0xFF1F5C8F,
      glowSecondary: 0xFF4A3A22,
      // ② 面与文字：面色比背景略亮一档；主文字近白不纯白，次级/三级逐级降。
      surface: 0xFF0E1620,
      onSurface: 0xFFF2F5F8,
      onSurfaceVariant: 0xFFA7B2BD,
      outline: 0xFF3A4550,
      outlineVariant: 0xFF232C36,
      // ③ 强调：明亮的系统蓝，只给 CTA、板块图标、链接。
      primary: 0xFF3B92F0,
      onPrimary: 0xFFFFFFFF,
      primaryContainer: 0xFF13314F,
      onPrimaryContainer: 0xFFBBD9F7,
      // ④ 气泡：用户消息是蓝色实心胶囊（截图里的「问问 Today」同款），
      //    助手消息是半透明深卡，用描边而不是阴影分层。
      userBubble: 0xFF2E93F0,
      onUserBubble: 0xFFFFFFFF,
      userBubbleBorder: 0xFF2E93F0,
      assistantBubble: 0xFF16222E,
      onAssistantBubble: 0xFFE8EEF4,
      assistantBorder: 0xFF243241,
      // ⑤ 代码块：比卡片再深一档，避免和正文卡糊在一起。
      codeWellBg: 0xFF0C151E,
      codeWellHeader: 0xFF131F2A,
      codeWellFg: 0xFFD8E2EC,
      codeWellBorder: 0xFF24313F,
      inlineCodeBg: 0xFF14212C,
      inlineCodeFg: 0xFF7FC3FF,
      // ⑥ 文字层级与分隔：heading 是标题专用色（纯白），rule/hairline 是极细线。
      link: 0xFF5AAAF5,
      heading: 0xFFFFFFFF,
      rule: 0xFF1F2B38,
      hairline: 0xFF26333F,
      textTertiary: 0xFF7E8B97,
      // ⑦ 输入框与发送键：悬浮半透明、大圆角、蓝色实心按钮。
      composerFill: 0xFF16222E,
      composerBorder: 0xFF25313D,
      sendButton: 0xFF2E93F0,
      onSendButton: 0xFFFFFFFF,
      // ⑧ 各层实心面（玻璃被关掉时的兜底，以及顶栏/底部面板）。
      cardFill: 0xFF14202B,
      chromeFill: 0xFF0D151E,
      sheetFill: 0xFF14202B,
      // ⑨ 语义色 —— 对应 Today 里各板块标题图标的不同颜色。
      success: 0xFF2FA37A,
      warning: 0xFFE08A3C,
      danger: 0xFFE2574C,
      info: 0xFF4FB5D6,
      patternInk: 0xFF8FA7BC,
      // ⑩ 代码高亮跟着同一套冷暖关系走，不另起色相。
      syntaxKeyword: 0xFF7FC3FF,
      syntaxString: 0xFF7FD1A6,
      syntaxNumber: 0xFFF0B072,
      syntaxComment: 0xFF6B7A88,
      syntaxFunction: 0xFFB49CF0,
      syntaxType: 0xFF5FCBD6,
    ),
  ),
  surfaces: ThemeSurfaceSpec(
    // glass = 保留引擎默认的半透明玻璃面，再用下面的透明度/描边微调。
    // 这是 Today 与内置 5 套主题最大的结构差别：paper/flat/outlined 都是实面。
    preset: ThemeSurfacePreset.glass,
    chromeBlur: 20,
    sheetBlur: 22,
    cardOpacity: 0.78,
    pillOpacity: 0.85,
    hairlineWidth: 0.7,
    rimOpacity: 0.55,
    // Today 的卡片几乎看不到投影，靠 0.7dp 描边和背景亮度差分出来。
    shadowOpacity: 0.0,
    glowLayout: ThemeGlowLayout.corners,
    pattern: ThemeBackdropPattern.none,
  ),
  typography: ThemeTypographySpec(
    // 不引入新字体：截图里中文就是平台默认无衬线，换字体会让英文/数字露馅。
    uiFont: 'system',
    readingFont: 'system',
    headingFont: 'system',
    readingScale: 1.03,
    readingLineHeight: 1.66,
    readingLetterSpacing: 0.15,
    headingScale: 1.18,
    // Today 的主标题是极粗的（截图「你好，Labravel」），800 比默认的 600 重一档。
    headingWeight: 800,
    headingLetterSpacing: -0.1,
    codeScale: 0.96,
  ),
  shapes: ThemeShapeSpec(
    cornerStyle: ThemeCornerStyle.squircle,
    cornerScale: 1.2,
    borderWidth: 0.7,
    turnGap: 16,
    inTurnGap: 8,
    gutter: 18,
    bubbleCorners: ThemeBubbleCorners.uniform,
    bubbleRadius: 20,
    cardRadius: 22,
    codeRadius: 12,
    composerRadius: 26,
    bubblePadH: 18,
    bubblePadV: 12,
  ),
  components: ThemeComponentSpec(
    // 顶部是"标题直接在渐变上"，没有玻璃条 —— 所以用 minimal 而不是 glass。
    headerStyle: ThemeHeaderStyle.minimal,
    headerTitleFont: ThemeHeaderTitleFont.heading,
    composerStyle: ThemeComposerStyle.floatingGlass,
    sendButtonStyle: ThemeSendButtonStyle.primary,
    sendButtonShape: ThemeSendButtonShape.circle,
    // 用户消息走实心蓝，和「问问 Today」按钮同一套语言。
    userBubbleStyle: ThemeUserBubbleStyle.accent,
    assistantStyle: ThemeAssistantStyle.card,
    useReadingFontForReply: true,
    suggestionCardStyle: ThemeSuggestionCardStyle.glass,
    codeBlockStyle: ThemeCodeBlockStyle.card,
    codeHeaderStyle: ThemeCodeHeaderStyle.plain,
    turnDivider: ThemeTurnDivider.none,
    headingStyle: ThemeHeadingStyle.accent,
    bulletStyle: ThemeBulletStyle.dot,
    composerHint: ThemeLocalizedText(zh: '管理你的兴趣和优先级…', en: 'Manage your interests and priorities…'),
  ),
  emptyState: ThemeEmptyStateSpec(
    // editorial = 大标题 + 宽正文的左对齐版式，对应 Today 首屏那种"一段话开篇"。
    layout: ThemeEmptyLayout.editorial,
    heroStyle: ThemeHeroStyle.glyph,
    heroGlyph: 'T',
    heroScale: 1.0,
    useReadingFontForGreeting: true,
    showConnectedSubtitle: true,
    suggestionsDisplay: ThemeSuggestionsDisplay.grid,
    greeting: ThemeLocalizedText(zh: '今天想从哪儿开始', en: 'Where should today start'),
    subtitle: ThemeLocalizedText(
      zh: '说说你手上正在做的事，我把它拆成能落地的下一步。',
      en: 'Tell me what is on your plate; I will turn it into next steps.',
    ),
  ),
);
