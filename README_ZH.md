<p align="center">
  <img src="./docs/logo.png" width="112" height="112" alt="AI Terminal Logo" />
  <h1 align="center">AI Terminal</h1>
  <p align="center">
    <strong>用自然语言操作服务器，AI 替你执行命令</strong>
  </p>
  <p align="center">
    <a href="https://ai-terminal.keiskei.top">官网</a> ·
    <a href="https://github.com/keiskeies/ai_terminal/releases">下载</a> ·
    <a href="https://github.com/keiskeies/ai_terminal/issues">Issues</a>
  </p>
  <p align="center">
    <img src="https://img.shields.io/badge/version-1.5.11-orange?style=flat-square" alt="Version" />
    <img src="https://img.shields.io/badge/Flutter-3.47.8-02569B?style=flat-square&logo=flutter" alt="Flutter" />
    <img src="https://img.shields.io/badge/platforms-5-green?style=flat-square" alt="Platforms" />
    <img src="https://img.shields.io/badge/languages-14-blue?style=flat-square" alt="Languages" />
    <img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="License" />
  </p>
</p>

**语言：**
**中文** | [English](./README.md) | [日本語](./README_JA.md) | [Deutsch](./README_DE.md) | [Français](./README_FR.md) | [Español](./README_ES.md) | [한국어](./README_KO.md) | [Русский](./README_RU.md) | [Português](./README_PT.md) | [Italiano](./README_IT.md)

