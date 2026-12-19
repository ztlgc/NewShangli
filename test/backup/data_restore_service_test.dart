import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:newshangli/backup/backup_config.dart';
import 'package:newshangli/backup/data_backup_service.dart';
import 'package:newshangli/backup/data_restore_service.dart';
import 'package:newshangli/data/local/drift/app_database.dart';
import 'package:path/path.dart' as p;

void main() {
  group('DataRestoreService local zip restore', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('newshangli_restore_');
    });

    tearDown(() async {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    });

    test('旧格式和伪数据库被拒绝，原数据库与媒体保持不变', () async {
      final dbFile = File('${tempDir.path}/newshangli_drift.sqlite');
      await dbFile.writeAsBytes(const <int>[1, 1, 1], flush: true);
      final oldMedia = File('${tempDir.path}/media/avatars/old.png');
      await oldMedia.parent.create(recursive: true);
      await oldMedia.writeAsBytes(const <int>[2], flush: true);

      final archive = Archive();
      archive.addFile(
        ArchiveFile('db/newshangli_drift.snapshot.sqlite', 3, const <int>[
          7,
          8,
          9,
        ]),
      );
      final manifestBytes = utf8.encode(
        jsonEncode(<String, Object?>{
          'dbFile': 'db/newshangli_drift.snapshot.sqlite',
          'backupMode': 'snapshot_vacuum_into',
        }),
      );
      archive.addFile(
        ArchiveFile('manifest.json', manifestBytes.length, manifestBytes),
      );
      archive.addFile(
        ArchiveFile('media/avatars/new.png', 2, const <int>[5, 6]),
      );
      final zipFile = File('${tempDir.path}/restore.zip');
      await zipFile.writeAsBytes(ZipEncoder().encode(archive)!, flush: true);

      final service = DataRestoreService(
        documentsDirectoryProvider: () async => tempDir,
      );
      await expectLater(
        service.restoreFromLocalZip(zipFile: zipFile, onProgress: (_) {}),
        throwsA(isA<DataRestoreException>()),
      );

      expect(await dbFile.readAsBytes(), const <int>[1, 1, 1]);
      expect(File('${tempDir.path}/media/avatars/new.png').existsSync(), false);
      expect(oldMedia.existsSync(), true);
    });

    test('本地ZIP非法时返回明确错误', () async {
      final zipFile = File('${tempDir.path}/invalid.zip');
      await zipFile.writeAsBytes(const <int>[1, 2, 3], flush: true);
      final service = DataRestoreService(
        documentsDirectoryProvider: () async => tempDir,
      );

      await expectLater(
        service.restoreFromLocalZip(zipFile: zipFile, onProgress: (_) {}),
        throwsA(
          isA<DataRestoreException>().having(
            (e) => e.message,
            'message',
            '备份包不是有效的 ZIP 文件',
          ),
        ),
      );
      final guardRoot = Directory('${tempDir.path}/backups/restore_guard');
      expect(!await guardRoot.exists() || guardRoot.listSync().isEmpty, isTrue);
    });

    test('manifest 字段类型错误时拒绝且不触碰现有数据，并清理保护目录', () async {
      final dbFile = File('${tempDir.path}/newshangli_drift.sqlite');
      await dbFile.writeAsBytes(const <int>[1, 1, 1], flush: true);
      final archive = Archive();
      archive.addFile(
        ArchiveFile('db/newshangli_drift.snapshot.sqlite', 3, const <int>[
          7,
          8,
          9,
        ]),
      );
      final manifestBytes = utf8.encode(
        jsonEncode(<String, Object?>{
          'dbFile': 123,
          'mediaIncluded': true,
          'dbSha256': '0' * 64,
          'formatVersion': 1,
          'schemaVersion': 15,
        }),
      );
      archive.addFile(
        ArchiveFile('manifest.json', manifestBytes.length, manifestBytes),
      );
      final zipFile = File('${tempDir.path}/bad_manifest.zip');
      await zipFile.writeAsBytes(ZipEncoder().encode(archive)!, flush: true);

      final service = DataRestoreService(
        documentsDirectoryProvider: () async => tempDir,
      );
      await expectLater(
        service.restoreFromLocalZip(zipFile: zipFile, onProgress: (_) {}),
        throwsA(
          isA<DataRestoreException>().having(
            (e) => e.message,
            'message',
            contains('manifest 数据库路径无效'),
          ),
        ),
      );
      expect(await dbFile.readAsBytes(), const <int>[1, 1, 1]);
      final guardRoot = Directory('${tempDir.path}/backups/restore_guard');
      expect(!await guardRoot.exists() || guardRoot.listSync().isEmpty, isTrue);
    });

    test('本地ZIP缺少manifest时返回明确错误', () async {
      final archive = Archive();
      archive.addFile(
        ArchiveFile('db/newshangli_drift.snapshot.sqlite', 3, const <int>[
          7,
          8,
          9,
        ]),
      );
      final zipFile = File('${tempDir.path}/missing_manifest.zip');
      await zipFile.writeAsBytes(ZipEncoder().encode(archive)!, flush: true);
      final service = DataRestoreService(
        documentsDirectoryProvider: () async => tempDir,
      );

      await expectLater(
        service.restoreFromLocalZip(zipFile: zipFile, onProgress: (_) {}),
        throwsA(
          isA<DataRestoreException>().having(
            (e) => e.message,
            'message',
            '备份包缺少 manifest.json',
          ),
        ),
      );
    });

    test('成功恢复后删除旧数据的保护副本并写入目标目录', () async {
      final sourceDocs = await Directory.systemTemp.createTemp(
        'newshangli_restore_src_',
      );
      final targetDocs = await Directory.systemTemp.createTemp(
        'newshangli_restore_dst_',
      );
      addTearDown(() async {
        for (final dir in [sourceDocs, targetDocs]) {
          try {
            if (await dir.exists()) await dir.delete(recursive: true);
          } catch (_) {}
        }
      });
      final now = DateTime(2026, 12, 1).millisecondsSinceEpoch;
      final sourceDb = AppDatabase.forTesting(
        NativeDatabase(
          File(p.join(sourceDocs.path, 'newshangli_drift.sqlite')),
        ),
      );
      final bookId = await sourceDb.accountBooksDao.insertOne(
        AccountBooksCompanion.insert(
          name: '默认账簿',
          bookTime: Value(now),
          createdAt: now,
          updatedAt: now,
        ),
      );
      final personId = await sourceDb.personsDao.insertOne(
        PersonsCompanion.insert(
          personId: const Value('person_1'),
          bookId: bookId,
          name: '张三',
          createdAt: now,
          updatedAt: now,
        ),
      );
      await sourceDb
          .into(sourceDb.giftRecords)
          .insert(
            GiftRecordsCompanion.insert(
              bookId: bookId,
              personId: personId,
              amountCent: 123,
              eventName: const Value('婚礼'),
              occurredAt: now,
              createdAt: now,
              updatedAt: now,
            ),
          );
      await sourceDb.close();

      final backupFile = await DataBackupService(
        documentsDirectoryProvider: () async => sourceDocs,
      ).buildLocalBackupZip(onProgress: (_) {}, includeMedia: false);

      await DataRestoreService(
        documentsDirectoryProvider: () async => targetDocs,
      ).restoreFromLocalZip(zipFile: backupFile, onProgress: (_) {});

      final guardRoot = Directory(
        p.join(targetDocs.path, 'backups', 'restore_guard'),
      );
      expect(!await guardRoot.exists() || guardRoot.listSync().isEmpty, isTrue);

      final restoredDb = AppDatabase.forTesting(
        NativeDatabase(
          File(p.join(targetDocs.path, 'newshangli_drift.sqlite')),
        ),
      );
      expect((await restoredDb.personsDao.listAll()).single.name, '张三');
      final records = await restoredDb.giftRecordsDao
          .listAllWithPersonInAllBooks();
      expect(records.single.record.amountCent, 123);
      await restoredDb.close();
    });
  });

  test('DataRestoreService 服务器地址非法时拦截', () async {
    final service = DataRestoreService();
    const config = BackupConfig(
      webDavEnabled: true,
      webDavBaseUrl: 'not-a-url',
      webDavUsername: 'user',
      webDavPassword: 'pass',
      webDavRemoteDir: 'backup/newshangli',
      autoBackupEnabled: false,
      backupFrequency: BackupFrequency.daily,
    );
    final entry = BackupHistoryEntry(
      type: BackupHistoryType.manual,
      at: DateTime(2026, 1, 1),
      fileName: 'backup.zip',
      sizeBytes: 1024,
    );
    await expectLater(
      service.restoreFromRemote(
        config: config,
        entry: entry,
        onProgress: (_) {},
      ),
      throwsA(isA<DataRestoreException>()),
    );
  });
}
