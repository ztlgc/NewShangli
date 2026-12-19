import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';

import '../../data/local/drift/app_database.dart';
import '../../export/account_book_pdf_export_service.dart';
import '../../media/media_cleanup_service.dart';
import '../../media/media_storage_service.dart';
import '../app_data.dart';
import '../app_database_scope.dart';
import '../app_dialog.dart';
import '../edit_protection_guard.dart';
import '../app_notifier.dart';
import '../app_notification_tokens.dart';
import '../app_scaffold.dart';
import '../app_tokens.dart';
import '../navigation.dart';
import '../ui_kit.dart';
import '../../utils/date_util.dart';
import '../widgets/record_list_row.dart';
import 'account_book_data_import_page.dart';
import 'account_book_edit_page.dart';
import 'record_detail_page.dart';

import '../app_icons.dart';

import '../../platform/app_platform.dart';

import '../app_layout.dart';
import '../components.dart';
import '../app_bottom_sheet.dart';
import 'record_add_page.dart';

class AccountBookDetailPage extends StatelessWidget {
  const AccountBookDetailPage({super.key, required this.bookId});

  final String bookId;

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      backgroundColor: AppColors.surfaceApp,
      body: _Canvas(bookId: bookId),
    );
  }
}

class _Canvas extends StatefulWidget {
  const _Canvas({required this.bookId});

  final String bookId;

  @override
  State<_Canvas> createState() => _CanvasState();
}

class _CanvasState extends State<_Canvas> {
  String get bookId => widget.bookId;
  bool _exporting = false;
  bool _sharing = false;
  File? _pdf;
  bool _recordSheetOpen = false;

  Future<void> _addRecord() async {
    if (_recordSheetOpen) return;
    _recordSheetOpen = true;
    try {
      await AppBottomSheet.showCustom<void>(
        context,
        isDismissible: false,
        builder: (_) => ClipRRect(
          borderRadius: AppRadii.br2xl,
          child: RecordAddPage(lockedBookId: bookId),
        ),
      );
    } finally {
      _recordSheetOpen = false;
    }
  }

  Future<void> _showActions(
    AccountBook book,
    BuildContext anchorContext,
  ) async {
    if (_exporting || _sharing) return;
    final action = await AppBottomSheet.showPicker<String>(
      context,
      title: '导入导出',
      anchorContext: anchorContext,
      options: [
        const AppSheetOption(
          label: '导入账簿数据',
          value: 'import',
          icon: AppIcons.fileInput,
        ),
        const AppSheetOption(
          label: '导出 PDF',
          value: 'export',
          icon: AppIcons.fileText,
        ),
        if (_pdf != null)
          const AppSheetOption(
            label: '分享 PDF',
            value: 'share',
            icon: AppIcons.fileText,
          ),
      ],
    );
    if (!mounted) return;
    switch (action) {
      case 'import':
        await AppNav.push(
          context,
          AccountBookDataImportPage(bookId: bookId, bookName: book.name),
        );
      case 'export':
        await _exportPdf();
      case 'share':
        await _sharePdf();
    }
  }

