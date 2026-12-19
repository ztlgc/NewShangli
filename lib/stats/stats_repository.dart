import 'stats_engine.dart';
import 'stats_models.dart';
import 'stats_time_range.dart';

abstract class IStatsRepository {
  Future<StatsSnapshot> load(
    StatsTimePreset preset, {
    required List<StatsSourceRecord> records,
    String? bookId,
    DateTime? now,
    StatsDateRange? customRange,
  });
}

class StatsSourceRecord {
  const StatsSourceRecord({
    required this.id,
    required this.bookId,
    required this.direction,
    required this.amountCent,
    required this.eventName,
    required this.personName,
    this.personId,
    required this.occurredAt,
    this.note,
  });

  final String id;
  final String? bookId;
  final int direction;
  final int amountCent;
  final String eventName;
  final String personName;
  final String? personId;
  final DateTime occurredAt;
  final String? note;
}

/// 统计计算直接基于 Drift 查询到的当前记录，不再维护第二份统计数据库。
class StatsRepository implements IStatsRepository {
  const StatsRepository();

  @override
  Future<StatsSnapshot> load(
    StatsTimePreset preset, {
    required List<StatsSourceRecord> records,
    String? bookId,
    DateTime? now,
    StatsDateRange? customRange,
  }) async {
    final range = resolveStatsDateRange(
      preset,
      now: now,
      customRange: customRange,
    );
    final lite = _filterRecordsInMemory(
      records,
      bookId: bookId,
      start: range.start,
      endExclusive: range.endExclusive,
    );
    return computeStatsSnapshot(
      preset: preset,
      start: range.start,
      endExclusive: range.endExclusive,
      records: lite,
    );
  }

  List<StatsRecordLite> _filterRecordsInMemory(
    List<StatsSourceRecord> records, {
    required String? bookId,
    required DateTime start,
    required DateTime endExclusive,
  }) {
    final normalizedBookId = _normalizeFilterBookId(bookId);
    final out = <StatsRecordLite>[];
    for (final record in records) {
      final recordBookId = _normalizeFilterBookId(record.bookId);
      if (normalizedBookId != null && recordBookId != normalizedBookId) {
        continue;
      }
      if (record.occurredAt.isBefore(start) ||
          !record.occurredAt.isBefore(endExclusive)) {
        continue;
      }
      out.add(
        StatsRecordLite(
          direction: record.direction,
          amountCent: record.amountCent,
          eventName: record.eventName,
          personName: record.personName,
          personId: record.personId,
          occurredAt: record.occurredAt,
        ),
      );
    }
    return out;
  }

  String? _normalizeFilterBookId(String? bookId) {
    final v = bookId?.trim();
    if (v == null || v.isEmpty) return null;
    return v;
  }
}
