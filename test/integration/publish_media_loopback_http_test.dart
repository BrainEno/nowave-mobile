import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:belog/core/common/entities/image_upload.dart';
import 'package:belog/core/network/connection_checker.dart';
import 'package:belog/core/nowave/nowave_api_client.dart';
import 'package:belog/core/nowave/session/session_identity.dart';
import 'package:belog/core/storage/app_database.dart';
import 'package:belog/features/blog/data/datasources/blog_local_data_source.dart';
import 'package:belog/features/blog/data/datasources/blog_remote_data_source.dart';
import 'package:belog/features/blog/data/datasources/sqlite_publish_queue_store.dart';
import 'package:belog/features/blog/data/publish/publish_queue_runner.dart';
import 'package:belog/features/blog/data/repositories/blog_repository_impl.dart';
import 'package:belog/features/blog/domain/entities/article_revision.dart';
import 'package:belog/features/blog/domain/entities/publish_queue_entry.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';

/// End-to-end loopback TCP HTTP + real SQLite contract tests for issue #364.
///
/// NOTE: These tests run against a real local `HttpServer` socket to verify
/// client wire behavior (`Idempotency-Key`, cover upload persistence across
/// retries/restarts, cross-account & cross-backend queue isolation, and
/// `expectedRevision` conflict handling). They do NOT replace running
/// `tool/staging/verify_staging_contracts.py` against a real staging backend.
class _LoopbackAuth
    implements NowaveViewerAuthenticator, NowaveSessionIdentity {
  _LoopbackAuth({required String? userId, required this.token})
    : _userId = userId;

  String? _userId;
  String? token;
  int _generation = 1;
  final _changes = StreamController<void>.broadcast();

  @override
  String? get activeUserId => _userId;

  @override
  String? get accessToken => token;

  @override
  int get sessionGeneration => _generation;

  @override
  Stream<void> get identityChanges => _changes.stream;

  @override
  Future<bool> refresh() async => false;

  void switchAccount(String? userId, String? nextToken) {
    _userId = userId;
    token = nextToken;
    _generation++;
    _changes.add(null);
  }

  Future<void> dispose() => _changes.close();
}

class _MutableConnection implements ConnectionChecker {
  _MutableConnection({this.connected = true});
  bool connected;

  @override
  Future<bool> get isConnected async => connected;
}

class _UnusedLocal extends Mock implements BlogLocalDataSource {}

class _LoopbackNoWaveServer {
  _LoopbackNoWaveServer._(this._server);

  final HttpServer _server;
  final Map<String, Map<String, dynamic>> articlesById = {};
  final Map<String, String> idempotencyToArticleId = {};
  final List<String> mediaUploads = [];
  final List<String> requestLog = [];

  int dropFirstArticleResponses = 0;
  int failFirstArticleWith503 = 0;
  int _articleSeq = 0;
  int _mediaSeq = 0;

  Uri get baseUrl => Uri.parse('http://127.0.0.1:${_server.port}');

  static Future<_LoopbackNoWaveServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final wrapper = _LoopbackNoWaveServer._(server);
    server.listen(wrapper._handle);
    return wrapper;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method;
    final auth = req.headers.value('authorization') ?? '';
    requestLog.add('$method $path [$auth]');

    if (!auth.startsWith('Bearer ')) {
      await _writeJson(req, 401, {
        'error': {'code': 'UNAUTHORIZED'},
      });
      return;
    }

    if (method == 'POST' && path == '/api/v1/me/media') {
      final bytes = await req.fold<List<int>>(<int>[], (acc, chunk) {
        acc.addAll(chunk);
        return acc;
      });
      _mediaSeq++;
      final assetId = 'media-$_mediaSeq';
      mediaUploads.add('$assetId:${bytes.length}');
      await _writeJson(req, 201, {
        'data': {
          'id': assetId,
          'contentType': req.headers.contentType?.mimeType ?? 'image/png',
        },
      });
      return;
    }

    if (method == 'POST' && path == '/api/v1/articles') {
      final raw = await utf8.decoder.bind(req).join();
      final body = jsonDecode(raw) as Map<String, dynamic>;
      final idemKey = req.headers.value('idempotency-key') ?? '';

      if (failFirstArticleWith503 > 0) {
        failFirstArticleWith503--;
        await _writeJson(req, 503, {
          'error': {'code': 'SERVICE_UNAVAILABLE'},
        });
        return;
      }

      late final Map<String, dynamic> stored;
      if (idemKey.isNotEmpty && idempotencyToArticleId.containsKey(idemKey)) {
        stored = articlesById[idempotencyToArticleId[idemKey]!]!;
      } else {
        _articleSeq++;
        final id = 'art-$_articleSeq';
        stored = {
          'id': id,
          'slug': 'slug-$_articleSeq',
          'revision': '1',
          'authorId': auth.replaceFirst('Bearer token-', ''),
          'title': body['title'] ?? '',
          'summary': body['summary'] ?? 'generated summary',
          'contentBlocksVersion': body['contentBlocksVersion'] ?? 0,
          'contentBlocks': body['contentBlocks'] ?? const <Object>[],
          'tags': const <Object>[],
          'updatedAt': '2026-12-28T00:00:00.000Z',
        };
        articlesById[id] = stored;
        if (idemKey.isNotEmpty) {
          idempotencyToArticleId[idemKey] = id;
        }
      }

      if (dropFirstArticleResponses > 0) {
        dropFirstArticleResponses--;
        // Commit succeeded on server, then TCP socket abruptly closes before
        // client receives the HTTP response.
        await req.response.detachSocket().then((socket) => socket.destroy());
        return;
      }

      await _writeJson(req, 201, {'data': stored});
      return;
    }

