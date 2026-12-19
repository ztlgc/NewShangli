import 'package:flutter/material.dart';
import 'package:forui/forui.dart';

import '../../backup/backup_config.dart';
import '../../data/local/drift/app_database.dart';
import '../../security/edit_protection.dart';
import '../app_database_scope.dart';
import '../app_tokens.dart';
import '../app_dialog.dart';
import '../app_scaffold.dart';
import '../app_update_host.dart';
import '../app_notifier.dart';
import '../components.dart';
import '../navigation.dart';
import 'account_books_page.dart';
import 'data_backup_page.dart';
import 'data_export_page.dart';
import 'data_import_page.dart';
import 'edit_protection_page.dart';
import 'reason_manage_page.dart';
import 'relation_type_manage_page.dart';
import 'recycle_bin_page.dart';

import '../app_icons.dart';

import '../app_layout.dart';

class SettingsHomePage extends StatefulWidget {
  const SettingsHomePage({super.key});

  @override
  State<SettingsHomePage> createState() => _SettingsHomePageState();
}

class _SettingsHomePageState extends State<SettingsHomePage> {
  bool? _editProtectionEnabled;
  String? _backupStatus;

  @override
  void initState() {
    super.initState();
    _loadStatuses();
  }

  Future<void> _loadStatuses() async {
    bool? protection;
    try {
      protection = (await EditProtectionService().load()).enabled;
    } catch (_) {
      protection = null;
    }
    String? backup;
    try {
      final cloud = await BackupStateStore.getLastBackup();
      final local = await BackupStateStore.getLastBackupFor(BackupTarget.local);
      final times = <DateTime>[?cloud?.at, ?local?.at]..sort();
      backup = times.isEmpty
          ? '暂无备份'
          : '最近备份 ${times.last.month}月${times.last.day}日';
    } catch (_) {
      backup = null;
    }
    if (!mounted) return;
    setState(() {
      _editProtectionEnabled = protection;
      _backupStatus = backup;
    });
  }

  Future<void> _openBackup() async {
    await AppNav.push(context, const DataBackupPage());
    await _loadStatuses();
  }

  Future<void> _openEditProtection() async {
    await AppNav.push(context, const EditProtectionPage());
    await _loadStatuses();
  }

