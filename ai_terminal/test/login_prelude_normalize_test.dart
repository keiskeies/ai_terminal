// 建连期暂存的远端登录信息 → 补发文本的归一化规则。
//
// 补发块落在屏幕上要满足三件事，全靠这一个纯函数保证，所以逐条钉住：
//  1) 行尾统一 CRLF —— 裸 `\n` 只下移不回列首，整块会斜成阶梯；
//  2) 转义序列之后的内容一律不重放 —— 那是已被清屏抹掉的旧标题与旧提示符；
//  3) 末尾悬挂的提示符要丢掉 —— 无色 PS1 是纯文本，第 2 条那道 ESC 闸拦不住，
//     留着就和补发之后交回的提示符重复一遍（用户看到的第二个 `user@host:~$ `）。
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/services/ssh_service.dart';

const motd = '\r\nLinux i78750k 6.12.115+deb13.1-amd64 x86_64\r\n'
    'The programs included with the Debian GNU/Linux system are free software;\n'
    'individual files in /usr/share/doc/*/copyright.\n\n'
    'Debian GNU/Linux comes with ABSOLUTELY NO WARRANTY\r\r\n';
const lastLogin = 'Last login: Mon Nov 30 11:28:15 2026 from 192.168.1.10';

const warranty = 'Debian GNU/Linux comes with ABSOLUTELY NO WARRANTY';

void main() {
  test('裸换行补齐成 CRLF，空行留着，悬挂回车不重复', () {
    final out = normalizeLoginPrelude('$motd$lastLogin\r\r\n');
    expect(out, contains('free software;\r\nindividual files'));
    expect(out, contains('copyright.\r\n\r\nDebian GNU/Linux comes'));
    // `\r\r\n` 归一成一个 CRLF：先展开 CR 会凭空多出一行空行。
    expect(out.contains('\r\r'), isFalse);
    expect(out, endsWith(lastLogin));
  });

  test('转义序列之后的旧标题与旧提示符不重放', () {
    final out = normalizeLoginPrelude(
        '$motd$lastLogin\r\r\n\x1b[?2004h\x1b]0;cjm@fakebox: ~\x07cjm@fakebox:~\$ ');
    expect(out, isNot(contains('\x1b')));
    expect(out, isNot(contains('cjm@fakebox')));
    expect(out, endsWith(lastLogin));
  });

  test('无色 PS1 的悬挂提示符被丢掉，不再是屏幕上的第二个提示符', () {
    // 真机上 PS1 没有颜色时，`user@host:~\$ ` 整段是纯文本，跟在 Last login 后面
    // 且不带换行 —— ESC 那道闸看不见它。
    final out = normalizeLoginPrelude(
        '$motd$lastLogin\r\ncjm@i78750k:~\$ ');
    expect(out, isNot(contains('cjm@i78750k')),
        reason: '悬挂提示符必须整段丢掉，否则补发块自己就带一个提示符');
    expect(out, endsWith(lastLogin));
  });

  test('root 的 # 与其它以 > 收尾的提示符同样算提示符', () {
    // 这几段没有 Last login 那一行，悬挂末行就是唯一未收尾的文本，判定只看末字符。
    expect(normalizeLoginPrelude('$motd\$root@server:/# '), endsWith(warranty));
    expect(normalizeLoginPrelude('$motd\$cjm@fakebox ~/dev > '),
        endsWith(warranty));
    expect(normalizeLoginPrelude('$motd\$root@server:/# '),
        isNot(contains('root@server')));
  });

  test('悬挂末行不像提示符时保留：那是内容，不是提示符', () {
    // 有些 motd 结尾就是一句不带换行的话（`Have a nice day!`），丢了等于少一行。
    final out = normalizeLoginPrelude('$motd\$Have a nice day!');
    expect(out, endsWith('Have a nice day!'));
  });

  test('转义序列在最前面（纯彩色提示符，没有 MOTD）时补发块为空', () {
    expect(normalizeLoginPrelude('\x1b[?2004h\x1b[1;32mcjm@fakebox\x1b[0m:~\$ '),
        isEmpty);
  });

  test('整段是裸换行的空壳时归一成空，不补一个孤立空行', () {
    expect(normalizeLoginPrelude('\r\n\r\n'), isEmpty);
  });
}