    if (method == 'GET' && path.startsWith('/api/v1/articles/')) {
      final key = path.substring('/api/v1/articles/'.length);
      final found = articlesById.values.firstWhere(
        (a) => a['id'] == key || a['slug'] == key,
        orElse: () => <String, dynamic>{},
      );
      if (found.isEmpty) {
        await _writeJson(req, 404, {
          'error': {'code': 'NOT_FOUND'},
        });
        return;
      }
      await _writeJson(req, 200, {'data': found});
      return;
    }

    if (method == 'PUT' && path.startsWith('/api/v1/articles/')) {
      final id = path.substring('/api/v1/articles/'.length);
      final raw = await utf8.decoder.bind(req).join();
      final body = jsonDecode(raw) as Map<String, dynamic>;
      final existing = articlesById[id];
      if (existing == null) {
        await _writeJson(req, 404, {
          'error': {'code': 'NOT_FOUND'},
        });
        return;
      }
      if (body['expectedRevision'] != existing['revision']) {
        await _writeJson(req, 409, {
          'error': {'code': 'CONFLICT'},
        });
        return;
      }
      final nextRev = (int.parse(existing['revision'] as String) + 1)
          .toString();
      existing['revision'] = nextRev;
      existing['title'] = body['title'] ?? existing['title'];
      existing['contentBlocks'] =
          body['contentBlocks'] ?? existing['contentBlocks'];
      await _writeJson(req, 200, {'data': existing});
      return;
    }

    await _writeJson(req, 404, {
      'error': {'code': 'NOT_FOUND'},
    });
  }

  Future<void> _writeJson(
    HttpRequest req,
    int status,
    Map<String, dynamic> payload,
  ) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(payload));
    await req.response.close();
  }
}

