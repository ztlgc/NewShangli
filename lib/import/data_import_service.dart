import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:excel/excel.dart';
import 'package:path/path.dart' as p;

import '../data/local/drift/app_database.dart';
import '../media/media_storage_service.dart';
import '../backup/restore_safety.dart';
import 'csv_document.dart';
import 'import_value_codec.dart';

import '../platform/app_platform.dart';

enum DataImportFormat { csv, xlsx }

enum DataImportStatus { pending, running, paused, completed, failed, canceled }

enum DataImportKind { recordsAndPersons, recordsOnly, personsOnly }

const String _kMediaZipPathField = '__media_zip_path__';

class DataImportException implements Exception {
  const DataImportException(this.message);
  final String message;

  @override
  String toString() => message;
}

class DataImportProgress {
  const DataImportProgress({
    required this.jobId,
    required this.status,
    required this.processedRows,
    required this.successRows,
    required this.skippedRows,
    required this.failedRows,
  });

  final String jobId;
  final DataImportStatus status;
  final int processedRows;
  final int successRows;
  final int skippedRows;
  final int failedRows;
}

class DataImportRunHandle {
  DataImportRunHandle._({
    required this.jobId,
    required this.progress,
    required this.pause,
    required this.cancel,
  });

  final String jobId;
  final Stream<DataImportProgress> progress;
  final Future<void> Function() pause;
  final Future<void> Function() cancel;
}

class ImportDuplicate {
  const ImportDuplicate({
    required this.rowIndex,
    required this.personName,
    required this.amountCent,
    required this.direction,
  });
  final int rowIndex;
  final String personName;
  final int amountCent;
  final String direction;
}

typedef ImportDuplicateDecision = Future<bool> Function(
  ImportDuplicate duplicate,
);

class DataImportService {
  DataImportService({
    required AppDatabase db,
    Future<Directory> Function()? documentsDirectoryProvider,
  }) : _db = db,
       _documentsDirectoryProvider =
           documentsDirectoryProvider ?? AppPlatform.documentsDirectory;

  final AppDatabase _db;
  final Future<Directory> Function() _documentsDirectoryProvider;

