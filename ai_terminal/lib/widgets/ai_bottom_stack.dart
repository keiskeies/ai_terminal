/// 手机竖屏底栏的层叠预算（WP2）。
///
/// `_buildBottomBar` 是 AI 面板底部的一块纵向栈：批准条、重连横幅、运行条、
/// 执行清单、目标横幅、记忆候选、输入框、指标条都长在这里。手机竖屏聊天视口
/// 实测只有 140–220px，八层若都按桌面尺寸常驻，输入框上方会被挤成一条缝。
///
/// 这里把「哪些层此刻在场」收成一个纯函数：终端页只负责把状态喂进来，规则
/// 本身与 widget 树无关，可单测。桌面（compact = false）原样透传 —— 所有手机
/// 规则都不生效，保证桌面像素级不变。
///
/// 角色表（新增底栏层时先在这张表里选一个角色，再在 [resolveBottomStack] 里
/// 排优先级）：
///
/// | 层 | 角色 | 手机行为 | 桌面行为 |
/// |---|---|---|---|
/// | 待确认批准条 | 常驻·最高优先 | 出现时其余常驻层让位，永远可见 | 不变 |
/// | ReconnectingBanner | 互斥（连接态横幅） | 显示时临时压掉指标条 | 不变 |
/// | MemoryCandidateCard | 可折叠（一行 chip） | 32px 单行 chip，点开仍是完整卡 | 不变（完整卡） |
/// | LiveOperationBar | 常驻 | 不变（高「层」，占预算名额） | 不变 |
/// | PlanPanel 贴底 | 可折叠 | 默认折叠为头部一行（含当前步），点开在 168 内滚 | 不变（按步数自动展开） |
/// | AgentGoalBanner | 常驻·单行 | 仅当贴底清单在场时压成单行（去副标题） | 不变（两行） |
/// | 模式胶囊（手机编排态） | 常驻（≤32） | 不变 | — |
/// | AIPromptInput | 常驻 | `dense`：一行起步，随输入长高 | 不变（两行） |
/// | AgentMetricsBar | 常驻·单行（~24） | 见 WP3 | 不变 |
///
/// 三条规则：
/// - **R-A 常驻层去重**：同一时刻手机底栏里高度超过
///   [kBottomStackTallLayerThreshold] 的非输入层至多
///   [kBottomStackMaxTallLayers] 个（批准条不计）。优先级：
///   批准条 > 重连横幅 > 运行条 > 折叠清单 > 目标 > 记忆 chip。
/// - **R-B 折叠态一行化**：清单、记忆卡、目标横幅各有自己的折叠/压缩形态，
///   折叠形态的高度都控制在阈值内（见各 widget 的 dense 实现），不再二次放大。
/// - **R-C 运行中不双报状态**：运行中用阶段名 + 墙钟（LiveOperationBar），
///   指标条 `running: true` 分支只显示数字（AgentMetricsBar），保持现状。
library;

/// 「高」层判定阈值：设计稿 WP2 R-A 规定「高度 > 32 的非输入层至多 2 个」。
///
/// 32 的量级依据：折叠态清单头部的自然高度（fSmall 行高 16 + 上下内边距 8×2 +
/// 上下边框 2 ≈ 33）装不进 32；压缩态目标横幅（28）与记忆 chip（32）正好落在
/// 阈值以内，所以它们不占名额。
const double kBottomStackTallLayerThreshold = 32.0;

/// R-A：手机竖屏底栏同时在场的「高」层上限（批准条不计）。
///
/// 取 2 而不是 3：最坏态（运行中 + 清单 + 目标 + 记忆）实测底栏总高需 ≤ 0.45×780
/// ≈ 350px；运行条（~57）+ 折叠清单（~41）已占约 100px，再放进第三个高层
/// （重连横幅 ~36 或未压缩目标 ~59）就会把输入框顶到视口一半以下。
const int kBottomStackMaxTallLayers = 2;

/// 解析后的底栏各层可见性。字段名与 `_buildBottomBar` 里的渲染顺序一一对应。
class BottomStackLayers {
  /// 待确认批准条（常驻最高优先）。
  final bool approvalBar;

  /// ReconnectingBanner。
  final bool reconnecting;

  /// LiveOperationBar（运行条）。
  final bool liveOperation;

