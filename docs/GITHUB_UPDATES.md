# GitHub Release 检查更新

## 使用方式

- 当前 Android 实现支持读取安装版本、浏览器打开 Release 页面、应用内下载、后台下载和调起系统安装。启动后异步读取版本并检查更新，不阻塞数据库初始化或首页。
- 更新源固定为 `https://api.github.com/repos/ztlgc/NewShangli/releases/latest`，无需登录或内置 GitHub Token。
- 每 24 小时最多自动检查一次，失败也计入间隔。断网、超时、限流等自动检查失败保持安静；「设置 → 检查更新」可立即重试，不受间隔或忽略设置限制。
- 草稿、预发布和没有已上传 APK 附件的 Release 不提示更新。附件只接受本仓库 `https://github.com/ztlgc/NewShangli/releases/download/....apk` 地址，并优先选择名称包含 `arm64` 的 APK。
- 发现更新后显示当前完整版本、最新完整版本和渲染后的「更新内容」章节：只提取 `## 更新内容` / `更新说明` 等章节（没有章节时回退正文），过滤下载、验证等后续章节；支持标题、列表、加粗、行内代码、链接和代码块的轻量 Markdown 渲染，内容在弹窗内独立滚动。
- 支持「立即更新」「后台下载」「稍后」「忽略此版本」；没有应用内下载附件的历史发布回退为「前往下载」浏览器页面。
- 应用内下载通过 Android `DownloadManager` 保存到应用专属外部 `Download/` 目录，并显示系统下载通知；应用在后台或进程被系统回收后下载仍可继续。下载任务（ID、版本、文件名、地址）保存在偏好设置中，重启后恢复进度/完成提示。
- 应用内进度弹窗显示百分比、已下载/总大小，可「后台下载」关闭弹窗后继续、或「取消下载」；失败可重试。后台下载进行中时设置页「检查更新」显示下载进度，完成后显示「更新已下载，点击安装」；后台完成或回到前台时弹出「更新下载完成」安装提示。
- 自动检查结果返回时若正在其他页面或应用已切入后台，等回到主页和前台后再提示。请求和弹窗共用操作锁，避免重复点击产生多个弹窗。
- 安装通过 `FileProvider` 将应用专属下载目录中的 APK 以只读 URI 交给系统安装器；Android 8.0 及以上首次需在系统设置中允许「安装未知应用」，应用会跳转授权页，返回后再次点击安装。系统安装界面仍需用户确认，不做静默安装。

## 版本约定

项目版本采用 `主版本.次版本.修订号+构建号`，例如 `1.2.5+2008`。

| 当前版本 | 发布标签 | 是否提醒 |
| --- | --- | --- |
| `1.2.5+2008` | `1.2.5+2009` | 是 |
| `1.2.5+2008` | `v1.2.5+2009` | 是，显示时移除 v 前缀 |
| `1.2.5+2008` | `1.2.5+2008` | 否 |
| `1.2.5+2008` | `1.2.5` | 否，旧标签的构建号按 0 比较 |
| `1.2.5+2008` | `1.2.6+2010` | 是 |
| `1.2.5+2008` | `1.2.4+2010` | 否 |

比较依次检查前三段，再比较数值构建号；本项目明确让 `+` 后的数字参与更新排序，区别于标准 SemVer 对 build metadata 的处理。忽略设置按规范化后的完整版本保存，只屏蔽这一版本的自动提醒。

## 发布新版本

1. 小修复只递增 `pubspec.yaml` 的构建号，例如 `version: 1.2.5+2009`；较明显的功能变化再调整前三段。构建号在所有正式发布之间持续递增。
2. 构建 APK。正常构建会从 `pubspec.yaml` 取版本，使用 `--build-name` / `--build-number` 覆盖时，Release 标签必须与最终构建值一致。
3. GitHub Release 的 tag 使用完整版本，例如 `1.2.5+2009`，标题也建议使用完整版本。上传对应 APK 和既有的校验文件，填写更新说明，再发布正式版。
4. 将该 Release 明确标记为 **Latest**。GitHub 和通用 SemVer 工具可能不使用 `+` 后的构建号排序，客户端使用 GitHub 的 Latest 正式版接口，不自行扫描所有历史 Release。
5. 保持包名及签名证书连续。Android 安装包的 versionCode 必须比上次发布高；同一架构沿用现有构建方式和持续递增的构建号。
6. 在旧版手机上手动检查，确认完整版本号、更新说明和下载链接，再验证覆盖安装及本地数据保留。

现有旧安装包没有更新功能，无法通过新功能自行获取首次升级；需要用户先手动安装包含此功能的版本。

## Android 构建号

Flutter 的 `--split-per-abi` 会对 APK versionCode 增加 ABI 偏移。例如现有 ARM64 包的 versionCode 为 `4008`，原始 Flutter 构建号为 `2008`。不能把 `4008` 与 Release 标签中的 `+2009` 直接比较。

