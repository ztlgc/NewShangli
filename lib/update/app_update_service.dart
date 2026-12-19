import 'package:shared_preferences/shared_preferences.dart';

import '../platform/app_update_platform.dart';
import 'app_version.dart';
import 'github_release.dart';

class UpdateCheckResult {
  const UpdateCheckResult({required this.current, this.release});

  final AppVersion current;
  final GitHubRelease? release;
}

class UpdateDownloadTask {
  const UpdateDownloadTask({
    required this.downloadId,
    required this.version,
    required this.fileName,
    required this.downloadUrl,
  });

  final int downloadId;
  final AppVersion version;
  final String fileName;
  final Uri downloadUrl;
}

class AppUpdateService {
  AppUpdateService({
    AppUpdatePlatform? platform,
    Future<GitHubRelease?> Function()? fetchLatest,
    Future<SharedPreferences> Function()? preferences,
    DateTime Function()? clock,
  }) : _platform = platform ?? const AndroidAppUpdatePlatform(),
       _fetchLatest = fetchLatest ?? GitHubReleaseSource().latest,
       _preferences = preferences ?? SharedPreferences.getInstance,
       _clock = clock ?? DateTime.now;

  final AppUpdatePlatform _platform;
  final Future<GitHubRelease?> Function() _fetchLatest;
  final Future<SharedPreferences> Function() _preferences;
  final DateTime Function() _clock;

  static const lastAutomaticCheckKey = 'update.last_automatic_check';
  static const ignoredVersionKey = 'update.ignored_version';
  static const downloadIdKey = 'update.download_id';
  static const downloadVersionKey = 'update.download_version';
  static const downloadFileNameKey = 'update.download_file_name';
  static const downloadUrlKey = 'update.download_url';
  static const automaticInterval = Duration(hours: 24);

  AppVersion? _installed;
  Future<AppVersion>? _versionRequest;

  Future<AppVersion> installedVersion() async {
    if (_installed case final version?) return version;
    return _versionRequest ??= _readVersion();
  }

  Future<AppVersion> _readVersion() async {
    try {
      return _installed = await _platform.installedVersion();
    } finally {
      _versionRequest = null;
    }
  }

  /// A null result means the automatic check was throttled. Manual checks bypass
  /// both throttling and ignored versions, and do not depend on preferences.
  Future<UpdateCheckResult?> check({required bool manual}) async {
    final current = await installedVersion();
    SharedPreferences? prefs;
    if (!manual) {
      prefs = await _preferences();
      final now = _clock().millisecondsSinceEpoch;
      final previous = prefs.getInt(lastAutomaticCheckKey);
      if (previous != null) {
        final elapsed = now - previous;
        if (elapsed >= 0 && elapsed < automaticInterval.inMilliseconds) {
          return null;
        }
      }
      // Count attempts too, so offline launches and API rate limits never cause
      // repeated automatic requests. A manual retry is always available.
      if (!await prefs.setInt(lastAutomaticCheckKey, now)) {
        throw StateError('无法保存更新检查时间');
      }
    }
    final release = await _fetchLatest();
    if (release == null || release.version.compareTo(current) <= 0) {
      return UpdateCheckResult(current: current);
    }
    final ignored = prefs?.getString(ignoredVersionKey);
    if (!manual && ignored != null) {
      AppVersion? ignoredVersion;
      try {
        ignoredVersion = AppVersion.parse(ignored);
      } on FormatException {
        // A malformed old preference must not suppress future updates.
      }
      if (ignoredVersion?.compareTo(release.version) == 0) {
        return UpdateCheckResult(current: current);
      }
    }
    return UpdateCheckResult(current: current, release: release);
  }

  Future<void> ignore(GitHubRelease release) async {
    final prefs = await _preferences();
    if (!await prefs.setString(ignoredVersionKey, release.version.label)) {
      throw StateError('无法保存忽略的版本');
    }
  }

  Future<bool> openRelease(GitHubRelease release) {
    if (!GitHubRelease.isReleasePage(release.page)) {
      throw const FormatException('更新页面地址无效');
    }
    return _platform.openRelease(release.page);
  }

  /// 开始应用内/后台下载。下载由 Android DownloadManager 托管，离开页面或
  /// 切入后台后仍会继续；进度和任务信息保存在本地偏好设置中以便恢复。
  Future<UpdateDownloadTask> startDownload(GitHubRelease release) async {
    final url = release.downloadUrl;
    if (url == null || !GitHubRelease.isApkDownloadUrl(url)) {
      throw const FormatException('更新下载地址无效');
    }
    final fileName = _safeFileName(release.fileName, release.version);
    return _enqueueDownload(
      version: release.version,
      url: url,
      fileName: fileName,
    );
  }

