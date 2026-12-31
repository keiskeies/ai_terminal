import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'core/theme.dart';
import 'core/router.dart';
import 'core/db_init.dart';
import 'core/credentials_store.dart';
import 'core/l10n_holder.dart';
import 'l10n/app_localizations.dart';
import 'providers/app_providers.dart';
import 'providers/runbook_scheduler_provider.dart';
import 'services/provider_config_service.dart';
import 'services/ai_endpoint_migration.dart';
import 'services/change_window_service.dart';
import 'services/notification_service.dart';
import 'services/conversation_service.dart';
import 'services/agent_logger.dart';
import 'services/ssh_connection_pool.dart';
import 'services/crash_reporter.dart';
import 'services/health_check_service.dart';
import 'services/mcp_manager.dart';
import 'core/builtin_runbooks.dart';
import 'core/startup_stages.dart';
import 'core/security/ssh_host_key_verifier.dart';
import 'pages/database_startup_failure_page.dart';
import 'widgets/ssh_host_key_dialog.dart';

/// 供启动完成后的非阻塞提示（SnackBar）使用；MaterialApp 以该 key 挂载 ScaffoldMessenger。
final GlobalKey<ScaffoldMessengerState> appScaffoldMessengerKey =
    GlobalKey<ScaffoldMessengerState>();

/// 在首屏非阻塞展示启动阶段失败产生的警告。
void _showStartupWarnings(List<String> warnings) {
  if (warnings.isEmpty) return;
  final messenger = appScaffoldMessengerKey.currentState;
  if (messenger == null) {
    debugPrint('[Startup] ScaffoldMessenger 尚未就绪，无法展示启动警告: $warnings');
    return;
  }
  messenger.showSnackBar(
    SnackBar(
      content: Text(warnings.join('\n')),
      duration: const Duration(seconds: 8),
      behavior: SnackBarBehavior.floating,
    ),
  );
}

