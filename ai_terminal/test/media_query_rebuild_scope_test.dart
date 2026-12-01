// 键盘弹收为什么卡：aspect-less 的 MediaQuery.of 让元素订阅了全部 aspect。
//
// 判据是「谁被重建」，不是「谁变慢」。`MediaQuery` 是 InheritedModel：
// `MediaQuery.of(context)` 以 null aspect 注册依赖，按 Flutter 的语义，未指定
// aspect 的依赖在 model 任何一部分变化时都会无条件重建；而 `MediaQuery.sizeOf`
// 只订阅 size 这一个 aspect。键盘弹收动画每帧只改 viewInsets，所以只读尺寸的
// 元素本不该动 —— 终端页原先正是在页面 element 上用 `MediaQuery.of` 读
// orientation/size，于是每帧重建整页（含 Agent 消息列表），内容一多就肉眼可见地卡。
// 这里把这条不变式钉住：只改 viewInsets 时，aspect-less 的那个必须重建（证明用例
// 真的在动 viewInsets 并且判定有牙），`sizeOf` 的那个必须一次都不重建。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const aspectlessKey = Key('aspectless');
const scopedKey = Key('scoped');

class _Probe extends StatelessWidget {
  const _Probe({super.key, required this.aspectless});
  final bool aspectless;

  @override
  Widget build(BuildContext context) {
    // 两者都只要 size；差别只在注册依赖的方式
    // ignore: unused_local_variable
    final w = aspectless
        ? MediaQuery.of(context).size.width
        : MediaQuery.sizeOf(context).width;
    return const SizedBox(width: 8, height: 8);
  }
}

void main() {
  testWidgets('只改 viewInsets 时 sizeOf 的使用者不重建，aspect-less 的必重建',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: ColoredBox(
        color: Color(0xFF000000),
        child: Column(children: [
          _Probe(key: aspectlessKey, aspectless: true),
          _Probe(key: scopedKey, aspectless: false),
        ]),
      ),
    ));
    await tester.pump();

    final rebuilt = <String, int>{};
    void note(Element element, bool builtOnce) {
      if (element.widget is! _Probe) return;
      final k = (element.widget as _Probe).aspectless ? 'aspectless' : 'scoped';
      rebuilt[k] = (rebuilt[k] ?? 0) + 1;
    }

    debugOnRebuildDirtyWidget = note;
    // 模拟 IME 顶起 300px 的动画过程：每帧只动 viewInsets
    for (var i = 1; i <= 10; i++) {
      tester.view.viewInsets = FakeViewPadding(bottom: 30.0 * i);
      tester.binding.handleMetricsChanged();
      await tester.pump();
    }
    debugOnRebuildDirtyWidget = null;

    expect(rebuilt['aspectless'], greaterThan(0),
        reason: '前置条件没成立：viewInsets 的变化根本没派发到位，判定无效');
    expect(rebuilt['scoped'], isNull,
        reason: '只改 viewInsets 却重建了只读 size 的元素 = 又退化成订阅全部 aspect');
  });
}
