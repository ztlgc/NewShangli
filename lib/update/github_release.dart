import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'app_version.dart';

class GitHubRelease {
  const GitHubRelease({
    required this.version,
    required this.notes,
    required this.page,
    this.downloadUrl,
    this.fileName,
  });

  final AppVersion version;
  final String notes;
  final Uri page;
  final Uri? downloadUrl;
  final String? fileName;

  bool get canDownloadInApp =>
      downloadUrl != null && fileName != null && fileName!.trim().isNotEmpty;

  /// 只取发布说明中的“更新内容”章节，避免在更新弹窗中展示下载/校验等长文本。
  String get updateNotes => extractUpdateNotes(notes);

  static final _updateHeadingPattern = RegExp(
    r"^(更新内容|更新说明|更新日志|更新|新功能|改进内容|what's changed|changes)$",
    caseSensitive: false,
  );
  static final _headingPattern = RegExp(r'^\s{0,3}(#{1,6})\s+(.+?)\s*#*\s*$');

  static String extractUpdateNotes(String raw) {
    final normalized = raw
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .trim();
    if (normalized.isEmpty) return '';
    final lines = normalized.split('\n');
    int? startIndex;
    var headingLevel = 0;
    for (var i = 0; i < lines.length; i++) {
      final match = _headingPattern.firstMatch(lines[i]);
      if (match == null) continue;
      final title = match[2]!
          .replaceAll(RegExp(r'[*_`]'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (_updateHeadingPattern.hasMatch(title)) {
        startIndex = i + 1;
        headingLevel = match[1]!.length;
        break;
      }
    }
    if (startIndex == null) return normalized;
    final collected = <String>[];
    for (var i = startIndex; i < lines.length; i++) {
      final match = _headingPattern.firstMatch(lines[i]);
      if (match != null && match[1]!.length <= headingLevel) break;
      collected.add(lines[i]);
    }
    return collected.join('\n').trim();
  }

  static bool isReleasePage(Uri uri) =>
      uri.scheme == 'https' &&
      uri.host == 'github.com' &&
      !uri.hasPort &&
      uri.userInfo.isEmpty &&
      uri.path.startsWith('/ztlgc/NewShangli/releases/tag/') &&
      uri.pathSegments.length == 5 &&
      !uri.hasQuery &&
      !uri.hasFragment;

  /// 只允许下载本仓库正式 Release 上传的 APK 附件。
  static bool isApkDownloadUrl(Uri uri) =>
      uri.scheme == 'https' &&
      uri.host == 'github.com' &&
      !uri.hasPort &&
      uri.userInfo.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment &&
      uri.path.startsWith('/ztlgc/NewShangli/releases/download/') &&
      uri.path.toLowerCase().endsWith('.apk');

  static GitHubRelease? fromJson(Map<String, dynamic> json) {
    if (json['draft'] == true || json['prerelease'] == true) return null;
    final tag = json['tag_name'];
    final pageValue = json['html_url'];
    if (tag is! String || pageValue is! String) {
      throw const FormatException('更新信息缺少版本号或下载页面');
    }
    final version = AppVersion.parse(tag);
    final page = Uri.parse(pageValue);
    if (!isReleasePage(page) || page.pathSegments.last != tag) {
      throw const FormatException('更新页面地址无效');
    }
    // Do not advertise a release before its installable APK has been uploaded.
    final assets = json['assets'];
    var selectedName = '';
    Uri? selectedUrl;
    if (assets is List) {
      for (final asset in assets) {
        if (asset is! Map) continue;
        final name = asset['name'];
        final download = asset['browser_download_url'];
        if (name is! String || download is! String) continue;
        if (!name.toLowerCase().endsWith('.apk')) continue;
        if (asset['state'] != null && asset['state'] != 'uploaded') continue;
        final uri = Uri.tryParse(download);
        if (uri == null || !isApkDownloadUrl(uri)) continue;
        final preferArm64 = name.toLowerCase().contains('arm64');
        final selectedArm64 = selectedName.toLowerCase().contains('arm64');
        if (selectedUrl == null || (preferArm64 && !selectedArm64)) {
          selectedName = name;
          selectedUrl = uri;
        }
      }
    }
    if (selectedUrl == null) return null;
    final notes = json['body'];
    return GitHubRelease(
      version: version,
      notes: notes is String ? notes.trim() : '',
      page: page,
      downloadUrl: selectedUrl,
      fileName: selectedName,
    );
  }
}

class GitHubReleaseSource {
  GitHubReleaseSource({
    Uri? endpoint,
    this.timeout = const Duration(seconds: 15),
  }) : endpoint =
           endpoint ??
           Uri.https(
             'api.github.com',
             '/repos/ztlgc/NewShangli/releases/latest',
           );

  final Uri endpoint;
  final Duration timeout;
  static const _maximumResponseBytes = 512 * 1024;

  Future<GitHubRelease?> latest() async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      // This covers both response headers and the complete response body.
      return await _read(client).timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<GitHubRelease?> _read(HttpClient client) async {
    final request = await client.getUrl(endpoint);
    request.headers.set(
      HttpHeaders.acceptHeader,
      'application/vnd.github+json',
    );
    request.headers.set(HttpHeaders.userAgentHeader, 'Liji-Update-Checker');
    request.headers.set('X-GitHub-Api-Version', '2022-11-28');
    final response = await request.close();
    if (response.statusCode == HttpStatus.notFound) return null;
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('检查更新失败（HTTP ${response.statusCode}）');
    }
    final bytes = <int>[];
    await for (final chunk in response) {
      if (bytes.length + chunk.length > _maximumResponseBytes) {
        throw const FormatException('更新信息过大');
      }
      bytes.addAll(chunk);
    }
    final json = jsonDecode(utf8.decode(bytes));
    if (json is! Map<String, dynamic>) {
      throw const FormatException('更新信息格式无效');
    }
    return GitHubRelease.fromJson(json);
  }
}
