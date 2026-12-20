import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picora/app/filename_template.dart';
import 'package:picora/app/filename_template_sheet.dart';
import 'package:picora/app/hero_theme.dart';

void main() {
  test(
    'custom filename renders nested object paths and rejects traversal',
    () async {
      final root = await Directory.systemTemp.createTemp('picora-path-test-');
      addTearDown(() => root.delete(recursive: true));
      final file = await File(
        '${root.path}/photo.original.jpg',
      ).writeAsString('abc');

      const template = '{year}/{date}/{md5-16}';
      expect(validateFilenameTemplate(template), isNull);
      expect(
        await renderFilenameTemplate(
          file,
          template,
          now: DateTime(2026, 10, 6, 8, 9, 10, 12),
        ),
        '2026/2026-10-06/900150983cd24fb0.jpg',
      );

      for (final invalid in [
        '/{year}/{filename}',
        '{year}/{filename}/',
        '{year}//{filename}',
        '{year}/../{filename}',
        '{year}/./{filename}',
        r'{year}\{filename}',
      ]) {
        expect(validateFilenameTemplate(invalid), isNotNull, reason: invalid);
      }
      expect(validateRenderedFilename('../escape.jpg'), isNotNull);
      expect(validateRenderedFilename('a/b.jpg'), isNull);
      expect(flattenFilenamePath('2026/10/a.jpg'), '2026_10_a.jpg');
      expect(filenameBasename('2026/10/a.jpg'), 'a.jpg');
    },
  );

  testWidgets('save button stays visible while the filename options scroll', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 520);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: heroTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => heroSheet<String>(
                  context,
                  const FilenameTemplateSheet(initial: '{year}/{date}'),
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    final save = find.byKey(const ValueKey('filename-template-save'));
    expect(save, findsOneWidget);
    final before = tester.getRect(save);
    expect(before.bottom, lessThanOrEqualTo(520));

    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(0, -360),
    );
    await tester.pumpAndSettle();
    final after = tester.getRect(save);
    expect(after, before);
    expect(tester.takeException(), isNull);
  });
}
