# Agent 会话压缩二期设计（分级淘汰 → 净收益门控 → 观测清理）

状态：**全部已实施（批次一 D1/D2 + 批次二 D4/D5/D7 + 批次三 D6/D8/D9，未提交）**；D3 经核实**不成立，已由 D7 取代**（见 §5-D3）。一期（阈值比例化 + P0 代码抽取）已落地并验证。
审计日期：2026-12-01（main + 一期未提交改动）。行号以本次快照为准，会随代码漂移——**定位请以符号名为准**。
适用范围：`ai_terminal/lib/services/compaction_facts.dart`、`agent_engine.dart`、`history_policy.dart`、`observation_masking.dart`、`lib/providers/agent_provider.dart`、`lib/models/conversation.dart`、`lib/utils/goal_continuation.dart`、`test/compaction_facts_test.dart`、`test/token_compaction_test.dart`、`test/observation_masking_test.dart`、`test/agent_persistence_regression_test.dart`
关联：AGENTS.md R1（await 后代际复核）/ R3（会话隔离）/ R5（终态一致）/ R8（无界缓冲必须有上限）；`docs/agent-operation-sheet-design.md`（操作单是 P0 终态的数据源）

---

## 1. 背景与本文定位

一期把压缩从「写死 16000 token + 全靠提示词叮嘱模型保留」改成了「窗口 × 0.8 触发 + P0 事实由代码从 typed events 确定性抽取」。二期回答的是：**这套机制在长任务里实际会怎么失效**。

对标方法：查阅了 Claude Code（snip / microcompact / context-collapse / auto-compact 四层 + idle compaction）、Codex CLI（`model_auto_compact_token_limit`，默认窗口 90%，有 Mid-Turn Compaction）、Cline（Auto Compact + Memory Bank + Focus Chain）、OpenCode（时间戳投影 + 五段摘要），以及 The Complexity Trap（observation masking vs LLM 摘要的对照实验）与 ACE（context collapse）两篇论文。结论是我们在两点上**已经领先**（原文不删只标记、P0 不经模型），在四点上**明显缺失**（见 §3；其中淘汰方向、净收益门控、旧工具输出三层已在二期补上，剩摘要演化与压缩可见性）。

一句话结论：**一期的分级抽取本身是对的，但它的三个上限方向反了或会被污染，导致越长的会话保留得越差；而压缩本身只在任务终局后触发，长任务中途唯一在缩历史的是无标记的硬丢线。**

审计之后补一条结论修正：中途那层原本打算靠「步边界再跑一次滚动压缩」补上（原 D3）。实现前核实发现方向错了——中途撑爆窗口的不是会话历史，而是引擎活历史里的命令观测，而观测**不落库**（事实 E），所以拿 store 侧的滚动压缩去治它，既治不到病根，又要在任务执行中途重写引擎历史。改由零模型成本的观测 masking + 把两条回收通道都变成用户可见的事件来治（现 D7），原 D3 作废。

## 2. 已核实的代码事实（设计依据）

**事实 A：压缩只在任务终局后触发，任务中途不发生。**
`_maybeAutoCompact` 只有两个调用点，都在任务 future 完成之后：`agent_provider.dart:1451`（startTask 后）、`:1783`（resumeTask 后）。`agent_engine.dart` 内 grep 不到任何 compaction 调用（只有 `compactionTokenBudget` getter）。引擎每步都调 `_trimMessages`（20 处调用点），但那是 `HistoryPolicy` 的 0.9 保险丝。
后果：一个 60 步的任务跑的过程中，先落地的是 `trimMessages` 的丢弃——它丢消息时**既不打 `rolledUp` 也不产摘要**，即一期把 `tokenBudgetRatio` 从 0.7 抬到 0.9 想避免的那条路径，只是从「常发」变成「长任务才发」。证据级别：代码级（调用点穷举）。

**事实 B：六个分级上限全部是「先到先得」，留下的是最旧 N 条。**
`_addCapped` 的判定是 `if (target.length >= max) return;`（`compaction_facts.dart:522`），而 `extract` 按会话时间正序遍历消息。于是 `_maxConstraints = 8` 留最老 8 条用户消息，`_maxFailures = 10` 留最老 10 次失败。AI 正在打的那个失败、用户第 12 轮补的约束，都进不了只读区。证据级别：代码级 + 探针实测（见事实 D）。

**事实 C：只读区一旦被老区占满，`mergePinned` 会让后续压缩永久停止吸收。**
`mergePinned`（`compaction_facts.dart:116`）是既有条目先占位、本轮新增排后面，超预算的行按剩余空间裁剪，剩余 < `_minPinnedLineRoom`（24）就 `break outer`。因此老区满 → 本轮新增一行都拿不到预算 → 摘要内容不再增长，但调用方照常把消息标记 `rolledUp`。**这是静默的信息净损失**：原文还在库里，但 AI 视图里既不展开也不进摘要。证据级别：代码级。