void main() {
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(
      <String>['MiSans'],
      'MiSans Font Intellectual Property License Agreement\n'
      'Copyright © 2020-2023 Beijing Xiaomi Mobile Software Co., Ltd. All Rights Reserved.\n\n'
      'MiSans is free for personal and commercial use, including embedding in software. '
      'The software must specifically indicate that it uses MiSans fonts; the fonts must not be '
      'modified, rented, sublicensed or redistributed separately; the copyright notice and the '
      'license agreement must be retained.\n\n'
      '本应用使用 MiSans 字体。MiSans 可免费商用并允许嵌入软件，但须注明使用了 MiSans 字体，'
      '不得修改或单独再分发字体，并保留版权声明与本许可协议。\n\n'
      'Full agreement: https://hyperos.mi.com/font-download/MiSans字体知识产权许可协议.pdf',
    );
  });

  // Inter / Roboto Mono：SIL Open Font License 1.1（全文随包打包在 assets/fonts/*/OFL.txt）。
  for (final entry in const <String, String>{
    'Inter': 'assets/fonts/Inter/OFL.txt',
    'Roboto Mono': 'assets/fonts/RobotoMono/OFL.txt',
  }.entries) {
    LicenseRegistry.addLicense(() async* {
      final text = await rootBundle.loadString(entry.value);
      yield LicenseEntryWithLineBreaks(<String>[entry.key], text);
    });
  }

  // 全局异常兜底：捕获所有未处理的异步异常，防止 app 直接崩溃
  // 涉及服务器操作的软件不能因单个异常而崩溃，必须有兜底机制
  runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();

    // P2-8: CrashReporter 初始化（独立 crash.log，与 agent.log 分离提高信噪比）
    // 必须在其他初始化之前完成，否则后续 init 失败时无法记录到 crash 文件
    await crashReporter.init().catchError((e) {
      debugPrint('[main] CrashReporter 初始化失败: $e');
    });

    // Flutter framework 异常（Widget build/布局溢出等）— 记录日志 + 写入 crash.log
    FlutterError.onError = (details) {
      FlutterError.presentError(details);
      try {
        // 栈只进 crash.log：agent.log 里每条异常压 20 行栈会把整份日志淹掉
        agentLogger.error(
            'FlutterError', '框架异常: ${details.exception}（栈见 crash.log）');
      } catch (_) {}
      // P2-8: 同步写入 crash.log（独立于 agentLogger，保证结构化字段）
      crashReporter
          .report(
        details.exception,
        details.stack,
        context: 'FlutterError',
      )
          .catchError((e) {
        debugPrint('[main] crashReporter 写入失败: $e');
      });
    };

    // 先加载 OS 主密钥（不依赖 DB），用于桌面端 SQLCipher 全库加密。
    // 移动端由 DatabaseKeyManager 从 Keystore/Keychain 取随机密钥。
    try {
      await CredentialsStore.loadMasterKey();
      await DbInit.init();
    } catch (e, st) {
      agentLogger.error('DbInit', '数据库初始化失败: $e（栈见 crash.log）');
      unawaited(crashReporter.report(e, st, context: 'DbInit.init'));
      runApp(DatabaseStartupFailureApp(error: e, stackTrace: st));
      return;
    }
    // 非关键服务初始化：逐个隔离，失败只记录日志并收集警告，不阻断后续阶段。
    // 关键引导（主密钥、数据库）已在上面单独处理；这里任何阶段抛出都不应白屏。
    final startupWarnings = await runStartupStages(
      [
        const StartupStage(
          id: 'DbInit.reloadCaches',
          warning: '本地数据加载失败，部分数据可能未显示',
          run: DbInit.reloadCaches,
        ),
        const StartupStage(
          id: 'BuiltinRunbooks.initBuiltin',
          warning: '内置运维工作流模板加载失败',
          run: BuiltinRunbooks.initBuiltin,
        ),
        const StartupStage(
          id: 'CredentialsStore.init',
          warning: '凭据存储初始化失败',
          run: CredentialsStore.init,
        ),
        const StartupStage(
          id: 'ProviderConfigService.init',
          warning: '模型配置加载失败',
          run: ProviderConfigService.init,
        ),
        const StartupStage(
          id: 'AIEndpointsMigration.migrateIfNeeded',
          warning: '旧模型配置迁移失败',
          run: AIEndpointsMigration.migrateIfNeeded,
        ),
        const StartupStage(
          id: 'ChangeWindowService.load',
          warning: '变更窗口设置加载失败',
          run: ChangeWindowService.load,
        ),
        const StartupStage(
          id: 'NotificationService.load',
          warning: '通知设置加载失败',
          run: NotificationService.load,
        ),
      ],
      onError: (error, stackTrace, stage) {
        agentLogger.error('Startup', '${stage.id} 失败: $error（栈见 crash.log）');
        unawaited(crashReporter
            .report(error, stackTrace, context: 'Startup.${stage.id}')
            .catchError((e) {
          debugPrint('[Startup] crashReporter 写入失败: $e');
        }));
      },
    );

    // P2-8: 启动健康检查服务（每 5 分钟检查磁盘可写性 + SSH 池活性）
    // 发现异常通过 agentLogger 输出 WARN/ERROR，不阻塞主流程
    healthCheckService.start();

    // 注册应用生命周期监听：在退出时刷盘，避免丢失未持久化的对话/日志
    // AppLifecycleObserver 通过 WidgetsBinding.instance.addObserver 持有引用，不会被 GC
    AppLifecycleObserver();

    // 必须在 runApp 之前注册 SSH 主机密钥确认 handler，且早于任何 MCP/SSH 连接。
    // 首帧未就绪（currentContext == null）时返回明确拒绝，而不是抛未捕获异常。
    SshHostKeyPromptService.setHandler((request) {
      final context = appNavigatorKey.currentContext;
      if (context == null) {
        agentLogger.warn('SshHostKey', '主机密钥确认界面尚未就绪，已拒绝本次连接');
        return Future.value(const SshHostKeyPromptResponse.reject(
            errorMessage: '当前没有可用的主机密钥确认界面'));
      }
      return showSshHostKeyDialog(context, request);
    });

    runApp(const ProviderScope(child: AISTerminalApp()));

    // 首屏就绪后非阻塞展示启动警告（SnackBar，不挡主界面）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _showStartupWarnings(startupWarnings);
    });

    // MCP 服务器后台加载/连接，不阻塞首屏；必须在 handler 注册和 runApp 之后。
    unawaited(McpManager.instance.init());
  }, (error, stack) {
    // Zone 级异常兜底：所有未被 try/catch 捕获的异步异常都到这里
    // 记录到 agent 日志而非让 app 崩溃，确保用户操作不中断
    try {
      debugPrint('[ZONE] 未捕获异常: $error\n$stack');
      // 同上：栈进 crash.log，日志里只留一行，避免同一条异常刷满日志
      agentLogger.error('Zone', '未捕获异常: $error（栈见 crash.log）');
    } catch (_) {
      // agentLogger 本身不可用时，只能 debugPrint
      debugPrint('[ZONE] agentLogger 不可用: $error');
    }
    // P2-8: 同步写入 crash.log（独立于 agentLogger，保证结构化字段）
    crashReporter
        .report(
      error,
      stack,
      context: 'Zone',
    )
        .catchError((e) {
      debugPrint('[ZONE] crashReporter 写入失败: $e');
    });
  });
}

