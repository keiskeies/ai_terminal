# GPU 空转占用修复设计（空闲仍以刷新率整窗重绘）

- 日期：2026-12-08
- 状态：待实施
- 关联现象：RTX 4060 Ti 上 `ai_terminal.exe` 空闲时 3D 引擎持续占用 10~12%

---

## 1. 现象

应用静止在终端页（无任务执行、无输出、无鼠标操作）时，任务管理器 / GPU 引擎计数器显示 `ai_terminal.exe` 的 `engtype_3D` 持续占用 10~12%，不会回落。

## 2. 实测证据

以下数据来自本机正在运行的实例（Debug 构建，pid 5916），采集时应用处于静止状态。

### 2.1 GPU 占用（4 次采样，间隔 2s）

```powershell
Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine |
  Where-Object { $_.Name -like "*pid_<PID>*" -and $_.Name -like "*engtype_3D*" } |
  Select-Object Name, UtilizationPercentage
```

| 采样 | 3D 引擎利用率 |
|---|---|
| 1 | 11% |
| 2 | 10% |
| 3 | 11% |
| 4 | 12% |

### 2.2 帧率（Dart VM Service `getVMTimeline`）

| 指标 | 实测 |
|---|---|
| `Frame`（cat=Dart）begin 事件 | 291 个 |
| 时间跨度 | 9.1s |
| 平均帧率 | **32.1 fps** |
| 显示刷新率 | 32 Hz（虚拟显示器 2240×1400） |

结论：静止状态下应用**每个 vsync 都在产帧**，帧率被钉在刷新率上。正常 Flutter 应用静止时应为 0 帧。

### 2.3 每帧的渲染代价（同一 timeline 窗口）

| 事件 | 次数 | 折算每帧 |
|---|---|---|
| `Canvas::saveLayer` | 1110 | ≈ 3.8 次 |
| `virtual impeller::TypographerContextSkia::CreateGlyphAtlas` | 1158 | ≈ 4.0 次 |
| `RenderPassGLES::EncodeCommandsInReactor` | 1136 | ≈ 3.9 次 |
| `LAYOUT (root)` / `PAINT (root)` | 582 / 582 | 1 次（某重绘边界子树） |

12% × 9.1s ÷ 291 帧 ≈ **每帧 3.7ms 的 GPU 时间**。也就是说，占用不是某个特效“太重”，而是「整窗幅面 × 每秒 32 次」叠出来的。

### 2.4 谁在产帧（widget 树快照，间隔 4s 两次）

```
_PulsingIcon(state: _PulsingIconState#b288f(ticker active))
FadeTransition(opacity: AnimationController#6bfe8(▶ 0.833)➩Cubic ...)
```

两次快照（间隔 4 秒）同一个 `_PulsingIconState` 都是 `ticker active`，控制器状态为 `▶`（运行中），值在变（0.833 → 0.995...）。全树其余 38 个 ticker 均为 `inactive`，另 4 个 `active but muted`（后台 tab 被 `TickerMode` 关闭，不产帧）。

结论：**唯一持续产帧源就是计划面板里“进行中步骤”的呼吸图标**。

## 3. 根因

### 3.1 直接原因