**事实 D：目标模式续跑提示词以 user 角色持久化，正在淹没原话池。**
`buildGoalContinuationPrompt`（`goal_continuation.dart:267`）生成的文本经 `startTask` → `appendMessagePair(userContent: goal)` 落库成 user 消息（`agent_provider.dart:1307`）。它带 `kGoalContinuationPrefix`（`【目标模式 · 自动续跑】`）、轮次计数与固定约定文字，单条约 174 字符。`_isStatusNoise` 的噪声名单只有 `⚠️ 本轮声明了` / `以下 ` / `任务已取消`，认不出它。
探针实测（临时测试，已删除）：10 轮目标模式 + 第 9 轮夹一条真实约束「只用 apt，不要重启机器」——

```
原话条数 = 8，其中续跑提示词占 8/8
真实用户约束是否在里面 = false
```

同一场景把约束挪到第 3 轮则 `= true`，因为它抢在名额用完前落位。也就是说：**只读区现在能记住第 3 轮说的话，记不住第 9 轮说的话，而且 61% 的预算（8 × 183 ≈ 1464 / 2400）花在重复的模板文字上。**
这是会真的执行命令的产品最不能接受的一类丢失（业界有过公开事故：长邮箱触发压缩把「我发话之前不要动手」这句话吃掉，agent 随后开始批量删邮件）。证据级别：探针实测。

**事实 E：`观测:` 消息不落库，所以它不是压缩输入的压力来源。**
`compaction_facts.dart:329` 的 `startsWith('观测:')` 是防御性的，Agent 模式下 `conv.messages` 里没有观测消息（引擎只把它们加进 `_conversationHistory`）。持久化的 user 消息只有三类：用户目标、`用户补充:` 前缀的运行中补充（`:1504`，前缀已剥）、目标模式续跑提示词。
这条限定了 §5-D5 的收益边界：**观测 masking 只能作用于引擎的活历史，不能算进 store 侧压缩的收益。** 证据级别：代码级（`appendMessage` 调用点穷举）。

**事实 F：进展区是 `summary(summary)` 递归，而我们的原文并没有删。**
`summarizeRolling`（`agent_engine.dart:5050`）把上一版摘要的进展区交给模型重写。这是自由摘要最确定的失败模式（每次重写都可能漏一点、编一点，ACE 称 context collapse）。但别人只能在旧摘要上接着摘是因为原文丢了——我们 `rolledUp` 只打标记、`conv.messages` 全量留库，**本来有重建的条件**。证据级别：代码级。

**事实 G：固定保留 12 条原文，压缩不保证净收益。**
`keepCount = _compactKeepRounds * 2 = 12`（`agent_provider.dart:44`、`:2596`）。一条 30 条短消息的会话，压掉 18 条换成一份最多 4000 字符的摘要，占用可能不降反升；`_compactThresholdRounds = 20` 又会让它每 20 轮再烧一次 AI。证据级别：代码级（未实测具体交叉点）。

**事实 H：压缩的唯一落库是 `conversations` 单行，审计存储完全独立。**
`ConversationsDao.upsert(conv)` 是唯一写；`audit_logs` 由命令安全路径独立写。一期已确认，二期任何改动都不得把审计数据引入压缩输入或摘要——**分级判据只有「AI 下一步需不需要知道」，不做留档论证**。证据级别：代码级（一期已核）。

**事实 I（决定 D3 作废）：任务的引擎历史是 store 的超集，任务期间无法从 store 还原。**
`buildAiHistory()`（`conversation.dart:268`）只遍历 `conv.messages`。而一个正在跑的任务，它的命令观测**根本不在 `conv.messages` 里**（事实 E），中间各轮 ReAct 思考也只以节流快照的形式落盘（`agent_provider.dart` 的 `_persistAssistantCompletion`，条件是增量 > 2000 字符且距上次 ≥ 1500ms）。
所以原 D3 设想的「步边界压一次，然后 `restoreHistory(conv.buildAiHistory())` 让引擎 resync」会把**当前任务刚采集的观测与刚想的步骤整段抹掉**——引擎历史比会话历史多出来的那部分，正是任务还在跑的那部分。更糟的是压缩吸收的是 `conv.messages` 里的历史消息（上一个任务的内容），跟当前任务的上下文压力无关。
这条同时解释了另一半：**中途把窗口撑爆的是观测，不是会话历史**，所以对症的层是观测 masking（现 D7），不是 store 侧压缩。证据级别：代码级（`buildAiHistory` 数据源 + 观测写入点穷举）。

## 3. 与业界的差距

