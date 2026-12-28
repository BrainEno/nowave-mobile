import 'package:belog/core/design/components/no_wave_button.dart';
import 'package:belog/core/design/components/no_wave_end_mark.dart';
import 'package:belog/core/design/components/no_wave_reading_progress.dart';
import 'package:belog/core/design/design_tokens.dart';
import 'package:belog/core/l10n/l10n.dart';
import 'package:belog/core/theme/no_wave_typography.dart';
import 'package:belog/features/blog/presentation/widgets/markdown_body.dart';
import 'package:belog/features/local_library/domain/local_document_analyzer.dart';
import 'package:flutter/material.dart';

/// Offline No Wave exhibition-style literary reader for a local manuscript.
///
/// Renders the author's local draft using the same column width, serif
/// typography, reading progress rule, line rhythm, and end mark as the
/// published No Wave reader, completely detached from any remote API.
class LocalArticleReaderView extends StatefulWidget {
  const LocalArticleReaderView({
    super.key,
    required this.title,
    required this.body,
    this.lastSavedAt,
    this.onBackToWriting,
    this.initialTextSizeIndex = defaultTextSizeIndex,
    this.onTextSizeIndexChanged,
  });

  /// Default index into [NoWaveTypeScale.readerBodySizes] (18pt standard).
  static const int defaultTextSizeIndex = 1;

  final String title;
  final String body;
  final DateTime? lastSavedAt;
  final VoidCallback? onBackToWriting;
  final int initialTextSizeIndex;
  final ValueChanged<int>? onTextSizeIndexChanged;

  @override
  State<LocalArticleReaderView> createState() => _LocalArticleReaderViewState();
}

class _LocalArticleReaderViewState extends State<LocalArticleReaderView> {
  late int _textSizeIndex;

  int get _maxIndex => NoWaveTypeScale.readerBodySizes.length - 1;

  @override
  void initState() {
    super.initState();
    _textSizeIndex = widget.initialTextSizeIndex.clamp(0, _maxIndex);
  }

  @override
  void didUpdateWidget(covariant LocalArticleReaderView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTextSizeIndex != widget.initialTextSizeIndex) {
      _textSizeIndex = widget.initialTextSizeIndex.clamp(0, _maxIndex);
    }
  }

  void _stepTextSize(int delta) {
    final next = (_textSizeIndex + delta).clamp(0, _maxIndex);
    if (next == _textSizeIndex) return;
    setState(() => _textSizeIndex = next);
    widget.onTextSizeIndexChanged?.call(next);
  }

  String _sizeLabel(BuildContext context, int index) {
    final l10n = context.l10n;
    switch (index) {
      case 0:
        return l10n.readerTextSizeSmall;
      case 1:
        return l10n.readerTextSizeStandard;
      case 2:
        return l10n.readerTextSizeLarge;
      case 3:
        return l10n.readerTextSizeExtraLarge;
      default:
        return l10n.readerTextSizeLargest;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final stats = LocalDocumentAnalyzer.computeStats(widget.body);
    final displayTitle = widget.title.trim().isEmpty
        ? l10n.localEditorUntitled
        : widget.title.trim();
    final hasBody = widget.body.trim().isNotEmpty;
    final bodyFontSize = NoWaveTypeScale.readerBodySizes[_textSizeIndex];

    final metaParts = <String>[
      l10n.localEditorWordCount(stats.totalWordUnits),
      if (stats.estimatedReadingMinutes > 0)
        l10n.localEditorReadingMinutes(stats.estimatedReadingMinutes),
      if (widget.lastSavedAt != null) formatLocalSaveTime(widget.lastSavedAt!),
    ];

    final canDecrease = _textSizeIndex > 0;
    final canIncrease = _textSizeIndex < _maxIndex;

    return NoWaveReadingProgress(
      child: SingleChildScrollView(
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
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: NoWaveSpacing.medium,
                    runSpacing: NoWaveSpacing.small,
                    children: [
                      Text(
                        metaParts.join(' · '),
                        style: NoWaveTypography.metaLabel(
                          context,
                          color: muted,
                        ),
                      ),
                      if (hasBody)
                        Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            IconButton(
                              key: const ValueKey(
                                'local-reader-text-size-decrease',
                              ),
                              tooltip:
                                  '${l10n.readerTextSizeTooltip}: ${l10n.readerTextSizeSmall}',
                              icon: const Icon(
                                Icons.text_decrease,
                                size: NoWaveIconSize.inline,
                              ),
                              onPressed: canDecrease
                                  ? () => _stepTextSize(-1)
                                  : null,
                            ),
                            Text(
                              _sizeLabel(context, _textSizeIndex),
                              key: const ValueKey(
                                'local-reader-text-size-label',
                              ),
                              style: NoWaveTypography.metaLabel(
                                context,
                                color: muted,
                              ),
                            ),
                            IconButton(
                              key: const ValueKey(
                                'local-reader-text-size-increase',
                              ),
                              tooltip:
                                  '${l10n.readerTextSizeTooltip}: ${l10n.readerTextSizeLargest}',
                              icon: const Icon(
                                Icons.text_increase,
                                size: NoWaveIconSize.inline,
                              ),
                              onPressed: canIncrease
                                  ? () => _stepTextSize(1)
                                  : null,
                            ),
                          ],
                        ),
                    ],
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
                      markdown: widget.body,
                      bodyStyle: NoWaveTypography.title(
                        context,
                        size: bodyFontSize,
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
                          if (widget.onBackToWriting != null) ...[
                            const SizedBox(height: NoWaveSpacing.medium),
                            NoWaveButton(
                              label: l10n.localEditorEditTooltip,
                              onPressed: widget.onBackToWriting,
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
