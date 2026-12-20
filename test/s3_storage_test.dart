import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:picora/app/diagnostics.dart';
import 'package:picora/app/s3_storage.dart';
import 'package:picora/legacy/api/aws_api.dart';

final _accessId = ['test', 'access', '7'].join('-');
final _signingKey = ['test', 'signing', 'key', '9'].join('-');

Map<String, dynamic> _config({
  required String endpoint,
  String region = '',
  bool pathStyle = false,
}) => {
  'accessKeyId': _accessId,
  'secretAccessKey': _signingKey,
  'bucket': 'photos',
  'endpoint': endpoint,
  'region': region,
  'uploadPath': '/images/',
  'customUrl': '',
  'isS3PathStyle': pathStyle,
  'isEnableSSL': true,
};

void main() {
  test('S3 target keeps R2 and Supabase endpoint semantics', () {
    final r2 = _config(
      endpoint: 'https://account-id.r2.cloudflarestorage.com/',
      pathStyle: false,
    );
    final r2Target = S3StorageClient.target(
      config: r2,
      objectPath: S3StorageClient.objectPath(r2, 'nested/photo.png'),
    );
    expect(r2Target.region, 'auto');
    expect(r2Target.pathStyle, isTrue);
    expect(
      r2Target.uri.toString(),
      'https://account-id.r2.cloudflarestorage.com/photos/images/nested/photo.png',
    );

    final supabase = _config(
      endpoint: 'https://project.storage.supabase.co/storage/v1/s3',
      region: 'ap-southeast-1',
      pathStyle: false,
    );
    final supabaseTarget = S3StorageClient.target(
      config: supabase,
      objectPath: S3StorageClient.objectPath(supabase, 'photo one.png'),
    );
    expect(supabaseTarget.pathStyle, isTrue);
    expect(
      supabaseTarget.uri.toString(),
      'https://project.storage.supabase.co/storage/v1/s3/photos/images/photo%20one.png',
    );
    expect(
      supabaseTarget.canonicalPath,
      '/storage/v1/s3/photos/images/photo%20one.png',
    );

    final local = _config(endpoint: 'http://127.0.0.1:9000/', pathStyle: false);
    final localTarget = S3StorageClient.target(
      config: local,
      objectPath: S3StorageClient.objectPath(local, 'a.png'),
    );
    expect(
      localTarget.uri.toString(),
      'http://127.0.0.1:9000/photos/images/a.png',
    );

    expect(S3StorageClient.normalizeCustomUrl(''), isNull);
    expect(S3StorageClient.normalizeCustomUrl('None'), isNull);
    expect(
      S3StorageClient.publicUrl('https://cdn.example.com/', 'images/a b.png'),
      'https://cdn.example.com/images/a%20b.png',
    );
  });

  test('S3 endpoint rejects credentials, queries and malformed ports', () {
    for (final endpoint in [
      'https://demo-user:${['demo', 'pass'].join('-')}@example.com',
      'https://example.com/path?token=1',
      'https://example.com/path#fragment',
      'http://example.com:abc',
    ]) {
      expect(
        () => S3StorageClient.target(
          config: _config(endpoint: endpoint),
          objectPath: 'photo.png',
        ),
        throwsA(isA<S3StorageFailure>()),
        reason: endpoint,
      );
    }
  });

  test('S3 endpoint explains common R2 and Supabase mistakes', () {
    expect(
      () => S3StorageClient.target(
        config: _config(endpoint: 'https://pub-demo.r2.dev'),
        objectPath: 'photo.png',
      ),
      throwsA(
        isA<S3StorageFailure>().having(
          (error) => error.message,
          'message',
          contains('r2.cloudflarestorage.com'),
        ),
      ),
    );
    expect(
      () => S3StorageClient.target(
        config: _config(
          endpoint: 'https://project.supabase.co/storage/v1/object',
        ),
        objectPath: 'photo.png',
      ),
      throwsA(
        isA<S3StorageFailure>().having(
          (error) => error.message,
          'message',
          contains('/storage/v1/s3'),
        ),
      ),
    );
  });

  test(
    'S3 PUT preserves endpoint path, path style and signs the request',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final captured = Completer<Map<String, dynamic>>();
      server.listen((request) async {
        final bytes = await request.fold<List<int>>(
          <int>[],
          (all, chunk) => all..addAll(chunk),
        );
        captured.complete({
          'method': request.method,
          'uri': request.uri.toString(),
          'host': request.headers.value(HttpHeaders.hostHeader),
          'authorization': request.headers.value(
            HttpHeaders.authorizationHeader,
          ),
          'amzDate': request.headers.value('x-amz-date'),
          'payloadHash': request.headers.value('x-amz-content-sha256'),
          'contentType': request.headers.contentType?.mimeType,
          'length': request.contentLength,
          'body': bytes,
        });
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.set('etag', '"abc"');
        await request.response.close();
      });

      final config = _config(
        endpoint: 'http://127.0.0.1:${server.port}/storage/v1/s3',
        region: 'eu-west-1',
        pathStyle: false,
      );
      final client = S3StorageClient(
        now: () => DateTime.utc(2026, 11, 12, 1, 2, 3),
      );
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      final result = await client.putBytes(
        config: config,
        objectPath: 'images/photo one.png',
        bytes: bytes,
        contentType: 'image/png',
      );
      final request = await captured.future;

      expect(request['method'], 'PUT');
      expect(request['uri'], '/storage/v1/s3/photos/images/photo%20one.png');
      expect(request['host'], '127.0.0.1:${server.port}');
      expect(request['amzDate'], '20261112T010203Z');
      expect(request['contentType'], 'image/png');
      expect(request['length'], bytes.length);
      expect(request['body'], bytes);
      expect(
        request['payloadHash'],
        '9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a',
      );
      final authorization = request['authorization'] as String;
      expect(
        authorization,
        contains('Credential=$_accessId/20261112/eu-west-1/s3/aws4_request'),
      );
      expect(
        authorization,
        contains(
          'SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=',
        ),
      );
      expect(
        RegExp(r'Signature=[0-9a-f]{64}$').hasMatch(authorization),
        isTrue,
      );
      expect(
        result.url,
        'http://127.0.0.1:${server.port}/storage/v1/s3/photos/images/photo%20one.png',
      );
      expect(result.etag, '"abc"');
    },
  );

  test(
    'S3 HTTP errors expose sanitized code, message and request id',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = HttpStatus.forbidden
          ..headers.contentType = ContentType('application', 'xml')
          ..headers.set('x-amz-request-id', 'request-123')
          ..headers.set('x-amz-bucket-region', 'us-west-2')
          ..write(
            '<Error><Code>SignatureDoesNotMatch</Code>'
            '<Message>bad $_accessId / $_signingKey</Message>'
            '<RequestId>xml-request-456</RequestId></Error>',
          );
        await request.response.close();
      });

      final config = _config(
        endpoint: 'http://127.0.0.1:${server.port}',
        region: 'us-east-1',
      );
      final client = S3StorageClient();
      S3StorageFailure? failure;
      try {
        await client.putBytes(
          config: config,
          objectPath: 'photo.png',
          bytes: [1, 2, 3],
          contentType: 'image/png',
        );
      } on S3StorageFailure catch (error) {
        failure = error;
      }
      expect(failure, isNotNull);
      expect(failure!.message, contains('HTTP 403'));
      expect(failure.message, contains('SignatureDoesNotMatch'));
      expect(failure.message, contains('us-west-2'));
      expect(failure.message, contains('request-123'));
      expect(failure.message, isNot(contains(_accessId)));
      expect(failure.message, isNot(contains(_signingKey)));
      expect(failure.message, isNot(contains('<Error>')));
      expect(failure.diagnosticDetails['status'], 403);
      expect(failure.diagnosticDetails['s3Code'], 'SignatureDoesNotMatch');
      expect(failure.diagnosticDetails['requestId'], 'request-123');
      expect(failure.diagnosticDetails['bucketRegion'], 'us-west-2');
      expect(failure.diagnosticDetails['pathStyle'], isTrue);
      final encoded = jsonEncode(failure.diagnosticDetails);
      expect(encoded, isNot(contains(_accessId)));
      expect(encoded, isNot(contains(_signingKey)));

      final id = HeroDiagnostics.instance.record(
        'S3 上传',
        failure,
        context: {'provider': 'aws'},
      );
      final entry = HeroDiagnostics.instance.entries.firstWhere(
        (item) => item['id'] == id,
      );
      final recorded = jsonEncode(entry);
      expect(recorded, contains('SignatureDoesNotMatch'));
      expect(recorded, isNot(contains(_accessId)));
      expect(recorded, isNot(contains(_signingKey)));
    },
  );

  test('S3 delete uses the same target and accepts 204', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final captured = Completer<Map<String, dynamic>>();
    server.listen((request) async {
      await request.drain<void>();
      captured.complete({
        'method': request.method,
        'uri': request.uri.toString(),
        'authorization': request.headers.value(HttpHeaders.authorizationHeader),
      });
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
    });
    final config = _config(
      endpoint: 'http://127.0.0.1:${server.port}/storage/v1/s3',
      region: 'eu-west-1',
    );
    await S3StorageClient().deleteObject(
      config: config,
      objectPath: 'images/photo one.png',
    );
    final request = await captured.future;
    expect(request['method'], 'DELETE');
    expect(request['uri'], '/storage/v1/s3/photos/images/photo%20one.png');
    expect(
      request['authorization'],
      contains('SignedHeaders=host;x-amz-content-sha256;x-amz-date'),
    );
  });

  test(
    'built-in S3 uploader normalizes empty options and returns public URL',
    () async {
      final root = await Directory.systemTemp.createTemp('picora-s3-upload-');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final file = File('${root.path}/source.png');
      final bytes = [137, 80, 78, 71, 1, 2, 3];
      await file.writeAsBytes(bytes);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final captured = Completer<Map<String, dynamic>>();
      server.listen((request) async {
        final body = await request.fold<List<int>>(
          <int>[],
          (all, chunk) => all..addAll(chunk),
        );
        captured.complete({
          'path': request.uri.toString(),
          'body': body,
          'contentType': request.headers.contentType?.mimeType,
        });
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
      });

      final result = await AwsImageUploadUtils.uploadApi(
        path: file.path,
        name: 'photo one.png',
        configMap: {
          'accessKeyId': _accessId,
          'secretAccessKey': _signingKey,
          'bucket': 'photos',
          'endpoint': 'http://127.0.0.1:${server.port}/storage/v1/s3',
          'region': 'None',
          'uploadPath': 'None',
          'customUrl': 'https://cdn.example.com/',
          'isS3PathStyle': false,
          'isEnableSSL': true,
        },
      );
      final request = await captured.future;
      expect(result[0], 'success');
      expect(result[2], 'https://cdn.example.com/photo%20one.png');
      expect(result[4], 'https://cdn.example.com/photo%20one.png');
      expect(request['path'], '/storage/v1/s3/photos/photo%20one.png');
      expect(request['body'], bytes);
      expect(request['contentType'], 'image/png');
    },
  );
}
