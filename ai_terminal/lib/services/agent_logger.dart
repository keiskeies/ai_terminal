import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/tail_text_buffer.dart';

/// Agent 日志记录器
///
/// 性能优化要点：
/// 1. 使用循环缓冲区（Queue）替代 List + removeAt(0)，避免 O(n) 移动
/// 2. 文件写入改为异步 + 批量缓冲（500ms 聚合一次），避免每条日志都同步 IO
/// 3. 控制台输出改用 debugPrint（release 模式自动禁用），并按级别过滤
/// 4. 提供同步 getLogs() 用于 UI 读取，避免 UI 卡顿
class AgentLogger {
  static final AgentLogger _instance = AgentLogger._internal();
  factory AgentLogger() => _instance;
  AgentLogger._internal() : _logFile = null {
    // 异步初始化日志文件，避免阻塞启动
    _initLogFileAsync();
  }

  /// 循环缓冲区：入队 O(1)，超出容量时 removeFirst O(1)
  final Queue<String> _logs = Queue();
  static const int _maxLogs = 1000;

  File? _logFile;

  /// 当前日志路由的 hostId（由 AgentNotifier 在切换 host 时设置）
  /// 订阅器据此将日志写入对应会话，避免多 host 串台
  String? currentHostId;

  /// 任务执行期间通过 Zone 携带 conversationId。同一服务器可能同时有多个
  /// tab 在跑任务，仅靠 [currentHostId] 无法区分该写进哪个会话。
  static final Object _conversationZoneKey = Object();

  /// 在指定会话的日志作用域内执行 [body]。
  /// 异步任务中的 await / Timer / 子任务会继承该 Zone，从而把日志写回
  /// 任务开始时所在的会话，而不是 host 当前 active 会话。
  Future<T> runWithConversation<T>(
    String? conversationId,
    Future<T> Function() body,
  ) {
    if (conversationId == null) return body();
    return runZoned(
      body,
      zoneValues: {_conversationZoneKey: conversationId},
    );
  }

  /// 文件写入缓冲区：聚合多条件日志一次性异步写入。与 UI 循环队列独立，
  /// 文件初始化失败或磁盘持续报错时也必须有界，只保留最新内容。
  final TailTextBuffer _fileBuffer = TailTextBuffer(_maxFileBufferChars ~/ 2);
  static const int _maxFileBufferChars = 1024 * 1024;
  int _droppedFileChars = 0;
  int _droppedFileEntries = 0;
  int get droppedFileChars => _droppedFileChars;
  int get droppedFileEntries => _droppedFileEntries;

  void _appendFileBuffer(String entry) {
    final before = _fileBuffer.length;
    _fileBuffer.write(entry);
    final retained = _fileBuffer.length;
    final dropped = before + entry.length - retained;
    if (dropped > 0) {
      _droppedFileChars += dropped;
      _droppedFileEntries++;
      debugPrint('[AgentLogger] 文件写缓冲已满，丢弃最旧 $dropped 字符；'
          '累计丢弃 $_droppedFileChars 字符/$_droppedFileEntries 次');
    }
  }

  /// 取走缓冲区尾部内容并清空。
  /// TailTextBuffer 内部允许增长到上限的 2× 才裁剪，[toString] 只返回尾部；
  /// 直接 clear 会把超出部分悄悄丢掉，必须在这里显式记账。
  String _takeFileBuffer() {
    final pending = _fileBuffer.toString();
    final discarded = _fileBuffer.length - pending.length;
    if (discarded > 0) {
      _droppedFileChars += discarded;
      _droppedFileEntries++;
      debugPrint('[AgentLogger] 刷盘截断保留尾部，丢弃最旧 $discarded 字符；'
          '累计丢弃 $_droppedFileChars 字符/$_droppedFileEntries 次');
    }
    _fileBuffer.clear();
    return pending;
  }

  Timer? _flushTimer;
  bool _fileWriting = false;

  /// 连续写失败次数：失败后按指数退避重排，避免尾部日志要等下一次 log 才落盘，
  /// 也避免磁盘持续故障时每 500ms 空转。
  int _flushFailures = 0;
  Completer<void>? _fileWriteDone;
  final Completer<void> _initDone = Completer<void>();

