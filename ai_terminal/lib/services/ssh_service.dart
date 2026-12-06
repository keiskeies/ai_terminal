import 'dart:async';
import 'dart:convert';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import '../models/host_config.dart';
import '../core/ssh_algorithms.dart';
import '../core/ui_text.dart';
import '../utils/command_markers.dart';
import '../utils/connection_banner.dart';
import '../utils/exit_marker_scanner.dart';
import '../utils/output_processor.dart';
import '../utils/shell_quote.dart';
import '../utils/shell_syntax.dart';
import '../utils/tail_text_buffer.dart';
import '../utils/terminal_charset.dart';
import 'command_executor.dart';
import 'pty_execution_coordinator.dart';
import 'pty_output_detector.dart';
import 'session_log_service.dart';
import 'ssh_keepalive_socket.dart';
import 'update_check_service.dart' show normalizeVersion;
import '../core/l10n_holder.dart';
import '../core/security/ssh_client_security.dart';
import '../core/security/ssh_host_key_policy.dart';
import '../core/security/ssh_host_key_verifier.dart';

/// SSH 连接状态
enum SSHConnectionState {
  disconnected,
  connecting,
  connected,
  error,
}

/// SSH 默认命令解释器。由实际 exec 探测结果判定，不能只看操作系统。
enum RemoteShellKind { posix, cmd, powerShell }

/// 横幅标题里的产品名，与 `appTitle` 文案保持一致（不随语言变化）。
const String kAppName = 'AI Terminal';

/// 把建连期暂存的远端登录输出整理成可以补发的文本。
///
/// 只取到第一个转义序列为止：MOTD 与 Last login 是纯文本（真机实测是一块 449 字节的
/// 裸块），bash 随后打的 bracketed-paste 开关、OSC 标题和彩色提示符都从 ESC 起头，那一
/// 段已被 init 的清屏清掉，重放反而会把旧标题与旧提示符画回屏幕。
///
/// 行尾统一成 CRLF：真 motd 把裸 `\n`、`\r\n` 和结尾的悬挂 `\r` 混在一起用，而裸 `\n`
/// 只下移一行不回列首，直接补发会让整块斜成阶梯（横幅踩过同一个坑）。一串 CR 加可选
/// 换行算一个行尾 —— 真机那个 `\r\r\n` 是多出来的回车，不是空行。
///
/// 末尾没有换行收尾的悬挂文本如果是提示符，一并丢掉：无色 PS1（`\u@\h:\w\$ `）整段是
/// 纯文本，ESC 那道闸拦不住，留着就和补发之后交回的那个提示符重复一遍。
String normalizeLoginPrelude(String raw) {
  final esc = raw.indexOf('\x1b');
  final head = esc < 0 ? raw : raw.substring(0, esc);
  final dangling = RegExp(r'[^\r\n]*$').stringMatch(head) ?? '';
  final kept = dangling.isEmpty || _looksLikeShellPrompt(dangling)
      ? head.substring(0, head.length - dangling.length)
      : head;
  return kept
      .replaceAll(RegExp(r'\r+\n|\r|\n'), '\r\n')
      .trim();
}

/// 悬挂末行像不像 shell 提示符：只看末字符是不是 `$` / `#` / `>`。
/// 能取到的内容本就少，误判的代价是少一行（补发之后照样交回提示符，画面照常可用），
/// 而原样重放的代价是把旧提示符画在屏幕上、和用户正在用的那个叠成两行。
bool _looksLikeShellPrompt(String tail) {
  final t = tail.trimRight();
  return t.isNotEmpty && (t.endsWith(r'$') || t.endsWith('#') || t.endsWith('>'));
}

/// SSH 连接错误
class SSHConnectionError implements Exception {
  final String message;
  SSHConnectionError(this.message);

  @override
  String toString() => message;
}

/// SSH 服务
class SSHService implements CommandExecutor {
  final HostConfig config;
  final StreamController<String> outputController =
      StreamController<String>.broadcast();

  /// 对外输出通道：内部事件源 [outputController] 的转发 + 补发。
  ///
  /// `outputController` 是 broadcast，没有监听者时 `add()` 直接丢弃。而建连期间
  /// 的登录横幅、远端 MOTD、失败提示都在这一步写出，标签页的转接要等
  /// `SSHConnectionPool.acquire()` 返回之后才挂上，于是这一段永远到不了终端
  /// ——用户看到的是连上却一片空白。这里把还没人听的那段缓存下来，等第一个
  /// 外部监听者出现时补发，顺序不变。
  ///
  /// 只缓存建连这一小段（见 [_externalPendingCapChars]），不是通用重放缓冲区。
  late final StreamController<String> _externalOutput =
      StreamController<String>.broadcast(onListen: _attachExternalForward);
  final List<String> _externalPending = [];
  int _externalPendingLength = 0;
  bool _externalForwardAttached = false;
  StreamSubscription<String>? _externalForwardSub;
  static const int _externalPendingCapChars = 32000;

  SSHSession? _session;
  SSHClient? _client;
  SSHSocket? _socket;
  bool _isConnected = false;
  String _osInfo = '';

  /// 非主动断开（掉线）时回调一次，供上层标记 lost / 触发自动重连。
  /// 主动 disconnect() 不触发。connect() 时重置去重标记。
  VoidCallback? onDisconnected;
  bool _intentionalDisconnect = false;
  bool _dropNotified = false;
  // 连接池的 release/forceDisconnect/dispose 都可能走到 dispose()，
  // 幂等守卫避免重复断开向已关闭的 outputController 写数据。
  bool _disposed = false;
  // M2: _handleDrop 会 complete 所有等待者且不写原因，异常完成分支据此
  // 把「服务级掉线」归类 disconnected，AI 才能收到明确的「该重连」信号
  bool _droppedWhileWaiting = false;
  // M4: Windows OpenSSH 的默认 shell 可能是 cmd 或 PowerShell。
  // 必须通过实际命令上下文探测；uname/ver 只能识别操作系统，不能识别解释器。
  RemoteShellKind _remoteShellKind = RemoteShellKind.posix;
  final PtyExecutionMutex _executionMutex = PtyExecutionMutex();
  final List<StreamSubscription<dynamic>> _sessionSubscriptions = [];
  int _connectionGeneration = 0;
  bool _connecting = false;

  // 跳板机相关
  SSHClient? _jumpClient;
  SSHSocket? _jumpSocket;

  // 唯一标记计数器，用于检测命令完成
  int _markerSeq = 0;

  // pending 的 doneCompleter 集合，disconnect 时全部 complete 避免挂起
  // 用 Set 而非单字段，支持并发执行的 executeAndWait / writeFileViaPty 各自注册
  // 自己的等待者，互不覆盖。当前 Agent 模型为串行，但 disconnect 时仍可能有
  // 多个未完成的等待者（如 writeFileViaPty 触发了 executeAndWait 预检）。
  final Set<Completer<void>> _pendingDoneCompleters = {};

  /// 空闲链路保活定时器：连接**没有命令在跑**时也定期验一次活。
  Timer? _idleProbeTimer;

  /// 空闲探测连续失败次数。
  int _idleProbeFailures = 0;

  bool _idleProbeInFlight = false;

  /// 空闲保活心跳节流：探测成功本身无输出，需要一条正面证据说明"探过且活着"。
  DateTime? _idleProbeAliveLoggedAt;

  /// 本条连接上空闲探测存活的累计次数，随每次建连重置。
  int _idleProbeAliveCount = 0;

  SSHService(this.config);

  @override
  bool get isConnected => _isConnected;

  /// 测试专用：不建立真实 SSH 会话即可注入连接状态。
  /// `_session == null` 时 `_writeText` 为空操作，测试通过 [outputController]
  /// 注入输出来驱动 executeAndWait 的求值循环。
  @visibleForTesting
  set isConnectedForTesting(bool value) => _isConnected = value;

  @visibleForTesting
  set sessionForTesting(SSHSession? value) => _session = value;

  @visibleForTesting
  bool get isConnectingForTesting => _connecting;

  @visibleForTesting
  int get pendingExecutionCountForTesting => _pendingDoneCompleters.length;

  /// 建连流程测试闸门：在发起网络连接前暂停，用于确定性触发 disconnect/重连竞态。
  @visibleForTesting
  Future<void> Function()? connectGateForTesting;

  @visibleForTesting
  set remoteShellKindForTesting(RemoteShellKind value) =>
      _remoteShellKind = value;

  @visibleForTesting
  RemoteShellKind get remoteShellKindForTesting => _remoteShellKind;

  String get osInfo => _osInfo;

  /// 最近一次生效的 pty 尺寸。断线重连新建 SSHService，页面不在场时横幅宽度只能
  /// 从上一条连接继承，否则窄屏终端会撑出 80 列的框。
  int get ptyColumns => _ptyColumns;
  int get ptyRows => _ptyRows;

  /// 见 [_bannerRenderer]。null 表示当前屏幕上没有本服务打过的横幅（尚未建连或
  /// 横幅未落到当前这块屏），页面此时什么都不该重画。
  String Function(int columns)? get bannerRenderer => _bannerRenderer;

  int _ptyColumns = 80;
  int _ptyRows = 24;

  /// 屏幕上那块横幅的重绘回调，按打它时的那份输入固定下来。
  ///
  /// 建连时只握有当时的列数，分屏把屏切窄后块不会跟着变。这里存住「同样的内容 +
  /// 任意列数」这个函数，页面在 onResize 里用新列数重画一遍。存函数而不是存字符串：
  /// 取值（osInfo / shellKind / serverVersion）在打横幅那一刻就定死了，重绘要的正是
  /// 「同一条连接的同一块横幅」，不是重新探测一遍。
  String Function(int columns)? _bannerRenderer;

  /// 对外输出流：给终端标签页 / pane 用，见 [_externalOutput]。
  ///
  /// 内部消费者（清屏等待、executeAndWait / verifyShellReady 的 marker 检测）刻意
  /// 直接读 `outputController.stream`：它们必须只看到自己发出去的那条命令的回应，
  /// 而且不能吃到建连阶段的补发。
  @override
  Stream<String> get output => _externalOutput.stream;

  /// 首个外部监听者挂上后接通 `outputController → _externalOutput` 并补发缓存。
  ///
  /// 走 `onListen`（broadcast 控制器在监听者**注册之后**才回调，见
  /// `_BroadcastStreamController._subscribe`）：先补发再注册的话缓存片段依然会被
  /// 丢掉。补发与转发都往同一个控制器 add，add 顺序即送达顺序。
  void _attachExternalForward() {
    if (_externalForwardAttached) return; // 全部取消后重新订阅时不重复补发
    _externalForwardAttached = true;
    final buffered = List<String>.of(_externalPending);
    _externalPending.clear();
    _externalPendingLength = 0;
    for (final chunk in buffered) {
      if (!_externalOutput.isClosed) _externalOutput.add(chunk);
    }
    if (outputController.isClosed) {
      if (!_externalOutput.isClosed) _externalOutput.close();
      return;
    }
    _externalForwardSub = outputController.stream.listen(
      (data) {
        if (!_externalOutput.isClosed) _externalOutput.add(data);
      },
      onDone: () {
        if (!_externalOutput.isClosed) _externalOutput.close();
      },
    );
  }

  /// 建连阶段的输出先存这里，等第一个外部监听者来了再补发。
  ///
  /// 只在"还没人订阅过"这一窗口内累积，且到量就停（横幅在最前面，宁可丢后头
  /// 的 shell 回显也不能无上限）。正常路径这条窗口就是 connect() 那几百毫秒。
  void _bufferForExternal(String data) {
    if (_externalForwardAttached) return;
    if (_externalPendingLength >= _externalPendingCapChars) return;
    _externalPending.add(data);
    _externalPendingLength += data.length;
  }

  /// 暴露内部 SSHClient（只读），供 SFTP 等子工具复用连接
  /// 调用方不得 close 此 client，生命周期由 SSHService 管理
  SSHClient? get client => _client;

  /// 建连期远端登录输出（PAM MOTD、`Last login:`）的暂存缓冲。
  ///
  /// 非 null 时，shell stdout 的块先进这里而不是落屏。远端在 bash 起来之前就把
  /// 这段文字推到 pty 上，而我们随后写入的初始化串末尾带清屏 —— 直接落屏等于
  /// 自己把远端登录信息擦掉。写入 init 前置 null，此后的回显照常落屏；null 也
  /// 表示不在建连窗口内。
  StringBuffer? _loginPrelude;

  /// 暂存上限。远端登录信息几百字节，留足余量；到顶改为直接落屏，
  /// 绝不让一段异常冗长的 MOTD 把后面的正常输出也扣住。
  static const int _loginPreludeCapChars = 8192;

