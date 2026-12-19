import 'package:flutter/material.dart';
import 'package:drift/drift.dart' show OrderingTerm;
import 'package:drift/drift.dart' show Value;

import '../../data/local/drift/app_database.dart';
import '../../media/media_cleanup_service.dart';
import '../../media/media_storage_service.dart';
import '../app_data.dart';
import '../app_database_scope.dart';
import '../app_notifier.dart';
import '../app_tokens.dart';
import '../app_scaffold.dart';
import '../contact_avatar.dart';
import '../components.dart';
import '../edit_protection_guard.dart';
import '../navigation.dart';
import '../ui_kit.dart';
import 'person_edit_page.dart';
import 'record_add_page.dart';
import 'record_detail_page.dart';
import '../../utils/date_util.dart';
import '../../security/edit_protection.dart';

import '../app_icons.dart';

import '../../platform/app_platform.dart';

import '../app_layout.dart';

/// 页面：联系人管理 - 详情页
/// 对照原型：prototype/index.html -> "详情页"
class PersonDetailPage extends StatelessWidget {
  const PersonDetailPage({super.key, this.personId});

  final String? personId;

  @override
  Widget build(BuildContext context) {
    if (personId == null) {
      return _buildNotFound(context);
    }
    return AppScaffold(
      backgroundColor: AppColors.surfaceApp,
      body: _Canvas(personId: personId!),
    );
  }

