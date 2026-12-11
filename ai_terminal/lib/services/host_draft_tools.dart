import 'dart:math';

import 'agent_tool.dart';
import 'command_executor.dart';
import 'daos.dart';
import 'executor_host.dart';
import 'host_memory_rules.dart';
import 'tool_capabilities.dart';
import '../core/secret_redactor.dart';
import '../models/host_draft.dart';
import '../models/host_memory.dart';
import '../utils/tool_args_parser.dart';

// 连接草案 / 主机认知两个 Agent 工具。
//
// ## 产品边界（不可放宽）
//
// AI 可以起草一条连接，但永远不能写凭据：
// - 草案表 HostDraft 的 schema 里没有任何 password / privateKey 字段，
//   所以"模型把密码塞进草案"在数据层就无处可放；
// - 工具层再加两道：命中 password/privateKey 之类的键直接失败；notes /
//   role / rationale 这类自由文本过一遍私钥块检查（否则整段 PEM 可以绕开
//   schema 的边界被持久化）。
// - 真正落库（含输入密码）只发生在 UI 主机编辑页，由用户确认。
//
// ## 为什么草案工具不碰主机
//
// 写的是本机 SQLite 的 host_drafts 表，一张可丢弃的待处理卡片。所以
// 可逆性记 Reversibility.full（拒绝即丢弃，无任何外部副作用），台账
// recordsChange 保持 false（它不是文件变更工具，见 ToolCapabilities 文档）。

/// 草案 id 的随机后缀长度。
///
/// 依据：微秒时间戳在"同一微秒内连发两条"时可能相同（批量起草十台主机），
/// 4 位 base36 提供 36^4 ≈ 1.68M 的组合，碰撞概率与单机起草量级无关；
/// 再长没有收益，草案 id 只在本地表内需要唯一。
const int _draftSuffixLen = 4;

/// 凭据类参数键黑名单。
///
/// 命中即失败，而不是"忽略该参数继续"：模型传 password 时它已经认为
/// "凭据可以由我提供"，静默丢弃会让它下一轮再传一次，且用户看不到
/// 这次越界尝试。用 containsKey 判定，值是否为空不影响（空值同样说明意图）。
const Set<String> _credentialKeys = {
  'password',
  'passwd',
  'pass',
  'secret',
  'privateKey',
  'private_key',
  'privateKeyPath',
  'private_key_path',
  'passphrase',
  'key',
  'token',
};

/// 允许的认证方式 —— 与 HostConfig.authType 对齐。
const Set<String> _authTypes = {'password', 'privateKey'};

/// rationale 最短长度。
///
/// 依据：草案卡片上用户唯一的判断依据是"模型凭什么这么填"。少于 4 个字符
/// 只可能是"推断"/"ok"这类无信息量填充，等于没有理由，于是卡片退化成
/// 一条需要用户逐字段复核的表单 —— 那还不如让用户自己新建。
const int _minRationaleChars = 4;

/// host 字段禁止出现的字符：空白与控制字符。
///
/// 依据：带空白的 host 进不了 `host:port` 展示，也会让后续 SSH 连接串被
/// 拆成两段；控制字符只可能来自模型复制了终端里的不可见字节。
final RegExp _hostForbidden = RegExp(r'[\s\x00-\x1f\x7f]');

/// host 里把端口一起写进来的形态：`地址:端口`。
///
/// 依据：模型经常照抄 ssh/记忆里的 `10.0.0.12:2222`。本工具的端口是独立
/// 字段，若照原样存进 host，草案的地址就是错的而端口仍显示 22 —— 用户看到
/// "地址 10.0.0.12:2222、端口 22" 很难发现，连不上才察觉。宁可报错让它重填。
///
/// 只认"恰好一个冒号且冒号后全是数字"：两个及以上冒号是 IPv6 字面量
/// （`fe80::1` 的末段也是数字），那种必须放行，否则 IPv6 主机无法起草。
final RegExp _hostWithPort = RegExp(r'^([^:\s]+):(\d{1,5})$');