  /// 暂存窗口的兜底收口时长。窗口本身由「远端打出转义序列」事件收口（见 connect()
  /// 里的 preludeSeen），这个时长只是等不到那一幕时的退路，不是估 MOTD 打完的时间。
  /// 收口之后回传的 init 回显照常落屏并被清屏抹掉 —— 早收比晚收安全。
  static const Duration _loginPreludeWait = Duration(milliseconds: 300);

  /// 建连超时。此前 `config.timeout` 只存不用（建连恒 15 s），
  /// 用户的「连接超时」设置完全无效；范围与 UI 滑杆一致（10–120 s）。
  static Duration connectTimeoutFor(HostConfig cfg) =>
      Duration(seconds: cfg.timeout.clamp(10, 120).toInt());

  Duration get _connectTimeout => connectTimeoutFor(config);

  /// 连接建立后写进 PTY 的初始化串。
  ///
  /// 关分页器：PTY 下的 journalctl/systemctl/git/man 默认调 less，命令停在
  /// `(END)` 等按键，退出码 marker 永远不会执行。
  ///
  /// TMOUT 是等保基线里常见的空闲自动登出（常见 300 s，且常设成 readonly）。
  /// 一旦生效，Agent 等待期内 shell 自己退出，marker 永远不出现，
  /// 用户看到的是"莫名断线"。先置 0 再 unset：只有一种生效即可。
  /// 两段都要能真正抑制报错：裸赋值 `TMOUT=0 2>/dev/null` 的那个
  /// `2>/dev/null` 对 "readonly variable" 这条 shell 级报错无效（bash/dash 实测），
  /// 报错会照常打在用户终端上；`export TMOUT=0 2>/dev/null` 才咽得掉。
  /// 仅 POSIX：cmd/PowerShell 没有这套语法（R6 按 shell 分支）。
  /// 已知遗留：alias/LS_COLORS 两段仍是 POSIX 专属，cmd 远端会回显报错；
  /// 修改需要在真实 Windows SSH 目标上验证，不在本次范围内。
  @visibleForTesting
  static String initCommandsFor({required bool remoteIsWindowsCmd}) {
    if (remoteIsWindowsCmd)
      return ''; // cmd/PowerShell 不接收 POSIX export/alias 初始化。
    return 'export PAGER=cat SYSTEMD_PAGER=cat GIT_PAGER=cat MANPAGER=cat;'
        'export LS_COLORS="rs=0:di=01;34:ln=01;36:mh=00:pi=40;33:so=01;35:do=01;35:bd=40;33;01:cd=40;33;01:or=40;31;01:mi=00:su=37;41:sg=30;43:ca=30;41:tw=30;42:ow=34;42:st=37;44:ex=01;32";'
        'alias ls="ls --color=auto" 2>/dev/null;'
        'alias ll="ls -la --color=auto" 2>/dev/null;'
        'alias grep="grep --color=auto" 2>/dev/null;'
        '${remoteIsWindowsCmd ? '' : 'export TMOUT=0 2>/dev/null;unset TMOUT 2>/dev/null;'}'
        // 用 ANSI 清屏，避免最小化容器没有 clear 命令时打印
        // "clear: command not found" 并把初始化命令留在屏幕上
        'printf \'\\033[2J\\033[H\'\n';
  }

  /// 连接成功后打在终端里的信息横幅，版式对齐 MobaXterm 的登录提示。
  ///
  /// 只写真正拿得到的事实：dartssh2 不暴露协商到的加密算法与 KEX，压缩方式在
  /// 实现里恒为 `none`，X11 转发从未申请 —— 所以这两行是固定结论，不是探测结果。
  /// 标签一律 ASCII 并按最长标签对齐：终端按显示宽度推进光标，混进中文就得靠
  /// [ConnectionBanner] 的宽度表才能对齐，纯 ASCII 时框线与冒号列都天然对齐。
  @visibleForTesting
  static String bannerFor({
    required HostConfig config,
    required String appVersion,
    required String osInfo,
    required RemoteShellKind shellKind,
    String? serverVersion,
    int columns = 80,
  }) {
    final auth = config.isKeyAuth
        ? 'private key'
        : config.isPasswordAuth
            ? 'password'
            : config.authType;
    final rows = <BannerRow>[
      BannerRow('Direct SSH', ok: !config.hasJumpHost),
      if (serverVersion != null && serverVersion.isNotEmpty)
        BannerRow('Server', value: serverVersion),
      if (osInfo.isNotEmpty) BannerRow('OS', value: osInfo),
      BannerRow('Shell', value: _shellLabel(shellKind)),
      BannerRow('Auth', value: auth),
      BannerRow('PTY', value: 'xterm-256color / ${config.encoding}'),
      if (config.hasJumpHost) BannerRow('Jump host', ok: true,
          value: config.jumpHost!),
      BannerRow('SSH compression', ok: false),
      BannerRow('X11-forwarding', ok: false),
    ];
    final labelWidth =
        rows.map((r) => r.label.length).fold(0, (a, b) => a > b ? a : b);
    return ConnectionBanner.build(
      columns: columns,
      title: [
        appVersion.isEmpty ? kAppName : '$kAppName v$appVersion',
        config.name,
      ],
      session: 'SSH session to ${config.username}@${config.host}:${config.port}',
      rows: [
        for (final r in rows)
          BannerRow(r.label.padRight(labelWidth), value: r.value, ok: r.ok),
      ],
    );
  }

  static String _shellLabel(RemoteShellKind kind) => switch (kind) {
        RemoteShellKind.posix => 'POSIX shell',
        RemoteShellKind.cmd => 'cmd.exe',
        RemoteShellKind.powerShell => 'PowerShell',
      };

  /// 从实际命令输出识别默认解释器。OS 为 Windows 并不代表默认 shell 是 cmd：
  /// OpenSSH 可配置 PowerShell；反之 Git Bash/MSYS 可能运行在 Windows 上。
  @visibleForTesting
  static RemoteShellKind remoteShellFromProbe({
    required String cmdOutput,
    required String powerShellOutput,
  }) {
    final cmdValue = RegExp(r'__AI_CMD__([^\r\n]*)')
            .firstMatch(cmdOutput)
            ?.group(1)
            ?.trim() ??
        '';
    if (cmdValue.isNotEmpty && !cmdValue.contains('%COMSPEC%')) {
      return RemoteShellKind.cmd;
    }
    if (RegExp(r'__AI_PS__\d+').hasMatch(powerShellOutput)) {
      return RemoteShellKind.powerShell;
    }
    return RemoteShellKind.posix;
  }

  SSHConnectionState get state => _isConnected
      ? SSHConnectionState.connected
      : SSHConnectionState.disconnected;