| 机制 | 业界做法 | 我们 | 差距 |
|---|---|---|---|
| 触发点 | Codex 有 Mid-Turn Compaction；Claude Code 每轮调用前查 | 仅任务终局后 | **不照搬**：事实 I 证明我们不具备中段重写的条件，改由观测层解决（D7） |
| 触发阈值 | Codex 默认窗口 90%；Claude Code 用「窗口 − 余量」 | 窗口 × 0.8 + 真实 promptTokens 分子 | 无，已对齐 |
| 原文可恢复 | `/compact` 覆盖式不可逆；OpenCode 用时间戳投影 | `rolledUp` 标记，原文与 events 全留 | **领先** |
| 关键事实保留 | Claude Code 让模型写 9 段结构化摘要（仍依赖模型配合） | 代码从 typed events 抽取，模型碰不到 | **领先** |
| 淘汰方向 | 「保留最近 N 个工具结果」「保尾」是通行写法 | 每类留最旧 N 条 → D2 后改为预算内保新 | ~~相反~~ 已修（D2） |
| 旧工具输出 | snip / microcompact 先清正文、留句柄，零模型成本；对照实验成本 −52% 且解决率 +2.6pp | 无这一层 → D7 补上（仅引擎活历史） | ~~缺层~~ 已修（D7，受事实 E 限制） |
| 摘要演化 | 研究侧结论：append/update 结构化条目，避免整段重写 | 只读区 append-only ✅ / 进展区递归重写 → D8 后 append-only + 周期性重建 | ~~半缺~~ 已修（D8） |
| 净收益门控 | Claude Code `clear_at_least`：这次至少清出 2 万才动手 | 无；固定保留 12 条 | ~~缺~~ 已修（D4） |
| 上下文回收可见性 | Claude Code 压缩后有明确提示 | 只有一直存在的 0.9 硬丢线在静默丢消息，用户与 AI 都不知道 | **缺**（D7 一并补） |
| 压缩可见性 | `/compact` 有确认交互 + 可带 focus 指令 | 只有「压缩中」横幅，不告诉用户留了什么 | 缺 |

## 4. 二期改动总表

| ID | 严重度 | 批次 | 缺陷 | 修复一句话 | 状态 |
|---|---|---|---|---|---|
| D1 | **P0** | 一 | 续跑提示词淹没原话池，第 9 轮的约束永久丢失 | 续跑消息只抽 `目标：` 行并跨轮去重；引擎注入前缀进噪声名单 | ✅ 已实施 |
| D2 | **P0** | 一 | `_addCapped` 留最旧，`mergePinned` 老区满即永久停止吸收 | 每类改「预算内保新、超限淘汰最旧」；合并给本轮新增保留预算下限 | ✅ 已实施 |
| ~~D3~~ | ~~P1~~ | 二 | ~~压缩只在任务终局后跑，中途只有无标记硬丢~~ | **作废**：事实 I——中段 resync 会抹掉当前任务的观测与思考；压力来自不落库的观测，该由观测层解决 | ❌ 由 D7 取代 |
| D4 | P1 | 二 | 无净收益门控与迟滞，短会话可能白烧 AI | 压缩前按「压缩后 AI 真正看到的那份历史」估净减少，清不出窗口 10% 就跳过并记日志 | ✅ 已实施 |
| D5 | P1 | 二 | 无压缩前后占用度量，改任何阈值都无判据 | 一条结构化日志：before/estAfter/after 占用、净减少、只读区/进展区字符、发起方 | ✅ 已实施 |
| D6 | P1 | 三 | 迟依赖场景完全没测 | 端到端压力测试：早期约束 + 中途改目标 + 失败记忆，断言压缩后仍在 AI 历史 | ✅ 已实施 |
| D7 | P1（原 P2） | 二 | 旧观测只有保尾截断，无 masking；且 0.9 硬丢线静默丢消息 | 超过最近 3 条的成功观测正文换成一行句柄；硬丢与清理两条回收通道在步边界各发一条 info 事件 | ✅ 已实施（提级，见 §5-D3） |
| D8 | P2 | 三 | 进展区 `summary(summary)` 递归漂移 | 进展区改 append-only，超限/满周期时才从原文窗口整体重建一次 | ✅ 已实施 |
| D9 | P2 | 三 | 用户不知道压缩留下了什么 | 压缩完成后落一条 info 事件：各类保留条数 + 丢弃说明 | ✅ 已实施 |

批次一是纯缺陷修复，独立可发；批次二让压缩在长任务里真正起作用（D3 作废后其实质是「门控 + 度量 + 观测层」）；批次三是增强。

D7 从 P2 提到 P1 的原因是事实 I：中段压力只能在这一层解，那它就不是锦上添花，而是批次二那格唯一的实现。

## 5. 逐项设计

### D1（P0）原话池：过滤引擎注入 + 只留目标行

现状：事实 D。

方案：
1. `_isStatusNoise` 增加对 `kGoalContinuationPrefix` 的识别——**从 `goal_continuation.dart` 导入常量，不复制字面量**（R9：改了前缀必须扇出到消费者，导入让编译器负责）。
2. 但整条丢弃会连带丢掉目标本身，所以续跑消息单独走一条支路：抽 `目标：` 那一行，作为原话条目进池并按内容去重。跨轮重复的续跑因此收敛成 1 条，模板文字（轮次计数、「不要提前结束」那套约定）不进只读区——它们本来就在每轮的实时提示词里，AI 不会看不见。
3. `用户补充:` 保持现状（前缀已剥，内容是用户真打的字，该占名额）。

