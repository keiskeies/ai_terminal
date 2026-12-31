import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/safety_guard.dart';
import '../core/permission_policy.dart';
import '../models/change_plan.dart';
import '../providers/terminal_provider.dart' as tp;
import '../utils/agent_ui_text.dart';
import '../utils/risk_explainer.dart';
import '../services/tool_capabilities.dart';
import '../core/ui_text.dart';
import '../core/app_toast.dart';
import 'instrument.dart';

/// 证据行头部高 30：v4 `.ev-head{height:30px}`，能装下 20px dense 徽标。
const double _kHeadHeight = 30.0;

/// 证据行命令/头部字号 11.5：v4 `.ev-head{font-size:11.5px}` 的 mono 口径。
const double _kEvidenceFontSize = 11.5;

/// 状态槽宽 2：v4 `.ev.st-run/.ev.st-wait{border-left:2px solid}`。
const double _kStatusSlotWidth = 2.0;

/// `$` 提示符不透明度 0.55：v4 `.ev-cmd::before{opacity:.55}`（mono t4 55%）。
const double _kPromptOpacity = 0.55;

/// 运行态 wash 渐变终点 60%：v4 `.ev.st-run{...transparent 60%}`。
const double _kRunWashStop = 0.6;

/// 等待态 wash 渐变终点 55%：v4 `.ev.st-wait{...transparent 55%}`。
const double _kWarnWashStop = 0.55;

/// 统一命令块：左侧 2px 状态槽（运行 run / 等待 warn / 完成透明）+ 命令文本 + 顶部状态徽标与操作
///
/// 由 `_TerminalPageState._buildCommandBlock` 系列方法提取而来，包含：
/// 复制按钮、执行按钮、危险命令内联确认按钮。
class AgentCommandBlock extends StatelessWidget {
  final String command;

  /// 命令说明：AI 在“说明:”行写的一句话，说明这条命令做什么、有什么影响。
  final String? description;

  final ThemeColors tc;
  final tp.TerminalTab? tab;
  final bool showAutoExecute;
  final bool isLoading;

  /// 当前正在执行的命令（用于显示加载态 / 禁用其它按钮）
  final String? executingCommand;

  /// 引擎此刻真的在执行这一条（任务 phase 已经进入执行阶段）。
  ///
  /// 引擎执行不会设置 [executingCommand]，所以运行中样式/计时不能只靠
  /// 命令串相等来判断；这个信号由时间线按"最后一条无结果命令"给出。
  final bool runningNow;

  /// 本次执行的实际开始时间。
  ///
  /// 不能拿命令事件的 timestamp：那条事件在等待用户确认时就发了，
  /// 会把确认等待算进执行耗时。时间线在真正开始执行时记下这一笔，
  /// 块内只负责按秒刷新显示。
  final DateTime? runningSince;

  /// 当前等待内联确认的危险命令（与 [command] 相等时显示确认/取消按钮）
  final String? pendingConfirmCommand;

  /// 等待审批的变更计划（WP1）：与风险说明、确认按钮同屏展示
  final ChangePlan? pendingChangePlan;

  /// 是否为工具调用（非 shell 命令）：不显示执行按钮，避免把工具参数当命令执行
  final bool isTool;

  /// 是否已有执行结果：用于区分"执行前确认"和"历史变更影响"
  final bool executed;

  /// 命令发出时的风险等级快照（safe/info/warn/blocked）
  final String? riskLevel;

  /// 命令发出时的权限处置快照（execute/confirm/reject）
  final String? permissionDecision;

  /// 确认上下文：「将在 N 台主机上执行 …」。null 表示单机/无影响面需要提醒。
  final String? confirmContext;

  /// 工具调用发出时的可逆性快照（full/partial/none/unknown）。
  ///
  /// 只有工具事件带这个值：能力矩阵在工具类里声明，渲染层拿不到工具实例。
  /// shell 命令的可逆性由 [RiskExplainer.explain] 当场判定，不走这个字段。
  final String? reversibility;

  /// 执行命令回调（点击执行按钮时触发）
  final void Function(String command, bool dangerous, tp.TerminalTab tab)?
      onExecute;

  /// 确认执行危险命令回调（点击「确认执行」时触发，由调用方解析当前活动 tab）
  final void Function(String command)? onConfirm;

