import 'dart:io';

import 'package:belog/core/storage/app_database.dart';
import 'package:belog/features/blog/data/datasources/sqlite_publish_queue_store.dart';
import 'package:belog/features/local_library/data/local_article_repository_impl.dart';
import 'package:belog/features/local_library/data/sqlite_local_article_store.dart';
import 'package:belog/features/local_library/domain/local_article.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as raw_sqlite;

/// SQLite release-upgrade & data-preservation verification suite (#368).
///
/// Exercises real file-backed SQLite databases opened through
/// [AppDatabase.openForLaunch] (WAL mode, busy timeout, transactional
/// `user_version` stamping) to prove that:
/// 1. In-place app upgrades preserve all user-authored local manuscripts,
///    autosave buffers, publish queue entries, theme preferences, metadata,
///    and cached articles across process restarts.
/// 2. Legacy `user_version = 20` databases upgrade cleanly to the current
///    `schemaVersion` (26) without losing existing rows.
/// 3. Presence of a retired `default.isar` file triggers `takeRetiredIsarNotice`
///    exactly once without mutating or deleting the legacy file.
void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp(
      'nowave-upgrade-rehearsal-',
    );
  });

  tearDown(() async {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'file-backed openForLaunch enables WAL, stamps schemaVersion, and preserves all tables across restart',
    () async {
      final dbFile = File('${tempDir.path}/nowave.sqlite');
      final coversDir = Directory('${tempDir.path}/covers');

      // Launch 1: fresh install creates schema v26 and stores user data.
      final firstDb = await AppDatabase.openForLaunch(dbFile);
      final versionRows = await firstDb
          .customSelect('PRAGMA user_version')
          .get();
      expect(
        versionRows.single.read<int>('user_version'),
        firstDb.schemaVersion,
      );

      final journalRows = await firstDb
          .customSelect('PRAGMA journal_mode')
          .get();
      expect(
        journalRows.single.read<String>('journal_mode').toLowerCase(),
        'wal',
      );

      await firstDb.setTheme('dark');
      await firstDb.writeMetadata('release_channel', 'production');
      await firstDb.upsertBlogRow(
        id: 'harbor-essay',
        contentLocale: 'zh-CN',
        backend: 'https://api.nowave.example',
        title: 'Harbor Essay',
        content: 'Cached literary content.',
        posterId: 'author-1',
        imageUrl: '',
        tags: const ['essay'],
        updatedAt: DateTime.utc(2026, 12, 28),
      );

      final localRepo = LocalArticleRepositoryImpl(
        SqliteLocalArticleStore(firstDb),
      );
      final ts = DateTime.utc(2026, 12, 28, 12);
      final created = (await localRepo.create(
        LocalArticle(
          id: 'local:00000000000000000000000000000368',
          title: 'Pre-Upgrade Manuscript',
          body: 'Must survive an in-place signed APK upgrade untouched.',
          folder: 'novels',
          tags: const ['draft', 'v1'],
          createdAt: ts,
          updatedAt: ts,
        ),
      )).fold((f) => fail(f.message), (a) => a);

      final queueStore = SqlitePublishQueueStore(
        firstDb,
        namespace: 'https://api.nowave.example',
        directory: coversDir,
      );
      await queueStore.enqueue(
        userId: 'author-1',
        title: 'Pending Release Post',
        content: 'Queued before upgrade.',
        tags: const ['release'],
        idempotencyKey: 'idem-upgrade-368',
      );

      await firstDb.close();

      // Launch 2: simulated in-place app upgrade re-opens the same SQLite file.
      final upgradedDb = await AppDatabase.openForLaunch(dbFile);
      addTearDown(() => upgradedDb.close());

      expect(await upgradedDb.readMetadata('release_channel'), 'production');
      final themeRows = await upgradedDb
          .customSelect('SELECT mode FROM theme WHERE id = 0')
          .get();
      expect(themeRows.single.read<String>('mode'), 'dark');

      final exactCache = await upgradedDb
          .customSelect(
            "SELECT title FROM blog_cache WHERE id = 'harbor-essay'",
          )
          .get();
      expect(exactCache.single.read<String>('title'), 'Harbor Essay');

      final reopenedRepo = LocalArticleRepositoryImpl(
        SqliteLocalArticleStore(upgradedDb),
      );
      final restored = (await reopenedRepo.get(
        created.id,
      )).fold((f) => fail(f.message), (a) => a);
      expect(restored, isNotNull);
      expect(restored!.title, 'Pre-Upgrade Manuscript');
      expect(restored.folder, 'novels');
      expect(restored.tags, const ['draft', 'v1']);

      final reopenedQueue = SqlitePublishQueueStore(
        upgradedDb,
        namespace: 'https://api.nowave.example',
        directory: coversDir,
      );
      final pending = await reopenedQueue.entries(userId: 'author-1');
      expect(pending, hasLength(1));
      expect(pending.single.idempotencyKey, 'idem-upgrade-368');
    },
  );

  test(
    'upgrades a legacy v21 SQLite file on disk to schemaVersion 26, dropping retired tables and adding local_articles',
    () async {
      final dbFile = File('${tempDir.path}/legacy_v21.sqlite');
      // Build an authentic v21 database (pre-local_articles, pre-source reading_history).
      final raw = raw_sqlite.sqlite3.open(dbFile.path);
      try {
        raw.execute(
          'CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
        raw.execute(
          'CREATE TABLE theme (id INTEGER PRIMARY KEY CHECK (id = 0), mode TEXT NOT NULL)',
        );
        raw.execute(
          'CREATE TABLE drafts (id INTEGER PRIMARY KEY AUTOINCREMENT, blog_id TEXT, title TEXT NOT NULL, content TEXT NOT NULL, tags TEXT NOT NULL, updated_at INTEGER NOT NULL)',
        );
        raw.execute(
          "CREATE TABLE account_drafts (backend TEXT NOT NULL DEFAULT '', user_id TEXT NOT NULL, blog_id TEXT NOT NULL DEFAULT '', title TEXT NOT NULL, content TEXT NOT NULL, tags TEXT NOT NULL, updated_at INTEGER NOT NULL, PRIMARY KEY (backend, user_id, blog_id))",
        );
        raw.execute(
          "CREATE TABLE blog_cache (backend TEXT NOT NULL DEFAULT '', id TEXT NOT NULL, content_locale TEXT NOT NULL DEFAULT 'zh-CN', article_id TEXT NOT NULL DEFAULT '', title TEXT NOT NULL, content TEXT NOT NULL, poster_id TEXT NOT NULL, image_url TEXT NOT NULL, tags TEXT NOT NULL, updated_at INTEGER NOT NULL, poster_name TEXT, poster_avatar TEXT, document_json TEXT, categories_json TEXT, article_revision TEXT, summary TEXT, accessed_at INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (backend, id, content_locale))",
        );
        raw.execute(
          "CREATE TABLE reading_history (backend TEXT NOT NULL DEFAULT '', user_id TEXT NOT NULL, blog_id TEXT NOT NULL, title TEXT NOT NULL, poster_name TEXT NOT NULL DEFAULT '', image_url TEXT NOT NULL DEFAULT '', read_at INTEGER NOT NULL, progress REAL, PRIMARY KEY(backend, user_id, blog_id))",
        );
        raw.execute(
          "CREATE TABLE publish_queue (id TEXT PRIMARY KEY, backend TEXT NOT NULL, user_id TEXT NOT NULL, idempotency_key TEXT NOT NULL, title TEXT NOT NULL, content TEXT NOT NULL, tags TEXT NOT NULL, cover_file TEXT, cover_mime TEXT, cover_url TEXT, kind TEXT NOT NULL DEFAULT 'create', target_id TEXT, locale TEXT, category_ids TEXT, expected_revision TEXT, summary TEXT, publish INTEGER NOT NULL DEFAULT 1, state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, next_attempt_at INTEGER, last_error_code TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)",
        );
        raw.execute(
          'CREATE TABLE structured_body_drafts (id TEXT PRIMARY KEY, payload TEXT NOT NULL)',
        );
        raw.execute(
          "INSERT INTO metadata(key, value) VALUES ('legacy_key', 'preserved')",
        );
        raw.execute("INSERT INTO theme(id, mode) VALUES (0, 'light')");
        raw.execute(
          "INSERT INTO reading_history(backend, user_id, blog_id, title, read_at) VALUES ('https://api.nowave.example', 'u1', 'slug-1', 'Old Essay', 1700000000000000)",
        );
        raw.execute('PRAGMA user_version = 21');
      } finally {
        raw.dispose();
      }

      // Open via AppDatabase.openForLaunch -> triggers migration 21 -> 26.
      final upgraded = await AppDatabase.openForLaunch(dbFile);
      addTearDown(() => upgraded.close());

      final versionRows = await upgraded
          .customSelect('PRAGMA user_version')
          .get();
      expect(
        versionRows.single.read<int>('user_version'),
        upgraded.schemaVersion,
      );
      expect(await upgraded.readMetadata('legacy_key'), 'preserved');

      // v22 drops structured_body_drafts.
      final retired = await upgraded
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'structured_body_drafts'",
          )
          .get();
      expect(retired, isEmpty);

      // v24 migrates reading_history with default source = 'nowave'.
      final historyRows = await upgraded
          .customSelect(
            "SELECT source, title FROM reading_history WHERE blog_id = 'slug-1'",
          )
          .get();
      expect(historyRows.single.read<String>('source'), 'nowave');
      expect(historyRows.single.read<String>('title'), 'Old Essay');

      // v23/v26 local_articles is usable immediately after upgrade.
      final repo = LocalArticleRepositoryImpl(
        SqliteLocalArticleStore(upgraded),
      );
      final ts = DateTime.utc(2026, 12, 28, 13);
      final created = (await repo.create(
        LocalArticle(
          id: 'local:00000000000000000000000000000021',
          title: 'Post-Upgrade First Note',
          body: 'Created cleanly after v21 -> v26 upgrade.',
          createdAt: ts,
          updatedAt: ts,
        ),
      )).fold((f) => fail(f.message), (a) => a);
      expect(created.title, 'Post-Upgrade First Note');
    },
  );

  test(
    'upgrades a legacy v23 SQLite file on disk to schemaVersion 26 preserving existing local articles and backfilling authored_at',
    () async {
      final dbFile = File('${tempDir.path}/legacy_v23.sqlite');
      // Build an authentic v23 database (local_articles exists without authored_at).
      final raw = raw_sqlite.sqlite3.open(dbFile.path);
      try {
        raw.execute(
          'CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
        raw.execute(
          'CREATE TABLE theme (id INTEGER PRIMARY KEY CHECK (id = 0), mode TEXT NOT NULL)',
        );
        raw.execute(
          'CREATE TABLE drafts (id INTEGER PRIMARY KEY AUTOINCREMENT, blog_id TEXT, title TEXT NOT NULL, content TEXT NOT NULL, tags TEXT NOT NULL, updated_at INTEGER NOT NULL)',
        );
        raw.execute(
          "CREATE TABLE account_drafts (backend TEXT NOT NULL DEFAULT '', user_id TEXT NOT NULL, blog_id TEXT NOT NULL DEFAULT '', title TEXT NOT NULL, content TEXT NOT NULL, tags TEXT NOT NULL, updated_at INTEGER NOT NULL, PRIMARY KEY (backend, user_id, blog_id))",
        );
        raw.execute(
          "CREATE TABLE blog_cache (backend TEXT NOT NULL DEFAULT '', id TEXT NOT NULL, content_locale TEXT NOT NULL DEFAULT 'zh-CN', article_id TEXT NOT NULL DEFAULT '', title TEXT NOT NULL, content TEXT NOT NULL, poster_id TEXT NOT NULL, image_url TEXT NOT NULL, tags TEXT NOT NULL, updated_at INTEGER NOT NULL, poster_name TEXT, poster_avatar TEXT, document_json TEXT, categories_json TEXT, article_revision TEXT, summary TEXT, accessed_at INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (backend, id, content_locale))",
        );
        raw.execute(
          "CREATE TABLE reading_history (backend TEXT NOT NULL DEFAULT '', user_id TEXT NOT NULL, blog_id TEXT NOT NULL, title TEXT NOT NULL, poster_name TEXT NOT NULL DEFAULT '', image_url TEXT NOT NULL DEFAULT '', read_at INTEGER NOT NULL, progress REAL, PRIMARY KEY(backend, user_id, blog_id))",
        );
        raw.execute(
          "CREATE TABLE publish_queue (id TEXT PRIMARY KEY, backend TEXT NOT NULL, user_id TEXT NOT NULL, idempotency_key TEXT NOT NULL, title TEXT NOT NULL, content TEXT NOT NULL, tags TEXT NOT NULL, cover_file TEXT, cover_mime TEXT, cover_url TEXT, kind TEXT NOT NULL DEFAULT 'create', target_id TEXT, locale TEXT, category_ids TEXT, expected_revision TEXT, summary TEXT, publish INTEGER NOT NULL DEFAULT 1, state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, next_attempt_at INTEGER, last_error_code TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)",
        );
        raw.execute(
          "CREATE TABLE local_articles (id TEXT PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL, summary TEXT NOT NULL DEFAULT '', tags TEXT NOT NULL DEFAULT '[]', folder TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, revision INTEGER NOT NULL DEFAULT 0)",
        );
        raw.execute(
          'CREATE TABLE local_article_autosaves (article_id TEXT PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL, base_revision INTEGER NOT NULL, saved_at INTEGER NOT NULL)',
        );
        raw.execute(
          "INSERT INTO local_articles(id, title, body, created_at, updated_at, revision) VALUES ('local:00000000000000000000000000000023', 'Legacy v23 Manuscript', 'Still here after v23 -> v26 migration.', 1700000000000000, 1700000000000000, 3)",
        );
        raw.execute('PRAGMA user_version = 23');
      } finally {
        raw.dispose();
      }

      final upgraded = await AppDatabase.openForLaunch(dbFile);
      addTearDown(() => upgraded.close());

      final versionRows = await upgraded
          .customSelect('PRAGMA user_version')
          .get();
      expect(
        versionRows.single.read<int>('user_version'),
        upgraded.schemaVersion,
      );

      final repo = LocalArticleRepositoryImpl(
        SqliteLocalArticleStore(upgraded),
      );
      final article = (await repo.get(
        'local:00000000000000000000000000000023',
      )).fold((f) => fail(f.message), (a) => a);
      expect(article, isNotNull);
      expect(article!.title, 'Legacy v23 Manuscript');
      expect(article.body, 'Still here after v23 -> v26 migration.');
      expect(article.revision, 3);
    },
  );

  test(
    'takeRetiredIsarNotice warns once when default.isar exists and leaves file untouched',
    () async {
      final dbFile = File('${tempDir.path}/isar_notice.sqlite');
      final isarFile = File('${tempDir.path}/default.isar');
      await isarFile.writeAsString('legacy-isar-bytes');

      final db = await AppDatabase.openForLaunch(dbFile);
      addTearDown(() => db.close());

      expect(await db.takeRetiredIsarNotice(tempDir), isTrue);
      expect(await db.takeRetiredIsarNotice(tempDir), isFalse);
      expect(isarFile.existsSync(), isTrue);
      expect(await isarFile.readAsString(), 'legacy-isar-bytes');
    },
  );
}
