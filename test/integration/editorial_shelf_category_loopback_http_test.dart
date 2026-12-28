import 'dart:convert';
import 'dart:io';

import 'package:belog/core/error/failures.dart';
import 'package:belog/core/network/connection_checker.dart';
import 'package:belog/core/nowave/nowave_api_client.dart';
import 'package:belog/core/nowave/nowave_session_fence.dart';
import 'package:belog/features/blog/data/datasources/category_remote_data_source.dart';
import 'package:belog/features/blog/data/repositories/category_repository_impl.dart';
import 'package:belog/features/blog/data/repositories/featured_shelf_repository_impl.dart';
import 'package:belog/features/blog/data/repositories/taxonomy_admin_repository_impl.dart';
import 'package:belog/features/blog/domain/entities/taxonomy_draft.dart';
import 'package:belog/features/blog/domain/repositories/featured_shelf_repository.dart';
import 'package:belog/features/blog/domain/repositories/taxonomy_admin_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// End-to-end loopback TCP HTTP contract tests for issue #454 (featured shelf
/// & category catalogue administration).
///
/// NOTE: Exercises real `NowaveApiClient` HTTP framing, headers, redirect
/// suppression (`followRedirects: false`), and status classification against a
/// local `HttpServer`. Does NOT replace real staging verification via
/// `tool/staging/verify_staging_contracts.py`.
class _EditorialAuth implements NowaveViewerAuthenticator {
  _EditorialAuth({required this.userId, required this.token});

  String? userId;
  String? token;
  int generation = 1;

  @override
  String? get activeUserId => userId;

  @override
  String? get accessToken => token;

  @override
  int get sessionGeneration => generation;

  @override
  Future<bool> refresh() async => false;

  NowaveSessionFence get fence =>
      NowaveSessionFence(userId: userId!, generation: generation);
}

class _OnlineChecker implements ConnectionChecker {
  _OnlineChecker({this.online = true});
  bool online;

  @override
  Future<bool> get isConnected async => online;
}

const _artA = '11111111-1111-4111-8111-111111111111';
const _artB = '22222222-2222-4222-8222-222222222222';
const _catRefId = '33333333-3333-4333-8333-333333333333';

class _EditorialLoopbackServer {
  _EditorialLoopbackServer._(this._server);

  final HttpServer _server;
  final List<String> requestLog = [];
  List<Map<String, dynamic>> featured = [
    {
      'id': _artA,
      'slug': 'alpha',
      'title': 'Alpha Essay',
      'contentBlocksVersion': 0,
    },
    {
      'id': _artB,
      'slug': 'beta',
      'title': 'Beta Essay',
      'contentBlocksVersion': 0,
    },
  ];
  final Map<String, Map<String, dynamic>> categories = {
    _catRefId: {
      'id': _catRefId,
      'kind': 'category',
      'slug': 'referenced',
      'name': 'Referenced Category',
      'description': 'Still linked to articles',
      'articleCount': 3,
    },
  };
  bool disableEditorialRoutes = false;
  bool redirectTaxonomyDelete = false;
  bool returnUnreadableSuccess = false;
  int _catSeq = 1;

  Uri get baseUrl => Uri.parse('http://127.0.0.1:${_server.port}');

  static Future<_EditorialLoopbackServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final wrapper = _EditorialLoopbackServer._(server);
    server.listen(wrapper._handle);
    return wrapper;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method;
    final auth = req.headers.value('authorization') ?? '';
    requestLog.add('$method $path');

    if (method == 'GET' && path == '/api/v1/featured') {
      await _writeJson(req, 200, {'data': featured});
      return;
    }

    if (method == 'PUT' && path == '/api/v1/featured') {
      if (disableEditorialRoutes) {
        await _writeJson(req, 405, {
          'error': {'code': 'METHOD_NOT_ALLOWED'},
        });
        return;
      }
      if (auth != 'Bearer token-editor') {
        await _writeJson(req, 403, {
          'error': {'code': 'FORBIDDEN'},
        });
        return;
      }
      if (returnUnreadableSuccess) {
        await _writeJson(req, 200, {'data': 'ok'});
        return;
      }
      final body =
          jsonDecode(await utf8.decoder.bind(req).join())
              as Map<String, dynamic>;
      final ids = (body['articleIds'] as List<dynamic>).cast<String>();
      final byId = {for (final row in featured) row['id'] as String: row};
      featured = [
        for (final id in ids)
          if (byId.containsKey(id)) byId[id]!,
      ];
      await _writeJson(req, 200, {'data': featured});
      return;
    }

    if (method == 'GET' && path == '/api/v1/categories') {
      await _writeJson(req, 200, {'data': categories.values.toList()});
      return;
    }