/// 主机清单输出总截断字符数。
///
/// 依据：inventory 是"一台机器是干嘛的"的一次性综合回答，正常规模在
/// 1000-2500 字符（主机头 + 1500 画像 + 15 条记忆 + 5 条变更）。6000
/// 是相邻工具 host_profile 的 12000 的一半：本工具的信息已按段落压缩，
/// 超过 6000 说明用户其实想查的是完整画像或全量台账，该引导它分段查。
const int _inventoryCharCap = 6000;

/// 画像段截断长度 —— 与 HostProfile.buildPromptSummary 的预算一致，
/// 再切一次是防御未来散文变长后挤掉记忆段。
const int _profileCharCap = 1500;

/// 记忆条数上限。
///
/// 依据：注入预算 [HostMemoryRules.injectionLineBudget] 为 40 行、整块
/// 2000 字符；inventory 里记忆只是"这台机器是什么"的补充，取其中按
/// [HostMemoryRules.score] 排序的前 15 条即可覆盖 role/deployment/project
/// 三类主干事实，再多就开始输出 incident/fact 这类边角记录。
const int _memoryLineCap = 15;

/// 变更记录条数上限。
///
/// 依据：5 条足以看出"最近在动什么"（部署一次 + 排障几条），也避免
/// 台账把记忆段挤出阅读视野。
const int _changeLineCap = 5;

/// 变更命令单行截断长度（字符）。
///
/// 依据：一行命令的平均短形式在 40-60 字符，100 能容纳 `docker compose ...`
/// 这类长命令的关键信息，又不至于让单条变更占掉三行。
const int _changeCommandCap = 100;

/// 起草一条主机连接（只写本地草案表，不写任何凭据）。
class HostDraftTool extends AgentTool {
  @override
  String get name => 'host_draft';

  @override
  String get description => '起草一条服务器连接，生成一张"连接草案"卡片交给用户在 UI 上确认。'
      '草案只包含地址/端口/用户名/认证方式/分组/跳板机等非敏感字段；'
      '**凭据（密码、私钥、口令）永远由用户在本机输入**，本工具没有、也不接受任何凭据参数。'
      '当用户说"帮我加一台 xx 机器"、"把 web2 也加进来"，且能给出地址与用户名时使用。';

  @override
  String get paramSpec => '''
- name: 主机显示名（必填，如 web2）
- host: IP 或域名（必填，不含空白）
- username: 登录用户名（必填）
- port: SSH 端口（可选，默认 22）
- authType: password|privateKey（可选，默认 password）
- group: 分组名（可选，如 生产）
- jumpHost / jumpUsername: 跳板机地址与用户（可选）
- jumpPort: 跳板机端口（可选，默认 22）
- jumpAuthType: 跳板机认证方式（可选）
- role: 角色提示（可选，如"生产 web"）
- notes: 补充说明（可选）
- rationale: 为什么建议这样填（必填，一句话依据，如"与 web1 同组、来自主机记忆"）''';

  @override
  ToolKind get kind => ToolKind.write;

  @override
  ToolCapabilities get capabilities => const ToolCapabilities(
        // 只读档拦：起草本身会写入本机草案表，属于"产生持久化副作用"。
        blocksInReadOnly: true,
        // 必须确认：确认的含义是"同意生成这张草案卡片"，用户看到卡片才
        // 知道系统里多了一条待处理的连接。
        requiresConfirm: true,
        // 不是文件变更工具，引擎不应补文件类台账（见 ToolCapabilities 文档）。
        recordsChange: false,
        // 拒绝即丢弃，草案表里也没有任何不可恢复的内容。
        reversibility: Reversibility.full,
      );

