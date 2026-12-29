import 'package:belog/core/design/components/no_wave_button.dart';
import 'package:belog/core/design/components/no_wave_end_mark.dart';
import 'package:belog/core/design/components/no_wave_reading_progress.dart';
import 'package:belog/core/design/design_tokens.dart';
import 'package:belog/core/theme/theme.dart';
import 'package:belog/features/blog/presentation/widgets/markdown_body.dart';
import 'package:belog/features/local_library/presentation/local_article_reader_view.dart';
import 'package:belog/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _wrapReader(
  Widget child, {
  double textScale = 1.0,
  Brightness brightness = Brightness.light,
}) {
  return MaterialApp(
    theme: brightness == Brightness.light
        ? AppTheme.lightThemeMode
        : AppTheme.darkThemeMode,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('en'),
    builder: (context, inner) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(textScale)),
      child: inner ?? const SizedBox.shrink(),
    ),
    home: Scaffold(body: child),
  );
}

void main() {
  group('LocalArticleReaderView', () {
    testWidgets(
      'wraps content in NoWaveReadingProgress and renders title, metadata, and end mark',
      (tester) async {
        final saved = DateTime(2026, 12, 28, 9, 5);
        await tester.pumpWidget(
          _wrapReader(
            LocalArticleReaderView(
              title: 'Letters from the Pier',
              body:
                  'The ferries stopped running before dawn.\n\nOnly gulls remained.',
              lastSavedAt: saved,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(NoWaveReadingProgress), findsOneWidget);
        expect(find.text('Letters from the Pier'), findsOneWidget);
        expect(find.byType(NoWaveEndMark), findsOneWidget);
        expect(find.textContaining('09:05'), findsOneWidget);
      },
    );

    testWidgets(
      'steps reading body font size across all NoWaveTypeScale.readerBodySizes bounds',
      (tester) async {
        final recorded = <int>[];
        await tester.pumpWidget(
          _wrapReader(
            LocalArticleReaderView(
              title: 'Typography Study',
              body: 'A paragraph to verify serif reading scale adjustments.',
              onTextSizeIndexChanged: recorded.add,
            ),
          ),
        );
        await tester.pumpAndSettle();

        double currentFontSize() {
          final body = tester.widget<MarkdownBody>(find.byType(MarkdownBody));
          return body.bodyStyle!.fontSize!;
        }

        // Starts at Default (index 1 -> 18pt).
        expect(currentFontSize(), NoWaveTypeScale.readerBodySizes[1]);
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('local-reader-text-size-label')),
              )
              .data,
          'Default',
        );

        final incFinder = find.byKey(
          const ValueKey('local-reader-text-size-increase'),
        );
        final decFinder = find.byKey(
          const ValueKey('local-reader-text-size-decrease'),
        );

        // Increase 3 times: 1 -> 2 -> 3 -> 4 (Largest, 24pt).
        await tester.tap(incFinder);
        await tester.pumpAndSettle();
        expect(currentFontSize(), NoWaveTypeScale.readerBodySizes[2]);

        await tester.tap(incFinder);
        await tester.pumpAndSettle();
        expect(currentFontSize(), NoWaveTypeScale.readerBodySizes[3]);

        await tester.tap(incFinder);
        await tester.pumpAndSettle();
        expect(currentFontSize(), NoWaveTypeScale.readerBodySizes[4]);
        expect(tester.widget<IconButton>(incFinder).onPressed, isNull);

        // Decrease 4 times down to 0 (Small, 16pt).
        for (var i = 3; i >= 0; i--) {
          await tester.tap(decFinder);
          await tester.pumpAndSettle();
          expect(currentFontSize(), NoWaveTypeScale.readerBodySizes[i]);
        }
        expect(tester.widget<IconButton>(decFinder).onPressed, isNull);
        expect(recorded, [2, 3, 4, 3, 2, 1, 0]);
      },
    );

    testWidgets('renders untitled fallback and empty-body recovery button', (
      tester,
    ) async {
      var returnedToWriting = false;
      await tester.pumpWidget(
        _wrapReader(
          LocalArticleReaderView(
            title: '   ',
            body: '   ',
            onBackToWriting: () => returnedToWriting = true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Untitled'), findsOneWidget);
      expect(find.byType(NoWaveEndMark), findsNothing);
      // Typography stepper is hidden when there is no body to read.
      expect(
        find.byKey(const ValueKey('local-reader-text-size-increase')),
        findsNothing,
      );

      await tester.tap(find.byType(NoWaveButton));
      await tester.pumpAndSettle();
      expect(returnedToWriting, isTrue);
    });

    testWidgets(
      'renders without overflow at 320px width and 2.0x text scale in dark theme',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final longBody = List.generate(
          20,
          (i) =>
              'Paragraph $i: The winter tide rises slowly along the breakwater.',
        ).join('\n\n');

        await tester.pumpWidget(
          _wrapReader(
            LocalArticleReaderView(
              title:
                  'A Long Exhibition Title That Wraps Cleanly Across Narrow Screens',
              body: longBody,
              lastSavedAt: DateTime(2026, 12, 28, 22, 45),
            ),
            textScale: 2.0,
            brightness: Brightness.dark,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Scroll partway down to exercise NoWaveReadingProgress scroll listener.
        await tester.drag(
          find.byKey(const ValueKey('local-article-reader-view')),
          const Offset(0, -300),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  });
}
