import 'dart:ui' show Tristate;

import 'package:belog/core/design/components/no_wave_button.dart';
import 'package:belog/core/design/components/no_wave_confirm_dialog.dart';
import 'package:belog/core/design/components/no_wave_notice.dart';
import 'package:belog/core/storage/app_database.dart';
import 'package:belog/core/theme/theme.dart';
import 'package:belog/features/local_library/data/local_article_repository_impl.dart';
import 'package:belog/features/local_library/data/sqlite_local_article_store.dart';
import 'package:belog/features/local_library/domain/local_article.dart';
import 'package:belog/features/local_library/domain/local_article_repository.dart';
import 'package:belog/features/local_library/domain/local_editorial_checklist.dart';
import 'package:belog/features/local_library/presentation/editorial_readiness_sheet.dart';
import 'package:belog/features/local_library/presentation/local_article_reader_view.dart';
import 'package:belog/features/local_library/presentation/local_editor_page.dart';
import 'package:belog/features/local_library/presentation/local_library_page.dart';
import 'package:belog/l10n/app_localizations.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_local_exporter.dart';
import '../support/recording_local_importer.dart';

/// Core screen & design-component accessibility regression matrix for #365.
///
/// Covers Local Library, Local Editor (write + reader preview + desk bar),
/// Editorial Readiness Sheet, and core No Wave interactive components across:
/// - 320dp narrow phones at 1.0x and 2.0x system font scale
/// - Light & Dark editorial themes
/// - Reduced motion (`disableAnimations: true`)
/// - Semantics tree checks (headings, live regions, disabled/busy states)
/// - Keyboard Escape dismissal for confirmation dialogs
///
/// NOTE: Automated widget/semantics checks catch layout overflow, missing
/// labels, and focus/live-region regressions deterministically, but do NOT
/// replace physical TalkBack/VoiceOver device sign-off.

Widget _localizedApp({
  required Widget home,
  required Brightness brightness,
  required double textScale,
  bool disableAnimations = false,
  Locale locale = const Locale('en'),
}) {
  return MaterialApp(
    locale: locale,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: brightness == Brightness.light
        ? AppTheme.lightThemeMode
        : AppTheme.darkThemeMode,
    builder: (context, child) {
      final data = MediaQuery.of(context);
      return MediaQuery(
        data: data.copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: disableAnimations,
        ),
        child: child!,
      );
    },
    home: home,
  );
}

final _a11yConfigs =
    <({String name, Brightness brightness, double scale, bool reducedMotion})>[
      (
        name: 'light 1.0x',
        brightness: Brightness.light,
        scale: 1.0,
        reducedMotion: false,
      ),
      (
        name: 'dark 2.0x reduced-motion',
        brightness: Brightness.dark,
        scale: 2.0,
        reducedMotion: true,
      ),
      (
        name: 'light 2.0x reduced-motion',
        brightness: Brightness.light,
        scale: 2.0,
        reducedMotion: true,
      ),
    ];