  /// 草案不修改目标环境 —— 覆写基类"write ⇒ 改目标环境"的默认推导。
  ///
  /// 依据：[AgentTool.mutatesTarget] 的语义是"是否修改远程主机或本机系统"，
  /// 封网期按它拦截。草案只往本机 SQLite 插一行待处理记录，不碰任何主机；
  /// 若沿用默认值，封网期里连"帮我记一下这台机器"都会被拒，属于误伤
  /// （与 sftp_download / collect_file 显式置 false 同一个理由）。
  @override
  bool get mutatesTarget => false;

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'name': {'type': 'string', 'description': '主机显示名'},
          'host': {'type': 'string', 'description': 'IP 或域名（不含空白）'},
          'username': {'type': 'string', 'description': '登录用户名'},
          'port': {'type': 'integer', 'description': 'SSH 端口，默认 22'},
          'authType': {
            'type': 'string',
            'enum': ['password', 'privateKey'],
            'description': '认证方式，默认 password；凭据由用户输入',
          },
          'group': {'type': 'string', 'description': '分组名'},
          'jumpHost': {'type': 'string', 'description': '跳板机地址'},
          'jumpPort': {'type': 'integer', 'description': '跳板机端口，默认 22'},
          'jumpUsername': {'type': 'string', 'description': '跳板机用户名'},
          'jumpAuthType': {
            'type': 'string',
            'enum': ['password', 'privateKey'],
            'description': '跳板机认证方式',
          },
          'role': {'type': 'string', 'description': '角色提示，如"生产 web"'},
          'notes': {'type': 'string', 'description': '补充说明'},
          'rationale': {
            'type': 'string',
            'description': '为什么建议这样填（一句话依据，必填）',
          },
        },
        'required': ['name', 'host', 'username', 'rationale'],
        // 拒绝未知键：至少让"模型传了 password"在 schema 层就暴露，
        // 运行期 [_credentialKeys] 那道检查兜住文本协议路径。
        'additionalProperties': false,
      };

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    // 1) 凭据越界检查 —— 放在所有参数校验之前。
    //    模型一旦传了 password，后面的任何提示都不该让它以为"差一点就成了"，
    //    必须直接告诉它边界在哪里。
    final hit = _credentialKeys.where(args.containsKey).toList();
    if (hit.isNotEmpty) {
      return ToolResult.failure(
        '不要把凭据写进草案（收到参数: ${hit.join(', ')}）。'
        '本工具没有任何凭据字段，密码/私钥由用户在本机输入，'
        '草案只负责把地址、端口、用户、认证方式等非敏感字段预填到主机编辑页。'
        '请去掉这些参数后重新起草。',
      );
    }

    // 2) 读取全部字符串字段。先读齐再统一过私钥扫描，原因见下面扫描处的注释。
    final name = args.getString('name').trim();
    final host = args.getString('host').trim();
    final username = args.getString('username').trim();
    final rationale = args.getString('rationale').trim();
    final group = args.getString('group').trim();
    final jumpHost = args.getString('jumpHost').trim();
    final jumpUsername = args.getString('jumpUsername').trim();
    final role = args.getString('role').trim();
    final notes = args.getString('notes').trim();

    // 3) 私钥块扫描 —— 排在格式校验之前。
    //    键黑名单只挡住"结构化传参"，但被持久化并显示给用户的每一个字符串
    //    字段都是自由文本入口 —— 模型完全可能把一整段私钥贴进 name / group /
    //    jumpHost 等任何一处，绕开 schema 的边界。PEM 块在任何字段里都没有
    //    正当用途，一律拒绝而不是脱敏（authType/jumpAuthType 走白名单解析，
    //    不在此列）。覆盖对象 = 下面 HostDraft 实际持久化的全部字符串字段。
    //    放在格式校验之前：夹带私钥时，用户/模型看到的失败原因必须是"发现密钥"，
    //    而不是恰好先撞上的"用户名含空白"——后者会让人以为改掉空白就能提交。
    for (final entry in {
      'name': name,
      'host': host,
      'username': username,
      'group': group,
      'jumpHost': jumpHost,
      'jumpUsername': jumpUsername,
      'role': role,
      'notes': notes,
      'rationale': rationale,
    }.entries) {
      // 判据用"含私钥标记"而不是成对匹配：只贴了密钥开头的残片同样是密钥
      // 材料，见 SecretRedactor.containsKeyMaterial。
      if (SecretRedactor.containsKeyMaterial(entry.value)) {
        return ToolResult.failure(
          '${entry.key} 中出现私钥块（或其片断），草案不保存任何密钥材料。'
          '请删掉私钥内容；认证方式写成 authType: privateKey 即可，'
          '密钥本身由用户在主机编辑页选择文件。',
        );
      }
    }

    // 4) 必填与格式校验。
    if (name.isEmpty) return ToolResult.failure('缺少必填参数 name（主机显示名）');
    if (host.isEmpty) return ToolResult.failure('缺少必填参数 host（IP 或域名）');
    if (_hostForbidden.hasMatch(host)) {
      return ToolResult.failure(
        'host 含空白或控制字符: "$host" —— 请只给 IP 或域名'
        '（如 10.0.0.12 / web2.example.com），端口请用 port 参数',
      );
    }
    final hostPort = _hostWithPort.firstMatch(host);
    if (hostPort != null) {
      return ToolResult.failure(
        'host 里不要带端口（收到 "$host"）。'
        '请把地址写成 ${hostPort.group(1)}，端口用 port: ${hostPort.group(2)} —— '
        '草案里地址与端口是两个独立字段，混在一起会让端口显示成默认 22。',
      );
    }
    if (username.isEmpty) return ToolResult.failure('缺少必填参数 username（登录用户名）');
    if (_hostForbidden.hasMatch(username)) {
      return ToolResult.failure('username 含空白或控制字符，请只给用户名本身');
    }
    if (rationale.isEmpty) {
      return ToolResult.failure('缺少必填参数 rationale：请说明为什么建议这样填');
    }
    if (rationale.length < _minRationaleChars) {
      return ToolResult.failure(
        '请用 rationale 说明依据（例如：与 web1 同组、来自主机记忆），'
        '当前只有 ${rationale.length} 个字符，用户无法据此判断草案是否可信',
      );
    }

    final port = _parsePort(args, 'port', 22);
    if (port.error != null) return ToolResult.failure(port.error!);
    final jumpPort = _parsePort(args, 'jumpPort', 22);
    if (jumpPort.error != null) return ToolResult.failure(jumpPort.error!);

    final authType = _parseAuthType(args, 'authType', 'password');
    if (authType.error != null) return ToolResult.failure(authType.error!);
    final jumpAuthType = _parseAuthType(args, 'jumpAuthType', '');
    if (jumpAuthType.error != null) {
      return ToolResult.failure(jumpAuthType.error!);
    }

    // 跳板机的地址与用户必须成对出现：只填一个的草案在编辑页仍是残缺的，
    // 而且用户会误以为"跳板机已配好"。
    if (jumpHost.isNotEmpty && jumpUsername.isEmpty) {
      return ToolResult.failure('已给 jumpHost 但缺少 jumpUsername，跳板机需要地址与用户成对提供');
    }
    if (jumpUsername.isNotEmpty && jumpHost.isEmpty) {
      return ToolResult.failure('已给 jumpUsername 但缺少 jumpHost，跳板机需要地址与用户成对提供');
    }

    final now = DateTime.now();
    final draft = HostDraft(
      id: 'draft-${now.microsecondsSinceEpoch}-${_randSuffix()}',
      name: name,
      host: host,
      port: port.value!,
      username: username,
      authType: authType.value!,
      groupName: group.isEmpty ? null : group,
      jumpHost: jumpHost.isEmpty ? null : jumpHost,
      jumpPort: jumpPort.value!,
      jumpUsername: jumpUsername.isEmpty ? null : jumpUsername,
      jumpAuthType:
          (jumpAuthType.value?.isEmpty ?? true) ? null : jumpAuthType.value,
      roleHint: role.isEmpty ? null : role,
      notes: notes.isEmpty ? null : notes,
      rationale: rationale,
      // 只关联任务；对话 id 由引擎/UI 侧补，工具里写会与"当前活跃会话"
      // 抢同一份状态（多 host 场景下很容易写错会话，见 AGENTS.md R3）。
      sourceTaskId: taskId,
      status: HostDraftStatus.pending,
      createdAt: now,
    );

    onProgress?.call('生成连接草案 ${draft.name}（${draft.host}:${draft.port}）...');
    try {
      await HostDraftsDao.upsert(draft);
    } catch (e) {
      // 持久化失败必须带上下文报出来，不能静默：用户看不到卡片就会
      // 以为"AI 说生成了"而实际上什么都没有（AGENTS.md R8）。
      return ToolResult.failure(
        '连接草案写入本地草案表失败（draftId=${draft.id}, host=${draft.host}）：$e',
      );
    }

    final buf = StringBuffer();
    buf.writeln('## 连接草案');
    buf.writeln('- 名称: ${draft.name}');
    buf.writeln('- 地址: ${draft.host}:${draft.port}');
    buf.writeln('- 用户: ${draft.username}');
    buf.writeln('- 认证方式: ${draft.authType}（凭据需用户在本机输入）');
    if (draft.groupName != null) buf.writeln('- 分组: ${draft.groupName}');
    if (draft.jumpHost != null) {
      buf.writeln(
          '- 跳板机: ${draft.jumpUsername}@${draft.jumpHost}:${draft.jumpPort}'
          '${draft.jumpAuthType == null ? '' : '（${draft.jumpAuthType}）'}');
    }
    if (draft.roleHint != null) buf.writeln('- 角色提示: ${draft.roleHint}');
    if (draft.notes != null) buf.writeln('- 说明: ${draft.notes}');
    buf.writeln('- 依据: ${draft.rationale}');
    buf.writeln('');
    buf.writeln('已生成连接草案，请用户在连接草案卡片上确认后填写凭据。'
        '本工具不会、也无法写入任何密码或私钥。');
    buf.writeln('');
    buf.writeln('草案 id: ${draft.id}');
    return ToolResult.success(buf.toString().trimRight());
  }
}

