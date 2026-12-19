import 'package:flutter/services.dart';

import '../update/app_version.dart';

enum AppDownloadStatus { pending, running, paused, successful, failed, unknown }

class AppDownloadState {
  const AppDownloadState({
    required this.downloadId,
    required this.status,
    this.bytesDownloaded = 0,
    this.totalBytes = -1,
    this.reason = 0,
    this.localUri,
  });

  final int downloadId;
  final AppDownloadStatus status;
  final int bytesDownloaded;
  final int totalBytes;
  final int reason;
  final String? localUri;

  bool get isActive =>
      status == AppDownloadStatus.pending ||
      status == AppDownloadStatus.running ||
      status == AppDownloadStatus.paused;
  bool get isSuccessful => status == AppDownloadStatus.successful;
  bool get isFailed =>
      status == AppDownloadStatus.failed || status == AppDownloadStatus.unknown;

  double? get progress {
    if (totalBytes <= 0) return null;
    return (bytesDownloaded / totalBytes).clamp(0.0, 1.0);
  }
}

enum AppInstallResult { started, permissionRequired, fileMissing, failed }

abstract interface class AppUpdatePlatform {
  Future<AppVersion> installedVersion();
  Future<bool> openRelease(Uri uri);
  Future<int> startDownload({required Uri url, required String fileName});
  Future<AppDownloadState?> downloadStatus(int downloadId);
  Future<bool> cancelDownload(int downloadId);
  Future<AppInstallResult> installApk({
    required int downloadId,
    required String fileName,
  });
}

/// Android reads the original Flutter build number, before split-per-ABI adds
/// its offset to versionCode. Platform calls stay outside the update UI/service.
class AndroidAppUpdatePlatform implements AppUpdatePlatform {
  const AndroidAppUpdatePlatform();

  static const channel = MethodChannel('liji/app_update');

  @override
  Future<AppVersion> installedVersion() async {
    final info = await channel.invokeMapMethod<String, String>(
      'installedVersion',
    );
    final version = info?['version'];
    final build = info?['build'];
    if (version == null || build == null) {
      throw const FormatException('无法读取应用版本');
    }
    return AppVersion.parse('$version+$build');
  }

  @override
  Future<bool> openRelease(Uri uri) async =>
      await channel.invokeMethod<bool>('openRelease', uri.toString()) ?? false;

  @override
  Future<int> startDownload({
    required Uri url,
    required String fileName,
  }) async {
    final id = await channel.invokeMethod<int>(
      'startDownload',
      <String, Object>{'url': url.toString(), 'fileName': fileName},
    );
    if (id == null || id <= 0) {
      throw StateError('无法开始下载更新');
    }
    return id;
  }

  @override
  Future<AppDownloadState?> downloadStatus(int downloadId) async {
    final map = await channel.invokeMapMethod<String, Object?>(
      'downloadStatus',
      <String, Object>{'downloadId': downloadId},
    );
    if (map == null) return null;
    final rawStatus = map['status'];
    final status = switch (rawStatus) {
      'pending' => AppDownloadStatus.pending,
      'running' => AppDownloadStatus.running,
      'paused' => AppDownloadStatus.paused,
      'successful' => AppDownloadStatus.successful,
      'failed' => AppDownloadStatus.failed,
      _ => AppDownloadStatus.unknown,
    };
    return AppDownloadState(
      downloadId: downloadId,
      status: status,
      bytesDownloaded: (map['bytesDownloaded'] as num?)?.toInt() ?? 0,
      totalBytes: (map['totalBytes'] as num?)?.toInt() ?? -1,
      reason: (map['reason'] as num?)?.toInt() ?? 0,
      localUri: map['localUri'] as String?,
    );
  }

  @override
  Future<bool> cancelDownload(int downloadId) async =>
      await channel.invokeMethod<bool>('cancelDownload', <String, Object>{
        'downloadId': downloadId,
      }) ??
      false;

  @override
  Future<AppInstallResult> installApk({
    required int downloadId,
    required String fileName,
  }) async {
    final result = await channel.invokeMethod<String>(
      'installApk',
      <String, Object>{'downloadId': downloadId, 'fileName': fileName},
    );
    return switch (result) {
      'started' => AppInstallResult.started,
      'permission_required' => AppInstallResult.permissionRequired,
      'file_missing' => AppInstallResult.fileMissing,
      _ => AppInstallResult.failed,
    };
  }
}
