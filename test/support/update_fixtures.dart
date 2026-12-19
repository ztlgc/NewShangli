import 'package:newshangli/platform/app_update_platform.dart';
import 'package:newshangli/update/app_version.dart';
import 'package:newshangli/update/github_release.dart';

class FakeUpdatePlatform implements AppUpdatePlatform {
  AppVersion version = AppVersion.parse('1.2.5+2008');
  bool openResult = true;
  bool failVersion = false;
  Uri? opened;

  int nextDownloadId = 101;
  bool failStartDownload = false;
  final List<(Uri, String)> downloadRequests = <(Uri, String)>[];
  AppDownloadStatus downloadStatusValue = AppDownloadStatus.running;
  int bytesDownloaded = 0;
  int totalBytes = 1024;
  int downloadReason = 0;
  String? localUri;
  bool statusAvailable = true;
  bool cancelResult = true;
  final List<int> canceledDownloadIds = <int>[];
  AppInstallResult installResult = AppInstallResult.started;
  final List<(int, String)> installRequests = <(int, String)>[];

  @override
  Future<AppVersion> installedVersion() async {
    if (failVersion) throw StateError('version unavailable');
    return version;
  }

  @override
  Future<bool> openRelease(Uri uri) async {
    opened = uri;
    return openResult;
  }

  @override
  Future<int> startDownload({
    required Uri url,
    required String fileName,
  }) async {
    if (failStartDownload) throw StateError('download unavailable');
    downloadRequests.add((url, fileName));
    return nextDownloadId;
  }

  @override
  Future<AppDownloadState?> downloadStatus(int downloadId) async {
    if (!statusAvailable) return null;
    return AppDownloadState(
      downloadId: downloadId,
      status: downloadStatusValue,
      bytesDownloaded: bytesDownloaded,
      totalBytes: totalBytes,
      reason: downloadReason,
      localUri: localUri,
    );
  }

  @override
  Future<bool> cancelDownload(int downloadId) async {
    canceledDownloadIds.add(downloadId);
    return cancelResult;
  }

  @override
  Future<AppInstallResult> installApk({
    required int downloadId,
    required String fileName,
  }) async {
    installRequests.add((downloadId, fileName));
    return installResult;
  }
}

Map<String, dynamic> releaseJson([String tag = '1.2.5+2009']) => {
  'tag_name': tag,
  'html_url': 'https://github.com/ztlgc/NewShangli/releases/tag/$tag',
  'draft': false,
  'prerelease': false,
  'body':
      '# 礼记 $tag\n\n'
      '## 更新内容\n\n'
      '- 修复 **备份恢复** 与 `WebDAV` 校验。\n'
      '- 支持应用内下载更新。\n\n'
      '## 下载\n\n'
      '- 安装包：`Liji_${tag}_arm64.apk`\n\n'
      '## 验证\n\n'
      '- 自动化测试通过。',
  'assets': [
    {
      'name': 'Liji_${tag}_arm64.apk',
      'state': 'uploaded',
      'browser_download_url':
          'https://github.com/ztlgc/NewShangli/releases/download/$tag/Liji.apk',
    },
  ],
};

GitHubRelease releaseFixture([String tag = '1.2.5+2009']) =>
    GitHubRelease.fromJson(releaseJson(tag))!;