/// 把"这台机器上有什么、谁在用、最近改了什么"合成一份回答。
class HostInventoryTool extends AgentTool {
  @override
  String get name => 'host_inventory';

  @override
  String get description => '汇总一台机器的身份信息：连接配置、持久化画像、沉淀记忆、最近变更记录，'
      '（可选）全部已知主机清单。用于回答"这台机器是干嘛的"、"谁在用"、"最近动过什么"。'
      '纯只读，不发任何命令。需要更细的结构化数据时改用 host_profile / change_history。';

  @override
  String get paramSpec => '''
- hostId: 可选，默认当前连接主机（本地终端为 local）
- include: 可选，逗号分隔：profile,memory,changes,hosts（默认 profile,memory,changes）''';

  @override
  ToolKind get kind => ToolKind.read;

  @override
  ToolCapabilities get capabilities => const ToolCapabilities(
        blocksInReadOnly: false,
        requiresConfirm: false,
        recordsChange: false,
        reversibility: Reversibility.none,
      );

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'hostId': {
            'type': 'string',
            'description': '主机 id，默认当前连接主机（本地为 local）',
          },
          'include': {
            'type': 'string',
            'description': '逗号分隔的段落：profile,memory,changes,hosts；'
                '默认 profile,memory,changes',
          },
        },
        'additionalProperties': false,
      };

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    final currentHostId = executorHostId(executor);
    final hostId = args.getString('hostId').trim().isEmpty
        ? currentHostId
        : args.getString('hostId').trim();

    final includeRaw = args.getString('include').trim();
    final sections = includeRaw.isEmpty
        ? const {'profile', 'memory', 'changes'}
        : includeRaw
            .split(RegExp(r'[,，]'))
            .map((e) => e.trim().toLowerCase())
            .where((e) => e.isNotEmpty)
            .toSet();
    // all / full = 全程 inventory：四段全出，含主机清单。
    // 单独给一个词而不是要求模型列全四个名字：模型漏写一个的代价是
    // 它以为拿到了完整视图，实际少一段（静默缺失比报错更危险）。
    final allSections = sections.contains('all') || sections.contains('full');
    bool want(String s) => allSections || sections.contains(s);

    // 未识别的段名不能静默丢弃：模型写 "includes: memory,changes" 这类
    // 拼写错误时会以为拿到了两段，实际只拿到默认段，回答就少了一半依据。
    const knownSections = {
      'profile',
      'memory',
      'changes',
      'hosts',
      'all',
      'full'
    };
    final unknownSections =
        sections.where((s) => !knownSections.contains(s)).toList()..sort();

    onProgress?.call('汇总主机认知 $hostId ...');

    final buf = StringBuffer();

    // ── 主机：连接配置（不含任何凭据字段）
    final config = HostsDao.getCachedById(hostId);
    buf.writeln('## 主机');
    if (config == null) {
      if (hostId == 'local') {
        buf.writeln('- 本机终端会话（local），未在主机列表中登记');
      } else {
        buf.writeln('- 未找到主机 $hostId 的连接配置（可能已被删除）');
      }
    } else {
      buf.writeln('- 名称: ${config.name}（${config.id}）');
      buf.writeln('- 地址: ${config.host}:${config.port}');
      buf.writeln('- 用户: ${config.username}');
      buf.writeln('- 认证方式: ${config.authType}');
      buf.writeln('- 分组: ${config.group}');
      if (config.hasJumpHost) {
        buf.writeln(
            '- 跳板机: ${config.jumpUsername ?? '?'}@${config.jumpHost}:${config.jumpPort}');
      }
      if (config.lastConnectedAt != null) {
        buf.writeln('- 最近连接: ${_fmtTime(config.lastConnectedAt!)}'
            '${config.lastStatus == null ? '' : '（${config.lastStatus}）'}');
      }
    }

    // ── 画像：同步读缓存，不触发采集（采集是 host_profile refresh 的职责，
    //    这里若现采会在"只想看看"的提问上开一次远程命令，属于意外副作用）。
    if (want('profile')) {
      final profile = HostProfilesDao.getCached(hostId);
      if (profile != null) {
        var summary = profile.buildPromptSummary();
        if (summary.length > _profileCharCap) {
          summary = '${summary.substring(0, _profileCharCap)}…';
        }
        buf.writeln('');
        buf.writeln('## 画像');
        buf.writeln(summary);
      }
    }

    // ── 记忆：host + 分组 + global 三作用域合并后按 score 降序取前 N 条
    if (want('memory')) {
      final candidates = HostMemoriesDao.candidatesForHost(
        hostId: hostId,
        group: config?.group,
      );
      final now = DateTime.now();
      final ranked = candidates.toList()
        ..sort((a, b) {
          final diff = HostMemoryRules.score(b, now).compareTo(
            HostMemoryRules.score(a, now),
          );
          if (diff != 0) return diff;
          // 同分用更新时间保证顺序稳定，避免同一份数据两次调用输出不同
          return b.updatedAt.compareTo(a.updatedAt);
        });
      final top = ranked.take(_memoryLineCap).toList(growable: false);
      buf.writeln('');
      buf.writeln('## 记忆');
      if (top.isEmpty) {
        buf.writeln('暂无沉淀记忆');
      } else {
        for (final HostMemory m in top) {
          buf.writeln(_memoryLine(m));
        }
      }
    }

    // ── 最近变更：取该主机最近 N 条台账
    if (want('changes')) {
      final changes = ChangeRecordsDao.getCachedByHost(
        hostId,
        limit: _changeLineCap,
      );
      if (changes.isNotEmpty) {
        buf.writeln('');
        buf.writeln('## 最近变更');
        for (final r in changes) {
          final cmd = _oneLine(r.command, _changeCommandCap);
          buf.writeln(
              '- ${_fmtTime(r.timestamp)} ${r.success ? '成功' : '失败'} | $cmd');
        }
      }
    }

    // ── 已知主机：默认不展开。它是"整个主机列表"，与"这台机器是干嘛的"
    //    无关，默认输出会把回答的重点冲散。
    if (want('hosts')) {
      final hosts = HostsDao.cached;
      buf.writeln('');
      buf.writeln('## 已知主机');
      if (hosts.isEmpty) {
        buf.writeln('（主机列表为空）');
      } else {
        for (final h in hosts) {
          // 只有当前 executor 的连接状态是已知的；其它主机的真实状态
          // 拿不到，就不能谎报。如实写"未在本会话连接"。
          final status = h.id == currentHostId
              ? (executor.isConnected ? '当前会话已连接' : '当前会话未连接')
              : '未在本会话连接';
          buf.writeln(
              '- ${h.id} (${h.name}, ${h.host}:${h.port}, 分组 ${h.group}): $status');
        }
      }
    }

    var text = buf.toString().trimRight();
    if (unknownSections.isNotEmpty) {
      text = '$text\n\n（include 中有未识别的段：${unknownSections.join(', ')}；'
          '可用 profile / memory / changes / hosts / all）';
    }
    if (text.length > _inventoryCharCap) {
      text = '${text.substring(0, _inventoryCharCap)}\n'
          '… 已截断，可用更具体的工具分段查询（host_profile / change_history / memory 相关工具）';
    }
    return ToolResult.success(text);
  }
}

