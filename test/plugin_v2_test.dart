import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flustars_flutter3/flustars_flutter3.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:picora/app/diagnostics.dart';
import 'package:picora/app/plugins/plugin_manifest.dart';
import 'package:picora/app/plugins/plugin_catalog.dart';
import 'package:picora/app/plugins/plugin_package.dart';
import 'package:picora/app/plugins/plugin_manager.dart';
import 'package:picora/app/plugins/uploader_registry.dart';

Map<String, dynamic> program() =>
    jsonDecode(File('test/fixtures/imgloc/uploader.json').readAsStringSync())
        as Map<String, dynamic>;
Map<String, dynamic> metadata() =>
    jsonDecode(File('test/fixtures/imgloc/plugin.json').readAsStringSync())
        as Map<String, dynamic>;
PicoraPluginManifest manifest([Map<String, dynamic>? value]) {
  final json = {...value ?? program(), ...metadata()}
    ..remove('packageVersion')
    ..remove('runtime')
    ..remove('entry')
    ..remove('icon')
    ..remove('repository');
  return PicoraPluginManifest.fromJson(json);
}

Uint8List archiveBytes({
  Map<String, dynamic>? meta,
  Map<String, dynamic>? body,
}) {
  final archive = Archive();
  archive.add(
    ArchiveFile.bytes(
      'plugin.json',
      utf8.encode(jsonEncode(meta ?? metadata())),
    ),
  );
  archive.add(
    ArchiveFile.bytes(
      'uploader.json',
      utf8.encode(jsonEncode(body ?? program())),
    ),
  );
  archive.add(ArchiveFile.bytes('readme.md', utf8.encode('# ImgLoc')));
  archive.add(
    ArchiveFile.bytes(
      'assets/icon.svg',
      File('test/fixtures/imgloc/assets/icon.svg').readAsBytesSync(),
    ),
  );
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Response<Object?> reply(
  RequestOptions o,
  Object? data, {
  int status = 200,
  String? location,
}) => Response<Object?>(
  requestOptions: o,
  data: data,
  statusCode: status,
  headers: Headers.fromMap({
    if (location != null) 'location': [location],
  }),
);
Dio transport(FutureOr<Response<Object?>> Function(RequestOptions) handle) {
  final dio = Dio(
    BaseOptions(
      headers: {'Leaked-Global': 'global-secret'},
      queryParameters: {'global': 'secret'},
    ),
  );
  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (o, h) async {
        try {
          h.resolve(await handle(o));
        } on DioException catch (e) {
          h.reject(e);
        }
      },
    ),
  );
  return dio;
}

Future<dynamic> upload(
  PluginHttpRuntime runtime, {
  PicoraPluginManifest? plugin,
  String group = 'A',
  String name = 'pixel.png',
  Map<String, dynamic> config = const {},
}) => runtime.upload(
  plugin ?? manifest(),
  path: File('artifacts/plugin-v2.png').absolute.path,
  name: name,
  config: config,
  configurationId: group,
);
Map<String, dynamic> credentials(String token, {Object ttl = 3600}) => {
  'ok': true,
  'token': token,
  'ttl': ttl,
};
Map<String, dynamic> uploaded() => {
  'ok': true,
  'url': 'https://i.imgs.ovh/test.png',
  'deleteKey': 'one-image',
};
Map<String, dynamic> deletable() {
  final p = program();
  p['permissions']['deleteUploadedFile'] = true;
  p['upload']['response']['deleteKey'] = 'deleteKey';
  p['delete'] = {
    'method': 'POST',
    'url': 'https://imgloc.com/delete',
    'body': {
      'type': 'json',
      'fields': {'key': r'${upload.deleteKey}'},
    },
    'response': {
      'success': {'path': 'ok', 'equals': true},
      'errorMessage': 'message',
    },
  };
  return p;
}

Map<String, dynamic> superbedProgram() {
  final p = program();
  (p['requires'] as List).add('conditional-json-fields');
  p['permissions']['network'] = ['www.superbed.cn', 'imgloc.com'];
  p['config'] = [
    {'key': 'account', 'label': '账号', 'type': 'text', 'required': true},
    {'key': 'password', 'label': '密码', 'type': 'secret', 'required': true},
  ];
  p['prepare'][0]['method'] = 'POST';
  p['prepare'][0]['url'] = 'https://www.superbed.cn/api/v1/auth/login';
  p['prepare'][0]['body'] = {
    'type': 'json',
    'fields': {'password': r'${config.password}', 'remember_me': false},
    'conditionalFields': [
      {
        'key': 'email',
        'value': r'${config.account}',
        'when': {'config': 'account', 'contains': '@'},
      },
      {
        'key': 'username',
        'value': r'${config.account}',
        'when': {'config': 'account', 'notContains': '@'},
      },
    ],
  };
  return p;
}

Map<String, dynamic> authModesProgram() => {
  'schemaVersion': 2,
  'requires': ['auth-modes', 'credential-cache'],
  'permissions': {
    'network': ['api.example.test'],
    'readSelectedFile': true,
    'deleteUploadedFile': true,
  },
  'config': [
    {'key': 'baseUrl', 'label': '图床地址', 'type': 'text'},
  ],
  'authModes': [
    {
      'id': 'guest',
      'label': '游客',
      'config': [],
      'upload': {
        'method': 'POST',
        'url': 'https://api.example.test/upload',
        'body': {'type': 'multipart', 'fileField': 'image'},
        'response': {
          'url': 'url',
          'successStatuses': [200],
          'success': {'path': 'ok', 'equals': true},
          'errorMessage': 'message',
          'deleteKey': 'deleteKey',
        },
      },
      'delete': {
        'method': 'POST',
        'url': 'https://api.example.test/delete',
        'body': {
          'type': 'json',
          'fields': {'key': r'${upload.deleteKey}'},
        },
        'response': {
          'success': {'path': 'ok', 'equals': true},
          'errorMessage': 'message',
        },
      },
    },
    {
      'id': 'token',
      'label': 'API Token',
      'config': [
        {
          'key': 'token',
          'label': 'Token',
          'type': 'secret',
          'role': 'token',
          'required': true,
          'input': {
            'allow': '[A-Za-z0-9._-]',
            'message': 'Token 只能包含字母、数字和 ._-',
          },
        },
      ],
      'upload': {
        'method': 'POST',
        'url': 'https://api.example.test/upload',
        'headers': {'Authorization': r'Bearer ${config.token}'},
        'body': {'type': 'multipart', 'fileField': 'image'},
        'response': {
          'url': 'url',
          'successStatuses': [200],
          'success': {'path': 'ok', 'equals': true},
          'errorMessage': 'message',
          'deleteKey': 'deleteKey',
        },
      },
    },
    {
      'id': 'password',
      'label': '账号密码',
      'config': [
        {
          'key': 'account',
          'label': '账号',
          'type': 'text',
          'role': 'account',
          'required': true,
        },
        {'key': 'password', 'label': '密码', 'type': 'secret', 'required': true},
      ],
      'prepare': [
        {
          'id': 'login',
          'method': 'POST',
          'url': 'https://api.example.test/login',
          'body': {
            'type': 'json',
            'fields': {
              'account': r'${config.account}',
              'password': r'${config.password}',
            },
          },
          'response': {
            'successStatuses': [200],
            'success': {'path': 'ok', 'equals': true},
            'errorMessage': 'message',
            'exports': {
              'token': {'path': 'token', 'type': 'string', 'secret': true},
            },
          },
          'cache': {'ttlSeconds': 3600},
        },
      ],
      'upload': {
        'method': 'POST',
        'url': 'https://api.example.test/upload',
        'headers': {'Authorization': r'Bearer ${steps.login.token}'},
        'body': {'type': 'multipart', 'fileField': 'image'},
        'response': {
          'url': 'url',
          'successStatuses': [200],
          'success': {'path': 'ok', 'equals': true},
          'errorMessage': 'message',
          'deleteKey': 'deleteKey',
        },
      },
    },
  ],
};

