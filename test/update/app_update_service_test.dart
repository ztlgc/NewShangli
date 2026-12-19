import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:newshangli/platform/app_update_platform.dart';
import 'package:newshangli/update/app_update_service.dart';
import 'package:newshangli/update/app_version.dart';
import 'package:newshangli/update/github_release.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/update_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('完整版本号', () {
    for (final (older, newer) in [
      ('1.2.5+2008', '1.2.5+2009'),
      ('1.2.5+9', '1.2.5+10'),
      ('1.9.0+2010', '1.10.0+2011'),
      ('1.2.5+2010', '1.2.6+2011'),
      ('1.2.5', '1.2.5+2008'),
    ]) {
      test('$newer 比 $older 新', () {
        expect(AppVersion.parse(newer).compareTo(AppVersion.parse(older)), 1);
        expect(AppVersion.parse(older).compareTo(AppVersion.parse(newer)), -1);
      });
    }

    test('标签前缀规范化，构建号参与相等比较', () {
      final version = AppVersion.parse('v1.2.5+2008');
      expect(version.label, '1.2.5+2008');
      expect(version.compareTo(AppVersion.parse('1.2.5+2008')), 0);
    });

    test('拒绝预发布标签、非数字构建号和不完整版本号', () {
      for (final value in ['1.2', '1.2.5-beta+2009', '1.2.5+abc', '1.2.5+']) {
        expect(() => AppVersion.parse(value), throwsFormatException);
      }
    });

    test('平台返回原始构建号，不使用带 ABI 偏移的 Android versionCode', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(AndroidAppUpdatePlatform.channel, (
            call,
          ) async {
            expect(call.method, 'installedVersion');
            return {'version': '1.2.5', 'build': '2008'};
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(AndroidAppUpdatePlatform.channel, null);
      });
      final version = await const AndroidAppUpdatePlatform().installedVersion();
      expect(version.label, '1.2.5+2008');
      expect(version.build, 2008);
    });
  });

  group('更新服务', () {
    late FakeUpdatePlatform platform;
    late DateTime now;
    late int requests;
    GitHubRelease? release;
    late AppUpdateService service;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      platform = FakeUpdatePlatform();
      now = DateTime(2026, 11, 8, 10);
      requests = 0;
      release = releaseFixture();
      service = AppUpdateService(
        platform: platform,
        fetchLatest: () async {
          requests++;
          return release;
        },
        clock: () => now,
      );
    });

    test('同一主版本构建号增加也提示更新', () async {
      final result = await service.check(manual: true);
      expect(result!.current.label, '1.2.5+2008');
      expect(result.release!.version.label, '1.2.5+2009');
    });

    test('兼容旧标签，同版本、旧构建和旧主版本不提示更新', () async {
      for (final tag in ['1.2.5', '1.2.5+2008', '1.2.5+2007', '1.2.4+3000']) {
        release = releaseFixture(tag);
        expect((await service.check(manual: true))!.release, isNull);
      }
    });

    test('24 小时内跨服务实例限流，手动检查绕过限制', () async {
      expect((await service.check(manual: false))!.release, isNotNull);
      final next = AppUpdateService(
        platform: platform,
        fetchLatest: () async {
          requests++;
          return release;
        },
        clock: () => now,
      );
      expect(await next.check(manual: false), isNull);
      expect(requests, 1);
      expect((await next.check(manual: true))!.release, isNotNull);
      expect(requests, 2);
      now = now.add(const Duration(hours: 24));
      expect((await next.check(manual: false))!.release, isNotNull);
      expect(requests, 3);
    });

    test('忽略只影响该版本的自动提醒，手动检查和后续版本仍可用', () async {
      await service.ignore(release!);
      expect((await service.check(manual: false))!.release, isNull);
      expect((await service.check(manual: true))!.release, isNotNull);
      release = releaseFixture('1.2.5+2010');
      now = now.add(const Duration(hours: 24));
      expect(
        (await service.check(manual: false))!.release!.version.label,
        '1.2.5+2010',
      );
    });

    test('忽略标签的 v 前缀不影响匹配', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppUpdateService.ignoredVersionKey, 'v1.2.5+2009');
      expect((await service.check(manual: false))!.release, isNull);
    });

    test('系统时钟回退后仍可检查，损坏的忽略值不会屏蔽更新', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        AppUpdateService.lastAutomaticCheckKey,
        now.add(const Duration(days: 2)).millisecondsSinceEpoch,
      );
      await prefs.setString(AppUpdateService.ignoredVersionKey, 'broken');
      expect((await service.check(manual: false))!.release, isNotNull);
    });

    test('自动网络失败计入限流，仍可立即手动重试', () async {
      var fail = true;
      final retrying = AppUpdateService(
        platform: platform,
        fetchLatest: () async {
          requests++;
          if (fail) throw TimeoutException('offline');
          return release;
        },
        clock: () => now,
      );
      await expectLater(
        retrying.check(manual: false),
        throwsA(isA<TimeoutException>()),
      );
      expect(await retrying.check(manual: false), isNull);
      fail = false;
      expect((await retrying.check(manual: true))!.release, isNotNull);
      expect(requests, 2);
    });

    test('手动检查不依赖偏好设置，版本读取失败后可重试', () async {
      final independent = AppUpdateService(
        platform: platform,
        preferences: () async => throw StateError('preferences unavailable'),
        fetchLatest: () async => release,
      );
      platform.failVersion = true;
      await expectLater(independent.check(manual: true), throwsStateError);
      platform.failVersion = false;
      expect((await independent.check(manual: true))!.release, isNotNull);
    });

    test('只打开当前仓库的 Release 页面', () async {
      expect(await service.openRelease(release!), isTrue);
      expect(platform.opened, release!.page);
      final unsafe = GitHubRelease(
        version: release!.version,
        notes: '',
        page: Uri.parse('https://example.com/app.apk'),
      );
      await expectLater(
        Future.sync(() => service.openRelease(unsafe)),
        throwsFormatException,
      );
    });
  });

  group('下载任务与 Android 下载通道', () {
    late FakeUpdatePlatform platform;
    late AppUpdateService service;
    late GitHubRelease release;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      platform = FakeUpdatePlatform();
      release = releaseFixture();
      service = AppUpdateService(
        platform: platform,
        fetchLatest: () async => release,
      );
    });

    test('开始下载后持久化任务并恢复，安装透传附件信息', () async {
      final task = await service.startDownload(release);
      expect(task.downloadId, 101);
      expect(task.version.label, '1.2.5+2009');
      expect(task.fileName, 'Liji_1.2.5+2009_arm64.apk');
      expect(task.downloadUrl, release.downloadUrl);
      expect(platform.downloadRequests, [
        (release.downloadUrl!, 'Liji_1.2.5+2009_arm64.apk'),
      ]);

      final restored = await service.restoreDownload();
      expect(restored, isNotNull);
      expect(restored!.downloadId, 101);
      expect(restored.fileName, task.fileName);

      platform.downloadStatusValue = AppDownloadStatus.running;
      platform.bytesDownloaded = 256;
      platform.totalBytes = 1024;
      final state = await service.downloadState(restored);
      expect(state.status, AppDownloadStatus.running);
      expect(state.progress, 0.25);

      platform.installResult = AppInstallResult.permissionRequired;
      expect(
        await service.installDownload(restored),
        AppInstallResult.permissionRequired,
      );
      expect(platform.installRequests, [(101, 'Liji_1.2.5+2009_arm64.apk')]);
    });

    test('下载状态缺失视为失败，取消清理持久化并移除系统任务', () async {
      final task = await service.startDownload(release);
      platform.statusAvailable = false;
      final missing = await service.downloadState(task);
      expect(missing.status, AppDownloadStatus.failed);
      expect(missing.reason, -1);

      expect(await service.cancelDownload(task), true);
      expect(platform.canceledDownloadIds, [101]);
      expect(await service.restoreDownload(), isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt(AppUpdateService.downloadIdKey), isNull);
    });

    test('重试下载取消旧任务并保存新任务', () async {
      final first = await service.startDownload(release);
      platform.nextDownloadId = 202;
      final second = await service.retryDownload(first);
      expect(platform.canceledDownloadIds, [101]);
      expect(second.downloadId, 202);
      expect((await service.restoreDownload())!.downloadId, 202);
    });

    test('拒绝非本仓库下载地址，并清理危险文件名', () async {
      final invalidUrl = GitHubRelease(
        version: release.version,
        notes: '',
        page: release.page,
        downloadUrl: Uri.parse('https://example.com/app.apk'),
        fileName: 'app.apk',
      );
      await expectLater(
        service.startDownload(invalidUrl),
        throwsFormatException,
      );
      expect(platform.downloadRequests, isEmpty);

      final sanitized = await service.startDownload(
        GitHubRelease(
          version: release.version,
          notes: '',
          page: release.page,
          downloadUrl: release.downloadUrl,
          fileName: 'bad:name?.apk',
        ),
      );
      expect(sanitized.fileName, 'bad_name_.apk');
      expect(platform.downloadRequests.single.$2, 'bad_name_.apk');
    });

    test('忽略缺少字段或文件名非法的本地下载任务', () async {
      SharedPreferences.setMockInitialValues({
        AppUpdateService.downloadIdKey: 101,
        AppUpdateService.downloadVersionKey: '1.2.5+2009',
        AppUpdateService.downloadFileNameKey: 'bad/name.apk',
        AppUpdateService.downloadUrlKey: 'https://github.com/ztlgc/NewShangli/releases/download/1.2.5+2009/Liji.apk',
      });
      expect(await service.restoreDownload(), isNull);
    });

    test('Android 通道映射下载与安装参数和状态', () async {
      String? startedUrl;
      String? startedName;
      int? statusId;
      int? canceledId;
      Map<String, Object?>? installArgs;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(AndroidAppUpdatePlatform.channel, (
            call,
          ) async {
            switch (call.method) {
              case 'startDownload':
                final args = Map<String, Object?>.from(call.arguments as Map);
                startedUrl = args['url'] as String?;
                startedName = args['fileName'] as String?;
                return 88;
              case 'downloadStatus':
                statusId = (call.arguments as Map)['downloadId'] as int?;
                return {
                  'status': 'running',
                  'bytesDownloaded': 50,
                  'totalBytes': 100,
                  'reason': 0,
                  'localUri': 'file:///tmp/app.apk',
                };
              case 'cancelDownload':
                canceledId = (call.arguments as Map)['downloadId'] as int?;
                return true;
              case 'installApk':
                installArgs = Map<String, Object?>.from(call.arguments as Map);
                return 'permission_required';
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(AndroidAppUpdatePlatform.channel, null);
      });
      const android = AndroidAppUpdatePlatform();
      final id = await android.startDownload(
        url: Uri.parse(
          'https://github.com/ztlgc/NewShangli/releases/download/1.2.5+2009/Liji.apk',
        ),
        fileName: 'Liji.apk',
      );
      expect(id, 88);
      expect(startedUrl, startsWith('https://github.com/ztlgc/NewShangli/'));
      expect(startedName, 'Liji.apk');

      final state = await android.downloadStatus(88);
      expect(statusId, 88);
      expect(state!.status, AppDownloadStatus.running);
      expect(state.bytesDownloaded, 50);
      expect(state.totalBytes, 100);
      expect(state.progress, 0.5);
      expect(state.localUri, 'file:///tmp/app.apk');

      expect(await android.cancelDownload(88), true);
      expect(canceledId, 88);
      expect(
        await android.installApk(downloadId: 88, fileName: 'Liji.apk'),
        AppInstallResult.permissionRequired,
      );
      expect(installArgs, {'downloadId': 88, 'fileName': 'Liji.apk'});
    });
  });
}
