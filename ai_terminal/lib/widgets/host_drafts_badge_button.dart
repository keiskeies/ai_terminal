import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../services/daos.dart';

/// 连接草案入口按钮：带待处理数量角标。
///
/// 草案可能有 0 条——此时按钮仍保留（用户需要能进去看"空态说明"与历史），
/// 只是不显示角标。
class HostDraftsBadgeButton extends ConsumerStatefulWidget {
  const HostDraftsBadgeButton({super.key});

  @override
  ConsumerState<HostDraftsBadgeButton> createState() =>
      _HostDraftsBadgeButtonState();
}

class _HostDraftsBadgeButtonState extends ConsumerState<HostDraftsBadgeButton> {
  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final count = HostDraftsDao.cached.length;
    return IconButton(
      tooltip: UiText.t('连接草案', 'Connection drafts'),
      onPressed: () => context.push('/host-drafts'),
      icon: Stack(
        clipBehavior: Clip.none,
        children: [
          const Icon(Icons.playlist_add_outlined),
          if (count > 0)
            Positioned(
              right: -6,
              top: -4,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                constraints: const BoxConstraints(minWidth: 14),
                decoration: BoxDecoration(
                  // v4 角标：方角 rXSmall + run 底 + onAccent 墨色，不再用圆角胶囊。
                  color: tc.run,
                  borderRadius: BorderRadius.circular(rXSmall),
                ),
                child: Text(
                  count > 99 ? '99+' : '$count',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      color: tc.onAccent,
                      fontSize: fMini,
                      fontWeight: FontWeight.w700,
                      fontFeatures: kTabularFigures),
                ),
              ),
            ),
        ],
      ),
    );
  }
}