  /// 控制台输出级别控制（避免 release 模式下大量 print 阻塞）
  /// 仅在 debug 模式输出 INFO/DEBUG，WARN/ERROR 始终输出
  static bool get _isDebugMode {
    bool inDebugMode = false;
    assert(() {
      inDebugMode = true;
      return true;
    }());
    return inDebugMode;
  }

  /// 异步初始化日志文件：写入应用文档目录（持久化），append 模式
  Future<void> _initLogFileAsync() async {
    try {
      final dir = await getApplicationSupportDirectory();
      _logFile = File('${dir.path}/agent.log');
      // 启动时写入分隔标记（append 模式，保留历史日志）
      await _logFile!.writeAsString(
        '\n=== Agent Log Started ${DateTime.now()} ===\n',
        mode: FileMode.append,
      );
    } catch (e) {
      debugPrint('[AgentLogger] 日志文件初始化失败: $e');
    } finally {
      if (!_initDone.isCompleted) _initDone.complete();
    }
  }

  /// 单条日志消息进入环形缓冲 / 文件缓冲 / 会话日志前的最长字符数。
  ///
  /// sqflite 的 `DatabaseException.toString()` 会把整行 SQL 的参数（例如
  /// conversations 整行 JSON：全部消息 + 最多 2000 条 agentLogs）拼进错误文本。
  /// 只读库时每次写失败都会产生一条几十万字符的「日志」，1000 条的环形缓冲
  /// 立刻膨胀到 GB 级，文件缓冲与 debugPrint 也被拖垮。截断后仍保留开头的
  /// 错误类型与原因，足够定位问题。
  static const int _maxMessageChars = 4096;

  /// 连续重复的同一条日志合并计数（`level + tag + message` 相同，时间戳不参与）。
  /// 数据库/磁盘持续故障时同一条错误可能每 500ms 冒一次，逐条落盘既填满
  /// 环形缓冲又把会话日志撑爆；合并后只在下次刷盘或出现新日志时补记一行。
  String? _lastDedupKey;
  int _repeatCount = 0;

  static String _capMessage(String message) {
    if (message.length <= _maxMessageChars) return message;
    var end = _maxMessageChars;
    // 不把代理对劈成孤立的高位代理
    final unit = message.codeUnitAt(end - 1);
    if (unit >= 0xD800 && unit <= 0xDBFF) end--;
    return '${message.substring(0, end)}…[已截断 ${message.length - end} 字符]';
  }

  void log(String level, String tag, String message) {
    final capped = _capMessage(message);
    final dedupKey = '$level\x1f$tag\x1f$capped';
    if (dedupKey == _lastDedupKey) {
      _repeatCount++;
      return;
    }
    _emitRepeatSummary();
    _lastDedupKey = dedupKey;
    _record(level, tag, capped);
  }

  /// 把被合并的重复次数补记为一条 WARN（有重复时才产生）
  void _emitRepeatSummary() {
    final repeats = _repeatCount;
    if (repeats <= 0) return;
    _repeatCount = 0;
    _record('WARN', 'AgentLogger', '同上一条日志又重复 $repeats 次（已合并）');
    _scheduleFlush();
  }

  void _record(String level, String tag, String message) {
    final timestamp = DateTime.now();
    final logEntry = '[$timestamp] [$level] [$tag] $message';

    // 入队循环缓冲区
    _logs.addLast(logEntry);
    if (_logs.length > _maxLogs) _logs.removeFirst();

    // 控制台输出：release 模式只输出 WARN/ERROR，debug 模式全量
    if (level == 'WARN' || level == 'ERROR' || _isDebugMode) {
      debugPrint(logEntry);
    }

    // 文件写入：缓冲聚合，500ms 刷一次
    _appendFileBuffer('$logEntry\n');
    _scheduleFlush();

    // 通知订阅者（会话持久化层订阅，将日志写入对应 Conversation）
    // 复制监听器列表避免回调中修改列表导致并发问题
    if (_listeners.isNotEmpty) {
      final conversationId = Zone.current[_conversationZoneKey] as String?;
      final listeners = List<
          void Function(String, String, String, DateTime, String?,
              String?)>.from(_listeners);
      for (final l in listeners) {
        try {
          l(level, tag, message, timestamp, currentHostId, conversationId);
        } catch (e) {
          debugPrint('[AgentLogger] 日志监听器异常: $e');
        }
      }
    }
  }

