import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:newshangli/ui/app_theme.dart';
import 'package:newshangli/ui/update_notes_view.dart';

void main() {
  test('行内 Markdown 解析加粗、代码和链接，不保留原始标记', () {
    final spans = parseUpdateInlineMarkdown(
      '修复 **备份恢复** 与 `WebDAV` 校验，[详情](https://example.com)',
      style: const TextStyle(fontSize: 14),
      codeBackground: const Color(0xFFEEEEEE),
      codeForeground: const Color(0xFF111111),
      linkColor: const Color(0xFF3333CC),
    );
    final plain = spans.map((span) => (span as TextSpan).text ?? '').join();
    expect(plain, '修复 备份恢复 与 WebDAV 校验，详情');
    expect(plain, isNot(contains('**')));
    expect(plain, isNot(contains('`')));
    expect(
      spans.any(
        (span) => span is TextSpan && span.style?.fontWeight == FontWeight.w700,
      ),
      isTrue,
    );
    expect(
      spans.any(
        (span) => span is TextSpan && span.style?.fontFamily == 'monospace',
      ),
      isTrue,
    );
    expect(
      spans.any(
        (span) =>
            span is TextSpan &&
            span.style?.decoration == TextDecoration.underline,
      ),
      isTrue,
    );
  });

  testWidgets('更新说明渲染标题、列表和代码块', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: const Scaffold(
          body: AppUpdateNotesView(
            markdown: '## 修复\n\n- **备份** 校验\n- 支持 `WebDAV`\n\n```\ncode\n```',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('修复', findRichText: true), findsWidgets);
    expect(find.textContaining('备份 校验', findRichText: true), findsOneWidget);
    expect(
      find.textContaining('支持 WebDAV', findRichText: true),
      findsOneWidget,
    );
    expect(find.textContaining('code', findRichText: true), findsOneWidget);
    expect(find.textContaining('##', findRichText: true), findsNothing);
    expect(find.textContaining('**', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