void main() {
  late AppDatabase db;
  late Directory coversDir;
  late _LoopbackNoWaveServer server;
  late _LoopbackAuth auth;
  late _MutableConnection net;
  late http.Client httpClient;
  late SqlitePublishQueueStore store;
  late PublishQueueRunner runner;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    coversDir = await Directory.systemTemp.createTemp('nowave-loopback-pub-');
    server = await _LoopbackNoWaveServer.start();
    auth = _LoopbackAuth(userId: 'alice', token: 'token-alice');
    net = _MutableConnection(connected: true);
    httpClient = http.Client();
    store = SqlitePublishQueueStore(
      db,
      namespace: server.baseUrl.toString(),
      directory: coversDir,
    );
    final apiClient = NowaveApiClient(
      baseUrl: server.baseUrl,
      authenticator: auth,
      httpClient: httpClient,
    );
    final remote = BlogRemoteDataSourceImpl(apiClient);
    final repo = BlogRepositoryImpl(remote, _UnusedLocal(), net);
    runner = PublishQueueRunner(
      store: store,
      repository: repo,
      identity: auth,
      connectionChecker: net,
    );
  });

  tearDown(() async {
    httpClient.close();
    await auth.dispose();
    await server.close();
    await db.close();
    if (coversDir.existsSync()) {
      await coversDir.delete(recursive: true);
    }
  });

  test(
    'dropped POST /articles response replays Idempotency-Key over real TCP without duplicating',
    () async {
      server.dropFirstArticleResponses = 1;
      final entry = await store.enqueue(
        userId: 'alice',
        title: 'Midnight Letter',
        content: 'First paragraph of the essay.',
        tags: const [],
        idempotencyKey: 'idem-tcp-drop-001',
      );

      // Attempt 1: server commits article, then drops the socket mid-response.
      final firstSent = await runner.drain();
      expect(firstSent, 0);
      expect(server.articlesById.length, 1);

      // Make the failed entry immediately retryable and simulate app restart.
      await store.retry(entry.id);
      final secondSent = await runner.drain();
      expect(secondSent, 1);

      // Server must still contain exactly ONE article (idempotent replay).
      expect(server.articlesById.length, 1);
      final remaining = await store.entries(userId: 'alice');
      expect(remaining, isEmpty);
    },
  );

  test(
    'cover uploaded before 503 failure is persisted and reused without duplicate /me/media upload',
    () async {
      server.failFirstArticleWith503 = 1;
      final pngBytes = Uint8List.fromList(<int>[
        137,
        80,
        78,
        71,
        13,
        10,
        26,
        10,
      ]);

      final entry = await store.enqueue(
        userId: 'alice',
        title: 'Illustrated Essay',
        content: 'Body with cover.',
        tags: const [],
        idempotencyKey: 'idem-cover-reuse-001',
        cover: ImageUpload(bytes: pngBytes, mimeType: 'image/png'),
      );

      // Attempt 1: uploads cover (media-1), records URL in SQLite, then POST /articles gets 503.
      expect(await runner.drain(), 0);
      expect(server.mediaUploads, hasLength(1));

      // Verify coverUrl persisted in SQLite across a fresh store instance (restart simulation).
      final restartedStore = SqlitePublishQueueStore(
        db,
        namespace: server.baseUrl.toString(),
        directory: coversDir,
      );
      await restartedStore.recoverInterrupted();
      final persisted = await restartedStore.entries(userId: 'alice');
      expect(persisted, hasLength(1));
      expect(persisted.single.coverUrl, contains('/api/v1/media/media-1'));

      // Retry: must reuse persisted coverUrl and NOT upload a second media asset.
      await restartedStore.retry(entry.id);
      final apiClient = NowaveApiClient(
        baseUrl: server.baseUrl,
        authenticator: auth,
        httpClient: httpClient,
      );
      final restartedRunner = PublishQueueRunner(
        store: restartedStore,
        repository: BlogRepositoryImpl(
          BlogRemoteDataSourceImpl(apiClient),
          _UnusedLocal(),
          net,
        ),
        identity: auth,
        connectionChecker: net,
      );
      expect(await restartedRunner.drain(), 1);
      expect(server.mediaUploads, hasLength(1));
      expect(server.articlesById.length, 1);
    },
  );

  test(
    'cross-account and cross-backend isolation prevents leaking queued publishes',
    () async {
      await store.enqueue(
        userId: 'alice',
        title: 'Alice Private Draft',
        content: 'Only for Alice.',
        tags: const [],
        idempotencyKey: 'idem-alice-only',
      );

      // Switch to Bob on the same backend: Alice's row must stay untouched.
      auth.switchAccount('bob', 'token-bob');
      expect(await runner.drain(), 0);
      expect(server.articlesById, isEmpty);

      // Different backend namespace cannot see Alice's row even when Alice signs back in.
      auth.switchAccount('alice', 'token-alice');
      final otherBackendStore = SqlitePublishQueueStore(
        db,
        namespace: 'https://other-backend.example.invalid',
        directory: coversDir,
      );
      expect(await otherBackendStore.entries(userId: 'alice'), isEmpty);

      // Original backend drains cleanly for Alice.
      expect(await runner.drain(), 1);
      expect(server.articlesById.length, 1);
      expect(server.articlesById.values.single['authorId'], 'alice');
    },
  );

  test(
    'conditional PUT /articles/:id stops on 409 stale revision and succeeds with current revision',
    () async {
      // Seed an existing article on the loopback server at revision 2.
      server.articlesById['art-42'] = {
        'id': 'art-42',
        'slug': 'essay-42',
        'revision': '2',
        'authorId': 'alice',
        'title': 'Original Title',
        'summary': 'Summary',
        'contentBlocksVersion': 0,
        'contentBlocks': [
          {'id': 'b1', 'type': 'paragraph', 'text': 'Original body'},
        ],
        'tags': const <Object>[],
        'updatedAt': '2026-12-28T00:00:00.000Z',
      };

      // Queue an edit with stale revision 1 -> server rejects with 409.
      final staleEntry = await store.enqueue(
        userId: 'alice',
        title: 'Stale Overwrite',
        content: 'Should not overwrite revision 2.',
        tags: const [],
        idempotencyKey: 'idem-edit-stale',
        kind: PublishQueueKind.edit,
        targetId: 'essay-42',
        expectedRevision: ArticleRevision.parse('1'),
      );
      expect(await runner.drain(), 0);
      expect(server.articlesById['art-42']!['revision'], '2');
      expect(server.articlesById['art-42']!['title'], 'Original Title');
      await store.remove(staleEntry.id);

      // Queue an edit with fresh revision 2 -> server accepts and bumps to revision 3.
      await store.enqueue(
        userId: 'alice',
        title: 'Fresh Revision Edit',
        content: 'Updated cleanly.',
        tags: const [],
        idempotencyKey: 'idem-edit-fresh',
        kind: PublishQueueKind.edit,
        targetId: 'essay-42',
        expectedRevision: ArticleRevision.parse('2'),
      );
      expect(await runner.drain(), 1);
      expect(server.articlesById['art-42']!['revision'], '3');
      expect(server.articlesById['art-42']!['title'], 'Fresh Revision Edit');
    },
  );
}
