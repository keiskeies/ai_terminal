import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';
import 'route_observer.dart';
import '../pages/terminal_page.dart';
import '../pages/host_edit_page.dart';
import '../pages/host_list_page.dart';
import '../pages/chat_page.dart';
import '../pages/settings_page.dart';
import '../pages/snippets_page.dart';
import '../pages/runbooks_page.dart';
import '../pages/sftp_page.dart';
import '../pages/audit_log_page.dart';
import '../pages/change_records_page.dart';
import '../pages/host_profiles_page.dart';
import '../pages/managed_jobs_page.dart';
import '../pages/runbook_schedules_page.dart';
import '../pages/host_memory_page.dart';
import '../widgets/host_drafts_panel.dart';
import '../widgets/runbook_drafts_panel.dart';

final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

final GoRouter appRouter = GoRouter(
  navigatorKey: appNavigatorKey,
  initialLocation: '/',
  observers: [appRouteObserver],
  routes: [
    // 首页 - 终端
    GoRoute(
      path: '/',
      builder: (context, state) => const TerminalPage(),
    ),
    // 服务器管理
    GoRoute(
      path: '/hosts',
      builder: (context, state) => const HostListPage(),
    ),
    // 新建主机
    GoRoute(
      path: '/host/edit',
      builder: (context, state) => const HostEditPage(),
    ),
    // 编辑主机
    GoRoute(
      path: '/host/edit/:id',
      builder: (context, state) {
        final id = state.pathParameters['id'];
        return HostEditPage(hostId: id);
      },
    ),
    // 终端页面（SSH 连接）
    GoRoute(
      path: '/terminal/:hostId',
      builder: (context, state) {
        final hostId = state.pathParameters['hostId']!;
        return TerminalPage(hostId: hostId);
      },
    ),
    // AI 聊天页面
    GoRoute(
      path: '/chat',
      builder: (context, state) {
        final hostId = state.uri.queryParameters['hostId'];
        return ChatPage(hostId: hostId);
      },
    ),
    // 设置页面
    GoRoute(
      path: '/settings',
      builder: (context, state) => const SettingsPage(),
    ),
    // AI 模型配置
    GoRoute(
      path: '/settings/ai',
      builder: (context, state) => SettingsPage(initialGroup: 'ai'),
    ),
    // 终端设置（回滚缓冲 / 会话日志 / 快捷键；主题·配色·字号在顶栏外观浮层）
    GoRoute(
      path: '/settings/terminal',
      builder: (context, state) => SettingsPage(initialGroup: 'terminal'),
    ),
    // 安全设置
    GoRoute(
      path: '/settings/security',
      builder: (context, state) => SettingsPage(initialGroup: 'security'),
    ),
    // Agent 设置
    GoRoute(
      path: '/settings/agent',
      builder: (context, state) => SettingsPage(initialGroup: 'agent'),
    ),
    // 联网搜索设置
    GoRoute(
      path: '/settings/web_search',
      builder: (context, state) => SettingsPage(initialGroup: 'web_search'),
    ),
    // MCP 服务器
    GoRoute(
      path: '/settings/mcp',
      builder: (context, state) => SettingsPage(initialGroup: 'mcp'),
    ),
    // 内部规范（用户自维护、注入给 AI 的组织约定）
    GoRoute(
      path: '/settings/knowledge_rules',
      builder: (context, state) =>
          SettingsPage(initialGroup: 'knowledge_rules'),
    ),
    // 主机画像（WP3：持久化环境模型）
    GoRoute(
      path: '/host-profiles',
      builder: (context, state) => const HostProfilesPage(),
    ),
    // 托管后台作业（WP5）
    GoRoute(
      path: '/managed-jobs',
      builder: (context, state) => const ManagedJobsPage(),
    ),
    // 定时 Runbook（WP7）
    GoRoute(
      path: '/runbook-schedules',
      builder: (context, state) => const RunbookSchedulesPage(),
    ),
    // 快捷命令
    GoRoute(
      path: '/snippets',
      builder: (context, state) => const SnippetsPage(),
    ),
    // 运维工作流
    GoRoute(
      path: '/runbooks',
      builder: (context, state) => const RunbooksPage(),
    ),
    // SFTP 文件浏览器
    GoRoute(
      path: '/sftp/:hostId',
      builder: (context, state) {
        final hostId = state.pathParameters['hostId']!;
        return SftpPage(hostId: hostId);
      },
    ),
    // 审计日志
    GoRoute(
      path: '/audit-log',
      builder: (context, state) {
        final hostId = state.uri.queryParameters['hostId'];
        return AuditLogPage(hostId: hostId);
      },
    ),
    // 变更台账
    GoRoute(
      path: '/change-records',
      builder: (context, state) {
        final hostId = state.uri.queryParameters['hostId'];
        return ChangeRecordsPage(hostId: hostId);
      },
    ),
    // 任务完成通知
    GoRoute(
      path: '/settings/notification',
      builder: (context, state) => SettingsPage(initialGroup: 'notification'),
    ),
    // 主机记忆：AI 沉淀的语义事实，按主机浏览/编辑
    GoRoute(
      path: '/host-memory',
      builder: (context, state) => HostMemoryPage(
        initialHostId: state.uri.queryParameters['hostId'],
      ),
    ),
    // 连接草案：AI 起草、等待用户补凭据并保存
    GoRoute(
      path: '/host-drafts',
      builder: (context, state) => const HostDraftsPanel(),
    ),
    // 工作流草案：AI 起草、等待用户确认后写入模板库
    GoRoute(
      path: '/runbook-drafts',
      builder: (context, state) => const RunbookDraftsPanel(),
    ),
  ],
);
