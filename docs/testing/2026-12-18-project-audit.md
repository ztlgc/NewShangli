# 礼记项目逐项审计与整改记录

日期：2026-12-18。基线：`1.2.5+2009`（master，提交 `6b1fc7a`）。
环境：Windows 11、本地 `toolchain/flutter`（Flutter 3.47.5 / Dart 3.13.4）、离线包缓存。

## 审计范围与方法

- 以 `README.md`、`DESIGN_SPEC.md`、`docs/HARMONYOS_MIGRATION_READINESS.md` 与最新发布说明作为功能与数据契约，核对实现、配置、依赖和文档。
- 逐项检查：`lib/`（数据层、统计、导入、导出、备份恢复、WebDAV、编辑保护、媒体、平台、UI 页面）、`android/` 构建与清单、`pubspec.yaml`、`test/` 与 `docs/`。
- 基线验证：`flutter test --no-pub --concurrency=2` 为 **448 通过、1 跳过**；`dart analyze lib test` 为 0 error、0 warning、36 条既有 info。
- 仅使用本地工具链、内存/临时目录和测试数据；未读写真实用户数据库，未连接真实 WebDAV 或 Android 设备。

## 发现与修复清单

| 编号 | 区域 | 发现的问题 | 修复与验证 |
| --- | --- | --- | --- |
| A01 | 统计页状态 | 数据库实例被替换（恢复/重开）后，页签和月份保存在 `_StatsPageBodyState`，而新 `StatsViewModel` 重置为本月；两者范围不一致时 `hasData` 永远为假，页面无限转圈。 | `StatsPage` 以 `ObjectKey(_boundDatabase)` 重建子页面状态，使页签与重建后的 VM 默认周期一致；新增数据库替换回归测试。 |
| A02 | WebDAV 配置 | `parseAndNormalizeWebDavBaseUrl` 用字符串拼接 `host`，IPv6 地址缺少方括号且认证信息未经 Uri 编码，生成无效地址。 | 改用 `Uri(...)` 构造保留 scheme/userInfo/host/port，丢弃 query/fragment；新增 IPv6 + 认证信息 + 端口测试。 |
| A03 | 恢复包解析 | manifest 的 `dbFile` 直接强制转换、`mediaIncluded` 非布尔值被静默当作 `false`、`dbSizeBytes` 不校验；UTF-8/JSON 解析异常未统一为 `DataRestoreException`。 | 严格校验 manifest 字段类型、数据库归档路径、数据库字节大小和媒体标记，统一抛出明确的 `DataRestoreException`；新增错误 manifest 拒绝测试。 |
| A04 | 恢复保护目录 | 每次恢复都会在 `backups/restore_guard` 留下包含旧数据库与媒体的保护副本（成功和失败均不清理），长期占用空间并保留敏感旧数据。 | 仅在不存在未完成恢复日志时删除本次保护副本；日志仍在（需要回退）时保留。新增成功恢复后保护目录为空、非法 ZIP 后保护目录为空的测试。 |
| A05 | 备份历史 | 历史 JSON 中单条记录字段类型损坏会让整个 `_decodeHistory` 回退为空，清空全部可读历史。 | 按条跳过损坏记录并保留其余历史；新增混合损坏条目测试。 |
| A06 | 导入任务创建 | `createJob` 先复制源文件并创建日志，再校验媒体 ZIP；后置步骤失败会留下无主复制文件/日志。 | 先校验媒体 ZIP，跟踪本次新建的源文件、媒体 ZIP 和日志，任一步失败时清理；新增缺失媒体 ZIP 后无残留测试。 |
| A07 | 编辑保护 | `requireEditProtectionPassword` 未捕获配置读取与校验异常；`SharedPreferences` 异常会直接冒出到页面回调，操作无反馈。 | 捕获读取/校验异常并明确提示后拒绝操作，保留可选服务注入便于测试；新增读取失败回归测试。 |
| A08 | 表单校验 | 账簿名称、事由名称、关系类型名称缺少与数据库约束一致的长度校验，超长输入只能在写库时抛出原始 SQLite 约束错误。 | 增加 32/64/64 字符长度校验与友好提示；分别新增页面回归测试。 |
| A09 | 软删除账簿 | `AccountBooksDao.watchAll` 与记录录入的账簿选择器未过滤 `deleted_at`，恢复/导入数据中的软删除账簿会出现在管理与选择列表。 | 两处查询过滤 `deletedAt.isNull()`；既有页面测试回归通过。 |
| A10 | 媒体生命周期 | 彻底删除回收站记录/联系人、删除账簿附件、移除记录附件、替换头像及取消编辑时，已落盘媒体不会被清理，或失败时残留无引用文件（既有整改记录第 5 项缺口）。 | 新增 `MediaCleanupService`：业务提交后按账簿、记录、联系人的当前引用集合判断，只删除无引用且在应用 `media/` 内的文件，尽力而为不抛错。接入记录新增/编辑、联系人编辑/头像、记录详情、账簿详情/编辑和回收站彻底删除；新增引用保护与共享路径测试。 |
| A11 | Android 系统备份 | 清单未关闭 Android 自动备份，应用设置（WebDAV 密码、编辑保护盐/哈希、备份历史等）可能随系统备份离开设备。 | 设置 `android:allowBackup="false"` 与 `android:fullBackupContent="false"`，与项目“仅本地保存”的定位一致；保留 `usesCleartextTraffic` 以兼容用户配置的 HTTP WebDAV。 |
| A12 | 死代码与依赖 | 统计层仍保留已不用的 sqflite 第二数据库（`stats_db.dart`、`ensureSynced`、缓存）；`pubspec` 中 `sqflite`、`csv`、`cupertino_icons` 无任何引用；根目录 `debug-relation-type-conflict.md` 描述已移除的 Supabase 同步；部分接口/迁移文档仍称 `AppData` 为权威数据源；`.kotlin/` 构建产物未忽略。 | 删除 `stats_db.dart` 与 `StatsRepository` 中的数据库/缓存逻辑，改为直接基于 Drift 记录计算；移除 3 个无用 Dart 依赖并离线刷新 `pubspec.lock`；删除过期调试记录，更新 `REASON_INTERFACE.md`、`DRIFT_MIGRATION_PLAN.md`、`docs/REMEDIATION.md` 历史说明及 UI 技能文档中的过期路径；`.gitignore` 增加 `.kotlin/`（在此基础上保留了原有的本地 `/toolchain/` 忽略）。Android `com.google.android.play:core` 虽未被业务代码直接调用，但 Flutter 嵌入层在 Release R8 阶段引用其 splitcompat/splitinstall 类，移除会导致构建失败，已保留并作为构建回归说明。 |