  /// 调度异步刷盘（500ms 内的多条日志合并为一次 IO）
  void _scheduleFlush({Duration delay = const Duration(milliseconds: 500)}) {
    if (_flushTimer != null) return;
    _flushTimer = Timer(delay, _flushToFile);
  }

  Future<void> _flushToFile() async {
    _flushTimer = null;
    if (_fileWriting) {
      // 上一次还没写完，重新调度
      _scheduleFlush();
      return;
    }
    final file = _logFile;
    if (file == null || _fileBuffer.length == 0) {
      // 初始化失败时不清空：统一由 _appendFileBuffer 限长并记录丢弃诊断。
      return;
    }

    final pending = _takeFileBuffer();
    _fileWriting = true;
    final writeDone = Completer<void>();
    _fileWriteDone = writeDone;
    try {
      await file.writeAsString(pending, mode: FileMode.append, flush: false);
      _flushFailures = 0;
      // 日志轮转：文件超过 5MB 时保留尾部 2MB，防止无限增长
      await _rotateIfNeeded(file);
    } catch (e) {
      _flushFailures++;
      debugPrint('[AgentLogger] 日志文件写入失败: $e');
      // 写失败的旧内容不能把等待期间新产生的日志挤掉：先旧后新重新合并，
      // TailTextBuffer 只保留最新的有限尾部。
      final newer = _takeFileBuffer();
      _appendFileBuffer(pending);
      _appendFileBuffer(newer);
      // 失败后必须自己重排：否则尾部日志要等下一次 log() 才可能落盘。
      final shift = _flushFailures > 6 ? 6 : _flushFailures;
      final backoffMs = 500 * (1 << shift);
      _scheduleFlush(
          delay: Duration(milliseconds: backoffMs > 30000 ? 30000 : backoffMs));
    } finally {
      _fileWriting = false;
      if (identical(_fileWriteDone, writeDone)) _fileWriteDone = null;
      if (!writeDone.isCompleted) writeDone.complete();
    }
  }

  /// 日志文件轮转：超过 5MB 时保留尾部 2MB
  static const int _maxLogSize = 5 * 1024 * 1024; // 5MB
  static const int _keepLogSize = 2 * 1024 * 1024; // 2MB

  Future<void> _rotateIfNeeded(File file) async {
    try {
      final size = await file.length();
      if (size < _maxLogSize) return;
      // 原子轮转：先写临时文件再 rename，防止 truncate 和 writeFrom 之间崩溃导致日志清空
      final tail = await file.open(mode: FileMode.read);
      List<int> tailBytes;
      try {
        await tail.setPosition(size - _keepLogSize);
        tailBytes = await tail.read(_keepLogSize);
      } finally {
        await tail.close();
      }
      final tmpFile = File('${file.path}.tmp');
      await tmpFile.writeAsBytes(tailBytes, flush: true);
      await tmpFile.rename(file.path);
    } catch (e) {
      debugPrint('[AgentLogger] 日志轮转失败: $e');
    }
  }

  void debug(String tag, String message) => log('DEBUG', tag, message);
  void info(String tag, String message) => log('INFO', tag, message);
  void warn(String tag, String message) => log('WARN', tag, message);
  void error(String tag, String message) => log('ERROR', tag, message);

  /// 返回日志副本（正序：最早在前，最新在后，UI 滚动到底部看最新）
  List<String> getLogs() => _logs.toList(growable: false);

  String getLogsAsString() => _logs.join('\n');

  // ═══════════════════════════════════════════
  // 日志订阅：供会话持久化层订阅，将日志写入对应 Conversation
  // ═══════════════════════════════════════════
  final List<
      void Function(
          String level,
          String tag,
          String message,
          DateTime timestamp,
          String? hostId,
          String? conversationId)> _listeners = [];

  /// 订阅日志写入事件（返回取消订阅的函数）
  /// 回调参数 hostId 是日志产生时的当前 hostId；conversationId 是任务通过
  /// [runWithConversation] 绑定的会话 id，存在时优先按会话路由。
  void Function() subscribe(
      void Function(String level, String tag, String message,
              DateTime timestamp, String? hostId, String? conversationId)
          listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  /// 确保所有缓冲日志刷盘（应用退出时调用）
  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    await _initDone.future;
    while (_fileWriteDone != null) {
      await _fileWriteDone!.future;
    }
    await _flushToFile();
  }
}

final agentLogger = AgentLogger();