[plan_panel.dart#L343-L369](../ai_terminal/lib/widgets/plan_panel.dart#L343-L369)：

```dart
late final AnimationController _controller = AnimationController(
  vsync: this,
  duration: const Duration(milliseconds: 600),
)..repeat(reverse: true);
```

`_PulsingIcon` 的渲染条件是 `step.status == PlanStepStatus.inProgress`（[plan_panel.dart#L240-L242](../ai_terminal/lib/widgets/plan_panel.dart#L240-L242)）。而计划状态来自模型某次回答里声明的 `[>]` 标记，**任务暂停 / 取消 / 超时 / 失败后不会回退**：`pauseTask()` 只改 `AgentStatus`，不动 `PlanStep`。

于是出现：任务 15:24 被用户暂停（`任务已暂停 (暂停前状态: AgentStatus.waitingConfirm)`），计划里那一步永远停在 `inProgress` → `_PulsingIcon` 永远 `repeat` → 应用永远 32fps。

### 3.2 为什么 13px 的图标能耗 12%

1. 当前渲染后端是 **Impeller（OpenGLESSDF）**（见 `dev_run_video3.log` 第 6 行）。Impeller 不做局部重绘，任何一帧变化都要重新编码并绘制整个窗口，小动画与整窗动画的 GPU 成本同量级。
2. 每帧 3.8 次 `saveLayer`（圆角裁剪 / 透明度叠加）意味着 3~4 张离屏纹理的分配与合成；文本图集每帧重建一次。
3. Debug 构建 + 远程桌面虚拟显示器（向日葵 IDD / Microsoft Remote Display Adapter）进一步放大单帧成本。

### 3.3 同类隐患（同一个 bug 模式）

| 位置 | 动画 | 触发条件 | 是否会“挂住” |
|---|---|---|---|
| [plan_panel.dart#L343](../ai_terminal/lib/widgets/plan_panel.dart#L343) | `repeat(reverse: true)` 600ms | `step.status == inProgress` | **会**（暂停/取消后状态不回退） |
| [host_card.dart#L142-L154](../ai_terminal/lib/widgets/host_card.dart#L142-L154) | `repeat()` 1500ms 脉冲点 | `host.lastStatus == 'success'` | **会**（只要曾经连成功过就永远闪） |
| [plan_panel.dart](../ai_terminal/lib/widgets/plan_panel.dart) 的 `PlanPanel` 头部/贴底常驻 | — | — | 同上，受 `_PulsingIcon` 影响 |
| [terminal_page.dart#L8363](../ai_terminal/lib/pages/terminal_page.dart#L8363) `_ModeCapsule` 雷达 | `repeat()` 2000ms | 仅编排态，退出时 `stop()` | 不会（已正确绑定） |
| [ai_fox_avatar.dart#L69-L77](../ai_terminal/lib/widgets/ai_fox_avatar.dart#L69-L77) | 每 3.2s 眨 320ms | 实例挂载 | 不会（占空比约 10%，可接受） |
| [empty_state.dart#L104-L148](../ai_terminal/lib/widgets/empty_state.dart#L104-L148) `PulsingContainer` | `repeat(reverse: true)` | 无引用 | 死代码，直接删 |

## 4. 修复目标与验收标准

### 4.1 目标

1. 任何**非运行态**（空闲 / 暂停 / 等待确认 / 结束 / 失败 / 历史回看）下，应用帧率为 0。
2. 运行态保留现有视觉（进行中步骤呼吸、编排雷达、狐狸眨眼），不牺牲可读性。
3. 修复必须落在「状态 → 动画」的绑定上，而不是靠 `TickerMode` 兜底：暂停时画面本来就不该闪。

### 4.2 验收标准

| 项 | 修复前 | 修复后 |
|---|---|---|
| 静止时 3D 引擎占用 | 10~12% | **≤ 1%** |
| 静止时 `getVMTimeline` 帧数（10s 窗口） | ≈ 290 | **0**（不再有任何常驻装饰动画） |
| 任务运行中 | 正常呼吸 | 不变 |
| 任务暂停 / 结束 | 仍在呼吸 | 静态图标 |
| `flutter analyze` | 0 issue | 0 issue |
| `flutter test` | 全绿 | 全绿，新增用例通过 |

## 5. 详细改动设计

### 5.1 P0-1：`PlanPanel` 的进行中图标绑定运行态

#### 5.1.1 API 变更

[plan_panel.dart#L11-L39](../ai_terminal/lib/widgets/plan_panel.dart#L11-L39) 新增一个可选参数：

```dart
/// 是否给「进行中」步骤的图标做呼吸动画。
///
/// 必须是"任务真的在跑"的布尔值（thinking/executing），不能用
/// "计划里有没有 inProgress 步骤"来推断 —— 任务暂停/取消后计划状态
/// 不会回退，用后者会让图标永久闪下去（实测空转 32fps、GPU 10%+）。
/// 为 false 时图标定格为完全不透明、原始尺寸，且不产生任何帧。
final bool pulseInProgress;
```

构造函数默认值取 **`false`**（安全侧默认值）：动画必须主动开，漏传的后果是"少一个装饰"，而不是"整窗永远按刷新率重绘"。四个正式调用点逐个显式传值（见 5.1.3）。

#### 5.1.2 实现

`_buildStepRow` 增加参数并透传（[plan_panel.dart#L208-L243](../ai_terminal/lib/widgets/plan_panel.dart#L208-L243)）：

```dart
Widget _buildStepRow(PlanStep step, {required bool isCurrentStep}) {
  ...
  child: isCurrent
      ? _PulsingIcon(
          icon: icon,
          size: 13,
          color: color,
          animate: widget.pulseInProgress,
        )
      : Icon(icon, size: 13, color: color),
```

`_PulsingIcon` 改造（[plan_panel.dart#L327-L369](../ai_terminal/lib/widgets/plan_panel.dart#L327-L369)）：

```dart
class _PulsingIcon extends StatefulWidget {
  final IconData icon;
  final double size;
  final Color color;
  final bool animate;

  const _PulsingIcon({
    required this.icon,
    required this.size,
    required this.color,
    required this.animate,
  });
  ...
}

class _PulsingIconState extends State<_PulsingIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 600),
  );

  @override
  void initState() {
    super.initState();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant _PulsingIcon old) {
    super.didUpdateWidget(old);
    if (old.animate != widget.animate) _syncAnimation();
  }

  /// 开关切换：true 时重新起循环；false 时停表并定格在"完全显示"。
  ///
  /// 定格值取 1.0 而不是 0.45：停表状态下 opacity/scale 都是 1.0，
  /// 视觉上就是一个正常图标，不会看起来"闪到一半卡住"。
  /// 这里只在 initState / didUpdateWidget 调用，不在 build 中写值，
  /// 避免 AnimationController impress 期间的 setState 冲突。
  void _syncAnimation() {
    if (widget.animate) {
      if (!_controller.isAnimating) _controller.repeat(reverse: true);
    } else {
      _controller.stop();
      _controller.value = 1.0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 结构保持不变：始终是 FadeTransition + ScaleTransition。
    // 换成条件分支会让切换瞬间重建子树，InkWell 的 hover 态会抖一下。
    return FadeTransition(
      opacity: Tween<double>(begin: 0.45, end: 1.0).animate(
        CurvedAnimation(parent: _controller, curve: Curves.easeInOut),
      ),
      child: ScaleTransition(
        scale: Tween<double>(begin: 0.85, end: 1.0).animate(
          CurvedAnimation(parent: _controller, curve: Curves.easeInOut),
        ),
        child: Icon(widget.icon, size: widget.size, color: widget.color),
      ),
    );
  }
}
```

> 为什么不用「`animate ? _PulsingIcon(...) : Icon(...)`」：两种写法视觉效果等价，但前者在状态切换的同一帧里替换了 widget 类型，Element 会被重建，`InkWell` 的按压/悬停态和最近的滚动位置都会重置。控制控制器比替换 widget 便宜且稳定。

#### 5.1.3 四个调用点的判定

| 调用点 | 现状 | 传入 | 说明 |
|---|---|---|---|
| [terminal_page.dart#L5423](../ai_terminal/lib/pages/terminal_page.dart#L5423)（回答卡片底部的清单） | 无 | `isAgentRunning && isLastTurn` | 历史回合一律静态；只有"最后一轮 + 正在跑"才呼吸 |
| [terminal_page.dart#L5480](../ai_terminal/lib/pages/terminal_page.dart#L5480)（事件流底部的清单） | 无 | `isAgentRunning && isLastTurn` | 同上。历史会话里残留的 `inProgress` 不得再产帧 |
| [terminal_page.dart#L6797](../ai_terminal/lib/pages/terminal_page.dart#L6797)（贴底常驻清单） | 无 | `agentState.isRunning` | 暂停 / 等待确认 / 终态即定格 |
| [operation_sheet.dart#L241](../ai_terminal/lib/widgets/operation_sheet.dart#L241)（操作单） | 无 | `isLiveTurn` | 操作单内的历史回合（`isLiveTurn == false`）静止 |

判定口径说明：

- `isAgentRunning` 在 [terminal_page.dart#L4188](../ai_terminal/lib/pages/terminal_page.dart#L4188) 处由 `agentState.isRunning` 传入，而 [`AgentState.isRunning`](../ai_terminal/lib/models/agent_state.dart#L71-L72) 定义为 `thinking || executing` —— 正好就是"引擎真的在推进"的两个状态。
- 贴底清单在 `paused` / `waitingConfirm` 时仍然显示（见 [`_planPinnedActive`](../ai_terminal/lib/pages/terminal_page.dart#L6598-L6604)），此时图标定格，语义上等于"停在这儿了"，比继续闪更准确。
- `isLastTurn` 保证历史回合不会因为一次性 `inProgress` 残留而长期持有 ticker。

### 5.2 P0-2：主机卡片的“成功”脉冲点改为静态

[host_card.dart#L142-L154](../ai_terminal/lib/widgets/host_card.dart#L142-L154) 现在的条件是 `host.lastStatus == 'success'`，语义是"最近一次连接成功"，与"正在连接"无关，**没有动画的理由**。主机列表页在场时，每张连过的主机卡片都会永远 32fps 脉动。

改造：删掉 `_PulsingDot`（[host_card.dart#L289-L348](../ai_terminal/lib/widgets/host_card.dart#L289-L348)），两个分支合并为同一个装饰点，只靠颜色区分状态：

```dart
Positioned(
  top: -1,
  right: -1,
  child: Container(
    width: 10,
    height: 10,
    decoration: BoxDecoration(
      color: _statusColor,
      shape: BoxShape.circle,
      border: Border.all(color: tc.card, width: 2),
    ),
  ),
),
```

- `success` 保持 `tc.ok` 绿、`failed` 红、`timeout` 灰，信息量不丢。
- 若产品侧坚持要"活跃感"：把 `repeat()` 换成只播一次的入场动画（`_controller.forward()`，1.5s 后停在 1.0），而不是无限循环。本设计默认走静态方案。

### 5.3 P0-3：清理死代码

[empty_state.dart#L103-L148](../ai_terminal/lib/widgets/empty_state.dart#L103-L148) 的 `PulsingContainer` 全仓库无引用（仅定义处出现），删除。它内部用 `Opacity` 包裹 `child`，一旦被误用就是一个每帧 `saveLayer` 的坑。

### 5.4 P1：狐狸头像眨眼收敛为“进场有限次”

`AiFoxAvatar` 在前台常驻时会周期性眨眼。实测修复 P0 后，剩下唯一的产帧源就是它：
帧间隔呈「13 帧 × 31ms + 3218ms 空窗」的簇状分布，正好是 0.32s 眨眼 / 3.2s 周期，
空闲平均 4~5fps。装饰性动效不该长期占着刷新率。

- 新增 `AiFoxAvatar.maxBlinks`（`int?`，null = 无限，保持默认行为不变）。
- 面板头（[terminal_page.dart#L3831](../ai_terminal/lib/pages/terminal_page.dart#L3831)）改为 `animate: false`：身份标识不承担"运行中"语义。
- 空会话引导块（[terminal_page.dart#L4086](../ai_terminal/lib/pages/terminal_page.dart#L4086)）传 `maxBlinks: 3`：进场约 10 秒内眨 3 次，让"它是活的"这个印象成立，之后停表回到零帧。次数取 3 的依据是 3 × 3.2s ≈ 10 秒 —— 足够覆盖用户注意到空面板并读完引导文案的时间，再长就只是持续耗电。

### 5.5 不做的改动（明确边界）

- **不引入全局"动画总开关"**（如用 `TickerMode` 包整页）：会连带关掉输入光标、滚动动效、连接动画，且掩盖真正的状态绑定错误。
- **不改成 `Opacity` 静态渲染**：`Opacity` 在子树上是 `saveLayer`，比 `FadeTransition`（合成阶段插值）更贵。
- **不改 Impeller / 关闭硬件加速**：会改变整个应用的渲染路径，风险远大于收益。
- **不做窗口遮挡检测**（`AppLifecycleState` 里暂停渲染）：Flutter Windows 最小化本身已停帧，桌面被遮挡时继续渲染是平台行为，属于另一个议题。

## 6. 边界与回归风险

| 场景 | 期望行为 | 需验证 |
|---|---|---|
| 任务运行中，步骤推进 | 进行中那一步呼吸，其余静态 | 手动跑一个多步任务 |
| 任务暂停 → 恢复 | 暂停时定格，恢复后重新呼吸 | `pause()` / `resume()` |
| 等待确认（`waitingConfirm`） | 定格（贴底清单仍在，按钮可点） | 触发一条 `ask` / 危险命令确认 |
| 任务取消 / 失败 / 达最大步数 | 定格，不残留 ticker | 取消一次任务后看 GPU |
| 切换 tab（后台 tab 有历史 inProgress） | 后台 tab 由 `TickerMode` 静音，且 `pulseInProgress=false` 双保险 | 两个 tab 各留一份历史计划 |
| 历史会话回看（`isLastTurn == false`） | 定格 | 打开旧会话 |
| 组件热重载 / `didUpdateWidget` 切换 | 动画状态正确启停，无 `setState during build` 异常 | 改 `isRunning` 前后各热重载一次 |
| 主机列表页停留 | 静态点，GPU ≈ 0 | 打开主机列表静置 |

注意：`_syncAnimation()` 内的 `_controller.value = 1.0` 会 `notifyListeners`，只能在 `initState` / `didUpdateWidget` 调用，**绝不能在 `build` 中调用**。

## 7. 测试计划

### 7.1 Widget 单测（新增）

文件：`ai_terminal/test/plan_panel_pulse_test.dart`

1. `pulseInProgress: false` + 一个 `inProgress` 步骤 → `pump()` 后 `AnimationController` 不在动画中：
   - 断言方式：`await tester.pump(const Duration(seconds: 1))` 后 `tester.binding.hasScheduledFrame == false`。
2. `pulseInProgress: true` → 同上断言为 `true`（仍在产帧），随后 `pump` 到 dispose 不抛异常。
3. 属性切换：`true → false` 后一帧后 `hasScheduledFrame == false`（验证 `didUpdateWidget` 生效）。
4. 视觉不变性：`true` 时 `FadeTransition` 存在且 `opacity.value` 落在 0.45~1.0；`false` 时定值 1.0。

文件：`ai_terminal/test/host_card_static_dot_test.dart`

5. `lastStatus: 'success'` 的 `HostCard` `pumpAndSettle` 后无待处理帧（`hasScheduledFrame == false`）。

### 7.2 手动验收

见 §8 脚本，修复前后各跑一次。

### 7.3 回归

`cd ai_terminal && flutter analyze && flutter test`（按 AGENTS.md 要求）。

## 8. 验收与复测脚本

### 8.1 静止 GPU 占用

```powershell
$appPid = (Get-Process ai_terminal -ErrorAction Stop).Id
1..5 | ForEach-Object {
  $c = Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine |
       Where-Object { $_.Name -like "*pid_$appPid*" -and $_.Name -like "*engtype_3D*" }
  $sum = ($c | Measure-Object -Property UtilizationPercentage -Sum).Sum
  Write-Output ("sample{0} 3D={1}%" -f $_, $sum)
  Start-Sleep -Seconds 2
}
```

判定：5 次采样全部 ≤ 1%。

### 8.2 静止帧率（VM Service）

应用由 `flutter run` 启动后，从日志取出 `A Dart VM Service on Windows is available at: http://127.0.0.1:<PORT>/<TOKEN>/`：

```powershell
$base = "http://127.0.0.1:<PORT>/<TOKEN>/"
$tl = Join-Path $env:TEMP 'vm_timeline.json'
curl.exe -s --max-time 90 ($base + "getVMTimeline") -o $tl
$raw = Get-Content $tl -Raw
$ms = [regex]::Matches($raw, '"name":"Frame","cat":"Dart","tid":\d+,"pid":\d+,"ts":(\d+),"ph":"b"')
$ts = $ms | ForEach-Object { [int64]$_.Groups[1].Value }
$span = (($ts | Measure-Object -Maximum).Maximum - ($ts | Measure-Object -Minimum).Minimum) / 1000000.0
Write-Output ("frames={0} span={1}s fps={2}" -f $ms.Count, [math]::Round($span,1), [math]::Round($ms.Count/$span,1))
```

判定：静止 10s 窗口内帧数 ≤ 3（偶发眨眼），即 `fps ≈ 0`。

### 8.3 补充对照

用 Release 构建（`./build_all.sh current` 或 `flutter build windows --release`）复测一次，确认修复后的空闲占用不是靠 Debug 的额外开销"看起来变低"。

### 8.4 实测结果（profile 构建，`flutter run -d windows --profile`）

| 阶段 | 静止 GPU（4~5 次采样） | 静止帧率 |
|---|---|---|
| 修复前（Debug，pid 5916） | 10~12% | 291 帧 / 9.1s ≈ 32.1 fps |
| 仅完成 P0（profile） | 0~1% | 52 帧 / 12s ≈ 4.3 fps |
| 完成 P0 + P1（profile） | **0% × 4** | **0 帧 / 15.1s = 0 fps** |
| 完成 P0 + P1（Debug 重启，pid 42544） | **0% × 5** | **0 帧 / 15.1s = 0 fps**（`saveLayer` 0 次） |

Debug 实例额外用 widget 树复核：`ticker active`（未静音）由修复前的 1 个降为 **0 个**，剩余 4 个均为后台 tab 的 `active but muted`（不产帧）。

中间态的定位方法值得保留：把 `getVMTimeline` 清空后取 12s 干净窗口，按帧间隔看分布 ——
`13 帧 × 31ms + 3218ms 空窗` 的簇状节奏正好对上 `AiFoxAvatar` 的 0.32s 眨眼 / 3.2s 周期，
这才确认剩余的产帧源是空会话引导块的头像，进而引入 `maxBlinks`。

验收口径（复测时照此判定）：

- GPU：连续 4 次采样全部为 0%（允许偶发 1% 的监控面板采集瞬时尖峰，但不得持续）。
- 帧率：`clearVMTimeline` 后 10~15s 窗口内 `Frame` 事件为 0。
- 功能：运行中的任务仍能看到进行中步骤呼吸；暂停 / 结束 / 历史回看为静态图标。

## 9. 落地顺序与回滚

| 顺序 | 改动 | 风险 | 回滚 |
|---|---|---|---|
| 1 | `plan_panel.dart`：`pulseInProgress`（默认 `false`，安全侧）+ `_PulsingIcon.animate` | 低（默认值让漏传变成"不闪"） | 还原单文件 |
| 2 | 四个调用点传参（terminal_page ×3、operation_sheet ×1） | 低（只影响动画启停） | 删除实参即回退 |
| 3 | `host_card.dart`：删除 `_PulsingDot`，改静态点 | 极低（纯视觉） | 还原（文件在 git 中，改动小） |
| 4 | `empty_state.dart`：删除 `PulsingContainer` | 无（无引用） | 还原 |
| 5 | 新增两个 widget 测试 | 无 | 删除测试文件 |
| 6 | P1：`AiFoxAvatar` 面板头 `animate: false` | 低（视觉微调，需产品确认） | 改回 `true` |

每一步都可独立提交、独立回滚；第 1、2 步合起来即可消除空转，其余为同类隐患清理。

## 10. 附：本次未纳入范围的相关开销（CPU，非 GPU）

- 5 条 SSH 连接各自每约 2s 发一次空闲保活探测（`SSHService._probeWhenIdle`）。
- `ServerMonitorPanel` 每个 active tab 每 10s 起一次 PowerShell + 多个 `Get-CimInstance`（WMI 较重）。
- `RunbookScheduler` 每 30s 一次 tick（空转时几乎无成本）。

如需进一步降底噪，另开一份设计，不与本次动画修复混在一起。