  @override
  Widget build(BuildContext context) {
    final updates = AppUpdateScope.maybeOf(context);
    final versionLabel = updates?.versionLabel ?? '版本信息不可用';
    return AppScaffold(
      body: Column(
        children: [
          const FHeader(title: Text('设置')),
          Expanded(
            child: ListView(
              padding: AppLayout.tabContentPadding,
              children: [
                const AppSectionTitle('基础管理'),
                const SizedBox(height: 8),
                _GroupCard(
                  rows: [
                    _SettingRow(
                      iconBg: AppColors.indigo50,
                      iconFg: AppColors.indigo700,
                      icon: AppIcons.tags,
                      title: '事由管理',
                      onTap: () =>
                          AppNav.push(context, const ReasonManagePage()),
                    ),
                    _SettingRow(
                      iconBg: AppColors.blue50,
                      iconFg: AppColors.blue600,
                      icon: AppIcons.network,
                      title: '关系类型管理',
                      onTap: () =>
                          AppNav.push(context, const RelationTypeManagePage()),
                    ),
                    _SettingRow(
                      iconBg: AppColors.indigo100,
                      iconFg: AppColors.indigo600,
                      icon: AppIcons.bookOpen,
                      title: '账簿管理',
                      borderBottom: false,
                      onTap: () =>
                          AppNav.push(context, const AccountBooksPage()),
                    ),
                  ],
                ),
                const SizedBox(height: AppLayout.sectionGap),
                const AppSectionTitle('数据'),
                const SizedBox(height: 8),
                _GroupCard(
                  rows: [
                    _SettingRow(
                      iconBg: AppColors.orange50,
                      iconFg: AppColors.orange500,
                      icon: AppIcons.cloudUpload,
                      title: '数据备份',
                      trailingText: _backupStatus,
                      onTap: _openBackup,
                    ),
                    _SettingRow(
                      iconBg: AppColors.purple50,
                      iconFg: AppColors.purple500,
                      icon: AppIcons.fileOutput,
                      title: '导出数据',
                      onTap: () => AppNav.push(context, const DataExportPage()),
                    ),
                    _SettingRow(
                      iconBg: AppColors.indigo50,
                      iconFg: AppColors.indigo700,
                      icon: AppIcons.fileInput,
                      title: '导入数据',
                      onTap: () => AppNav.push(context, const DataImportPage()),
                    ),
                    _SettingRow(
                      iconBg: AppColors.red100,
                      iconFg: AppColors.red600,
                      icon: AppIcons.trash2,
                      title: '回收站',
                      trailing: _RecycleCount(
                        db: AppDatabaseScope.maybeOf(context),
                      ),
                      borderBottom: false,
                      onTap: () => AppNav.push(context, const RecycleBinPage()),
                    ),
                  ],
                ),
                const SizedBox(height: AppLayout.sectionGap),
                const AppSectionTitle('安全'),
                const SizedBox(height: 8),
                _SingleRowCard(
                  iconBg: AppColors.gray100,
                  iconFg: AppColors.textSecondary,
                  icon: AppIcons.lock,
                  title: '编辑保护',
                  trailingText: _editProtectionEnabled == null
                      ? null
                      : (_editProtectionEnabled! ? '已开启' : '未开启'),
                  onTap: _openEditProtection,
                ),
                const SizedBox(height: AppLayout.sectionGap),
                const AppSectionTitle('关于'),
                const SizedBox(height: 8),
                _GroupCard(
                  rows: [
                    _SettingRow(
                      iconBg: AppColors.blue50,
                      iconFg: AppColors.blue600,
                      icon: AppIcons.arrowDown,
                      title: '检查更新',
                      trailingText:
                          updates?.downloadLabel ??
                          (updates?.checking == true ? '正在检查更新…' : null),
                      onTap: () {
                        if (updates == null) {
                          AppNotifier.info(context, '当前环境不支持检查更新');
                          return;
                        }
                        if (updates.downloadLabel != null) {
                          updates.openDownload();
                          return;
                        }
                        if (updates.checking) return;
                        updates.checkForUpdates();
                      },
                    ),
                    _SettingRow(
                      iconBg: AppColors.gray100,
                      iconFg: AppColors.textTertiary,
                      icon: AppIcons.info,
                      title: '关于礼记',
                      trailingText: versionLabel,
                      borderBottom: false,
                      onTap: () => AppDialog.showAlert(
                        context,
                        title: '关于礼记',
                        message:
                            '版本 $versionLabel\n\n'
                            '礼记是一款专注于礼金记录与人情往来管理的应用，'
                            '帮助你记录婚礼、生日、乔迁等场景中的收礼与送礼。'
                            '支持多账簿管理、联系人往来查询、收支统计和农历日期，'
                            '提供数据导入导出、账簿 PDF 导出以及本地和 WebDAV 备份恢复。'
                            '无需注册账号，数据默认保存在本机，'
                            '让每一笔往来清楚可查，每一份情谊妥善留存。',
                        closeLabel: '确定',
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

class _RecycleCount extends StatelessWidget {
  const _RecycleCount({required this.db});

  final AppDatabase? db;

  @override
  Widget build(BuildContext context) {
    final database = db;
    if (database == null) return const SizedBox.shrink();
    return StreamBuilder(
      stream: database.giftRecordsDao.watchDeletedWithPerson(),
      builder: (context, recordSnapshot) {
        final recordCount = recordSnapshot.data?.length ?? 0;
        return StreamBuilder(
          stream: database.personsDao.watchDeleted(),
          builder: (context, personSnapshot) {
            final count = recordCount + (personSnapshot.data?.length ?? 0);
            if (count <= 0) return const SizedBox.shrink();
            return Text(
              '$count 项',
              style: AppTypography.base(
                fontSize: 12,
                fontWeight: AppTypography.regular,
                color: context.appColors.textMuted,
              ),
            );
          },
        );
      },
    );
  }
}

class _SingleRowCard extends StatelessWidget {
  const _SingleRowCard({
    required this.iconBg,
    required this.iconFg,
    required this.icon,
    required this.title,
    this.trailingText,
    required this.onTap,
  });

  final Color iconBg;
  final Color iconFg;
  final IconData icon;
  final String title;
  final String? trailingText;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return FCard(
      clipBehavior: Clip.antiAlias,
      child: AppPressableRow(
        onTap: onTap,
        borderBottom: false,
        child: _RowContent(
          iconBg: iconBg,
          iconFg: iconFg,
          icon: icon,
          title: title,
          trailingText: trailingText,
        ),
      ),
    );
  }
}

class _GroupCard extends StatelessWidget {
  const _GroupCard({required this.rows});

  final List<Widget> rows;

  @override
  Widget build(BuildContext context) {
    return FCard(
      clipBehavior: Clip.antiAlias,
      child: Column(children: rows),
    );
  }
}

class _SettingRow extends StatelessWidget {
  const _SettingRow({
    required this.iconBg,
    required this.iconFg,
    required this.icon,
    required this.title,
    required this.onTap,
    this.trailingText,
    this.trailing,
    this.borderBottom = true,
  });

  final Color iconBg;
  final Color iconFg;
  final IconData icon;
  final String title;
  final String? trailingText;
  final Widget? trailing;
  final VoidCallback onTap;
  final bool borderBottom;

  @override
  Widget build(BuildContext context) {
    return AppPressableRow(
      onTap: onTap,
      borderBottom: borderBottom,
      child: _RowContent(
        iconBg: iconBg,
        iconFg: iconFg,
        icon: icon,
        title: title,
        trailingText: trailingText,
        trailing: trailing,
      ),
    );
  }
}

class _RowContent extends StatelessWidget {
  const _RowContent({
    required this.iconBg,
    required this.iconFg,
    required this.icon,
    required this.title,
    this.trailingText,
    this.trailing,
  });

  final Color iconBg;
  final Color iconFg;
  final IconData icon;
  final String title;
  final String? trailingText;
  final Widget? trailing;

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
            borderRadius: BorderRadius.circular(8),
          ),
          alignment: Alignment.center,
          child: Icon(icon, size: 16, color: colors.foregroundFor(iconFg)),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            title,
            style: AppTypography.base(
              fontSize: 14,
              fontWeight: AppTypography.medium,
              color: colors.textPrimary,
            ),
          ),
        ),
        if (trailing != null || trailingText != null)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child:
                trailing ??
                Text(
                  trailingText!,
                  style: AppTypography.base(
                    fontSize: 12,
                    fontWeight: AppTypography.regular,
                    color: colors.textMuted,
                  ),
                ),
          ),
        Icon(AppIcons.chevronRight, size: 12, color: colors.textMuted),
      ],
    );
  }
}
