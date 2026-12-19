import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:newshangli/data/local/drift/app_database.dart';
import 'package:newshangli/media/media_cleanup_service.dart';
import 'package:path/path.dart' as p;

void main() {
  group('MediaCleanupService', () {
    late Directory tempDir;
    late AppDatabase db;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('newshangli_cleanup_');
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    });

    File mediaFile(String relativePath, List<int> bytes) {
      final file = File(p.join(tempDir.path, relativePath));
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(bytes, flush: true);
      return file;
    }

    test('只删除没有任何账簿、记录或联系人引用的应用媒体文件', () async {
      final now = DateTime(2026, 12, 1).millisecondsSinceEpoch;
      final bookAttachment = mediaFile(
        'media/attachments/book_keep.png',
        const <int>[1],
      );
      final avatar = mediaFile('media/avatars/avatar_keep.png', const <int>[2]);
      final recordAttachment = mediaFile(
        'media/attachments/record_keep.png',
        const <int>[3],
      );
      final orphan = mediaFile('media/attachments/orphan.png', const <int>[4]);
      final outside = File(p.join(tempDir.path, 'outside.txt'))
        ..writeAsStringSync('outside');

      final bookId = await db.accountBooksDao.insertOne(
        AccountBooksCompanion.insert(
          name: '默认账簿',
          attachments: Value(<String>[bookAttachment.path]),
          bookTime: Value(now),
          createdAt: now,
          updatedAt: now,
        ),
      );
      await db
          .into(db.persons)
          .insert(
            PersonsCompanion.insert(
              personId: const Value('person_1'),
              bookId: bookId,
              name: '张三',
              avatarUri: Value(avatar.path),
              createdAt: now,
              updatedAt: now,
            ),
          );
      await db
          .into(db.giftRecords)
          .insert(
            GiftRecordsCompanion.insert(
              recordId: const Value('record_1'),
              bookId: bookId,
              personId: 'person_1',
              amountCent: 100,
              eventName: const Value('婚礼'),
              occurredAt: now,
              attachments: Value(<String>[recordAttachment.path]),
              createdAt: now,
              updatedAt: now,
            ),
          );

      final cleanup = MediaCleanupService(
        documentsDirectoryProvider: () async => tempDir,
      );
      await cleanup.deleteUnreferenced(db, [
        bookAttachment.path,
        avatar.path,
        recordAttachment.path,
        orphan.path,
        outside.path,
        'https://example.com/avatar.png',
        p.join(tempDir.path, 'media', 'attachments', 'missing.png'),
      ]);

      expect(await bookAttachment.exists(), isTrue);
      expect(await avatar.exists(), isTrue);
      expect(await recordAttachment.exists(), isTrue);
      expect(await orphan.exists(), isFalse);
      expect(await outside.exists(), isTrue);
    });

    test('共享路径仍被其他记录引用时保留，取消引用后才删除', () async {
      final now = DateTime(2026, 12, 1).millisecondsSinceEpoch;
      final shared = mediaFile('media/attachments/shared.png', const <int>[5]);
      final bookId = await db.accountBooksDao.insertOne(
        AccountBooksCompanion.insert(
          name: '默认账簿',
          bookTime: Value(now),
          createdAt: now,
          updatedAt: now,
        ),
      );
      await db
          .into(db.persons)
          .insert(
            PersonsCompanion.insert(
              personId: const Value('person_1'),
              bookId: bookId,
              name: '张三',
              createdAt: now,
              updatedAt: now,
            ),
          );
      for (final id in ['record_1', 'record_2']) {
        await db
            .into(db.giftRecords)
            .insert(
              GiftRecordsCompanion.insert(
                recordId: Value(id),
                bookId: bookId,
                personId: 'person_1',
                amountCent: 100,
                occurredAt: now,
                attachments: Value(<String>[shared.path]),
                createdAt: now,
                updatedAt: now,
              ),
            );
      }
      final cleanup = MediaCleanupService(
        documentsDirectoryProvider: () async => tempDir,
      );

      await (db.delete(
        db.giftRecords,
      )..where((t) => t.recordId.equals('record_1'))).go();
      await cleanup.deleteUnreferenced(db, [shared.path]);
      expect(await shared.exists(), isTrue);

      await db
          .update(db.giftRecords)
          .write(const GiftRecordsCompanion(attachments: Value(null)));
      await cleanup.deleteUnreferenced(db, [shared.path]);
      expect(await shared.exists(), isFalse);
    });
  });
}