Map<String, dynamic> responseTemplateProgram() {
  final p = program();
  (p['requires'] as List).add('response-url-template');
  p['config'] = [
    {'key': 'cdnBase', 'label': 'CDN 地址', 'type': 'text', 'required': true},
  ];
  p['upload']['response']['url'] = 'data.filename';
  p['upload']['response']['urlTemplate'] =
      r'${normalizeBaseUrl(config.cdnBase)}/${response.url}';
  return p;
}

Map<String, dynamic> nestedPathProgram() => {
  'schemaVersion': 2,
  'requires': ['nested-path'],
  'permissions': {
    'network': ['api.example.test'],
    'readSelectedFile': true,
  },
  'config': [],
  'upload': {
    'method': 'POST',
    'url': 'https://api.example.test/upload',
    'body': {
      'type': 'multipart',
      'fileField': 'image',
      'fields': {'key': r'${file.objectPath}', 'displayName': r'${file.name}'},
    },
    'response': {
      'url': 'url',
      'successStatuses': [200],
      'success': {'path': 'ok', 'equals': true},
      'errorMessage': 'message',
    },
  },
};

Map<String, dynamic> deleteCredentialProgram() {
  final p = program();
  p['requires'] = [
    ...(p['requires'] as List),
    'delete-credentials',
    'scoped-delete',
  ];
  p['permissions']['network'] = ['config.baseUrl'];
  p['permissions']['deleteUploadedFile'] = true;
  p['config'] = [
    {'key': 'baseUrl', 'label': '图床地址', 'type': 'text', 'required': true},
  ];
  p['prepare'] = [
    {
      'id': 'login',
      'method': 'GET',
      'url': r'${normalizeBaseUrl(config.baseUrl)}/login',
      'response': {
        'successStatuses': [200],
        'success': {'path': 'ok', 'equals': true},
        'errorMessage': 'message',
        'exports': {
          'token': {'path': 'token', 'type': 'string', 'secret': true},
        },
      },
      'cache': {'ttlSeconds': 3600},
    },
  ];
  p['upload'] = {
    'method': 'POST',
    'url': r'${normalizeBaseUrl(config.baseUrl)}/upload',
    'body': {'type': 'multipart', 'fileField': 'image'},
    'response': {
      'url': 'url',
      'successStatuses': [200],
      'success': {'path': 'ok', 'equals': true},
      'errorMessage': 'message',
      'deleteKey': 'deleteKey',
    },
  };
  p['delete'] = {
    'method': 'DELETE',
    'url': r'${normalizeBaseUrl(config.baseUrl)}/images/${upload.deleteKey}',
    'headers': {'Authorization': r'Bearer ${steps.login.token}'},
    'body': {
      'type': 'json',
      'fields': {'key': r'${upload.deleteKey}'},
    },
    'credentials': {
      'steps': ['login'],
    },
    'response': {
      'success': {'path': 'ok', 'equals': true},
      'errorMessage': 'message',
    },
  };
  return p;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SpUtil.getInstance();
    await Directory('artifacts').create(recursive: true);
    await File(
      'artifacts/plugin-v2.png',
    ).writeAsBytes([0x89, 0x50, 0x4e, 0x47]);
  });

  test(
    'ZIP v2 keeps prepare/cache/conditions through parse, serialization and legacy wrapping',
    () {
      final package = PicoraPluginPackage.decode(archiveBytes());
      expect(package.manifest.prepare.single.request.response, isNull);
      expect(package.manifest.prepare.single.cache!.ttlFrom, 'ttl');
      final wrapped = PicoraPluginPackage.fromLegacy(
        PicoraPluginManifest.parse(package.manifest.encode()),
      );
      expect(wrapped.metadata['runtime'], 'http-v2');
      expect(wrapped.manifest.toJson(), package.manifest.toJson());
    },
  );

  test('ZIP preserves conditional JSON fields and capability', () {
    final p = superbedProgram();
    final package = PicoraPluginPackage.decode(archiveBytes(body: p));
    final body = package.manifest.prepare.single.request.body;
    expect(body.conditionalFields, hasLength(2));
    expect(body.conditionalFields.first.config, 'account');
    final serialized = package.manifest.toJson();
    expect(serialized['requires'], contains('conditional-json-fields'));
    expect(
      serialized['prepare'][0]['body']['conditionalFields'],
      p['prepare'][0]['body']['conditionalFields'],
    );
    expect(
      PicoraPluginPackage.fromLegacy(package.manifest).manifest.toJson(),
      serialized,
    );
  });

  test('conditional JSON login sends exactly one account field', () async {
    final bodies = <Map<String, dynamic>>[];
    final runtime = PluginHttpRuntime(
      dio: transport((o) {
        if (o.uri.host == 'www.superbed.cn') {
          expect(o.method, 'POST');
          expect(o.uri.path, '/api/v1/auth/login');
          final body = Map<String, dynamic>.from(o.data as Map);
          bodies.add(body);
          // The service returns 422 for an empty email or both account keys.
          expect(body['email'] == null || body['username'] == null, true);
          expect(
            body.containsKey('email') && body.containsKey('username'),
            false,
          );
          expect(body['email'], isNot(''));
          return reply(o, credentials('ticket'));
        }
        return reply(o, uploaded());
      }),
    );
    final plugin = manifest(superbedProgram());
    await upload(
      runtime,
      plugin: plugin,
      group: 'email',
      config: {'account': 'alice@example.com', 'password': 'private'},
    );
    await upload(
      runtime,
      plugin: plugin,
      group: 'username',
      config: {'account': 'alice', 'password': 'private'},
    );
    expect(bodies, [
      {
        'password': 'private',
        'remember_me': false,
        'email': 'alice@example.com',
      },
      {'password': 'private', 'remember_me': false, 'username': 'alice'},
    ]);
    expect(bodies.first.containsKey('username'), false);
    expect(bodies.last.containsKey('email'), false);
  });

  test('installer rejects unsafe or malformed conditional JSON fields', () {
    void reject(void Function(Map<String, dynamic>) change) {
      final p = superbedProgram();
      change(p);
      expect(
        () => PicoraPluginPackage.decode(archiveBytes(body: p)),
        throwsA(isA<HeroFailure>()),
      );
    }

    reject((p) => (p['requires'] as List).remove('conditional-json-fields'));
    reject((p) => p['prepare'][0]['body']['type'] = 'form');
    reject(
      (p) =>
          p['prepare'][0]['body'] = {'type': 'json', 'conditionalFields': null},
    );
    reject((p) => p['config'][0]['type'] = 'toggle');
    reject(
      (p) => p['prepare'][0]['body']['conditionalFields'][0]['when'] = {
        'config': 'password',
        'contains': '@',
      },
    );
    reject(
      (p) => p['prepare'][0]['body']['conditionalFields'][0]['when'] = {
        'config': 'other',
        'contains': '@',
      },
    );
    reject(
      (p) => p['prepare'][0]['body']['conditionalFields'][0]['when'] = {
        'config': 'account',
        'contains': '@',
        'notContains': '@',
      },
    );
    reject(
      (p) => p['prepare'][0]['body']['conditionalFields'][0]['when'] = {
        'config': 'account',
        'contains': '',
      },
    );
    reject(
      (p) =>
          p['prepare'][0]['body']['conditionalFields'][0]['key'] = 'password',
    );
    reject(
      (p) => p['upload']['body']['conditionalFields'] =
          p['prepare'][0]['body']['conditionalFields'],
    );
    reject(
      (p) => p['prepare'][0]['body']['conditionalFields'][0]['value'] =
          r'${config.other}',
    );
  });

  test(
    'installer rejects incompatible runtime/schema, unsupported capability and unknown program fields',
    () {
      for (final data in [
        program()..['schemaVersion'] = 1,
        program()..['requires'] = ['arbitrary-js'],
        program()..['unknown'] = {},
      ]) {
        expect(
          () => PicoraPluginPackage.decode(archiveBytes(body: data)),
          throwsA(isA<HeroFailure>()),
        );
      }
      expect(
        () => PicoraPluginPackage.decode(
          archiveBytes(meta: metadata()..['runtime'] = 'http-v1'),
        ),
        throwsA(isA<HeroFailure>()),
      );
    },
  );

  test(
    'installer rejects file/global config reads, missing prior export and unrestricted hosts',
    () {
      for (final variable in [
        r'${file.bytes}',
        r'${config.otherAccount}',
        r'${steps.future.token}',
      ]) {
        final p = program();
        p['prepare'][0]['headers'] = {'X-Test': variable};
        expect(
          () => manifest(p),
          throwsA(isA<HeroFailure>()),
          reason: variable,
        );
      }
      for (final host in ['*', '*.com', 'config.password']) {
        final p = program();
        p['permissions']['network'] = [host];
        expect(() => manifest(p), throwsA(isA<HeroFailure>()), reason: host);
      }
      final p = program();
      p['prepare'].add(p['prepare'].first);
      expect(() => manifest(p), throwsA(isA<HeroFailure>()));
    },
  );

  test(
    'installer disallows broad retries, file sends outside upload and delete with account credentials',
    () {
      for (final refresh in [
        {
          'steps': ['auth'],
          'statuses': [500],
        },
        {
          'steps': ['auth'],
          'statuses': [403],
        },
        {
          'steps': ['auth'],
          'statuses': [200],
          'condition': {'path': 'ok', 'equals': false},
        },
        {
          'steps': ['auth'],
          'statuses': [401],
          'maxAttempts': 2,
        },
      ]) {
        final p = program();
        p['upload']['refreshCredentials'] = refresh;
        expect(() => manifest(p), throwsA(isA<HeroFailure>()));
      }
      final p = program();
      p['prepare'][0]['body'] = {'type': 'binary'};
      expect(() => manifest(p), throwsA(isA<HeroFailure>()));
      final d = deletable();
      d['config'] = [
        {'key': 'admin', 'label': 'Admin', 'type': 'secret'},
      ];
      d['delete']['headers'] = {'Authorization': r'${config.admin}'};
      expect(() => manifest(d), throwsA(isA<HeroFailure>()));
      final all = deletable();
      all['delete']['body']['fields'] = {'all': true};
      expect(() => manifest(all), throwsA(isA<HeroFailure>()));
    },
  );

  test(
    'ImgLoc obtains token then posts image without manual token or inherited global credentials',
    () async {
      final calls = <String>[];
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          calls.add(o.method);
          expect(o.followRedirects, false);
          expect(o.headers.containsKey('Leaked-Global'), false);
          expect(o.queryParameters.containsKey('global'), false);
          if (o.method == 'GET') {
            expect(
              o.uri.toString(),
              'https://imgloc.com/upload.php?action=token',
            );
            expect(o.data, isNull);
            return reply(o, credentials('private-ticket'));
          }
          final form = o.data as FormData;
          expect(form.files.single.key, 'image');
          expect(form.fields.single.value, 'private-ticket');
          return reply(o, uploaded());
        }),
      );
      expect((await upload(runtime))[2], 'https://i.imgs.ovh/test.png');
      expect(calls, ['GET', 'POST']);
    },
  );

  test(
    'concurrent uploads share a single credential fetch in one config group',
    () async {
      var gets = 0, posts = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) async {
          if (o.method == 'GET') {
            gets++;
            await Future<void>.delayed(const Duration(milliseconds: 30));
            return reply(o, credentials('ticket'));
          }
          posts++;
          return reply(o, uploaded());
        }),
      );
      await Future.wait(List.generate(5, (_) => upload(runtime)));
      expect(gets, 1);
      expect(posts, 5);
      await upload(runtime);
      expect(gets, 1);
      await upload(runtime, group: 'B');
      expect(gets, 2);
      runtime.clearCredentials();
      await upload(runtime);
      expect(gets, 3);
    },
  );

  test(
    'plugin version and configuration changes cannot reuse another credential',
    () async {
      var gets = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.method == 'GET') {
            gets++;
            return reply(o, credentials('ticket'));
          }
          return reply(o, uploaded());
        }),
      );
      final p = program();
      p['config'] = [
        {'key': 'account', 'label': 'Account'},
      ];
      final m = manifest(p);
      await upload(
        runtime,
        plugin: m,
        config: {'account': 'a', 'otherSecret': 'discarded'},
      );
      await upload(
        runtime,
        plugin: m,
        config: {'account': 'a', 'otherSecret': 'different'},
      );
      expect(gets, 1);
      await upload(runtime, plugin: m, config: {'account': 'b'});
      expect(gets, 2);
      final changed = m.toJson()..['version'] = '1.1.1';
      await upload(
        runtime,
        plugin: PicoraPluginManifest.fromJson(changed),
        config: {'account': 'b'},
      );
      expect(gets, 3);
      final other = m.toJson()..['id'] = 'other.imgloc.plugin';
      await upload(
        runtime,
        plugin: PicoraPluginManifest.fromJson(other),
        config: {'account': 'b'},
      );
      expect(gets, 4);
    },
  );

  test(
    'TTL cache refreshes 30 seconds early; zero TTL is not retained',
    () async {
      var now = DateTime.utc(2026), gets = 0;
      final runtime = PluginHttpRuntime(
        clock: () => now,
        dio: transport((o) {
          if (o.method == 'GET') {
            gets++;
            return reply(o, credentials('ticket', ttl: 120));
          }
          return reply(o, uploaded());
        }),
      );
      await upload(runtime);
      now = now.add(const Duration(seconds: 89));
      await upload(runtime);
      expect(gets, 1);
      now = now.add(const Duration(seconds: 1));
      await upload(runtime);
      expect(gets, 2);
      final zero = PluginHttpRuntime(
        dio: transport((o) {
          if (o.method == 'GET') {
            gets++;
            return reply(o, credentials('ticket', ttl: 0));
          }
          return reply(o, uploaded());
        }),
      );
      await upload(zero);
      await upload(zero);
      expect(gets, 4);
    },
  );

  test(
    'bad TTL, missing token and business failure stop before upload and are never cached',
    () async {
      for (final data in [
        credentials('ticket', ttl: 'forever'),
        {'ok': true, 'ttl': 3600},
        {'ok': false, 'token': 'ticket', 'ttl': 3600, 'message': 'not allowed'},
      ]) {
        var gets = 0, posts = 0;
        final runtime = PluginHttpRuntime(
          dio: transport((o) {
            if (o.method == 'GET') {
              gets++;
              return reply(o, data);
            }
            posts++;
            return reply(o, uploaded());
          }),
        );
        await expectLater(upload(runtime), throwsA(isA<HeroFailure>()));
        await expectLater(upload(runtime), throwsA(isA<HeroFailure>()));
        expect(gets, 2);
        expect(posts, 0);
      }
    },
  );

  test(
    'explicit credential rejection refreshes and retries exactly once',
    () async {
      var gets = 0, posts = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.method == 'GET') {
            gets++;
            return reply(o, credentials('ticket-$gets'));
          }
          posts++;
          return posts == 1
              ? reply(o, {'ok': false, 'message': 'token expired'}, status: 403)
              : reply(o, uploaded());
        }),
      );
      expect((await upload(runtime))[0], 'success');
      expect(gets, 2);
      expect(posts, 2);
    },
  );

  test(
    'concurrent stale failures merge refresh without revoking a new credential',
    () async {
      var gets = 0, posts = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) async {
          if (o.method == 'GET') {
            gets++;
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return reply(o, credentials('ticket-$gets'));
          }
          posts++;
          final token = (o.data as FormData).fields.single.value;
          if (token == 'ticket-1') {
            await Future<void>.delayed(
              Duration(milliseconds: posts == 1 ? 10 : 50),
            );
            return reply(o, {
              'ok': false,
              'message': 'token expired',
            }, status: 403);
          }
          return reply(o, uploaded());
        }),
      );
      await Future.wait([upload(runtime), upload(runtime)]);
      expect(gets, 2);
      expect(posts, 4);
    },
  );

  test(
    'second credential failure stops; quota/5xx/business false with URL never retry',
    () async {
      for (final (status, data) in [
        (403, {'ok': false, 'message': 'token expired'}),
        (403, {'ok': false, 'message': 'quota exceeded'}),
        (500, {'ok': false, 'message': 'token error'}),
        (
          200,
          {
            'ok': false,
            'url': 'https://i.imgs.ovh/already-created.png',
            'message': 'token expired',
          },
        ),
      ]) {
        var posts = 0, gets = 0;
        final runtime = PluginHttpRuntime(
          dio: transport((o) {
            if (o.method == 'GET') {
              gets++;
              return reply(o, credentials('ticket-$gets'));
            }
            posts++;
            return reply(o, data, status: status);
          }),
        );
        await expectLater(upload(runtime), throwsA(isA<HeroFailure>()));
        expect(
          posts,
          status == 403 && data['message'] == 'token expired' ? 2 : 1,
        );
      }
    },
  );

  test(
    'upload timeout has no automatic retry and diagnostics never contain the token',
    () async {
      var posts = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.method == 'GET') return reply(o, credentials('hidden-ticket'));
          posts++;
          throw DioException(
            requestOptions: o,
            type: DioExceptionType.receiveTimeout,
            message: 'server echoed hidden-ticket',
            response: reply(o, {'secret': 'hidden-ticket'}),
          );
        }),
      );
      try {
        await upload(runtime);
        fail('should fail');
      } catch (e, stack) {
        expect(e, isA<PluginExecutionFailure>());
        HeroDiagnostics.instance.record('upload', e, stack: stack);
        final log = jsonEncode(HeroDiagnostics.instance.entries.first);
        expect(log, isNot(contains('hidden-ticket')));
        expect(log, contains('receiveTimeout'));
        expect(log, contains('upload'));
      }
      expect(posts, 1);
    },
  );

  test(
    'arbitrary exported secret name is redacted from mapped business error',
    () async {
      final p = program();
      p['prepare'][0]['response']['exports'] = {
        'ticket': {'path': 'token', 'type': 'string'},
      };
      p['upload']['body']['fields']['token'] = r'${steps.auth.ticket}';
      final runtime = PluginHttpRuntime(
        dio: transport(
          (o) => o.method == 'GET'
              ? reply(o, credentials('secret-not-named-token'))
              : reply(o, {
                  'ok': false,
                  'message': 'Bad secret-not-named-token',
                }),
        ),
      );
      try {
        await upload(runtime, plugin: manifest(p));
        fail('should fail');
      } catch (e, stack) {
        HeroDiagnostics.instance.record('upload', e, stack: stack);
        expect(
          jsonEncode(HeroDiagnostics.instance.entries.first),
          isNot(contains('secret-not-named-token')),
        );
      }
    },
  );

  test(
    'deletion is denied by default, cannot change plugin/config, and checks business success',
    () async {
      var deletes = 0;
      final plugin = manifest(deletable());
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.method == 'GET') return reply(o, credentials('ticket'));
          if (o.uri.path == '/delete') {
            deletes++;
            expect(o.data, {'key': 'one-image'});
            return reply(o, {'ok': false, 'message': 'cannot delete'});
          }
          return reply(o, uploaded());
        }),
      );
      final result = await upload(runtime, plugin: plugin);
      final row = {
        'pictureKey': result[3],
        'name': 'pixel.png',
        'path': r'C:\secret\other-account',
      };
      Future<dynamic> remove({
        bool allowed = false,
        String group = 'A',
        Map<String, dynamic>? record,
      }) => runtime.delete(
        plugin,
        deleteMap: record ?? row,
        config: {},
        configurationId: group,
        allowCloudDelete: allowed,
      );
      await expectLater(remove(), throwsA(isA<HeroFailure>()));
      await expectLater(
        remove(allowed: true, group: 'B'),
        throwsA(isA<HeroFailure>()),
      );
      final spoof = jsonDecode(result[3]) as Map<String, dynamic>;
      spoof['plugin'] = 'another.plugin';
      await expectLater(
        remove(allowed: true, record: {'pictureKey': jsonEncode(spoof)}),
        throwsA(isA<HeroFailure>()),
      );
      expect(deletes, 0);
      await expectLater(remove(allowed: true), throwsA(isA<HeroFailure>()));
      expect(deletes, 1);
      final missing = jsonDecode(result[3]) as Map<String, dynamic>
        ..remove('deleteKey');
      await expectLater(
        remove(allowed: true, record: {'pictureKey': jsonEncode(missing)}),
        throwsA(isA<HeroFailure>()),
      );
      expect(deletes, 1);
    },
  );

  test(
    'plugin update revokes the destructive permission while preserving enabled state',
    () async {
      final root = await Directory('artifacts').createTemp('v2-manager-');
      try {
        final manager = PicoraPluginManager(
          registry: UploaderRegistry(),
          storageRoot: root,
        );
        final bytes = archiveBytes(body: deletable());
        await manager.installPackage(bytes);
        expect(manager.isCloudDeleteAllowed('com.imgloc.picora'), false);
        await manager.setCloudDeleteAllowed('com.imgloc.picora', true);
        await manager.setEnabled('com.imgloc.picora', false);
        await manager.installPackage(bytes);
        expect(manager.isCloudDeleteAllowed('com.imgloc.picora'), false);
        expect(manager.isEnabled('com.imgloc.picora'), false);
      } finally {
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'redirects default off and every enabled hop checks host and HTTP permission',
    () async {
      for (final target in [
        'https://evil.example/token',
        'http://imgloc.com/token',
        'https://user:pass@imgloc.com/token',
      ]) {
        var calls = 0;
        final p = program();
        p['prepare'][0]['followRedirects'] = true;
        final runtime = PluginHttpRuntime(
          dio: transport((o) {
            calls++;
            return reply(o, null, status: 302, location: target);
          }),
        );
        await expectLater(
          upload(runtime, plugin: manifest(p)),
          throwsA(isA<HeroFailure>()),
        );
        expect(calls, 1);
      }
      final p = program();
      p['prepare'][0].remove('followRedirects');
      p['upload'].remove('followRedirects');
      final m = manifest(p);
      expect(m.upload.followRedirects, false);
      expect(m.prepare.single.request.followRedirects, false);
    },
  );

  test(
    'cross-origin GET strips all custom headers and initial query',
    () async {
      final p = program();
      p['permissions']['network'] = ['imgloc.com', 'auth.imgloc.com'];
      p['prepare'][0]['followRedirects'] = true;
      p['prepare'][0]['headers'] = {'X-Unusual-Secret': 'sensitive'};
      p['prepare'][0]['query'] = {'initial': 'first'};
      var calls = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          calls++;
          if (o.method == 'POST') return reply(o, uploaded());
          if (o.uri.host == 'imgloc.com') {
            return reply(
              o,
              null,
              status: 302,
              location: 'https://auth.imgloc.com/token',
            );
          }
          expect(o.headers.containsKey('X-Unusual-Secret'), false);
          expect(o.queryParameters, isEmpty);
          expect(o.uri.query, isEmpty);
          return reply(o, credentials('ticket'));
        }),
      );
      await upload(runtime, plugin: manifest(p));
      expect(calls, 3);
    },
  );

  test(
    'cross-origin redirect cannot carry config credentials in Location',
    () async {
      final p = program();
      p['config'] = [
        {'key': 'password', 'label': 'Password', 'type': 'secret'},
      ];
      p['permissions']['network'] = ['imgloc.com', 'auth.imgloc.com'];
      p['prepare'][0]['followRedirects'] = true;
      var calls = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          calls++;
          return reply(
            o,
            null,
            status: 302,
            location: 'https://auth.imgloc.com/?q=private-password',
          );
        }),
      );
      await expectLater(
        upload(
          runtime,
          plugin: manifest(p),
          config: {'password': 'private-password'},
        ),
        throwsA(isA<HeroFailure>()),
      );
      expect(calls, 1);
    },
  );

  test('cross-origin upload and same-origin 307 cannot replay file', () async {
    for (final target in [
      'https://auth.imgloc.com/upload',
      'https://imgloc.com/new-upload',
    ]) {
      final p = program();
      p['permissions']['network'] = ['imgloc.com', 'auth.imgloc.com'];
      p['upload']['followRedirects'] = true;
      var posts = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.method == 'GET') return reply(o, credentials('ticket'));
          posts++;
          return reply(o, null, status: 307, location: target);
        }),
      );
      await expectLater(
        upload(runtime, plugin: manifest(p)),
        throwsA(isA<HeroFailure>()),
      );
      expect(posts, 1);
    }
  });

  test(
    'same-origin 303 becomes GET without body and redirect loops are bounded',
    () async {
      final p = program();
      p['upload']['followRedirects'] = true;
      var posts = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.uri.path == '/result') {
            expect(o.method, 'GET');
            expect(o.data, isNull);
            return reply(o, uploaded());
          }
          if (o.method == 'GET') return reply(o, credentials('ticket'));
          posts++;
          return reply(o, null, status: 303, location: '/result');
        }),
      );
      await upload(runtime, plugin: manifest(p));
      expect(posts, 1);
      p['prepare'][0]['followRedirects'] = true;
      p['prepare'][0]['maxRedirects'] = 2;
      var calls = 0;
      final loop = PluginHttpRuntime(
        dio: transport((o) {
          calls++;
          return reply(o, null, status: 302, location: '/token');
        }),
      );
      await expectLater(
        upload(loop, plugin: manifest(p)),
        throwsA(isA<HeroFailure>()),
      );
      expect(calls, 3);
    },
  );

  test('configured endpoint permission binds scheme, host and port', () async {
    final p = program();
    p['config'] = [
      {'key': 'baseUrl', 'label': 'Endpoint'},
    ];
    p['permissions']['network'] = ['config.baseUrl'];
    var calls = 0;
    final runtime = PluginHttpRuntime(
      dio: transport((o) {
        calls++;
        return reply(o, credentials('ticket'));
      }),
    );
    await expectLater(
      upload(
        runtime,
        plugin: manifest(p),
        config: {'baseUrl': 'https://imgloc.com:8443'},
      ),
      throwsA(isA<HeroFailure>()),
    );
    expect(calls, 0);
  });

  test(
    'actual streamed responses obey body size limit before upload',
    () async {
      var posts = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.method == 'POST') {
            posts++;
            return reply(o, uploaded());
          }
          return reply(
            o,
            ResponseBody(
              Stream.fromIterable([Uint8List(600000), Uint8List(600000)]),
              200,
            ),
          );
        }),
      );
      await expectLater(upload(runtime), throwsA(isA<HeroFailure>()));
      expect(posts, 0);
    },
  );

  test(
    'clearing cache while credential request is in flight discards response',
    () async {
      final started = Completer<void>(), release = Completer<void>();
      var posts = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) async {
          if (o.method == 'GET') {
            started.complete();
            await release.future;
            return reply(o, credentials('ticket'));
          }
          posts++;
          return reply(o, uploaded());
        }),
      );
      final pending = upload(runtime);
      final expectation = expectLater(pending, throwsA(isA<HeroFailure>()));
      await started.future;
      runtime.clearCredentials();
      release.complete();
      await expectation;
      expect(posts, 0);
    },
  );

  test(
    'ordered requests only expose declared exports to later requests',
    () async {
      final p = program();
      p['prepare'].add({
        'id': 'next',
        'method': 'GET',
        'url': 'https://imgloc.com/check',
        'headers': {'X-Ticket': r'${steps.auth.token}'},
        'response': {
          'exports': {
            'ticket': {'path': 'replacement', 'type': 'string'},
          },
        },
      });
      p['upload']['body']['fields']['token'] = r'${steps.next.ticket}';
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.uri.path == '/check') {
            expect(o.headers['X-Ticket'], 'ticket');
            return reply(o, {'replacement': 'second'});
          }
          if (o.method == 'GET') return reply(o, credentials('ticket'));
          expect((o.data as FormData).fields.single.value, 'second');
          return reply(o, uploaded());
        }),
      );
      await upload(runtime, plugin: manifest(p));
    },
  );

  test('auth modes survive parsing and serialization', () {
    final plugin = manifest(authModesProgram());
    expect(plugin.authModes.map((mode) => mode.id), [
      'guest',
      'token',
      'password',
    ]);
    expect(plugin.authModes.map((mode) => mode.label), [
      '游客',
      'API Token',
      '账号密码',
    ]);
    expect(plugin.authModes[1].fields.single.role, 'token');
    expect(plugin.authModes[1].fields.single.inputPattern, '[A-Za-z0-9._-]');
    expect(plugin.authModes[2].prepare.single.id, 'login');

    final serialized = plugin.toJson();
    expect(serialized['authModes'], hasLength(3));
    expect(serialized.containsKey('upload'), false);
    expect(serialized.containsKey('delete'), false);
    expect(PicoraPluginManifest.fromJson(serialized).toJson(), serialized);
    expect(
      PicoraPluginPackage.fromLegacy(plugin).manifest.toJson(),
      serialized,
    );

    final spec = plugin.toHostSpec();
    expect(spec.authModes, hasLength(3));
    expect(spec.authModes.first.supportsDelete, true);
    expect(spec.authModes[1].supportsDelete, false);
    expect(
      plugin.derivedTags,
      containsAll([PluginTag.token, PluginTag.account]),
    );
    expect(plugin.derivedRequiresAuth, true);
  });

  test(
    'auth mode selects its own fields, request chain and delete rule',
    () async {
      final logins = <String>[];
      final calls = <String>[];
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          calls.add('${o.method} ${o.uri.path}');
          if (o.uri.path == '/login') {
            logins.add(jsonEncode(o.data));
            return reply(o, {'ok': true, 'token': 'session-${logins.length}'});
          }
          if (o.uri.path == '/delete') {
            expect((o.data as Map)['key'], 'one-image');
            return reply(o, {'ok': true});
          }
          expect((o.data as FormData).files.single.key, 'image');
          return reply(o, {
            'ok': true,
            'url': 'https://cdn.example.test/pixel.png',
            'deleteKey': 'one-image',
          });
        }),
      );
      final plugin = manifest(authModesProgram());
      Future<dynamic> run(
        Map<String, dynamic> config, {
        String group = 'same',
      }) => upload(runtime, plugin: plugin, config: config, group: group);

      expect(
        (await run({'authMode': 'guest'}))[2],
        'https://cdn.example.test/pixel.png',
      );
      expect(calls, ['POST /upload']);

      calls.clear();
      await run({'authMode': 'token', 'token': 'personal-token'});
      expect(calls, ['POST /upload']);
      expect(logins, isEmpty);

      calls.clear();
      await run({
        'authMode': 'password',
        'account': 'alice',
        'password': 'secret',
      });
      expect(calls, ['POST /login', 'POST /upload']);
      expect(jsonDecode(logins.single), {
        'account': 'alice',
        'password': 'secret',
      });

      calls.clear();
      await run({
        'authMode': 'password',
        'account': 'alice',
        'password': 'secret',
      });
      expect(calls, ['POST /upload']);
      expect(logins, hasLength(1));

      calls.clear();
      await run({'authMode': 'token', 'token': 'personal-token'});
      expect(calls, ['POST /upload']);
      expect(logins, hasLength(1));

      await run({
        'authMode': 'password',
        'account': 'bob',
        'password': 'secret',
      });
      expect(logins, hasLength(2));

      await expectLater(
        run({'authMode': 'token'}),
        throwsA(
          predicate(
            (e) => e is HeroFailure && e.toString().contains('请填写Token'),
          ),
        ),
      );
      await expectLater(
        run({'authMode': 'password', 'account': 'alice'}),
        throwsA(
          predicate((e) => e is HeroFailure && e.toString().contains('请填写密码')),
        ),
      );

      final guest = await run({'authMode': 'guest'}, group: 'guest');
      await runtime.delete(
        plugin,
        deleteMap: {'pictureKey': guest[3]},
        config: {'authMode': 'guest'},
        configurationId: 'guest',
        allowCloudDelete: true,
      );
      final token = await run({
        'authMode': 'token',
        'token': 'personal-token',
      }, group: 'token');
      await expectLater(
        runtime.delete(
          plugin,
          deleteMap: {'pictureKey': token[3]},
          config: {'authMode': 'token', 'token': 'personal-token'},
          configurationId: 'token',
          allowCloudDelete: true,
        ),
        throwsA(
          predicate(
            (e) => e is HeroFailure && e.toString().contains('当前登录方式不支持云端删除'),
          ),
        ),
      );
    },
  );

  test('installer rejects malformed auth modes', () {
    void reject(void Function(Map<String, dynamic>) change) {
      final p = authModesProgram();
      change(p);
      expect(() => manifest(p), throwsA(isA<HeroFailure>()));
    }

    reject((p) => (p['requires'] as List).remove('auth-modes'));
    reject((p) => p['authModes'][1]['id'] = 'guest');
    reject((p) => p['authModes'][0]['id'] = 'Guest');
    reject((p) => p['authModes'][2]['config'][1]['key'] = 'account');
    reject((p) => p['config'].add({'key': 'token', 'label': 'Token'}));
    reject((p) => p['authModes'][1]['config'][0]['key'] = 'authMode');
    reject(
      (p) => p['authModes'][1]['upload']['headers'] = {
        'X-Test': r'${config.password}',
      },
    );
    reject(
      (p) => p['authModes'][0]['upload']['headers'] = {
        'X-Test': r'${steps.login.token}',
      },
    );
    reject((p) => (p['authModes'][0] as Map).remove('upload'));
    reject((p) => p['authModes'][0]['unknown'] = true);
    reject((p) => p['schemaVersion'] = 1);
  });

  test('config input rules survive serialization and reject invalid ones', () {
    final p = program();
    p['config'] = [
      {
        'key': 'path',
        'label': '目录',
        'type': 'text',
        'required': true,
        'input': {'allow': '[a-z/]', 'message': '只能使用小写字母和斜杠'},
      },
    ];
    final plugin = manifest(p);
    expect(plugin.fields.single.inputPattern, '[a-z/]');
    expect(plugin.fields.single.inputMessage, '只能使用小写字母和斜杠');
    final serialized = plugin.toJson();
    expect(serialized['config'][0]['input'], {
      'allow': '[a-z/]',
      'message': '只能使用小写字母和斜杠',
    });
    expect(PicoraPluginManifest.fromJson(serialized).toJson(), serialized);

    void reject(void Function(Map<String, dynamic>) change) {
      final value = program();
      value['config'] = [
        {
          'key': 'path',
          'label': '目录',
          'type': 'text',
          'input': {'allow': '[a-z/]'},
        },
      ];
      change(value);
      expect(() => manifest(value), throwsA(isA<HeroFailure>()));
    }

    reject((p) => p['config'][0]['input'] = 'text');
    reject(
      (p) => p['config'][0]['input'] = {'allow': '[a-z/]', 'unknown': true},
    );
    reject((p) => p['config'][0]['type'] = 'toggle');
    reject((p) => p['config'][0]['input']['allow'] = '[');
    reject((p) => p['config'][0]['input']['allow'] = '');
    reject((p) => p['config'][0]['input']['allow'] = '[a-z]+');
    reject((p) => p['config'][0]['input']['message'] = 'x' * 81);
  });

  test(
    'response URL templates resolve config and parsed response values',
    () async {
      final p = responseTemplateProgram();
      final plugin = manifest(p);
      expect(
        plugin.toJson()['upload']['response']['urlTemplate'],
        r'${normalizeBaseUrl(config.cdnBase)}/${response.url}',
      );
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.method == 'GET') return reply(o, credentials('ticket'));
          return reply(o, {
            'ok': true,
            'data': {'filename': '2026/photo.png'},
          });
        }),
      );
      final result = await upload(
        runtime,
        plugin: plugin,
        config: {'cdnBase': 'https://cdn.example.test/'},
      );
      expect(result[2], 'https://cdn.example.test/2026/photo.png');

      final missingCapability = responseTemplateProgram();
      (missingCapability['requires'] as List).remove('response-url-template');
      expect(() => manifest(missingCapability), throwsA(isA<HeroFailure>()));

      final missingConfig = responseTemplateProgram();
      missingConfig['upload']['response']['urlTemplate'] =
          r'${config.missing}/${response.url}';
      expect(() => manifest(missingConfig), throwsA(isA<HeroFailure>()));
    },
  );

  test(
    'nested-path exposes the relative object path while keeping basename',
    () async {
      final plugin = manifest(nestedPathProgram());
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          final form = o.data as FormData;
          expect(
            form.fields.firstWhere((field) => field.key == 'key').value,
            '2026/photo.png',
          );
          expect(
            form.fields.firstWhere((field) => field.key == 'displayName').value,
            'photo.png',
          );
          expect(form.files.single.value.filename, 'photo.png');
          return reply(o, {
            'ok': true,
            'url': 'https://i.imgs.ovh/2026/photo.png',
          });
        }),
      );
      final result = await upload(
        runtime,
        plugin: plugin,
        name: '2026/photo.png',
      );
      expect(result[0], 'success');

      final missingCapability = nestedPathProgram();
      (missingCapability['requires'] as List).clear();
      expect(() => manifest(missingCapability), throwsA(isA<HeroFailure>()));
    },
  );

  test(
    'delete credentials reuse prepare cache and allow config and steps',
    () async {
      final plugin = manifest(deleteCredentialProgram());
      var logins = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.uri.path == '/login') {
            logins++;
            return reply(o, credentials('ticket'));
          }
          if (o.uri.path == '/upload') {
            return reply(o, {
              'ok': true,
              'url': 'https://img.example.test/p.png',
              'deleteKey': 'one-image',
            });
          }
          expect(o.method, 'DELETE');
          expect(o.headers['Authorization'], 'Bearer ticket');
          expect((o.data as Map)['key'], 'one-image');
          return reply(o, {'ok': true});
        }),
      );
      final config = {'baseUrl': 'https://api.example.test'};
      final uploaded = await upload(
        runtime,
        plugin: plugin,
        config: config,
        group: 'delete-credentials',
      );
      expect(logins, 1);
      await runtime.delete(
        plugin,
        deleteMap: {'pictureKey': uploaded[3]},
        config: config,
        configurationId: 'delete-credentials',
        allowCloudDelete: true,
      );
      expect(logins, 1);

      runtime.clearCredentials();
      await runtime.delete(
        plugin,
        deleteMap: {'pictureKey': uploaded[3]},
        config: config,
        configurationId: 'delete-credentials',
        allowCloudDelete: true,
      );
      expect(logins, 2);
    },
  );

  test('delete credentials are explicit and require their capability', () {
    final missingCapability = deleteCredentialProgram();
    (missingCapability['requires'] as List).remove('delete-credentials');
    expect(() => manifest(missingCapability), throwsA(isA<HeroFailure>()));

    final missingSteps = deleteCredentialProgram();
    missingSteps['delete']['credentials']['steps'] = ['missing'];
    expect(() => manifest(missingSteps), throwsA(isA<HeroFailure>()));

    final noCredentials = deleteCredentialProgram();
    (noCredentials['delete'] as Map).remove('credentials');
    expect(() => manifest(noCredentials), throwsA(isA<HeroFailure>()));
  });

  test(
    'response templates support value, response paths and thumbnails',
    () async {
      final p = responseTemplateProgram();
      p['upload']['response']['urlTemplate'] =
          r'${normalizeBaseUrl(config.cdnBase)}/${value}';
      p['upload']['response']['thumbnail'] = 'data.thumb';
      p['upload']['response']['thumbnailTemplate'] =
          r'${normalizeBaseUrl(config.cdnBase)}/${response.data.thumb}';
      final plugin = manifest(p);
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.method == 'GET') return reply(o, credentials('ticket'));
          return reply(o, {
            'ok': true,
            'data': {'filename': '2026/photo.png', 'thumb': 'thumb/photo.png'},
          });
        }),
      );
      final result = await upload(
        runtime,
        plugin: plugin,
        config: {'cdnBase': 'https://cdn.example.test/'},
      );
      expect(result[2], 'https://cdn.example.test/2026/photo.png');
      expect(result[4], 'https://cdn.example.test/thumb/photo.png');
    },
  );

  test('response template validation rejects missing paths and v1 usage', () {
    final noThumbPath = responseTemplateProgram();
    noThumbPath['upload']['response']['thumbnailTemplate'] = r'${response.url}';
    expect(() => manifest(noThumbPath), throwsA(isA<HeroFailure>()));

    final legacy = responseTemplateProgram()
      ..['schemaVersion'] = 1
      ..['requires'] = [];
    expect(() => manifest(legacy), throwsA(isA<HeroFailure>()));
  });

  test('cache ttl accepts 30 days and rejects larger values', () {
    final p = deleteCredentialProgram();
    (p['prepare'] as List).first['cache'] = {'ttlSeconds': 2592000};
    expect(manifest(p).prepare.single.cache!.ttlSeconds, 2592000);

    final tooLong = deleteCredentialProgram();
    (tooLong['prepare'] as List).first['cache'] = {'ttlSeconds': 2592001};
    expect(() => manifest(tooLong), throwsA(isA<HeroFailure>()));
  });

  test(
    'plugin credential caches stay isolated across manifests and configurations',
    () async {
      var gets = 0;
      final runtime = PluginHttpRuntime(
        dio: transport((o) {
          if (o.method == 'GET') {
            gets++;
            return reply(o, credentials('ticket-$gets'));
          }
          return reply(o, uploaded());
        }),
      );
      final first = manifest();
      final secondJson = first.toJson()..['id'] = 'io.example.second';
      final second = PicoraPluginManifest.fromJson(secondJson);
      await upload(runtime, plugin: first, group: 'shared-id');
      await upload(runtime, plugin: second, group: 'shared-id');
      expect(gets, 2);
      await upload(runtime, plugin: first, group: 'shared-id');
      expect(gets, 2);
    },
  );

  test('non-secret exports cannot fill sensitive request headers', () {
    final p = deleteCredentialProgram();
    p['prepare'][0]['response']['exports']['token']['secret'] = false;
    expect(() => manifest(p), throwsA(isA<HeroFailure>()));

    final wrapped = deleteCredentialProgram();
    wrapped['prepare'][0]['response']['exports']['token']['secret'] = false;
    wrapped['delete']['headers'] = {
      'X-API-Token': r'${base64(steps.login.token)}',
    };
    expect(() => manifest(wrapped), throwsA(isA<HeroFailure>()));

    final custom = deleteCredentialProgram();
    custom['prepare'][0]['response']['exports']['token']['secret'] = false;
    custom['delete']['headers'] = {'X-Cdn-Name': r'${steps.login.token}'};
    expect(manifest(custom).delete!.headers['X-Cdn-Name'], isNotNull);
  });
}