边界：
- 抽取失败（没有 `目标：` 行）时整条跳过，不进池。
- 同一会话内改过目标 → 会有多条不同内容的目标行，都要保留（顺序即时间序，改目标这件事本身是 P0）。

验证：把事实 D 的探针固化成 `compaction_facts_test.dart` 的两个用例（约束在第 3 轮 / 在第 9 轮都必须在只读区），并断言续跑模板文字不出现在 `renderPinned()`。

### D2（P0）淘汰方向：预算内保新，合并保留新增份额

现状：事实 B、事实 C。

方案：
1. `_addCapped` 改为满则淘汰该类**头部**（最旧）再插入。注意 `Set` 的迭代顺序即插入顺序，`remove(first)` 可用；但淘汰后新条目的位置在尾部，渲染顺序仍是时间序，符合「越近越靠后」。
2. 关键取舍：这样单次抽取会丢最旧的用户消息，可能把**最初的目标**挤出去。缓解是两层——D1 保证目标行独立成立且跨轮去重（不重复占位），`mergePinned` 的「既有条目先落位」保证上一轮已经固化的事实不被本轮淘汰。**即「本轮窗口保新 + 跨轮累积保旧」**，两个方向各管一段，不冲突。
3. `mergePinned(existing, added, maxChars)` 增加新增份额下限：只读区预算 `P` 拆成 `existing ≤ P − floor`、`added ≥ floor`，`floor` 取 `P` 的 1/4（2400 → 600），未用完的一侧让给另一侧。这样老区满也不再是「本轮什么都记不下」。
4. 仍超预算时的淘汰顺序：先 `[终态]`、再 `[失败]`、最后才动 `[原话]` / `[变更]`——越接近「操作单已经结过账」的越先淘汰（操作单原文与 `events` 独立留库，见事实 H）。`renderPinned` 每行已自带 `- [标签] `，按标签分流不需要新格式。

边界：
- 不改摘要文本格式，`splitSummary` 的别名与未知段落处理保持不变（旧会话摘要仍要能读）。
- 淘汰只发生在只读区文本层，`conv.messages` / `events` 一个字都不动。

验证：新增用例「第 N 轮新约束能进只读区」「老区占满时本轮新增仍能落位」「预算压力下先掉终态不掉原话」。

### ~~D3（P1）任务中段的滚动压缩~~ → 作废，由 D7 取代

原方案：引擎在步边界检查 `contextTokenOccupancy >= compactionTokenBudget`，命中则回调 provider 跑一次滚动压缩，随后 `restoreHistory(conv.buildAiHistory())` 让引擎 resync。

**为什么不成立（事实 I）**：resync 的数据源 `buildAiHistory()` 只遍历 `conv.messages`，而正在跑的这个任务，它的命令观测一条都不在 `conv.messages` 里，中间各轮 ReAct 思考也只按「增量 > 2000 字符且距上次 ≥ 1500ms」节流落盘。照原方案 resync 一次，等于把**当前任务刚采的观测和刚想的步骤整段抹掉**——引擎历史比会话历史多出来的那部分，恰好就是「任务还在跑」这件事本身。而压缩吸收的是 `conv.messages` 里上一任务的历史消息，对当前任务的窗口压力毫无帮助。业界能做 Mid-Turn Compaction 的前提是他们的会话历史就是引擎历史（一个扁平消息数组），我们两者是两个东西。

原 D3 想解决的两件事，各自挪到对症的层：

| 原 D3 目标 | 现在由谁解决 |
|---|---|
| 长任务中途窗口被撑满 | D7 观测 masking——中途撑爆窗口的就是观测正文（单条上限 12000 字符），零模型成本清理，不碰任务状态 |
| 0.9 保险丝静默丢消息 | D7 的步边界上报——硬丢与清理都在步边界各发一条 info 事件，AI 与用户都能看见 |

原方案里仍然成立的部分（如果将来真要中段压缩）：resync 前必须二次代际复核（R1）、历史一次性替换不留半重写（R2）、保留窗口要比终局更保守以免折进未闭合的操作链、必须与 D4 同批以免高频小压缩。这四条留在文档里，是因为它们对**任何**未来触碰 `_conversationHistory` 的改动都适用。

### D4（P1）净收益门控与迟滞

现状：事实 G。

实施后的判据（与初稿的差别都写在这里）：

```
before         = estimateHistory(conv.buildAiHistory()) + fixedOverhead
estimatedAfter = estimateHistory(conv.buildAiHistoryWith(
                     rollingOverride: 摘要长度上界, absorbed: toCompact)) + fixedOverhead
freed          = before - estimatedAfter
自动触发时：freed <= 0 或 freed < 窗口 × 10% → 跳过（noBenefit）
           上次压缩后的真实占用为 last，before - last < 窗口 × 20% → 跳过（cooldown）
```

三处相对初稿的修正，都是实现时才看清的：