## 仍存在的边界与待产品确认项

1. `lib/ui/app_data.dart` 仍保留约 1,500 行内存态兼容/测试类型（生产页面已不写入），后续可继续收敛移除。
2. Android `applicationId` 仍为 `com.example.newshangli`，Release 仍复用调试签名；修改会影响已有安装包的覆盖升级与检查更新，需项目所有者确定正式包名与签名方案后另行发布。
3. 记录/联系人姓名 UI 校验为 2–20 字符，而数据库约束允许 1–32；导入允许写入 1 字符或 21–32 字符联系人，之后在联系人编辑页保存前需先改短/补齐。该差异属于产品规则，未在本轮擅自统一。
4. 编辑保护密码为本地单轮 SHA-256，仅用于本地防误改，不等同于设备级加密；如需更强防护应迁移到慢哈希（PBKDF2/Argon2），并保留旧配置兼容。
5. 自动备份后台调度仍未实现（设置页保持禁用说明）；大备份/导出仍为内存 ZIP；旧版本遗留的保护目录与孤儿媒体不会被本轮自动扫描清理。
6. Android 真机、进程强杀/断电、真实 WebDAV 服务及大文件场景仍需设备验收，不能以自动化测试代替。

## 验证结果

- `dart analyze lib test`：退出码 0，**0 error、0 warning**，35 条既有风格/弃用 info（较基线 36 条减少 1 条）。
- `flutter test --no-pub --concurrency=2 --reporter compact`：退出码 0，**460 通过、1 跳过**（文档截图测试按配置跳过）；较基线新增 12 项回归测试。
- 修正后重新运行改动相关的格式化与针对性测试：通过。
- Android 构建验证：`flutter build apk --split-per-abi --target-platform android-arm64 --release` 构建成功，产物 `app-arm64-v8a-release.apk` 为 27,009,972 字节；aapt 确认 versionName `1.2.5`、versionCode `4010`、minSdk 24、targetSdk 36、`native-code: arm64-v8a`；`apksigner` v2 校验与签名证书一致，`zipalign -c -P 16` 通过；合并清单确认 `allowBackup=false`、`fullBackupContent=false`。构建中发现移除 Play Core 会导致 Release R8 缺少 Flutter 嵌入层引用类，已恢复该依赖后重试成功。
- 未执行真机安装、真实 WebDAV 联调或断电恢复验收。
