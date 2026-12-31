import 'package:flutter/material.dart';
import 'constants.dart';

/// 主题感知颜色工具 - 根据当前主题自动返回深色/浅色模式对应的颜色
/// 使用方式：ThemeColors.of(context).bg
///
/// v4「工业仪表」状态语法：
///   run（蓝）= 正在发生 / 主操作 / 焦点；accent / ok（绿）= 完成 / 在线 / 品牌标记；
///   warn / gold（琥珀）= 等待决定；error（红）= 失败 / 拦截。
class ThemeColors {
  final bool isLight;

  ThemeColors._(this.isLight);

  factory ThemeColors.of(BuildContext context) {
    return ThemeColors._(Theme.of(context).brightness == Brightness.light);
  }

  /// 6 档表面阶梯：inset（终端/代码）< canvas（窗口底）< s1 卡片 < s2 悬停/数据卡
  /// < s3 浮层 < s4 选中/控件底（浅色顺序不同，见 constants.dart）。
  Color get bg => isLight ? cBgLight : cBg;
  Color get card => isLight ? cCardLight : cCard;
  Color get cardElevated => isLight ? cCardElevatedLight : cCardElevated;
  // 通用 token：保留供其它需要"比面板亮一档"的容器使用；AI 回答卡片已统一
  // 改用下面的 agentCardFill，不再用它做填充。
  Color get dataCard => isLight ? cCardDataLight : cCardData;

  /// AI 回答里的卡片（执行清单、结论、证据、命令、事件、思考块）：与 demo 一致，
  /// 不填背景色，只靠 1px 边框 + 间距分层。去掉外层气泡后，原先比面板亮一档的
  /// dataCard 会让每张卡变成"浮起来的独立色块"；透明填充让内容直接坐在面板上，
  /// 视觉权重回到文字与状态标记。深浅主题同为透明，边框由 tc.border 自动适配。
  Color get agentCardFill => Colors.transparent;

  /// AI 内容卡片的统一边框线（命令行 / 正文 / 结果卡 / 执行清单 / 过程行）。
  ///
  /// 这几张卡在同一条回答里上下相邻，边框粗细/深浅只要有一处不同，看上去就像
  /// 来自两套版式。统一走这个 token，颜色随主题自动适配。
  Color get agentCardBorder => border;

  Color get surface => isLight ? cSurfaceLight : cSurface;

  /// 浮层/弹窗轮廓：34%（深）/ 38%（浅），比普通线强一档，浮层不靠阴影也能立住。
  Color get borderStrong => isLight ? cBorderStrongLight : cBorderStrong;

  // 边框
  Color get border => isLight ? cBorderLightTheme : cBorder;
  Color get borderHover => isLight ? cBorderLightHover : cBorderHover;
  Color get hairline => isLight ? cHairlineLight : cHairline;

  /// 24px 坐标纸网格线（只给大面积底，不给卡片内）。
  Color get grid => isLight ? cGridLight : cGrid;
  Color get gridStrong => isLight ? cGridStrongLight : cGridStrong;

  /// 熄灭态 LED 方点 / 进度条刻度线。
  Color get ledOff => isLight ? cLedOffLight : cLedOff;
  Color get tick => isLight ? cTickLight : cTick;

  // 文字
  Color get textMain => isLight ? cTextMainLight : cTextMain;
  Color get textBody => isLight ? cTextBodyLight : cTextBody;
  Color get textSub => isLight ? cTextSubLight : cTextSub;
  Color get textMuted => isLight ? cTextMutedLight : cTextMuted;

  // 终端
  Color get terminalBg => isLight ? cTerminalBgLight : cTerminalBg;
  Color get terminalOutput => isLight ? cTerminalOutputLight : cTerminalOutput;
  Color get terminalGreen => isLight ? cTerminalGreenLight : cTerminalGreen;

  /// 弹层蒙层底色（66% 不透明，配合 InstrumentScrim 扫描线使用）。
  Color get scrim => isLight ? cScrimLight : cScrim;

  /// 输入框底：canvas 档，与卡片(s1)/浮层(s3)区分开（v4 `.fieldm` 口径）。
  Color get inputFill => bg;

  /// 浮影：深色 72% 黑 + 1px 轮廓环；浅色 18%/8% 双层。只有浮层可用。
  List<BoxShadow> get shadowFloat => isLight ? shadowFloatLight : shadowFloatDark;

  // Agent
  Color get agentGreen => isLight ? cAgentGreenLightMode : cStatusOk;
  Color get agentGreenLight => isLight ? cAgentGreenLightMode : cStatusOk;

  // run 蓝（主操作/焦点/运行）
  Color get brand => isLight ? cBrandLight : cBrand;
  Color get brandHover => isLight ? cBrandLightHover : cBrandHover;
  Color get brandPressed => isLight ? cBrandLightPressed : cBrandPressed;
  Color get brandBg => isLight ? cBrandLightBg : cBrandBg;
  Color get run => brand;
  Color get runHi => brandHover;
  Color get runPressed => brandPressed;
  Color get runBg => brandBg;
  Color get runLine => isLight ? cRunLineLight : cRunLine;

  /// 实心品牌色/语义色（按钮、开关、实心标签）上的前景色。
  /// 深色主题填充是亮色 → 近黑墨 #071000（对 run 6.75 / accent 8.04）；浅色主题填充是深色 → 白。
  Color get onAccent => isLight ? cOnAccentLight : cOnAccentDark;

  // 琥珀（等待决定 / 台账）
  Color get gold => isLight ? cGoldLight : cGold;
  Color get goldBg => isLight ? cGoldBgLight : cGoldBg;
  Color get warn => isLight ? cStatusWarnLight : cStatusWarn;
  Color get warnBg => isLight ? cStatusWarnBgLight : cStatusWarnBg;
  Color get warnLine => isLight ? cWarnLineLight : cWarnLine;

  // 红（失败 / 拦截）
  Color get error => isLight ? cStatusErrorLight : cStatusError;
  Color get errorBg => isLight ? cStatusErrorBgLight : cStatusErrorBg;
  Color get errorLine => isLight ? cErrorLineLight : cErrorLine;

  // 绿（完成 / 在线 / 品牌标记）
  Color get ok => isLight ? cStatusOkLight : cStatusOk;
  Color get okBg => isLight ? cStatusOkBgLight : cStatusOkBg;
  Color get okLine => isLight ? cOkLineLight : cOkLine;
  Color get accent => ok;
  Color get accentHi => isLight ? cAccentHiLight : cAccentHi;
  Color get accentLo => isLight ? cAccentLoLight : cAccentLo;
  Color get accentBg => okBg;

  // 用户消息是"引用块"：与 demo 一致的近底色 + 极淡顶部染色 + 1px 细边框，
  // 不用整块高饱和气泡。WP2 会把用户消息改为左侧刻度条 + YOU 标签，以下 getter 保留兼容。
  Color get userBubble => isLight ? cCardDataLight : cCardData;
  Color get userBubbleBorder => isLight ? cBorderStrongLight : cBorderStrong;

  /// 引用块顶部一层极淡高光（与 color 互斥，调用处只给 gradient）。
  LinearGradient get userBubbleGradient => LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        stops: const [0.0, 0.6],
        colors: [Color.alphaBlend(runBg, userBubble), userBubble],
      );
}