1. **不是「tokens(toCompact) − tokens(摘要)」，而是给压缩后 AI 真正看到的那份历史定价。** 初稿公式漏掉了保留段（12 条原文），会把收益算高一个整数量级，于是出现「门控说省了，压完反而更胖」。新增 `Conversation.buildAiHistoryWith({rollingOverride, absorbed})` 就是为这个——纯函数，不改动会话。
2. **`fixedOverhead` 必须前后同额计入。** 分子是 provider 上报的占用（含 system prompt 与工具描述），本地估算量不到那部分。不同额计入等于拿两个口径比大小，收益虚高一个整数量级；同额计入后 `freed` 只剩会话本身的差值，两个口径才都成立（压缩只动会话，system prompt 与工具描述一分不少）。
3. **摘要长度上界和提示词要求的长度必须是同一个数。** 初稿写「按 `_maxRollingSummaryChars` = 4000 折算」，而提示词只要求模型写 `progressSoftTargetChars` = 800 字进展。按 4000 估会把一个到不了的长度算进成本，小会话一律被误判成「压不出收益」。上界取「代码只读区 `min(预算, 旧摘要 + 本轮新抽取)` + 提示词的 800」——门控仍偏保守（模型通常写得更短），但不会保守到失真。

**迟滞带必须明显高于净收益下限，否则是死代码。** 初稿两处都写 10%，那是数学上不成立：能过 10% 门控的增量必然 ≥ 10%，迟滞永远命中不了。现在下限 10%、迟滞 20%，两者管的是不同情形——下限管「这次腾不出多少」，迟滞管「还在涨但还早，别刚压完马上又压第二次」。`test/token_compaction_test.dart` 里有一条断言守住这个大小关系。

迟滞基线取**落库后的真实读数**（`after`），不是门控的估值：拿虚高的估值当基线，下一次压缩一比就误判成「又涨回来了」，迟滞形同虚设。基线 map 在 `clearMessages` / `deleteSession` 时清，否则一个被清空的会话增长恒为负，永久压不动。

边界：`CompactTrigger.manual`（用户在终端菜单点「压缩记忆」）不受这两道门控——用户主动要求时必须真的执行。跳过时 `isCompacting` 由 `releaseCompactLock` 在 `finally` 释放，且不得写 error 态（R5：跳过不是失败）。

验证：`test/token_compaction_test.dart` 的「净收益门控与迟滞带」组 6 条——小手串被跳过的全部判据（含 `isCompacting` 干净、error 为空）、同样数据手动触发必须执行、占用达窗口规模必须执行、迟滞命中与迟滞解除（**迟滞是「再等等」，不是「一个会话只压一次」**）、下限 < 迟滞的大小关系、清空消息后基线被清。

### D5（P1）压缩度量

现状：只有一行 `滚动压缩完成: X 字符（只读区 Y）`，没有 before/after 占用，任何阈值调整都无法判断好坏。

实施：`压缩度量 scope=… conv=… 已落库 before=… estAfter=… after=… freed=… 候选=N 只读区=N 进展区=N 模式=deterministic|model 发起=auto|manual 有 usage=true|false`，跳过路径同格式打 `跳过=no-benefit` / `跳过=cooldown` 并带上下限与迟滞带。字段就是 `CompactOutcome` 的字段，**不做第二次组装**——度量与判据同源才不会出现「日志说省了 3 万、门控按另一套数算」这种自相矛盾。`estAfter`（门控用的保守上界）与 `after`（落地真实摘要）都打出来，两者差多少本身就是校准 D4 上界的数据。

这条本身没有功能价值，但它是 §7 上线门槛能不能核对的前提，所以排在增强项之前。

### D6（P1）迟依赖端到端压力测试 —— ✅ 已实施（未提交）

现状：`compaction_facts_test.dart` 是提取器单测，`token_compaction_test.dart` 是流程测试，**没有一个端到端断言「压缩之后这条约束还在 AI 历史里」**。事实 D 正是靠一次性探针才发现的——说明缺的不是用例细节，是这一整类用例。

方案：在 `test/` 新增压缩压力用例（复用 `token_compaction_test.dart` 的 `_ScriptedAIProvider` 与 `_OkDatabase` 骨架），逐条断言走 `conv.buildAiHistory()` 的最终文本而不是中间产物：

| 用例 | 构造 | 断言 |
|---|---|---|
| 迟依赖 | 第 1 轮给约束，中间 30+ 条噪声消息 | 压缩后 `buildAiHistory()` 里能逐字找到该约束 |
| 中途改目标 | 前段旧目标 + 后段新目标 | 两个都在，且新目标不被旧目标去重吃掉 |
| 失败记忆 | 同一命令失败 3 次后成功 | 失败原因仍在（AI 不该重踩），且成功终态也在 |
| 相似干扰 | 多条只差数字的主机名/版本号 | 数字未被摘要合并成同一个 |
| 计划续跑 | 计划声明 2 次，第 1 次含未完成项 | 只留最后一次，且未完成项在 |
| 二次压缩吸收 | 连压两轮，第二轮只喂新增 | 第二轮新增事实确实进了摘要（守住事实 C） |

