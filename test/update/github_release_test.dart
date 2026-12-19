import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:newshangli/update/github_release.dart';

import '../support/update_fixtures.dart';

void main() {
  group('Release 解析', () {
    test('兼容旧标签及带构建号和 v 前缀的标签', () {
      for (final tag in ['1.2.5', '1.2.5+2009', 'v1.2.5+2009']) {
        final release = GitHubRelease.fromJson(releaseJson(tag))!;
        expect(release.version.label, tag.replaceFirst(RegExp(r'^v'), ''));
      }
    });

    test('草稿、预发布和未上传 APK 的发布不提示', () {
      expect(GitHubRelease.fromJson(releaseJson()..['draft'] = true), isNull);
      expect(
        GitHubRelease.fromJson(releaseJson()..['prerelease'] = true),
        isNull,
      );
      expect(GitHubRelease.fromJson(releaseJson()..['assets'] = []), isNull);
      final json = releaseJson();
      (json['assets'] as List).first['state'] = 'starter';
      expect(GitHubRelease.fromJson(json), isNull);
    });

    test('拒绝外部下载页面、不同标签和非 HTTPS 地址', () {
      for (final url in [
        'https://example.com/releases/tag/1.2.5+2009',
        'https://github.com/other/repo/releases/tag/1.2.5+2009',
        'https://github.com/ztlgc/NewShangli/releases/tag/1.2.5+2008',
        'http://github.com/ztlgc/NewShangli/releases/tag/1.2.5+2009',
        'https://github.com/ztlgc/NewShangli/releases/tag/1.2.5+2009?redirect=1',
      ]) {
        expect(
          () => GitHubRelease.fromJson(releaseJson()..['html_url'] = url),
          throwsFormatException,
        );
      }
    });

    test('编码后的 + 标签可以解析', () {
      final json = releaseJson()
        ..['html_url'] =
            'https://github.com/ztlgc/NewShangli/releases/tag/1.2.5%2B2009';
      expect(GitHubRelease.fromJson(json)!.version.label, '1.2.5+2009');
    });

    test('只提取更新内容章节，过滤下载与验证说明', () {
      final release = GitHubRelease.fromJson(releaseJson())!;
      expect(release.updateNotes, contains('修复 **备份恢复** 与 `WebDAV` 校验。'));
      expect(release.updateNotes, contains('支持应用内下载更新。'));
      expect(release.updateNotes, isNot(contains('# 礼记')));
      expect(release.updateNotes, isNot(contains('## 更新内容')));
      expect(release.updateNotes, isNot(contains('安装包')));
      expect(release.updateNotes, isNot(contains('自动化测试通过')));
    });

    test('支持 CRLF、三级更新标题和纯文本回退', () {
      const raw =
          '# 版本\r\n\r\n### 更新内容\r\n- 修复问题\r\n#### 细节\r\n补充说明\r\n\r\n## 下载\r\n- 忽略内容';
      expect(GitHubRelease.extractUpdateNotes(raw), contains('修复问题'));
      expect(GitHubRelease.extractUpdateNotes(raw), contains('补充说明'));
      expect(GitHubRelease.extractUpdateNotes(raw), isNot(contains('忽略内容')));
      expect(GitHubRelease.extractUpdateNotes('修复问题，完善使用体验。'), '修复问题，完善使用体验。');
      expect(GitHubRelease.extractUpdateNotes('## 更新内容\n'), '');
    });

    test('选择 arm64 APK 作为应用内下载附件并拒绝非法下载地址', () {
      final json = releaseJson();
      (json['assets'] as List).insert(0, {
        'name': 'Liji_1.2.5+2009_x86.apk',
        'state': 'uploaded',
        'browser_download_url': 'https://github.com/ztlgc/NewShangli/releases/download/1.2.5+2009/other.apk',
      });
      final release = GitHubRelease.fromJson(json)!;
      expect(release.fileName, 'Liji_1.2.5+2009_arm64.apk');
      expect(
        release.downloadUrl.toString(),
        'https://github.com/ztlgc/NewShangli/releases/download/1.2.5+2009/Liji.apk',
      );
      expect(release.canDownloadInApp, isTrue);

      for (final url in [
        'https://example.com/app.apk',
        'https://github.com/other/NewShangli/releases/download/1/app.apk',
        'https://github.com/ztlgc/NewShangli/releases/download/1/app.apk?x=1',
        'http://github.com/ztlgc/NewShangli/releases/download/1/app.apk',
        'https://github.com/ztlgc/NewShangli/releases/download/1/app.zip',
      ]) {
        expect(GitHubRelease.isApkDownloadUrl(Uri.parse(url)), isFalse);
        final bad = releaseJson();
        (bad['assets'] as List).first['browser_download_url'] = url;
        expect(GitHubRelease.fromJson(bad), isNull, reason: '应拒绝下载地址 $url');
      }
    });
  });

  group('GitHub HTTP 客户端', () {
    late HttpServer server;
    late Uri endpoint;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      endpoint = Uri.parse('http://127.0.0.1:${server.port}/latest');
    });
    tearDown(() async => server.close(force: true));

    test('请求版本接口并正确读取 JSON 和请求头', () async {
      server.listen((request) async {
        expect(
          request.headers.value(HttpHeaders.acceptHeader),
          'application/vnd.github+json',
        );
        expect(
          request.headers.value(HttpHeaders.userAgentHeader),
          'Liji-Update-Checker',
        );
        request.response.write(jsonEncode(releaseJson()));
        await request.response.close();
      });
      final release = await GitHubReleaseSource(endpoint: endpoint).latest();
      expect(release!.version.label, '1.2.5+2009');
    });

    test('无发布时返回空值', () async {
      server.listen((request) async {
        request.response.statusCode = 404;
        await request.response.close();
      });
      expect(await GitHubReleaseSource(endpoint: endpoint).latest(), isNull);
    });

    test('HTTP 403 限流不误报为最新版本', () async {
      server.listen((request) async {
        request.response.statusCode = 403;
        await request.response.close();
      });
      await expectLater(
        GitHubReleaseSource(endpoint: endpoint).latest(),
        throwsA(isA<HttpException>()),
      );
    });

    test('非 JSON 响应报告失败', () async {
      server.listen((request) async {
        request.response.write('<html>offline</html>');
        await request.response.close();
      });
      await expectLater(
        GitHubReleaseSource(endpoint: endpoint).latest(),
        throwsFormatException,
      );
    });

    test('限制响应大小', () async {
      server.listen((request) async {
        request.response.write('x' * (512 * 1024 + 1));
        await request.response.close();
      });
      await expectLater(
        GitHubReleaseSource(endpoint: endpoint).latest(),
        throwsFormatException,
      );
    });

    test('响应头到达后正文卡住也会超时', () async {
      server.listen((request) async {
        request.response.write('{');
        await request.response.flush();
        // Keep the body open until the client times out. No timer is needed.
      });
      await expectLater(
        GitHubReleaseSource(
          endpoint: endpoint,
          timeout: const Duration(milliseconds: 100),
        ).latest(),
        throwsA(isA<TimeoutException>()),
      );
    });
  });
}