  Future<UpdateDownloadTask> retryDownload(UpdateDownloadTask task) async {
    if (!GitHubRelease.isApkDownloadUrl(task.downloadUrl) ||
        !_isSafeApkFileName(task.fileName)) {
      throw const FormatException('下载任务无效');
    }
    return _enqueueDownload(
      version: task.version,
      url: task.downloadUrl,
      fileName: task.fileName,
    );
  }

  Future<UpdateDownloadTask> _enqueueDownload({
    required AppVersion version,
    required Uri url,
    required String fileName,
  }) async {
    final existing = await restoreDownload();
    if (existing != null) {
      try {
        await _platform.cancelDownload(existing.downloadId);
      } catch (_) {
        // 旧任务取消失败不阻塞新任务，新下载使用新的任务 ID。
      }
      await _clearDownloadPreferences();
    }
    final id = await _platform.startDownload(url: url, fileName: fileName);
    if (id <= 0) throw StateError('无法开始下载更新');
    final task = UpdateDownloadTask(
      downloadId: id,
      version: version,
      fileName: fileName,
      downloadUrl: url,
    );
    if (!await _persistDownloadTask(task)) {
      try {
        await _platform.cancelDownload(id);
      } catch (_) {}
      await _clearDownloadPreferences();
      throw StateError('无法保存下载任务');
    }
    return task;
  }

  Future<bool> _persistDownloadTask(UpdateDownloadTask task) async {
    try {
      final prefs = await _preferences();
      var ok = await prefs.setInt(downloadIdKey, task.downloadId);
      ok = await prefs.setString(downloadVersionKey, task.version.label) && ok;
      ok = await prefs.setString(downloadFileNameKey, task.fileName) && ok;
      ok =
          await prefs.setString(downloadUrlKey, task.downloadUrl.toString()) &&
          ok;
      return ok;
    } catch (_) {
      return false;
    }
  }

  Future<UpdateDownloadTask?> restoreDownload() async {
    try {
      final prefs = await _preferences();
      final id = prefs.getInt(downloadIdKey);
      final versionRaw = prefs.getString(downloadVersionKey);
      final fileName = prefs.getString(downloadFileNameKey);
      final urlRaw = prefs.getString(downloadUrlKey);
      if (id == null ||
          id <= 0 ||
          versionRaw == null ||
          fileName == null ||
          urlRaw == null ||
          !_isSafeApkFileName(fileName)) {
        return null;
      }
      final version = AppVersion.parse(versionRaw);
      final url = Uri.parse(urlRaw);
      if (!GitHubRelease.isApkDownloadUrl(url)) {
        await _clearDownloadPreferences();
        return null;
      }
      return UpdateDownloadTask(
        downloadId: id,
        version: version,
        fileName: fileName,
        downloadUrl: url,
      );
    } catch (_) {
      return null;
    }
  }

  Future<AppDownloadState> downloadState(UpdateDownloadTask task) async {
    final state = await _platform.downloadStatus(task.downloadId);
    return state ??
        AppDownloadState(
          downloadId: task.downloadId,
          status: AppDownloadStatus.failed,
          reason: -1,
        );
  }

  Future<bool> cancelDownload(UpdateDownloadTask task) async {
    var removed = false;
    try {
      removed = await _platform.cancelDownload(task.downloadId);
    } catch (_) {
      removed = false;
    }
    await clearDownloadTask();
    return removed;
  }

  Future<void> clearDownloadTask() => _clearDownloadPreferences();

  Future<AppInstallResult> installDownload(UpdateDownloadTask task) {
    return _platform.installApk(
      downloadId: task.downloadId,
      fileName: task.fileName,
    );
  }

  Future<void> _clearDownloadPreferences() async {
    try {
      final prefs = await _preferences();
      await prefs.remove(downloadIdKey);
      await prefs.remove(downloadVersionKey);
      await prefs.remove(downloadFileNameKey);
      await prefs.remove(downloadUrlKey);
    } catch (_) {}
  }

  static bool _isSafeApkFileName(String value) {
    final name = value.trim();
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains('/') ||
        name.contains(r'\') ||
        name.contains('\u0000')) {
      return false;
    }
    return name.toLowerCase().endsWith('.apk');
  }

  static String _safeFileName(String? raw, AppVersion version) {
    var name = (raw ?? '').trim().split(RegExp(r'[/\\]')).last;
    name = name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_').trim();
    if (name.isEmpty || name == '.' || name == '..') {
      name = 'Liji_${version.label}_arm64.apk';
    }
    if (!name.toLowerCase().endsWith('.apk')) name = '$name.apk';
    if (name.length > 120) {
      name = '${name.substring(0, 112)}.apk';
    }
    return name;
  }
}