最后一条是 D2 的回归探针——**它现在应该是红的**，如果实现后仍红说明 D2 没修对。

落地要点（都踩过坑，写进用例约束里）：

- **保留窗口**：`compact()` 只压缩非最后 12 条（`_compactKeepRounds * 2`）之外的消息，会话不足 12 条直接返回 null。所有用例必须把真实事实放在「可压缩区内靠尾部」的位置（保留窗口之前），否则约束要么被保留窗口挡在压缩区外、要么落在保留区里没被吸收。
- **只读区容量上限**：`_maxConstraints = 8`，噪声消息全进原话池时会把早先的约束挤掉（D2 保新淘汰最旧）。噪音必须堆在事实**前面**，让 8 个名额留给最后几条真实约束。
- **模型空回**：`summarizeRolling` 遇空摘要返回 null，`compact()` 随之返回 null。脚本 AI 必须回一份非空 `【对话进展】`——只读区由代码抽取，不依赖模型这一份进展的内容。

验证结果：6/6 全绿。`二次压缩吸收`（D2 回归探针）为绿，说明 D2 的「淘汰方向反转 + mergePinned 新增份额」已修对。新增 `test/compaction_stress_test.dart`，连同既有两套压缩测试 82 条全过。

### D7（P1）旧观测 masking + 上下文回收可见化

现状：`HistoryPolicy.trimMessages` 第 1 层对超长消息一律保尾截断（观测上限 `maxObservationMessageChars = 12000`，其余 4000）。截尾保留的是输出末尾，而报错结论常在头部——这一点一期分级已经承认（`_errorFirstLine` 取首行），裁剪层却还是保尾。另一半现状：0.9 保险丝丢消息时不发任何事件，用户与 AI 都不知道上下文少了一段。

实施（新增 `lib/services/observation_masking.dart`；`HistoryPolicy.trimMessages` 的保尾截断原样保留——它仍是单条超长的兜底，masking 只是在它之前先把大部分观测变成句柄，绝大多数情况下轮不到它出手）：

1. 对**不属于最近 `keepRecent = 3` 条**的观测，把正文换成一行句柄：`观测: (已清理) 命令 \`x\` 执行成功 | 输出 84213 字符已省略 | 首行: ...`，整行上限 320 字符（`clipToRunes` 按 rune 截断，不劈 emoji 或反引号）。
2. **失败观测不处理**（`_handleOf` 遇到「执行失败」直接返回 null）。失败现场是我们已知的最高价值数据，AI 下一步就是据此换命令；而且失败常连着出现，清掉第一条清掉的正是它下一步要引用的那条。
3. 短于 `minMaskableChars = 600` 的不处理（省下几十上百字符，代价是多一行句柄，是负收益）；多行命令不处理（命令原文塞不进一行，清了等于让 AI 失去唯一线索）；已经是句柄的不重复处理。
4. 句柄仍以 `观测: ` 前缀开头——这是必须的：`HistoryPolicy` 的观测专用上限、压缩事实的跳过都按前缀识别观测，换了前缀就会被当成用户原话。
5. **时序**：`_maskStaleObservations()` 与 `_reportContextHousekeeping()` 都只在 ReAct 步边界调用，同步、无 await，且位于代际/暂停检查之后——与 steering 排空同一套时序前提（R1/R3）。计数走 `_pendingTrimDrops` / `_pendingMaskFreed` 累加、步边界统一发事件，因为 `_trimMessages` 有 20+ 调用点且多数没有代际检查，在裁剪点直接发 info 会让旧任务的事件漏进新会话。
6. **可见化**：两条回收通道合并发一条 `⚠️ 上下文压力：保险丝丢弃 N 条早期消息，清理旧观测省出 M 字符。原文仍在会话记录中。` 这是「用户看不见但模型确实少看了东西」的操作，不写出来就等于静默丢上下文（R5）。

诚实边界：业界数据最好看的是这一层（对照实验：成本 −52%、解决率 +2.6pp），但那是 SWE 任务上的结论，不能直接外推到「SSH 上跑运维命令」；真实节省取决于命令类型（`journalctl` 与 `pwd` 差三个数量级）。`mask` 每次生效都打一条 `观测清理: N 条…省出 M 字符`，上线后先看真实分布再调 `keepRecent`。

受事实 E 限制：这一项只作用于引擎活历史，与 store 侧滚动压缩是两条独立通道，**别把它的节省算进 D4 的 `freed`**。

验证：新增 `test/observation_masking_test.dart`（keepRecent 之内不动、失败观测不动、短观测不动、多行命令不动、句柄不重复清理、前缀仍是 `观测: `）。既有的 `test/observation_truncation_e2e_test.dart` / `test/failure_observation_e2e_test.dart` 不改动，它们守的是分级截断与失败现场两条既有语义，正好作为 masking 引入后的回归对照。

### D8（P2）进展区改 append-only —— ✅ 已实施（未提交）