  Future<void> _exportPdf() async {
    if (_exporting || _sharing) return;
    final db = AppDatabaseScope.of(context);
    setState(() => _exporting = true);
    try {
      final file = await AccountBookPdfExportService().export(db, bookId);
      if (!mounted) return;
      setState(() => _pdf = file);
      AppNotifier.success(context, 'PDF 已保存，可分享或另存到其他应用');
    } catch (e) {
      if (mounted) AppNotifier.error(context, '导出 PDF 失败：$e');
      return;
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
    if (mounted && _pdf != null) await _sharePdf();
  }

  Future<void> _sharePdf() async {
    final file = _pdf;
    if (file == null || _sharing || _exporting) return;
    setState(() => _sharing = true);
    try {
      await AppPlatform.instance.shareFile(file.path, text: '账簿 PDF');
    } catch (e) {
      if (mounted) AppNotifier.error(context, '分享失败，PDF 已保存至 ${file.path}：$e');
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  Future<void> _addAttachments(BuildContext context, AccountBook book) async {
    final db = AppDatabaseScope.of(context);
    final result = await AppPlatform.instance.pickFiles(
      allowedExtensions: const <String>['jpg', 'jpeg', 'png', 'webp'],
      allowMultiple: true,
      withData: false,
    );
    if (!context.mounted) return;
    if (result == null || result.files.isEmpty) return;

    final next = List<String>.from(book.attachments ?? const <String>[]);
    final mediaStorageService = MediaStorageService();
    final saved = <String>[];
    try {
      for (final f in result.files) {
        final path = f.path;
        if (path == null || path.trim().isEmpty) continue;
        final stored = await mediaStorageService.saveAttachmentFromPath(path);
        next.add(stored);
        saved.add(stored);
      }
      final updated = await db.accountBooksDao.updateOne(
        book.copyWith(attachments: Value(next.isEmpty ? null : next)),
      );
      if (!updated) throw StateError('账簿未更新');
      if (!context.mounted) return;
      AppNotifier.success(context, '已添加附件');
    } catch (e) {
      await MediaCleanupService().deleteUnreferenced(db, saved);
      if (!context.mounted) return;
      AppNotifier.error(context, '添加附件失败：$e');
    }
  }

  Future<void> _deleteAttachment(
    BuildContext context,
    AccountBook book,
    String path,
  ) async {
    final authorized = await requireEditProtectionPassword(
      context,
      title: '删除附件',
    );
    if (!context.mounted || !authorized) return;
    final ok = await AppDialog.confirm(
      context,
      title: '删除附件',
      message: '确认删除该附件？',
      confirmLabel: '删除',
      cancelLabel: '取消',
      tone: AppNotificationTone.error,
    );
    if (ok != true) return;
    if (!context.mounted) return;

    final db = AppDatabaseScope.of(context);
    final next = List<String>.from(book.attachments ?? const <String>[]);
    if (!next.remove(path)) return;

    try {
      final updated = await db.accountBooksDao.updateOne(
        book.copyWith(attachments: Value(next.isEmpty ? null : next)),
      );
      if (!updated) throw StateError('账簿未更新');
      await MediaCleanupService().deleteUnreferenced(db, [path]);
      if (!context.mounted) return;
      AppNotifier.success(context, '附件已删除');
    } catch (e) {
      if (!context.mounted) return;
      AppNotifier.error(context, '删除附件失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final db = AppDatabaseScope.of(context);
    return StreamBuilder<AccountBook>(
      stream: db.accountBooksDao.watchBook(bookId),
      builder: (context, bookSnapshot) {
        if (!bookSnapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final book = bookSnapshot.data!;
        final isDefaultBook = book.isDefault == 1;
        final recordsStream = isDefaultBook
            ? db.giftRecordsDao.watchAllWithPersonInDefaultScope(book.bookId)
            : db.giftRecordsDao.watchAllWithPersonInBook(bookId);

        return Column(
          children: [
            AppTopBar(
              title: book.name,
              left: AppBackButton(onPressed: () => AppNav.pop(context)),
              right: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AppIconButton(
                    icon: const Icon(AppIcons.pen, size: 14),
                    backgroundColor: context.appColors.surfaceSubtle,
                    foregroundColor: context.appColors.textSecondary,
                    onPressed: _exporting || _sharing
                        ? null
                        : () async {
                            await AppNav.push<bool>(
                              context,
                              AccountBookEditPage(bookId: bookId),
                            );
                          },
                    radius: 12,
                    semanticLabel: '编辑账簿',
                  ),
                  const SizedBox(width: 4),
                  Builder(
                    builder: (anchorContext) => AppIconButton(
                      icon: _exporting || _sharing
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(AppIcons.ellipsis, size: 16),
                      backgroundColor: context.appColors.surfaceSubtle,
                      foregroundColor: context.appColors.textSecondary,
                      onPressed: _exporting || _sharing
                          ? null
                          : () => _showActions(book, anchorContext),
                      radius: 12,
                      semanticLabel: _exporting ? '正在导出 PDF' : '账簿导入导出',
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: StreamBuilder<List<GiftRecordWithPerson>>(
                stream: recordsStream,
                builder: (context, rowsSnapshot) {
                  final rows =
                      rowsSnapshot.data ?? const <GiftRecordWithPerson>[];
                  var income = 0;
                  var expense = 0;
                  for (final row in rows) {
                    if (row.record.direction == '收入') {
                      income += row.record.amountCent;
                    } else {
                      expense += row.record.amountCent;
                    }
                  }
                  final count = rows.length;

                  return ListView(
                    padding: AppLayout.tabContentPadding,
                    children: [
                      _OverviewCard(
                        incomeCent: income,
                        expenseCent: expense,
                        recordCount: count,
                        bookTime: book.bookTime,
                      ),
                      const SizedBox(height: 16),
                      AppPrimaryButton(
                        label: '新增记录',
                        icon: AppIcons.plus,
                        onTap: _addRecord,
                      ),
                      const SizedBox(height: 16),
                      const Padding(
                        padding: EdgeInsets.only(left: 4, bottom: 8),
                        child: Text(
                          '附件',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: AppColors.textSecondary,
                          ),
                        ),
                      ),
                      _AttachmentRow(
                        attachments: book.attachments ?? const <String>[],
                        onAdd: () => _addAttachments(context, book),
                        onDelete: (path) =>
                            _deleteAttachment(context, book, path),
                      ),
                      const SizedBox(height: 16),
                      _RecordsSection(rows: rows),
                    ],
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

class _OverviewCard extends StatelessWidget {
  const _OverviewCard({
    required this.incomeCent,
    required this.expenseCent,
    required this.recordCount,
    required this.bookTime,
  });

  final int incomeCent;
  final int expenseCent;
  final int recordCount;
  final int bookTime;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Container(
      padding: AppLayout.pagePadding,
      decoration: BoxDecoration(
        color: context.appColors.surfaceCard,
        borderRadius: AppRadii.br2xl,
        boxShadow: AppShadows.sm,
      ),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: _MetricItem(
                  title: '总收入',
                  value: (incomeCent / 100).toStringAsFixed(2),
                  color: colors.stateSuccess,
                ),
              ),
              Container(width: 1, height: 44, color: colors.borderDivider),
              Expanded(
                child: _MetricItem(
                  title: '总支出',
                  value: (expenseCent / 100).toStringAsFixed(2),
                  color: colors.stateDanger,
                ),
              ),
              Container(width: 1, height: 44, color: colors.borderDivider),
              Expanded(
                child: _MetricItem(
                  title: '记录数量',
                  value: '$recordCount 笔',
                  color: colors.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(height: 1, color: colors.borderDivider),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: Text(
              '账簿时间：${DateUtil.format(DateTime.fromMillisecondsSinceEpoch(bookTime))}',
              style: AppTypography.base(
                fontSize: 12,
                fontWeight: AppTypography.regular,
                color: colors.textSecondary,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

class _MetricItem extends StatelessWidget {
  const _MetricItem({
    required this.title,
    required this.value,
    required this.color,
  });

  final String title;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Column(
        children: [
          Text(
            title,
            style: AppTypography.base(
              fontSize: 12,
              fontWeight: AppTypography.regular,
              color: AppColors.textTertiary,
            ),
          ),
          const SizedBox(height: 6),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              value,
              style: AppTypography.base(
                fontSize: 18,
                fontWeight: AppTypography.bold,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RecordsSection extends StatefulWidget {
  const _RecordsSection({required this.rows});

  final List<GiftRecordWithPerson> rows;

  @override
  State<_RecordsSection> createState() => _RecordsSectionState();
}

class _RecordsSectionState extends State<_RecordsSection> {
  static const int _pageSize = 50;
  int _visible = _pageSize;

  @override
  void didUpdateWidget(covariant _RecordsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.rows.length < _visible) {
      _visible = _pageSize;
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.rows;
    if (rows.isEmpty) {
      return AppCard(
        padding: EdgeInsets.zero,
        child: AppEmptyState(
          compact: true,
          icon: AppIcons.bookOpen,
          title: '暂无记录',
          message: '点击上方「新增记录」开始记账',
        ),
      );
    }

    final showCount = rows.length < _visible ? rows.length : _visible;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '收支记录',
                  style: AppTypography.base(
                    fontSize: 14,
                    fontWeight: AppTypography.bold,
                    color: context.appColors.textSecondary,
                  ),
                ),
              ),
              Text(
                '共 ${rows.length} 笔',
                style: AppTypography.base(
                  fontSize: 12,
                  fontWeight: AppTypography.regular,
                  color: context.appColors.textTertiary,
                ),
              ),
            ],
          ),
        ),
        Container(
          decoration: BoxDecoration(
            color: context.appColors.surfaceCard,
            borderRadius: AppRadii.br2xl,
            boxShadow: AppShadows.sm,
          ),
          child: Column(
            children: [
              for (var i = 0; i < showCount; i++)
                RecordListRow(
                  avatarUrl: rows[i].person.avatarUri,
                  name: rows[i].person.name,
                  direction: rows[i].record.direction == '收入'
                      ? RecordDirection.income
                      : RecordDirection.expense,
                  amountCent: rows[i].record.amountCent,
                  subtitle: rows[i].record.eventName ?? '未设置事由',
                  occurredAt: DateTime.fromMillisecondsSinceEpoch(
                    rows[i].record.occurredAt,
                  ),
                  borderBottom: i != showCount - 1,
                  onTap: () => AppNav.push(
                    context,
                    RecordDetailPage(recordId: rows[i].record.recordId),
                  ),
                ),
              if (showCount < rows.length)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: SizedBox(
                    width: double.infinity,
                    child: AppButton(
                      label: '显示更多（剩余 ${rows.length - showCount} 条）',
                      background: context.appColors.surfaceCard,
                      border: Border.all(
                        color: context.appColors.borderDefault,
                      ),
                      onPressed: () => setState(() => _visible += _pageSize),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _AttachmentRow extends StatelessWidget {
  const _AttachmentRow({
    required this.attachments,
    required this.onAdd,
    required this.onDelete,
  });

  final List<String> attachments;
  final VoidCallback onAdd;
  final ValueChanged<String> onDelete;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        Semantics(
          button: true,
          label: '添加附件',
          // 这里是纯图标入口，显式语义标签可以让读屏明确这是附件主入口。
          child: ExcludeSemantics(
            child: PressableScale(
              onTap: onAdd,
              child: Container(
                width: 96,
                height: 96,
                decoration: BoxDecoration(
                  color: context.appColors.surfaceSubtle,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: context.appColors.borderDefault),
                ),
                alignment: Alignment.center,
                child: const Icon(AppIcons.plus, size: 18),
              ),
            ),
          ),
        ),
        for (final path in attachments)
          SizedBox(
            width: 96,
            height: 96,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned.fill(
                  child: Container(
                    decoration: BoxDecoration(
                      color: context.appColors.surfaceDisabled,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Image.file(
                      File(path),
                      fit: BoxFit.cover,
                      errorBuilder: (context, error, stackTrace) {
                        return Container(
                          color: context.appColors.surfaceSubtle,
                          alignment: Alignment.center,
                          child: const Icon(AppIcons.triangleAlert, size: 14),
                        );
                      },
                    ),
                  ),
                ),
                Positioned(
                  top: 0,
                  right: 0,
                  child: Semantics(
                    button: true,
                    label: '删除附件',
                    hint: path,
                    onTap: () => onDelete(path),
                    child: ExcludeSemantics(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => onDelete(path),
                        child: SizedBox(
                          width: AppTokens.tapTargetMin,
                          height: AppTokens.tapTargetMin,
                          child: Align(
                            alignment: Alignment.topRight,
                            child: Padding(
                              padding: const EdgeInsets.all(6),
                              child: Container(
                                width: 28,
                                height: 28,
                                decoration: const BoxDecoration(
                                  color: AppColors.scrimBlack30,
                                  shape: BoxShape.circle,
                                ),
                                alignment: Alignment.center,
                                child: const Icon(
                                  AppIcons.x,
                                  size: 13,
                                  color: AppColors.white,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
