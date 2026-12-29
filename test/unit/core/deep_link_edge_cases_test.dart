import 'package:belog/core/utils/article_deep_link.dart';
import 'package:flutter_test/flutter_test.dart';

/// Exhaustive deep-link parsing and cold-start routing edge-case matrix (#367).
///
/// Verifies canonical HTTPS App Links / Universal Links, `nowave://` custom
/// scheme links, percent-encoded & non-ASCII slugs, query/fragment stripping,
/// foreign-host rejection, malformed paths, and cold-start fallback behavior.
void main() {
  const canonicalOrigin = 'https://nowave.example.com';

  group('HTTPS App Links / Universal Links parsing (#367)', () {
    test('parses standard ASCII slug and preserves exact encoded route', () {
      final location = articleLocationFromDeepLink(
        Uri.parse('$canonicalOrigin/articles/winter-harbor-notes'),
        webBaseUrl: canonicalOrigin,
      );
      expect(location, '/view/winter-harbor-notes');
    });

    test(
      'strips query parameters and fragments from canonical article links',
      () {
        final location = articleLocationFromDeepLink(
          Uri.parse(
            '$canonicalOrigin/articles/salt-clock?utm_source=share&lang=zh#chapter-2',
          ),
          webBaseUrl: canonicalOrigin,
        );
        expect(location, '/view/salt-clock');
      },
    );

    test('handles percent-encoded and non-ASCII CJK slugs cleanly', () {
      final encoded = Uri.encodeComponent('无浪潮-2026');
      final fromEncoded = articleLocationFromDeepLink(
        Uri.parse('$canonicalOrigin/articles/$encoded'),
        webBaseUrl: canonicalOrigin,
      );
      expect(fromEncoded, '/view/$encoded');

      final fromUnicode = articleLocationFromDeepLink(
        Uri.parse('$canonicalOrigin/articles/无浪潮-2026'),
        webBaseUrl: canonicalOrigin,
      );
      expect(fromUnicode, '/view/$encoded');
    });

    test('matches host case-insensitively and ignores trailing slash', () {
      final location = articleLocationFromDeepLink(
        Uri.parse('https://NOWAVE.EXAMPLE.COM/articles/quiet-water/'),
        webBaseUrl: canonicalOrigin,
      );
      expect(location, '/view/quiet-water');
    });

    test('rejects foreign hosts and subdomain spoofing', () {
      const spoofs = <String>[
        'https://evil.example.com/articles/winter-harbor',
        'https://nowave.example.com.evil.test/articles/winter-harbor',
        'https://sub.nowave.example.com/articles/winter-harbor',
        'https://other-nowave.example.com/articles/winter-harbor',
      ];
      for (final raw in spoofs) {
        expect(
          articleLocationFromDeepLink(
            Uri.parse(raw),
            webBaseUrl: canonicalOrigin,
          ),
          isNull,
          reason: 'Must never hijack foreign host: $raw',
        );
      }
    });

    test('rejects non-article paths, missing slug, and nested subpaths', () {
      const nonArticles = <String>[
        '$canonicalOrigin/',
        '$canonicalOrigin/articles',
        '$canonicalOrigin/articles/',
        '$canonicalOrigin/articles/slug/comments',
        '$canonicalOrigin/authors/alice',
        '$canonicalOrigin/categories/poetry',
        '$canonicalOrigin/login',
      ];
      for (final raw in nonArticles) {
        expect(
          articleLocationFromDeepLink(
            Uri.parse(raw),
            webBaseUrl: canonicalOrigin,
          ),
          isNull,
          reason: 'Non-article path must fall back to web/404: $raw',
        );
      }
    });

    test('rejects HTTPS links when webBaseUrl is absent or malformed', () {
      expect(
        articleLocationFromDeepLink(
          Uri.parse('$canonicalOrigin/articles/winter-harbor'),
          webBaseUrl: '',
        ),
        isNull,
      );
      expect(
        articleLocationFromDeepLink(
          Uri.parse('$canonicalOrigin/articles/winter-harbor'),
          webBaseUrl: 'not-a-url',
        ),
        isNull,
      );
    });
  });

  group('nowave:// custom scheme deep links (#367)', () {
    test('parses ASCII and CJK slugs even without WEB_BASE_URL configured', () {
      expect(
        articleLocationFromDeepLink(
          Uri.parse('nowave://article/midnight-letter'),
          webBaseUrl: '',
        ),
        '/view/midnight-letter',
      );
      final encoded = Uri.encodeComponent('夜航船');
      expect(
        articleLocationFromDeepLink(
          Uri.parse('nowave://article/夜航船'),
          webBaseUrl: '',
        ),
        '/view/$encoded',
      );
    });

    test('rejects unknown schemes, wrong host, or empty slug', () {
      const badLinks = <String>[
        'nowave://article/',
        'nowave://article',
        'nowave://author/alice',
        'nowave://article/a/b',
        'javascript:alert(1)',
        'file:///etc/passwd',
        'mailto:editor@nowave.example.com',
      ];
      for (final raw in badLinks) {
        expect(
          articleLocationFromDeepLink(
            Uri.parse(raw),
            webBaseUrl: canonicalOrigin,
          ),
          isNull,
          reason: 'Invalid/unknown scheme must be rejected: $raw',
        );
      }
    });
  });

  group('Cold-start initialLocationForRoute resolution (#367)', () {
    test('translates custom-scheme cold-start route directly to reader', () {
      expect(
        initialLocationForRoute('nowave://article/cold-start-essay'),
        '/view/cold-start-essay',
      );
    });

    test(
      'preserves valid internal in-app paths and falls back to / on junk',
      () {
        expect(initialLocationForRoute('/local'), '/local');
        expect(
          initialLocationForRoute('/view/existing-slug'),
          '/view/existing-slug',
        );
        expect(initialLocationForRoute(null), '/');
        expect(initialLocationForRoute(''), '/');
        expect(initialLocationForRoute('   '), '/');
        expect(initialLocationForRoute('https://unknown.example/foo'), '/');
        expect(initialLocationForRoute(':::malformed:::'), '/');
      },
    );
  });
}