现状：事实 F（进展区每轮 `summary(summary)` 递归重写，最确定的漂移来源；但 `rolledUp` 只打标记、`conv.messages` 全量留库，本来就有重建条件）。

实施：

- **接口**：`CompactionFacts.withRebuildWindow(messages)` 喂入全量原文窗口；`needsRebuild = rebuildWindow.isNotEmpty`（窗口一旦喂入就是重建，不受 `modelInput` 非空影响）；`effectiveModelInput` 在重建时对全量窗口做 `extract`，增量时返回本轮 `modelInput`。
- **append-only（默认路径）**：提示词不再要求模型「把新旧进展合并成一份」——模型只写**新增**进展；`appendProgress(existing, added, maxChars)`（`compaction_facts.dart`）把新行追加在老进展后，按行去重（与只读区同一套 `summaryCandidates` 口径）。超 `maxProgressChars` 时从**最老**整行开始淘汰，最新行优先保留（老进展不再描述当前状态）；本轮新增单独超限时裁剪该行本身，不裁到空。
- **全量重建（两个触发点）**：① 进展区长度 ≥ `maxProgressChars × 0.8`（`_compactRebuildProgressRatio`，避免 append 在高水位反复触顶淘汰、老进展整版被挤掉）；② 连续增量次数 ≥ 5（`_compactIncrementRebuildThreshold`，provider 侧按会话计数的 `_compactIncrementCount`，与 `_postCompactOccupancy` 同生命周期，`clearMessages`/`deleteSession` 同步移除）。重建时模型输入换成 `conv.messages` 的全量非 system 窗口（含早前已 rolledUp 的原文，不再依赖上一版进展的递归重写），提示词换「完整对话归纳」措辞、不携带「已有对话进展」段，模型输出的进展即唯一进展。
- **计数语义**：重建后不重置计数——重建只是给进展区一次重新收敛的机会，之后仍按增量走，超过阈值再重建。
- **门控口径不变**：`_plannedSummaryUpperBound` 重建与增量同算（都按模型重写一整份进展估）；D8 只替换执行层的输入窗口，不改净收益/迟滞判据，日志新增 `重建=yes|no` 字段区分。
- **确定性路径仍走 append**：`facts.modelInput` 为空（全是观测/状态噪声）时不烧 LLM，`previous.progress` 直接保留——append 后跟手动/继续压，无需重建。

验证：`compaction_facts_test.dart` 新增 appendProgress 分组（去重、顺序、超预算从最老淘汰、新区全留、单行超限兜底、needsRebuild 语义）；`token_compaction_test.dart` 新增 `summarizeRolling` 增量 append / 重复去重 / 重建替换语义三例 + provider 级「5 轮增量后第 6 轮触发重建」端到端（断言提示词先后形态与重建窗口含早期已吸收原文）。

诚实边界：append 模式不重写旧进展，进展区增长比递归摘要快，靠上限与重建周期兜；重建的窗口输入是 P1 精简后的原文（`extract` 的 `_clipMiddle`），不是逐字原文——与 D7 相同的回退姿态（原文永远在 `conv.messages` 留档，模型少看的是压缩后的省略号，不是真丢了）。

### D9（P2）压缩可见性 —— ✅ 已实施（未提交）

方案：压缩成功后发一条 info 事件（复用 `AgentEvent.info`，不改协议），内容按类别给条数与丢弃说明。

落地细节：

- **文案**（多语言，`L10n.compactNotice(absorbed, pinnedLines, progressKb, rebuilt)`）：`已压缩 N 条消息：只读区 M 条、进展摘要 X.X kB（增量/全量重建）。原文仍在会话记录中。`。`pinnedLines` 是只读区非空行数，`progressKb` 是进展区字符数取一位小数换算 kB（中文 1 字 = 1 字符），`rebuilt` 由 `facts.needsRebuild` 决定，各语言自行渲染模式标注，不经调用方传中文串。
- **落点**：最后一个 `assistant` 消息的 `events` 尾部。复用 `_persistAssistantCompletion` → `updateLastAssistantContent` 既有通道，不新开持久化路径。
- **去重**：同一文本的 info 不重复挂（`AgentEvent` 无 `stableId` 字段，按 `type == info && text 相同` 判定）。两次压缩吸收条数不同、文案必不同，因此正常情况按次叠加，不折叠；折叠只发生在内容完全相同（不会发生）的防御情形。
- **落库约束**：持久化通道只写「会话最后一条消息」且要求它是 assistant。目标不是最后一条（末尾是 user 消息、AI 未回复）时跳过挂载并记 warn——硬挂只进内存缓存，重启即丢，还会制造「UI 显示数据库从未接收的说明」的分裂，正是回滚要防的场景。
- **失败语义**：挂载失败只记日志，不阻断压缩主流程（R8 允许的静默 catch：可见性丢了，摘要与 rolledUp 已落库，不重试也安全）。
- **地位**：纯可见性增强。事实 D 这类问题如果早有可见输出，用户能在第一次就发现「我说的话没被记住」，而不是在第 30 轮看到 agent 违反了约束。

