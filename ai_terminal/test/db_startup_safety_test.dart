import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/core/credentials_store.dart';
import 'package:ai_terminal/core/database_startup_exception.dart';
import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/pages/database_startup_failure_page.dart';
import 'package:ai_terminal/services/daos.dart';

const _securityChannel = MethodChannel('com.keiskei.aiterminal/security');

Future<String> _hashFile(String path) async {
  final bytes = await File(path).readAsBytes();
  // 只需要内容相等断言，用长度 + 字节串比较即可（测试库很小）。
  return '${bytes.length}:${String.fromCharCodes(bytes)}';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('已有加密库用错密码：keyInvalid，原库字节不变，不归档不新建空库', () async {
    final dir = await Directory.systemTemp.createTemp('wp1_wrong_key_');
    addTearDown(() async {
      await DbInit.resetForTesting();
      await dir.delete(recursive: true);
    });
    final path = p.join(dir.path, 'app_data.db');
    await DbInit.initDesktopForTesting(path, password: 'correct-password');
    final tableCount =
        (await DbInit.db.rawQuery('SELECT count(*) AS n FROM sqlite_master')).first['n'];
    expect(tableCount, greaterThan(3));
    await DbInit.resetForTesting();

    final beforeHash = await _hashFile(path);
    final beforeNames = dir
        .listSync()
        .map((e) => p.basename(e.path))
        .where((n) => !n.endsWith('-wal') && !n.endsWith('-shm'))
        .toSet();

    await expectLater(
      DbInit.initDesktopForTesting(path, password: 'wrong-password'),
      throwsA(isA<DatabaseStartupException>().having(
          (e) => e.kind, 'kind', DatabaseStartupFailureKind.keyInvalid)),
    );

    expect(await _hashFile(path), beforeHash);
    final afterNames = dir
        .listSync()
        .map((e) => p.basename(e.path))
        .where((n) => !n.endsWith('-wal') && !n.endsWith('-shm'))
        .toSet();
    expect(afterNames, beforeNames);
    expect(afterNames.any((n) => n.contains('.unopenable') || n.endsWith('.bak')), isFalse);
  });

  test('迁移异常：migrationFailed，原库字节不变，不归档不新建空库', () async {
    final dir = await Directory.systemTemp.createTemp('wp1_migration_');
    addTearDown(() async {
      await DbInit.resetForTesting();
      await dir.delete(recursive: true);
    });
    final path = p.join(dir.path, 'app_data.db');
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    const password = 'migration-test-password';
    // 造一个 v1 老库（没有 ai_models 表）：v1→v19 的 _onUpgrade 会在
    // `ALTER TABLE ai_models` 处抛异常，用于验证失败路径不归档不重建。
    final oldDb = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        singleInstance: false,
        onConfigure: (db) async {
          await db.execute("PRAGMA key = '$password';");
        },
        onCreate: (db, version) async {
          await db.execute('CREATE TABLE marker (id INTEGER PRIMARY KEY, v TEXT)');
          await db.insert('marker', {'v': 'keep-me'});
        },
      ),
    );
    await oldDb.close();

    final beforeHash = await _hashFile(path);
    final beforeNames = dir
        .listSync()
        .map((e) => p.basename(e.path))
        .where((n) => !n.endsWith('-wal') && !n.endsWith('-shm'))
        .toSet();

    await expectLater(
      DbInit.initDesktopForTesting(path, password: password),
      throwsA(isA<DatabaseStartupException>().having(
          (e) => e.kind, 'kind', DatabaseStartupFailureKind.migrationFailed)),
    );

    expect(await _hashFile(path), beforeHash);
    final afterNames = dir
        .listSync()
        .map((e) => p.basename(e.path))
        .where((n) => !n.endsWith('-wal') && !n.endsWith('-shm'))
        .toSet();
    expect(afterNames, beforeNames);
    expect(afterNames.any((n) => n.contains('.unopenable') || n.endsWith('.bak')), isFalse);
  });

  test('旧弱密钥/回退常量不再出现在源码中', () async {
    final files = [
      'lib/core/credentials_store.dart',
      'lib/core/db_init.dart',
      'windows/runner/security_util.cpp',
      'macos/Runner/AppDelegate.swift',
      'linux/runner/my_application.cc',
    ];
    for (final file in files) {
      final source = await File(file).readAsString();
      for (final forbidden in const [
        'A1TerminalSecureKey2024',
        'A1Terminal::2024::LinuxMasterKey',
        'ai-terminal-fallback-key-do-not-use-in-production',
        'mac-fallback-',
        'debug.masterkey.v1',
      ]) {
        expect(source.contains(forbidden), isFalse,
            reason: '$file 仍含旧常量 $forbidden');
      }
    }
  });

  test('启动失败页可构造且携带可读诊断', () {
    final app = DatabaseStartupFailureApp(
      error: const DatabaseStartupException(
        DatabaseStartupFailureKind.keyInvalid,
        '原库与 WAL/SHM 保持原样',
      ),
    );
    expect(app.error.toString(), contains('keyInvalid'));
  });

  group('K2 凭据命名空间清理', () {
    late Directory dir;
    late TestDefaultBinaryMessenger messenger;
    const secureSeed = <String, String>{
      'cred:h1:password': 'secure-a',
      'cred:h1:privateKey': 'secure-b',
      'cred:h2:apiKey': 'secure-c',
      'cred:h3:sudoPassword': 'secure-d',
      'app:setting': 'keep',
    };

    setUp(() async {
      messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_securityChannel, (call) async {
        if (call.method == 'getMasterKey') return Uint8List(32);
        return null;
      });
      CredentialsStore.resetForTesting();
      FlutterSecureStorage.setMockInitialValues(Map.of(secureSeed));
      dir = await Directory.systemTemp.createTemp('wp1_k2_');
      await DbInit.initDesktopForTesting(p.join(dir.path, 'app_data.db'),
          password: 'k2-test-password');
      await CredentialsStore.init();

      await CredentialsFallbackDao.put('cred:h1:password', 'fb-a');
      await CredentialsFallbackDao.put('cred:h1:legacyOpaque', 'fb-b');
      await CredentialsFallbackDao.put('cred:h2:apiKey', 'fb-c');
      await CredentialsFallbackDao.put('vault:master', 'fb-keep');
    });

    tearDown(() async {
      messenger.setMockMethodCallHandler(_securityChannel, null);
      CredentialsStore.resetForTesting();
      await DbInit.resetForTesting();
      await dir.delete(recursive: true);
    });

    test('deleteCredentialsForHost 清除全部 type 且不误伤其他命名空间', () async {
      final removed = await CredentialsStore.deleteCredentialsForHost('h1');
      expect(removed, 3);
      expect((await FlutterSecureStorage().readAll()).keys.toSet(),
          {'cred:h2:apiKey', 'cred:h3:sudoPassword', 'app:setting'});
      expect((await CredentialsFallbackDao.getAllKeys()).toSet(),
          {'cred:h2:apiKey', 'vault:master'});
    });

    test('deleteAllCredentialEntries 只清 cred: 命名空间', () async {
      final removed = await CredentialsStore.deleteAllCredentialEntries();
      expect(removed, 5);
      expect((await FlutterSecureStorage().readAll()).keys.toSet(),
          {'app:setting'});
      expect((await CredentialsFallbackDao.getAllKeys()).toSet(),
          {'vault:master'});
    });
  });
}