  /// 拒绝/取消执行危险命令回调（点击「取消」时触发）
  final VoidCallback? onReject;

  const AgentCommandBlock({
    super.key,
    required this.command,
    required this.tc,
    this.description,
    this.tab,
    this.showAutoExecute = false,
    this.isLoading = false,
    this.executingCommand,
    this.runningNow = false,
    this.runningSince,
    this.pendingConfirmCommand,
    this.pendingChangePlan,
    this.isTool = false,
    this.executed = false,
    this.riskLevel,
    this.permissionDecision,
    this.reversibility,
    this.confirmContext,
    this.onExecute,
    this.onConfirm,
    this.onReject,
  });

  @override
  Widget build(BuildContext context) {
    return _buildCommandBlock(context);
  }

  /// 统一命令块：左侧 2px 状态槽 + 命令文本 + 顶部状态徽标与操作
  Widget _buildCommandBlock(BuildContext context) {
    final ui = AgentUiText.of(context);
    final trimmed = command.trim();
    if (trimmed.isEmpty) return const SizedBox.shrink();

    // 用局部变量保证 tab 的空提升
    final tab = this.tab;
    final canExecute = tab != null &&
        tab.isConnected &&
        showAutoExecute &&
        !isTool &&
        !executed;
    // 优先使用事件里的快照：命令发出时的等级与处置，不能在渲染时按当前
    // 权限档位重算，否则切换档位会让历史命令改口。
    final safetyLevel = riskLevel == null
        ? SafetyGuard.check(trimmed)
        : SafetyLevel.values.firstWhere(
            (level) => level.name == riskLevel,
            orElse: () => SafetyGuard.check(trimmed),
          );
    final decision = permissionDecision;
    final isWaitingConfirm = !executed && pendingConfirmCommand == trimmed;
    final plan = pendingChangePlan;
    final planForThis = plan != null &&
        ((plan.command != null && plan.command == trimmed) ||
            (plan.toolName != null && trimmed.startsWith(plan.toolName!)));
    final levelDangerous = !isTool &&
        (safetyLevel == SafetyLevel.warn || safetyLevel == SafetyLevel.blocked);
    final dangerous = isTool ? isWaitingConfirm : levelDangerous;
    // 旧事件没有 permissionDecision：blocked 仍按硬拦截展示
    final hardBlocked = !isTool &&
        !executed &&
        !isWaitingConfirm &&
        (decision == kPermissionDecisionReject ||
            (decision == null && safetyLevel == SafetyLevel.blocked));
    final notExecuted = !isTool &&
        !executed &&
        decision == kPermissionDecisionConfirm &&
        !isWaitingConfirm;
    final allowed = !isTool &&
        !executed &&
        decision == kPermissionDecisionExecute &&
        levelDangerous;
    final requiresConfirm = isTool
        ? isWaitingConfirm
        : (decision == kPermissionDecisionConfirm ||
            (decision == null && levelDangerous));
    // 手动执行按钮只给非 blocked 级命令；等待确认的 blocked 命令不能绕开引擎确认
    final blockedLevel = !isTool && safetyLevel == SafetyLevel.blocked;

    // 引擎正在跑的就是这一条：头部换成「执行中 + 已用时间」，
    // 用 run 蓝标当前状态（v4：run 只给正在发生），长命令不用去底部状态条找进度。
    final isRunning = !executed &&
        !hardBlocked &&
        !isWaitingConfirm &&
        (runningNow || executingCommand == trimmed);

    final cmdColor = hardBlocked
        ? tc.error
        : dangerous
            ? tc.warn
            : isTool
                ? tc.textBody
                : tc.textMain;

    final accentColor = hardBlocked
        ? tc.error
        : isRunning
            ? tc.brand
            : (dangerous || notExecuted || allowed)
                ? tc.warn
                : isTool
                    ? tc.brand
                    : tc.ok;
    final label = isTool
        ? ui.toolCall
        : hardBlocked
            ? ui.blocked
            : isWaitingConfirm
                ? ui.needsConfirm
                : isRunning
                    ? ui.executing
                    : notExecuted
                        ? ui.permissionNotExecuted
                        : allowed
                            ? ui.permissionAllowed
                            : executed
                                ? ui.executedLabel
                                : dangerous
                                    ? ui.needsConfirm
                                    : ui.executable;

    // 证据行状态映射（v4 状态语法）：
    // 运行中 → run 蓝槽；等待确认/需权限/变更影响 → warn 琥珀槽；拦截 → error 槽；
    // 已完成/可执行/工具调用 → 透明槽（完成态不再用颜色占位）。
    final waitingRow = !executed &&
        (isWaitingConfirm || notExecuted || (dangerous && !isRunning));
    final boxedState = hardBlocked
        ? InstrumentState.blocked
        : isRunning
            ? InstrumentState.running
            : waitingRow
                ? InstrumentState.waiting
                : InstrumentState.done;
    final slotColor = hardBlocked
        ? tc.error
        : isRunning
            ? tc.run
            : waitingRow
                ? tc.warn
                : tc.agentCardFill;
    // 运行/等待行左侧 wash 渐变：只给正在发生或等待决定的行，完成行保持素面。
    final rowWash = isRunning
        ? LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: [tc.runBg, tc.agentCardFill],
            stops: const [0, _kRunWashStop],
          )
        : waitingRow
            ? LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [tc.warnBg, tc.agentCardFill],
                stops: const [0, _kWarnWashStop],
              )
            : null;

    final block = Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: tc.agentCardFill,
        borderRadius: BorderRadius.circular(rCard),
        border: Border.all(color: tc.agentCardBorder, width: 1),
        gradient: rowWash,
      ),
      clipBehavior: Clip.antiAlias,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 左侧 2px 状态槽（v4 `.ev.st-*{border-left:2px solid}`）：运行 run / 等待 warn / 完成透明
          Container(
            width: _kStatusSlotWidth,
            color: slotColor,
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 顶部栏：高 30（v4 `.ev-head{height:30px}`），mono 11.5，状态用 StatusBadge
                Container(
                  constraints: const BoxConstraints(minHeight: _kHeadHeight),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: tc.hairline)),
                  ),
                  child: Row(
                    children: [
                      StatusBadge(
                        state: boxedState,
                        label: label,
                        dense: true,
                        icon: isTool
                            ? Icons.build
                            : hardBlocked
                                ? Icons.block
                                : waitingRow
                                    ? Icons.warning_amber
                                    : Icons.check,
                      ),
                      if (isRunning) ...[
                        const SizedBox(width: 6),
                        _RunningElapsed(since: runningSince, tc: tc),
                      ],
                      const Spacer(),
                      // 复制按钮
                      _buildCopyButton(trimmed, tc, context),
                      const SizedBox(width: 4),
                      // 执行按钮（工具调用与已执行过的命令不给执行入口）
                      //
                      // 确认按钮不放在这里：见 _buildRiskPanel —— 它必须和影响
                      // 说明同屏，否则面板滚到底看到"删除本机文件…"时，批准
                      // 按钮还在卡片头部上方，用户得先往上滚才能点。
                      if (canExecute && !isLoading && !blockedLevel)
                        _buildExecuteButton(
                            trimmed, dangerous, blockedLevel, tc, tab)
                      else if (hardBlocked)
                        Container(
                          width: 26,
                          height: 26,
                          alignment: Alignment.center,
                          child: Icon(Icons.block, size: 13, color: tc.error),
                        ),
                    ],
                  ),
                ),
                // 命令行：v4 `.ev-head .ev-cmd` —— mono 11.5，`$` 提示符在行首（t4 55%）
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // `$` 提示符 / 工具调用前缀
                      Text(
                        isTool ? '›' : '\$',
                        style: TextStyle(
                          fontFamily: kMonoFontFamily,
                          fontFamilyFallback: kMonoFontFallback,
                          fontSize: _kEvidenceFontSize,
                          color: isTool
                              ? accentColor
                              : tc.textMuted.withValues(
                                  alpha: tc.textMuted.a * _kPromptOpacity,
                                ),
                          fontWeight: FontWeight.w400,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(width: 7),
                      // 命令文本（选区由 Agent 列表外层 SelectionArea 统一管理）
                      Expanded(
                        child: Text(
                          trimmed,
                          style: TextStyle(
                            fontFamily: kMonoFontFamily,
                            fontFamilyFallback: kMonoFontFallback,
                            fontSize: _kEvidenceFontSize,
                            color: cmdColor,
                            height: 1.45,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                // 命令说明：AI 在“说明:”行写的一句话，先讲清楚这条命令做什么
                if ((description ?? '').trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.info_outline, size: 12, color: tc.textMuted),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            description!.trim(),
                            style: TextStyle(
                              color: tc.textSub,
                              fontSize: fMicro,
                              height: 1.4,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                // 变更类命令的影响说明（远程场景下比命令本身更重要）
                // 工具块的 trimmed 是展示串（`local_file_read\n  path: …`），
                // 不是 shell 命令。把它交给命令剖析器只会得到"未知程序 →
                // 不确定"，于是每次只读工具调用都挂一块风险面板 —— 正是
                // 徽标注释里警告的"喊狼来了"。工具改由自己的快照决定：
                // 要确认 / 有批量影响面 / 有可逆性结论时才显示。
                if (dangerous ||
                    (isTool
                        ? _toolHasRiskContent
                        : RiskExplainer.needsImpactPanel(trimmed)))
                  _buildRiskPanel(tc, ui, hardBlocked, trimmed,
                      requiresConfirm: requiresConfirm,
                      changePlan: planForThis ? plan : null),
              ],
            ),
          ),
        ],
      ),
    );

    return block;
  }

  /// 工具块是否有值得展示的风险内容
  ///
  /// 只看快照，不看命令文本：工具展示串不是 shell 语法，任何"按文本再判一次"
  /// 的做法都会把 `local_file_read` 判成"未知程序，可能改状态"。
  bool get _toolHasRiskContent =>
      (confirmContext?.trim().isNotEmpty ?? false) ||
      _parseReversibility(reversibility) != null;

  Widget _buildRiskPanel(
    ThemeColors tc,
    AgentUiText ui,
    bool isBlocked,
    String command, {
    required bool requiresConfirm,
    ChangePlan? changePlan,
  }) {
    // 工具展示串（`local_file_delete\n  path: x`）不是 shell 命令，交给 explain
    // 会按 shell 语义猜类型并说成"修改服务器状态"——本机工具改的是这台机器。
    final explanation = isTool
        ? RiskExplainer.explainTool(command.split('\n').first.trim())
        : RiskExplainer.explain(command);
    // 可逆性徽标（§6.4）。两条来源不能混：
    //   - 工具：事件里的快照（能力矩阵在工具类里，UI 拿不到）
    //   - shell 命令：当场判定的结论
    // 只读命令拿到的是 notApplicable，不能给它挂"不可回滚"——
    // 在一屏 ls / cat 上刷红标，等真遇到不可逆时用户已经学会无视它了。
    final Reversibility? badgeLevel = isTool
        ? _parseReversibility(reversibility)
        : (explanation.reversibility?.applicable == true
            ? explanation.reversibility!.level
            : null);
    final manualHint = isTool ? null : explanation.reversibility?.manualHint;
    // 批准入口跟着影响说明走：两者必须在同一屏，用户是看着这段话按批准的
    final isWaitingConfirm = !executed && pendingConfirmCommand == command;
    final color = isBlocked ? tc.error : tc.warn;
    // 等待确认条（v4 `.waitbar`）：warn 边框 + warn wash；其余风险说明保持中性底。
    final washColor = isBlocked
        ? tc.errorBg
        : (isWaitingConfirm ? tc.warnBg : tc.agentCardFill);
    final borderColor = isBlocked
        ? tc.errorLine
        : (isWaitingConfirm ? tc.warnLine : color.withValues(alpha: 0.2));
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: washColor,
        borderRadius: BorderRadius.circular(rSmall),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (badgeLevel != null) ...[
            _buildReversibilityBadge(badgeLevel, tc),
            const SizedBox(height: 5),
          ],
          // 影响面（§8.2/E-2）：批量工具必须把它放在影响说明**之前** ——
          // 用户先看清"这一下会打到 5 台"，再决定要不要看下面的回滚说明。
          if (confirmContext != null && confirmContext!.trim().isNotEmpty) ...[
            Row(
              children: [
                Icon(Icons.dns_outlined, size: 11, color: color),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    confirmContext!,
                    maxLines: isWaitingConfirm ? null : 2,
                    overflow: isWaitingConfirm
                        ? TextOverflow.visible
                        : TextOverflow.ellipsis,
                    style: TextStyle(
                      color: color,
                      fontSize: fMicro,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
          ],
          Row(
            children: [
              Icon(isBlocked ? Icons.block : Icons.warning_amber,
                  size: 13, color: color),
              const SizedBox(width: 5),
              Text(
                isBlocked
                    ? ui.riskBlocked
                    : executed
                        ? ui.changeImpact
                        : isWaitingConfirm
                            ? ui.confirmImpact
                            : ui.changeImpact,
                style: TextStyle(
                  color: color,
                  fontSize: fMicro,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            explanation.impact,
            style: TextStyle(
              color: tc.textBody,
              fontSize: fMicro,
              height: 1.35,
              fontWeight: FontWeight.w500,
            ),
          ),
          if (explanation.reason != null &&
              explanation.reason!.trim().isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              ui.riskPrefix(explanation.reason!),
              style: TextStyle(color: tc.textSub, fontSize: fMicro),
            ),
          ],
          const SizedBox(height: 2),
          if (badgeLevel == Reversibility.none && manualHint != null) ...[
            // §6.4-3：确定不可逆时给出"至少先自己留个底"的可执行建议，
            // 而不是只丢一句"不可回滚"就让用户自己想办法。
            Text(
              UiText.form('建议先手动快照：{manualHint}', 'Snapshot manually first: {manualHint}', {'manualHint': manualHint}),
              maxLines: isWaitingConfirm ? null : 2,
              overflow: isWaitingConfirm
                  ? TextOverflow.visible
                  : TextOverflow.ellipsis,
              style: TextStyle(color: tc.textSub, fontSize: fMicro),
            ),
            const SizedBox(height: 2),
          ],
          Text(
            explanation.restoreHint ??
                (explanation.canRollback
                    ? ui.rollbackPrefix(explanation.rollbackCommand ?? '')
                    : ui.noRollbackSnapshot),
            // 等待确认时**不截断**：用户正在读这段话决定要不要批准，
            // 把"回滚不了"截成省略号等于在最关键的决策点上隐藏信息。
            // 非确认态（已执行的记录）仍截断，避免长命令撑高时间线。
            maxLines: isWaitingConfirm ? null : 2,
            overflow:
                isWaitingConfirm ? TextOverflow.visible : TextOverflow.ellipsis,
            style: TextStyle(
              color: explanation.canRollback || explanation.restoreHint != null
                  ? tc.textSub
                  : color,
              fontSize: fMicro,
              fontWeight: FontWeight.w500,
            ),
          ),
          if (changePlan != null) ...[
            const SizedBox(height: 8),
            _buildChangePlanSection(changePlan, tc),
          ],
          if (requiresConfirm && isWaitingConfirm) ...[
            const SizedBox(height: 7),
            _buildInlineConfirmButtons(command, tc, ui),
          ],
        ],
      ),
    );
  }

  /// 变更计划（WP1）：改什么 / 影响谁 / 怎么退 / 怎么验 / 预检结果。
  ///
  /// 三段信息必须同屏：用户是看着“影响面 + diff + 回滚”按确认的，
  /// 把其中任何一段折叠到二级弹窗都会让审批变成盲签。
  Widget _buildChangePlanSection(ChangePlan plan, ThemeColors tc) {
    final riskColor = switch (plan.riskLevel) {
      ChangePlanRisk.info => tc.ok,
      ChangePlanRisk.warn => tc.warn,
      ChangePlanRisk.destructive => tc.error,
      ChangePlanRisk.blocked => tc.error,
    };
    final dry = plan.dryRun;
    final dryLabel = dry == null || !dry.available
        ? UiText.t('预检不可用', 'Dry-run unavailable')
        : dry.success == true
            ? UiText.t('预检通过', 'Dry-run passed')
            : UiText.t('预检失败', 'Dry-run failed');
    final dryColor = dry == null || !dry.available
        ? tc.textMuted
        : dry.success == true
            ? tc.ok
            : tc.error;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: tc.bg.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(rXSmall),
        border: Border.all(color: tc.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.tune, size: 12, color: riskColor),
              const SizedBox(width: 4),
              Text(
                UiText.t('变更计划', 'Change plan'),
                style: TextStyle(
                    color: riskColor,
                    fontSize: fMicro,
                    fontWeight: FontWeight.w600),
              ),
              const Spacer(),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: dryColor.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(rXSmall),
                ),
                child: Text(
                  dryLabel,
                  style: TextStyle(
                      color: dryColor,
                      fontSize: fMicro,
                      fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SelectableText(
            plan.target,
            maxLines: 2,
            style: TextStyle(
              color: tc.textBody,
              fontSize: fMicro,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
            ),
          ),
          if (plan.affectedFiles.isNotEmpty ||
              plan.affectedServices.isNotEmpty ||
              plan.affectedHosts.isNotEmpty) ...[
            const SizedBox(height: 4),
            _planInfoLine(
              tc,
              UiText.t('影响面', 'Impact'),
              [
                if (plan.affectedFiles.isNotEmpty)
                  '${UiText.t('文件', 'files')}: ${plan.affectedFiles.join(', ')}',
                if (plan.affectedServices.isNotEmpty)
                  '${UiText.t('服务', 'services')}: ${plan.affectedServices.join(', ')}',
                if (plan.affectedHosts.isNotEmpty)
                  '${UiText.t('主机', 'hosts')}: ${plan.affectedHosts.join(', ')}',
              ].join(' · '),
            ),
            if (!plan.impactVerified)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  UiText.t('影响面为路径推断，未与主机画像核对',
                      'Impact inferred from paths; not verified against host profile'),
                  style: TextStyle(color: tc.textMuted, fontSize: fMicro),
                ),
              ),
          ],
          if (plan.hasDiff) ...[
            const SizedBox(height: 5),
            Row(
              children: [
                Text(
                  UiText.t('改动', 'Diff'),
                  style: TextStyle(
                      color: tc.textSub,
                      fontSize: fMicro,
                      fontWeight: FontWeight.w600),
                ),
                const SizedBox(width: 6),
                Text(
                  '+${plan.totalAdditions} -${plan.totalDeletions}',
                  style: TextStyle(
                      color: tc.textMuted,
                      fontSize: fMicro,
                      fontFamily: kMonoFontFamily,
                      fontFamilyFallback: kMonoFontFallback),
                ),
              ],
            ),
            for (final diff in plan.diffs)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 3),
                padding: const EdgeInsets.all(6),
                constraints: const BoxConstraints(maxHeight: 190),
                decoration: BoxDecoration(
                  color: tc.terminalBg,
                  borderRadius: BorderRadius.circular(rXSmall),
                ),
                child: SingleChildScrollView(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SelectableText(
                      diff.unified.isEmpty
                          ? UiText.t('（无内容差异）', '(no content difference)')
                          : diff.unified,
                      style: TextStyle(
                        color: tc.terminalGreen,
                        fontSize: fMicro,
                        fontFamily: kMonoFontFamily,
                        fontFamilyFallback: kMonoFontFallback,
                        height: 1.35,
                      ),
                    ),
                  ),
                ),
              ),
          ],
          const SizedBox(height: 4),
          _planInfoLine(tc, UiText.t('回滚', 'Rollback'), plan.rollbackPlan),
          if (plan.verifyPlan.isNotEmpty) ...[
            const SizedBox(height: 3),
            _planInfoLine(
              tc,
              UiText.t('验证', 'Verify'),
              plan.verifyPlan.join('；'),
            ),
          ],
          if (dry != null && dry.available && dry.command.isNotEmpty) ...[
            const SizedBox(height: 3),
            _planInfoLine(tc, UiText.t('预检命令', 'Validator'), dry.command),
            if (dry.output.trim().isNotEmpty)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 3),
                padding: const EdgeInsets.all(5),
                constraints: const BoxConstraints(maxHeight: 110),
                decoration: BoxDecoration(
                  color: tc.terminalBg,
                  borderRadius: BorderRadius.circular(rXSmall),
                ),
                child: SingleChildScrollView(
                  child: SelectableText(
                    dry.output.length <= 1200
                        ? dry.output
                        : '${dry.output.substring(0, 1200)}\n…',
                    style: TextStyle(
                      color: dryColor,
                      fontSize: fMicro,
                      fontFamily: kMonoFontFamily,
                      fontFamilyFallback: kMonoFontFallback,
                    ),
                  ),
                ),
              ),
          ] else if (dry != null && !dry.available) ...[
            const SizedBox(height: 3),
            Text(
              dry.unavailableReason ?? '',
              style: TextStyle(color: tc.textMuted, fontSize: fMicro),
            ),
          ],
        ],
      ),
    );
  }

  /// 可逆性徽标：固定位置、固定四档文案（§6.4-1）
  ///
  /// `unknown` 必须和 `none` 长得不一样。把"我们不知道"渲染成"不可回滚"，
  /// 用户会以为边界是清楚的；宁可写"无法判定"，也不给假确定性。
  Widget _buildReversibilityBadge(Reversibility level, ThemeColors tc) {
    late final String label;
    late final IconData icon;
    late final Color color;
    switch (level) {
      case Reversibility.full:
        label = UiText.t('可完整回滚', 'Fully restorable');
        icon = Icons.history;
        color = tc.ok;
      case Reversibility.partial:
        label = UiText.t('可部分恢复', 'Partially restorable');
        icon = Icons.help_outline;
        color = tc.warn;
      case Reversibility.none:
        label = UiText.t('不可回滚', 'Not reversible');
        icon = Icons.report_gmailerrorred;
        color = tc.error;
      case Reversibility.unknown:
        label = UiText.t('无法判定', 'Restorability unknown');
        icon = Icons.question_mark;
        color = tc.textSub;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(rSmall),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 10, color: color),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: fMicro,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _planInfoLine(ThemeColors tc, String label, String value) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 52,
          child: Text(
            label,
            style: TextStyle(
                color: tc.textMuted,
                fontSize: fMicro,
                fontWeight: FontWeight.w600),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
                color: tc.textSub, fontSize: fMicro, height: 1.35),
          ),
        ),
      ],
    );
  }

  /// 解析事件里存的可逆性快照。无法识别时返回 null（宁可不显示，也不猜）。
  static Reversibility? _parseReversibility(String? name) {
    if (name == null) return null;
    for (final level in Reversibility.values) {
      if (level.name == name) return level;
    }
    return null;
  }

  /// 复制按钮
  Widget _buildCopyButton(String text, ThemeColors tc, BuildContext context) {
    final ui = AgentUiText.of(context);
    return GestureDetector(
      onTap: () {
        Clipboard.setData(ClipboardData(text: text));
        clearTopToast();
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(ui.copied, style: const TextStyle(fontSize: fSmall)),
            duration: const Duration(seconds: 1),
            behavior: SnackBarBehavior.floating,
            margin: const EdgeInsets.all(16),
          ),
        );
      },
      child: Container(
        width: 28,
        height: 28,
        alignment: Alignment.center,
        child: Icon(Icons.copy, size: 13, color: tc.textSub),
      ),
    );
  }

  /// 命令执行按钮（带背景色的三角形按钮）
  Widget _buildExecuteButton(String command, bool dangerous, bool isBlocked,
      ThemeColors tc, tp.TerminalTab tab) {
    final isExecuting = executingCommand == command;
    final hasAnyExecuting = executingCommand != null;
    final isDisabled = isBlocked || (hasAnyExecuting && !isExecuting);

    final color = isBlocked
        ? tc.error
        : dangerous
            ? tc.warn
            : tc.run;

    return GestureDetector(
      onTap: isDisabled ? null : () => onExecute?.call(command, dangerous, tab),
      child: Container(
        width: 28,
        height: 28,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color:
              isDisabled ? tc.agentCardFill : color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(rSmall),
          border: isDisabled
              ? null
              : Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: isExecuting
            ? SizedBox(
                width: 14,
                height: 14,
                child:
                    CircularProgressIndicator(strokeWidth: 1.5, color: color),
              )
            : isBlocked
                ? Icon(Icons.block, size: 14, color: tc.error)
                : Icon(Icons.play_arrow, size: 18, color: color),
      ),
    );
  }

  /// 危险命令内联确认/取消按钮（替代弹窗）
  Widget _buildInlineConfirmButtons(
      String command, ThemeColors tc, AgentUiText ui) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 取消按钮
        GestureDetector(
          onTap: onReject,
          child: Container(
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: tc.dataCard,
              borderRadius: BorderRadius.circular(rSmall),
              border: Border.all(color: tc.border),
            ),
            child: Text(ui.cancel,
                style: TextStyle(
                    fontSize: fSmall,
                    color: tc.textSub,
                    fontWeight: FontWeight.w500)),
          ),
        ),
        const SizedBox(width: 4),
        // 确认执行按钮
        GestureDetector(
          onTap: () => onConfirm?.call(command),
          child: Container(
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: tc.warnBg,
              borderRadius: BorderRadius.circular(rSmall),
              border: Border.all(color: tc.warnLine),
            ),
            child: Text(ui.confirmExecute,
                style: TextStyle(
                    fontSize: fSmall,
                    color: tc.warn,
                    fontWeight: FontWeight.w600)),
          ),
        ),
      ],
    );
  }
}

