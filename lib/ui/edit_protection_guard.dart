import 'package:flutter/material.dart';

import '../security/edit_protection.dart';
import 'app_dialog.dart';
import 'app_notifier.dart';
import 'app_notification_tokens.dart';

import 'app_icons.dart';

/// 触发编辑保护密码校验流程：
/// 1. 读取本地配置，未开启则直接放行
/// 2. 弹出统一 [AppDialog.showInput] 密码输入框
/// 3. 校验失败时通过 [AppNotifier] 触发统一 Toast
///
/// 业务侧统一通过本入口调用，未来新增敏感操作时无需重复实现弹窗。
Future<bool> requireEditProtectionPassword(
  BuildContext context, {
  required String title,
  EditProtectionService? service,
}) async {
  final protection = service ?? EditProtectionService();
  final EditProtectionConfig config;
  try {
    config = await protection.load();
  } catch (_) {
    if (context.mounted) {
      AppNotifier.error(context, '编辑保护配置读取失败，请稍后重试');
    }
    return false;
  }
  if (!config.enabled) return true;
  if (!context.mounted) return false;
  // 开启但缺少密码凭据属于损坏状态：任何输入都无法通过验证，直接拒绝并提示，
  // 避免弹出永远无法通过的密码框。恢复入口在设置页（关闭保护）。
  if (!config.hasPassword) {
    AppNotifier.error(context, '编辑保护配置异常，请到设置页处理');
    return false;
  }

  final result = await AppDialog.showInput(
    context,
    title: title,
    message: '验证后继续操作',
    confirmLabel: '确认',
    cancelLabel: '取消',
    tone: AppNotificationTone.info,
    icon: AppIcons.lock,
    fields: const [
      AppDialogField(
        id: 'password',
        label: '编辑密码',
        hint: '请输入编辑密码',
        obscureText: true,
      ),
    ],
  );

  final password = result?['password']?.trim() ?? '';
  if (password.isEmpty) return false;

  try {
    final ok = await protection.verifyPassword(password);
    if (!ok && context.mounted) {
      AppNotifier.error(context, '密码错误');
    }
    return ok;
  } catch (_) {
    if (context.mounted) {
      AppNotifier.error(context, '编辑保护校验失败，请稍后重试');
    }
    return false;
  }
}
