# 事由管理标准接口（Drift 本地实现）

当前“事由管理”的权威数据源是 Drift `reason` 表，通过
`lib/data/local/drift/daos/reasons_dao.dart` 的 `ReasonsDao` 读写。
`lib/ui/app_data.dart` 中的 `AppData`/`ReasonData` 仅为测试兼容层，不再被业务页面写入。

## 数据结构（`reason` 表）

`reason` 表字段约定：

- `reason_id`：UUID 主键
- `name`：事由名称（用户可编辑；长度 1–64）
- `normalized_name`：`trim().toLowerCase()`，唯一索引 `idx_reason_normalized_name`
- `description`：描述（可选，去首尾空白）
- `enabled`：是否启用（仅启用项对账簿/记录选择器可见）
- `created_at / updated_at`：创建/更新时间（毫秒时间戳）

## 读接口

- `ReasonsDao.watchAll()`：实时监听全部事由（按 `updatedAt` 倒序）
- `ReasonsDao.listAll()`：一次读取全部事由
- `ReasonsDao.findById(id)` / `ReasonsDao.findByName(name)`：按 ID 或归一化名称查找

## 写接口

- `ReasonsDao.create(name:, description:, enabled:)`：创建事由（默认启用）
- `ReasonsDao.updateReason(id:, name:, description:)`：更新名称与描述（不改变 `enabled`）
- `ReasonsDao.setEnabled(id:, enabled:)`：启用或停用；停用最后一个启用项会抛出 `StateError`
- `ReasonsDao.deleteById(id)`：删除事由
- `ReasonsDao.ensureNames(names)`：导入/历史补齐时按归一化名称幂等插入，保留已有开关和描述

## 约束与一致性规则

- 名称唯一：数据库唯一索引按 `normalized_name` 去重；界面层在保存前给出同名提示。
- 至少一个启用：停用唯一启用项被拒绝。
- 账簿字段校验：`AccountBook.reasonType` 只能取自已启用事由；导入时通过
  `ensureNames` 补齐事由记录，空/超长历史文本仍保留在原记录中。
- 记录事由同步：修改非默认账簿的事由时，同事务内同步该账簿全部记录（含回收站）。
- 默认初始化：新建数据库预置 12 项常用事由，见 `AppDatabase._createDefaults`。
