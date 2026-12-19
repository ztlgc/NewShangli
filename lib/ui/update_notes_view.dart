import 'package:flutter/material.dart';

import 'app_tokens.dart';

/// 渲染 Release 更新内容中的轻量 Markdown（标题、列表、加粗、行内代码、链接）。
///
/// 发布说明由受控仓库维护，但仍按纯文本解析，不解释 HTML 或执行脚本。
class AppUpdateNotesView extends StatelessWidget {
  const AppUpdateNotesView({
    super.key,
    required this.markdown,
    this.maxHeight = 260,
  });

  final String markdown;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final blocks = buildUpdateMarkdownBlocks(
      markdown,
      bodyStyle: AppTypography.base(
        fontSize: AppTypography.fs14,
        fontWeight: AppTypography.regular,
        color: colors.textSecondary,
        height: 1.5,
      ),
      headingStyle: AppTypography.base(
        fontSize: AppTypography.fs14,
        fontWeight: AppTypography.semibold,
        color: colors.textPrimary,
        height: 1.4,
      ),
      codeBackground: colors.surfaceSubtle,
      codeForeground: colors.textPrimary,
      linkColor: AppColors.indigo600,
      bulletColor: colors.textTertiary,
    );
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: blocks,
        ),
      ),
    );
  }
}

/// 解析并生成更新说明块，供弹窗和测试复用。
List<Widget> buildUpdateMarkdownBlocks(
  String markdown, {
  required TextStyle bodyStyle,
  required TextStyle headingStyle,
  required Color codeBackground,
  required Color codeForeground,
  required Color linkColor,
  required Color bulletColor,
}) {
  final normalized = markdown
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .trim();
  if (normalized.isEmpty) {
    return const <Widget>[];
  }
  final lines = normalized.split('\n');
  final blocks = <Widget>[];
  var index = 0;

  List<InlineSpan> inline(String text, TextStyle style) =>
      parseUpdateInlineMarkdown(
        text,
        style: style,
        codeBackground: codeBackground,
        codeForeground: codeForeground,
        linkColor: linkColor,
      );

  void addGap() {
    if (blocks.isNotEmpty) blocks.add(const SizedBox(height: 8));
  }

  while (index < lines.length) {
    final line = lines[index];
    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      index++;
      continue;
    }

    // 代码块
    if (trimmed.startsWith('```')) {
      index++;
      final codeLines = <String>[];
      while (index < lines.length && !lines[index].trim().startsWith('```')) {
        codeLines.add(lines[index]);
        index++;
      }
      if (index < lines.length) index++;
      addGap();
      blocks.add(
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: codeBackground,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            codeLines.join('\n'),
            style: bodyStyle.copyWith(
              fontFamily: 'monospace',
              fontSize: (bodyStyle.fontSize ?? 14) - 1,
              color: codeForeground,
              height: 1.45,
            ),
          ),
        ),
      );
      continue;
    }

    // 标题
    final heading = RegExp(r'^(#{1,6})\s+(.+?)\s*#*\s*$').firstMatch(trimmed);
    if (heading != null) {
      final level = heading[1]!.length;
      addGap();
      blocks.add(
        Text.rich(
          TextSpan(
            style: headingStyle.copyWith(
              fontSize: level <= 2
                  ? (headingStyle.fontSize ?? 14)
                  : (bodyStyle.fontSize ?? 14),
            ),
            children: inline(heading[2]!, headingStyle),
          ),
        ),
      );
      index++;
      continue;
    }

    // 无序或有序列表
    final bullet = RegExp(r'^\s*[-*+]\s+(.+)$').firstMatch(line);
    final numbered = RegExp(r'^\s*(\d+)[.)]\s+(.+)$').firstMatch(line);
    if (bullet != null || numbered != null) {
      addGap();
      final items = <Widget>[];
      while (index < lines.length) {
        final currentBullet = RegExp(r'^\s*[-*+]\s+(.+)$')
            .firstMatch(lines[index]);
        final currentNumbered = RegExp(r'^\s*(\d+)[.)]\s+(.+)$')
            .firstMatch(lines[index]);
        if (currentBullet == null && currentNumbered == null) break;
        final marker = currentNumbered != null ? '${currentNumbered[1]}.' : '•';
        final text = currentNumbered != null
            ? currentNumbered[2]!
            : currentBullet![1]!;
        items.add(
          Padding(
            padding: EdgeInsets.only(bottom: items.isEmpty ? 0 : 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 18,
                  child: Text(
                    marker,
                    style: bodyStyle.copyWith(color: bulletColor),
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      style: bodyStyle,
                      children: inline(text, bodyStyle),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        index++;
      }
      blocks.add(
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: items,
        ),
      );
      continue;
    }

    // 段落（连续非空且不是特殊块的行）
    final paragraph = <String>[trimmed];
    index++;
    while (index < lines.length) {
      final next = lines[index].trim();
      if (next.isEmpty ||
          next.startsWith('```') ||
          RegExp(r'^#{1,6}\s+').hasMatch(next) ||
          RegExp(r'^\s*[-*+]\s+').hasMatch(lines[index]) ||
          RegExp(r'^\s*\d+[.)]\s+').hasMatch(lines[index])) {
        break;
      }
      paragraph.add(next);
      index++;
    }
    addGap();
    final text = paragraph.join('\n');
    blocks.add(
      Text.rich(TextSpan(style: bodyStyle, children: inline(text, bodyStyle))),
    );
  }
  return blocks;
}

/// 解析行内 Markdown：`**加粗**`、`` `代码` ``、`[文字](链接)`。
List<InlineSpan> parseUpdateInlineMarkdown(
  String text, {
  required TextStyle style,
  required Color codeBackground,
  required Color codeForeground,
  required Color linkColor,
}) {
  final spans = <InlineSpan>[];
  final buffer = StringBuffer();
  void flush() {
    if (buffer.isEmpty) return;
    spans.add(TextSpan(text: buffer.toString(), style: style));
    buffer.clear();
  }

  var i = 0;
  while (i < text.length) {
    if (text.startsWith('**', i)) {
      final end = text.indexOf('**', i + 2);
      if (end > i + 2) {
        flush();
        final inner = text.substring(i + 2, end);
        spans.addAll(
          parseUpdateInlineMarkdown(
            inner,
            style: style.copyWith(fontWeight: FontWeight.w700),
            codeBackground: codeBackground,
            codeForeground: codeForeground,
            linkColor: linkColor,
          ),
        );
        i = end + 2;
        continue;
      }
    }
    if (text[i] == '`') {
      final end = text.indexOf('`', i + 1);
      if (end > i + 1) {
        flush();
        spans.add(
          TextSpan(
            text: text.substring(i + 1, end),
            style: style.copyWith(
              fontFamily: 'monospace',
              fontSize: (style.fontSize ?? 14) - 1,
              color: codeForeground,
              backgroundColor: codeBackground,
            ),
          ),
        );
        i = end + 1;
        continue;
      }
    }
    if (text[i] == '[') {
      final match = RegExp(r'^\[([^\]]+)\]\(([^)]+)\)')
          .firstMatch(text.substring(i));
      if (match != null) {
        flush();
        spans.add(
          TextSpan(
            text: match[1],
            style: style.copyWith(
              color: linkColor,
              decoration: TextDecoration.underline,
            ),
          ),
        );
        i += match[0]!.length;
        continue;
      }
    }
    buffer.write(text[i]);
    i++;
  }
  flush();
  return spans;
}
