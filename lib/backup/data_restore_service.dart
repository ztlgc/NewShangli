import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import 'backup_config.dart';
import 'restore_safety.dart';
import '../data/local/drift/app_database.dart';

import 'package:crypto/crypto.dart';

import 'webdav_client.dart';

import '../platform/app_platform.dart';

class DataRestoreService {
  DataRestoreService({Future<Directory> Function()? documentsDirectoryProvider})
    : _documentsDirectoryProvider =
          documentsDirectoryProvider ?? AppPlatform.documentsDirectory;

  final Future<Directory> Function() _documentsDirectoryProvider;

  Future<void> restoreFromRemote({
    required BackupConfig config,
    required BackupHistoryEntry entry,
    required void Function(String message) onProgress,
  }) async {
    final baseUrl = BackupConfig.parseAndNormalizeWebDavBaseUrl(
      config.webDavBaseUrl,
    );
    if (baseUrl == null) {
      throw const DataRestoreException('服务器地址格式不正确');
    }
    if (config.webDavUsername.trim().isEmpty || config.webDavPassword.isEmpty) {
      throw const DataRestoreException('请先配置 WebDAV 用户名与密码');
    }
    final docs = await _documentsDirectoryProvider();
    final tmpDir = Directory(
      p.join(
        docs.path,
        'backups',
        'restore_tmp',
        DateTime.now().microsecondsSinceEpoch.toString(),
      ),
    );
    await tmpDir.create(recursive: true);
    final guardDir = Directory(
      p.join(
        docs.path,
        'backups',
        'restore_guard',
        DateTime.now().microsecondsSinceEpoch.toString(),
      ),
    );
    await guardDir.create(recursive: true);
    final zipFile = File(p.join(tmpDir.path, 'restore.zip'));

    final remoteDir = BackupConfig.normalizeWebDavRemoteDir(
      config.webDavRemoteDir.trim(),
    );
    final remoteFileName = entry.fileName.trim();
    if (remoteFileName.isEmpty ||
        remoteFileName == '.' ||
        remoteFileName == '..' ||
        remoteFileName.contains('/') ||
        remoteFileName.contains(r'\')) {
      throw const DataRestoreException('备份文件名无效');
    }
    final remotePath = _buildRemotePath(
      remoteDir: remoteDir,
      fileName: remoteFileName,
    );
    final client = WebDavClient(
      baseUrl: baseUrl,
      username: config.webDavUsername.trim(),
      password: config.webDavPassword,
    );
    try {
      onProgress('正在下载备份包…');
      await client.getFile(
        remotePath: remotePath,
        outputFile: zipFile,
        onProgress: (sent, total) {},
      );
      onProgress('正在校验备份包…');
      await _restoreFromZip(
        zipFile: zipFile,
        docsDir: docs,
        guardDir: guardDir,
        onProgress: onProgress,
      );
    } finally {
      await client.close();
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
      await _cleanupGuardIfUnused(docs, guardDir);
    }
  }

  Future<void> restoreFromLocalZip({
    required File zipFile,
    required void Function(String message) onProgress,
  }) async {
    final docs = await _documentsDirectoryProvider();
    final guardDir = Directory(
      p.join(
        docs.path,
        'backups',
        'restore_guard',
        DateTime.now().microsecondsSinceEpoch.toString(),
      ),
    );
    await guardDir.create(recursive: true);

    onProgress('正在校验备份包…');
    try {
      await _restoreFromZip(
        zipFile: zipFile,
        docsDir: docs,
        guardDir: guardDir,
        onProgress: onProgress,
      );
    } finally {
      await _cleanupGuardIfUnused(docs, guardDir);
    }
  }

  /// 仅在不存在未完成恢复日志时删除保护副本；日志仍在说明它仍可能用于回退。
  static Future<void> _cleanupGuardIfUnused(
    Directory docs,
    Directory guardDir,
  ) async {
    try {
      if (await RestoreSafety.journal(docs).exists()) return;
      if (await guardDir.exists()) await guardDir.delete(recursive: true);
    } catch (_) {
      // 清理旧副本失败不影响已提交的恢复结果，也不影响下次恢复。
    }
  }

  Future<void> restoreFromLocalPath({
    required String zipFilePath,
    required void Function(String message) onProgress,
  }) {
    return restoreFromLocalZip(
      zipFile: File(zipFilePath),
      onProgress: onProgress,
    );
  }

  static final _restoring = <String>{};
  Future<void> _restoreFromZip({
    required File zipFile,
    required Directory docsDir,
    required Directory guardDir,
    required void Function(String message) onProgress,
  }) async {
    final key = p.normalize(p.absolute(docsDir.path));
    if (!_restoring.add(key)) throw const DataRestoreException('已有恢复任务正在运行');
    try {
      await RestoreSafety.recoverIfNeeded(docsDir);
      await _restoreFromZipUnlocked(
        zipFile: zipFile,
        docsDir: docsDir,
        guardDir: guardDir,
        onProgress: onProgress,
      );
    } finally {
      _restoring.remove(key);
    }
  }

  Future<void> _restoreFromZipUnlocked({
    required File zipFile,
    required Directory docsDir,
    required Directory guardDir,
    required void Function(String message) onProgress,
  }) async {
    if (!await zipFile.exists()) {
      throw const DataRestoreException('备份包不存在');
    }
    if (await zipFile.length() > RestoreSafety.maxZipBytes) {
      throw const DataRestoreException('备份文件超过 128 MB');
    }
    final bytes = await zipFile.readAsBytes();
    Archive archive;
    try {
      archive = RestoreSafety.decodeZip(bytes);
    } catch (_) {
      throw const DataRestoreException('备份包不是有效的 ZIP 文件');
    }
    RestoreSafety.validateArchive(archive);
    ArchiveFile? manifestEntry;
    for (final file in archive.files) {
      if (file.name == 'manifest.json') {
        manifestEntry = file;
        break;
      }
    }
    if (manifestEntry == null) {
      throw const DataRestoreException('备份包缺少 manifest.json');
    }
    final Map<dynamic, dynamic> manifest;
    try {
      final manifestRaw = utf8.decode(manifestEntry.content as List<int>);
      final decoded = jsonDecode(manifestRaw);
      if (decoded is! Map) throw const FormatException('manifest 内容无效');
      manifest = decoded;
    } on FormatException catch (e) {
      throw DataRestoreException('manifest 内容无效：${e.message}');
    } catch (_) {
      throw const DataRestoreException('manifest 内容无效');
    }
    final rawDbFile = manifest['dbFile'];
    final Object? dbFileInArchive =
        rawDbFile ?? 'db/newshangli_drift.snapshot.sqlite';
    if (dbFileInArchive is! String || !_isSafeArchivePath(dbFileInArchive)) {
      throw const DataRestoreException('manifest 数据库路径无效');
    }
    final mediaIncluded = manifest['mediaIncluded'];
    if (mediaIncluded is! bool) {
      throw const DataRestoreException('manifest 媒体标记无效');
    }
    ArchiveFile? dbEntry;
    for (final file in archive.files) {
      if (file.name == dbFileInArchive) {
        dbEntry = file;
        break;
      }
    }
    if (dbEntry == null) {
      throw DataRestoreException('备份包缺少数据库文件：$dbFileInArchive');
    }

    final stagedDb = File(p.join(guardDir.path, 'incoming.sqlite'));
    final incomingBytes = dbEntry.content as List<int>;
    final expectedHash = manifest['dbSha256'];
    final expectedSize = manifest['dbSizeBytes'];
    if (expectedHash is! String ||
        (expectedSize != null && expectedSize is! int) ||
        (expectedSize is int && expectedSize != incomingBytes.length) ||
        sha256.convert(incomingBytes).toString() != expectedHash ||
        manifest['formatVersion'] != 1 ||
        manifest['schemaVersion'] != AppDatabase.currentSchemaVersion) {
      throw const DataRestoreException('备份版本或校验和不匹配');
    }
    await stagedDb.writeAsBytes(incomingBytes, flush: true);
    RestoreSafety.validateDatabase(stagedDb, AppDatabase.currentSchemaVersion);
    RestoreSafety.rebaseMedia(
      stagedDb,
      docsDir,
      archive.files.map((f) => f.name).toSet(),
      includeMedia: mediaIncluded,
    );
    final dbPath = p.join(docsDir.path, 'newshangli_drift.sqlite');
    final walPath = '$dbPath-wal';
    final shmPath = '$dbPath-shm';
    final dbFile = File(dbPath);
    final walFile = File(walPath);
    final shmFile = File(shmPath);
    final guardDb = File(p.join(guardDir.path, 'newshangli_drift.sqlite'));
    final guardWal = File(p.join(guardDir.path, 'newshangli_drift.sqlite-wal'));
    final guardShm = File(p.join(guardDir.path, 'newshangli_drift.sqlite-shm'));
    final mediaDir = Directory(p.join(docsDir.path, 'media'));
    final guardMediaDir = Directory(p.join(guardDir.path, 'media'));

    if (await dbFile.exists()) {
      await dbFile.copy(guardDb.path);
    }
    if (await walFile.exists()) {
      await walFile.copy(guardWal.path);
    }
    if (await shmFile.exists()) {
      await shmFile.copy(guardShm.path);
    }
    if (await mediaDir.exists()) {
      await _copyDir(mediaDir, guardMediaDir);
    }

    await RestoreSafety.begin(docsDir, guardDir);
    try {
      onProgress('正在恢复数据库…');
      if (await dbFile.exists()) await dbFile.delete();
      await stagedDb.rename(dbFile.path);
      if (await walFile.exists()) await walFile.delete();
      if (await shmFile.exists()) await shmFile.delete();

      onProgress('正在恢复媒体文件…');
      await _restoreMediaFromArchive(archive: archive, docsDir: docsDir);
      RestoreSafety.validateDatabase(dbFile, AppDatabase.currentSchemaVersion);
      await RestoreSafety.journal(docsDir).delete();
    } catch (e) {
      await RestoreSafety.recoverIfNeeded(docsDir);
      throw DataRestoreException('恢复失败，已回滚：$e');
    }
  }

  Future<void> _restoreMediaFromArchive({
    required Archive archive,
    required Directory docsDir,
  }) async {
    final mediaEntries = archive.files.where(
      (e) => e.name.startsWith('media/'),
    );
    final mediaRoot = Directory(p.join(docsDir.path, 'media'));
    if (await mediaRoot.exists()) {
      await mediaRoot.delete(recursive: true);
    }
    await mediaRoot.create(recursive: true);
    for (final entry in mediaEntries) {
      if (entry.isFile == false) continue;
      final output = File(
        p.join(docsDir.path, entry.name.replaceAll('/', p.separator)),
      );
      await output.parent.create(recursive: true);
      await output.writeAsBytes(entry.content as List<int>, flush: true);
    }
  }

  Future<void> _copyDir(Directory from, Directory to) async {
    await to.create(recursive: true);
    await for (final entity in from.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relative = p.relative(entity.path, from: from.path);
      final out = File(p.join(to.path, relative));
      await out.parent.create(recursive: true);
      await entity.copy(out.path);
    }
  }

  String _buildRemotePath({
    required String remoteDir,
    required String fileName,
  }) {
    final dir = remoteDir.trim();
    if (dir.isEmpty) return fileName;
    var normalized = dir;
    normalized = normalized.startsWith('/')
        ? normalized.substring(1)
        : normalized;
    normalized = normalized.endsWith('/')
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
    return p.posix.join(normalized, fileName);
  }

  static bool _isSafeArchivePath(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.contains('\u0000')) return false;
    if (trimmed.startsWith('/') || trimmed.contains(':')) return false;
    return !trimmed.replaceAll(r'\', '/').split('/').contains('..');
  }
}

class DataRestoreException implements Exception {
  const DataRestoreException(this.message);

  final String message;

  @override
  String toString() => message;
}