void main() {
  group('LocalLibraryPage accessibility matrix (#365)', () {
    for (final cfg in _a11yConfigs) {
      testWidgets('renders empty and populated states at 320dp (${cfg.name})', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        await tester.binding.setSurfaceSize(const Size(320, 640));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(() => db.close());
        final LocalArticleRepository repo = LocalArticleRepositoryImpl(
          SqliteLocalArticleStore(db),
        );
        try {
          await tester.pumpWidget(
            _localizedApp(
              brightness: cfg.brightness,
              textScale: cfg.scale,
              disableAnimations: cfg.reducedMotion,
              home: LocalLibraryPage(
                key: const ValueKey('empty-library'),
                repository: repo,
                exporter: RecordingLocalArticleExporter(),
                importer: RecordingLocalArticleImporter(),
                markdownImporter: RecordingLocalMarkdownImporter(),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          // Seed two manuscripts and mount a fresh library page so it reloads.
          final now = DateTime.utc(2026, 12, 28);
          await repo.create(
            LocalArticle(
              id: 'local:00000000000000000000000000000011',
              title: 'Notes from a Rainy Harbor',
              body: 'First paragraph of an offline literary essay.',
              createdAt: now,
              updatedAt: now,
            ),
          );
          await repo.create(
            LocalArticle(
              id: 'local:00000000000000000000000000000012',
              title: '第二篇：无浪潮长篇草稿',
              body: '海风吹过码头的灯塔，留下潮湿的纸页。',
              createdAt: now,
              updatedAt: now,
            ),
          );

          await tester.pumpWidget(
            _localizedApp(
              brightness: cfg.brightness,
              textScale: cfg.scale,
              disableAnimations: cfg.reducedMotion,
              home: LocalLibraryPage(
                key: const ValueKey('populated-library'),
                repository: repo,
                exporter: RecordingLocalArticleExporter(),
                importer: RecordingLocalArticleImporter(),
                markdownImporter: RecordingLocalMarkdownImporter(),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final firstTitle = find.text('Notes from a Rainy Harbor');
          final secondTitle = find.text('第二篇：无浪潮长篇草稿');
          await tester.scrollUntilVisible(
            firstTitle,
            200,
            scrollable: find.byType(Scrollable).first,
          );
          expect(firstTitle, findsOneWidget);
          await tester.scrollUntilVisible(
            secondTitle,
            200,
            scrollable: find.byType(Scrollable).first,
          );
          expect(secondTitle, findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          semantics.dispose();
        }
      });
    }
  });

  group('LocalEditorPage & LocalArticleReaderView accessibility (#365)', () {
    for (final cfg in _a11yConfigs) {
      testWidgets(
        'editor write mode, desk bar, and reader preview survive 320dp (${cfg.name})',
        (tester) async {
          final semantics = tester.ensureSemantics();
          await tester.binding.setSurfaceSize(const Size(320, 640));
          addTearDown(() => tester.binding.setSurfaceSize(null));

          final db = AppDatabase(NativeDatabase.memory());
          addTearDown(() => db.close());
          final LocalArticleRepository repo = LocalArticleRepositoryImpl(
            SqliteLocalArticleStore(db),
          );
          try {
            final now = DateTime.utc(2026, 12, 28);
            final saved = (await repo.create(
              LocalArticle(
                id: 'local:00000000000000000000000000000013',
                title: 'The Salt Clock',
                body:
                    '# Chapter One\n\n> A quiet quotation.\n\nThe tide returned before midnight.',
                createdAt: now,
                updatedAt: now,
              ),
            )).fold((_) => null, (a) => a)!;

            await tester.pumpWidget(
              _localizedApp(
                brightness: cfg.brightness,
                textScale: cfg.scale,
                disableAnimations: cfg.reducedMotion,
                home: LocalEditorPage(repository: repo, articleId: saved.id),
              ),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);

            // Live region exists for save status announcements.
            final liveRegions = find.byWidgetPredicate(
              (w) => w is Semantics && w.properties.liveRegion == true,
            );
            expect(liveRegions, findsWidgets);

            // Edit to trigger Save Now button in the desk bar at 2.0x scale.
            final bodyField = find.byType(TextField).last;
            await tester.enterText(
              bodyField,
              '# Chapter One\n\nUpdated paragraph while testing 2.0x scale.',
            );
            await tester.pump();
            expect(tester.takeException(), isNull);
            expect(
              find.byKey(const ValueKey('local-editor-save-now')),
              findsOneWidget,
            );

            // Toggle to literary reader preview mode.
            await tester.tap(
              find.byKey(const ValueKey('local-editor-preview-toggle')),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            expect(
              find.byKey(const ValueKey('local-article-reader-view')),
              findsOneWidget,
            );

            // Verify the manuscript title exposes Semantics(header: true) for
            // TalkBack/VoiceOver heading navigation.
            final titleSemantics = tester.getSemantics(
              find.text('The Salt Clock'),
            );
            expect(
              titleSemantics.flagsCollection.isHeader,
              isTrue,
              reason: 'Manuscript title must expose header semantics.',
            );
          } finally {
            semantics.dispose();
          }
        },
      );
    }

    testWidgets(
      'empty LocalArticleReaderView exposes accessible back-to-writing NoWaveButton',
      (tester) async {
        final semantics = tester.ensureSemantics();
        await tester.binding.setSurfaceSize(const Size(320, 640));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        var returned = false;
        try {
          await tester.pumpWidget(
            _localizedApp(
              brightness: Brightness.light,
              textScale: 2.0,
              disableAnimations: true,
              home: Scaffold(
                body: LocalArticleReaderView(
                  title: '',
                  body: '',
                  onBackToWriting: () => returned = true,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          final buttonFinder = find.byType(NoWaveButton);
          expect(buttonFinder, findsOneWidget);
          await tester.ensureVisible(buttonFinder);
          await tester.pumpAndSettle();
          final rect = tester.getRect(buttonFinder);
          expect(rect.height, greaterThanOrEqualTo(48));
          await tester.tap(buttonFinder);
          await tester.pump();
          expect(returned, isTrue);
        } finally {
          semantics.dispose();
        }
      },
    );
  });

  group('EditorialReadinessSheet accessibility (#365)', () {
    for (final cfg in _a11yConfigs) {
      testWidgets('renders checklist cleanly at 320dp (${cfg.name})', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(320, 640));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final now = DateTime.utc(2026, 12, 28);
        final article = LocalArticle(
          id: 'local:00000000000000000000000000000099',
          title: 'Draft Checklist Test',
          body: 'Paragraph with trailing spaces   \n\n\n\nSecond paragraph.',
          createdAt: now,
          updatedAt: now,
        );
        final report = LocalEditorialChecklist.evaluate(article);

        await tester.pumpWidget(
          _localizedApp(
            brightness: cfg.brightness,
            textScale: cfg.scale,
            disableAnimations: cfg.reducedMotion,
            home: Scaffold(
              body: EditorialReadinessSheet(
                report: report,
                onApplyAutoFixes: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }
  });

  group('Core NoWave interactive components accessibility (#365)', () {
    testWidgets(
      'NoWaveButton enforces 48dp target, semanticLabel, and disabled/busy semantics',
      (tester) async {
        final semantics = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            _localizedApp(
              brightness: Brightness.light,
              textScale: 2.0,
              home: Scaffold(
                body: ListView(
                  children: [
                    NoWaveButton(
                      key: const ValueKey('btn-primary'),
                      label: 'Publish',
                      onPressed: () {},
                    ),
                    NoWaveButton(
                      key: const ValueKey('btn-loading'),
                      label: 'Saving',
                      isLoading: true,
                      onPressed: () {},
                    ),
                    const NoWaveButton(
                      key: ValueKey('btn-disabled'),
                      label: 'Delete',
                      variant: NoWaveButtonVariant.destructive,
                      semanticLabel: 'Delete draft Midnight Letter',
                      onPressed: null,
                    ),
                  ],
                ),
              ),
            ),
          );
          // Busy mark animates continuously, so pump a frame rather than settling.
          await tester.pump();
          expect(tester.takeException(), isNull);

          for (final key in const [
            'btn-primary',
            'btn-loading',
            'btn-disabled',
          ]) {
            final size = tester.getSize(find.byKey(ValueKey(key)));
            expect(size.height, greaterThanOrEqualTo(48));
          }

          final loadingNode = tester.getSemantics(
            find.byKey(const ValueKey('btn-loading')),
          );
          expect(
            loadingNode.flagsCollection.isEnabled,
            Tristate.isFalse,
            reason: 'Busy button must report as disabled to screen readers.',
          );

          final disabledNode = tester.getSemantics(
            find.byKey(const ValueKey('btn-disabled')),
          );
          expect(disabledNode.label, 'Delete draft Midnight Letter');
          expect(disabledNode.flagsCollection.isEnabled, Tristate.isFalse);
        } finally {
          semantics.dispose();
        }
      },
    );

    testWidgets(
      'NoWaveNotice live region and NoWaveConfirmDialog Escape dismissal work cleanly',
      (tester) async {
        final semantics = tester.ensureSemantics();
        try {
          bool? dialogResult;
          await tester.pumpWidget(
            _localizedApp(
              brightness: Brightness.dark,
              textScale: 2.0,
              disableAnimations: true,
              home: Scaffold(
                body: Column(
                  children: [
                    const NoWaveNotice(
                      key: ValueKey('live-error-notice'),
                      tone: NoWaveNoticeTone.error,
                      isLive: true,
                      message: 'Could not read local draft slot.',
                    ),
                    Builder(
                      builder: (context) => NoWaveButton(
                        key: const ValueKey('open-confirm'),
                        label: 'Open Confirm',
                        onPressed: () async {
                          dialogResult = await showNoWaveConfirmDialog(
                            context,
                            title: 'Discard changes?',
                            message: 'Unsaved edits will be lost.',
                            cancelLabel: 'Cancel',
                            confirmLabel: 'Discard',
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final noticeSemantics = tester.getSemantics(
            find.byKey(const ValueKey('live-error-notice')),
          );
          expect(noticeSemantics.flagsCollection.isLiveRegion, isTrue);

          // Open dialog and dismiss via Escape key (keyboard accessibility).
          await tester.tap(find.byKey(const ValueKey('open-confirm')));
          await tester.pumpAndSettle();
          expect(find.text('Discard changes?'), findsOneWidget);

          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(find.text('Discard changes?'), findsNothing);
          expect(dialogResult, isFalse);
        } finally {
          semantics.dispose();
        }
      },
    );
  });
}