  Widget _buildNotFound(BuildContext context) {
    return AppScaffold(
      backgroundColor: AppColors.surfaceApp,
      body: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            color: AppColors.brandPrimary,
            child: Row(
              children: [
                AppIconButton(
                  icon: const Icon(AppIcons.arrowLeft, size: 18),
                  backgroundColor: Colors.transparent,
                  foregroundColor: AppColors.white,
                  onPressed: () => AppNav.pop(context),
                ),
                Expanded(
                  child: Center(
                    child: Text(
                      '详情',
                      style: AppTypography.base(
                        fontSize: 18,
                        fontWeight: AppTypography.bold,
                        color: AppColors.white,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 40),
              ],
            ),
          ),
          Expanded(
            child: Center(
              child: Text(
                '联系人已删除或不存在',
                style: AppTypography.base(
                  fontSize: 14,
                  fontWeight: AppTypography.medium,
                  color: AppColors.textMuted,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Canvas extends StatefulWidget {
  const _Canvas({required this.personId});

  final String personId;

  @override
  State<_Canvas> createState() => _CanvasState();
}

class _CanvasState extends State<_Canvas> {
  final MediaStorageService _mediaStorageService = MediaStorageService();
  late Stream<_PersonDetailView?> _viewStream;

  Stream<_PersonDetailView?> _watchFromDb() {
    final db = AppDatabaseScope.of(context);
    return db
        .customSelect('SELECT 1', readsFrom: {db.persons, db.giftRecords})
        .watch()
        .asyncMap((_) => _loadFromDb());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _viewStream = _watchFromDb();
  }

  void _reload() {
    if (!mounted) return;
    setState(() => _viewStream = _watchFromDb());
  }

  Future<_PersonDetailView?> _loadFromDb() async {
    final id = widget.personId;
    if (id.trim().isEmpty) return null;
    try {
      final db = AppDatabaseScope.of(context);
      final Person? person = await db.personsDao.findById(id);
      if (person == null) return null;
      final records =
          await (db.select(db.giftRecords)
                ..where((t) => t.personId.equals(id))
                ..where((t) => t.deletedAt.isNull())
                ..orderBy([(t) => OrderingTerm.desc(t.occurredAt)]))
              .get();
      var incomeCent = 0;
      var expenseCent = 0;
      final recordItems = <_PersonRecordView>[];
      for (final r in records) {
        final isIncome = r.direction != '支出';
        if (isIncome) {
          incomeCent += r.amountCent;
        } else {
          expenseCent += r.amountCent;
        }
        recordItems.add(
          _PersonRecordView(
            recordId: r.recordId,
            eventName: (r.eventName ?? '').trim().isEmpty
                ? '未设置事由'
                : r.eventName!.trim(),
            isIncome: isIncome,
            amountCent: r.amountCent,
            occurredAt: DateTime.fromMillisecondsSinceEpoch(r.occurredAt),
          ),
        );
      }
      return _PersonDetailView(
        person: PersonData(
          id: person.personId,
          name: person.name,
          relationship: person.relationshipType,
          phone: person.phone,
          note: person.note,
          avatarUrl: person.avatarUri,
          birthday: DateTime.tryParse(person.birthday ?? ''),
          isLunarBirthday: false,
          createdAt: DateTime.fromMillisecondsSinceEpoch(person.createdAt),
        ),
        incomeCent: incomeCent,
        expenseCent: expenseCent,
        records: recordItems,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _editPerson(String personId) async {
    // 授权由 PersonEditPage 进入时统一校验，此处不再重复弹密码。
    await AppNav.push(context, PersonEditPage(personId: personId));
    if (!mounted) return;
    _reload();
  }

  Future<void> _pickAndSaveAvatar(String personId) async {
    final db = AppDatabaseScope.of(context);
    final person = await db.personsDao.findById(personId);
    if (!mounted) return;
    if (person == null) return;

    final config = await EditProtectionConfig.load();
    if (!mounted) return;
    final hasAvatar = (person.avatarUri ?? '').trim().isNotEmpty;
    if (config.enabled && hasAvatar) {
      final ok = await requireEditProtectionPassword(context, title: '更换头像');
      if (!ok) return;
      if (!mounted) return;
    }

    final result = await AppPlatform.instance.pickFiles(
      allowedExtensions: const <String>['jpg', 'jpeg', 'png', 'webp'],
      withData: false,
    );
    if (!mounted) return;
    if (result == null || result.files.isEmpty) return;
    final path = result.files.first.path;
    if (path == null || path.trim().isEmpty) return;
    String? stored;
    try {
      stored = await _mediaStorageService.saveAvatarFromPath(
        path,
        oldStoredPath: person.avatarUri,
      );
      final updated = await db.personsDao.updateOne(
        person.copyWith(
          avatarUri: Value(stored.trim().isEmpty ? null : stored.trim()),
        ),
      );
      if (!updated) throw StateError('联系人未更新');
      await MediaCleanupService().deleteUnreferenced(db, [
        person.avatarUri,
        stored,
      ]);
      if (!mounted) return;
      _reload();
      AppNotifier.success(context, '头像已更新');
    } catch (e) {
      if (stored != null) {
        await MediaCleanupService().deleteUnreferenced(db, [stored]);
      }
      if (!mounted) return;
      AppNotifier.error(context, '头像更新失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<_PersonDetailView?>(
      stream: _viewStream,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        final view = snapshot.data;
        if (view == null) {
          return const Center(child: Text('联系人已删除或不存在'));
        }
        return Column(
          children: [
            AppTopBar(
              title: '联系人详情',
              left: AppIconButton(
                icon: const Icon(AppIcons.arrowLeft, size: 18),
                backgroundColor: Colors.transparent,
                foregroundColor: AppColors.textPrimary,
                onPressed: () => AppNav.pop(context),
              ),
              right: AppIconButton(
                icon: const Icon(AppIcons.pen, size: 14),
                backgroundColor: Colors.transparent,
                foregroundColor: AppColors.textPrimary,
                onPressed: () => _editPerson(view.person.id),
              ),
            ),
            Expanded(
              child: Stack(
                children: [
                  ListView(
                    padding: const EdgeInsets.only(bottom: 83 + 16),
                    children: [
                      _Hero(
                        view: view,
                        onAvatarTap: () => _pickAndSaveAvatar(view.person.id),
                      ),
                      _InfoCards(person: view.person),
                      const _RecordsHeader(),
                      _RecordsCard(records: view.records),
                      const SizedBox(height: AppLayout.sectionGap),
                    ],
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: _BottomActions(personId: widget.personId),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _PersonDetailView {
  const _PersonDetailView({
    required this.person,
    required this.incomeCent,
    required this.expenseCent,
    required this.records,
  });

  final PersonData person;
  final int incomeCent;
  final int expenseCent;
  final List<_PersonRecordView> records;
}

class _PersonRecordView {
  const _PersonRecordView({
    required this.recordId,
    required this.eventName,
    required this.isIncome,
    required this.amountCent,
    required this.occurredAt,
  });

  final String recordId;
  final String eventName;
  final bool isIncome;
  final int amountCent;
  final DateTime occurredAt;
}

class _Hero extends StatelessWidget {
  const _Hero({required this.view, required this.onAvatarTap});

  final _PersonDetailView view;
  final VoidCallback onAvatarTap;

  @override
  Widget build(BuildContext context) {
    final person = view.person;
    final name = person.name.trim().isEmpty ? '未知' : person.name.trim();
    final relationship = person.relationship.trim().isEmpty
        ? '未设置'
        : person.relationship.trim();
    final avatarUrl = person.avatarUrl?.trim();
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
          decoration: BoxDecoration(
            color: AppColors.brandPrimary,
            borderRadius: BorderRadius.only(
              bottomLeft: AppRadii.heroBottom,
              bottomRight: AppRadii.heroBottom,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.only(top: 16, bottom: 24),
            child: Row(
              children: [
                PressableScale(
                  onTap: onAvatarTap,
                  child: Container(
                    width: 80,
                    height: 80,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: context.appColors.surfaceCard,
                        width: 4,
                      ),
                      boxShadow: AppShadows.lg,
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: ContactAvatar(
                      name: name,
                      avatarUrl: avatarUrl,
                      size: 80,
                      shape: ContactAvatarShape.circle,
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        name,
                        style: AppTypography.base(
                          fontSize: 24,
                          fontWeight: AppTypography.bold,
                          color: AppColors.white,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.white20,
                          borderRadius: AppRadii.brMd,
                        ),
                        child: Text(
                          relationship,
                          style: AppTypography.base(
                            fontSize: 12,
                            fontWeight: AppTypography.regular,
                            color: AppColors.indigo100,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        Positioned(
          left: 16,
          right: 16,
          bottom: -32,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 16),
            decoration: BoxDecoration(
              color: context.appColors.surfaceCard,
              borderRadius: AppRadii.br2xl,
              boxShadow: AppShadows.lg,
            ),
            child: Row(
              children: [
                _StatCell(
                  label: '收礼',
                  value: _formatCurrency(view.incomeCent),
                  valueColor: AppColors.green600,
                ),
                _VerticalDivider(),
                _StatCell(
                  label: '送礼',
                  value: _formatCurrency(view.expenseCent),
                  valueColor: AppColors.red500,
                ),
                _VerticalDivider(),
                _StatCell(
                  label: '差额',
                  value: _formatSigned(view.incomeCent - view.expenseCent),
                  valueColor: AppColors.indigo600,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _VerticalDivider extends StatelessWidget {
  const _VerticalDivider();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      height: 40,
      color: context.appColors.borderDivider,
    );
  }
}

class _StatCell extends StatelessWidget {
  const _StatCell({
    required this.label,
    required this.value,
    required this.valueColor,
  });

  final String label;
  final String value;
  final Color valueColor;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        children: [
          Text(
            label,
            style: AppTypography.base(
              fontSize: 12,
              fontWeight: AppTypography.regular,
              color: AppColors.textTertiary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            style: AppTypography.base(
              fontSize: 18,
              fontWeight: AppTypography.bold,
              color: valueColor,
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoCards extends StatelessWidget {
  const _InfoCards({required this.person});

  final PersonData? person;

  @override
  Widget build(BuildContext context) {
    final note = person?.note?.trim().isNotEmpty == true
        ? person!.note!.trim()
        : '未设置';

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 48, 16, 24),
      child: AppCard(
        padding: AppLayout.pagePadding,
        child: Column(
          children: [
            _InfoRow(
              iconBg: AppColors.gray50,
              iconFg: AppColors.textTertiary,
              icon: AppIcons.stickyNote,
              label: '备注',
              value: note,
            ),
          ],
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.iconBg,
    required this.iconFg,
    required this.icon,
    required this.label,
    required this.value,
  });

  final Color iconBg;
  final Color iconFg;
  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Row(
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: colors.softFor(iconBg),
            shape: BoxShape.circle,
          ),
          alignment: Alignment.center,
          child: Icon(icon, size: 14, color: colors.foregroundFor(iconFg)),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: AppTypography.base(
                  fontSize: 12,
                  fontWeight: AppTypography.regular,
                  color: AppColors.textMuted,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                value,
                style: AppTypography.base(
                  fontSize: 14,
                  fontWeight: AppTypography.medium,
                  color: AppColors.gray800,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _RecordsHeader extends StatelessWidget {
  const _RecordsHeader();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Text(
            '往来记录',
            style: AppTypography.base(
              fontSize: 18,
              fontWeight: AppTypography.bold,
              color: AppColors.gray800,
            ),
          ),
          const Spacer(),
          Text(
            '全部',
            style: AppTypography.base(
              fontSize: 12,
              fontWeight: AppTypography.medium,
              color: AppColors.indigo600,
            ),
          ),
        ],
      ),
    );
  }
}

class _RecordsCard extends StatelessWidget {
  const _RecordsCard({required this.records});

  final List<_PersonRecordView> records;

  @override
  Widget build(BuildContext context) {
    if (records.isEmpty) {
      return Container(
        margin: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        decoration: BoxDecoration(
          color: context.appColors.surfaceCard,
          borderRadius: AppRadii.br2xl,
          boxShadow: AppShadows.sm,
        ),
        child: Padding(
          padding: AppLayout.pagePadding,
          child: Text(
            '暂无往来记录',
            style: AppTypography.base(
              fontSize: 14,
              fontWeight: AppTypography.regular,
              color: AppColors.textMuted,
            ),
          ),
        ),
      );
    }
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      decoration: BoxDecoration(
        color: context.appColors.surfaceCard,
        borderRadius: AppRadii.br2xl,
        boxShadow: AppShadows.sm,
      ),
      child: Column(
        children: [
          for (var i = 0; i < records.length; i++)
            _RecordRow(
              record: records[i],
              borderBottom: i != records.length - 1,
            ),
        ],
      ),
    );
  }
}

class _RecordRow extends StatelessWidget {
  const _RecordRow({required this.record, this.borderBottom = true});

  final _PersonRecordView record;
  final bool borderBottom;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final isIncome = record.isIncome;
    final iconBg = isIncome ? AppColors.green100 : AppColors.red100;
    final iconFg = isIncome ? AppColors.green600 : AppColors.red600;
    final icon = isIncome ? AppIcons.gift : AppIcons.handHeart;
    final amountColor = isIncome ? AppColors.green600 : AppColors.red500;
    final amount = _formatSignedAmount(record.amountCent, isIncome: isIncome);
    final subtitleLeft = isIncome ? '收礼' : '送礼';
    final subtitleRight = DateUtil.format(record.occurredAt);
    return AppPressableRow(
      onTap: () =>
          AppNav.push(context, RecordDetailPage(recordId: record.recordId)),
      borderBottom: borderBottom,
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: colors.softFor(iconBg),
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Icon(icon, size: 16, color: colors.foregroundFor(iconFg)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        record.eventName,
                        style: AppTypography.base(
                          fontSize: 14,
                          fontWeight: AppTypography.medium,
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ),
                    Text(
                      amount,
                      style: AppTypography.base(
                        fontSize: 14,
                        fontWeight: AppTypography.bold,
                        color: amountColor,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        subtitleLeft,
                        style: AppTypography.base(
                          fontSize: 12,
                          fontWeight: AppTypography.regular,
                          color: AppColors.textMuted,
                        ),
                      ),
                    ),
                    Text(
                      subtitleRight,
                      style: AppTypography.base(
                        fontSize: 12,
                        fontWeight: AppTypography.regular,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _BottomActions extends StatelessWidget {
  const _BottomActions({required this.personId});
  final String personId;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: AppLayout.pagePadding,
      decoration: BoxDecoration(
        color: context.appColors.surfaceCard,
        border: Border(
          top: BorderSide(color: context.appColors.borderDivider, width: 1),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: _ActionButton(
              bg: AppColors.brandPrimary,
              fg: AppColors.white,
              icon: AppIcons.plus,
              label: '记一笔',
              shadow: true,
              onTap: () => AppNav.push(
                context,
                RecordAddPage(initialPersonId: personId),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _formatCurrency(int cent) {
  final absCent = cent.abs();
  final yuan = (absCent / 100).toStringAsFixed(2);
  final parts = yuan.split('.');
  final intPart = parts[0];
  final fracPart = parts[1];
  final grouped = intPart.replaceAllMapped(
    RegExp(r'\B(?=(\d{3})+(?!\d))'),
    (m) => ',',
  );
  return '¥$grouped.$fracPart';
}

String _formatSigned(int cent) {
  final symbol = cent >= 0 ? '+' : '-';
  return '$symbol${_formatCurrency(cent).replaceFirst('¥', '')}';
}

String _formatSignedAmount(int cent, {required bool isIncome}) {
  final symbol = isIncome ? '+' : '-';
  final value = (cent.abs() / 100).toStringAsFixed(2);
  final parts = value.split('.');
  final grouped = parts[0].replaceAllMapped(
    RegExp(r'\B(?=(\d{3})+(?!\d))'),
    (m) => ',',
  );
  return '$symbol$grouped.${parts[1]}';
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.bg,
    required this.fg,
    required this.icon,
    required this.label,
    required this.shadow,
    required this.onTap,
  });

  final Color bg;
  final Color fg;
  final IconData icon;
  final String label;
  final bool shadow;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return PressableScale(
      onTap: onTap,
      child: Container(
        height: 48,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(12),
          boxShadow: shadow ? AppShadows.brandSoft : null,
        ),
        alignment: Alignment.center,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 16, color: fg),
            const SizedBox(width: 8),
            Text(
              label,
              style: AppTypography.base(
                fontSize: 14,
                fontWeight: AppTypography.medium,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