  Future<void> connect({
    String? password,
    String? privateKeyContent,
    String? passphrase,
    HostConfig? jumpHostConfig,
    String? jumpPassword,
    String? jumpPrivateKeyContent,
    int? columns,
    int? rows,
  }) async {
    if (_disposed) throw StateError('SSHService 已释放');
    if (_isConnected || _connecting) return;
    _connecting = true;
    final generation = ++_connectionGeneration;
    _intentionalDisconnect = false;
    _dropNotified = false;
    _osInfo = '';
    _remoteShellKind = RemoteShellKind.posix;
    // 上一条连接的横幅随之作废：新连接会清屏重打，届时再登记新的重绘回调。
    _bannerRenderer = null;
    // pty 直接按视图实测列数起手，shell 的第一条提示符与横幅才不会按 80 列打
    // （与本地终端 connectLocalTab 同一处理）。读不到实测值时退回 80×24。
    final ptyColumns = columns == null || columns < 2 ? _ptyColumns : columns;
    final ptyRows = rows == null || rows < 1 ? _ptyRows : rows;
    _ptyColumns = ptyColumns;
    _ptyRows = ptyRows;
    SSHSocket? ownedJumpSocket;
    SSHSocket? ownedSocket;
    SSHClient? ownedJumpClient;
    SSHClient? ownedClient;
    SSHSession? ownedSession;
    void closeOwnedResources() {
      // 关闭本次 connect 创建的全部资源；即使已登记到字段，也不能泄漏。
      // 清字段前校验身份，避免误清较新连接。
      try {
        ownedSession?.close();
      } catch (e) {
        debugPrint('[SSHService] 关闭过期建连 session 失败: $e');
      }
      try {
        ownedSocket?.destroy();
      } catch (e) {
        debugPrint('[SSHService] 销毁过期建连 socket 失败: $e');
      }
      try {
        ownedJumpSocket?.destroy();
      } catch (e) {
        debugPrint('[SSHService] 销毁过期跳板 socket 失败: $e');
      }
      if (identical(_session, ownedSession)) _session = null;
      if (identical(_socket, ownedSocket)) _socket = null;
      if (identical(_client, ownedClient)) _client = null;
      if (identical(_jumpSocket, ownedJumpSocket)) _jumpSocket = null;
      if (identical(_jumpClient, ownedJumpClient)) _jumpClient = null;
      final staleClient = ownedClient;
      if (staleClient != null) SshClientSecurity.clearVerified(staleClient);
      ownedSession = null;
      ownedSocket = null;
      ownedClient = null;
      ownedJumpSocket = null;
      ownedJumpClient = null;
    }

    void checkCurrent() {
      if (_disposed || generation != _connectionGeneration) {
        closeOwnedResources();
        throw StateError('SSH 连接已取消或已被新连接替代');
      }
    }

    try {
      // 连接过程的提示直接进终端输出流，是用户能看到的文案，必须过 UiText。
      _addOutput('${L10n.str.ut_ed6128ba80(config.host, config.port)}\n');
      final gate = connectGateForTesting;
      if (gate != null) {
        await gate();
        checkCurrent();
      }

      // 如果配置了跳板机
      if (jumpHostConfig != null) {
        _addOutput('${L10n.str.ut_2574cd27d5(jumpHostConfig.host)}\n');

        // 1. 先连接跳板机（用跳板机自己的超时配置）
        ownedJumpSocket = await KeepaliveSSHSocket.connect(
          jumpHostConfig.host,
          jumpHostConfig.port,
          timeout: connectTimeoutFor(jumpHostConfig),
        );
        checkCurrent();
        _jumpSocket = ownedJumpSocket;
        ownedJumpClient = SSHClient(
          _jumpSocket!,
          username: jumpHostConfig.username,
          onPasswordRequest: () => jumpPassword ?? '',
          onVerifyHostKey: (keyType, fingerprint) async {
            checkCurrent();
            final verified = await SshClientSecurity.verifier.verify(
              alias: SshHostKeyPolicy.alias(
                  jumpHostConfig.host, jumpHostConfig.port),
              routeKey: SshHostKeyPolicy.jumpRoute(
                username: jumpHostConfig.username,
                host: jumpHostConfig.host,
                port: jumpHostConfig.port,
              ),
              routeLabel: '${jumpHostConfig.host}:${jumpHostConfig.port}',
              keyType: keyType,
              fingerprint:
                  SshHostKeyPolicy.normalizeFingerprintBytes(fingerprint),
              isJumpHost: true,
            );
            checkCurrent();
            return verified;
          },
          algorithms: kFastSshAlgorithms,
          identities: jumpPrivateKeyContent != null
              ? [...SSHKeyPair.fromPem(jumpPrivateKeyContent)]
              : null,
        );
        _jumpClient = ownedJumpClient;

        // 2. 通过跳板机端口转发到目标
        // await 返回后先校验代际再登记，避免旧请求覆盖较新连接的资源字段。
        ownedSocket = await ownedJumpClient!
            .forwardLocal(
              config.host,
              config.port,
            )
            .timeout(_connectTimeout);
        checkCurrent();
        _socket = ownedSocket;
      } else {
        // 直连（加超时 + TCP keepalive）
        ownedSocket = await KeepaliveSSHSocket.connect(
          config.host,
          config.port,
          timeout: _connectTimeout,
        );
        checkCurrent();
        _socket = ownedSocket;
      }

      ownedClient = SSHClient(
        _socket!,
        username: config.username,
        onPasswordRequest: () => password ?? '',
        onVerifyHostKey: (keyType, fingerprint) async {
          checkCurrent();
          final verified = await SshClientSecurity.verifier.verify(
            alias: SshHostKeyPolicy.alias(config.host, config.port),
            routeKey: SshHostKeyPolicy.directRoute,
            routeLabel: '${config.host}:${config.port}',
            keyType: keyType,
            fingerprint:
                SshHostKeyPolicy.normalizeFingerprintBytes(fingerprint),
            isJumpHost: false,
          );
          checkCurrent();
          return verified;
        },
        algorithms: kFastSshAlgorithms,
        identities: privateKeyContent != null
            ? [
                ...SSHKeyPair.fromPem(privateKeyContent, passphrase),
              ]
            : null,
      );
      _client = ownedClient;
      final client = ownedClient!;

      // 验证失败必须使建连失败，不能吞异常后继续宣告成功。
      // 不能带引号：cmd.exe 的 echo 会原样输出 'OK'（含单引号），
      // 导致 Windows OpenSSH 主机在 shell 类型探测前就被误判为连接失败。
      final echoOutput =
          await _execProbe('echo OK', timeout: _connectTimeout, client: client);
      checkCurrent();
      if (!echoOutput
          .split(RegExp(r'[\r\n]+'))
          .any((line) => line.trim() == 'OK')) {
        throw SSHConnectionError('SSH 连接验证失败：未收到命令响应');
      }
      _addOutput(UiText.t('连接验证通过\n', 'Connection verified\n'));

      try {
        _osInfo = (await _execProbe('uname -s -m',
                timeout: _connectTimeout, client: client))
            .trim();
      } catch (e) {
        checkCurrent();
        debugPrint('[SSHService] 获取系统信息失败: $e');
        _osInfo = 'Unknown';
      }

      // Windows OpenSSH 默认 shell 可能是 cmd 或 PowerShell；探测实际上下文，
      // ver/osInfo 只能识别操作系统，不能决定命令包装语法。
      String verOutput = '';
      try {
        verOutput = await _execProbe('ver',
            timeout: const Duration(seconds: 5), client: client);
      } catch (e) {
        checkCurrent();
        debugPrint('[SSHService] Windows 探测失败: $e');
      }
      final cmdOutput = await _execProbe(
        'echo "__AI_CMD__%COMSPEC%"',
        timeout: const Duration(seconds: 5),
        client: client,
      ).catchError((Object e) {
        checkCurrent();
        debugPrint('[SSHService] cmd 上下文探测失败: $e');
        return '';
      });
      checkCurrent();
      final powerShellOutput = await _execProbe(
        r'Write-Output "__AI_PS__$($PSVersionTable.PSVersion.Major)"',
        timeout: const Duration(seconds: 5),
        client: client,
      ).catchError((Object e) {
        checkCurrent();
        debugPrint('[SSHService] PowerShell 上下文探测失败: $e');
        return '';
      });
      checkCurrent();
      _remoteShellKind = remoteShellFromProbe(
        cmdOutput: cmdOutput,
        powerShellOutput: powerShellOutput,
      );
      if (verOutput.contains('Windows') ||
          _remoteShellKind != RemoteShellKind.posix) {
        _osInfo = 'Windows';
      }
      if (_osInfo == 'Windows' && _remoteShellKind == RemoteShellKind.posix) {
        throw SSHConnectionError(
            '无法识别 Windows OpenSSH 默认 shell（cmd/PowerShell）');
      }

      // 打开 Shell
      ownedSession = await client.shell(
        pty: SSHPtyConfig(
          type: 'xterm-256color',
          width: ptyColumns,
          height: ptyRows,
        ),
      );
      checkCurrent();
      _session = ownedSession;
      final session = ownedSession!;

      // 远端登录信息（PAM MOTD、`Last login:`）在 shell 一开就被推上来，早于任何
      // 本地写入。先攒住不落屏，等横幅打完再补发，否则会被 init 末尾的清屏抹掉。
      _loginPrelude = StringBuffer();
      final preludeSeen = Completer<void>();

      // 流式解码：跨包的半个多字节字符会被 decoder 暂存到下一包，
      // 逐包 utf8.decode 会把中文显示成 �。
      // GBK/BIG5 主机按主机编码解码（terminal_charset），UTF-8 行为不变。
      _sessionSubscriptions.add(
        decodeTerminalOutput(session.stdout.cast<List<int>>(), config.encoding)
            .listen(
          (data) {
            if (generation != _connectionGeneration) return;
            // 建连期远端自己推的文字（PAM MOTD、`Last login:`）在这里到，早于我
            // 们写入的初始化串。init 末尾那条清屏会把它们从屏幕上抹掉，所以先攒
            // 住不落屏，等横幅打完再补发 —— 顺序变成「横幅 → 远端登录信息 → 提示
            // 符」，与 MobaXterm 一致。取回点在 connect() 写 init 之前。
            final prelude = _loginPrelude;
            if (prelude != null) {
              if (prelude.length >= _loginPreludeCapChars) {
                _addOutput(data); // 到顶改为照常落屏，绝不扣住后续正常输出
              } else {
                prelude.write(data);
              }
              // 转义序列 = bash 已接管（bracketed-paste、OSC 标题、彩色提示符都从
              // ESC 起头），登录信息说完了。这比"等一个固定时长"更早也更准：慢链接
              // 上 MOTD 可能迟到，固定 300 ms 会在 MOTD 说完前就把窗口收掉。
              // 窗口取走后监听还挂着（这条订阅活到会话结束），靠 isCompleted 幂等。
              if (data.contains('\x1b') && !preludeSeen.isCompleted) {
                preludeSeen.complete();
              }
              return;
            }
            _addOutput(data);
          },
          onError: (error) {
            if (generation != _connectionGeneration) return;
            _addOutput('\r\n${UiText.t('[错误]', '[error]')} $error\r\n');
            _handleDrop();
          },
          onDone: () {
            if (generation != _connectionGeneration) return;
            _addOutput('\r\n${UiText.t('[连接已关闭]', '[connection closed]')}\r\n');
            _handleDrop();
          },
        ),
      );
      _sessionSubscriptions.add(
        decodeTerminalOutput(session.stderr.cast<List<int>>(), config.encoding)
            .listen(
          (data) {
            if (generation == _connectionGeneration) _addOutput(data);
          },
          onError: (error) {
            if (generation == _connectionGeneration) {
              debugPrint('[SSHService] stderr 解码失败: $error');
            }
          },
        ),
      );

      SshClientSecurity.markVerified(client);
      _isConnected = true;

      // 暂存到此为止：窗口由「远端打出转义序列」收口，兜底 [_loginPreludeWait]。
      // 再往后回传的是我们即将写入的 init 回显，必须照常落屏并被清屏抹掉，否则
      // _awaitInitClearScreen 收不到清屏、要白等满超时，横幅还会抢在清屏之前落笔。
      await preludeSeen.future
          .timeout(_loginPreludeWait, onTimeout: () {});
      checkCurrent();
      final loginPrelude = _loginPrelude;
      _loginPrelude = null;
      final init = initCommandsFor(
        remoteIsWindowsCmd: _remoteShellKind != RemoteShellKind.posix,
      );
      // 版本号与「等清屏回传」并行准备，谁都不许拖住谁。
      final versionFuture = _appVersionForBanner();
      Future<void>? clearScreenArrived;
      if (init.isNotEmpty) {
        // 监听先于写入挂上：清屏回传可能比下一行 await 更早到，事后补听只能
        // 等满超时。清屏由远端执行、回传比本地写入慢一步，横幅抢跑就会被自己
        // 刚发的初始化串抹掉，所以要等它真的回到本地再落笔（最多 1.2 s，
        // 超时退回直接打 —— 建连不能卡在这里）。
        clearScreenArrived = _awaitInitClearScreen();
        await _writeText(init);
        checkCurrent();
      }

      // 刚建好的连接即为"刚刚确认活着"，第一条命令不必再付一次探测 RTT。
      _lastConfirmedAliveAt = DateTime.now();
      _startIdleProbe();

      final appVersion = await versionFuture;
      // 快照：下一次 connect() 会把 _osInfo/_remoteShellKind 重置，重绘必须拿屏幕
      // 上那块横幅当时的取值，否则行数一变就是在改别人的历史。
      final serverVersion = client.remoteVersion;
      final osInfo = _osInfo;
      final shellKind = _remoteShellKind;
      String bannerForColumns(int columns) => bannerFor(
            config: config,
            appVersion: appVersion,
            osInfo: osInfo,
            shellKind: shellKind,
            serverVersion: serverVersion,
            columns: columns,
          );
      final banner = bannerForColumns(ptyColumns);
      _bannerRenderer = bannerForColumns;
      if (clearScreenArrived != null) {
        await clearScreenArrived;
        if (generation != _connectionGeneration) return;
      }
      // 横幅前必须先归零列：清屏后 bash 还会补打一个新提示符，光标停在它后面
      // （如 `cjm@host:~$ ` 的第 15 列）。直接落笔会让顶框跟着提示符右移，框体
      // 内部仍然对齐，但整块相对下面的行歪一整截。
      _addOutput('\r\n$banner');
      // 横幅落定才补发远端登录信息，再把提示符交回用户：放在横幅之后就不会被
      // 自己的清屏吃掉，顺序也对得上直觉（先看到连上了什么，再看到远端说的话）。
      // 这一步之后远端推的东西照常直接落屏。
      if (loginPrelude != null) _emitLoginPrelude(loginPrelude);
      _addOutput('\r\n\$ ');
    } catch (e) {
      // 终端里那行「连接失败」是用户唯一能直接看到的失败原因，必须是真实原因：
      // 主机密钥被拒绝时原始异常已被包成 SSHAuthAbortError（见 unwrapConnectionFailure）。
      final cause = SshClientSecurity.unwrapConnectionFailure(e);
      if (generation == _connectionGeneration) {
        _isConnected = false;
        _intentionalDisconnect = true; // 建连失败不是掉线通知。
        await _closeResources();
        _addOutput('\r\n❌ ${UiText.t('连接失败: ', 'Connection failed: ')}$cause\r\n');
      } else {
        // 过期请求只关闭自己创建的资源，不能重置状态或关闭较新连接。
        closeOwnedResources();
      }
      if (!identical(cause, e) && cause is SshHostKeyVerificationException) {
        throw cause;
      }
      rethrow;
    } finally {
      if (generation == _connectionGeneration) {
        _connecting = false;
        _loginPrelude = null; // 建连结束：失败路径也别把缓冲区留成常驻
      }
    }
  }

  /// 横幅之后补发远端登录信息（PAM MOTD、Last login）。
  void _emitLoginPrelude(StringBuffer prelude) {
    final text = normalizeLoginPrelude(prelude.toString());
    if (text.isEmpty) return;
    _addOutput('\r\n$text');
  }

  void _addOutput(String data) {
    if (outputController.isClosed) return;
    _bufferForExternal(data);
    outputController.add(data);
  }

  /// 横幅标题里的版本号；拿不到就只打产品名，不能让一次版本查询拖住建连。
  Future<String> _appVersionForBanner() async {
    if (versionForBannerOverride != null) return versionForBannerOverride!;
    try {
      final info = await PackageInfo.fromPlatform();
      return normalizeVersion(info.version);
    } catch (e) {
      debugPrint('[SSHService] 读取版本号失败，横幅只打产品名: $e');
      return '';
    }
  }

  /// 测试缝隙：跳过 package_info 插件（纯 Dart 测试环境里拿不到通道回包）。
  @visibleForTesting
  static String? versionForBannerOverride;

  /// 等初始化串里的清屏序列真的回到本地，最长 1.2 s。
  ///
  /// 只认这几个光标复位序列，且要求是远端回传的完整转义序列；超时不算失败，
  /// 调用方照常打横幅（宁可少数场景下横幅被清掉，也不能让建连多等）。
  Future<void> _awaitInitClearScreen({
    Duration timeout = const Duration(milliseconds: 1200),
  }) async {
    final done = Completer<void>();
    StreamSubscription<String>? sub;
    sub = outputController.stream.listen((data) {
      if (!done.isCompleted && _clearScreenPattern.hasMatch(data)) {
        done.complete();
      }
    }, onError: (Object _) {
      if (!done.isCompleted) done.complete();
    }, onDone: () {
      if (!done.isCompleted) done.complete();
    });
    try {
      await done.future.timeout(timeout, onTimeout: () {});
    } finally {
      // cancel() 不会触发 onDone，这里 done.future 已由 timeout 兜底，不会挂住。
      await sub.cancel();
    }
  }

  /// 只认真正的回传清屏序列 ESC[2J：init 那行命令自身的回显里是字面量
  /// `\033[2J`（反斜杠 + 数字），不含 ESC 字节，不会被误判（R8）。
  static final RegExp _clearScreenPattern = RegExp(r'\x1b\[2J');

