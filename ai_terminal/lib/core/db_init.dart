import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite/sqflite.dart' as plain_sqflite;
import 'package:sqflite_sqlcipher/sqflite.dart' as sqlcipher;
import 'package:crypto/crypto.dart' as crypto;
import 'dart:async';
import 'dart:io';
import 'dart:convert';
import '../services/daos.dart';
import '../services/conversation_service.dart';
import '../services/agent_logger.dart';
import '../providers/agent_provider.dart';
import 'credentials_store.dart';
import 'security/database_key_manager.dart';
import 'security/database_key_rotation.dart';
import 'security/database_migration.dart';
import 'security/ssh_host_key_store.dart';

/// 应用主数据库初始化（替代 HiveInit）
///
/// 使用 SQLite 存储所有应用数据，schema 版本化管理。
/// 全库加密：通过 SQLite3MultipleCiphers (sqlite3mc) 实现，密码为 OS 主密钥。
/// 升级时通过 onUpgrade 回调做增量迁移。
class DbInit {
  static Database? _db;
  static const int _schemaVersion = 19;

  /// 数据库文件名
  static const String dbFileName = 'app_data.db';

  /// 旧明文 DB 迁移后的备份后缀
  static const String _dbBackupSuffix = '.bak';

  static bool get isInitialized => _db != null;

  /// 获取数据库实例（必须先调用 init）
  static Database get db {
    assert(_db != null, 'DbInit 未初始化，请先调用 DbInit.init()');
    return _db!;
  }

  /// 初始化数据库
  ///
  /// 桌面端前置条件：必须先调用 [CredentialsStore.loadMasterKey]。
  /// 移动端密钥由 [DatabaseKeyManager] 管理，不依赖 CredentialsStore。
  static Future<void> init() async {
    if (_db != null) return;

    final dbPath = await _getDbPath();
    final dbDir = Directory(p.dirname(dbPath));
    if (!await dbDir.exists()) {
      await dbDir.create(recursive: true);
    }

    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      await _initDesktop(dbPath);
    } else if (Platform.isAndroid || Platform.isIOS) {
      await _initMobile(dbPath);
    } else {
      throw const DatabaseMigrationException('不支持的平台，无法打开加密数据库');
    }

    // 加载所有 DAO 内存缓存（供 sync 读路径使用）
    await _loadAllCaches();