  /// PlanPanel 贴底。
  final bool plan;

  /// AgentGoalBanner。
  final bool goal;

  /// 目标横幅是否压成单行（去副标题行）。
  final bool goalDense;

  /// MemoryCandidateCard。
  final bool memory;

  /// AgentMetricsBar。
  final bool metrics;

  const BottomStackLayers({
    required this.approvalBar,
    required this.reconnecting,
    required this.liveOperation,
    required this.plan,
    required this.goal,
    required this.goalDense,
    required this.memory,
    required this.metrics,
  });
}

/// 按 WP2 角色表与 R-A 规则计算底栏各层是否渲染。
///
/// 输入都是「状态里有没有」的原始事实，与像素无关；返回值才是渲染决策。
BottomStackLayers resolveBottomStack({
  /// 手机竖屏紧凑栈（`_isMobile`）。false = 桌面：原样透传，不做任何压缩。
  required bool compact,

  /// 有待确认命令（引擎自动流程或手动播放），批准条要钉底。
  required bool approvalPending,
  required bool reconnecting,
  required bool liveOperation,
  required bool planPinned,
  required bool goal,
  required bool memoryCandidates,

  /// 当前有任务（终态也保留指标条，数字位置不随任务结束跳动）。
  required bool hasTask,
}) {
  if (!compact) {
    return BottomStackLayers(
      approvalBar: approvalPending,
      reconnecting: reconnecting,
      liveOperation: liveOperation,
      plan: planPinned,
      goal: goal,
      goalDense: false,
      memory: memoryCandidates,
      metrics: hasTask,
    );
  }

  // 批准条最高优先：它出现说明任务卡在「等你点头」上，计划 / 目标 / 记忆 / 重连
  // 本次让位。只是不渲染，不丢状态：批准处理后下一帧自动回来。
  //
  // WP5：批准态下仍必须能暂停 / 停止（任务卡在 waitingConfirm 上还是活任务，
  // 不能逼用户只能「确认」或「取消」）。因此运行条保留为唯一的高层名额 ——
  // 它是暂停 / 停止动作的唯一入口。批准条本身不计高层名额（R-A），所以这里
  // 不破坏「高层至多 2 个」；批准条 + 运行条 + 输入框 + 指标条仍然满足
  // 「批准条 + 输入 + 指标条 ≤ 视口 − 100」的验收预算（360×780 实测见
  // bottom_stack_budget_test.dart）。
  if (approvalPending) {
    return BottomStackLayers(
      approvalBar: true,
      reconnecting: false,
      liveOperation: liveOperation,
      plan: false,
      goal: false,
      goalDense: false,
      memory: false,
      metrics: hasTask,
    );
  }

  // 角色表：重连横幅显示时临时压掉指标条（此时数字不是用户关心的事，
  // 连接状态才是）。
  final showMetrics = hasTask && !reconnecting;

  var tallUsed = 0;
  // 按优先级依次占「高」层名额：重连横幅（~36）> 运行条（~57）> 折叠清单（~41）。
  // 名额用完后，后面的高层本次不渲染（状态仍在，名额释放后自动回来）。
  bool takeTall(bool wanted) {
    if (!wanted) return false;
    if (tallUsed >= kBottomStackMaxTallLayers) return false;
    tallUsed++;
    return true;
  }

  final showReconnecting = takeTall(reconnecting);
  final showLiveOp = takeTall(liveOperation);
  final showPlan = takeTall(planPinned);

  // 目标横幅：设计稿规则「仅当同时有贴底清单且手机」时压成单行（去副标题，
  // 28px ≤ 阈值，不再占名额）；否则保留完整两行（轮次/备注信息不丢）。
  // 目标横幅本身不参与淘汰：它带着暂停/结束按钮，是运行中唯一能中途停下的入口。
  final goalDense = goal && showPlan;
  // 记忆 chip 恒为 32px 单行（见 MemoryCandidateCard.dense），不超过阈值，不占名额。
  final showMemory = memoryCandidates;

  return BottomStackLayers(
    approvalBar: false,
    reconnecting: showReconnecting,
    liveOperation: showLiveOp,
    plan: showPlan,
    goal: goal,
    goalDense: goalDense,
    memory: showMemory,
    metrics: showMetrics,
  );
}
