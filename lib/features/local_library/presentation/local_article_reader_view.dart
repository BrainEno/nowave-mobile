import 'package:belog/core/design/components/no_wave_button.dart';
import 'package:belog/core/design/components/no_wave_end_mark.dart';
import 'package:belog/core/design/design_tokens.dart';
import 'package:belog/core/l10n/l10n.dart';
import 'package:belog/core/theme/no_wave_typography.dart';
import 'package:belog/features/blog/presentation/widgets/markdown_body.dart';
import 'package:belog/features/local_library/domain/local_document_analyzer.dart';
import 'package:flutter/material.dart';

/// Offline No Wave exhibition-style literary reader for a local manuscript.
///
/// Renders the author's local draft using the same column width, serif
/// typography, line rhythm, and end mark as the published No Wave reader,
/// completely detached from any remote API.
class LocalArticleReaderView extends StatelessWidget {
  const LocalArticleReaderView({
    super.key,
    required this.title,
    required this.body,
    this.lastSavedAt,
    this.onBackToWriting,
  });

  final String title;
  final String body;
  final DateTime? lastSavedAt;
  final VoidCallback? onBackToWriting;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final stats = LocalDocumentAnalyzer.computeStats(body);
    final displayTitle = title.trim().isEmpty
        ? l10n.localEditorUntitled
        : title.trim();
    final hasBody = body.trim().isNotEmpty;

    final metaParts = <String>[
      l10n.localEditorWordCount(stats.totalWordUnits),
      if (stats.estimatedReadingMinutes > 0)
        l10n.localEditorReadingMinutes(stats.estimatedReadingMinutes),
      if (lastSavedAt != null) formatLocalSaveTime(lastSavedAt!),
    ];

    return SingleChildScrollView(
      key: const ValueKey('local-article-reader-view'),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: NoWaveSizes.contentColumn,
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              NoWaveSpacing.page,
              NoWaveSpacing.large,
              NoWaveSpacing.page,
              NoWaveSpacing.section,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    displayTitle,
                    style: NoWaveTypography.title(
                      context,
                      size: NoWaveTypeScale.pageTitle,
                    ).copyWith(height: 1.28),
                  ),
                ),
                const SizedBox(height: NoWaveSpacing.small),
                Text(
                  metaParts.join(' · '),
                  style: NoWaveTypography.metaLabel(context, color: muted),
                ),
                const SizedBox(height: NoWaveSpacing.large),
                ExcludeSemantics(
                  child: Divider(
                    height: NoWaveSizes.divider,
                    thickness: NoWaveStroke.hairline,
                    color: theme.colorScheme.onSurface.withAlpha(
                      NoWaveOpacity.dividerAlpha,
                    ),
                  ),
                ),
                const SizedBox(height: NoWaveSpacing.section),
                if (hasBody) ...[
                  MarkdownBody(
                    markdown: body,
                    bodyStyle: NoWaveTypography.title(
                      context,
                      size: NoWaveTypeScale.articleBody,
                    ).copyWith(fontWeight: FontWeight.w400, height: 1.9),
                    headingStyle: NoWaveTypography.title(context),
                  ),
                  const SizedBox(height: NoWaveSpacing.section),
                  NoWaveEndMark(label: l10n.articleEnd, ruled: false),
                ] else ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: NoWaveSpacing.section,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.localEditorReaderEmptyBody,
                          style: NoWaveTypography.excerpt(context),
                        ),
                        if (onBackToWriting != null) ...[
                          const SizedBox(height: NoWaveSpacing.medium),
                          NoWaveButton(
                            label: l10n.localEditorEditTooltip,
                            onPressed: onBackToWriting,
                            variant: NoWaveButtonVariant.secondary,
                            icon: Icons.edit_outlined,
                            iconSize: NoWaveIconSize.inline,
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Formats a local save timestamp as `HH:mm` in local wall-clock time.
String formatLocalSaveTime(DateTime timestamp) {
  final local = timestamp.toLocal();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}