  /// exec channel 探测：有界 stdout、排空 stderr、所有路径关闭 session。
  Future<String> _execProbe(
    String command, {
    required Duration timeout,
    SSHClient? client,
  }) async {
    final probeClient = client ?? _client;
    if (probeClient == null) throw StateError('SSH client 尚未创建');
    SSHSession? session;
    StreamSubscription<String>? sub;
    final done = Completer<void>();
    final output = TailTextBuffer(64 * 1024);
    final stopwatch = Stopwatch()..start();
    try {
      session = await probeClient.execute(command).timeout(timeout);
      sub = utf8.decoder.bind(session.stdout.cast<List<int>>()).listen(
        output.write,
        onError: (Object e) {
          if (!done.isCompleted) done.completeError(e);
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
      );
      final stderrDone = session.stderr.drain<void>().catchError((_) {});
      final remaining = timeout - stopwatch.elapsed;
      if (remaining <= Duration.zero) throw TimeoutException('SSH 探测超时');
      await Future.wait<void>([done.future, stderrDone]).timeout(remaining);
      return output.toString();
    } finally {
      await sub?.cancel();
      if (!done.isCompleted) done.complete();
      session?.close();
    }
  }

  /// 放弃一个无法验证已恢复的会话。
  ///
  /// [expectedGeneration] 是调用方开始等待时捕获的连接代际：探测/验证跨
  /// 异步边界，期间可能已经重连，旧调用绝不能把新连接一起关掉。
  Future<void> _abandonUnverifiedSession({int? expectedGeneration}) async {
    if (expectedGeneration != null &&
        (_disposed || expectedGeneration != _connectionGeneration)) {
      return;
    }
    _isConnected = false;
    try {
      _handleDrop();
    } finally {
      // 外部掉线回调异常不能阻止 session/client/socket 回收。
      await _closeResources();
    }
  }

  Future<void> _closeResources() async {
    _stopIdleProbe();
    _cancelSessionSubscriptions();
    final session = _session;
    final client = _client;
    final socket = _socket;
    final jumpClient = _jumpClient;
    final jumpSocket = _jumpSocket;
    _session = null;
    _client = null;
    _socket = null;
    _jumpClient = null;
    _jumpSocket = null;
    if (client != null) SshClientSecurity.clearVerified(client);
    try {
      session?.close();
    } catch (e) {
      debugPrint('[SSHService] 关闭 session 失败: $e');
    }
    try {
      client?.close();
    } catch (e) {
      debugPrint('[SSHService] 关闭 client 失败: $e');
    }
    try {
      socket?.destroy();
    } catch (e) {
      debugPrint('[SSHService] 销毁 socket 失败: $e');
    }
    try {
      jumpClient?.close();
    } catch (e) {
      debugPrint('[SSHService] 关闭跳板 client 失败: $e');
    }
    try {
      jumpSocket?.destroy();
    } catch (e) {
      debugPrint('[SSHService] 销毁跳板 socket 失败: $e');
    }
  }

  void _cancelSessionSubscriptions() {
    final subscriptions =
        List<StreamSubscription<dynamic>>.from(_sessionSubscriptions);
    _sessionSubscriptions.clear();
    for (final subscription in subscriptions) {
      unawaited(subscription.cancel().catchError((Object e) {
        debugPrint('[SSHService] 取消会话订阅失败: $e');
      }));
    }
  }

  /// 执行命令并等待完成，返回结构化结果（含退出码）
  /// 通过在命令后追加 echo "EXITCODE:$?" 来捕获退出码
  ///
  /// 改进点：
  /// 1. **buffer 上限**（R8 合规）：保留尾部 256KB，避免 `cat huge_file` OOM
  /// 2. **Shell 语法错误快速失败**：检测到 `bash: syntax error` 等立即返回，不等 60s 超时
  /// 3. **PS2 提示符检测**：引号未闭合导致 bash 进入 `> ` 等待输入时立即返回
  /// 4. **交互式密码提示检测**：sudo 提示在传入 sudoPassword 时直接应答 stdin，
  ///    其它交互式提示（ssh Password:、yes/no）仍立即返回
  /// 5. **SSH 断开区分**：onDone 触发但 marker 未出现 = 异常断开（非正常完成）
  /// 6. **marker 后停止写入 buffer**：避免 history 等命令回显的旧 marker 残留误判
  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async {
    final acquired = await _executionMutex.acquire(cancelToken: cancelToken);
    if (!acquired) {
      return CommandResult(
        stdout: '',
        stderr: '等待 SSH 执行锁时取消',
        exitCode: -1,
        duration: Duration.zero,
        failureKind: CommandFailureKind.cancelled,
        failureReason: '命令在执行队列中等待时被取消',
      );
    }
    try {
      if (cancelToken?.isCompleted ?? false) {
        return CommandResult(
          stdout: '',
          stderr: '命令在获得 SSH 执行锁前已被取消',
          exitCode: -1,
          duration: Duration.zero,
          failureKind: CommandFailureKind.cancelled,
          failureReason: '命令在获得 SSH 执行锁后、写入前被取消',
        );
      }
      return await _executeAndWaitLocked(
        command,
        timeout: timeout,
        cancelToken: cancelToken,
        sudoPassword: sudoPassword,
        onInteractivePrompt: onInteractivePrompt,
      );
    } finally {
      _executionMutex.release();
    }
  }

  Future<CommandResult> _executeAndWaitLocked(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async {
    // _isConnected 是权威状态位：connect 拿到 session 后才置 true，掉线即置
    // false，与 isConnected getter 同一口径。内部写入对 _session==null 已是
    // 空操作，测试缝隙（isConnectedForTesting）只注入该标志即可驱动求值循环。
    if (!_isConnected) {
      return CommandResult(
        stdout: '',
        stderr: '未连接',
        exitCode: -1,
        duration: Duration.zero,
        failureKind: CommandFailureKind.disconnected,
        failureReason: 'SSH 未连接',
      );
    }

    // 捕获本次命令绑定的连接身份。活性探测会跨异步边界，期间用户可能
    // disconnect/重连；旧命令不能向新 session 写入或注册完成等待者。
    final expectedGeneration = _connectionGeneration;
    final expectedSession = _session;
    final expectedClient = _client;

    // 后台→前台假连接检测 / 空闲后的活性复检。
    // 注意：`_writeTextQuietly` 的 catch 在这里是死代码——SSHSession.write 是
    // void（fire-and-forget），socket 已死时写入不会抛，这个 try 永远进不去。
    // 真正能证伪"假连接"的只有传输层 ping，见 _probeLiveness。
    // 命令连发（30 s 内刚确认过）时跳过，避免每条命令多付一个 RTT。
    final lastAlive = _lastConfirmedAliveAt;
    final staleSince =
        lastAlive == null ? null : DateTime.now().difference(lastAlive);
    final needsRevalidate = _client != null || livenessProbeForTesting != null;
    if (needsRevalidate &&
        (staleSince == null || staleSince >= _idleRevalidateGap)) {
      final alive = await _probeLiveness();
      final cancelled = cancelToken?.isCompleted ?? false;
      final connectionChanged = !_isConnected ||
          expectedGeneration != _connectionGeneration ||
          !identical(expectedSession, _session) ||
          !identical(expectedClient, _client);
      if (connectionChanged) {
        return CommandResult(
          stdout: '',
          stderr: cancelled ? '命令在活性探测期间被取消' : 'SSH 连接在活性探测期间已断开或被替换',
          exitCode: -1,
          duration: Duration.zero,
          failureKind: cancelled
              ? CommandFailureKind.cancelled
              : CommandFailureKind.disconnected,
          failureReason: cancelled
              ? '命令在活性探测期间被取消，未写入 SSH 会话'
              : 'SSH 连接在活性探测期间已断开或被替换，未写入 SSH 会话',
        );
      }
      if (!alive) {
        _isConnected = false;
        _handleDrop();
        return CommandResult(
          stdout: '',
          stderr: 'SSH 连接已断开（活性探测无响应），请重新连接',
          exitCode: -1,
          duration: Duration.zero,
          failureKind: CommandFailureKind.disconnected,
          failureReason: 'SSH 连接已断开：主动探测无响应（连接已空闲 '
              '${staleSince?.inSeconds ?? 0}s 以上）',
        );
      }
      if (cancelled) {
        return CommandResult(
          stdout: '',
          stderr: '命令在活性探测期间被取消',
          exitCode: -1,
          duration: Duration.zero,
          failureKind: CommandFailureKind.cancelled,
          failureReason: '命令在活性探测期间被取消，未写入 SSH 会话',
        );
      }
      _lastConfirmedAliveAt = DateTime.now();
    }
    // 保留原有行为：向 PTY 敲一次换行，让后台恢复后停在半途的交互提示
    // （分页器 / PS2 续行）露出提示符。它证明不了连接活着，只是刷一下屏。
    _writeTextQuietly('\n');

    final stopwatch = Stopwatch()..start();
    final unclosedSyntaxConfirmed = _remoteShellKind == RemoteShellKind.posix &&
        ShellSyntax.unclosedReason(command) != null;
    _markerSeq++;
    final marker = CommandMarkers.next(_markerSeq);
    // 标记必须另起一行：`command; echo` 会破坏 heredoc 的结束行
    // （EOF; echo ... 不再被识别为结束标记），导致多行文件写入永远不结束。
    //
    // 但单行命令必须留在同一行。分成两行时，第二行的 echo 会滞留在 tty 的输入队列里，
    // sudo 随后打开 /dev/tty 读密码，把 `echo "EXITCODE_1:$?"` 当成第一次密码尝试吃掉
    // → "对不起，请重试"，而 marker 再也不会出现。用户实机 `sudo apt update`
    // 反复失败正是这条路径，与 locale 无关。
    final wrappedCommand = switch (_remoteShellKind) {
      RemoteShellKind.cmd =>
        windowsWrapWithExitMarker(command, marker, isPowerShell: false),
      RemoteShellKind.powerShell =>
        windowsWrapWithExitMarker(command, marker, isPowerShell: true),
      RemoteShellKind.posix => posixWrapWithExitMarker(command, marker),
    };
    final markerScanner = ExitMarkerScanner(marker);
    final donePattern = markerScanner.donePattern;

    // R8: buffer 必须有上限，保留尾部（最新输出），避免 cat huge_file OOM
    const maxBufferChars = 256 * 1024; // 256KB
    // 异常检测只看尾部窗口：语法错误/PS2/密码提示/分页器状态都出现在输出末尾，
    // 没必要每个 chunk 扫完整个 256KB。
    const detectTailChars = 8192;
    const evaluateIntervalMs = 150;

    // 独立流监听：等待 marker 出现（比 prompt regex 更可靠）
    final buffer = TailTextBuffer(maxBufferChars);
    final detectBuffer = TailTextBuffer(detectTailChars);
    final doneCompleter = Completer<void>();
    // 异常完成的原因（非 null 表示异常完成，而非 marker 出现）
    // 通过 volatile 标记区分 onDone 是正常完成（marker 已出现）还是连接断开
    var markerSeen = false;
    var abnormalReason = <String?>[];
    var pagerQuitSent = false;
    var pagerDetections = 0;
    var lastEvaluateAtMs = -evaluateIntervalMs;
    // 等待期活性看门狗：最后一次收到输出的时刻 + 连续探测失败次数。
    // 半开连接上没有任何事件会告诉我们链路已死（write 是 void、对端不发 FIN），
    // 只有这里能主动提问；不提问就只能干等满命令超时（60 s–10 min）。
    var lastOutputAtMs = 0;
    var probeFailures = 0;
    var probeInFlight = false;
    // 看门狗判定断连的显式标记：kind 不靠 reason 文案反推（R8 忌裸子串匹配）
    var droppedByProbe = false;
    final silenceLimitMs =
        (silenceLimitForTesting ?? silenceLimitFor(timeout)).inMilliseconds;
    // sudo 提示应答器：命中提示时把密码写进 stdin，而不是让检测器中断命令
    final sudoResponder = SudoPromptResponder();
    // 确认类提示应答器：命中提示时桥接给上层 UI，而不是中断命令
    final confirmationResponder = ConfirmationPromptResponder();
    final incrementalDetector = PtyIncrementalOutputDetector();
    // 桥接回调进行中：同一提示的增量 chunk 不再重复触发回调
    var waitingInteractiveAnswer = false;
    _droppedWhileWaiting = false;
    _pendingDoneCompleters.add(doneCompleter);
    StreamSubscription<String>? sub;

    // 一次求值：marker 完成 → sudo 提示应答 → 异常状态检测。
    // 抽出来是因为它既要在数据到达时跑，也要在"再也没有数据到达"时跑 ——
    // 命令停在密码提示上之后就再无输出，只靠流回调会永远等不到第二次判定，
    // 于是 300ms 门槛形同虚设，只能干满超时。
    void evaluate({bool force = false}) {
      if (doneCompleter.isCompleted) return;
      final elapsed = stopwatch.elapsedMilliseconds;
      // 数据洪流下每 150ms 最多做一次全窗口检测；marker 检测已在数据回调里
      // 用增量 carry 实时完成，不受这里节流影响。
      if (!force && elapsed - lastEvaluateAtMs < evaluateIntervalMs) return;
      lastEvaluateAtMs = elapsed;
      final snapshot = detectBuffer.tail();
      if (donePattern.hasMatch(snapshot)) {
        markerSeen = true;
        doneCompleter.complete();
        return;
      }
      // 分页器等待按键：命令不会自己退出，主动按 q 让后续的 marker 执行。
      // 400ms 门槛 + 连续两次判定，避开输出恰好以 (END) 结尾但命令仍在跑的误判。
      final pagerWaiting =
          elapsed >= 400 && PtyOutputDetector.waitsForPager(snapshot);
      pagerDetections = pagerWaiting ? pagerDetections + 1 : 0;
      if (!pagerQuitSent && pagerDetections >= 2) {
        pagerQuitSent = true;
        _writeTextQuietly('q\n');
      }
      // sudo 正在等密码：直接应答 stdin。密码只写进终端，不进 buffer/命令/日志；
      // 应答期间注册到 SecretMasker，会话日志里的任何回显都会被掩码。
      if (sudoPassword != null && sudoResponder.shouldAnswer(snapshot)) {
        SecretMasker.register(sudoPassword);
        _writeTextQuietly('$sudoPassword\n');
      }
      // 确认类提示（yes/no、[Y/n]、Press ENTER 等）：调用方提供桥接回调时，
      // 把提示尾部文本交给上层 UI 弹窗，等待期间不打断命令。
      // 答案只写进 stdin，不进 buffer/命令串；密码类提示不走此桥（R7），
      // 仍由 detect() 按 interactivePrompt 中断。
      // 门槛：命令回显行已结束（出现换行）且超过 300ms —— 本地 PTY 逐字符
      // 回显时，命令串里恰好含 `[Y/n]` 等字样会在回显中途短暂卡在缓冲尾部。
      if (onInteractivePrompt != null &&
          !waitingInteractiveAnswer &&
          elapsed >= 300 &&
          snapshot.contains('\n') &&
          confirmationResponder.shouldAnswer(snapshot)) {
        waitingInteractiveAnswer = true;
        final promptText = PtyOutputDetector.confirmationPromptText(snapshot);
        // 异步桥接：不阻塞 evaluate 循环，答案到达后写 stdin 继续等 marker
        () async {
          String? answer;
          try {
            answer = await onInteractivePrompt(promptText);
          } catch (_) {
            answer = null; // 回调异常按取消处理，避免命令永远挂起（R1）
          }
          waitingInteractiveAnswer = false;
          if (doneCompleter.isCompleted) return; // 已超时/取消/断开，丢弃答案
          if (answer != null) {
            _writeTextQuietly('$answer\n');
          } else {
            abnormalReason.add('交互式确认提示被取消或超时，命令无法继续');
            doneCompleter.complete();
          }
        }();
      }
      final diag = incrementalDetector.consume(
            marker: marker,
            elapsedMs: elapsed,
            isWindows: _remoteShellKind != RemoteShellKind.posix,
            sudoPromptWillBeAnswered: sudoPassword != null,
            confirmationPromptWillBeBridged: onInteractivePrompt != null,
            unclosedSyntaxConfirmed: unclosedSyntaxConfirmed,
            donePattern: donePattern,
          ) ??
          (force
              ? incrementalDetector.recheck(
                  marker: marker,
                  elapsedMs: elapsed,
                  isWindows: _remoteShellKind != RemoteShellKind.posix,
                  sudoPromptWillBeAnswered: sudoPassword != null,
                  confirmationPromptWillBeBridged: onInteractivePrompt != null,
                  unclosedSyntaxConfirmed: unclosedSyntaxConfirmed,
                  donePattern: donePattern,
                )
              : null);
      if (diag != null) {
        abnormalReason.add(diag.reason);
        doneCompleter.complete();
      }
    }

    sub = outputController.stream.listen(
      (data) {
        if (doneCompleter.isCompleted) return; // marker 已出现，停止写入避免残留污染
        lastOutputAtMs = stopwatch.elapsedMilliseconds;
        buffer.write(data);
        detectBuffer.write(data);
        incrementalDetector.add(data);
        // 增量 marker 检测：只拼接上一块尾部，不做全缓冲扫描
        if (markerScanner.add(data)) {
          markerSeen = true;
          doneCompleter.complete();
          return;
        }
        evaluate();
      },
      onError: (e) {
        if (!doneCompleter.isCompleted) {
          abnormalReason.add('Stream error: $e');
          doneCompleter.complete();
        }
      },
      onDone: () {
        // onDone 触发：marker 未出现 = SSH channel 关闭（异常断开）
        // marker 已出现 = 正常完成（不应走到这里，但兜底）
        if (!doneCompleter.isCompleted) {
          if (!markerSeen) {
            // H1 兜底：marker 数字恰好压在缓冲尾部、后继 \r\n 还没到 channel
            // 就关了 —— scanner 等不到数字边界。补判尾部匹配，避免误判断线。
            if (ExitMarkerScanner.matchesAtEnd(detectBuffer.tail(), marker)) {
              markerSeen = true;
              doneCompleter.complete();
              return;
            }
            abnormalReason.add('SSH channel 已关闭（连接断开）');
            _isConnected = false;
          }
          doneCompleter.complete();
        }
      },
    );

    try {
      await _writeText('$wrappedCommand\n');
    } catch (e) {
      // 此处 recheck 定时器尚未创建，无需 cancel
      await sub.cancel();
      _pendingDoneCompleters.remove(doneCompleter);
      stopwatch.stop();
      return CommandResult(
        stdout: buffer.toString(),
        stderr: '命令写入失败: $e',
        exitCode: -1,
        duration: stopwatch.elapsed,
        failureKind: CommandFailureKind.disconnected,
        failureReason: '命令写入失败: $e',
      );
    }

    Future<bool> verifyShellReady() => PtyInterruptionRecovery.verifyShellReady(
          output: outputController.stream,
          write: (line) => _writeTextQuietly('$line\n'),
          interrupt: () => _writeTextQuietly('\x03'),
          readyCommand: (marker) => switch (_remoteShellKind) {
            RemoteShellKind.cmd => 'call echo $marker',
            RemoteShellKind.powerShell => "Write-Output '$marker'",
            RemoteShellKind.posix => 'echo $marker',
          },
          beforeInterrupt: () {
            if (PtyOutputDetector.waitsForPager(buffer.tail())) {
              _writeTextQuietly('q\n');
            }
          },
        );

    // 命令停在密码提示上时不再有任何输出，只靠流回调就永远等不到判定。
    // 定时补一次求值，让"卡在交互提示"在秒级被识别，而不是干满超时。
    // 同一个定时器兼任活性看门狗：静默超过阈值就主动探一次链路，
    // 连续 _probeFailuresToDrop 次无响应即按断连收尾——否则半开连接上
    // 只能干等满 timeout（最长 10 分钟）才知道连接早死了。
    // 只有真拿得到 SSHClient（或测试注入的探针）才有探测能力；
    // 没有 client 时探测无从进行，绝不能把"探测不了"当成"已断连"。
    final canProbe = _client != null || livenessProbeForTesting != null;
    late final Timer recheck;
    recheck = Timer.periodic(
      const Duration(milliseconds: 400),
      (_) async {
        evaluate(force: true);
        if (doneCompleter.isCompleted) {
          recheck.cancel();
          return;
        }
        if (!canProbe || probeInFlight) return;
        if (stopwatch.elapsedMilliseconds - lastOutputAtMs < silenceLimitMs) {
          return;
        }
        probeInFlight = true;
        final alive = await _probeLiveness();
        probeInFlight = false;
        if (doneCompleter.isCompleted) return; // 探测期间已收尾（R1）
        if (alive) {
          probeFailures = 0;
          lastOutputAtMs = stopwatch.elapsedMilliseconds;
          _lastConfirmedAliveAt = DateTime.now();
          // 链路活着但长时间无新输出且尾部停在续行提示符（PS2 被置空/自定义，
          // 行首正则漏检的情况）：shell 在等引号/括号闭合，命令永远不会结束。
          // 主动发 Ctrl+C 退出等待并按语法错误收尾，避免干等满总超时（最长 10min）。
          if (PtyOutputDetector.waitsForContinuation(
            buffer.tail(),
            unclosedSyntaxConfirmed: unclosedSyntaxConfirmed,
          )) {
            debugPrint('[SSHService] 静默且尾部停在续行提示符，判定命令未闭合，主动中断');
            abnormalReason.add('PS2：shell 停在续行提示符（引号或括号未闭合），已主动中断');
            // 补换行：确保 shell 退回 PS1，否则下一条命令会被当成续行内容吞掉。
            _writeTextQuietly('\x03\n');
            await Future<void>.delayed(const Duration(milliseconds: 200));
            if (!doneCompleter.isCompleted) doneCompleter.complete();
            recheck.cancel();
          }
          return;
        }
        probeFailures++;
        if (probeFailures < _probeFailuresToDrop) return;
        droppedByProbe = true;
        abnormalReason.add('连接静默 ${silenceLimitMs ~/ 1000}s 以上且主动探测无响应'
            '（判定为断连）');
        // _handleDrop 会 complete 全部等待者并只通知一次 onDisconnected，
        // 这里只补标记，等待侧随即返回 disconnected。
        _isConnected = false;
        _handleDrop();
        recheck.cancel();
      },
    );

    try {
      await Future.any([
        doneCompleter.future,
        Future.delayed(timeout, () => throw TimeoutException('命令执行超时')),
        if (cancelToken != null) cancelToken.future,
      ]);
    } on TimeoutException {
      recheck.cancel();
      final recovered = await verifyShellReady();
      if (!recovered) {
        await _abandonUnverifiedSession(expectedGeneration: expectedGeneration);
      }
      await sub.cancel();
      _pendingDoneCompleters.remove(doneCompleter);
      SecretMasker.unregister(sudoPassword);
      stopwatch.stop();
      return CommandResult(
        stdout: buffer.toString(),
        stderr: '',
        exitCode: -1,
        duration: stopwatch.elapsed,
        timedOut: true,
        failureKind: CommandFailureKind.timeout,
        failureReason: '命令执行超时 (${timeout.inSeconds}s)；'
            '${recovered ? '已验证 shell 恢复' : '未能验证进程退出，已关闭 SSH 会话'}',
      );
    } catch (e) {
      recheck.cancel();
      final cancelled = cancelToken?.isCompleted ?? false;
      final recovered = cancelled ? await verifyShellReady() : false;
      if (cancelled && !recovered) {
        await _abandonUnverifiedSession(expectedGeneration: expectedGeneration);
      }
      await sub.cancel();
      _pendingDoneCompleters.remove(doneCompleter);
      SecretMasker.unregister(sudoPassword);
      stopwatch.stop();
      return CommandResult(
        stdout: buffer.toString(),
        stderr: e.toString(),
        exitCode: -1,
        duration: stopwatch.elapsed,
        failureKind: cancelled
            ? CommandFailureKind.cancelled
            : CommandFailureKind.unknown,
        failureReason: cancelled
            ? '命令已取消；${recovered ? '已验证 shell 恢复' : '未能验证进程退出，已关闭 SSH 会话'}'
            : e.toString(),
      );
    }

    recheck.cancel();
    await sub.cancel();
    _pendingDoneCompleters.remove(doneCompleter);
    SecretMasker.unregister(sudoPassword);
    // marker 正常出现 = 链路此刻确实可用，记为"最近确认活着"，
    // 后续命令在 _idleRevalidateGap 内不再重复付费探测。
    _lastConfirmedAliveAt = DateTime.now();

    var rawOutput = buffer.toString();

    // 异常完成（检测器触发 / onDone 触发但无 marker）
    if (!markerSeen) {
      // H1 兜底：_handleDrop 直接 complete 且不写原因，marker 数字若恰在缓冲
      // 尾部（scanner 等不到数字边界）也会被误归为异常 —— 先按完成补判一次
      if (ExitMarkerScanner.matchesAtEnd(buffer.tail(), marker)) {
        markerSeen = true;
      }
    }
    if (!markerSeen) {
      // 验证跨异步边界；期间重连时不能用旧判断关掉新会话。
      final generationCurrent = expectedGeneration == _connectionGeneration;
      final recovered =
          generationCurrent && _isConnected ? await verifyShellReady() : false;
      if (generationCurrent && _isConnected && !recovered) {
        await _abandonUnverifiedSession(expectedGeneration: expectedGeneration);
      }
      final reason = abnormalReason.isNotEmpty
          ? abnormalReason.join('; ')
          : (_droppedWhileWaiting
              ? 'SSH channel 已关闭（连接断开）'
              : (rawOutput.contains(marker) ? 'marker 出现但未触发完成' : '命令未完成'));
      // 推断 failureKind
      CommandFailureKind kind = CommandFailureKind.unknown;
      if (cancelToken?.isCompleted ?? false) {
        kind = CommandFailureKind.cancelled;
      } else if (droppedByProbe) {
        kind = CommandFailureKind.disconnected;
      } else if (reason.contains('syntax error') || reason.contains('PS2')) {
        kind = CommandFailureKind.syntaxError;
      } else if (reason.contains('交互式') || reason.contains('password')) {
        kind = CommandFailureKind.interactivePrompt;
      } else if (reason.contains('channel 已关闭') || reason.contains('断开')) {
        kind = CommandFailureKind.disconnected;
      }
      stopwatch.stop();
      return CommandResult(
        stdout: rawOutput,
        stderr: '',
        exitCode: -1,
        duration: stopwatch.elapsed,
        failureKind: kind,
        failureReason: recovered ? '$reason；已验证 shell 恢复' : '$reason；SSH 会话未恢复',
      );
    }
    stopwatch.stop();

    // 从输出中提取退出码：与 scanner 同一口径要求数字后有非数字边界
    // （H1），否则跨 chunk 的 137 在只到 "1" 时会被解析成 1
    final exitCodeRegex = RegExp('${RegExp.escape(marker)}(\\d+)(?:[^\\d]|\$)');
    final match = exitCodeRegex.firstMatch(rawOutput);
    int exitCode = 0;
    if (match != null) {
      exitCode = int.tryParse(match.group(1) ?? '0') ?? 0;
      rawOutput = rawOutput.replaceRange(match.start, match.end, '');
    }

    // 清理输出：回显去除（绕排容忍，R8 唯一清洗点）+ 精确提示符尾行（H2）
    var cleanOutput = stripWrappedEcho(rawOutput, wrappedCommand);
    cleanOutput = stripTrailingPromptLine(cleanOutput).trim();

    return CommandResult(
      stdout: cleanOutput,
      stderr: '',
      exitCode: exitCode,
      duration: stopwatch.elapsed,
    );
  }

  @override
  void execute(String command) {
    if (_session == null || !_isConnected) {
      // service 可能已随 tab 关闭 dispose（controller 已 close），直接 add 会抛
      // StateError 并被上层静默吞进 crash.log
      _addOutput('${UiText.t('[错误] 未连接', '[error] Not connected')}\r\n');
      return;
    }

    if (command.contains('\n')) {
      _writeMultiLineCommand(command);
    } else {
      _writeUserInput('$command\n');
    }
  }

  /// 通过 PTY stdin 写入远程文件（绕过 shell 转义，继承当前 shell 权限）
  ///
  /// 流程：
  /// 1. 发送 `cat > /path`（或 `sudo tee /path > /dev/null`）+ 换行
  /// 2. 等 100ms 让 shell 进入 stdin 等待状态
  /// 3. 逐行发送文件内容（每行尾 \n），shell 把每行作为 cat/tee 的 stdin 接收
  /// 4. 发送 Ctrl+D 结束 stdin
  /// 5. 等待 marker，提取退出码
  ///
  /// 注意：文件内容里的控制字符（\x03/\x04/\x1a 等）会被 PTY 解释为信号，
  /// 因此本方法仅适用于纯文本文件（配置文件、脚本、JSON/YAML 等）。
  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async {
    final acquired = await _executionMutex.acquire(cancelToken: cancelToken);
    if (!acquired) {
      return CommandResult(
        stdout: '',
        stderr: '等待 SSH 执行锁时取消',
        exitCode: -1,
        duration: Duration.zero,
        failureKind: CommandFailureKind.cancelled,
        failureReason: '文件写入在执行队列中等待时被取消',
      );
    }
    try {
      if (cancelToken?.isCompleted ?? false) {
        return CommandResult(
          stdout: '',
          stderr: '文件写入在获得 SSH 执行锁前已被取消',
          exitCode: -1,
          duration: Duration.zero,
          failureKind: CommandFailureKind.cancelled,
          failureReason: '文件写入在获得 SSH 执行锁后、写入前被取消',
        );
      }
      return await _writeFileViaPtyLocked(
        path: path,
        content: content,
        useSudo: useSudo,
        timeout: timeout,
        cancelToken: cancelToken,
      );
    } finally {
      _executionMutex.release();
    }
  }

  Future<CommandResult> _writeFileViaPtyLocked({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async {
    if (_session == null || !_isConnected) {
      return CommandResult(
        stdout: '',
        stderr: '未连接',
        exitCode: -1,
        duration: Duration.zero,
        failureKind: CommandFailureKind.disconnected,
        failureReason: 'SSH 未连接',
      );
    }

    // M4: 远端 Windows cmd 没有 stty/cat-heredoc/Ctrl+D(EOF) 语义，
    // PTY 写文件流程整体不成立 —— 明确拒绝并给出替代路径，不冒然执行。
    if (_remoteShellKind != RemoteShellKind.posix) {
      return CommandResult(
        stdout: '',
        stderr: '远端为 Windows，不支持 PTY 写文件',
        exitCode: -1,
        duration: Duration.zero,
        failureKind: CommandFailureKind.unknown,
        failureReason: '远端是 Windows OpenSSH（$_remoteShellKind），'
            'cat/heredoc 与 POSIX stty 语义不存在。建议使用 SFTP 或 PowerShell Set-Content。',
      );
    }

    // 0. 写前预检（关键安全防护）：
    //    若直接发 `cat > /path` 然后流式发文件内容，当 cat 因权限/路径失败时
    //    shell 会立即返回错误，**后续的文件内容会被 shell 当作命令执行**
    //    （如 `[base]` 被当数组语法、`name=foo bar` 被当变量赋值+命令）。
    //    因此必须先用 `test -w` 验证可写，无权限直接返回失败，不发任何内容。
    // 引号规则统一走 ShellQuote：原来这里有手写的
    // `path.replaceAll("'", "'\\''")`，与另外两处（local_terminal_service、
    // agent_tool）各写一遍，规则一改就漏。输出与手写版逐字节相同。
    final escapedPath = ShellQuote.singleQuote(path);
    final parentDir = _posixDirname(path);
    final escapedParent = ShellQuote.singleQuote(parentDir);

    if (useSudo) {
      // sudo 模式：验证 sudo 可用且不需要密码（NOPASSWD 或已缓存）
      // 用 `sudo -n true` —— -n 表示不提示输入密码，需要密码时直接失败
      final sudoCheck = await _executeAndWaitLocked(
        "sudo -n true",
        timeout: const Duration(seconds: 5),
        cancelToken: cancelToken,
      );
      if (sudoCheck.failureKind == CommandFailureKind.disconnected) {
        return CommandResult(
          stdout: '',
          stderr: 'sudo 预检时连接断开: ${sudoCheck.failureReason}',
          exitCode: -1,
          duration: Duration.zero,
          failureKind: CommandFailureKind.disconnected,
          failureReason: 'sudo 预检时连接断开: ${sudoCheck.failureReason}',
        );
      }
      if (sudoCheck.exitCode != 0) {
        return CommandResult(
          stdout: '',
          stderr: 'sudo 不可用或需要密码（NOPASSWD 未配置，且密码未缓存）',
          exitCode: -1,
          duration: Duration.zero,
          failureKind: CommandFailureKind.interactivePrompt,
          failureReason: 'sudo 不可用或需要密码。建议用户先在终端执行一次 sudo 命令缓存密码，'
              '或配置 /etc/sudoers 的 NOPASSWD。',
        );
      }
    } else {
      // 非 sudo 模式：验证文件本身可写 OR 父目录可写（可创建新文件）
      final permCheck = await _executeAndWaitLocked(
        "test -w '$escapedPath' || test -w '$escapedParent'",
        timeout: const Duration(seconds: 5),
        cancelToken: cancelToken,
      );
      if (permCheck.failureKind == CommandFailureKind.disconnected) {
        return CommandResult(
          stdout: '',
          stderr: '权限预检时连接断开: ${permCheck.failureReason}',
          exitCode: -1,
          duration: Duration.zero,
          failureKind: CommandFailureKind.disconnected,
          failureReason: '权限预检时连接断开: ${permCheck.failureReason}',
        );
      }
      if (permCheck.exitCode != 0) {
        return CommandResult(
          stdout: '',
          stderr: '权限不足: 当前用户无法写 $path（文件本身和父目录 $parentDir 均不可写）',
          exitCode: -1,
          duration: Duration.zero,
          failureKind: CommandFailureKind.permissionDenied,
          failureReason: '权限不足: 当前用户无法写 $path。'
              '建议：1) sudo -i 切换 root；2) 在 file_write 参数加 use_sudo: true；'
              '3) 检查路径权限（ls -ld $parentDir）',
        );
      }
    }

    // 构造写入命令：单引号包裹路径，路径内的单引号转义为 '\''
    final writeCmd = useSudo
        ? "sudo tee '$escapedPath' > /dev/null"
        : "cat > '$escapedPath'";

    final stopwatch = Stopwatch()..start();
    // 写入流程跨多个 await；期间重连后不能再用旧流程去中断/关闭新会话。
    final writeGeneration = _connectionGeneration;
    _markerSeq++;
    final marker = CommandMarkers.next(_markerSeq);
    // 关闭终端输入的行尾转换，否则 PTY 的 ICRNL 会把 CRLF 中的 \r 变成 \n，
    // 导致通过 PTY fallback 写入的文件与原文不一致。写入完成后恢复原 stty。
    final wrappedCommand = '__ai_terminal_stty=\$(stty -g 2>/dev/null); '
        'stty -icrnl -inlcr -igncr 2>/dev/null; '
        '$writeCmd; __ai_terminal_ec=\$?; '
        '[ -n "\$__ai_terminal_stty" ] && stty "\$__ai_terminal_stty" 2>/dev/null; '
        'echo "$marker\$__ai_terminal_ec"';
    final markerScanner = ExitMarkerScanner(marker);
    final donePattern = markerScanner.donePattern;
    // M3 阶段门控：进入逐行发送内容后，缓冲里回显的就是文件本身，
    // detect 会把内容里的 Password:/[Y/n] 行误判成交互提示而中断写入。
    // sudo 密码提示只出现在「命令已发出、内容未发送」窗口；内容期只留
    // marker 扫描与总超时（cat 挂起由 timeout 兜底）。
    var contentSending = false;

    const maxBufferChars = 256 * 1024;
    const detectTailChars = 8192;
    const evaluateIntervalMs = 150;
    final buffer = TailTextBuffer(maxBufferChars);
    final detectBuffer = TailTextBuffer(detectTailChars);
    final doneCompleter = Completer<void>();
    final incrementalDetector = PtyIncrementalOutputDetector();
    var markerSeen = false;
    var abnormalReason = <String?>[];
    var lastEvaluateAtMs = -evaluateIntervalMs;
    _droppedWhileWaiting = false;
    _pendingDoneCompleters.add(doneCompleter);
    StreamSubscription<String>? sub;
    var timedOut = false;
    final timeoutCompleter = Completer<void>();
    final timeoutTimer = Timer(timeout, () {
      if (timeoutCompleter.isCompleted) return;
      timedOut = true;
      timeoutCompleter.complete();
    });
    var cleanedUp = false;
    Future<void> cleanupWrite() async {
      if (cleanedUp) return;
      cleanedUp = true;
      timeoutTimer.cancel();
      _pendingDoneCompleters.remove(doneCompleter);
      if (!doneCompleter.isCompleted) doneCompleter.complete();
      try {
        await sub?.cancel();
      } catch (e) {
        debugPrint('[SSHService] 取消文件写入订阅失败: $e');
      }
      stopwatch.stop();
    }

    Future<bool> delayOrCancel(Duration duration) async {
      if (cancelToken?.isCompleted ?? false || timedOut) return false;
      await Future.any<void>([
        Future<void>.delayed(duration),
        timeoutCompleter.future,
        if (cancelToken != null) cancelToken.future,
      ]);
      return !(cancelToken?.isCompleted ?? false) && !timedOut;
    }

    try {
      sub = outputController.stream.listen(
        (data) {
          if (doneCompleter.isCompleted) return;
          buffer.write(data);
          detectBuffer.write(data);
          incrementalDetector.add(data);
          if (markerScanner.add(data)) {
            markerSeen = true;
            doneCompleter.complete();
            return;
          }
          final elapsed = stopwatch.elapsedMilliseconds;
          if (elapsed - lastEvaluateAtMs < evaluateIntervalMs) return;
          lastEvaluateAtMs = elapsed;
          if (contentSending) return;
          final diag = incrementalDetector.consume(
            marker: marker,
            elapsedMs: elapsed,
            isWindows: false,
            donePattern: donePattern,
          );
          if (diag != null) {
            abnormalReason.add(diag.reason);
            doneCompleter.complete();
          }
        },
        onError: (e) {
          if (!doneCompleter.isCompleted) {
            abnormalReason.add('Stream error: $e');
            doneCompleter.complete();
          }
        },
        onDone: () {
          if (!doneCompleter.isCompleted) {
            if (!markerSeen) {
              abnormalReason.add('SSH channel 已关闭（连接断开）');
              _isConnected = false;
            }
            doneCompleter.complete();
          }
        },
      );

      // 1. 发送写入命令（cat > path / sudo tee path > /dev/null）
      try {
        if (!(cancelToken?.isCompleted ?? false) && !timedOut) {
          await _writeText('$wrappedCommand\n');
        }
      } catch (e) {
        _isConnected = false;
        await sub.cancel();
        _pendingDoneCompleters.remove(doneCompleter);
        stopwatch.stop();
        return CommandResult(
          stdout: '',
          stderr: 'SSH 写入失败: $e',
          exitCode: -1,
          duration: stopwatch.elapsed,
          failureKind: CommandFailureKind.disconnected,
          failureReason: 'SSH 写入失败: $e',
        );
      }

      Future<bool> verifyShellReady() =>
          PtyInterruptionRecovery.verifyShellReady(
            output: outputController.stream,
            write: (line) => _writeTextQuietly('$line\n'),
            interrupt: () => _writeTextQuietly('\x03'),
            // Ctrl+C 会丢弃 stty 恢复命令（它在同一条命令链的末尾），
            // 必须在这里补一次恢复，否则用户的回车/换行永久失效。
            readyCommand: (marker) => '[ -n "\$__ai_terminal_stty" ] && '
                'stty "\$__ai_terminal_stty" 2>/dev/null || '
                'stty icrnl inlcr igncr 2>/dev/null; echo $marker',
          );

      // 2. 等待 shell 进入 stdin 等待状态；取消/总超时立即结束等待。
      if (!(cancelToken?.isCompleted ?? false) && !timedOut) {
        await delayOrCancel(const Duration(milliseconds: 100));
      }

      // 3. 逐行发送文件内容（进入内容期：交互式提示检测停止，见 contentSending）
      contentSending = true;
      // content 末尾换行判断：保留原文件的换行行为
      final hasTrailingNewline = content.isNotEmpty && content.last == 0x0a;
      final contentStr = utf8.decode(content, allowMalformed: true);
      final lines = contentStr.split('\n');
      for (int i = 0; i < lines.length; i++) {
        // 取消/超时后继续灌内容会把文件写脏，且用户要立即拿回终端。
        if (doneCompleter.isCompleted ||
            (cancelToken?.isCompleted ?? false) ||
            timedOut) {
          break;
        }
        final line = lines[i];
        final isLast = i == lines.length - 1;
        // split('\n') 后最后一项若原内容以 \n 结尾则为空串，需跳过避免多送一个空行
        if (isLast && line.isEmpty && hasTrailingNewline) break;
        // 最后一行若原内容不以 \n 结尾，则不补 \n（保留无尾换行）
        final suffix = (isLast && !hasTrailingNewline) ? '' : '\n';
        // 非 UTF-8 主机必须按主机编码写入，否则中文内容到 GBK 主机就是 UTF-8 字节 → 乱码文件
        try {
          await _writeText('$line$suffix');
        } catch (e) {
          abnormalReason.add(L10n.str.ut_5c09d2ebc3(e));
          if (!doneCompleter.isCompleted) doneCompleter.complete();
          break;
        }
        // 每 200 行小延迟，避免 PTY 输入缓冲区溢出
        if (i > 0 && i % 200 == 0) {
          await Future.delayed(const Duration(milliseconds: 5));
        }
      }

      // 4. 发送 Ctrl+D 结束 stdin
      // 终端处于 canonical 模式时，Ctrl+D 只会“提交当前行”：
      // - 内容以 \n 结尾：缓冲区为空，一次 Ctrl+D 即 EOF
      // - 内容不以 \n 结尾：第一次 Ctrl+D 只把残留内容交给 cat，cat 仍在等输入，
      //   必须再发一次 Ctrl+D 才会产生 EOF（否则 cat 永久阻塞直到超时）
      if (!doneCompleter.isCompleted &&
          !(cancelToken?.isCompleted ?? false) &&
          !timedOut) {
        try {
          await _writeText('\x04');
          if (!hasTrailingNewline) {
            await Future.delayed(const Duration(milliseconds: 100));
            if (!doneCompleter.isCompleted) {
              await _writeText('\x04');
            }
          }
        } catch (e) {
          abnormalReason.add(L10n.str.ut_160a20b4b9(e));
          if (!doneCompleter.isCompleted) doneCompleter.complete();
        }
      }

      // 5. 等待 marker / 超时 / 取消。
      // 超时必须复用步骤 0 启动的总超时，而不是再起一个新的 timeout：
      // 内容发送阶段已经耗掉的时间否则会被重复计算，持锁时间翻倍。
      try {
        await Future.any([
          doneCompleter.future,
          timeoutCompleter.future.then((_) => throw TimeoutException('文件写入超时')),
          if (cancelToken != null) cancelToken.future,
        ]);
      } on TimeoutException {
        // marker 已到 = 写入实际完成，超时只是竞态，走正常成功路径。
        if (!markerSeen) {
          final recovered = await verifyShellReady();
          if (!recovered) {
            await _abandonUnverifiedSession(
                expectedGeneration: writeGeneration);
          }
          await sub.cancel();
          _pendingDoneCompleters.remove(doneCompleter);
          stopwatch.stop();
          return CommandResult(
            stdout: buffer.toString(),
            stderr: '',
            exitCode: -1,
            duration: stopwatch.elapsed,
            timedOut: true,
            failureKind: CommandFailureKind.timeout,
            failureReason: '文件写入超时 (${timeout.inSeconds}s)；'
                '${recovered ? '已验证 shell 恢复' : '未能验证进程退出，已关闭 SSH 会话'}',
          );
        }
      } catch (e) {
        if (!markerSeen) {
          final cancelled = cancelToken?.isCompleted ?? false;
          final recovered = cancelled ? await verifyShellReady() : false;
          if (cancelled && !recovered) {
            await _abandonUnverifiedSession(
                expectedGeneration: writeGeneration);
          }
          await sub.cancel();
          _pendingDoneCompleters.remove(doneCompleter);
          stopwatch.stop();
          return CommandResult(
            stdout: buffer.toString(),
            stderr: e.toString(),
            exitCode: -1,
            duration: stopwatch.elapsed,
            failureKind: cancelled
                ? CommandFailureKind.cancelled
                : CommandFailureKind.unknown,
            failureReason: cancelled ? '文件写入已取消' : e.toString(),
          );
        }
      }
      // 取消令牌是正常 complete()，Future.any 不会抛异常，必须在这里显式分流；
      // 否则会落到下方“marker 未出现”的兜底，被当成 unknown 失败。
      // marker 已出现说明写入已完成，取消来得太晚，按成功处理。
      if (!markerSeen && (cancelToken?.isCompleted ?? false)) {
        final recovered = await verifyShellReady();
        if (!recovered) {
          await _abandonUnverifiedSession(expectedGeneration: writeGeneration);
        }
        await sub.cancel();
        _pendingDoneCompleters.remove(doneCompleter);
        stopwatch.stop();
        return CommandResult(
          stdout: buffer.toString(),
          stderr: '',
          exitCode: -1,
          duration: stopwatch.elapsed,
          failureKind: CommandFailureKind.cancelled,
          failureReason: '文件写入已取消',
        );
      }
    } finally {
      await cleanupWrite();
    }

    var rawOutput = buffer.toString();

    // H1 兜底：marker 数字恰压缓冲尾（scanner 等不到数字边界）时按完成补判。
    // marker 带本调用独占的 seq，文件内容恰好以同 seq 形态结尾的概率可忽略。
    if (!markerSeen && ExitMarkerScanner.matchesAtEnd(buffer.tail(), marker)) {
      markerSeen = true;
    }

    if (!markerSeen) {
      // 只有仍是同一条连接时才补发中断，避免打断重连后的新会话。
      if (writeGeneration == _connectionGeneration) {
        _writeTextQuietly('\x03');
        // Ctrl+C 丢弃了命令链末尾的 stty 恢复，这里补一次。
        _writeTextQuietly('[ -n "\$__ai_terminal_stty" ] && '
            'stty "\$__ai_terminal_stty" 2>/dev/null || '
            'stty icrnl inlcr igncr 2>/dev/null\n');
      }
      final reason = abnormalReason.isNotEmpty
          ? abnormalReason.join('; ')
          : (rawOutput.contains(marker) ? 'marker 出现但未触发完成' : '文件写入未完成');
      CommandFailureKind kind = CommandFailureKind.unknown;
      if (reason.contains('syntax error') || reason.contains('PS2')) {
        kind = CommandFailureKind.syntaxError;
      } else if (reason.contains('交互式') || reason.contains('password')) {
        kind = CommandFailureKind.interactivePrompt;
      } else if (reason.contains('channel 已关闭') || reason.contains('断开')) {
        kind = CommandFailureKind.disconnected;
      } else if (reason.contains('Permission denied') ||
          reason.contains('权限')) {
        kind = CommandFailureKind.permissionDenied;
      }
      return CommandResult(
        stdout: rawOutput,
        stderr: '',
        exitCode: -1,
        duration: stopwatch.elapsed,
        failureKind: kind,
        failureReason: reason,
      );
    }

    // 提取退出码（与 scanner 同口径的数字边界，H1）
    final exitCodeRegex = RegExp('${RegExp.escape(marker)}(\\d+)(?:[^\\d]|\$)');
    final match = exitCodeRegex.firstMatch(rawOutput);
    int exitCode = 0;
    if (match != null) {
      exitCode = int.tryParse(match.group(1) ?? '0') ?? 0;
      rawOutput = rawOutput.replaceRange(match.start, match.end, '');
    }

    // 清理输出：回显去除（绕排容忍）+ 精确提示符尾行（H2），
    // 保留 cat/tee 的错误输出（如 "Permission denied"）
    var cleanOutput = stripWrappedEcho(rawOutput, wrappedCommand);
    cleanOutput = stripTrailingPromptLine(cleanOutput).trim();

    // exitCode != 0：cat/tee 写入失败（如磁盘满、SELinux 拒绝）
    // 必须把错误信息透传给调用方，否则 AI 看不到失败原因瞎试
    if (exitCode != 0) {
      // 从 cleanOutput 提取关键错误行
      final errorLine = cleanOutput
          .split('\n')
          .where((l) =>
              l.contains('Permission denied') ||
              l.contains('No space') ||
              l.contains('Read-only') ||
              l.contains('Operation not permitted') ||
              l.contains('denied') ||
              l.contains('error'))
          .join('; ');
      CommandFailureKind kind = CommandFailureKind.unknown;
      if (errorLine.contains('Permission denied') || errorLine.contains('权限')) {
        kind = CommandFailureKind.permissionDenied;
      } else if (errorLine.contains('No space')) {
        kind = CommandFailureKind.unknown;
      }
      return CommandResult(
        stdout: cleanOutput,
        stderr: errorLine.isNotEmpty ? errorLine : 'cat/tee 退出码 $exitCode',
        exitCode: exitCode,
        duration: stopwatch.elapsed,
        failureKind: kind,
        failureReason: errorLine.isNotEmpty
            ? errorLine
            : 'cat/tee 写入失败，退出码 $exitCode。输出: $cleanOutput',
      );
    }

    return CommandResult(
      stdout: '',
      stderr: '',
      exitCode: exitCode,
      duration: stopwatch.elapsed,
    );
  }

  /// POSIX 路径 dirname（不依赖 path 包，避免引入新 import）
  static String _posixDirname(String path) {
    final idx = path.lastIndexOf('/');
    if (idx < 0) return '.';
    if (idx == 0) return '/';
    return path.substring(0, idx);
  }

  /// 一次性执行命令并返回 stdout（不走 PTY，使用 exec channel）
  ///
  /// 用于监控面板等需要轻量、不污染交互式 shell 的场景。
  /// 失败返回空字符串。超时默认 5 秒。
  /// M5：超时/异常必须 close session —— exec channel 不关，远端进程会继续
  /// 跑并泄漏 channel 句柄（R2：谁创建谁清理）。
  @override
  Future<String> runOnce(String command,
      {Duration timeout = const Duration(seconds: 5)}) async {
    if (_client == null || !_isConnected) return '';
    SSHSession? session;
    StreamSubscription<String>? sub;
    final stdoutDone = Completer<void>();
    final output = TailTextBuffer(256 * 1024);
    final stopwatch = Stopwatch()..start();
    try {
      session = await _client!.execute(command).timeout(timeout);
      sub = utf8.decoder.bind(session.stdout.cast<List<int>>()).listen(
        output.write,
        onError: (Object e) {
          if (!stdoutDone.isCompleted) stdoutDone.completeError(e);
        },
        onDone: () {
          if (!stdoutDone.isCompleted) stdoutDone.complete();
        },
      );
      final stderrDone = session.stderr.drain<void>().catchError((_) {});
      final remaining = timeout - stopwatch.elapsed;
      if (remaining <= Duration.zero) throw TimeoutException('SSH runOnce 超时');
      await Future.wait<void>([stdoutDone.future, stderrDone])
          .timeout(remaining);
      return output.toString();
    } catch (e) {
      debugPrint('[SSHService] runOnce 失败 ($command): $e');
      return '';
    } finally {
      await sub?.cancel();
      if (!stdoutDone.isCompleted) stdoutDone.complete();
      session?.close();
    }
  }

  void _writeMultiLineCommand(String command) async {
    final lines = command.split('\n');
    for (int i = 0; i < lines.length; i++) {
      _writeUserInput('${lines[i]}\n');
      if (i == 0 && lines.first.contains('<<')) {
        await Future.delayed(const Duration(milliseconds: 100));
      } else if (i < lines.length - 1) {
        await Future.delayed(const Duration(milliseconds: 30));
      }
    }
  }

  /// 发送原始输入到终端（用于 xterm 输入）
  @override
  void writeToTerminal(String data) {
    if (_session == null || !_isConnected) {
      return;
    }
    _writeUserInput(data);
  }

  // 会话写入队列：非 UTF-8 主机的编码写入必须排队，否则「命令 → 文件内容 → Ctrl+D」
  // 的字节顺序取决于谁先编码完成，文件内容会错位。用户按键与 AI 链路共用这一条队列。
  final OrderedCharsetWriter _charsetWriter = OrderedCharsetWriter();

  /// 编码感知写入：UTF-8 同步执行（零开销零回归），GBK/BIG5 排队异步编码。
  /// ASCII（控制序列、EXITCODE marker）在 GBK/GB18030/Big5 下字节不变，走哪条分支都安全。
  /// 无法 await 的调用点（定时/流回调里的 q、Ctrl+C、Ctrl+D、sudo 应答）用 [_writeTextQuietly]。
  Future<void> _writeText(String text) {
    final session = _session;
    if (session == null) return Future.value();
    return _charsetWriter.write(
      text,
      config.encoding,
      (bytes) => session.write(bytes),
    );
  }

  void _writeTextQuietly(String text) {
    _writeText(text).catchError((Object e) {
      debugPrint('[SSHService] 会话写入失败: $e');
    });
  }

  /// 活性探测钩子，供测试替换成可控的假实现。
  /// 默认走 SSH 传输层 `ping()`（一个 RTT，不进 PTY、不打扰正在跑的命令）。
  @visibleForTesting
  Future<void> Function()? livenessProbeForTesting;

  /// 覆盖静默判定阈值，让看门狗行为能在测试里秒级验证。
  @visibleForTesting
  Duration? silenceLimitForTesting;

  /// 等待期静默多久后主动探一次活。
  ///
  /// 太短会在正常长命令上白发探测，太长等于没有：按命令超时收在 10–30 s，
  /// 保证短命令也能在被判"超时"之前先被判定"断线"。
  @visibleForTesting
  static Duration silenceLimitFor(Duration timeout) {
    final quarter = timeout ~/ 4;
    if (quarter < const Duration(seconds: 10))
      return const Duration(seconds: 10);
    if (quarter > const Duration(seconds: 30))
      return const Duration(seconds: 30);
    return quarter;
  }

  /// 单次探测超时。链路需要两个 RTT（请求+应答），给弱网留余量，
  /// 但必须远小于任何命令超时——探测本身不能变成新的等待源。
  static const Duration _probeTimeout = Duration(seconds: 4);

  /// 连续几次探测无响应才判定断连。单次超时可能是抖动/高 RTT，
  /// 两次才能把"慢"和"死"分开（误判的代价是打断一条正在跑的好命令）。
  static const int _probeFailuresToDrop = 2;

  /// 空闲超过这个再动命令时先验一次活。
  /// 命令连发时不付费（零额外 RTT），只在"停了一阵"后补一次，
  /// 覆盖 app 后台恢复、用户停顿、服务器空闲回收这类"两条命令之间死掉"的场景。
  static const Duration _idleRevalidateGap = Duration(seconds: 30);

  /// 空闲保活轮询周期。每周期最多探一次，且只在"距上次确认存活已超过一个
  /// 周期"时才真发探测——命令连发时轮询到点也会被上面的判定直接短路。
  /// 取 20 s：连续 _probeFailuresToDrop(2) 次无响应即判定断开，最坏约 40–50 s
  /// 就能亮 lost 角标并开始自动重连，明显快于用户下一次敲键才发现。
  static const Duration _idleProbeInterval = Duration(seconds: 20);

  /// 空闲保活心跳日志的最小间隔。
  static const Duration _idleProbeQuietLogGap = Duration(minutes: 2);

  /// 最近一次确认链路可用的时刻（建连成功 / 命令收尾 / 探测成功）。
  /// null = 本次连接还没确认过，下一条命令开工前先验一次活。
  DateTime? _lastConfirmedAliveAt;

  @visibleForTesting
  void confirmAliveForTesting() => _lastConfirmedAliveAt = DateTime.now();

  @visibleForTesting
  void expireAliveConfirmationForTesting() =>
      _lastConfirmedAliveAt = DateTime.now().subtract(const Duration(hours: 1));

  /// 主动探一次活。
  ///
  /// 返回 `true` 表示"链路可用**或无从探测**"——探测失败必须是肯定证据，
  /// 不能拿"没有 client"当断连证据，否则会凭空打断好连接。
  Future<bool> _probeLiveness() async {
    final probe = livenessProbeForTesting;
    if (probe != null) {
      try {
        await probe().timeout(_probeTimeout);
        return true;
      } catch (_) {
        return false;
      }
    }
    final client = _client;
    if (client == null) return true;
    // dartssh2 的 ping() 自己不等超时：半开连接上会一直挂着，必须给它设时限。
    // 但只 .timeout() 不管用——_sendGlobalRequest 在发包前就占好了应答队列的槽位，
    // 放弃等待等于留一个孤儿等待者，之后每条全局请求都会错拿前一题的应答
    // （转发请求会把保活的应答当成自己的端口分配）。所以超时后仍让 ping()
    // 在后台跑到结束，把这一格消费掉；半开连接由传输层报错收场，不会积压。
    final ping = client.ping();
    try {
      await ping.timeout(_probeTimeout);
      return true;
    } catch (_) {
      ping.ignore();
      return false;
    }
  }

  void _writeUserInput(String data) {
    _writeTextQuietly(data);
  }

  /// 启动空闲链路保活。连接建好（含重连）后调用，重复调用只会重置定时器。
  ///
  /// 为什么必须有：命令级看门狗只在命令在途时才探活，两条命令之间的空窗里
  /// 连接死了没人知道。服务器按空闲时长回收会话（ClientAliveInterval/TMOUT）
  /// 正是发生在这个空窗，且往往是静默消失（没有 FIN），`onDone` 不会触发。
  /// Windows 上又设不了每连接的 TCP keepalive 参数（需 SIO_KEEPALIVE_VALS），
  /// 传输层也指望不上；dartssh2 自带的 keepalive 只发探测、失败不断连，且
  /// ping() 无超时，一旦卡住内部 _isPinging 永为 true，之后再也不发。
  /// 结论：空闲探测只能自己来，且必须带超时（见 _probeLiveness）。
  void _startIdleProbe() {
    _idleProbeTimer?.cancel();
    _idleProbeFailures = 0;
    _idleProbeAliveCount = 0;
    _idleProbeAliveLoggedAt = null;
    final interval = idleProbeIntervalForTesting ?? _idleProbeInterval;
    _idleProbeTimer = Timer.periodic(interval, (_) => _probeWhenIdle());
  }

  void _stopIdleProbe() {
    _idleProbeTimer?.cancel();
    _idleProbeTimer = null;
    _idleProbeFailures = 0;
    _idleProbeInFlight = false;
  }

  Future<void> _probeWhenIdle() async {
    // 命令在途（含排队等锁）时让位：那条命令自己有看门狗，别叠探测。
    if (_idleProbeInFlight) return;
    if (_executionMutex.busy) return;
    if (!_isConnected) return;
    if (_client == null && livenessProbeForTesting == null) return;
    // 刚刚确认过活（命令收尾、上次探测成功）就没必要再问一次。
    final lastAlive = _lastConfirmedAliveAt;
    if (lastAlive != null &&
        DateTime.now().difference(lastAlive) < _idleProbeInterval) {
      return;
    }
    _idleProbeInFlight = true;
    final generation = _connectionGeneration;
    final bool alive;
    try {
      alive = await _probeLiveness();
    } finally {
      _idleProbeInFlight = false;
    }
    // R1: 探测跨异步边界，期间可能已 disconnect/重连。拿旧连接的探测结果去
    // 判定新连接（或反过来）都是错的，代际变了就直接丢弃这次结果。
    if (_disposed || generation != _connectionGeneration || !_isConnected) {
      return;
    }
    if (alive) {
      _idleProbeAliveCount++;
      // 只在空闲时记一次心跳：探测成功本身没有任何输出，"没日志"分不清是
      // "探过且活着"还是"根本没探"。活跃使用时命令会把探测挡掉，所以这里
      // 天然只在真空闲期打印，每 _idleProbeQuietLogGap 至多一行。
      final sinceLog = _idleProbeAliveLoggedAt == null
          ? null
          : DateTime.now().difference(_idleProbeAliveLoggedAt!);
      if (sinceLog == null || sinceLog >= _idleProbeQuietLogGap) {
        _idleProbeAliveLoggedAt = DateTime.now();
        debugPrint('[SSHService] 空闲保活探测存活（本次连接累计第 '
            '$_idleProbeAliveCount 次）');
      }
      _idleProbeFailures = 0;
      _lastConfirmedAliveAt = DateTime.now();
      return;
    }
    debugPrint('[SSHService] 空闲探测第 ${_idleProbeFailures + 1} 次无响应'
        '（连续 $_probeFailuresToDrop 次才判死）');
    _idleProbeFailures++;
    if (_idleProbeFailures < _probeFailuresToDrop) return;
    debugPrint(
        '[SSHService] 空闲探测连续 $_idleProbeFailures 次无响应，判定链路已断开');
    _isConnected = false;
    _handleDrop();
  }

  /// 供测试触发一次空闲探测，无需等定时器到点。
  @visibleForTesting
  Future<void> probeWhenIdleForTesting() => _probeWhenIdle();

  @visibleForTesting
  Duration? idleProbeIntervalForTesting;

  void resize(int columns, int rows) {
    // 记下尺寸：断线重连发生在页面之外，新连接的横幅宽度要能从这次实测值继承。
    _ptyColumns = columns;
    _ptyRows = rows;
    _session?.resizeTerminal(columns, rows);
  }

  /// 掉线统一处理：complete 所有等待者（避免 executeAndWait 永久挂起，R1），
  /// 非主动断开时通知上层一次（去重：onError 后通常还跟一个 onDone）。
  void _handleDrop() {
    _isConnected = false;
    _droppedWhileWaiting = true;
    // 链路已断，空闲保活没有探测对象了；重连时 connect() 会重新起一个。
    _stopIdleProbe();
    for (final p in _pendingDoneCompleters) {
      if (!p.isCompleted) p.complete();
    }
    _pendingDoneCompleters.clear();
    if (!_intentionalDisconnect && !_dropNotified) {
      _dropNotified = true;
      try {
        onDisconnected?.call();
      } catch (e) {
        // 上层 UI/自动重连回调异常不能阻断本次掉线清理或向命令等待者传播。
        debugPrint('[SSHService] 掉线回调失败: $e');
      }
    }
  }

  Future<void> disconnect() async {
    _intentionalDisconnect = true;
    _isConnected = false;
    _connecting = false;
    // 先使所有在建 connect 失效，再关闭资源。过期 connect 的 catch/finally
    // 看到代际不同，不会重置状态或关闭较新连接。
    _connectionGeneration++;
    // complete 所有等待者，避免 executeAndWait / writeFileViaPty 永久挂起
    for (final p in _pendingDoneCompleters) {
      if (!p.isCompleted) p.complete();
    }
    _pendingDoneCompleters.clear();
    await _closeResources();
    if (!outputController.isClosed) {
      _addOutput('\r\n${UiText.t('[已断开连接]', '[disconnected]')}\r\n');
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(disconnect());
    unawaited(outputController.close());
    // 转发者随服务一起收：cancel 不触发 onDone，所以外部流在这里显式关闭。
    _externalForwardSub?.cancel();
    _externalForwardSub = null;
    if (!_externalOutput.isClosed) _externalOutput.close();
  }
}