测试：`token_compaction_test.dart` 新增两条——(1) 正常手动压缩后，最后一条 assistant 的 info 事件含「压缩」「原文仍在会话记录中」「（增量）」且只有一条；(2) 末尾追加 user 消息后再次压缩，压缩本身执行但说明被跳过（事件列表与压缩前一致），验证不制造内存/DB 分裂。

## 6. 明确不做

- **子 Agent / Context Folding**：收益真实但需要分支轨迹存储与冲突合并，与当前单会话执行模型不匹配。
- **训练式压缩**（ACON / ReSum-GRPO / MEM1 / FoldGRPO）：需要可验证奖励与大量轨迹，我们没有这个条件。
- **厂商托管 compaction API**（OpenAI `/responses/compact`、Claude server-side compaction）：会引入供应商锁定，且不可逐字段审计——我们已经有 typed events 与自维护只读区，接它等于放弃领先项。
- **把摘要做成不可逆覆盖**：`rolledUp` 是 D8 能重建、事实 C 能不丢原文的前提。
- **给压缩加审计留档论证**：见事实 H，判据只有一个——AI 下一步需不需要知道。
- **动 `command` / `commandSuccess` 死字段**：一期已裁定保留。

## 7. 验证与上线门槛

批次一（D1/D2）：全量 `flutter test` 回到基线命名失败集（Windows 3 个 / CI ubuntu 另有 3 个，按各自基线比名字不比数量）；`flutter analyze` 0 error 0 warning。

批次二（D4/D5/D7）+ 批次三（D6/D8/D9）除上述外，用 D5 的日志核这几条门槛（数值是建议起点，评审时定）：

| 指标 | 门槛 |
|---|---|
| 迟依赖约束保持率（D6 用例） | 100%（这是正确性，不是概率指标） |
| 单次压缩净减少 | p50 ≥ 窗口的 15%，且不得出现负值 |
| 跳过次数 / 触发次数 | 记录分布，用于校准 D4 阈值；长期 > 50% 说明阈值错 |
| `estAfter` 与 `after` 的偏差 | 持续偏大说明摘要长度上界估得太松，门控在误挡该压的会话 |
| 观测清理省出量（`观测清理: N 条…省出 M 字符`） | 记录真实分布，用于校准 `keepRecent` 与 `minMaskableChars` |
| 摘要落库失败率 | 0（失败必须 surface，R8） |

必须做的对照组：完全不压缩、只有 0.9 保险丝、一期方案、一期 + D1/D2。只与「不管理上下文」比会让所有改动都显得有用。

D3 作废后没有「中途压缩对任务成功率的影响」这一条了——代价是长任务中途仍只有观测层在起作用。如果 D5 的日志显示观测清理之后窗口仍长期贴着 0.9，说明还需要一层，那时再回来评估中段压缩；届时事实 I 仍然是第一个要绕过去的坎。

## 8. 风险与回滚

| 风险 | 缓解 |
|---|---|
| ~~D3 中途压缩重写引擎历史导致步内状态错乱~~ | 不做了（事实 I）。若将来重做：仅在步边界、观测已落库后触发；resync 前二次代际复核；保留窗口比终局更保守 |
| D2 淘汰方向反转导致最初的目标被挤掉 | D1 的目标行独立 + 跨轮去重；`mergePinned` 老区先落位；D6 迟依赖用例守 |
| D4 门控过严导致长任务不压 | 迟滞与净收益阈值都是窗口比例，且有 D5 日志可观测；纯轮次兜底仍在；`estAfter`/`after` 偏差专门用来发现这一点 |
| D4 门控挡掉真正需要的压缩 | 迟滞带 0.20 是「窗口的 20%」，在 32K 窗口的小模型上是 6400 token，仍可能偏粗；上线后若 `跳过=cooldown` 占比高，优先调它而不是调下限 |
| D7 masking 掉唯一不可复现的错误现场 | 最近 3 条不动 + 失败观测整类不动 + 多行命令不动；`观测:` 前缀保持不变，下游按前缀识别的逻辑不受影响 |
| D7 让 AI 看不到它需要的旧输出 | 句柄保留命令原文与输出首行；观测本来也不落库，AI 真要重看可以重跑命令（这是它本来就在做的事） |
| 改动摘要格式导致旧会话读不回 | 不改格式，只改淘汰与合并策略；`splitSummary` 的 `【关键事实】` 别名保持有效 |
| 需要回退 | D1–D9 均无数据迁移，`rollingSummary` / `rolledUp` 语义不变，任一批次可单独 revert；D7 是新增文件 + 步边界两行调用，revert 面最小 |

批次一两个 P0 是缺陷修复，不等评审也能先动。D3 作废后批次二不再有唯一的高并发风险改动：D4/D5 改的是 `compact()` 内的算账，D7 是同步无 await 的步边界清理，两者的并发面都小于一份会重写引擎历史的中段压缩。