/// 注册连接草案与主机认知工具。
void registerHostDraftTools(AgentToolRegistry registry) {
  registry.register(HostDraftTool());
  registry.register(HostInventoryTool());
}

// ────────────────────────────────────────────────────────────
// 内部 helper
// ────────────────────────────────────────────────────────────

/// 当前执行器对应的 hostId（SSH 用配置 id，本地统一 local）。
///
/// 与 agent_tool.dart 的同名私有函数保持同一口径：本文件独立实现一份是为了
/// 不把另一个文件的私有符号导出（该函数以 `_` 开头，跨文件不可见）。
/// 4 位 base36 随机后缀（见 [_draftSuffixLen] 的依据）。
String _randSuffix() {
  const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
  final r = Random();
  return List.generate(_draftSuffixLen, (_) => chars[r.nextInt(chars.length)])
      .join();
}

/// 端口解析结果：成功时 [value] 非空，失败时 [error] 非空。
class _PortParse {
  final int? value;
  final String? error;
  const _PortParse.ok(this.value) : error = null;
  const _PortParse.fail(this.error) : value = null;
}

/// 解析端口参数：缺失取 [fallback]；给了就必须是 1..65535 的整数。
///
/// 不用 [ToolArgs.getInt] 直接取值：它把无法解析的文本静默变成默认值，
/// 于是 `port: 2222/tcp` 会悄悄变成 22 —— 用户点开编辑页才发现端口错了。
_PortParse _parsePort(ToolArgs args, String key, int fallback) {
  final raw = args.getString(key).trim();
  if (raw.isEmpty) return _PortParse.ok(fallback);
  final parsed = int.tryParse(raw);
  if (parsed == null) {
    return _PortParse.fail('$key 必须是整数: "$raw"');
  }
  if (parsed < 1 || parsed > 65535) {
    return _PortParse.fail('$key 超出范围（1-65535）: $parsed');
  }
  return _PortParse.ok(parsed);
}