/// 带执行按钮的代码块 — 每条命令独立成块，复用统一命令块样式
Widget buildCodeBlockWithExecuteButton(
  String codeBlock,
  ThemeColors tc,
  tp.TerminalTab? tab,
  bool showAutoExecute,
  bool isLoading, {
  String? executingCommand,
  String? pendingConfirmCommand,
  void Function(String command, bool dangerous, tp.TerminalTab tab)? onExecute,
  void Function(String command)? onConfirm,
  VoidCallback? onReject,
}) {
  final lines = codeBlock.trimRight().split('\n');
  final children = <Widget>[];

  for (final line in lines) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
    children.add(AgentCommandBlock(
      command: trimmed,
      tc: tc,
      tab: tab,
      showAutoExecute: showAutoExecute,
      isLoading: isLoading,
      executingCommand: executingCommand,
      pendingConfirmCommand: pendingConfirmCommand,
      onExecute: onExecute,
      onConfirm: onConfirm,
      onReject: onReject,
    ));
  }

  if (children.isEmpty) return const SizedBox.shrink();

  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: children,
  );
}

/// 纯代码块（非 shell）
Widget buildPlainCodeBlock(String codeBlock, ThemeColors tc) {
  return Container(
    margin: const EdgeInsets.symmetric(vertical: 6),
    padding: const EdgeInsets.all(pCompact),
    decoration: BoxDecoration(
      color: tc.agentCardFill,
      borderRadius: BorderRadius.circular(rCard),
      border: Border.all(color: tc.border),
    ),
    child: Text(
      codeBlock.trimRight(),
      style: TextStyle(
        fontFamily: kMonoFontFamily,
        fontFamilyFallback: kMonoFontFallback,
        fontSize: fMono,
        color: tc.textSub,
        height: 1.4,
      ),
    ),
  );
}