    debugPrint('[DbInit] 初始化成功: $dbPath (v$_schemaVersion, encrypted)');
  }

  static Future<void> _initDesktop(String dbPath) async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    // 获取数据库加密密码（基于 OS 主密钥）
    final password = CredentialsStore.getDatabasePassword();

    // 检测旧明文 DB 并迁移到加密格式（仅首次升级时执行）
    await _migratePlaintextDbIfNeeded(dbPath, password);

    // 尝试打开加密 DB；若密钥不匹配，尝试旧密钥候选列表后再决定是否归档。
    //
    // 历史背景：早期版本 Keychain 主密钥会因 ad-hoc 重签名变化，导致每次 build 后
    // 密钥不同 → 加密 DB 解不开 → 数据丢失。现已改用 IOPlatformUUID 派生稳定密钥，
    // 但用户历史 DB 可能由旧密钥加密。这里尝试候选密钥列表解密旧库：
    //   1. 当前主密钥（IOPlatformUUID 派生）
    //   2. debug 稳定密钥（SHA256 of "com.keiskei.aiterminal.debug.masterkey.v1"）
    //   3. legacy 硬编码密钥（'A1TerminalSecureKey2024XYZ!@#$%^'）
    // 任一成功即用该密钥解出数据 → 用当前主密钥重加密保存。
    // 全部失败才归档 + 新建空 DB。
    try {
      _db = await _openEncryptedDb(dbPath, password);
    } catch (e) {
      debugPrint('[DbInit] 当前密钥打开失败，尝试旧密钥候选列表: $e');
      final recovered = await _tryRecoverWithLegacyKeys(dbPath, password);
      if (recovered) {
        debugPrint('[DbInit] ✅ 旧密钥解密成功，数据已用当前密钥重加密');
      } else {
        debugPrint('[DbInit] ❌ 所有旧密钥均失败，归档旧 DB 并新建空 DB');
        await _archiveUnopenableDb(dbPath);
      }
      _db = await _openEncryptedDb(dbPath, password);
    }

    // 从 .bak 恢复历史数据（一次性，必须在 _loadAllCaches 之前执行）
    // .bak 是明文→加密迁移时生成的明文备份。如果当前 DB 是新建的空库
    // （因密钥交替问题导致数据丢失），从 .bak 恢复用户数据。
    // 顺序很重要：先恢复到 DB，再加载缓存，否则缓存为空 → UI 显示空数据。
    await _recoverFromBakIfNeeded(dbPath);
  }

  /// 移动端初始化：真实 SQLCipher + 平台安全存储密钥。
  ///
  /// 与桌面端的根本差异：
  /// - 不尝试任何硬编码旧密钥；
  /// - 密钥缺失/失效时 fail closed，不归档旧库、不新建空库；
  /// - 明文库必须通过带校验与回滚副本的状态机迁移。
  static Future<void> _initMobile(String dbPath) async {
    final keyManager = DatabaseKeyManager.instance;
    await DatabaseKeyRotationService(
      keyManager: keyManager,
      openEncrypted: _openMobileEncryptedDb,
    ).recoverIfNeeded(dbPath);
    final migrator = _mobileMigrator(keyManager);
    await migrator.recoverIfNeeded(dbPath);

    final dbFile = File(dbPath);
    final exists = await dbFile.exists();
    final isPlaintext = exists && await _isPlaintextSqliteFile(dbPath);

    if (!exists || isPlaintext) {
      final key = await keyManager.getOrCreateActive();
      if (isPlaintext) {
        await migrator.migratePlaintext(dbPath, key);
      }
      _db = await _openMobileEncryptedDb(
        dbPath,
        key.secret,
        version: _schemaVersion,
      );
      try {
        await _verifyEncryptedFile(dbPath);
      } catch (e) {
        await _closeAfterFailedOpen();
        rethrow;
      }
      return;
    }

    final candidates = await keyManager.candidates();
    if (candidates.isEmpty) {
      throw const DatabaseKeyUnavailableException(
        '检测到已有加密数据库，但设备安全存储中没有数据库密钥；拒绝新建空库',
      );
    }

    Object? lastError;
    for (final key in candidates) {
      try {
        _db = await _openMobileEncryptedDb(
          dbPath,
          key.secret,
          version: _schemaVersion,
        );
        await _verifyEncryptedFile(dbPath);
        final active = await keyManager.readActive();
        if (active == null || active.id != key.id) {
          await keyManager.promotePending();
          debugPrint('[DbInit] 已用 pending 密钥打开数据库并提升为 active');
        }
        return;
      } catch (e) {
        lastError = e;
        await _closeAfterFailedOpen();
      }
    }

    throw DatabaseMigrationException(
      '现有加密数据库无法用设备安全存储中的密钥打开；为避免数据丢失，已停止初始化',
      cause: lastError,
    );
  }

  /// 手动轮换移动端数据库密钥。
  ///
  /// 调用方必须保证当前没有 Agent 任务/终端写操作在进行。方法内部会先刷盘并
  /// 关闭数据库，轮换完成后重新初始化并加载缓存。失败时由 rotation_state 与
  /// pending/active 密钥恢复，不自动新建空库。
  static Future<void> rotateMobileDatabaseKey() async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      throw const DatabaseMigrationException('仅移动端支持数据库密钥轮换');
    }
    if (_db == null) {
      throw const DatabaseMigrationException('数据库尚未初始化，无法轮换密钥');
    }
    final active = await DatabaseKeyManager.instance.requireActive();
    final dbPath = await _getDbPath();
    await close();
    try {
      await DatabaseKeyRotationService(
        keyManager: DatabaseKeyManager.instance,
        openEncrypted: _openMobileEncryptedDb,
      ).rotate(dbPath, active);
    } finally {
      await init();
    }
  }

  static DatabaseMigrationService _mobileMigrator(
    DatabaseKeyManager keyManager,
  ) =>
      DatabaseMigrationService(
        keyManager: keyManager,
        openEncrypted: _openMobileEncryptedDb,
        openPlain: _openMobilePlainDb,
        schemaVersion: _schemaVersion,
        onCreate: _onCreate,
        onUpgrade: _onUpgrade,
      );

  static Future<Database> _openMobileEncryptedDb(
    String path,
    String password, {
    int? version,
    OnDatabaseCreateFn? onCreate,
    OnDatabaseVersionChangeFn? onUpgrade,
    bool readOnly = false,
    bool singleInstance = true,
  }) {
    return sqlcipher.openDatabase(
      path,
      password: password,
      version: version,
      onCreate: onCreate ?? _onCreate,
      onUpgrade: onUpgrade ?? _onUpgrade,
      readOnly: readOnly,
      singleInstance: singleInstance,
    );
  }

  static Future<Database> _openMobilePlainDb(
    String path, {
    bool readOnly = false,
    bool singleInstance = true,
  }) {
    // 明文源库必须走普通 SQLite。SQLCipher 插件会把 null 口令转成空串，
    // 某些实现会把它当成空密钥，反而读不了明文库。
    return plain_sqflite.openDatabase(
      path,
      readOnly: readOnly,
      singleInstance: singleInstance,
    );
  }

  static Future<bool> _isPlaintextSqliteFile(String path) async {
    final header = await _readHeader(path);
    return header != null && _isPlaintextSqliteHeader(header);
  }

  static Future<void> _verifyEncryptedFile(String path) async {
    final header = await _readHeader(path);
    if (header == null || header.length != 16) {
      throw const DatabaseMigrationException('加密数据库文件头不可读');
    }
    if (_isPlaintextSqliteHeader(header)) {
      throw const DatabaseMigrationException(
        '数据库仍是明文 SQLite；移动端加密未生效，已停止初始化',
      );
    }
  }

  static Future<Uint8List?> _readHeader(String path) async {
    try {
      final raf = await File(path).open();
      try {
        return await raf.read(16);
      } finally {
        await raf.close();
      }
    } catch (_) {
      return null;
    }
  }

  static bool _isPlaintextSqliteHeader(Uint8List header) {
    const expected = 'SQLite format 3\u0000';
    return header.length == 16 && String.fromCharCodes(header) == expected;
  }

  /// 从 .bak（明文备份）恢复数据到当前加密 DB
  ///
  /// 触发条件：
  /// 1. .bak 文件存在且为明文 SQLite
  /// 2. 未曾恢复过（migration_meta 中无 bak_recovered 标记）
  ///
  /// 恢复策略：INSERT OR IGNORE，跳过已存在的行（PK 冲突）
  /// 跳过的表：
  /// - migration_meta：避免覆盖迁移标记
  /// - credentials_fallback：旧密钥加密的凭据无法用新密钥解密
  static Future<void> _recoverFromBakIfNeeded(String dbPath) async {
    final bakPath = '$dbPath$_dbBackupSuffix';
    final bakFile = File(bakPath);
    if (!await bakFile.exists()) return;

    // 检查是否已恢复过
    try {
      final rows = await _db!.query(
        'migration_meta',
        where: 'key = ?',
        whereArgs: ['bak_recovered'],
      );
      if (rows.isNotEmpty) return; // 已恢复过
    } catch (_) {
      return; // 表不存在或其他错误，跳过
    }

    // 检查 .bak 是否为明文 SQLite
    bool isPlaintext = false;
    try {
      final raf = await bakFile.open();
      try {
        final header = await raf.read(16);
        const sqliteHeader = [
          0x53,
          0x51,
          0x4c,
          0x69,
          0x74,
          0x65,
          0x20,
          0x66,
          0x6f,
          0x72,
          0x6d,
          0x61,
          0x74,
          0x20,
          0x33,
          0x00,
        ];
        isPlaintext = header.length == 16;
        for (int i = 0; isPlaintext && i < 16; i++) {
          if (header[i] != sqliteHeader[i]) isPlaintext = false;
        }
      } finally {
        await raf.close();
      }
    } catch (_) {
      return;
    }
    if (!isPlaintext) return;

    debugPrint('[DbInit] 检测到 .bak 明文备份，开始恢复数据...');

    // 跳过的表（避免覆盖迁移标记 / 导入无法解密的旧凭据）
    const skipTables = {'migration_meta', 'credentials_fallback'};

    final bakDb = await openDatabase(bakPath, readOnly: true);
    try {
      final tables = await bakDb.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' "
        "AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'android_%'",
      );
      int totalRecovered = 0;
      for (final t in tables) {
        final name = t['name'] as String;
        if (skipTables.contains(name)) continue;
        try {
          final rows = await bakDb.query(name);
          if (rows.isEmpty) continue;
          int recovered = 0;
          for (final row in rows) {
            try {
              await _db!.insert(
                name,
                row,
                conflictAlgorithm: ConflictAlgorithm.ignore,
              );
              recovered++;
            } catch (_) {
              // 列不匹配等错误，跳过该行
            }
          }
          totalRecovered += recovered;
          debugPrint('[DbInit] 从 .bak 恢复表 $name: $recovered/${rows.length} 行');
        } catch (e) {
          debugPrint('[DbInit] 恢复表 $name 失败: $e');
        }
      }
      debugPrint('[DbInit] ✅ 从 .bak 恢复完成，共 $totalRecovered 行');
    } finally {
      await bakDb.close();
    }

    // 标记已恢复（避免重复导入）
    try {
      await _db!.insert('migration_meta', {
        'key': 'bak_recovered',
        'value': DateTime.now().millisecondsSinceEpoch.toString(),
      });
    } catch (_) {}
  }

  /// 打开加密 DB（设置 PRAGMA key）
  static Future<Database> _openEncryptedDb(String dbPath, String password) {
    return openDatabase(
      dbPath,
      version: _schemaVersion,
      onConfigure: (db) async {
        // 加密 DB 必须在连接后立即设置 key（sqlite3mc 兼容 SQLCipher）
        // PRAGMA key 必须是连接后的第一条语句
        await db.execute("PRAGMA key = '${_escapeSqlString(password)}';");
      },
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
  }

  /// 尝试用历史主密钥候选列表解密旧 DB。
  ///
  /// 迁移策略：找到能解密的旧密钥后，读出全部表数据 → 删除旧文件 →
  /// 用当前主密钥新建加密 DB → 写回数据。这样用户从任意旧版本升级到
  /// IOPlatformUUID 密钥方案都能无感保留数据。
  ///
  /// 候选密钥：
  /// 1. debug 稳定密钥（SHA256 of "com.keiskei.aiterminal.debug.masterkey.v1"）
  ///    - 用于 debug 构建产生的旧 DB
  /// 2. legacy 硬编码密钥（'A1TerminalSecureKey2024XYZ!@#$%^'）
  ///    - 用于更早期版本产生的 DB
  ///
  /// 返回 true 表示恢复成功；false 表示所有候选密钥都失败。
  static Future<bool> _tryRecoverWithLegacyKeys(
    String dbPath,
    String currentPassword,
  ) async {
    // 候选密钥列表（base64 编码，与 CredentialsStore.getDatabasePassword 格式一致）
    final candidates = <String>[
      // debug 稳定密钥：SHA256 of "com.keiskei.aiterminal.debug.masterkey.v1"
      _sha256Base64('com.keiskei.aiterminal.debug.masterkey.v1'),
      // legacy 硬编码密钥的 base64
      // CredentialsStore.getDatabasePassword() 返回 _masterKey.base64，
      // legacy key 是 Key.fromUtf8('A1TerminalSecureKey2024XYZ!@#$%^')，
      // 所以密码 = base64(utf8('A1TerminalSecureKey2024XYZ!@#$%^'))
      base64.encode(utf8.encode('A1TerminalSecureKey2024XYZ!@#\$%^')),
    ];

    for (int i = 0; i < candidates.length; i++) {
      final candidate = candidates[i];
      debugPrint('[DbInit] 尝试候选密钥 #${i + 1}/${candidates.length}');
      try {
        // 尝试用候选密钥打开旧 DB（只读模式）
        final oldDb = await openDatabase(
          dbPath,
          readOnly: true,
          onConfigure: (db) async {
            await db.execute("PRAGMA key = '${_escapeSqlString(candidate)}';");
          },
        );
        try {
          // 触发一次实际查询验证密钥正确（错误密钥下 query 会抛 SqlException）
          await oldDb.rawQuery('SELECT count(*) FROM sqlite_master');
          debugPrint('[DbInit] 候选密钥 #${i + 1} 解密成功，开始迁移数据');

          // 读出所有表 schema 和数据
          final tables = await oldDb.rawQuery(
            "SELECT name, sql FROM sqlite_master WHERE type='table' "
            "AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'android_%'",
          );
          final List<Map<String, dynamic>> tableData = [];
          final List<String> schemaSqls = [];
          for (final t in tables) {
            final name = t['name'] as String;
            final sql = t['sql'] as String?;
            if (sql != null) schemaSqls.add(sql);
            final rows = await oldDb.query(name);
            tableData.add({'name': name, 'rows': rows});
          }
          final indexes = await oldDb.rawQuery(
            "SELECT sql FROM sqlite_master WHERE type='index' AND sql IS NOT NULL",
          );
          for (final idx in indexes) {
            final sql = idx['sql'] as String?;
            if (sql != null) schemaSqls.add(sql);
          }
          await oldDb.close();

          // 删除旧加密 DB，用当前密钥新建
          final dbFile = File(dbPath);
          if (await dbFile.exists()) {
            await dbFile.delete();
          }
          final newDb = await openDatabase(
            dbPath,
            version: _schemaVersion,
            onConfigure: (db) async {
              await db.execute(
                  "PRAGMA key = '${_escapeSqlString(currentPassword)}';");
            },
            onCreate: (db, version) async {
              final batch = db.batch();
              for (final sql in schemaSqls) {
                batch.execute(sql);
              }
              await batch.commit(noResult: true);
              for (final td in tableData) {
                final name = td['name'] as String;
                final rows = td['rows'] as List<Map<String, dynamic>>;
                if (rows.isEmpty) continue;
                final batch = db.batch();
                for (final row in rows) {
                  batch.insert(name, row);
                }
                await batch.commit(noResult: true);
                debugPrint('[DbInit] 恢复表 $name: ${rows.length} 行');
              }
            },
          );
          await newDb.close();
          return true;
        } catch (e) {
          // 该候选密钥解密失败，关闭连接尝试下一个
          try {
            await oldDb.close();
          } catch (_) {}
          debugPrint('[DbInit] 候选密钥 #${i + 1} 失败: $e');
        }
      } catch (e) {
        debugPrint('[DbInit] 候选密钥 #${i + 1} 打开失败: $e');
      }
    }
    return false;
  }

  /// SHA-256 哈希并返回 base64 编码（用于派生 debug 稳定密钥）
  ///
  /// 与 AppDelegate.swift 中 debug 分支保持一致：
  ///   SHA256(stableSeed) → 32 字节 raw bytes → base64 编码
  /// CredentialsStore.getDatabasePassword() 返回的就是这个 base64 字符串。
  static String _sha256Base64(String input) {
    final bytes = utf8.encode(input);
    final digest = crypto.sha256.convert(bytes);
    return base64.encode(digest.bytes);
  }

  /// 备份无法打开的加密 DB（用户后续可手动恢复数据），然后删除让 onCreate 重建
  ///
  /// 重要：**绝不用 .bak 覆盖当前 DB**。
  /// 旧实现从 .bak 明文备份恢复，导致每次 Keychain 主密钥变化（ad-hoc 重签名）
  /// 都把数据库回退到 .bak 的状态，丢失用户在旧密钥期间产生的所有数据。
  /// 现在改为：保留旧加密 DB 为 `.unopenable-{timestamp}.db`（供事后调查），
  /// 删除当前 dbPath，让 _openEncryptedDb 的 onCreate 重新创建空 DB。
  static Future<void> _archiveUnopenableDb(String dbPath) async {
    final dbFile = File(dbPath);
    if (!await dbFile.exists()) return;
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final archivePath = '$dbPath.unopenable-$timestamp.db';
    try {
      await dbFile.rename(archivePath);
      debugPrint('[DbInit] 无法打开的加密 DB 已归档: $archivePath');
      // 仅保留最近 1 个归档，避免磁盘堆积
      final dir = Directory(p.dirname(dbPath));
      await for (final entity in dir.list()) {
        final name = p.basename(entity.path);
        if (name.startsWith('$dbFileName.unopenable-') &&
            name.endsWith('.db') &&
            entity.path != archivePath) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('[DbInit] 归档失败，直接删除: $e');
      try {
        await dbFile.delete();
      } catch (_) {}
    }
  }

  /// 检测旧明文 DB 并迁移到加密格式
  ///
  /// 判断逻辑：读取 DB 文件头部 16 字节，明文 SQLite 以 "SQLite format 3\0" 开头。
  /// 若为明文：
  /// 1. 用无密码方式打开旧 DB，读取所有表 schema 和数据到内存
  /// 2. 关闭旧 DB，重命名为 .bak 备份
  /// 3. 用密码创建新加密 DB，重建 schema 并写入数据
  ///
  /// 重要：**只在 dbPath 是明文 SQLite 时触发**。
  /// 旧实现的"恢复中断迁移"分支（.bak 存在但 dbPath 不存在时把 .bak 重命名为 dbPath）
  /// 会导致用户每次重装/Keychain 重置后，数据库被回退到 .bak 的旧状态。
  /// 现在改为：dbPath 不存在就直接新建，绝不把 .bak 当 dbPath 用。
  /// .bak 仅作为只读历史快照保留，不再参与自动恢复流程。
  static Future<void> _migratePlaintextDbIfNeeded(
    String dbPath,
    String password,
  ) async {
    final dbFile = File(dbPath);
    final backupPath = '$dbPath$_dbBackupSuffix';
    final backupFile = File(backupPath);

    if (!await dbFile.exists()) {
      return; // 新建 DB，无需迁移
    }

    // 读取文件头部 16 字节判断是否明文 SQLite
    final raf = await dbFile.open();
    try {
      final header = await raf.read(16);
      // SQLite 明文文件头："SQLite format 3\0"
      const sqliteHeader = [
        0x53,
        0x51,
        0x4c,
        0x69,
        0x74,
        0x65,
        0x20,
        0x66,
        0x6f,
        0x72,
        0x6d,
        0x61,
        0x74,
        0x20,
        0x33,
        0x00,
      ];
      bool isPlaintext = header.length == 16;
      for (int i = 0; isPlaintext && i < 16; i++) {
        if (header[i] != sqliteHeader[i]) {
          isPlaintext = false;
        }
      }
      if (!isPlaintext) {
        return; // 已加密或非 SQLite 文件，无需迁移
      }
    } finally {
      await raf.close();
    }

    debugPrint('[DbInit] 检测到明文 DB，开始迁移到加密格式...');

    // 1. 用无密码方式打开旧 DB，读取所有表数据
    final List<Map<String, dynamic>> tableData = [];
    final List<String> schemaSqls = [];

    final oldDb = await openDatabase(dbPath, readOnly: true);
    try {
      // 获取所有用户表的 schema（排除 sqlite_ 内部表和 android_metadata）
      final tables = await oldDb.rawQuery(
        "SELECT name, sql FROM sqlite_master WHERE type='table' "
        "AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'android_%'",
      );
      for (final t in tables) {
        final name = t['name'] as String;
        final sql = t['sql'] as String?;
        if (sql != null) {
          schemaSqls.add(sql);
        }
        final rows = await oldDb.query(name);
        tableData.add({'name': name, 'rows': rows});
        debugPrint('[DbInit] 读取表 $name: ${rows.length} 行');
      }
      // 获取所有索引的 schema
      final indexes = await oldDb.rawQuery(
        "SELECT sql FROM sqlite_master WHERE type='index' AND sql IS NOT NULL",
      );
      for (final idx in indexes) {
        final sql = idx['sql'] as String?;
        if (sql != null) {
          schemaSqls.add(sql);
        }
      }
    } finally {
      await oldDb.close();
    }

    // 2. 重命名旧 DB 为 .bak（若已存在 .bak 则先删除）
    if (await backupFile.exists()) {
      await backupFile.delete();
    }
    await dbFile.rename(backupPath);
    debugPrint('[DbInit] 旧明文 DB 已备份到: $backupPath');

    // 3. 创建新的加密 DB 并写入数据
    final newDb = await openDatabase(
      dbPath,
      version: _schemaVersion,
      onConfigure: (db) async {
        await db.execute("PRAGMA key = '${_escapeSqlString(password)}';");
      },
      onCreate: (db, version) async {
        // 重建所有 schema（表 + 索引）
        final batch = db.batch();
        for (final sql in schemaSqls) {
          batch.execute(sql);
        }
        await batch.commit(noResult: true);

        // 写入数据
        for (final td in tableData) {
          final name = td['name'] as String;
          final rows = td['rows'] as List<Map<String, dynamic>>;
          if (rows.isEmpty) continue;
          final batch = db.batch();
          for (final row in rows) {
            batch.insert(name, row);
          }
          await batch.commit(noResult: true);
          debugPrint('[DbInit] 写入表 $name: ${rows.length} 行');
        }
      },
    );
    await newDb.close();

    debugPrint('[DbInit] 加密 DB 创建成功，明文→加密迁移完成');
  }

  /// 转义 SQL 字符串中的单引号（防止密码中的特殊字符导致 SQL 注入）
  /// base64 编码不包含单引号，但保留此防御性转义以应对未来变更
  static String _escapeSqlString(String s) {
    return s.replaceAll("'", "''");
  }

  /// 获取数据库存储路径
  static Future<String> _getDbPath() async {
    final appDir = await getApplicationSupportDirectory();
    return p.join(appDir.path, dbFileName);
  }

  /// 首次创建数据库：建所有表
  static Future<void> _onCreate(Database db, int version) async {
    final batch = db.batch();

    // ===== hosts =====
    batch.execute('''
      CREATE TABLE hosts (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        host TEXT NOT NULL,
        port INTEGER NOT NULL DEFAULT 22,
        username TEXT NOT NULL,
        authType TEXT NOT NULL,
        "group" TEXT NOT NULL DEFAULT '默认',
        tagColor TEXT,
        jumpHost TEXT,
        jumpPort INTEGER NOT NULL DEFAULT 22,
        jumpUsername TEXT,
        jumpAuthType TEXT,
        timeout INTEGER NOT NULL DEFAULT 30,
        encoding TEXT NOT NULL DEFAULT 'utf-8',
        createdAt INTEGER NOT NULL,
        lastConnectedAt INTEGER,
        lastStatus TEXT
      )
    ''');

    // ===== ai_models =====
    batch.execute('''
      CREATE TABLE ai_models (
        id TEXT PRIMARY KEY,
        provider TEXT NOT NULL,
        name TEXT NOT NULL,
        apiKey TEXT NOT NULL,
        baseUrl TEXT NOT NULL,
        modelName TEXT NOT NULL,
        temperature REAL NOT NULL DEFAULT 0.3,
        maxTokens INTEGER NOT NULL DEFAULT 4096,
        contextWindow INTEGER NOT NULL DEFAULT 0,
        fallbackModelId TEXT,
        supportsFunctionCalling INTEGER NOT NULL DEFAULT 0,
        isDefault INTEGER NOT NULL DEFAULT 0
      )
    ''');

    // ===== ai_endpoints =====
    // 一个端点（Base URL + API Key + 协议）下挂多个模型；apiKey 不落库
    batch.execute('''
      CREATE TABLE ai_endpoints (
        id TEXT PRIMARY KEY,
        providerId TEXT NOT NULL,
        name TEXT NOT NULL,
        baseUrl TEXT NOT NULL,
        protocol TEXT NOT NULL DEFAULT 'openai',
        models TEXT NOT NULL DEFAULT '[]',
        createdAt INTEGER NOT NULL
      )
    ''');

    // ===== chat_sessions =====
    batch.execute('''
      CREATE TABLE chat_sessions (
        id TEXT PRIMARY KEY,
        hostId TEXT,
        messages TEXT NOT NULL DEFAULT '[]',
        createdAt INTEGER NOT NULL,
        updatedAt INTEGER NOT NULL
      )
    ''');

    // ===== snippets =====
    batch.execute('''
      CREATE TABLE snippets (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        command TEXT NOT NULL,
        description TEXT,
        variables TEXT NOT NULL DEFAULT '[]',
        createdAt INTEGER NOT NULL
      )
    ''');

    // ===== conversations =====
    batch.execute('''
      CREATE TABLE conversations (
        id TEXT PRIMARY KEY,
        hostId TEXT NOT NULL,
        title TEXT NOT NULL,
        titleSource TEXT NOT NULL DEFAULT 'auto',
        messages TEXT NOT NULL DEFAULT '[]',
        agentLogs TEXT NOT NULL DEFAULT '[]',
        summary TEXT,
        rollingSummary TEXT,
        summarizedUpToIndex INTEGER NOT NULL DEFAULT 0,
        createdAt INTEGER NOT NULL,
        updatedAt INTEGER NOT NULL,
        isActive INTEGER NOT NULL DEFAULT 0
      )
    ''');
    batch.execute(
        'CREATE INDEX idx_conversations_hostId ON conversations(hostId)');
    batch.execute(
        'CREATE INDEX idx_conversations_isActive ON conversations(isActive)');

    // ===== change_records =====
    batch.execute('''
      CREATE TABLE change_records (
        id TEXT PRIMARY KEY,
        hostId TEXT NOT NULL,
        command TEXT NOT NULL,
        type TEXT NOT NULL,
        rollbackCommand TEXT,
        rollbackDescription TEXT,
        localRestoreFrom TEXT,
        localRestoreTo TEXT,
        timestamp INTEGER NOT NULL,
        success INTEGER NOT NULL,
        username TEXT,
        conversationId TEXT,
        rolledBack INTEGER NOT NULL DEFAULT 0,
        taskId TEXT,
        checkpointId TEXT,
        planId TEXT,
        source TEXT,
        targets TEXT,
        exitCode INTEGER,
        durationMs INTEGER,
        outputExcerpt TEXT,
        diffAdditions INTEGER,
        diffDeletions INTEGER,
        rollbackStatus TEXT,
        rollbackAt INTEGER,
        rollbackError TEXT
      )
    ''');
    batch.execute(
        'CREATE INDEX idx_change_records_hostId ON change_records(hostId)');
    batch.execute(
        'CREATE INDEX idx_change_records_timestamp ON change_records(timestamp)');
    batch.execute(
        'CREATE INDEX idx_change_records_taskId ON change_records(taskId)');
    // v19: 单主机明细（WHERE hostId ORDER BY timestamp DESC）与任务步骤
    // （WHERE conversationId ORDER BY timestamp）走复合索引，避免全表排序。
    batch.execute(
        'CREATE INDEX idx_change_records_host_timestamp '
        'ON change_records(hostId, timestamp)');
    batch.execute(
        'CREATE INDEX idx_change_records_conv_timestamp '
        'ON change_records(conversationId, timestamp)');

    // ===== runbooks =====
    batch.execute('''
      CREATE TABLE runbooks (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        icon TEXT NOT NULL,
        description TEXT,
        type TEXT NOT NULL,
        category TEXT NOT NULL,
        content TEXT NOT NULL,
        isBuiltin INTEGER NOT NULL DEFAULT 0,
        createdAt INTEGER NOT NULL,
        updatedAt INTEGER NOT NULL,
        runCount INTEGER NOT NULL DEFAULT 0,
        lastRunAt INTEGER
      )
    ''');

    // ===== settings (KV) =====
    batch.execute('''
      CREATE TABLE settings (
        key TEXT PRIMARY KEY,
        value TEXT
      )
    ''');

    // ===== audit_logs =====
    batch.execute('''
      CREATE TABLE audit_logs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        timestamp INTEGER NOT NULL,
        hostId TEXT NOT NULL,
        command TEXT NOT NULL,
        safetyLevel TEXT NOT NULL,
        output TEXT,
        executed INTEGER NOT NULL,
        metadata TEXT
      )
    ''');
    batch.execute('CREATE INDEX idx_audit_logs_hostId ON audit_logs(hostId)');
    batch.execute(
        'CREATE INDEX idx_audit_logs_timestamp ON audit_logs(timestamp)');

    // ===== command_history =====
    // 终端里回车执行过的命令（P2 命令历史 UI）。只存屏幕上有回显的行，
    // 关回显的密码输入不会进来（见 utils/command_tracker.dart 的三道闸门）。
    batch.execute('''
      CREATE TABLE command_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        command TEXT NOT NULL,
        hostId TEXT,
        usedAt INTEGER NOT NULL,
        useCount INTEGER NOT NULL DEFAULT 1
      )
    ''');
    batch.execute(
        'CREATE UNIQUE INDEX idx_command_history_command ON command_history(command)');
    batch.execute(
        'CREATE INDEX idx_command_history_usedAt ON command_history(usedAt)');

    // ===== credentials_fallback =====
    // 存 AES 加密后的密文（ivBase64:cipherBase64），与旧 Hive 兼容
    batch.execute('''
      CREATE TABLE credentials_fallback (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');

    // ===== migration_flag =====
    // 标记 Hive→SQLite 迁移是否完成，避免重复迁移
    batch.execute('''
      CREATE TABLE migration_meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');

    // ===== ssh_host_keys =====
    batch.execute(sshHostKeysCreateSql);

    // ===== knowledge_rules（用户自维护的内部运维规范）=====
    batch.execute(_knowledgeRulesCreateSql);

    await batch.commit(noResult: true);

    // ===== v14 运维能力表（checkpoint / 变更计划 / 主机画像 / 托管作业 / 调度）=====
    await _createOpsTables(db);

    // ===== v15 主机记忆与连接草案 =====
    await _createMemoryAndDraftTables(db);
  }

  /// v15 新增表：主机记忆（语义沉淀）与连接草案（AI 起草、用户拍板）。
  ///
  /// 与 [_createOpsTables] 同样的 additive 策略：全部 `CREATE TABLE IF NOT
  /// EXISTS`，可重复执行；迁移失败由调用方降级（无记忆时注入层自动跳过）。
  static Future<void> _createMemoryAndDraftTables(DatabaseExecutor db) async {
    // 主机记忆：结构化语义事实。memKey 是"讲的是哪件事"，content 是"现在怎么说"。
    // 唯一索引只约束"当前有效版本"（supersededBy IS NULL），历史版本可并存。
    //
    // forgottenAt（v17）：被 memory_forget 淡忘时的**原**失效时间 —— 软删把
    // validTo 提前到 now，原 TTL 否则丢失。restore 时写回，避免"淡忘再恢复"
    // 把一条本来有 TTL 的事实变成永不过期。null = 未被淡忘，或升级前的旧淡忘。
    // 注：SQL 字符串内不能写 `//` 注释（SQLite 只认 `--` 与 /* */），
    // 列说明一律放在 execute 之外。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS host_memories (
        id TEXT PRIMARY KEY,
        scope TEXT NOT NULL DEFAULT 'host',
        scopeId TEXT NOT NULL,
        hostId TEXT,
        kind TEXT NOT NULL,
        memKey TEXT NOT NULL,
        content TEXT NOT NULL,
        source TEXT NOT NULL,
        taskId TEXT,
        conversationId TEXT,
        confidence REAL NOT NULL DEFAULT 1.0,
        importance INTEGER NOT NULL DEFAULT 2,
        hitCount INTEGER NOT NULL DEFAULT 0,
        lastUsedAt INTEGER,
        verifiedAt INTEGER,
        supersededBy TEXT,
        validFrom INTEGER NOT NULL,
        validTo INTEGER,
        forgottenAt INTEGER,
        createdAt INTEGER NOT NULL,
        updatedAt INTEGER NOT NULL
      )
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_host_memories_scope ON host_memories(scope, scopeId, kind)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_host_memories_host ON host_memories(hostId, updatedAt)');
    // 部分唯一索引：同一作用域同一 key 最多一条有效版本。
    // SQLite 支持带 WHERE 的索引；部分旧版本被 supersededBy 后不再受约束。
    await db.execute('''
      CREATE UNIQUE INDEX IF NOT EXISTS idx_host_memories_active_key
      ON host_memories(scope, scopeId, memKey) WHERE supersededBy IS NULL
    ''');

    // 连接草案：AI 起草的主机配置。**刻意不含任何凭据字段** —— 从 schema
    // 层面杜绝密码/私钥进入草案表，凭据只能由用户在主机编辑页输入。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS host_drafts (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        host TEXT NOT NULL,
        port INTEGER NOT NULL DEFAULT 22,
        username TEXT NOT NULL,
        authType TEXT NOT NULL DEFAULT 'password',
        groupName TEXT,
        tagColor TEXT,
        jumpHost TEXT,
        jumpPort INTEGER NOT NULL DEFAULT 22,
        jumpUsername TEXT,
        jumpAuthType TEXT,
        roleHint TEXT,
        notes TEXT,
        rationale TEXT NOT NULL DEFAULT '',
        sourceTaskId TEXT,
        sourceConversationId TEXT,
        status TEXT NOT NULL DEFAULT 'pending',
        createdAt INTEGER NOT NULL,
        decidedAt INTEGER
      )
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_host_drafts_status ON host_drafts(status, createdAt)');

    // 工作流草案：AI 起草的 runbook，用户确认后才写入 runbooks。
    // 与 host_drafts 同构——"AI 起草、用户拍板"，模型无法直接向模板库写内容。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS runbook_drafts (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        icon TEXT NOT NULL DEFAULT '📋',
        description TEXT,
        type TEXT NOT NULL DEFAULT 'agent',
        category TEXT NOT NULL DEFAULT 'custom',
        content TEXT NOT NULL,
        rationale TEXT NOT NULL DEFAULT '',
        sourceTaskId TEXT,
        sourceConversationId TEXT,
        status TEXT NOT NULL DEFAULT 'pending',
        createdAt INTEGER NOT NULL,
        decidedAt INTEGER
      )
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_runbook_drafts_status ON runbook_drafts(status, createdAt)');
  }

  /// v14 新增的运维能力表，全部 additive（CREATE TABLE IF NOT EXISTS）。
  ///
  /// 迁移失败不阻塞启动：调用方记录日志后降级（例如无 checkpoint 时只保留台账）。
  static Future<void> _createOpsTables(DatabaseExecutor db) async {
    // 变更计划（WP1）
    await db.execute('''
      CREATE TABLE IF NOT EXISTS change_plans (
        id TEXT PRIMARY KEY,
        taskId TEXT NOT NULL,
        hostId TEXT NOT NULL,
        targetType TEXT NOT NULL,
        target TEXT NOT NULL,
        command TEXT,
        toolName TEXT,
        riskLevel TEXT NOT NULL,
        planJson TEXT NOT NULL DEFAULT '{}',
        status TEXT NOT NULL,
        createdAt INTEGER NOT NULL,
        approvedAt INTEGER,
        expiresAt INTEGER
      )
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_change_plans_task ON change_plans(taskId)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_change_plans_host ON change_plans(hostId, createdAt)');

    // 任务级 checkpoint（WP2）
    await db.execute('''
      CREATE TABLE IF NOT EXISTS task_checkpoints (
        id TEXT PRIMARY KEY,
        taskId TEXT NOT NULL,
        hostId TEXT NOT NULL,
        status TEXT NOT NULL,
        sizeBytes INTEGER NOT NULL DEFAULT 0,
        createdAt INTEGER NOT NULL,
        finalizedAt INTEGER,
        expiresAt INTEGER
      )
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_task_checkpoints_task ON task_checkpoints(taskId)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_task_checkpoints_expires ON task_checkpoints(expiresAt)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS checkpoint_entries (
        id TEXT PRIMARY KEY,
        checkpointId TEXT NOT NULL,
        kind TEXT NOT NULL,
        target TEXT NOT NULL,
        backupPath TEXT,
        beforeJson TEXT,
        rollbackCommand TEXT,
        sequence INTEGER NOT NULL,
        createdAt INTEGER NOT NULL
      )
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_checkpoint_entries_cp ON checkpoint_entries(checkpointId, sequence)');

    // 主机画像（WP3）
    await db.execute('''
      CREATE TABLE IF NOT EXISTS host_profiles (
        hostId TEXT PRIMARY KEY,
        collectedAt INTEGER NOT NULL,
        os TEXT,
        kernel TEXT,
        initSystem TEXT,
        packageManager TEXT,
        shell TEXT,
        hostname TEXT,
        timezone TEXT,
        summaryJson TEXT NOT NULL DEFAULT '{}',
        baselineHash TEXT,
        previousJson TEXT,
        previousCollectedAt INTEGER
      )
    ''');

    // 托管后台作业（WP5）
    await db.execute('''
      CREATE TABLE IF NOT EXISTS managed_jobs (
        id TEXT PRIMARY KEY,
        hostId TEXT NOT NULL,
        taskId TEXT,
        command TEXT NOT NULL,
        description TEXT,
        pid INTEGER,
        logPath TEXT,
        exitPath TEXT,
        status TEXT NOT NULL,
        exitCode INTEGER,
        startedAt INTEGER NOT NULL,
        finishedAt INTEGER,
        expiresAt INTEGER,
        platform TEXT NOT NULL DEFAULT 'posix'
      )
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_managed_jobs_host ON managed_jobs(hostId, startedAt)');
    // v14 半迁移兜底：老库可能建过没有 platform 的 managed_jobs
    await _ensureColumn(
        db, 'managed_jobs', 'platform', "TEXT NOT NULL DEFAULT 'posix'");

    // 定时 Runbook（WP7）
    await db.execute('''
      CREATE TABLE IF NOT EXISTS runbook_schedules (
        id TEXT PRIMARY KEY,
        runbookId TEXT NOT NULL,
        hostIds TEXT NOT NULL DEFAULT '[]',
        cron TEXT,
        intervalSeconds INTEGER,
        permissionMode TEXT NOT NULL,
        enabled INTEGER NOT NULL DEFAULT 1,
        notify INTEGER NOT NULL DEFAULT 1,
        catchUp INTEGER NOT NULL DEFAULT 1,
        variables TEXT NOT NULL DEFAULT '{}',
        lastRunAt INTEGER,
        nextRunAt INTEGER,
        createdAt INTEGER NOT NULL
      )
    ''');
    // v14 半迁移兜底
    await _ensureColumn(
        db, 'runbook_schedules', 'catchUp', 'INTEGER NOT NULL DEFAULT 1');
    await _ensureColumn(
        db, 'runbook_schedules', 'variables', "TEXT NOT NULL DEFAULT '{}'");
    await db.execute('''
      CREATE TABLE IF NOT EXISTS runbook_runs (
        id TEXT PRIMARY KEY,
        scheduleId TEXT NOT NULL,
        runbookId TEXT NOT NULL,
        startedAt INTEGER NOT NULL,
        finishedAt INTEGER,
        success INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL,
        resultSummary TEXT,
        error TEXT,
        notified INTEGER NOT NULL DEFAULT 0
      )
    ''');
    // v14 半迁移兜底：runbook_runs 增加 notified（是否通知）
    await _ensureColumn(
        db, 'runbook_runs', 'notified', 'INTEGER NOT NULL DEFAULT 0');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_runbook_runs_schedule ON runbook_runs(scheduleId, startedAt)');
  }

  static const String _knowledgeRulesCreateSql = '''
    CREATE TABLE IF NOT EXISTS knowledge_rules (
      id TEXT PRIMARY KEY,
      title TEXT NOT NULL,
      content TEXT NOT NULL,
      commands TEXT NOT NULL DEFAULT '',
      scope TEXT NOT NULL DEFAULT 'global',
      group_name TEXT,
      host_id TEXT,
      strict INTEGER NOT NULL DEFAULT 1,
      enabled INTEGER NOT NULL DEFAULT 1,
      createdAt INTEGER NOT NULL,
      updatedAt INTEGER NOT NULL
    )
  ''';

  @visibleForTesting
  static Future<void> migrateSchemaForTesting(
    Database db,
    int oldVersion,
    int newVersion,
  ) =>
      _onUpgrade(db, oldVersion, newVersion);

  /// 在任意（通常是内存）库上建出与生产完全一致的表结构，供测试注入
  /// `databaseOverride` 后直接跑 DAO / 工具层。
  ///
  /// 为什么开这个口子：测试各自手抄一份 DDL 时，生产 schema 一改（加列、
  /// 改索引）测试仍是旧结构，绿得毫无意义。建表路径只有 [_onCreate] 一份，
  /// 让测试复用同一个事实来源。
  @visibleForTesting
  static Future<void> createSchemaForTesting(Database db) =>
      _onCreate(db, _schemaVersion);

  /// 升级数据库（未来版本在此追加迁移脚本）
  static Future<void> _onUpgrade(
      Database db, int oldVersion, int newVersion) async {
    // v2: ai_models 添加 contextWindow 字段（用于 token-aware 上下文裁剪）
    if (oldVersion < 2) {
      await db.execute(
        'ALTER TABLE ai_models ADD COLUMN contextWindow INTEGER NOT NULL DEFAULT 0',
      );
    }
    // v3: ai_models 添加 fallbackModelId 字段（用于主模型失败时切换备用模型）
    if (oldVersion < 3) {
      await db.execute(
        'ALTER TABLE ai_models ADD COLUMN fallbackModelId TEXT',
      );
    }
    // v4: ai_models 添加 supportsFunctionCalling 字段（P2-6: 原生 Function Calling 支持）
    if (oldVersion < 4) {
      await db.execute(
        'ALTER TABLE ai_models ADD COLUMN supportsFunctionCalling INTEGER NOT NULL DEFAULT 0',
      );
    }
    // v5: change_records 添加本机文件还原对（local_* 工具改的是本机，
    //     不能用丢给 executor 的 rollbackCommand 还原 —— 那会打到远端机器）
    if (oldVersion < 5) {
      await db.execute(
        'ALTER TABLE change_records ADD COLUMN localRestoreFrom TEXT',
      );
      await db.execute(
        'ALTER TABLE change_records ADD COLUMN localRestoreTo TEXT',
      );
    }
    // v6: 端点级多模型配置（一个端点挂多个模型，去掉默认模型）
    if (oldVersion < 6) {
      await db.execute('''
        CREATE TABLE ai_endpoints (
          id TEXT PRIMARY KEY,
          providerId TEXT NOT NULL,
          name TEXT NOT NULL,
          baseUrl TEXT NOT NULL,
          protocol TEXT NOT NULL DEFAULT 'openai',
          models TEXT NOT NULL DEFAULT '[]',
          createdAt INTEGER NOT NULL
        )
      ''');
    }
    // v7: 终端命令历史（跨会话持久化，同命令合并计数）
    if (oldVersion < 7) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS command_history (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          command TEXT NOT NULL,
          hostId TEXT,
          usedAt INTEGER NOT NULL,
          useCount INTEGER NOT NULL DEFAULT 1
        )
      ''');
      await db.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_command_history_command ON command_history(command)');
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_command_history_usedAt ON command_history(usedAt)');
    }
    // v8: 用户自维护的内部运维规范（注入给 AI 的组织约定，作用域到主机组/单主机）
    if (oldVersion < 8) {
      await db.execute(_knowledgeRulesCreateSql);
    }
    // v9: Agent 滚动压缩摘要（O7：会话级整体摘要 + pinned 关键事实，
    //     与聊天模式的 summary 列分开，互不干扰）
    if (oldVersion < 9) {
      await db.execute(
        'ALTER TABLE conversations ADD COLUMN rollingSummary TEXT',
      );
    }
    // v10: 会话标题来源（auto/ai/user）。AI 自动命名只对 auto 占位标题生效，
    //      存量行统一视为 user，避免 AI 覆盖用户早已改过名的旧会话
    if (oldVersion < 10) {
      await db.execute(
        "ALTER TABLE conversations ADD COLUMN titleSource TEXT NOT NULL DEFAULT 'user'",
      );
    }
    // v11: SSH 主机身份信任记录，按路由、地址和算法隔离
    if (oldVersion < 11) {
      await db.execute(sshHostKeysCreateSql);
    } else if (oldVersion < 12) {
      await db.execute(
        'ALTER TABLE ssh_host_keys ADD COLUMN public_key_base64 TEXT',
      );
    }
    // v13: 命令解析与权限决策的结构化审计元数据；旧记录保持 null。
    if (oldVersion < 13) {
      await db.execute('ALTER TABLE audit_logs ADD COLUMN metadata TEXT');
    }
    // v14: 运维能力（变更计划 / 任务级 checkpoint / 主机画像 / 托管作业 / 定时 Runbook）
    // 全部为 additive：新表 + change_records 关联列；不修改既有列语义。
    if (oldVersion < 14 && newVersion >= 14) {
      await _createOpsTables(db);
      // 用 PRAGMA 探测后加列：重复执行/半迁移数据库也不会因 duplicate column 失败。
      // 极老/合成的迁移测试库可能没有 change_records，先探测表存在再动它。
      if (await _tableExists(db, 'change_records')) {
        await _ensureColumn(db, 'change_records', 'taskId', 'TEXT');
        await _ensureColumn(db, 'change_records', 'checkpointId', 'TEXT');
        await _ensureColumn(db, 'change_records', 'planId', 'TEXT');
        await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_change_records_taskId ON change_records(taskId)');
      }
      await _ensureColumn(db, 'host_profiles', 'previousJson', 'TEXT');
      await _ensureColumn(db, 'host_profiles', 'previousCollectedAt', 'INTEGER');
    }
    // v15: 主机记忆 + 连接草案 + 工作流草案（additive 新表，无既有列变更）
    // v16: 追加 runbook_drafts。建表方法幂等，老库从任一低版本升级走同一路径。
    if (oldVersion < 16 && newVersion >= 16) {
      await _createMemoryAndDraftTables(db);
    }
    // v17: host_memories 增加 forgottenAt，记录"被谁在何时淡忘"之前的原失效时间。
    // 只加列，老行留 null（表示那条淡忘发生在本次升级之前，原 TTL 已不可考）。
    if (oldVersion < 17 && newVersion >= 17) {
      await _ensureColumn(db, 'host_memories', 'forgottenAt', 'INTEGER');
    }
    // v18: 变更台账可读化（来源 / 目标 / 执行证据 / 回滚状态）。
    // 全部 additive：旧行新列留 null，读取层按"未知"降级；唯一回填是把旧
    // rolledBack=1 的行映射成 rollbackStatus='success'，保证 effective 口径统一。
    if (oldVersion < 18 && newVersion >= 18) {
      if (await _tableExists(db, 'change_records')) {
        await _ensureColumn(db, 'change_records', 'source', 'TEXT');
        await _ensureColumn(db, 'change_records', 'targets', 'TEXT');
        await _ensureColumn(db, 'change_records', 'exitCode', 'INTEGER');
        await _ensureColumn(db, 'change_records', 'durationMs', 'INTEGER');
        await _ensureColumn(db, 'change_records', 'outputExcerpt', 'TEXT');
        await _ensureColumn(db, 'change_records', 'diffAdditions', 'INTEGER');
        await _ensureColumn(db, 'change_records', 'diffDeletions', 'INTEGER');
        await _ensureColumn(db, 'change_records', 'rollbackStatus', 'TEXT');
        await _ensureColumn(db, 'change_records', 'rollbackAt', 'INTEGER');
        await _ensureColumn(db, 'change_records', 'rollbackError', 'TEXT');
        await db.rawUpdate(
          "UPDATE change_records SET rollbackStatus = 'success' "
          'WHERE rolledBack = 1 AND rollbackStatus IS NULL',
        );
      }
    }
    // v19: 台账查询下沉 SQL 的复合索引支撑（分页/主机聚合/任务步骤），
    // 纯 additive、幂等：重复执行不会因索引已存在失败。
    if (oldVersion < 19 && newVersion >= 19) {
      if (await _tableExists(db, 'change_records')) {
        await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_change_records_host_timestamp '
            'ON change_records(hostId, timestamp)');
        await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_change_records_conv_timestamp '
            'ON change_records(conversationId, timestamp)');
      }
    }
  }

  /// 表是否存在（迁移兜底用）
  static Future<bool> _tableExists(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
        [table]);
    return rows.isNotEmpty;
  }

  /// 幂等加列：列已存在或表不存在时静默跳过
  static Future<void> _ensureColumn(
      DatabaseExecutor db, String table, String column, String type) async {
    if (!await _tableExists(db, table)) return;
    final rows = await db.rawQuery('PRAGMA table_info($table)');
    if (rows.any((r) => r['name'] == column)) return;
    await db.execute('ALTER TABLE $table ADD COLUMN $column $type');
  }

  /// 关闭数据库
  /// 初始化阶段打开/校验失败时只关库，不触发刷盘与 DAO 队列等待。
  static Future<void> _closeAfterFailedOpen() async {
    final db = _db;
    _db = null;
    if (db == null) return;
    try {
      await db.close();
    } catch (_) {
      // 已进入失败路径，关闭异常不覆盖原始初始化错误
    }
  }

  /// 启动时台账保留期裁剪是否已执行（每进程一次）。
  /// `init() → _loadAllCaches() → reloadCaches()` 与 `main.dart` 初始化后的
  /// 二次 `reloadCaches()` 都会走到裁剪；不设防同一轮启动会裁两遍
  /// （最多 2×maxTrimPerRun 行、重复导出与提示）。缓存重载应当幂等。
  static bool _ledgerPruned = false;

  static Future<void> close() async {
    // 先等延迟刷盘与目标写链落盘，再等 DAO 队列，最后关库：否则 detached
    // 时最后一批消息/目标/active 选择会对着已关闭的数据库执行，
    // 异常被吞后表现为静默丢数据。
    try {
      await AgentNotifier.waitForPendingGoalWrites(
          budget: const Duration(seconds: 1));
    } catch (e) {
      // 关库兜底不能因目标写失败而中断，但必须留下诊断。
      agentLogger.warn('DbInit', '关库前等待目标写盘失败: $e');
    }
    try {
      await ConversationService()
          .flushAll()
          .timeout(const Duration(seconds: 1));
    } catch (e) {
      // flush 失败已由各刷盘路径记录日志，这里只保证继续关库
      agentLogger.warn('DbInit', '关库前刷盘失败或超时: $e');
    }
    try {
      await ConversationsDao.waitForPendingWrites()
          .timeout(const Duration(seconds: 1));
    } catch (e) {
      agentLogger.warn('DbInit', '关库前等待 DAO 写入队列失败或超时: $e');
    }
    await _db?.close();
    _db = null;
    _ledgerPruned = false;
  }

  /// 加载所有 DAO 内存缓存
  /// 在 init() 和 migrate() 之后调用，保证 sync 读路径数据可用
  static Future<void> _loadAllCaches() async {
    await reloadCaches();
  }

  /// 重新加载所有 DAO 内存缓存（迁移后调用，保证缓存与数据库一致）
  static Future<void> reloadCaches() async {
    // 安全审查 P3：先清洗存量明文凭据，再加载缓存。
    // 顺序不能反 —— 否则内存缓存里仍是旧明文，审计 UI 与 /export 会继续
    // 把凭据吐出去（导出走的是缓存，不是数据库）。
    await AuditLogsDao.purgeLegacySecrets();
    // 变更台账不再全量进内存（查询走 SQL 分页），改为启动时按保留期裁剪
    // 超期行（先导出 NDJSON 再删）；失败只告警，不阻塞其他缓存加载。
    // 先置位再执行：失败也不在同一进程的后续 reloadCaches 里反复重试。
    if (!_ledgerPruned) {
      _ledgerPruned = true;
      try {
        await ChangeRecordsDao.pruneExpired();
      } catch (e) {
        agentLogger.warn('DbInit', '台账保留期裁剪失败(忽略): $e');
      }
    }
    await Future.wait([
      HostsDao.loadCache(),
      AIModelsDao.loadCache(),
      AIEndpointsDao.loadCache(),
      ChatSessionsDao.loadCache(),
      SnippetsDao.loadCache(),
      ConversationsDao.loadCache(),
      ChangePlansDao.loadCache(),
      HostProfilesDao.loadCache(),
      TaskCheckpointsDao.loadCache(),
      ManagedJobsDao.loadCache(),
      RunbookSchedulesDao.loadCache(),
      RunbooksDao.loadCache(),
      KnowledgeRulesDao.loadCache(),
      HostMemoriesDao.loadCache(),
      HostDraftsDao.loadCache(),
      RunbookDraftsDao.loadCache(),
      SettingsDao.loadCache(),
      AuditLogsDao.loadCache(),
      CommandHistoryDao.loadCache(),
    ]);
  }
}