/// 认证方式解析：缺失取 [fallback]；给了就必须落在 [_authTypes] 内。
class _AuthParse {
  final String? value;
  final String? error;
  const _AuthParse.ok(this.value) : error = null;
  const _AuthParse.fail(this.error) : value = null;
}

_AuthParse _parseAuthType(ToolArgs args, String key, String fallback) {
  final raw = args.getString(key).trim();
  if (raw.isEmpty) return _AuthParse.ok(fallback);
  if (!_authTypes.contains(raw)) {
    return _AuthParse.fail('$key 只支持 password / privateKey，收到: "$raw"');
  }
  return _AuthParse.ok(raw);
}

/// 记忆渲染行 —— 与 [HostMemoryRules] 的注入行格式保持一致，
/// 让模型在 inventory 与 system prompt 里看到同一种形状。
String _memoryLine(HostMemory m) => '- [${m.kind.name}] ${m.content}';

/// 单行化 + 截断（命令里常有换行，直接输出会把一条变更撑成多行）。
String _oneLine(String text, int cap) {
  final one = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return one.length <= cap ? one : '${one.substring(0, cap)}…';
}

/// `MM-dd HH:mm` 形式的时间戳。
///
/// 不引 intl：这里只需要"能排序、能看出新旧"的紧凑形状，且台账时间
/// 永远在同一台机器上显示，不需要本地化月份名。
String _fmtTime(DateTime t) {
  String two(int v) => v < 10 ? '0$v' : '$v';
  return '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}