Gradle 将原始 `flutter.versionName` 和 `flutter.versionCode` 写入应用资源，由 `liji/app_update` 平台接口读取，界面因此显示 `1.2.5+2008`，同时兼容构建参数覆盖。Android 系统仍使用原有 versionCode 进行安装判断，不改变已有安装包的版本编码方式。

## 代码与验证入口

- `lib/update/app_version.dart`：完整版本解析及数值比较。
- `lib/update/github_release.dart`：正式版和 APK 附件筛选、下载地址校验、更新内容章节提取、固定仓库地址校验、HTTP 请求。总请求超时 15 秒，响应正文最大 512 KiB。
- `lib/update/app_update_service.dart`：版本读取缓存、自动检查间隔、忽略设置、手动检查、下载任务持久化/恢复/取消/重试与安装调用。
- `lib/platform/app_update_platform.dart`、`android/app/src/main/kotlin/com/example/newshangli/MainActivity.kt`：Android 版本读取、浏览器跳转、`DownloadManager` 下载/进度/取消、权限检查与 `FileProvider` 安装。
- `lib/ui/update_notes_view.dart`：更新内容轻量 Markdown 解析与渲染。
- `lib/ui/app_update_host.dart`、`lib/ui/pages/settings_home_page.dart`：启动检查、操作锁、延后提示、更新/后台下载/安装弹窗、进度恢复与失败反馈。
- `test/update/`、`test/ui/app_update_test.dart`、`test/ui/update_notes_view_test.dart`：版本、网络、附件筛选、章节提取、Markdown 渲染、下载/后台/恢复/安装与界面回归测试。

## 本次验证（2026-11-08）

- 更新专项 37 项测试通过，覆盖版本比较、真实回环 HTTP、超时、限流、忽略设置和弹窗交互。
- 完整回归使用 `flutter test --no-pub --concurrency=2`：448 项通过，1 项文档截图测试按配置跳过。首次与 Release 构建并行运行时，2 项既有 WebDAV 测试超时；构建结束后完整重跑通过。
- 全项目静态分析无错误、无警告，保留 36 条既有提示。
- Android ARM64 Release 编译通过，APK v2 签名校验通过，最低系统 API 24，包名及联网权限符合现有配置。
- APK 实际资源为版本名 `1.2.5`、原始构建号 `2008`；安装元数据 versionCode 仍为 `4008`，用于显示和更新比较的完整版本为 `1.2.5+2008`。
- 已确认线上 Latest 接口返回旧正式版标签 `1.2.5` 及已上传 APK，旧标签兼容场景纳入测试。本次未修改线上 Release。

自动化测试不替代 Android 真机浏览器跳转和覆盖安装验收；本次未进行真机安装。

## 本次验证（2026-12-19）

- 更新内容改为只提取「更新内容」章节并渲染轻量 Markdown（标题、列表、加粗、行内代码、链接、代码块），不再显示原始标记与下载/验证长文本；保留空章节与无章节回退。
- 应用内下载、后台下载、取消/重试、重启恢复、完成安装提示、未知来源授权与安装文件缺失均有回归覆盖。
- 完整回归 `flutter test --no-pub --concurrency=2`：476 项通过、1 项文档截图测试按配置跳过。
- `dart analyze lib test`：0 error、0 warning，保留 36 条既有 info。
- Android ARM64 Release 编译通过；APK 元数据确认 versionName `1.2.5`、versionCode `4012`、`native-code: arm64-v8a`、minSdk 24、targetSdk 36；v2 签名与 `zipalign -P 16` 校验通过；合并清单确认 `REQUEST_INSTALL_PACKAGES`、`FileProvider`（`com.example.newshangli.fileprovider`）、`allowBackup=false` 与 `fullBackupContent=false`。
- 本轮未发布新版本，也未在 Android 真机上验收系统下载通知、未知来源授权与覆盖安装；真机系统安装界面仍需人工确认。

## 1.2.5+2013 发布验证（2026-12-19）

- 设置页面及子页面 UI 梳理完成：统一返回按钮、分组标题、空态与危险操作样式，补齐无障碍标签与触控区域，修复编辑保护密码弹窗校验、数据备份状态文案、导入目标账簿展示与暗色模式配色等问题。
- 完整回归 `flutter test`：476 项通过、1 项文档截图测试按配置跳过。
- `dart analyze lib test`：无 error、无 warning，保留 36 条既有 info。
- Android ARM64 Release 编译通过；APK 元数据确认 versionName `1.2.5`、versionCode `4013`、`native-code: arm64-v8a`、minSdk 24、targetSdk 36；v2 签名与 `zipalign -P 16` 校验通过；合并清单确认 `REQUEST_INSTALL_PACKAGES`、`FileProvider`（`com.example.newshangli.fileprovider`）、`allowBackup=false` 与 `fullBackupContent=false`。
- 本轮未在 Android 真机上验收安装、升级覆盖与触控体验；真机验收仍需人工确认。
