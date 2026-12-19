import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../platform/app_update_platform.dart';
import '../update/app_update_service.dart';
import '../update/app_version.dart';
import '../update/github_release.dart';
import 'app_dialog.dart';
import 'app_icons.dart';
import 'app_notification_tokens.dart';
import 'app_notifier.dart';
import 'app_tokens.dart';
import 'components.dart';
import 'update_notes_view.dart';

enum _UpdateAction { updateNow, backgroundDownload, openBrowser, later, ignore }

enum _InstallPromptAction { install, later }

/// Shares version information, a single check/dialog lock, and download status
/// with settings.
class AppUpdateScope extends InheritedWidget {
  const AppUpdateScope({
    super.key,
    required this.versionLabel,
    required this.checking,
    required this.checkForUpdates,
    required this.downloadLabel,
    required this.openDownload,
    required super.child,
  });

  final String versionLabel;
  final bool checking;
  final VoidCallback checkForUpdates;
  final String? downloadLabel;
  final VoidCallback openDownload;

  static AppUpdateScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppUpdateScope>();

  @override
  bool updateShouldNotify(AppUpdateScope oldWidget) =>
      versionLabel != oldWidget.versionLabel ||
      checking != oldWidget.checking ||
      downloadLabel != oldWidget.downloadLabel;
}

class AppUpdateHost extends StatefulWidget {
  const AppUpdateHost({super.key, required this.child, this.service});

  final Widget child;
  final AppUpdateService? service;

  @override
  State<AppUpdateHost> createState() => _AppUpdateHostState();
}