/// 运行中的已用时间：每秒刷新一次，格式与操作单里的耗时一致。
///
/// `since` 由调用方给出（时间线在真正开始执行的那一刻记下）；
/// 手动的独立命令块拿不到起点时，退化为组件挂载时间。
class _RunningElapsed extends StatefulWidget {
  final DateTime? since;
  final ThemeColors tc;

  const _RunningElapsed({this.since, required this.tc});

  @override
  State<_RunningElapsed> createState() => _RunningElapsedState();
}

class _RunningElapsedState extends State<_RunningElapsed> {
  late DateTime _fallbackStart;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _fallbackStart = DateTime.now();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void didUpdateWidget(covariant _RunningElapsed oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.since != widget.since) _fallbackStart = DateTime.now();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  static String _format(int seconds) {
    if (seconds < 60) return '${seconds}s';
    final m = seconds ~/ 60;
    final s = seconds % 60;
    if (m < 60) return '${m}m${s.toString().padLeft(2, '0')}s';
    final h = m ~/ 60;
    return '${h}h${(m % 60).toString().padLeft(2, '0')}m';
  }

  @override
  Widget build(BuildContext context) {
    final seconds =
        DateTime.now().difference(widget.since ?? _fallbackStart).inSeconds;
    if (seconds <= 0) return const SizedBox.shrink();
    return Text(
      _format(seconds),
      style: TextStyle(
        color: widget.tc.textSub,
        fontSize: fMicro,
        fontFamily: kMonoFontFamily,
        fontFamilyFallback: kMonoFontFallback,
      ),
    );
  }
}