  Future<String> createJob({
    required String bookId,
    required String sourceFilePath,
    required DataImportKind kind,
    Map<String, String?>? fieldMapping,
    String? mediaZipPath,
  }) async {
    final f = File(sourceFilePath);
    if (!await f.exists()) {
      throw const DataImportException('文件不存在');
    }

    final ext = p.extension(sourceFilePath).toLowerCase();
    final format = switch (ext) {
      '.csv' => DataImportFormat.csv,
      '.xlsx' => DataImportFormat.xlsx,
      _ => throw DataImportException('不支持的文件类型：$ext'),
    };

    final stat = await f.stat();
    final fileName = p.basename(sourceFilePath);
    final fileHash = await _sha256OfFile(f);
    final mediaZipRaw = (mediaZipPath ?? '').trim();
    final zip = mediaZipRaw.isEmpty ? null : File(mediaZipRaw);
    if (zip != null && !await zip.exists()) {
      throw const DataImportException('媒体ZIP文件不存在');
    }

    File? copiedSource;
    File? copiedLog;
    File? copiedZip;
    try {
      final (dest, sourceCreated) = await _copyToImportDir(
        source: f,
        fileName: fileName,
        fileHash: fileHash,
      );
      if (sourceCreated) copiedSource = dest;

      final (logFile, logCreated) = await _prepareLogFile(jobId: _db.newId());
      if (logCreated) copiedLog = logFile;

      final now = DateTime.now().millisecondsSinceEpoch;
      final normalizedMapping = <String, String>{
        for (final entry in (fieldMapping ?? const <String, String?>{}).entries)
          if (entry.value != null) entry.key.trim(): entry.value!.trim(),
      };
      if (zip != null) {
        final zipHash = await _sha256OfFile(zip);
        final (zipDest, zipCreated) = await _copyToImportDir(
          source: zip,
          fileName: p.basename(zip.path),
          fileHash: zipHash,
        );
        if (zipCreated) copiedZip = zipDest;
        normalizedMapping[_kMediaZipPathField] = zipDest.path;
      }
      final mappingJson = normalizedMapping.isEmpty
          ? null
          : jsonEncode(normalizedMapping);

      return await _db.dataImportJobsDao.insertOne(
        DataImportJobsCompanion.insert(
          bookId: bookId,
          filePath: dest.path,
          fileName: fileName,
          fileHash: fileHash,
          fileSize: stat.size,
          format: format.name,
          status: DataImportStatus.pending.name,
          importKind: kind.name,
          mappingJson: mappingJson == null
              ? const Value.absent()
              : Value(mappingJson),
          errorLogPath: Value(logFile.path),
          startedAt: now,
          updatedAt: now,
        ),
      );
    } catch (_) {
      for (final created in [copiedSource, copiedZip, copiedLog]) {
        if (created == null) continue;
        try {
          if (await created.exists()) await created.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  static final _running = Expando<Set<String>>();
  static bool isRunning(AppDatabase db) => _running[db]?.isNotEmpty ?? false;

  Future<DataImportRunHandle> start(
    String jobId, {
    ImportDuplicateDecision? onDuplicate,
  }) async {
    final job = await _db.dataImportJobsDao.findById(jobId);
    if (job == null) {
      throw const DataImportException('导入任务不存在');
    }
    if (job.status == DataImportStatus.completed.name) {
      throw const DataImportException('该任务已完成，无法重复导入');
    }
    if (job.status == DataImportStatus.canceled.name) {
      throw const DataImportException('该任务已取消，无法继续导入');
    }

    final running = _running[_db] ??= <String>{};
    if (running.isNotEmpty) throw const DataImportException('已有任务正在导入，请等待完成');
    running.add(jobId);
    final controller = StreamController<DataImportProgress>();
    var paused = false;
    var canceled = false;

    Future<void> setStatus(DataImportStatus status, {int? finishedAt}) async {
      await (_db.update(
        _db.dataImportJobs,
      )..where((t) => t.jobId.equals(jobId))).write(
        DataImportJobsCompanion(
          status: Value(status.name),
          finishedAt: finishedAt == null
              ? const Value.absent()
              : Value(finishedAt),
          updatedAt: Value(DateTime.now().millisecondsSinceEpoch),
        ),
      );
      controller.add(
        DataImportProgress(
          jobId: jobId,
          status: status,
          processedRows: job.processedRows,
          successRows: job.successRows,
          skippedRows: job.skippedRows,
          failedRows: job.failedRows,
        ),
      );
    }

    unawaited(() async {
      try {
        await setStatus(DataImportStatus.running);
        final updatedJob = await _db.dataImportJobsDao.findById(jobId);
        if (updatedJob == null) throw const DataImportException('导入任务不存在');

        final kind = DataImportKind.values.firstWhere(
          (e) => e.name == updatedJob.importKind,
          orElse: () => DataImportKind.recordsAndPersons,
        );
        final format = DataImportFormat.values.firstWhere(
          (e) => e.name == updatedJob.format,
          orElse: () => DataImportFormat.csv,
        );

        final runner = _ImportRunner(
          db: _db,
          documentsDirectoryProvider: _documentsDirectoryProvider,
          onDuplicate: onDuplicate,
          job: updatedJob,
          kind: kind,
          format: format,
          shouldPause: () => paused,
          shouldCancel: () => canceled,
          onProgress: (p) => controller.add(p),
          onLog: (line) => _appendLog(updatedJob.errorLogPath, line),
        );
        final endStatus = await runner.run();

        final now = DateTime.now().millisecondsSinceEpoch;
        if (endStatus == DataImportStatus.paused) {
          await (_db.update(
            _db.dataImportJobs,
          )..where((t) => t.jobId.equals(jobId))).write(
            DataImportJobsCompanion(
              status: Value(DataImportStatus.paused.name),
              updatedAt: Value(now),
            ),
          );
        } else {
          await (_db.update(
            _db.dataImportJobs,
          )..where((t) => t.jobId.equals(jobId))).write(
            DataImportJobsCompanion(
              status: Value(endStatus.name),
              finishedAt: Value(now),
              updatedAt: Value(now),
            ),
          );
        }
        final finalJob = await _db.dataImportJobsDao.findById(jobId);
        controller.add(
          DataImportProgress(
            jobId: jobId,
            status: endStatus,
            processedRows: finalJob?.processedRows ?? 0,
            successRows: finalJob?.successRows ?? 0,
            skippedRows: finalJob?.skippedRows ?? 0,
            failedRows: finalJob?.failedRows ?? 0,
          ),
        );
      } catch (e) {
        final terminal = canceled
            ? DataImportStatus.canceled
            : DataImportStatus.failed;
        await _appendLog(
          job.errorLogPath,
          canceled ? '导入已取消，已提交批次保留。' : '导入中断，已提交批次保留，可从断点继续：$e',
        );
        final now = DateTime.now().millisecondsSinceEpoch;
        await (_db.update(
          _db.dataImportJobs,
        )..where((t) => t.jobId.equals(jobId))).write(
          DataImportJobsCompanion(
            status: Value(terminal.name),
            finishedAt: Value(now),
            updatedAt: Value(now),
          ),
        );
        final finalJob = await _db.dataImportJobsDao.findById(jobId);
        controller.add(
          DataImportProgress(
            jobId: jobId,
            status: terminal,
            processedRows: finalJob?.processedRows ?? job.processedRows,
            successRows: finalJob?.successRows ?? job.successRows,
            skippedRows: finalJob?.skippedRows ?? job.skippedRows,
            failedRows:
                finalJob?.failedRows ??
                (canceled ? job.failedRows : job.failedRows + 1),
          ),
        );
        running.remove(jobId);
        await controller.close();
        return;
      }
      running.remove(jobId);
      await controller.close();
    }());

    return DataImportRunHandle._(
      jobId: jobId,
      progress: controller.stream,
      pause: () async {
        paused = true;
      },
      cancel: () async {
        canceled = true;
      },
    );
  }

  Future<String> _sha256OfFile(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  Future<(File, bool)> _copyToImportDir({
    required File source,
    required String fileName,
    required String fileHash,
  }) async {
    final dir = await _documentsDirectoryProvider();
    final importDir = Directory(p.join(dir.path, 'imports', 'files'));
    await importDir.create(recursive: true);
    final ext = p.extension(fileName);
    final dest = File(p.join(importDir.path, '$fileHash$ext'));
    if (await dest.exists()) return (dest, false);
    await source.copy(dest.path);
    return (dest, true);
  }

  Future<(File, bool)> _prepareLogFile({required String jobId}) async {
    final dir = await _documentsDirectoryProvider();
    final logDir = Directory(p.join(dir.path, 'imports', 'logs'));
    await logDir.create(recursive: true);
    final file = File(p.join(logDir.path, '$jobId.log.txt'));
    if (await file.exists()) return (file, false);
    await file.writeAsString('', flush: true);
    return (file, true);
  }

  Future<void> _appendLog(String? logPath, String line) async {
    if (logPath == null) return;
    try {
      final f = File(logPath);
      await f.writeAsString('$line\n', mode: FileMode.append, flush: false);
    } catch (_) {}
  }
}

class _ImportRunner {
  _ImportRunner({
    required AppDatabase db,
    required DataImportJob job,
    required Future<Directory> Function() documentsDirectoryProvider,
    required ImportDuplicateDecision? onDuplicate,
    required DataImportKind kind,
    required DataImportFormat format,
    required bool Function() shouldPause,
    required bool Function() shouldCancel,
    required void Function(DataImportProgress) onProgress,
    required Future<void> Function(String) onLog,
  }) : _db = db,
       _job = job,
       _onDuplicate = onDuplicate,
       _kind = kind,
       _format = format,
       _shouldPause = shouldPause,
       _shouldCancel = shouldCancel,
       _onProgress = onProgress,
       _onLog = onLog,
       _processedRows = job.processedRows,
       _successRows = job.successRows,
       _skippedRows = job.skippedRows,
       _failedRows = job.failedRows,
       _lastRowIndex = job.lastRowIndex,
       _fieldMapping = _parseMapping(job.mappingJson) {
    _mediaStorageService = MediaStorageService(
      documentsDirectoryProvider: documentsDirectoryProvider,
    );
  }

  final AppDatabase _db;
  final DataImportJob _job;
  final ImportDuplicateDecision? _onDuplicate;
  final Set<String> _ambiguousPersonKeys = <String>{};
  final Map<String, AccountBooksCompanion> _pendingBooks = {};
  final DataImportKind _kind;
  final DataImportFormat _format;
  final bool Function() _shouldPause;
  final bool Function() _shouldCancel;
  final void Function(DataImportProgress) _onProgress;
  final Future<void> Function(String) _onLog;

  int _processedRows;
  int _successRows;
  int _skippedRows;
  int _failedRows;
  int _lastRowIndex;
  int _pendingSuccessRows = 0;
  final Map<String, String> _fieldMapping;
  late final MediaStorageService _mediaStorageService;
  Map<String, List<_IndexedMediaEntry>>? _mediaEntriesByBaseName;
  Map<String, _IndexedMediaEntry>? _mediaEntriesByArchivePath;
  final Map<String, String> _materializedMediaPathCache = <String, String>{};
  final List<String> _pendingMediaPaths = [];
  bool get _hasMediaZip =>
      (_fieldMapping[_kMediaZipPathField] ?? '').trim().isNotEmpty;

  final Map<String, String> _personIdByKey = <String, String>{};
  final Set<String> _existingPersonIds = <String>{};
  final Set<String> _existingRecordIds = <String>{};
  final Set<String> _seenRecordKeys = <String>{};
  final Map<String, String> _bookIdByName = <String, String>{};
  final Set<String> _ambiguousBookNames = {};

  static const _kType = '数据类型';
  static const _kPersonId = '联系人ID';
  static const _kPersonName = '联系人姓名';
  static const _kRelationship = '联系人关系';
  static const _kPhone = '手机号';
  static const _kDirection = '收支方向';
  static const _kAmountYuan = '金额(元)';
  static const _kEvent = '事由';
  static const _kOccurred = '发生时间';
  static const _kNote = '备注';
  static const _kRecordId = '记录ID';
  static const _kAvatarFile = '头像文件名';
  static const _kBookName = '所属账簿名称';

  Future<DataImportStatus> run() async {
    try {
      await _loadExistingPersons();
      await _ensureMediaIndexLoaded();
      switch (_format) {
        case DataImportFormat.csv:
          return await _runCsv();
        case DataImportFormat.xlsx:
          return await _runXlsx();
      }
    } finally {
      for (final path in _pendingMediaPaths) {
        try {
          await _mediaStorageService.deleteStoredPath(path);
        } catch (e) {
          await _onLog('清理未提交媒体失败（$path）：$e');
        }
      }
      _pendingMediaPaths.clear();
    }
  }

  Future<void> _loadExistingPersons() async {
    final list = await (_db.select(
      _db.persons,
    )..where((t) => t.deletedAt.isNull())).get();
    for (final p in list) {
      final key = _personKey(name: p.name, phone: p.phone);
      if (_personIdByKey.containsKey(key)) _ambiguousPersonKeys.add(key);
      _personIdByKey[key] = p.personId;
      _existingPersonIds.add(p.personId);
    }
    final records = await _db.select(_db.giftRecords).get();
    for (final r in records) {
      _existingRecordIds.add(r.recordId);
      if (r.deletedAt == null) {
        _seenRecordKeys.add(
          _recordKey(
            r.bookId,
            r.personId,
            r.occurredAt,
            r.amountCent,
            r.direction,
            r.eventName ?? '',
          ),
        );
      }
    }
    final books = await (_db.select(
      _db.accountBooks,
    )..where((t) => t.deletedAt.isNull())).get();
    for (final b in books) {
      if (_bookIdByName.containsKey(b.name)) _ambiguousBookNames.add(b.name);
      _bookIdByName[b.name] = b.bookId;
    }
  }

  Future<DataImportStatus> _runCsv() async {
    final file = File(_job.filePath);
    if (!await file.exists()) {
      throw const DataImportException('导入文件不存在');
    }

    final document = await CsvDocument.read(file.path);
    var lineNo = 0;
    var dataIndex = 0;
    List<String>? headers;
    final chunkPersons = <PersonsCompanion>[];
    final chunkRecords = <GiftRecordsCompanion>[];

    for (final cells in document) {
      lineNo++;
      if (headers == null) {
        headers = cells.map((e) => e.trim()).toList();
        _validateHeaders(headers);
        continue;
      }

      if (_shouldCancel()) {
        await _flush(
          rowIndex: dataIndex,
          persons: chunkPersons,
          records: chunkRecords,
        );
        return DataImportStatus.canceled;
      }
      if (_shouldPause()) {
        await _flush(
          rowIndex: dataIndex,
          persons: chunkPersons,
          records: chunkRecords,
        );
        return DataImportStatus.paused;
      }

      dataIndex++;
      if (dataIndex <= _lastRowIndex) continue;

      final row = _rowMap(headers, cells);
      await _consumeRow(
        rowIndex: lineNo,
        row: row,
        persons: chunkPersons,
        records: chunkRecords,
      );
      if (chunkPersons.length + chunkRecords.length >= 2000) {
        await _flush(
          rowIndex: dataIndex,
          persons: chunkPersons,
          records: chunkRecords,
        );
      }
    }
    if (headers == null) {
      throw const DataImportException('CSV 为空，未找到表头');
    }
    await _flush(
      rowIndex: dataIndex,
      persons: chunkPersons,
      records: chunkRecords,
    );
    return DataImportStatus.completed;
  }

  Future<DataImportStatus> _runXlsx() async {
    final file = File(_job.filePath);
    if (!await file.exists()) {
      throw const DataImportException('导入文件不存在');
    }

    if (await file.length() > CsvDocument.maxFileBytes) {
      throw const DataImportException('文件超过 32 MB');
    }
    final bytes = await file.readAsBytes();
    RestoreSafety.decodeZip(bytes);
    final excel = Excel.decodeBytes(bytes);
    if (excel.sheets.isEmpty) throw const DataImportException('Excel 内容为空');
    final personSheet = excel.sheets['联系人'] ?? excel.sheets['关系人'];
    final recordSheet = excel.sheets['礼金记录'] ?? excel.sheets['收支记录'];
    if (personSheet != null || recordSheet != null) {
      return _runXlsxTwoSheets(
        personSheet: personSheet,
        recordSheet: recordSheet,
      );
    }
    final sheet = excel.sheets.values.first;
    final all = sheet.rows;
    if (all.isEmpty) throw const DataImportException('Excel 表格为空');

    final headers = all.first
        .map((c) => (c?.value?.toString() ?? '').trim())
        .toList();
    _validateHeaders(headers);

    final chunkPersons = <PersonsCompanion>[];
    final chunkRecords = <GiftRecordsCompanion>[];

    for (var i = 1; i < all.length; i++) {
      final dataIndex = i;
      if (_shouldCancel()) {
        await _flush(
          rowIndex: dataIndex - 1,
          persons: chunkPersons,
          records: chunkRecords,
        );
        return DataImportStatus.canceled;
      }
      if (_shouldPause()) {
        await _flush(
          rowIndex: dataIndex - 1,
          persons: chunkPersons,
          records: chunkRecords,
        );
        return DataImportStatus.paused;
      }

      if (dataIndex <= _lastRowIndex) continue;
      final rowIndex = i + 1;
      final rowCells = all[i].map((c) => (c?.value?.toString() ?? '')).toList();
      final row = _rowMap(headers, rowCells);
      await _consumeRow(
        rowIndex: rowIndex,
        row: row,
        persons: chunkPersons,
        records: chunkRecords,
      );
      if (chunkPersons.length + chunkRecords.length >= 2000) {
        await _flush(
          rowIndex: dataIndex,
          persons: chunkPersons,
          records: chunkRecords,
        );
      }
    }
    await _flush(
      rowIndex: all.length - 1,
      persons: chunkPersons,
      records: chunkRecords,
    );
    return DataImportStatus.completed;
  }

  Future<DataImportStatus> _runXlsxTwoSheets({
    required Sheet? personSheet,
    required Sheet? recordSheet,
  }) async {
    final chunkPersons = <PersonsCompanion>[];
    final chunkRecords = <GiftRecordsCompanion>[];
    var rowIndex = 0;

    if (_shouldCancel()) return DataImportStatus.canceled;
    if (_shouldPause()) return DataImportStatus.paused;
    await _ensureMediaIndexLoaded();

    if (personSheet != null && _kind != DataImportKind.recordsOnly) {
      final rows = personSheet.rows;
      if (rows.isNotEmpty) {
        final headers = rows.first
            .map((c) => (c?.value?.toString() ?? '').trim())
            .toList();
        CsvDocument.validateHeaders(headers);
        for (var i = 1; i < rows.length; i++) {
          if (_shouldCancel()) {
            await _flush(
              rowIndex: rowIndex,
              persons: chunkPersons,
              records: chunkRecords,
            );
            return DataImportStatus.canceled;
          }
          if (_shouldPause()) {
            await _flush(
              rowIndex: rowIndex,
              persons: chunkPersons,
              records: chunkRecords,
            );
            return DataImportStatus.paused;
          }
          rowIndex++;
          if (rowIndex <= _lastRowIndex) continue;
          final cells = rows[i].map((c) => c?.value?.toString() ?? '').toList();
          final row = _rowMap(headers, cells);
          _processedRows += 1;
          final person = await _parsePersonWithMedia(rowIndex: i + 1, row: row);
          if (person != null) {
            chunkPersons.add(person);
            _pendingSuccessRows++;
          }
          if (chunkPersons.length + chunkRecords.length >= 2000) {
            await _flush(
              rowIndex: rowIndex,
              persons: chunkPersons,
              records: chunkRecords,
            );
          }
        }
      }
    }

    if (recordSheet != null && _kind != DataImportKind.personsOnly) {
      final rows = recordSheet.rows;
      if (rows.isNotEmpty) {
        final headers = rows.first
            .map((c) => (c?.value?.toString() ?? '').trim())
            .toList();
        CsvDocument.validateHeaders(headers);
        for (var i = 1; i < rows.length; i++) {
          if (_shouldCancel()) {
            await _flush(
              rowIndex: rowIndex,
              persons: chunkPersons,
              records: chunkRecords,
            );
            return DataImportStatus.canceled;
          }
          if (_shouldPause()) {
            await _flush(
              rowIndex: rowIndex,
              persons: chunkPersons,
              records: chunkRecords,
            );
            return DataImportStatus.paused;
          }
          rowIndex++;
          if (rowIndex <= _lastRowIndex) continue;
          final cells = rows[i].map((c) => c?.value?.toString() ?? '').toList();
          final row = _rowMap(headers, cells);
          _processedRows += 1;
          final record = await _parseRecordRow(
            rowIndex: i + 1,
            row: row,
            persons: chunkPersons,
          );
          if (record != null) {
            chunkRecords.add(record);
            _pendingSuccessRows++;
          }
          if (chunkPersons.length + chunkRecords.length >= 2000) {
            await _flush(
              rowIndex: rowIndex,
              persons: chunkPersons,
              records: chunkRecords,
            );
          }
        }
      }
    }
    await _flush(
      rowIndex: rowIndex,
      persons: chunkPersons,
      records: chunkRecords,
    );
    return DataImportStatus.completed;
  }

  void _validateHeaders(List<String> headers) {
    CsvDocument.validateHeaders(headers);
    if (!_hasHeader(headers, _kType)) {
      throw const DataImportException('缺少列：数据类型');
    }
    if (!_hasHeader(headers, _kPersonName) &&
        !_hasHeader(headers, _kPersonId)) {
      throw const DataImportException('缺少列：联系人姓名/联系人ID（至少一个）');
    }
  }

  // Accept legacy terminology in previously exported files and saved mappings.
  String _legacyField(String field) => field.replaceAll('联系人', '关系人');

  bool _hasHeader(List<String> headers, String standardField) {
    final source =
        _fieldMapping[standardField] ??
        _fieldMapping[_legacyField(standardField)];
    if (source != null) return headers.contains(source);
    return headers.contains(standardField) ||
        headers.contains(_legacyField(standardField));
  }

  Future<void> _consumeRow({
    required int rowIndex,
    required Map<String, String> row,
    required List<PersonsCompanion> persons,
    required List<GiftRecordsCompanion> records,
  }) async {
    final type = _read(row, _kType).trim();
    if (type.isEmpty) {
      if (row.values.any((value) => value.trim().isNotEmpty)) {
        _processedRows++;
        _failedRows++;
        await _onLog('第$rowIndex行：数据类型为空，已跳过');
      }
      return;
    }
    if (type == '联系人列表' || type == '关系人列表') {
      if (_kind == DataImportKind.recordsOnly) return;
      _processedRows += 1;
      final person = await _parsePersonWithMedia(rowIndex: rowIndex, row: row);
      if (person == null) return;
      persons.add(person);
      _pendingSuccessRows++;
      return;
    }
    if (type == '礼金收支记录') {
      if (_kind == DataImportKind.personsOnly) return;
      _processedRows += 1;
      final record = await _parseRecordRow(
        rowIndex: rowIndex,
        row: row,
        persons: persons,
      );
      if (record == null) return;
      records.add(record);
      _pendingSuccessRows++;
      return;
    }
    _processedRows++;
    _failedRows++;
    await _onLog('第$rowIndex行：数据类型不合法，已跳过：$type');
  }

  Future<PersonsCompanion?> _parsePersonRow({
    required int rowIndex,
    required Map<String, String> row,
  }) async {
    final name = _read(row, _kPersonName).trim();
    if (name.isEmpty) {
      _failedRows += 1;
      await _onLog('第$rowIndex行：联系人姓名为空，已跳过');
      return null;
    }
    final phone = _read(row, _kPhone).trim();
    final relationship = _read(row, _kRelationship).trim();
    final key = _personKey(name: name, phone: phone.isEmpty ? null : phone);
    final personId = _read(row, _kPersonId).trim();
    if (personId.isEmpty && _ambiguousPersonKeys.contains(key)) {
      _failedRows++;
      await _onLog('第$rowIndex行：存在同名联系人，请填写联系人ID');
      return null;
    }
    if (personId.isEmpty && _personIdByKey.containsKey(key)) {
      _skippedRows++;
      return null;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = personId.isEmpty ? _db.newId() : personId;
    if (_personIdByKey.containsKey(key) && _personIdByKey[key] != id) {
      _ambiguousPersonKeys.add(key);
    }
    _personIdByKey[key] = id;
    if (_existingPersonIds.contains(id)) {
      _skippedRows += 1;
      return null;
    }
    _existingPersonIds.add(id);

    return PersonsCompanion.insert(
      personId: Value(id),
      bookId: _job.bookId,
      name: name,
      relationshipType: Value(relationship.isEmpty ? '其他' : relationship),
      phone: phone.isEmpty ? const Value.absent() : Value(phone),
      note: Value(_read(row, _kNote).isEmpty ? null : _read(row, _kNote)),
      birthday: Value(_read(row, '生日').isEmpty ? null : _read(row, '生日')),
      anniversary: Value(_read(row, '纪念日').isEmpty ? null : _read(row, '纪念日')),
      createdAt:
          ImportValueCodec.date(_read(row, '创建时间'))?.millisecondsSinceEpoch ??
          now,
      updatedAt: now,
    );
  }

  Future<PersonsCompanion?> _parsePersonWithMedia({
    required int rowIndex,
    required Map<String, String> row,
  }) async {
    final normalized = Map<String, String>.from(row);
    if ((normalized[_kPersonName] ?? '').trim().isEmpty &&
        (normalized['姓名'] ?? '').trim().isNotEmpty) {
      normalized[_kPersonName] = normalized['姓名']!.trim();
    }
    if ((normalized[_kRelationship] ?? '').trim().isEmpty &&
        (normalized['关系'] ?? '').trim().isNotEmpty) {
      normalized[_kRelationship] = normalized['关系']!.trim();
    }
    if (!normalized.containsKey(_kAvatarFile) && normalized.containsKey('头像')) {
      normalized[_kAvatarFile] = normalized['头像']!;
    }
    // A workbook can have different headers in its record and person sheets.
    // Reuse canonical values when a mapping belongs to the other sheet; an
    // explicit empty mapping still means the user chose not to import a field.
    for (final entry in _fieldMapping.entries) {
      if (entry.value.isNotEmpty &&
          !normalized.containsKey(entry.value) &&
          normalized.containsKey(entry.key)) {
        normalized[entry.value] = normalized[entry.key]!;
      }
    }
    final base = await _parsePersonRow(rowIndex: rowIndex, row: normalized);
    if (base == null) return null;
    final avatarName = _read(normalized, _kAvatarFile).trim();
    if (avatarName.isEmpty) {
      return base;
    }
    final mediaPath = await _resolveMediaPathByName(
      avatarName,
      preferredFolders: const <String>['media/avatars', 'avatars'],
    );
    if (mediaPath == null) {
      if (_hasMediaZip) {
        throw DataImportException('头像未在媒体 ZIP 中找到：$avatarName');
      }
      await _onLog('第$rowIndex行：未提供媒体 ZIP，联系人已导入但未设置头像（$avatarName）');
      return base;
    }
    final avatarUri = await _mediaStorageService.saveAvatarFromPath(mediaPath);
    _pendingMediaPaths.add(avatarUri);
    return base.copyWith(avatarUri: Value(avatarUri));
  }

  Future<GiftRecordsCompanion?> _parseRecordRow({
    required int rowIndex,
    required Map<String, String> row,
    required List<PersonsCompanion> persons,
  }) async {
    final direction = switch (_read(row, _kDirection).trim()) {
      '收礼' => '收入',
      '送礼' => '支出',
      final value => value,
    };
    if (direction != '收入' && direction != '支出') {
      _failedRows += 1;
      await _onLog('第$rowIndex行：收支方向不合法（$direction），已跳过');
      return null;
    }

    final amountCent = _parseAmountCent(row);
    if (amountCent == null || amountCent <= 0) {
      _failedRows += 1;
      await _onLog('第$rowIndex行：金额不合法，已跳过');
      return null;
    }

    final occurredAt = _parseOccurredAt(_read(row, _kOccurred));
    if (occurredAt == null) {
      _failedRows += 1;
      await _onLog('第$rowIndex行：发生时间不合法，已跳过');
      return null;
    }

    final bookNameRaw = _read(row, _kBookName).trim();
    String effectiveBookId = _job.bookId;
    final bookIdRaw = _read(row, '所属账簿ID').trim();
    if (bookIdRaw.isNotEmpty) {
      final existingBook = await _db.accountBooksDao.findById(bookIdRaw);
      final isDefault = _read(row, '默认账簿') == '1';
      if (isDefault) {
        final defaults = await (_db.select(
          _db.accountBooks,
        )..where((b) => b.isDefault.equals(1))).get();
        effectiveBookId = defaults.isEmpty ? bookIdRaw : defaults.first.bookId;
      } else {
        effectiveBookId = bookIdRaw;
      }
      if (existingBook == null &&
          !_pendingBooks.containsKey(effectiveBookId) &&
          await _db.accountBooksDao.findById(effectiveBookId) == null) {
        _pendingBooks[effectiveBookId] = AccountBooksCompanion.insert(
          bookId: Value(effectiveBookId),
          name: bookNameRaw.isEmpty ? '导入账簿' : bookNameRaw,
          isDefault: Value(isDefault ? 1 : 0),
          bookTime: Value(
            ImportValueCodec.date(_read(row, '账簿时间'))?.millisecondsSinceEpoch ??
                occurredAt.millisecondsSinceEpoch,
          ),
          reasonType: Value(_read(row, '账簿事由')),
          createdAt: DateTime.now().millisecondsSinceEpoch,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        );
      }
    } else if (bookNameRaw.isNotEmpty) {
      if (_ambiguousBookNames.contains(bookNameRaw)) {
        _failedRows++;
        await _onLog('第$rowIndex行：存在同名账簿，请填写所属账簿ID');
        return null;
      }
      final matchedId = _bookIdByName[bookNameRaw];
      if (matchedId != null) {
        effectiveBookId = matchedId;
      } else {
        effectiveBookId = _db.newId();
        final now = DateTime.now().millisecondsSinceEpoch;
        _pendingBooks[effectiveBookId] = AccountBooksCompanion.insert(
          bookId: Value(effectiveBookId),
          name: bookNameRaw,
          bookTime: Value(occurredAt.millisecondsSinceEpoch),
          reasonType: Value(_read(row, _kEvent).trim()),
          createdAt: now,
          updatedAt: now,
        );
        _bookIdByName[bookNameRaw] = effectiveBookId;
      }
    }

    final personIdRaw = _read(row, _kPersonId).trim();
    final personName = _read(row, _kPersonName).trim();
    if (personIdRaw.isEmpty && personName.isEmpty) {
      _failedRows += 1;
      await _onLog('第$rowIndex行：联系人姓名/ID 为空，已跳过');
      return null;
    }

    final phone = _read(row, _kPhone).trim();
    final relationship = _read(row, _kRelationship).trim();
    final key = _personKey(
      name: personName,
      phone: phone.isEmpty ? null : phone,
    );
    if (personIdRaw.isEmpty && _ambiguousPersonKeys.contains(key)) {
      _failedRows++;
      await _onLog('第$rowIndex行：存在同名联系人，请填写联系人ID');
      return null;
    }
    var personId = personIdRaw.isEmpty
        ? (_personIdByKey[key] ?? '')
        : personIdRaw;
    if (personId.isEmpty) {
      personId = _db.newId();
    }
    _personIdByKey[key] = personId;

    if (!_existingPersonIds.contains(personId)) {
      if (personName.isEmpty) {
        _failedRows += 1;
        await _onLog('第$rowIndex行：联系人姓名为空，无法创建联系人，已跳过');
        return null;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      persons.add(
        PersonsCompanion.insert(
          personId: Value(personId),
          bookId: effectiveBookId,
          name: personName,
          relationshipType: Value(relationship.isEmpty ? '其他' : relationship),
          phone: phone.isEmpty ? const Value.absent() : Value(phone),
          createdAt: now,
          updatedAt: now,
        ),
      );
      _existingPersonIds.add(personId);
    }

    final recordId = _read(row, _kRecordId).trim();
    var id = recordId.isEmpty ? _db.newId() : recordId;
    final book = await _db.accountBooksDao.findById(effectiveBookId);
    final eventName = (book != null && book.isDefault != 1)
        ? (book.reasonType.isEmpty
              ? _read(row, _kEvent).trim()
              : book.reasonType)
        : _read(row, _kEvent).trim();
    final pendingBook = _pendingBooks[effectiveBookId];
    final pendingDefault =
        pendingBook != null &&
        pendingBook.isDefault.present &&
        pendingBook.isDefault.value == 1;
    final effectiveOccurredAt = (book != null && book.isDefault != 1)
        ? book.bookTime
        : pendingBook != null && !pendingDefault
        ? pendingBook.bookTime.value
        : occurredAt.millisecondsSinceEpoch;
    final recordKey = _recordKey(
      effectiveBookId,
      personId,
      effectiveOccurredAt,
      amountCent,
      direction,
      eventName,
    );
    if (_existingRecordIds.contains(id) ||
        _seenRecordKeys.contains(recordKey)) {
      final decide = _onDuplicate;
      if (decide == null) throw const DataImportException('发现疑似重复记录，需要用户确认后继续');
      final keep = await decide(
        ImportDuplicate(
          rowIndex: rowIndex,
          personName: personName,
          amountCent: amountCent,
          direction: direction,
        ),
      );
      if (_shouldCancel()) throw const DataImportException('导入已取消');
      if (!keep) {
        _skippedRows++;
        return null;
      }
      if (_existingRecordIds.contains(id)) id = _db.newId();
    }
    _seenRecordKeys.add(recordKey);
    _existingRecordIds.add(id);

    final note = _read(row, _kNote);
    final attachments = await _resolveAttachmentsFromRow(row);
    final now = DateTime.now().millisecondsSinceEpoch;
    return GiftRecordsCompanion.insert(
      recordId: Value(id),
      bookId: effectiveBookId,
      personId: personId,
      direction: Value(direction),
      amountCent: amountCent,
      currency: const Value('CNY'),
      eventName: eventName.isEmpty ? const Value.absent() : Value(eventName),
      occurredAt: effectiveOccurredAt,
      note: note.isEmpty ? const Value.absent() : Value(note),
      attachments: attachments.isEmpty
          ? const Value.absent()
          : Value(attachments),
      createdAt: now,
      updatedAt: now,
    );
  }

  Future<List<String>> _resolveAttachmentsFromRow(
    Map<String, String> row,
  ) async {
    final out = <String>[];
    final indexes =
        {...row.keys, ..._fieldMapping.keys}
            .map((key) => RegExp(r'^附件(\d+)名称$').firstMatch(key))
            .whereType<RegExpMatch>()
            .map((match) => int.parse(match[1]!))
            .toSet()
            .toList()
          ..sort();
    for (final i in indexes) {
      final fileName = _read(row, '附件$i名称').trim();
      if (fileName.isEmpty) continue;
      if (!_hasMediaZip) {
        await _onLog('未提供媒体 ZIP，业务数据将保留，但未导入附件：$fileName');
        continue;
      }
      final path = await _resolveMediaPathByName(
        fileName,
        preferredFolders: const <String>['media/attachments', 'attachments'],
      );
      if (path == null) throw DataImportException('附件未在媒体 ZIP 中找到：$fileName');
      final stored = await _mediaStorageService.saveAttachmentFromPath(path);
      _pendingMediaPaths.add(stored);
      out.add(stored);
    }
    return out;
  }

  int? _parseAmountCent(Map<String, String> row) =>
      ImportValueCodec.amountCent(_read(row, _kAmountYuan));
  DateTime? _parseOccurredAt(String? raw) => ImportValueCodec.date(raw ?? '');
  String _recordKey(
    String book,
    String person,
    int date,
    int amount,
    String direction,
    String reason,
  ) => jsonEncode([book, person, date, amount, direction, reason]);

  Map<String, String> _rowMap(List<String> headers, List<String> cells) {
    final map = <String, String>{};
    for (var i = 0; i < headers.length; i++) {
      final key = headers[i];
      if (key.trim().isEmpty) continue;
      map[key] = i < cells.length ? cells[i] : '';
    }
    return map;
  }

  String _personKey({required String name, required String? phone}) {
    final n = name.trim();
    final p = (phone ?? '').trim();
    return '$n|$p';
  }

  Future<void> _flush({
    required int rowIndex,
    required List<PersonsCompanion> persons,
    required List<GiftRecordsCompanion> records,
  }) async {
    if (persons.isEmpty && records.isEmpty) {
      await _persistCheckpoint(rowIndex);
      return;
    }

    final previousSuccess = _successRows;
    try {
      await _db.transaction(() async {
        for (final book in _pendingBooks.values) {
          await _db.into(_db.accountBooks).insert(book);
        }
        for (final person in persons) {
          await _db.into(_db.persons).insert(person);
        }
        for (final record in records) {
          await _db.into(_db.giftRecords).insert(record);
        }
        await _db.reasonsDao.ensureNames([
          for (final book in _pendingBooks.values)
            if (book.reasonType.present) book.reasonType.value,
          for (final record in records)
            if (record.eventName.present) record.eventName.value,
        ]);
        _successRows += _pendingSuccessRows;
        await _persistCheckpoint(rowIndex);
      });
    } catch (_) {
      _successRows = previousSuccess;
      rethrow;
    }
    _pendingBooks.clear();
    _pendingMediaPaths.clear();
    _pendingSuccessRows = 0;

    _lastRowIndex = rowIndex;

    persons.clear();
    records.clear();

    _onProgress(
      DataImportProgress(
        jobId: _job.jobId,
        status: DataImportStatus.running,
        processedRows: _processedRows,
        successRows: _successRows,
        skippedRows: _skippedRows,
        failedRows: _failedRows,
      ),
    );
  }

  String _read(Map<String, String> row, String standardField) {
    final legacyField = _legacyField(standardField);
    final source = _fieldMapping[standardField] ?? _fieldMapping[legacyField];
    if (source != null) return row[source] ?? '';
    return row[standardField] ?? row[legacyField] ?? '';
  }

  Future<void> _ensureMediaIndexLoaded() async {
    if (_mediaEntriesByBaseName != null && _mediaEntriesByArchivePath != null) {
      return;
    }
    final zipPath = _fieldMapping[_kMediaZipPathField];
    if (zipPath == null || zipPath.trim().isEmpty) {
      _mediaEntriesByBaseName = <String, List<_IndexedMediaEntry>>{};
      _mediaEntriesByArchivePath = <String, _IndexedMediaEntry>{};
      return;
    }
    final file = File(zipPath);
    if (!await file.exists()) {
      _mediaEntriesByBaseName = <String, List<_IndexedMediaEntry>>{};
      _mediaEntriesByArchivePath = <String, _IndexedMediaEntry>{};
      return;
    }
    if (await file.length() > CsvDocument.maxFileBytes) {
      throw const DataImportException('文件超过 32 MB');
    }
    final bytes = await file.readAsBytes();
    final archive = RestoreSafety.decodeZip(bytes);
    final byBaseName = <String, List<_IndexedMediaEntry>>{};
    final byArchivePath = <String, _IndexedMediaEntry>{};
    for (final entry in archive.files) {
      if (!entry.isFile) continue;
      final archivePath = _normalizeZipEntryName(entry.name);
      if (archivePath == null) {
        await _onLog('媒体ZIP包含非法路径，已跳过：${entry.name}');
        continue;
      }
      if (byArchivePath.containsKey(archivePath)) {
        await _onLog('媒体ZIP包含重复路径，已忽略后续条目：$archivePath');
        continue;
      }
      final indexed = _IndexedMediaEntry(archivePath: archivePath, file: entry);
      byArchivePath[archivePath] = indexed;
      final baseName = p.posix.basename(archivePath);
      byBaseName
          .putIfAbsent(baseName, () => <_IndexedMediaEntry>[])
          .add(indexed);
    }
    _mediaEntriesByBaseName = byBaseName;
    _mediaEntriesByArchivePath = byArchivePath;
  }

  Future<String?> _resolveMediaPathByName(
    String fileName, {
    List<String> preferredFolders = const <String>[],
  }) async {
    final name = fileName.trim();
    if (name.isEmpty) return null;

    final exactArchivePath = _normalizeZipEntryName(name);
    if (exactArchivePath != null) {
      final exact = _mediaEntriesByArchivePath?[exactArchivePath];
      if (exact != null) {
        return _materializeMediaEntry(exact);
      }
    }

    final baseName = p.posix.basename(name.replaceAll(r'\', '/'));
    final candidates = _mediaEntriesByBaseName?[baseName];
    if (candidates == null || candidates.isEmpty) return null;

    Future<String> resolveUnique(List<_IndexedMediaEntry> matches) {
      if (matches.length != 1) {
        throw DataImportException('媒体文件名存在歧义，请填写 ZIP 内完整路径：$name');
      }
      return _materializeMediaEntry(matches.single);
    }

    for (final folder in preferredFolders) {
      final normalizedFolder = _normalizeZipEntryName(folder);
      if (normalizedFolder == null) continue;
      final matches = candidates
          .where(
            (entry) =>
                _isArchivePathInsideFolder(entry.archivePath, normalizedFolder),
          )
          .toList();
      if (matches.isNotEmpty) return resolveUnique(matches);
    }

    return resolveUnique(candidates);
  }

  String? _normalizeZipEntryName(String rawName) {
    final trimmed = rawName.trim().replaceAll(r'\', '/');
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(trimmed)) {
      return null;
    }

    final normalizedParts = <String>[];
    for (final part in trimmed.split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') return null;
      normalizedParts.add(part);
    }
    if (normalizedParts.isEmpty) return null;
    return normalizedParts.join('/');
  }

  bool _isArchivePathInsideFolder(String archivePath, String folderPath) {
    final normalizedArchivePath = p.posix.normalize(archivePath);
    final normalizedFolderPath = p.posix.normalize(folderPath);
    return normalizedArchivePath == normalizedFolderPath ||
        normalizedArchivePath.startsWith('$normalizedFolderPath/');
  }

  Future<String> _materializeMediaEntry(_IndexedMediaEntry entry) async {
    final cached = _materializedMediaPathCache[entry.archivePath];
    if (cached != null && await File(cached).exists()) {
      return cached;
    }

    // 使用 ZIP 内的安全相对路径回放到任务隔离目录，避免条目名越界写入。
    final materializeRoot = Directory(
      p.join(File(_job.filePath).parent.path, 'unzipped', _job.jobId, 'media'),
    );
    await materializeRoot.create(recursive: true);
    final outputSegments = <String>[
      materializeRoot.path,
      ...entry.archivePath.split('/'),
    ];
    final outFile = File(p.joinAll(outputSegments));
    await outFile.parent.create(recursive: true);
    await outFile.writeAsBytes(entry.file.content as List<int>, flush: true);
    _materializedMediaPathCache[entry.archivePath] = outFile.path;
    return outFile.path;
  }

  static Map<String, String> _parseMapping(String? raw) {
    if (raw == null || raw.trim().isEmpty) return <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, String>{};
      final map = <String, String>{};
      decoded.forEach((key, value) {
        final k = key.toString().trim();
        final v = value?.toString().trim() ?? '';
        if (k.isNotEmpty && value != null) {
          map[k] = v;
        }
      });
      return map;
    } catch (_) {
      return <String, String>{};
    }
  }

  Future<void> _persistCheckpoint(int rowIndex) async {
    await (_db.update(
      _db.dataImportJobs,
    )..where((t) => t.jobId.equals(_job.jobId))).write(
      DataImportJobsCompanion(
        processedRows: Value(_processedRows),
        successRows: Value(_successRows),
        skippedRows: Value(_skippedRows),
        failedRows: Value(_failedRows),
        lastRowIndex: Value(rowIndex),
        updatedAt: Value(DateTime.now().millisecondsSinceEpoch),
      ),
    );
    _lastRowIndex = rowIndex;
  }
}

class _IndexedMediaEntry {
  const _IndexedMediaEntry({required this.archivePath, required this.file});

  final String archivePath;
  final ArchiveFile file;
}