class _AppUpdateHostState extends State<AppUpdateHost>
    with WidgetsBindingObserver {
  late final _service = widget.service ?? AppUpdateService();
  final _downloadStateNotifier = ValueNotifier<AppDownloadState?>(null);
  AppVersion? _version;
  bool _loadingVersion = true;
  bool _checking = false;
  bool _dialogOpen = false;
  bool _downloadDialogOpen = false;
  bool _startingDownload = false;
  bool _pollingDownload = false;
  bool _completionPromptShown = false;
  UpdateCheckResult? _pending;
  UpdateDownloadTask? _downloadTask;
  AppDownloadState? _downloadState;
  Timer? _downloadPollTimer;

  bool get _canPrompt =>
      (ModalRoute.isCurrentOf(context) ?? true) &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_initialize());
    });
  }

  Future<void> _initialize() async {
    AppVersion? version;
    try {
      version = await _service.installedVersion();
    } catch (_) {
      // Missing/unsupported platform information must never block startup.
    }
    if (!mounted) return;
    setState(() {
      _version = version;
      _loadingVersion = false;
    });
    await _restoreDownload(version);
    if (version != null) await _check(manual: false);
  }

  Future<void> _restoreDownload(AppVersion? installed) async {
    UpdateDownloadTask? task;
    try {
      task = await _service.restoreDownload();
    } catch (_) {
      task = null;
    }
    if (!mounted || task == null) return;
    if (installed != null && task.version.compareTo(installed) <= 0) {
      await _service.cancelDownload(task);
      return;
    }
    setState(() => _downloadTask = task);
    _downloadStateNotifier.value = null;
    await _pollDownload();
    if (mounted) _ensureDownloadPolling();
  }

  @override
  void dispose() {
    _stopDownloadPolling();
    _downloadStateNotifier.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_pollDownload());
      unawaited(_showPending());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _stopDownloadPolling();
    }
  }

  Future<void> _check({required bool manual}) async {
    if (_checking || _dialogOpen) return;
    setState(() => _checking = true);
    var openExistingDownload = false;
    try {
      final result = await _service.check(manual: manual);
      if (!mounted || result == null) return;
      final release = result.release;
      final sameDownload =
          release != null &&
          _downloadTask?.version.compareTo(release.version) == 0;
      setState(() {
        _version = result.current;
        _loadingVersion = false;
        if (release != null && !sameDownload) _pending = result;
      });
      if (release == null && manual) {
        AppNotifier.info(context, '当前已是最新版本（${result.current.label}）');
      } else if (sameDownload && manual) {
        openExistingDownload = true;
      }
    } catch (_) {
      if (mounted && manual) {
        AppNotifier.error(context, '检查更新失败，请检查网络后重试');
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
    if (openExistingDownload && mounted) {
      await _openDownloadDialog();
    }
    if (mounted) await _showPending();
  }

  Future<void> _showPending() async {
    final result = _pending;
    if (!mounted || result == null || _checking || _dialogOpen || !_canPrompt) {
      return;
    }
    final release = result.release!;
    if (_downloadTask?.version.compareTo(release.version) == 0) {
      _pending = null;
      return;
    }
    _pending = null;
    setState(() => _dialogOpen = true);
    _UpdateAction? action;
    try {
      final notes = release.updateNotes;
      final notesMaxHeight = (MediaQuery.sizeOf(context).height * 0.34).clamp(
        120.0,
        280.0,
      );
      final choices = <AppDialogChoice<_UpdateAction>>[
        if (release.canDownloadInApp) ...const [
          AppDialogChoice(
            label: '立即更新',
            value: _UpdateAction.updateNow,
            primary: true,
          ),
          AppDialogChoice(
            label: '后台下载',
            value: _UpdateAction.backgroundDownload,
          ),
        ] else
          const AppDialogChoice(
            label: '前往下载',
            value: _UpdateAction.openBrowser,
            primary: true,
          ),
        const AppDialogChoice(label: '稍后', value: _UpdateAction.later),
        const AppDialogChoice(label: '忽略此版本', value: _UpdateAction.ignore),
      ];
      action = await AppDialog.choose<_UpdateAction>(
        context,
        title: '发现新版本 ${release.version.label}',
        message: '当前版本：${result.current.label}',
        icon: AppIcons.arrowDown,
        tone: AppNotificationTone.info,
        content: notes.isEmpty
            ? null
            : AppUpdateNotesView(markdown: notes, maxHeight: notesMaxHeight),
        choices: choices,
      );
    } catch (_) {
      if (mounted) {
        setState(() => _dialogOpen = false);
        AppNotifier.error(context, '操作失败，请稍后重试');
      }
      return;
    }
    if (!mounted) return;
    setState(() => _dialogOpen = false);
    switch (action) {
      case _UpdateAction.updateNow:
        await _startDownload(release, background: false);
      case _UpdateAction.backgroundDownload:
        await _startDownload(release, background: true);
      case _UpdateAction.openBrowser:
        try {
          final opened = await _service.openRelease(release);
          if (!opened && mounted) {
            AppNotifier.error(context, '无法打开下载页面，请检查是否已安装浏览器');
          }
        } catch (_) {
          if (mounted) AppNotifier.error(context, '无法打开下载页面，请稍后重试');
        }
      case _UpdateAction.ignore:
        try {
          await _service.ignore(release);
          if (mounted) {
            AppNotifier.info(context, '已忽略 ${release.version.label}，仍可手动检查');
          }
        } catch (_) {
          if (mounted) AppNotifier.error(context, '操作失败，请稍后重试');
        }
      case _UpdateAction.later:
      case null:
        break;
    }
  }

  Future<void> _startDownload(
    GitHubRelease release, {
    required bool background,
  }) async {
    if (_startingDownload) return;
    setState(() => _startingDownload = true);
    try {
      final task = await _service.startDownload(release);
      if (!mounted) return;
      _stopDownloadPolling();
      _completionPromptShown = false;
      setState(() => _downloadTask = task);
      _downloadStateNotifier.value = null;
      await _pollDownload();
      if (!mounted) return;
      _ensureDownloadPolling();
      if (background) {
        if (mounted) {
          AppNotifier.info(context, '已开始后台下载，可在设置中查看进度');
        }
      } else {
        await _openDownloadDialog();
      }
    } catch (_) {
      if (mounted) AppNotifier.error(context, '无法开始下载更新，请稍后重试');
    } finally {
      if (mounted) setState(() => _startingDownload = false);
    }
  }

  Future<void> _openDownloadDialog() async {
    if (!mounted ||
        _downloadTask == null ||
        _dialogOpen ||
        _downloadDialogOpen) {
      return;
    }
    setState(() {
      _dialogOpen = true;
      _downloadDialogOpen = true;
    });
    _ensureDownloadPolling();
    unawaited(_pollDownload());
    final task = _downloadTask!;
    try {
      await AppDialog.showCustom<void>(
        context,
        title: '应用更新',
        icon: AppIcons.arrowDown,
        tone: AppNotificationTone.info,
        content: _UpdateDownloadDialogBody(
          versionLabel: task.version.label,
          stateListenable: _downloadStateNotifier,
          onCancel: _cancelDownload,
          onRetry: _retryDownload,
          onInstall: _installDownload,
        ),
      );
    } finally {
      if (_downloadState?.isSuccessful == true) {
        _completionPromptShown = true;
      }
      if (mounted) {
        setState(() {
          _dialogOpen = false;
          _downloadDialogOpen = false;
        });
      }
    }
  }

  Future<void> _cancelDownload() async {
    final task = _downloadTask;
    if (task == null) return;
    await _service.cancelDownload(task);
    if (!mounted) return;
    _stopDownloadPolling();
    setState(() => _downloadTask = null);
    _downloadState = null;
    _downloadStateNotifier.value = null;
    AppNotifier.info(context, '已取消更新下载');
  }

  Future<void> _retryDownload() async {
    final task = _downloadTask;
    if (task == null) return;
    try {
      final next = await _service.retryDownload(task);
      if (!mounted) return;
      _stopDownloadPolling();
      _completionPromptShown = false;
      setState(() => _downloadTask = next);
      _downloadState = null;
      _downloadStateNotifier.value = null;
      await _pollDownload();
      if (mounted) _ensureDownloadPolling();
      if (mounted) AppNotifier.info(context, '已重新开始下载更新');
    } catch (_) {
      if (mounted) AppNotifier.error(context, '重新下载失败，请稍后重试');
    }
  }

  Future<void> _installDownload() async {
    final task = _downloadTask;
    if (task == null) return;
    AppInstallResult result;
    try {
      result = await _service.installDownload(task);
    } catch (_) {
      result = AppInstallResult.failed;
    }
    if (!mounted) return;
    switch (result) {
      case AppInstallResult.started:
        AppNotifier.info(context, '已打开系统安装程序');
      case AppInstallResult.permissionRequired:
        AppNotifier.warning(context, '请允许从礼记安装应用，返回后再次点击安装');
      case AppInstallResult.failed:
        AppNotifier.error(context, '无法打开安装程序，请稍后重试');
      case AppInstallResult.fileMissing:
        await _service.clearDownloadTask();
        if (!mounted) return;
        _stopDownloadPolling();
        _completionPromptShown = true;
        if (_downloadDialogOpen) Navigator.of(context).maybePop();
        setState(() => _downloadTask = null);
        _downloadState = null;
        _downloadStateNotifier.value = null;
        if (mounted) AppNotifier.error(context, '安装文件不存在，请重新检查更新');
    }
  }

  Future<void> _showDownloadCompletePrompt() async {
    final task = _downloadTask;
    if (!mounted ||
        task == null ||
        _downloadState?.isSuccessful != true ||
        _dialogOpen ||
        _downloadDialogOpen ||
        !_canPrompt ||
        _completionPromptShown) {
      return;
    }
    _completionPromptShown = true;
    setState(() => _dialogOpen = true);
    _InstallPromptAction? action;
    try {
      action = await AppDialog.choose<_InstallPromptAction>(
        context,
        title: '更新下载完成',
        message: '版本 ${task.version.label} 已下载完成，是否立即安装？',
        icon: AppIcons.check,
        tone: AppNotificationTone.success,
        choices: const [
          AppDialogChoice(
            label: '安装更新',
            value: _InstallPromptAction.install,
            primary: true,
          ),
          AppDialogChoice(label: '稍后', value: _InstallPromptAction.later),
        ],
      );
    } catch (_) {
      action = null;
    }
    if (!mounted) return;
    setState(() => _dialogOpen = false);
    if (action == _InstallPromptAction.install) {
      await _installDownload();
    }
  }

  Future<void> _pollDownload() async {
    final task = _downloadTask;
    if (!mounted || task == null || _pollingDownload) return;
    _pollingDownload = true;
    try {
      final state = await _service.downloadState(task);
      if (!mounted || _downloadTask?.downloadId != task.downloadId) return;
      _applyDownloadState(state);
    } catch (_) {
      if (!mounted || _downloadTask?.downloadId != task.downloadId) return;
      _applyDownloadState(
        AppDownloadState(
          downloadId: task.downloadId,
          status: AppDownloadStatus.failed,
          reason: -1,
        ),
      );
    } finally {
      _pollingDownload = false;
    }
  }

  void _applyDownloadState(AppDownloadState state) {
    _downloadState = state;
    _downloadStateNotifier.value = state;
    if (state.isActive) {
      _ensureDownloadPolling();
    } else {
      _stopDownloadPolling();
    }
    if (mounted) setState(() {});
  }

  void _ensureDownloadPolling() {
    if (_downloadPollTimer != null || _downloadTask == null) return;
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.detached) {
      return;
    }
    if (_downloadState != null && !_downloadState!.isActive) return;
    _downloadPollTimer = Timer.periodic(const Duration(milliseconds: 700), (_) {
      unawaited(_pollDownload());
    });
  }

  void _stopDownloadPolling() {
    _downloadPollTimer?.cancel();
    _downloadPollTimer = null;
  }

  String? get _downloadLabel {
    final task = _downloadTask;
    if (task == null) return null;
    final state = _downloadState;
    if (state == null) return '更新下载准备中…';
    if (state.isSuccessful) return '更新已下载，点击安装';
    if (state.isFailed) return '更新下载失败，点击重试';
    final progress = state.progress;
    if (progress != null) {
      return '更新下载中 ${(progress * 100).round()}%';
    }
    return '更新下载中…';
  }

  @override
  Widget build(BuildContext context) {
    // ModalRoute's current-state dependency resumes a deferred prompt when
    // the user returns to the root page. Never interrupt an open form.
    if (_canPrompt && !_dialogOpen && !_downloadDialogOpen) {
      if (_pending != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_showPending());
        });
      } else if (_downloadTask != null &&
          _downloadState?.isSuccessful == true &&
          !_completionPromptShown) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_showDownloadCompletePrompt());
        });
      }
    }
    return AppUpdateScope(
      versionLabel: _version != null
          ? 'v${_version!.label}'
          : _loadingVersion
          ? '读取中…'
          : '版本信息不可用',
      checking: _checking || _dialogOpen,
      downloadLabel: _downloadLabel,
      openDownload: () => unawaited(_openDownloadDialog()),
      checkForUpdates: () => unawaited(_check(manual: true)),
      child: widget.child,
    );
  }
}