/// 监听应用退出，确保延迟写入的数据落盘
class AppLifecycleObserver with WidgetsBindingObserver {
  AppLifecycleObserver() {
    WidgetsBinding.instance.addObserver(this);
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) async {
    // paused: app 切到后台 — 同步刷盘所有 Hive box（不关闭，可能还会回到前台）
    //   这样即使系统随后杀进程（detached 无时间执行），数据已安全落盘
    // detached: app 即将销毁 — 最后兜底刷盘 + 关闭 Hive
    // resumed: app 回到前台 — 检查 SSH/AI 任务是否还活着
    if (state == AppLifecycleState.resumed) {
      // 后台→前台：iOS/Android 在后台时会挂起网络连接
      // SSH socket 可能已被服务端超时关闭，但 onDone 回调可能未触发（假连接）
      // AI 流式连接可能已死，但看门狗定时器被挂起未触发超时
      // 这里无法直接访问 AgentNotifier（由 Riverpod 管理），
      // 但 Hive 和 agentLogger 已在 paused 时刷盘，数据安全
      // SSH/任务的活性检测由各服务自身的超时和心跳机制兜底
    } else if (state == AppLifecycleState.paused) {
      // 系统可能在毫秒级内挂起进程，每个操作加 3 秒超时确保后续操作能执行
      try {
        await ConversationService()
            .flushAll()
            .timeout(const Duration(seconds: 3));
      } catch (e) {
        debugPrint('[AppLifecycle] flushAll 失败: $e');
      }
      try {
        await agentLogger.flush().timeout(const Duration(seconds: 2));
      } catch (e) {
        debugPrint('[AppLifecycle] agentLogger.flush 失败: $e');
      }
      // SQLite WAL 自动刷盘，无需手动 flush
    } else if (state == AppLifecycleState.detached) {
      try {
        await ConversationService()
            .flushAll()
            .timeout(const Duration(seconds: 3));
      } catch (e) {
        debugPrint('[AppLifecycle] flushAll 失败: $e');
      }
      try {
        await agentLogger.flush().timeout(const Duration(seconds: 2));
      } catch (e) {
        debugPrint('[AppLifecycle] agentLogger.flush 失败: $e');
      }
      // 释放所有 SSH 连接，防止连接泄漏
      try {
        await SSHConnectionPool.dispose().timeout(const Duration(seconds: 2));
      } catch (e) {
        debugPrint('[AppLifecycle] SSHConnectionPool.dispose 失败: $e');
      }
      // 关闭 MCP HTTP 连接并终止 stdio 子进程
      try {
        await McpManager.instance
            .shutdown()
            .timeout(const Duration(seconds: 3));
      } catch (e) {
        debugPrint('[AppLifecycle] McpManager.dispose 失败: $e');
      }
      try {
        await DbInit.close().timeout(const Duration(seconds: 3));
      } catch (e) {
        debugPrint('[AppLifecycle] DbInit.close 失败: $e');
      }
      // P2-8: 停止健康检查定时器（避免 detached 后仍占用资源）
      try {
        await healthCheckService.stop().timeout(const Duration(seconds: 1));
      } catch (e) {
        debugPrint('[AppLifecycle] healthCheckService.stop 失败: $e');
      }
    }
  }
}

class AISTerminalApp extends ConsumerWidget {
  const AISTerminalApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // WP7: 启动定时 Runbook 调度（App 运行期间有效；桌面端优先）
    ref.watch(runbookSchedulerProvider);
    final settings = ref.watch(settingsProvider);
    final themeModeStr = settings['themeMode'] as String? ?? 'dark';

    ThemeMode themeMode;
    switch (themeModeStr) {
      case 'light':
        themeMode = ThemeMode.light;
        break;
      case 'system':
        themeMode = ThemeMode.system;
        break;
      default:
        themeMode = ThemeMode.dark;
    }

    // 读取用户选择的语言：null/'system' 跟随系统，其他为语言代码
    final localeStr = settings['locale'] as String?;
    Locale? locale;
    if (localeStr != null && localeStr != 'system') {
      locale = Locale(localeStr);
    }

    return MaterialApp.router(
      title: 'AI Terminal',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      darkTheme: AppTheme.darkTheme,
      themeMode: themeMode,
      locale: locale,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [
        Locale('zh'),
        Locale('en'),
        Locale('ja'),
        Locale('ko'),
        Locale('de'),
        Locale('fr'),
        Locale('ru'),
        Locale('es'),
        Locale('pt'),
        Locale('ar'),
        Locale('it'),
        Locale('hi'),
        Locale('th'),
        Locale('vi'),
      ],
      routerConfig: appRouter,
      scaffoldMessengerKey: appScaffoldMessengerKey,
      builder: (context, child) {
        // 每次路由重建时更新全局 L10n holder，让非 Widget 类也能访问本地化字符串
        // 语言切换后 context 会重建，此处会同步更新
        final l10n =
            Localizations.of<AppLocalizations>(context, AppLocalizations);
        if (l10n != null) L10n.setup(l10n);
        return child!;
      },
    );
  }
}