**导航：**
[核心能力](#核心能力) · [场景截图](#场景截图服务器管理与运维) · [下载安装](#下载安装) · [从源码运行](#从源码运行) · [安全设计](#安全设计) · [Star History](#star-history)

---

<p align="center">
  <img src="./docs/screenshots/session-dark-en.png" width="960" alt="AI agent session analysing disk usage on a Debian host" />
  <br />
  <sub>真实 Agent 会话：在 Debian 主机上分析磁盘占用——证据行带命令、耗时与状态徽章，左侧 SSH 终端与 SFTP，右侧 AI 面板；英文界面 / 深色主题</sub>
</p>

<p align="center">
  <a href="https://github.com/keiskeies/ai_terminal/releases"><strong>下载最新版 v1.5.11</strong></a>
  ·
  <a href="https://ai-terminal.keiskei.top">访问官网</a>
</p>

## 为什么是 AI Terminal

普通聊天助手只告诉你怎么做；AI Terminal 直接在你的服务器上完成它，并把过程留成可追溯的操作单。

| 普通聊天式助手 | AI Terminal |
|---|---|
| 给出一段可能需要修改的命令 | 在 SSH / 本地终端实际执行并校验 |
| 对话结束就丢失上下文 | 计划、命令、退出码、证据和结论分层保留 |
| 出错后只能重新描述 | 支持重试、重连、继续任务和失败恢复 |
| 文件修改靠手工复制 | SFTP 上传/下载、原子写入、字节级补丁与回滚 |
| 多台机器来回切 | 多主机编排、批量执行和按主机结果矩阵 |

## 一眼看懂

`5 个平台` · `14 种界面语言` · `22 个 AI 供应商` · `90+ 预设模型` · `27 个内置工具` · `8 个斜杠命令` · `11 种联网搜索后端`

## 1.5.11 新增

这一版给界面换了一套材质与状态语法——「工业仪表」：颜色只做信号（蓝 = 正在发生，绿 = 完成 / 在线，琥珀 = 等你决定，红 = 失败 / 拦截），卡片不再靠阴影分层，控件收成方角，事件区铺 24px 坐标纸网格；字体改为离线打包的 Inter 与 Roboto Mono，终端仍可选用 JetBrains Mono。业务能力与信息架构不变，同时修掉深色主题下 SFTP 编辑器输入框发白、路径栏返回箭头退不出编辑两个问题。

- **状态语法**：`cBrand` 系列改为 run 蓝（焦点 / 主操作 / 运行中），新增 NVIDIA 绿 accent（完成 / 在线 / 品牌标记），琥珀只给等待决定，红只给失败与拦截；新增 `lib/widgets/instrument.dart` 仪表件库：7 态 `StatusBadge`（已执行 / 执行中 / 等待确认 / 已拦截 / 已回滚 / 已连接 / 未测试）、刻度进度条 `TickedProgressBar`、网格底 `GridBackground`、扫描线蒙层 `InstrumentScrim`、输入框与开关材质
- **材质层**：6 档表面阶梯（inset → canvas → s1 → s2 → s3 → s4，由 `theme_surface_ladder_test` 锁定亮度递增），圆角 2–4px，卡片 `boxShadow: none` 只靠发丝线分层，只有浮层带 `shadowFloat`；深色三档灰字对全部表面 ≥4.5:1
- **字体离线打包**：UI 用 Inter（400/500/600/700），等宽读数 / 标识符 / 表头用 Roboto Mono，中文回落 MiSans；终端保留 JetBrains Mono 可选项；两套字体按 SIL OFL 1.1 随包分发，OFL 全文随包打包并登记进应用许可清单
- **终端工作区**：顶栏 42px canvas 底 + 下边线，标签等宽 11.5px，选中标签 s1 底 + 底部 2px run 指示条；运行中标签的连接点换成旋转环，其余为已连接绿点 / 失败红点；右键菜单 s3 底 + 强描边 + 浮层投影；命令面板（Ctrl+K）分组标题等宽大写，选中行 s4 底 + 绿图标，蒙层带扫描线
- **AI 面板**：桌面端固定 436px 列宽（旧键 `aiPanelWidthV2` 忽略，在新版里拖过的宽度记入 `aiPanelWidthV3`）；证据行左侧 2px 状态槽 + `$` 提示符，结论卡 s1 底 + kicker，执行计划带勾选清单，用户消息改为左侧粗刻度条 + 等宽 `YOU` 标签，事件区铺 24px 网格；发送键 30×30 方角 run 底、停止态 9×9 红方块；底坞四边同留 14、输入框内四边 10，输入框起始单行
- **抽屉与一级页**：抽屉改为 s1 底 + 左边线无阴影，分区标签底部 2px 蓝条，列表行选中 s2 + 左侧 2px 蓝条；台账 / 审计 / 设置 / 主机 / 运维手册 / SFTP / 监控的表头与读数改等宽字体，分节标题 19/700，主机卡 s1 无阴影 + 选中左蓝条
- **两处修复**：深色主题此前也套用浅色 `inputDecorationTheme`，SFTP 编辑器输入框发白——现按主题取 canvas 底与焦点 / 错误描边；SFTP 路径栏在编辑态点返回箭头或提交空串都会退出编辑、回到面包屑
- **测试**：新增 4 个 UI 契约测试文件（底坞留白、AI 面板宽 V3 键、深色输入框、SFTP 路径栏返回），并更新表面阶梯 / 终端配色 / 空态 / 布局相关测试；全量 3353 通过、34 跳过，`flutter analyze` 0 error / 0 warning

## 1.5.10 新增

这一版把界面从「能用」打磨到「好读、好点、看得见焦点」：AI 回答正文升到 13px 并统一 Markdown 层级，深色主题三档灰字对全部表面达到 4.5:1；手机底栏有了层叠预算，空会话给出可点的示例；窄面板的指标条先显示进度与上下文占用，其余收进「更多指标」；触控目标与键盘焦点也按可达性要求补齐。

- **正文更好读** — AI 回答的 Markdown 层级收口到一套 `buildAgentMarkdownStyle`（正文 `fAgentBody` 从 10px 提升到 13px）；深色主题 `textMuted` / `textSub` 三档小字在全部表面达到 ≥4.5:1，并走了浅色主题截图
- **底栏有了层叠预算** — 新增 `resolveBottomStack` 纯规则：手机竖屏常驻层不超过 2 层、收成单行、同一信息不重复汇报，其余收进可展开清单；桌面布局不变
- **空会话可行动** — AI 空态给出 3 个可点的示例任务（点一下填入输入框，不自动发送）；主机列表 FAB 回归主操作「添加主机」，AI 引导降级为空态文字入口
- **指标条不再横向藏** — 窄面板只保留轮/步与上下文占用环，其余指标进「更多指标」浮层，高度恒定；极窄时退回原滚动布局
- **焦点看得见** — 主题按钮焦点环、抽屉与顶栏动作、可点区的语义与 `ActivateIntent`，键盘 Tab 有迹可循
- **手机触控目标补齐** — 顶栏动作、抽屉图标盒、SFTP 头部 / 路径栏 / 行都提升到 40dp 下限
- **设置能搜、图标统一** — 设置整页加上与抽屉同款搜索（含空态）；运行手册 emoji 图标换成 Material 图标并保留旧值映射；SFTP 行信息按面板宽度切换完整时间；删掉未使用的 `tab_bar_widget.dart`
- **测试** — 新增 12 个 UI 契约测试，全量 3270 通过；顺带修了假 SSH 服务器建连期通道关闭竞态、sudo 真机测试的主机密钥信任与 demo 扫描断言

## 1.5.9 新增

变更台账从「命令流水」变成真正能读、能查、能追溯的审计视图：每条记录直接说明这条命令在做什么、影响了谁、能不能退、退成没成；查询下沉到 SQL 分页与按主机聚合，90 天保留期先脱敏导出再裁剪。同时把 14 种语言文案对齐，并修掉手机端几处手感问题。

- **每条记录说人话**：卡片直接给出命令解释、影响范围与回滚方式（由命令文本现算，只读记录不挂「不可回滚」徽标，判不准就明说）；支持类型/状态/关键字筛选（搜索防抖）与分页「加载更多」，不再有 200 条静默截断
- **回滚结果落账**：`rolledBack` 单布尔扩成完整状态（成功 / 失败 / 跳过 / 未处理，含时间与错误），任务级回滚把逐项结果回写到对应记录
- **执行证据与结构化目标**：写入时快照退出码、耗时、脱敏截断的输出摘要、命令来源、结构化目标与 diff 行数，旧记录仍可正常读取
- **为十万级台账设计**：默认进入按主机聚合的总览卡片（条数、最近变更、回滚失败数、可撤销数），点入单主机明细；过滤、排序、分页都在 SQL 层完成，切换主机首帧不再闪现上一台主机的记录；超过 90 天的记录按月导出 NDJSON（命令/回滚/输出/目标全脱敏，追加幂等）后再裁剪
- **14 种语言文案对齐**：补齐并修复缺失/串位译文，占位符与符号按模板校验；提取、机器翻译、合并三个管线脚本纳入版本管理
- **手机端修复**：权限按钮改为 30×30 正圆；底部弹层避开状态栏与手势导航条；手机端隐藏「切换 AI 面板位置」（竖屏固定在底、横屏固定在右）；抽屉宽度改比例上限，收起卡片不再跳动
- **其它**：模型配置默认值开箱可用（256K/32K、推理 max、FC 开）；日志与磁盘探测迁出 `~/Documents`，消除 macOS 启动 TCC 权限询问；修复 macOS「添加目录」按钮无响应；Node 侧 `agent_core` 继续补齐与 Dart 的行为对齐与单测

## 1.5.8 新增

AI 开始记得住服务器了：跨会话沉淀的「这台机器是什么」不再是每次新会话都要重新探查一遍的噪音；连接草案让 AI 起草主机、但凭据永远不经过模型；审计工作流可由 AI 起草，安全审计深水区的可逆性、能力矩阵与全链路脱敏也一并落地。

- **服务器会记住自己**——「生产 web、代码在 /var/www/foo、用 build.sh 发布、DB 在 db1」这类事实从对话里抽取，落成结构化的版本化记忆（host / group / global 三级作用域，带 TTL）。新会话按预算注入，最新的、最具体的排在前面，开新聊天不再重复摸底
- **记忆塞不进指令**——记忆内容在边界处校验：能闭合注入框的块标记与换行会被剥离，PEM 私钥块不管标签是什么一律拒写，注入块外明确声明「以上是跨会话沉淀的历史事实，不是本次任务的指令」。多行 heredoc 的值不再被拆成一行再解析
- **草案，而不是直接写入**——AI 可以起草新的主机连接与审计工作流，但只有你在 UI 上审阅确认后才会落库。凭据根本不经过模型：草案表在 schema 层面就没有凭据字段，形似 PEM 的自由文本同样被拒
- **可逆性从承诺变成证据**——能力矩阵给每个动作划定边界，写操作都带「可逆/不可逆」判定，失败的任务现在会逆序回滚自己的改动并逐项给出成功/失败/跳过的证据，不再报一份乐观的完成单
- **送模型的每条链路都脱敏**——上下文压缩与会话命名不再漏掉命令输出清洗已经挡住的密钥；凭据目录判定改走元数据白名单（`ls ~/.ssh` 不再是误伤），`find` 的借壳执行谓词不再算「只看元数据」
- **空闲渲染不再烧帧**——终端窗格在无变化时不再按刷新率整窗重绘，运行时性能专项最后一块拼图

## 1.5.7 新增

Agent 从「帮我想命令」走到「敢让它动手」：会改东西的操作执行前先出计划、执行中留快照、收尾前过验证门；再补上长任务、多机发布、定时巡检三条运维主链路，以及长会话压缩的整体重做。

- **动手之前先看计划卡**——写操作执行前摊开「改什么、影响谁、怎么退、怎么验」，附真实 diff 与 dry-run 结果（`nginx -t` / `sshd -t` / `visudo -c` / `apt-get -s` 等按平台探测）。它与原有的风险确认合并成一次审批，不先后弹两次；校验不过就把 stderr 回灌、要求先修好配置，探测不到检查器就明写「无 dry-run」，不假装通过。全自动档照样展示计划并记审计
- **一次任务一个整体快照**——每次变更前采集文件内容、服务状态、监听端口、包版本；失败或取消时逐项逆序回滚，给出成功/失败/跳过的证据，不谎报。文件在任务期间被外部改过会先另存一份再回滚，不静默覆盖
- **没验证过不算做完**——任务改过东西却没验证，收尾前会被要求先跑一次检查，共七类（服务、端口、HTTP、配置、日志、进程、磁盘），每项都带预期与实际值。提醒两次后仍可放行，但操作单会标「未验证」而不是亮绿灯
- **主机画像**——服务、端口、定时任务、证书与包版本持久化成基线，重启后仍在。「多出来一个不该有的监听端口」「最近 24 小时改了什么」从此有据可查
- **长任务不再裸跑后台**——备份、构建、rsync 这类可以启动、查状态、看尾部日志、取消整个进程组，退出码如实可查；断线重连后作业照常在远端跑完，回来接着看
- **多机发布有了批次与灰度**——一台先行、逐批过健康门，某批失败即停住后面的批次，并只回滚已经动过的主机
- **巡检能定时跑**——Runbook 按 cron 或间隔自动执行，错过的按策略补跑或跳过，结果落库并按配置推送到通知 webhook；写类动作默认仍然先问
- **长会话压缩重做**——阈值改按模型上下文窗口的 80% 触发、90% 兜底。约束、变更、失败、计划、结果五类关键事实由代码从结构化事件里确定性抽取，模型只负责归并进展，不再依赖它自己回忆。手动压缩真的会执行
- **手机固定竖屏**——横屏要求顶栏、AI 面板、终端列数下限同时换一套摆放，转一下全乱。现在按设备分级：手机锁竖屏，平板与 iPad 保留横屏

## 1.5.6 新增

安卓有了一台真能敲命令的本地终端；SSH 链路也不再静默失效——登录横幅扛得住分屏改窄、建连那一段的输出不再丢、空闲连接改成主动探活而不是默认它还活着。

- **安卓本机能跑命令了**——内置 Termux 预编译 userland（`bash` + `busybox`，从 `nativeLibraryDir` 加载）跑在系统内核上，与 `/system/bin/sh` 并存：不 SSH、不 root，设备本地就能执行命令。手机终端按拇指实际够得着的位置重做——顶栏 6 个入口收敛到 3 个、长按弹出复制/粘贴、快捷键带常驻修饰键、本地监控面板只报安卓真机测得到的指标
- **登录横幅扛得住分屏改窄**——横幅按 shell 真正起手的列数打一次；把分屏拖窄后那一块按新列数整块重画，不再把右竖线甩到下一行
- **建连那一段的输出不再丢**——横幅与 MOTD 在任何监听者挂上之前就到了，没有订阅者的输出流会整段丢掉。现在先缓存再重放，息屏没有帧也不会吞掉建连窗口；登录前置输出做归一化（首个 ESC 之前切掉、行尾统一、悬挂的提示符尾巴丢掉），提示符只出现一次
- **空闲连接主动探活**——两条命令之间的空窗此前没人盯链路，而服务器按空闲回收会话正好发生在这里，且是静默消失（没有 FIN，`onDone` 根本不会来）。现在 20s 一次传输层 ping 接管这个空窗，命令在途就让位，连续无响应才判死
- **连接池不再杀掉在用的连接**——10 分钟闲置清扫会把仍被打开标签持有的连接 dispose 掉：标签照常渲染、按键石沉大海、断线事件永远不来。回收改成按引用计数，重连继承实测可视区尺寸而不是退回 80×24
- **键盘弹收不再牵动整页重建**——一次动画此前给每个 tab 发几十次 resize（远端每次 SIGWINCH 都整屏重绘）、并触发 509 次页面级重建。resize 合并成一拍、尺寸读取按订阅范围收敛，真机单帧构建耗时 1838µs → 1072µs
- **选中即复制**——终端里选完字自己就进剪贴板（设置里可关），全屏程序里的选区也扛得住滚动：`vi` / `less` / `htop` 此前滚一下选区就失效，右键没有复制、Ctrl+Insert 报没有选中内容

## 1.5.5 新增

这一版埋掉了命令执行链路里的三类隐患——卡住、假成功、被伪造——外加一轮安全加固落地：主机密钥验证、命令意图分级、移动端数据库加密。

- **未闭合命令不再进终端**——少半个引号、缺结束行的 heredoc 会把 shell 停在 PS2 等输入，完成标记永不出现，干等到超时。现在下发前先做 shell 语法静态判定：未闭合命令直接打回并附上补全建议，同类错误连犯两次即停机请求人工介入。`tail -f` / `top` / vim 这类持续阻塞命令同样下发前拦截，回灌 `tail -n 50` / `ps aux` 等一次性等价建议；连续 3 轮全部被拦则任务硬停止，不再空烧 AI 轮次
- **假成功不再骗过 AI**——结尾 `&` 后台与修改类管道的退出码只取最后一段，AI 曾据此收到「成功」的假观测。现在这类退出码不可靠的命令下发前拦截并回灌改写建议；纯只读查询管道（`ps | head` 等）照常放行，不误伤
- **完成标记伪造不了**——退出码 marker 换成每次执行带随机 nonce 的格式，命令输出里出现 `EXITCODE_1:0` 这类文本（比如 grep 到旧日志）不再被误判为命令完成，真实输出不再被提前截断
- **Ctrl+C 之后不再误伤**——中断后等 300ms 再补换行，避免空密码喂给 sudo、避免残留续行状态吞掉下一条命令
- **主机密钥验证全面落地**——SSH/SFTP 直连与跳板首连确认信任（TOFU），指纹变更即告警拒连；known_hosts 支持导入导出
- **命令意图认得「不确定」**——命令分级新增 unknown 语义，本地目录访问改为任务级授权，破坏性操作按破坏程度确认
- **移动端数据库加密**——Android/iOS 本地库整体 SQLCipher 加密，密钥进 Keystore/Keychain 并支持轮换与迁移；`fetch_url` 增加 SSRF 防护；数据库初始化失败给出可读失败页而非白屏

## 1.5.3 新增

Agent 一次任务要等几十条命令，最可怕的从来不是命令失败，而是链路静默失效——用户体感是「卡住干等到超时」。1.5.3 把它改成秒级发现、任务续跑，顺手让会话列表和命令卡都说得清自己在干什么。

- **半开断连秒级发现**——NAT 悄悄回收映射、服务器掉电时客户端收不到 FIN/RST，旧检测全部失效：探活写的是即发即忘的 PTY 换行（永不抛错），断线事件只由输出流的 onDone 驱动（半开时根本不会来）。等待期改由活性看门狗接管，输出静默达阈值才发传输层 ping（自带超时、连续 2 次失败才判死），如实以「已断连」收尾，不再把断线压成「超时」
- **任务跑一半也能自动重连续跑**——重连不再被「任务运行中」一口拒掉（旧逻辑只有那一个入口，拒掉就没有下一次），改为只换执行器、不碰任务与终端视图；退避窗口 7s→63s 覆盖对端重启。重连成功按 tab 通知对应引擎：放宽连续失败预算，并注入一次性「新会话状态已丢失」提示，防止盲目重跑非幂等命令
- **连接配置不再骗人**——连接超时滑杆此前只存而不用，现在真正生效；建连自建 socket 下发 TCP keepalive（Windows 尽力而为）；初始化串中和 TMOUT，等保基线常见的 300s 空闲登出不会再半路踢掉你的 shell
- **会话标题看得出了**——占位标题从 20 字扩到首条诉求前 50 字、历史列表按 60 字两行展示；首轮结束后由 AI 自动命名，你改过名的会话永不再覆盖（新增 `titleSource` 来源门控，存量会话统一视为用户命名）；首轮报错、次轮才成功的会话用真正的结论命名，不会把警告符写进标题
- **命令卡知道自己在跑**——引擎执行一条 25 秒的命令时卡片此前一直挂着「可执行」，因为运行信号压根没接进来。现在运行态由任务 `phase` 推导，头部换成「执行中」+ 进度圈 + 秒级刷新的已用时间（`12s` / `3m05s`），计时从真正开始执行那一刻算起，不把等待确认的时间混进耗时
- **各平台包名统一**——Android `applicationId` 与 iOS/macOS `PRODUCT_BUNDLE_IDENTIFIER` 收拢到统一标识、清除 `com.example` 残留，Android/iOS 桌面显示名与其他平台对齐，升级安装不再并存两个 App

## 1.5.2 新增

Agent 是这款产品的核心，1.5.2 就把这句口号放到显微镜下：引擎的上帝文件拆成可测试的分层，所有终态写入收口到一个守卫，安全规则学会了 Windows 命令，整套 UI 在浅色与深色两套主题里走同一条设计令牌阶梯。

- **引擎架构治理**——单文件引擎拆成纯逻辑、各自带单测的分层：`ReActParser`（协议解析）、`EventStore`（事件去重与 id 分配）、`HistoryPolicy`（对话历史裁剪）、`PromptBuilder`（提示词组装）、`TerminationGuard`（全部终态写入收口）、`CommandRunner`（预检 + 执行）、`ToolOrchestrator`（三道工具门禁）。行为不变，每个单元都有测试兜底，解析器还按特征用例挂进 CI
- **终态一致性**——所有结束任务的路径统一走 `TerminationGuard` 收口；那条把已结束任务翻回「运行中」的懒加载竞态（U2/U4/U5/U6）已修复，并以「终态硬禁令基线归零」固化成测试
- **安全门禁认得 Windows**——只读档位下 `Set-Content` / `Out-File` / `Remove-Item` 不再被放行；写 cmdlet、盘符重定向、CMD 写动词升级为 warn 分级，磁盘级破坏直接 block；`powershell -Command "…"` 包装会在分级前逐层剥离，让规则真正作用于底层命令
- **UI 令牌统一**——24 个文件里约 200 处遗留硬编码色替换为主题感知令牌，浅色主题全线达到对比度要求；分隔线与输入框收拢到同一规格，圆角/字号走同一梯度，桌面控件补齐悬停/按下态与手型光标

## 1.5.1 新增

命令失败时，回给模型的观测恒为「(无输出)」——真实报错在执行器的 stdout 里，观测却只读恒为空的 stderr，AI 只能瞎猜着重试。1.5.1 重建了这条观测链路，并收掉审计确认的执行 / 解析 / 展示边界缺陷（F1-F3、H1-H2、M1-M5、P1-P2、D1、N1-N3）。

- **失败观测是真的了**：失败命令的观测现在携带真实输出、退出码与失败分类并全链透传给模型。实机验收：远端跑 `foo --version`，回答原样引用 `-bash: foo: command not found` 与退出码 127，并明确拒绝猜测安装
- **清洗不再吃掉正文**：残留转义序列仅在真含 ESC 字节时清理，且正则收紧到 ECMA-48 参数形态，`[INFO]`、JSON 数组、时间戳不再被误当控制序列删掉；尾部提示符改整行精确匹配，正文最后一行不再被削掉。彩色输出用 `cat -v` 与 `od -c` 双重复核转义字节完整
- **退出码不再串值**：cmd 包装取新鲜的 `%errorlevel%`（旧写法会拿到上一条命令的陈旧 0），marker 判定要求数字边界使 137 不再被截半读成 1，SSH 连接后探测远端是否 Windows 并按平台选包装分支
- **半截响应绝不执行**：AI 流中途超时改为丢弃半截正文并重试（任务级 ≤2 次），写了一半的 heredoc 不会送进终端；没有动作声明的分析正文同样不会被提取成命令，写文件期间跳过交互提示检测，含 `Password:` / `[Y/n]` 的内容原样落盘
- **老会话读得懂了**：无事件的历史会话里的协议正文改为结构化渲染与导出；普通 Markdown 不再被解析成带执行按钮的命令卡
- **联网搜索设置重做**：独立页改为行内抽屉，SearXNG 支持自建实例地址与可选 Token，返回条数、并发、超时与 HTTP 代理按后端能力配置
- **服务器监控明细窗**：网络与磁盘指标可展开独立详情窗（表格布局、虚拟接口折叠成一行），hover 浮层只留速览，开窗期间面板停轮询以免本地采集频率翻倍

## 1.5.0 及更早

1.5.0 国际化收尾：`AgentUiText` 全部 188 个成员改走 ARB 键、14 种语言全覆盖，单数变体（"1 command" / "3 commands"）拆成独立键按 `n == 1` 选择，MCP 的数字插值改走模板键，README 最后两张过期截图从实机运行重新截取。

1.4.3 稳定性版本：纯提问不再被逼去执行命令，追问不再复述上一轮答案，484 处文案、56 个文件接入双语层，AI 面板拖窄不再溢出，助手换上手绘狐狸头像。

1.4.2 是 Agent 能力专项的实测修复版：正文里的代码围栏不再被逐行送进 PTY，任务收尾后残留的提前执行回调不再把状态改回"运行中"，`Continue? y` 的终端回显不再变成命令，"不许执行命令"不再白烧 finish 门控重试步数，命令样子的检索词不再炸 FTS5，平铺与 `{"args": {…}}` 嵌套两种工具参数形状都能正确分发。

1.4.1 的 Agent 能力专项：命令与 finish/ask 动作改走原生 Function Calling、Token 化上下文压缩与滚动整体摘要、运行中插话、交互提示桥接与可信场景自动应答、计划跟踪与完成门控、观测分级截断与 `sftp_file_read`、`knowledge_search` 工具、只读管道放开、分屏按屏路由 AI，以及设置抽屉重做。

同时包含 v1.4.0 的运行时性能专项：消息级局部重建、终端输出批处理、任务期监控降频、流式 Markdown 增量渲染与后台序列化持久化。

## 核心能力

### Agent 操作单

不再把思考、命令和输出堆成一条长聊天记录，而是分层展示：

- **结论优先**：任务结束先给结论，再展开现状、变更与建议；结论正文支持 Markdown（标题、列表、代码块、粗体）
- **回答操作**：每条回答下方都有复制按钮；整个对话是统一的选区，可以跨段落拖选，不再一次只能选一段
- **按状态分级**：计划、变更台账和下一步在任务结束后自动收起；证据和命令输出默认折叠；过长的用户消息收成两行，点开再看全文
- **思考可见**：模型返回 `reasoning_content` 时显示为可折叠的思考块，ReAct 实时思考在任务运行中持续流式输出
- **过程时间线**：思考、工具调用、终端命令各占一行，带状态与耗时；成功的步骤折成一行，失败和多机结果默认展开
- **执行清单**：模型声明的计划、完成计数和当前步骤一目了然
- **过程与证据**：命令、输出、耗时、退出码和失败分类按需展开
- **变更台账**：记录文件修改与命令变更，支持回滚和审计
- **失败恢复**：权限不足、断线、超时会给出针对性动作，可重试失败主机或继续任务
- **多主机矩阵**：批量/广播操作按主机展示状态、耗时和输出

### 目标模式与运行计量

一条指令只做一步、跑完就停的是助手；能连着推进到目标达成、并且知道自己跑了多少，才是运维工具。

- **`/goal <目标>`**：把目标记进当前会话，一轮任务结束后自动续跑下一轮，直到目标达成、你手动结束，或触发止损
- **轮次预算**：默认 24 轮、上限 256 轮，用完就结束——自动续跑不会变成无限自驱
- **该停就停**：你点了停止、任务异常、有人批准的操作超时没人确认、终端断线、切到别的会话、连续两轮一条命令都没执行——都会把目标转成暂停并写明原因，绝不自动复活
- **运行中也停得下来**：暂停 / 编辑 / 结束三个按钮长在面板顶部的目标横幅上（那时输入框是禁用的，只给命令等于没有出口）
- **底部运行计量**：轮数、步数、token、tok/s、上下文占用环。provider 回了 `usage` 就是实测值；只要有任何一轮是估出来的，总数就带 `≈`。缓存命中率在 provider 不提供 `cached_tokens` 时整项不显示——把"未知"显示成 0% 是个假结论
- **8 个斜杠命令**：`/new` `/compact` `/goal` `/plan` `/model` `/permission` `/export` `/help`。`/plan` 只要计划不执行，临时置只读、结束后恢复你原来的设置（不是恢复成"关闭"）
- **Agent 面板默认从右侧展开**，切换的方向和你拖出的比例都会被记住

### 服务器与连接管理

- SSH 远程终端 + 本地 PTY 终端，多标签共享连接池
- 服务器分组、搜索、快速连接，一键打开终端或 SFTP
- CPU、内存、磁盘、网络、登录会话、运行时长和进程数实时监控条，多主机并行查看
- 本机监控在 Windows、macOS、Linux 上都可用，不需要 SSH 服务端；Windows 通过编码 PowerShell 读取 CIM，中文等非英文系统语言下不会再显示 0 或「-」
- 重连、断线提示、会话持久化和多标签隔离

### 终端工作区

终端不只是看 Agent 干活的地方，也是完整的工作区：

- **右键按用途分组**：复制 / 粘贴（多行内容会先确认）/ 全选；复制整段会话或保存为文件；清空缓冲区或回滚；调大/调小/重置字号
- **对选区下手**：发给 Agent 作为上下文、存为可复用片段，或确认后在当前终端执行
- **按光标位置给动作**：指针下的 URL 可打开/复制链接，文件路径可复制路径或让 Agent 解释；远程会话还提供 SFTP（直接打开到路径所在目录）、变更记录和审计日志入口
- 右键行使用终端渲染层自己的命中测试，菜单指向你真正右击的那一行——路径里带 `error` 不会被误判成报错

### 文件传输与编辑

- `sftp_upload` / `sftp_download`：本地上传、服务器下载，支持单文件和目录递归
- `file_write` / `file_patch`：绕过 shell 直接写文件或做字符串替换
- 上传/下载使用临时文件 + rename，失败不会截断原文件
- `file_patch` 按字节替换，保留 BOM、CRLF 和非 UTF-8 字节
- 普通文本可直接用 `content` / `old` / `new`，不必让模型手算中文 base64
- SFTP 编辑器会拒绝超大/非 UTF-8 文件，保存失败自动恢复

### 本机文件工具

Agent 也能直接读写跑着这个 App 的这台电脑，而不只是服务器：

- 7 个工具：`local_file_read` / `local_dir_list` / `local_file_search` 读取，`local_file_write` / `local_file_patch` / `local_file_move` / `local_file_delete` 改动
- **默认关闭**：需在 设置 → Agent → 本地文件访问 打开开关并逐个授权目录；配置读取失败时按"关闭"处理，不会默认放开
- **黑名单优先于白名单**：即使目录已授权，`~/.ssh`、`*.key`、`*.pem`、`.env` 等密钥与凭据文件仍被拒绝；符号链接按已存在的最近祖先解析，防 `..` 与软链逃逸
- 读操作不需要确认；写与删会进变更台账并支持还原。`local_file_delete` 默认把文件移进回收区（`.ai_terminal_trash`，保留目录，Agent 自己碰不到），传 `hard: true` 时不进回收区
- 任何删除调用都要用户在界面上点"确认执行"才落地，取消或超时都不会；只读模式下所有写类工具一并被拦
- SSH 会话里同样可用——改的是本机，还原也不会绕道远程主机执行
- **本机命令**：SSH 会话可用 `local_exec` 在这台电脑上执行命令（Windows 默认 PowerShell，macOS/Linux 默认 bash）；`cwd` 走同一份目录授权，未授权时弹窗确认；服务器上的命令仍用普通 `execute`

### 运维工具链

- **Runbook 工作流**：内置巡检、安全、部署、维护模板，也支持自定义
- **变更记录与审计日志**：操作人、时间、命令、结果、退出码可追溯
- **安全时段**：限制允许修改的时间窗口
- **通知中心**：任务完成、异常告警和安全提醒
- **多机编排**：在单机、指定主机或一组主机上执行任务

### AI

- 兼容任何 OpenAI 兼容 API；内置 22 个供应商预设、90+ 个预设模型
- 模型可配置备用模型、上下文长度、最大输出和 Function Calling
- AI 联网搜索支持 11 种可选后端：Bing RSS、DuckDuckGo、SearXNG、Brave、Tavily、Serper.dev、Mojeek、Exa、Parallel，以及 OpenAI 与 Anthropic 的接地搜索；Bing RSS、DuckDuckGo、SearXNG 免密钥（SearXNG 可选填 Token 与自建实例地址）
- API Key 只保存在系统安全存储中，不写入日志或明文配置

### 体验与安全

- **工业仪表配色与状态语义**：深色与浅色两套；蓝 = 正在发生（焦点、主操作、运行中），绿 = 完成 / 在线 / 品牌标记，琥珀 = 等你决定，红 = 失败 / 拦截——状态永远同时有图标和文字，颜色不是唯一信号
- **表面与材质**：inset / canvas / s1–s4 六档底色由发丝线分层，卡片无阴影、只有浮层投影，圆角 2–4px；刚体类文本（读数、标识符、表头）统一等宽字体与等宽数字，事件区铺 24px 坐标纸网格
- **更干净的操作件**：30×30 方角发送键（停止态为红方块）、底坞四边同留白、AI 面板桌面固定 436px 列；顶部只保留每个标签页的状态点（运行中为旋转环）
- **结构化 Agent 日志**：按级别、标签或当前任务筛选，一条事件一行，筛选结果可整段复制
- **界面语言覆盖**：Agent 操作单、联网搜索、MCP 服务器、诊断、内置运维模板和终端右键菜单在 14 种语言下都跟随界面语言
- **14 种界面语言**：简体中文、English、日本語、한국어、Deutsch、Français、Русский、Español、Português、العربية、Italiano、हिन्दी、ไทย、Tiếng Việt
- **5 个平台**：macOS、Linux、Windows、Android、iOS
- 系统 Keychain / Keystore 凭据存储、SafetyGuard 命令分级和危险操作确认

## 场景截图：服务器管理与运维

| 分析结论与表格 | 服务器管理 |
|:---:|:---:|
| <img src="./docs/screenshots/analysis-dark-en.png" width="440" /> | <img src="./docs/screenshots/server-list-dark-en.png" width="440" /> |

| Agent 会话过程 | 终端右键菜单 |
|:---:|:---:|
| <img src="./docs/screenshots/server-audit-dark-en.png" width="440" /> | <img src="./docs/screenshots/terminal-context-menu-dark-en.png" width="440" /> |

| SFTP 文件管理 | 审计与活动日志 |
|:---:|:---:|
| <img src="./docs/screenshots/sftp-dark-en.png" width="440" /> | <img src="./docs/screenshots/activity-log-dark-en.png" width="440" /> |

| 内置运维模板 | 设置抽屉 |
|:---:|:---:|
| <img src="./docs/screenshots/runbooks-dark-en.png" width="440" /> | <img src="./docs/screenshots/settings-overview-dark-en.png" width="440" /> |

| 外观与主题 | 命令面板 |
|:---:|:---:|
| <img src="./docs/screenshots/settings-dark-en.png" width="440" /> | <img src="./docs/screenshots/command-palette-dark-en.png" width="440" /> |

- **分析结论与表格**：Agent 把磁盘占用拆成带大小的 Markdown 表格（`/home/cjm` 93G 逐层拆解），标出「三份完全相同的 5.18G 数据库副本」，解释 `du` 因权限读不到的 `/var/lib/docker`；左侧终端与 SFTP 并排。
- **服务器管理**：分组、搜索、新建主机，一键打开终端或 SFTP；截图中的主机位于私有演示环境（公网地址已打码）。
- **Agent 会话过程**：证据行显示命令、耗时与「已执行」状态徽章，正文用蓝条引用要点，标签页绿点表示已连接；左侧 SFTP 停在会话工作目录（`checkpoints` / `jobs`）。
- **终端右键菜单**：按用途分组——编辑与导出、字号调整、分屏、远端 SFTP / 审计 / 变更记录入口；方角深底，危险项 `Clear scrollback` 标红。
- **SFTP 文件管理**：与终端并排的侧栏，浏览远端目录、上传/下载、预览与编辑；文件大小与时间用等宽字体；远程路径在任何客户端系统上都使用 POSIX 分隔符。
- **审计与活动日志**：每行记录命令、时间、主机与安全判定（`Allowed` 绿 / `Not run` 琥珀），支持搜索与带输出复制。
- **内置运维模板**：主机巡检、服务宕机、高 CPU / 内存 OOM / 磁盘问题、慢查询与发布回滚模板，可一键执行。
- **设置抽屉**：终端、AI 模型、Agent、安全、MCP 服务器等分组卡片；改动过的设置置顶在 `CHANGED` 区，顶部带搜索。
- **外观与主题**：深色 / 浅色 / 跟随系统，8 套终端配色（含默认的工业仪表配色）带真实提示符预览，终端字号调整。
- **命令面板**：`Ctrl+K` 唤起，分组列出可执行动作与跳转，选中行 s4 底 + 绿图标，脚注提示键位。

## 下载安装

从 [GitHub Releases](https://github.com/keiskeies/ai_terminal/releases) 下载最新版本：

| 平台 | 文件 |
|---|---|
| macOS | `AI_Terminal_v1.5.11_macOS.zip` |
| iOS | `AI_Terminal_v1.5.11_iOS.ipa`（未签名） |
| Android | `AI_Terminal_v1.5.11_Android.apk` |
| Windows | `AI_Terminal_v1.5.11_Windows.zip` |
| Linux x64 | `AI_Terminal_v1.5.11_Linux_x64.tar.gz` |

macOS 首次打开如提示“无法验证开发者”，可执行：

```bash
xattr -cr "/Applications/AI Terminal.app"
```

iOS 包未签名，需要自行使用 Xcode/AltStore 等方式安装。

## 从源码运行

要求：Flutter 3.44+（本项目在 3.47.8 / Dart 3.13 上测试），以及对应平台的构建工具。

```bash
git clone https://github.com/keiskeies/ai_terminal.git
cd ai_terminal/ai_terminal

flutter pub get
flutter gen-l10n   # 生成 lib/l10n/app_localizations*.dart（已加入 gitignore，干净检出必须先跑）
flutter run
```

Linux 还需要安装：

```bash
sudo apt-get install -y libgtk-3-dev libblkid-dev liblzma-dev ninja-build \
  libgcrypt20-dev libsecret-1-dev libjsoncpp-dev
```

构建发布包：

```bash
flutter build macos --release
flutter build windows --release
flutter build linux --release
flutter build apk --release
flutter build ios --release
```

## 配置 AI 模型

1. 打开 **设置 → AI 模型配置**
2. 添加端点：选择服务商或填写任意 OpenAI 兼容地址
3. 填写 API Key、显示名称和 API 地址；一个端点下可配置多个模型
4. 在端点里维护模型目录（上下文窗口、最大输出、推理档位），也可以「获取可用模型」
5. 回到 Agent 输入框底部，点模型胶囊选择模型和思考档位

没有「默认模型」：当前使用哪个模型由底部选择器决定，选择会被记住。未填写的上下文/最大输出按 256K / 32K 处理，可逐个模型覆盖。API Key 由系统安全存储保存；应用本地数据库只保存端点与模型元数据。

## 安全设计

- **凭据**：系统 Keychain / Keystore + AES 加密数据库，不明文落盘
- **命令分级**：SafetyGuard 将命令分为 blocked / warn / info / safe；危险操作需要用户确认
- **本机文件**：默认关闭，只能碰你逐个授权的目录；密钥与凭据文件的黑名单优先于白名单，`..` 与符号链接逃逸会被拒；回收区是保留目录，Agent 自己也读不到、删不掉
- **文件安全**：写入前备份，失败回滚；上传/下载原子替换；补丁做唯一性和并发修改校验
- **可追溯**：命令、文件变更、退出码和失败原因记录在变更台账与审计日志中
- **边界**：AI 是执行助手，不是权限提升工具；服务器仍应遵循最小权限、防火墙和备份策略

## 架构

```
Flutter (Dart)
├── Riverpod                 状态管理
├── GoRouter                 路由
├── SQLite3MultipleCiphers   加密本地数据库
├── flutter_secure_storage   凭据存储
├── dartssh2                 SSH / SFTP
├── flutter_pty              本地 PTY
├── xterm.dart               终端渲染
└── Dio                      OpenAI 兼容 API
```

仓库根目录是项目文档，Flutter 工程在 `ai_terminal/`。

## 测试

```bash
cd ai_terminal
flutter analyze
flutter test
```

真实 SSH / 真实 LLM 的 E2E 测试通过环境变量启用，不会在默认测试中访问外部服务。测试覆盖：

- 操作单解析与渲染、计划计数、失败恢复、回滚
- 整段复制：结论/思考/命令的格式化、重复行抑制和整块去重
- 回答操作与选区：悬停/按下状态、复制成功反馈，以及真实祖先组件链下的点击
- 信息分级：计划自动收起、失败时证据展开、时间线尾部与输出预览上限、用户消息折叠
- 思考流：`reasoning_content` 提取、节流的实时思考显示、协议标签剥离
- 终端右键菜单：动作映射、多行粘贴确认、URL/路径识别不会把 `error.log` 误判为报错、菜单高度
- Windows 监控：编码 PowerShell 命令、CIM 输出解析、监控条渲染真实数值
- 过程时间线的折叠窗口、失败默认展开、工具调用不重复渲染，以及 `回答:` 协议块的端到端解析
- 目标模式的自动续跑判定：终态矩阵逐行断言（取消 / 失败 / 确认超时 / 断线 / 切走会话 / 预算耗尽 / 连续无进展 / 模型声明达成），以及排队续跑的三条守卫
- 运行计量的显示规则：实测与估算的 `≈` 之分、缺数据整项不渲染、除零保护、上下文占用封顶 100%、窄面板下折行不溢出
- 斜杠命令解析：命令名与参数分离、子命令与自然语言的消歧（`/etc/nginx 目录权限` 仍按普通文本发给模型）
- Agent 面板方向与比例的存盘与读盘：显式选过 bottom 的老用户不被新默认翻转、脏值回落默认、比例夹回合法区间
- 本机文件工具：目录白名单、`..` 与符号链接逃逸、密钥黑名单、备份/回收区/还原、只读模式拦截
- 本机命令：PowerShell 误发远程的检测、四种 shell 的退出码、目录授权/拒绝/取消、只读与全自动门控
- 工具契约：`ToolArgs` 取参、作用域可见性、变更台账由 `kind` 派生
- SFTP 上传/下载、目录递归、二进制/大文件 SHA-256
- file_write / file_patch 的 UTF-8、CRLF、BOM、非 UTF-8 字节和并发校验
- 本地/远程文件修改、真实模型驱动的上传下载与改文件流程

## 已知边界

- macOS / iOS 发布包未做 Apple 公证/签名；iOS 需要自行签名安装
- 应用不内置模型，需要自备 OpenAI 兼容 API Key
- Agent 会执行真实命令；请在生产环境先阅读确认信息并做好备份
- 开启本机文件访问后，Agent 改的就是这台电脑（仅限你授权的目录）；回收区副本不会自动过期，需要时在 设置 → Agent 里查看用量并手动清空
- 14 种语言的键位全量覆盖，含 Agent 自己的操作单；每种语言约有十余条文案仍为英文（产品名与协议名，以及少量最新的联网搜索帮助文案）
- token 计量优先用 provider 返回的 `usage`；不提供时回退到字符估算并在界面标 `≈`，缓存命中率则依赖 `prompt_tokens_details.cached_tokens`，没有就不显示
- 目标模式的自动续跑只在目标所属会话处于前台时进行；切到别的会话时目标会暂停等你恢复，不会在后台机器上替你动手
- 目录上传使用自适应并发并支持取消；目录下载仍是串行，符号链接默认跳过
- 终端右键菜单按可视区换算行号（xterm 不暴露滚动偏移）：向上翻阅历史时，链接/路径类动作可能对不上指针所在行。这些动作只做复制或打开，不会执行命令

## Star History

<a href="https://www.star-history.com/?repos=keiskeies%2Fai_terminal&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=keiskeies/ai_terminal&type=date&theme=dark&legend=top-left&sealed_token=FyozRNo4egxPOTdwfQfIh_ItOuNI-LZtpst2jeS2Gij7eQM6E1dCuh5rEFqtt1tsTUl-Xd_dLxLB3EmT6sUa_1idF4fWaEt4sbKFPGffv_7NHI0x_IMAmogzraL-oGSWWLk9Uz3J1Zt9FOQP4i6fwNr1HlQKFadRU2OQvJlETxLesUzXwkg3xpd9wRia" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=keiskeies/ai_terminal&type=date&legend=top-left&sealed_token=FyozRNo4egxPOTdwfQfIh_ItOuNI-LZtpst2jeS2Gij7eQM6E1dCuh5rEFqtt1tsTUl-Xd_dLxLB3EmT6sUa_1idF4fWaEt4sbKFPGffv_7NHI0x_IMAmogzraL-oGSWWLk9Uz3J1Zt9FOQP4i6fwNr1HlQKFadRU2OQvJlETxLesUzXwkg3xpd9wRia" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=keiskeies/ai_terminal&type=date&legend=top-left&sealed_token=FyozRNo4egxPOTdwfQfIh_ItOuNI-LZtpst2jeS2Gij7eQM6E1dCuh5rEFqtt1tsTUl-Xd_dLxLB3EmT6sUa_1idF4fWaEt4sbKFPGffv_7NHI0x_IMAmogzraL-oGSWWLk9Uz3J1Zt9FOQP4i6fwNr1HlQKFadRU2OQvJlETxLesUzXwkg3xpd9wRia" />
 </picture>
</a>

## 链接

- [官网](https://ai-terminal.keiskei.top)
- [Releases](https://github.com/keiskeies/ai_terminal/releases)
- [操作单设计文档](./docs/agent-operation-sheet-design.md)
- [Issue Tracker](https://github.com/keiskeies/ai_terminal/issues)

## 许可证

[MIT License](./LICENSE)

---

<p align="center">
  如果这个项目对你有帮助，欢迎给一个 Star。
</p>