class _UpdateDownloadDialogBody extends StatelessWidget {
  const _UpdateDownloadDialogBody({
    required this.versionLabel,
    required this.stateListenable,
    required this.onCancel,
    required this.onRetry,
    required this.onInstall,
  });

  final String versionLabel;
  final ValueListenable<AppDownloadState?> stateListenable;
  final Future<void> Function() onCancel;
  final Future<void> Function() onRetry;
  final Future<void> Function() onInstall;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    TextStyle titleStyle() => AppTypography.base(
      fontSize: 15,
      fontWeight: AppTypography.semibold,
      color: colors.textPrimary,
      height: 1.4,
    );
    TextStyle bodyStyle() => AppTypography.base(
      fontSize: 13,
      fontWeight: AppTypography.regular,
      color: colors.textSecondary,
      height: 1.5,
    );
    return ValueListenableBuilder<AppDownloadState?>(
      valueListenable: stateListenable,
      builder: (context, state, _) {
        final active = state == null || state.isActive;
        final complete = state?.isSuccessful ?? false;
        final failed = state?.isFailed ?? false;
        final progress = state?.progress;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (active) ...[
              Text('正在下载版本 $versionLabel', style: titleStyle()),
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: progress,
                  minHeight: 6,
                  backgroundColor: colors.surfaceSubtle,
                  color: colors.brandPrimary,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                progress == null
                    ? (state != null && state.bytesDownloaded > 0
                          ? '已下载 ${_formatBytes(state.bytesDownloaded)}'
                          : '正在连接下载服务…')
                    : '${(progress * 100).round()}% · '
                          '${_formatBytes(state!.bytesDownloaded)} / '
                          '${_formatBytes(state.totalBytes)}',
                style: bodyStyle(),
              ),
              const SizedBox(height: 6),
              Text('可切换到其他页面或后台继续下载，完成后会提示安装。', style: bodyStyle()),
            ] else if (complete) ...[
              Text('版本 $versionLabel 已下载完成', style: titleStyle()),
              const SizedBox(height: 8),
              Text('请点击安装更新，并在系统安装界面确认。', style: bodyStyle()),
            ] else if (failed) ...[
              Text('下载失败', style: titleStyle()),
              const SizedBox(height: 8),
              Text(
                state.reason == -1 ? '下载任务已失效，请重新下载。' : '请检查网络连接后重试。',
                style: bodyStyle(),
              ),
            ],
            const SizedBox(height: 16),
            if (active) ...[
              AppPrimaryButton(
                label: '后台下载',
                onTap: () {
                  AppNotifier.info(context, '已转入后台下载，可在设置中查看进度');
                  Navigator.of(context).pop();
                },
              ),
              const SizedBox(height: AppNotificationTokens.dialogButtonSpacing),
              AppSecondaryButton(
                label: '取消下载',
                onTap: () async {
                  await onCancel();
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
            ] else if (complete) ...[
              AppPrimaryButton(
                label: '安装更新',
                onTap: () => unawaited(onInstall()),
              ),
              const SizedBox(height: AppNotificationTokens.dialogButtonSpacing),
              AppSecondaryButton(
                label: '稍后',
                onTap: () => Navigator.of(context).pop(),
              ),
            ] else ...[
              AppPrimaryButton(
                label: '重试下载',
                onTap: () => unawaited(onRetry()),
              ),
              const SizedBox(height: AppNotificationTokens.dialogButtonSpacing),
              AppSecondaryButton(
                label: '关闭',
                onTap: () => Navigator.of(context).pop(),
              ),
            ],
          ],
        );
      },
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes < 0) return '未知大小';
  if (bytes < 1024) return '${bytes}B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1)}KB';
  final mb = kb / 1024;
  if (mb < 1024) return '${mb.toStringAsFixed(1)}MB';
  return '${(mb / 1024).toStringAsFixed(1)}GB';
}