    if (method == 'POST' && path == '/api/v1/taxonomies') {
      if (disableEditorialRoutes) {
        await _writeJson(req, 405, {
          'error': {'code': 'METHOD_NOT_ALLOWED'},
        });
        return;
      }
      if (auth != 'Bearer token-editor') {
        await _writeJson(req, 403, {
          'error': {'code': 'FORBIDDEN'},
        });
        return;
      }
      final body =
          jsonDecode(await utf8.decoder.bind(req).join())
              as Map<String, dynamic>;
      if (returnUnreadableSuccess) {
        await _writeJson(req, 201, {
          'data': {'slug': body['slug']},
        });
        return;
      }
      _catSeq++;
      final id = '44444444-4444-4444-8444-44444444440$_catSeq';
      final row = {
        'id': id,
        'kind': body['kind'],
        'slug': body['slug'],
        'name': body['name'],
        'description': body['description'] ?? '',
      };
      categories[id] = row;
      await _writeJson(req, 201, {'data': row});
      return;
    }

    if (method == 'DELETE' && path.startsWith('/api/v1/taxonomies/')) {
      if (disableEditorialRoutes) {
        await _writeJson(req, 405, {
          'error': {'code': 'METHOD_NOT_ALLOWED'},
        });
        return;
      }
      if (redirectTaxonomyDelete) {
        req.response.statusCode = 302;
        req.response.headers.set('location', '/api/v1/categories');
        await req.response.close();
        return;
      }
      if (auth != 'Bearer token-editor') {
        await _writeJson(req, 403, {
          'error': {'code': 'FORBIDDEN'},
        });
        return;
      }
      final id = Uri.decodeComponent(
        path.substring('/api/v1/taxonomies/'.length),
      );
      if (id == _catRefId) {
        // Referenced category cannot be deleted -> server answers deleted=false.
        await _writeJson(req, 200, {
          'data': {'deleted': false},
        });
        return;
      }
      final existed = categories.remove(id) != null;
      await _writeJson(req, 200, {
        'data': {'deleted': existed},
      });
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
  late _EditorialLoopbackServer server;
  late _EditorialAuth auth;
  late _OnlineChecker net;
  late http.Client httpClient;
  late FeaturedShelfRepositoryImpl shelfRepo;
  late TaxonomyAdminRepositoryImpl taxonomyRepo;

  setUp(() async {
    server = await _EditorialLoopbackServer.start();
    auth = _EditorialAuth(userId: 'editor-1', token: 'token-editor');
    net = _OnlineChecker(online: true);
    httpClient = http.Client();
    final apiClient = NowaveApiClient(
      baseUrl: server.baseUrl,
      authenticator: auth,
      httpClient: httpClient,
    );
    shelfRepo = FeaturedShelfRepositoryImpl(
      client: apiClient,
      connectionChecker: net,
    );
    final categoryRepo = CategoryRepositoryImpl(
      remote: CategoryRemoteDataSourceImpl(
        baseUrl: server.baseUrl,
        httpClient: httpClient,
      ),
      connectionChecker: net,
    );
    taxonomyRepo = TaxonomyAdminRepositoryImpl(
      categories: categoryRepo,
      client: apiClient,
      connectionChecker: net,
    );
  });

  tearDown(() async {
    httpClient.close();
    await server.close();
  });

  test(
    'featured shelf loads, reorders, saves, and reads back over real TCP',
    () async {
      final initial = await shelfRepo.load(locale: 'zh-CN');
      final entries = initial.fold((_) => null, (v) => v)!;
      expect(entries.map((e) => e.articleId).toList(), [_artA, _artB]);

      final saved = await shelfRepo.save(
        fence: auth.fence,
        locale: 'zh-CN',
        articleIds: const [_artB, _artA],
      );
      final outcome = saved.fold((_) => null, (v) => v)!;
      expect(outcome.outcome, FeaturedShelfSave.stored);
      expect(outcome.storedIds, [_artB, _artA]);

      final readback = await shelfRepo.load(locale: 'zh-CN');
      expect(
        readback.fold((_) => null, (v) => v)!.map((e) => e.articleId).toList(),
        [_artB, _artA],
      );
    },
  );

  test(
    'featured shelf classifies 403 non-editor, 405 unsupported, unreadable 200, and session fence',
    () async {
      // Non-editor -> 403 refused
      auth.userId = 'reader-1';
      auth.token = 'token-reader';
      auth.generation = 2;
      final refused = await shelfRepo.save(
        fence: auth.fence,
        locale: 'zh-CN',
        articleIds: const [_artA],
      );
      expect(
        refused.fold((_) => null, (v) => v)?.outcome,
        FeaturedShelfSave.refused,
      );

      // Unsupported deployment -> 405 unavailable
      auth.userId = 'editor-1';
      auth.token = 'token-editor';
      auth.generation = 3;
      server.disableEditorialRoutes = true;
      final unavailable = await shelfRepo.save(
        fence: auth.fence,
        locale: 'zh-CN',
        articleIds: const [_artA],
      );
      expect(
        unavailable.fold((_) => null, (v) => v)?.outcome,
        FeaturedShelfSave.unavailable,
      );

      // Unreadable 2xx -> unknown (does not claim stored)
      server.disableEditorialRoutes = false;
      server.returnUnreadableSuccess = true;
      final unknown = await shelfRepo.save(
        fence: auth.fence,
        locale: 'zh-CN',
        articleIds: const [_artA],
      );
      expect(
        unknown.fold((_) => null, (v) => v)?.outcome,
        FeaturedShelfSave.unknown,
      );

      // Stale session fence -> auth.sessionChanged before sending
      server.returnUnreadableSuccess = false;
      final staleFence = const NowaveSessionFence(
        userId: 'editor-1',
        generation: 1,
      );
      final fenced = await shelfRepo.save(
        fence: staleFence,
        locale: 'zh-CN',
        articleIds: const [_artA],
      );
      expect(fenced.fold((f) => f.code, (_) => null), 'auth.sessionChanged');
    },
  );

  test(
    'taxonomy admin creates, deletes unreferenced, preserves referenced (deleted=false), and blocks redirects',
    () async {
      // Create new category
      final created = await taxonomyRepo.create(
        fence: auth.fence,
        draft: const TaxonomyDraft(
          name: 'Poetry',
          slug: 'poetry-live',
          description: 'Verse and short forms',
        ),
      );
      expect(created.fold((_) => null, (v) => v), TaxonomyWrite.done);

      // Catalogue includes both referenced and newly created category
      final catalogue = (await taxonomyRepo.catalogue()).fold(
        (_) => null,
        (v) => v,
      )!;
      final createdRow = catalogue.firstWhere((c) => c.slug == 'poetry-live');

      // Deleting referenced category returns deleted=false -> TaxonomyWrite.notRemoved
      final refDelete = await taxonomyRepo.remove(
        fence: auth.fence,
        id: _catRefId,
      );
      expect(refDelete.fold((_) => null, (v) => v), TaxonomyWrite.notRemoved);

      // Deleting unreferenced category returns deleted=true -> TaxonomyWrite.done
      final okDelete = await taxonomyRepo.remove(
        fence: auth.fence,
        id: createdRow.id,
      );
      expect(okDelete.fold((_) => null, (v) => v), TaxonomyWrite.done);

      // Redirect on DELETE is NOT followed (prevents cross-origin replay)
      server.redirectTaxonomyDelete = true;
      final logBefore = server.requestLog.length;
      final redirected = await taxonomyRepo.remove(
        fence: auth.fence,
        id: _catRefId,
      );
      expect(redirected.isLeft(), isTrue);
      // Must not have followed Location to GET /api/v1/categories.
      expect(server.requestLog.sublist(logBefore), [
        'DELETE /api/v1/taxonomies/$_catRefId',
      ]);
    },
  );

  test(
    'taxonomy admin reports 403 refused, 405 unavailable, and offline without network',
    () async {
      // Non-editor -> 403 refused
      auth.userId = 'reader-1';
      auth.token = 'token-reader';
      auth.generation = 2;
      final refused = await taxonomyRepo.create(
        fence: auth.fence,
        draft: const TaxonomyDraft(name: 'X', slug: 'x-slug'),
      );
      expect(refused.fold((_) => null, (v) => v), TaxonomyWrite.refused);

      // Unsupported -> 405 unavailable
      auth.userId = 'editor-1';
      auth.token = 'token-editor';
      auth.generation = 3;
      server.disableEditorialRoutes = true;
      final unavailable = await taxonomyRepo.remove(
        fence: auth.fence,
        id: _catRefId,
      );
      expect(
        unavailable.fold((_) => null, (v) => v),
        TaxonomyWrite.unavailable,
      );

      // Offline -> network.offline without hitting server
      net.online = false;
      final logBefore = server.requestLog.length;
      final offline = await taxonomyRepo.create(
        fence: auth.fence,
        draft: const TaxonomyDraft(name: 'Offline', slug: 'offline-slug'),
      );
      expect(offline.fold((f) => f.kind, (_) => null), FailureKind.network);
      expect(server.requestLog.length, logBefore);
    },
  );
}
