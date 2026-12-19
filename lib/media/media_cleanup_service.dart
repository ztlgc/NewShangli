import 'dart:convert';
import 'dart:io';

import '../data/local/drift/app_database.dart';
import 'media_storage_service.dart';

/// 尽力清理不再被任何账簿、记录或联系人引用的本地媒体文件。
///
/// 业务表提交后再调用，避免数据库保存失败时误删仍被引用的文件；
/// 清理失败不会向上抛出，也不能把已成功的保存或删除回报为失败。
class MediaCleanupService {
  MediaCleanupService({
    Future<Directory> Function()? documentsDirectoryProvider,
  }) : _mediaStorage = MediaStorageService(
         documentsDirectoryProvider: documentsDirectoryProvider,
       );

  final MediaStorageService _mediaStorage;

  Future<void> deleteUnreferenced(
    AppDatabase db,
    Iterable<String?> candidates,
  ) async {
    try {
      final candidateByKey = <String, String>{};
      for (final raw in candidates) {
        final absolute = await _mediaStorage.toAbsolutePath(raw);
        if (absolute == null) continue;
        candidateByKey.putIfAbsent(_comparisonKey(absolute), () => absolute);
      }
      if (candidateByKey.isEmpty) return;

      final referenced = await _collectReferencedMediaKeys(db);
      for (final entry in candidateByKey.entries) {
        if (referenced.contains(entry.key)) continue;
        await _mediaStorage.deleteStoredPath(entry.value);
      }
    } catch (_) {
      // 清理为最佳努力；残留文件可在后续操作中继续清理。
    }
  }

  Future<Set<String>> _collectReferencedMediaKeys(AppDatabase db) async {
    final referenced = <String>{};
    Future<void> addAll(Iterable<String?> values) async {
      for (final raw in values) {
        final absolute = await _mediaStorage.toAbsolutePath(raw);
        if (absolute != null) referenced.add(_comparisonKey(absolute));
      }
    }

    final avatars = await db
        .customSelect(
          'SELECT avatar_uri AS value FROM person WHERE avatar_uri IS NOT NULL',
        )
        .get();
    await addAll(avatars.map((row) => row.read<String?>('value')));

    for (final table in const ['account_book', 'gift_record']) {
      final rows = await db
          .customSelect(
            'SELECT attachments AS value FROM $table '
            'WHERE attachments IS NOT NULL',
          )
          .get();
      for (final row in rows) {
        final raw = row.read<String?>('value');
        if (raw == null || raw.trim().isEmpty) continue;
        try {
          final decoded = jsonDecode(raw);
          if (decoded is List) {
            await addAll(decoded.whereType<String>());
          }
        } catch (_) {
          // 历史异常 JSON 不视为可删除依据；保留其可能引用的文件。
        }
      }
    }
    return referenced;
  }

  String _comparisonKey(String absolutePath) {
    final normalized = absolutePath.toLowerCase();
    return Platform.isWindows ? normalized : absolutePath;
  }
}
