import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

import 'diagnostics.dart';

/// A safe, inspectable S3 failure. User-facing messages contain only
/// allowlisted details; diagnostics are scrubbed before they are recorded.
class S3StorageFailure extends HeroFailure implements SafeDiagnosticFailure {
  @override
  final Map<String, dynamic> diagnosticDetails;

  const S3StorageFailure(super.message, {this.diagnosticDetails = const {}});
}

class S3Endpoint {
  final Uri uri;
  final List<String> basePathSegments;

  const S3Endpoint(this.uri, this.basePathSegments);

  static S3Endpoint parse(String input, {required bool useSsl}) {
    final raw = input.trim();
    if (raw.isEmpty) {
      throw const S3StorageFailure('S3 Endpoint 不能为空');
    }
    final candidate = raw.contains('://')
        ? raw
        : '${useSsl ? 'https' : 'http'}://$raw';
    final uri = Uri.tryParse(candidate);
    if (uri == null ||
        !const ['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const S3StorageFailure(
        'S3 Endpoint 无效：请填写主机名，或完整的 http(s):// 地址（不含参数或锚点）',
      );
    }
    try {
      // Accessing port validates malformed numeric ports.
      uri.port;
    } on FormatException {
      throw const S3StorageFailure('S3 Endpoint 端口无效');
    }
    final base = uri.pathSegments.where((part) => part.isNotEmpty).toList();
    return S3Endpoint(
      Uri(
        scheme: uri.scheme,
        host: uri.host,
        port: uri.hasPort ? uri.port : null,
      ),
      base,
    );
  }

  String get display {
    final authority = _uriAuthority(uri);
    final path = basePathSegments.isEmpty
        ? ''
        : '/${basePathSegments.join('/')}';
    return '${uri.scheme}://$authority$path';
  }
}

class S3RequestTarget {
  final S3Endpoint endpoint;
  final String bucket;
  final String region;
  final bool pathStyle;
  final String objectKey;
  final Uri uri;
  final String canonicalPath;

  const S3RequestTarget({
    required this.endpoint,
    required this.bucket,
    required this.region,
    required this.pathStyle,
    required this.objectKey,
    required this.uri,
    required this.canonicalPath,
  });

  String get authority => _uriAuthority(uri);

  Map<String, dynamic> get diagnosticDetails => {
    'kind': 's3',
    'endpoint': endpoint.display,
    'bucket': bucket,
    'region': region,
    'pathStyle': pathStyle,
  };
}

class S3UploadResult {
  final String url;
  final String? etag;

  const S3UploadResult({required this.url, this.etag});
}

class S3StorageClient {
  final Dio _dio;
  final DateTime Function() _now;

  S3StorageClient({Dio? dio, DateTime Function()? now})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              sendTimeout: const Duration(seconds: 120),
              receiveTimeout: const Duration(seconds: 30),
              validateStatus: (_) => true,
              followRedirects: false,
            ),
          ),
      _now = now ?? DateTime.now;

  static String objectPath(Map<String, dynamic> config, String name) {
    final uploadPath = _setting(config['uploadPath']);
    if (uploadPath == null) return _normalizeObjectPath(name);
    return _normalizeObjectPath('$uploadPath/$name');
  }

  /// Builds the exact URL used by the request and by SigV4 signing.
  static S3RequestTarget target({
    required Map<String, dynamic> config,
    required String objectPath,
  }) {
    final accessKey = _setting(config['accessKeyId']);
    final secretKey = _setting(config['secretAccessKey']);
    final bucket = _setting(config['bucket']);
    final endpointInput = _setting(config['endpoint']);
    if (accessKey == null ||
        secretKey == null ||
        bucket == null ||
        endpointInput == null) {
      throw const S3StorageFailure(
        'S3 配置不完整：请填写 Access Key ID、Secret Access Key、Bucket 和 Endpoint',
      );
    }
    final useSsl = _asBool(config['isEnableSSL'], fallback: true);
    final endpoint = S3Endpoint.parse(endpointInput, useSsl: useSsl);
    final endpointHost = endpoint.uri.host.toLowerCase();
    if (endpointHost == 'r2.dev' || endpointHost.endsWith('.r2.dev')) {
      throw const S3StorageFailure(
        'S3 Endpoint 无效：r2.dev 是公开访问域名，上传应填写 <ACCOUNT_ID>.r2.cloudflarestorage.com',
      );
    }
    if (_isSupabaseHost(endpointHost) &&
        !_endsWithSegments(endpoint.basePathSegments, const [
          'storage',
          'v1',
          's3',
        ])) {
      throw const S3StorageFailure(
        'S3 Endpoint 无效：Supabase 地址应包含 /storage/v1/s3',
      );
    }
    final normalizedKey = _normalizeObjectPath(objectPath);
    if (normalizedKey.isEmpty) {
      throw const S3StorageFailure('S3 对象路径不能为空');
    }

    final rawRegion = _setting(config['region']);
    final region = rawRegion ?? _inferRegion(endpoint.uri.host);
    final host = endpointHost;
    final configuredPathStyle = _asBool(
      config['isS3PathStyle'],
      fallback: !_isAmazonHost(host),
    );
    final pathStyle =
        configuredPathStyle ||
        endpoint.basePathSegments.isNotEmpty ||
        _isR2Host(host) ||
        _isSupabaseHost(host) ||
        _isLocalHost(host) ||
        !_validVirtualHostBucket(bucket);

    final keySegments = normalizedKey
        .split('/')
        .where((part) => part.isNotEmpty)
        .toList(growable: false);
    final pathSegments = <String>[
      ...endpoint.basePathSegments,
      if (pathStyle) bucket,
      ...keySegments,
    ];
    final requestHost = pathStyle ? endpoint.uri.host : '$bucket.$host';
    final uri = Uri(
      scheme: endpoint.uri.scheme,
      host: requestHost,
      port: endpoint.uri.hasPort ? endpoint.uri.port : null,
      pathSegments: pathSegments,
    );
    return S3RequestTarget(
      endpoint: endpoint,
      bucket: bucket,
      region: region,
      pathStyle: pathStyle,
      objectKey: normalizedKey,
      uri: uri,
      canonicalPath: '/${pathSegments.map(_awsEncode).join('/')}',
    );
  }

  Future<S3UploadResult> putFile({
    required Map<String, dynamic> config,
    required String path,
    required String objectPath,
    required String contentType,
  }) async {
    final target = S3StorageClient.target(
      config: config,
      objectPath: objectPath,
    );
    final file = File(path);
    try {
      if (!await file.exists()) {
        throw const S3StorageFailure('S3 上传失败：待上传文件不存在');
      }
      final length = await file.length();
      final digest = await sha256.bind(file.openRead()).first;
      return _put(
        target: target,
        config: config,
        body: file.openRead(),
        length: length,
        payloadHash: digest.toString(),
        contentType: contentType,
      );
    } on FileSystemException {
      throw S3StorageFailure(
        'S3 上传失败：无法读取待上传文件',
        diagnosticDetails: {
          ...target.diagnosticDetails,
          'operation': 'upload',
          'network': 'file-read',
        },
      );
    }
  }

  Future<S3UploadResult> putBytes({
    required Map<String, dynamic> config,
    required String objectPath,
    required List<int> bytes,
    required String contentType,
  }) async {
    final target = S3StorageClient.target(
      config: config,
      objectPath: objectPath,
    );
    final data = Uint8List.fromList(bytes);
    return _put(
      target: target,
      config: config,
      body: data,
      length: data.length,
      payloadHash: sha256.convert(data).toString(),
      contentType: contentType,
    );
  }

  Future<S3UploadResult> _put({
    required S3RequestTarget target,
    required Map<String, dynamic> config,
    required Object body,
    required int length,
    required String payloadHash,
    required String contentType,
  }) async {
    final date = _now().toUtc();
    final headers = _signedHeaders(
      target: target,
      accessKey: config['accessKeyId'].toString(),
      secretKey: config['secretAccessKey'].toString(),
      method: 'PUT',
      payloadHash: payloadHash,
      date: date,
      contentType: contentType,
      length: length,
    );
    final response = await _send(
      target: target,
      config: config,
      operation: 'upload',
      method: 'PUT',
      uri: target.uri,
      data: body,
      headers: headers,
    );
    _ensureSuccess(response, target: target, config: config, operation: '上传');
    final etag = response.headers.value('etag');
    return S3UploadResult(url: target.uri.toString(), etag: etag);
  }

  Future<void> deleteObject({
    required Map<String, dynamic> config,
    required String objectPath,
  }) async {
    final target = S3StorageClient.target(
      config: config,
      objectPath: objectPath,
    );
    final date = _now().toUtc();
    final emptyHash = sha256.convert(const <int>[]).toString();
    final headers = _signedHeaders(
      target: target,
      accessKey: config['accessKeyId'].toString(),
      secretKey: config['secretAccessKey'].toString(),
      method: 'DELETE',
      payloadHash: emptyHash,
      date: date,
      contentType: null,
      length: 0,
    );
    final response = await _send(
      target: target,
      config: config,
      operation: 'delete',
      method: 'DELETE',
      uri: target.uri,
      data: null,
      headers: headers,
    );
    _ensureSuccess(response, target: target, config: config, operation: '删除');
  }

  Future<Response<dynamic>> _send({
    required S3RequestTarget target,
    required Map<String, dynamic> config,
    required String operation,
    required String method,
    required Uri uri,
    required Object? data,
    required Map<String, String> headers,
  }) async {
    try {
      return await _dio.requestUri<dynamic>(
        uri,
        data: data,
        options: Options(
          method: method,
          headers: headers,
          contentType: headers['content-type'],
          responseType: ResponseType.plain,
          followRedirects: false,
          validateStatus: (_) => true,
        ),
      );
    } on DioException catch (error) {
      throw _networkFailure(
        error,
        target: target,
        config: config,
        operation: operation,
      );
    } catch (error) {
      throw S3StorageFailure(
        'S3 ${_label(operation)}失败：请求未完成（${error.runtimeType}）',
        diagnosticDetails: {
          ...target.diagnosticDetails,
          'operation': operation,
          'errorType': error.runtimeType.toString(),
        },
      );
    }
  }

  void _ensureSuccess(
    Response<dynamic> response, {
    required S3RequestTarget target,
    required Map<String, dynamic> config,
    required String operation,
  }) {
    final status = response.statusCode ?? 0;
    if (status >= 200 && status < 300) return;
    throw _httpFailure(
      response,
      target: target,
      config: config,
      operation: operation,
      status: status,
    );
  }

  S3StorageFailure _httpFailure(
    Response<dynamic> response, {
    required S3RequestTarget target,
    required Map<String, dynamic> config,
    required String operation,
    required int status,
  }) {
    final body = _responseText(response.data);
    final parsed = _errorFields(body);
    final s3Code = _firstNonEmpty([
      parsed.$1,
      response.headers.value('x-amz-error-code'),
    ]);
    final rawMessage = parsed.$2;
    final secrets = [
      config['accessKeyId']?.toString() ?? '',
      config['secretAccessKey']?.toString() ?? '',
    ];
    final safeMessage = _sanitizeText(rawMessage, secrets, maxLength: 700);
    final requestId = _firstNonEmpty([
      response.headers.value('x-amz-request-id'),
      response.headers.value('x-request-id'),
      response.headers.value('sb-request-id'),
      parsed.$3,
    ]);
    final hostId = response.headers.value('x-amz-id-2');
    final responseRegion = _firstNonEmpty([
      parsed.$4,
      response.headers.value('x-amz-bucket-region'),
    ]);
    final cfRay = response.headers.value('cf-ray');
    final hint = _httpHint(
      status: status,
      code: s3Code,
      responseRegion: responseRegion,
      expectedRegion: target.region,
    );
    final details = <String, dynamic>{
      ...target.diagnosticDetails,
      'operation': operation == '上传' ? 'upload' : 'delete',
      'status': status,
      if (s3Code != null) 's3Code': s3Code,
      if (safeMessage.isNotEmpty) 's3Message': safeMessage,
      if (requestId != null) 'requestId': requestId,
      if (hostId != null) 'hostId': hostId,
      if (responseRegion != null) 'bucketRegion': responseRegion,
      if (cfRay != null) 'cfRay': cfRay,
    };
    final trace = [
      if (requestId != null) 'RequestId: $requestId',
      if (requestId == null && cfRay != null) 'Ray: $cfRay',
    ].join(' · ');
    final code = s3Code == null ? '' : ' $s3Code';
    final server = safeMessage.isEmpty ? '' : '，$safeMessage';
    final suffix = trace.isEmpty ? '' : '（$trace）';
    return S3StorageFailure(
      'S3 $operation失败：HTTP $status$code · $hint$server$suffix',
      diagnosticDetails: details,
    );
  }

  S3StorageFailure _networkFailure(
    DioException error, {
    required S3RequestTarget target,
    required Map<String, dynamic> config,
    required String operation,
  }) {
    final cause = error.error;
    var kind = 'network';
    late String summary;
    if (cause is HandshakeException ||
        cause is TlsException ||
        error.type == DioExceptionType.badCertificate) {
      kind = 'tls';
      summary = 'TLS 握手或证书校验失败，请检查 HTTPS 与 Endpoint';
    } else if (cause is SocketException) {
      final message = cause.message.toLowerCase();
      if (message.contains('failed host lookup') ||
          message.contains('nodename nor servname') ||
          message.contains('name or service not known')) {
        kind = 'dns';
        summary = '无法解析域名 ${target.endpoint.uri.host}，请检查 Endpoint 拼写';
      } else if (message.contains('refused')) {
        kind = 'connection-refused';
        summary =
            '${target.endpoint.uri.host}:${target.uri.port} 拒绝连接，请检查 Endpoint 和端口';
      } else if (message.contains('reset')) {
        kind = 'connection-reset';
        summary = '连接被服务端中断';
      } else {
        summary = '网络连接失败（${cause.osError?.message ?? cause.message}）';
      }
    } else if (error.type == DioExceptionType.connectionTimeout) {
      kind = 'connect-timeout';
      summary = '连接 ${target.endpoint.uri.host} 超时，请检查 Endpoint 和网络';
    } else if (error.type == DioExceptionType.sendTimeout) {
      kind = 'send-timeout';
      summary = '发送请求超时';
    } else if (error.type == DioExceptionType.receiveTimeout) {
      kind = 'receive-timeout';
      summary = '等待服务端响应超时';
    } else if (error.type == DioExceptionType.cancel) {
      kind = 'cancelled';
      summary = '请求已取消';
    } else {
      summary = '网络请求失败（${error.type.name}）';
    }
    final unknownResult =
        operation == 'upload' &&
        const {
          'send-timeout',
          'receive-timeout',
          'connection-reset',
        }.contains(kind);
    final details = <String, dynamic>{
      ...target.diagnosticDetails,
      'operation': operation,
      'network': kind,
      if (cause is SocketException && cause.osError != null)
        'osCode': cause.osError!.errorCode,
    };
    final safeMessage = _sanitizeText(error.message ?? '', [
      config['accessKeyId']?.toString() ?? '',
      config['secretAccessKey']?.toString() ?? '',
    ], maxLength: 500);
    if (safeMessage.isNotEmpty) details['networkMessage'] = safeMessage;
    return S3StorageFailure(
      'S3 ${_label(operation)}失败：$summary${unknownResult ? '。上传结果未知，请先检查图床，避免重复上传' : ''}',
      diagnosticDetails: details,
    );
  }

  /// The endpoint permits optional `urlTemplate`-style composition, so it is
  /// useful to keep this helper public for settings validation and tests.
  static String? normalizeCustomUrl(Object? value) {
    final raw = _setting(value);
    if (raw == null) return null;
    return raw.startsWith(RegExp(r'https?://')) ? raw : 'https://$raw';
  }

  static String publicUrl(String customUrl, String objectPath) {
    final base = customUrl.replaceAll(RegExp(r'/+$'), '');
    final encoded = _normalizeObjectPath(
      objectPath,
    ).split('/').map(_awsEncode).join('/');
    return '$base/$encoded';
  }
}

String _label(String operation) => operation == 'upload' ? '上传' : '删除';

String? _setting(Object? value) {
  if (value == null) return null;
  final text = value.toString().trim();
  if (text.isEmpty ||
      text == 'None' ||
      text == 'undetermined' ||
      text == 'null') {
    return null;
  }
  return text;
}

bool _asBool(Object? value, {required bool fallback}) {
  if (value is bool) return value;
  if (value == null) return fallback;
  final text = value.toString().trim().toLowerCase();
  if (text == 'true' || text == '1') return true;
  if (text == 'false' || text == '0') return false;
  return fallback;
}

String _normalizeObjectPath(String value) => value
    .trim()
    .replaceAll(RegExp(r'/+'), '/')
    .replaceAll(RegExp(r'^/+|/+$'), '');

bool _isR2Host(String host) =>
    host == 'r2.cloudflarestorage.com' ||
    host.endsWith('.r2.cloudflarestorage.com');

bool _isSupabaseHost(String host) =>
    host.endsWith('.supabase.co') || host.endsWith('.supabase.in');

bool _isAmazonHost(String host) =>
    host == 'amazonaws.com' ||
    host.endsWith('.amazonaws.com') ||
    host == 'amazonaws.com.cn' ||
    host.endsWith('.amazonaws.com.cn');

bool _isLocalHost(String host) =>
    host == 'localhost' || InternetAddress.tryParse(host) != null;

bool _endsWithSegments(List<String> value, List<String> suffix) {
  if (value.length < suffix.length) return false;
  final offset = value.length - suffix.length;
  for (var i = 0; i < suffix.length; i++) {
    if (value[offset + i].toLowerCase() != suffix[i]) return false;
  }
  return true;
}

bool _validVirtualHostBucket(String bucket) =>
    RegExp(r'^[a-z0-9][a-z0-9-]*[a-z0-9]$').hasMatch(bucket);

String _inferRegion(String hostInput) {
  final host = hostInput.toLowerCase();
  if (_isR2Host(host)) return 'auto';
  if (_isSupabaseHost(host)) return 'us-east-1';
  final match = RegExp(
    r'(?:^|\.)s3(?:[.-])([a-z0-9-]+)\.amazonaws\.com(?:\.cn)?$',
  ).firstMatch(host);
  if (match != null && match.group(1) != 'amazonaws') {
    return match.group(1)!;
  }
  return 'us-east-1';
}

String _uriAuthority(Uri uri) {
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  final defaultPort = uri.scheme == 'https' ? 443 : 80;
  return uri.hasPort && uri.port != defaultPort ? '$host:${uri.port}' : host;
}

String _awsEncode(String input) {
  final bytes = utf8.encode(input);
  final out = StringBuffer();
  for (final byte in bytes) {
    final allowed =
        (byte >= 0x41 && byte <= 0x5A) ||
        (byte >= 0x61 && byte <= 0x7A) ||
        (byte >= 0x30 && byte <= 0x39) ||
        byte == 0x2D ||
        byte == 0x2E ||
        byte == 0x5F ||
        byte == 0x7E;
    if (allowed) {
      out.writeCharCode(byte);
    } else {
      out.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return out.toString();
}

Map<String, String> _signedHeaders({
  required S3RequestTarget target,
  required String accessKey,
  required String secretKey,
  required String method,
  required String payloadHash,
  required DateTime date,
  required String? contentType,
  required int length,
}) {
  final amzDate = _amzDate(date);
  final dateStamp = amzDate.substring(0, 8);
  final canonicalHeaders = <String, String>{
    'host': target.authority,
    'x-amz-content-sha256': payloadHash,
    'x-amz-date': amzDate,
  };
  final keys = canonicalHeaders.keys.toList()..sort();
  final canonical =
      '${method.toUpperCase()}\n'
      '${target.canonicalPath}\n'
      '\n'
      '${keys.map((key) => '$key:${canonicalHeaders[key]}\n').join()}'
      '\n'
      '${keys.join(';')}\n'
      '$payloadHash';
  final scope = '$dateStamp/${target.region}/s3/aws4_request';
  final stringToSign =
      'AWS4-HMAC-SHA256\n$amzDate\n$scope\n'
      '${sha256.convert(utf8.encode(canonical)).toString()}';
  final signingKey = _signingKey(dateStamp, target.region, secretKey);
  final signature = Hmac(
    sha256,
    signingKey,
  ).convert(utf8.encode(stringToSign)).toString();
  final authorization =
      'AWS4-HMAC-SHA256 Credential=$accessKey/$scope, '
      'SignedHeaders=${keys.join(';')}, Signature=$signature';
  return {
    'host': target.authority,
    'x-amz-content-sha256': payloadHash,
    'x-amz-date': amzDate,
    'authorization': authorization,
    if (contentType != null) 'content-type': contentType,
    'content-length': '$length',
  };
}

List<int> _signingKey(String dateStamp, String region, String secretKey) {
  List<int> hmac(List<int> key, String data) =>
      Hmac(sha256, key).convert(utf8.encode(data)).bytes;
  final dateKey = hmac(utf8.encode('AWS4$secretKey'), dateStamp);
  final regionKey = hmac(dateKey, region);
  final serviceKey = hmac(regionKey, 's3');
  return hmac(serviceKey, 'aws4_request');
}

String _amzDate(DateTime date) {
  String two(int value) => value.toString().padLeft(2, '0');
  final utc = date.toUtc();
  return '${utc.year.toString().padLeft(4, '0')}${two(utc.month)}${two(utc.day)}'
      'T${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z';
}

String _responseText(Object? data) {
  if (data == null) return '';
  if (data is String) {
    return data.length > 65536 ? data.substring(0, 65536) : data;
  }
  if (data is List<int>) {
    try {
      final text = utf8.decode(data, allowMalformed: true);
      return text.length > 65536 ? text.substring(0, 65536) : text;
    } catch (_) {
      return '';
    }
  }
  return data.toString();
}

(String?, String, String?, String?) _errorFields(String body) {
  String? code = _xmlTag(body, 'Code');
  String? message = _xmlTag(body, 'Message');
  String? requestId = _xmlTag(body, 'RequestId');
  String? region = _xmlTag(body, 'Region');
  if (message == null && body.trimLeft().startsWith('{')) {
    try {
      final data = jsonDecode(body);
      if (data is Map) {
        code ??= _firstNonEmpty([
          data['code'],
          data['error'],
          data['statusCode'],
        ]);
        message ??= _firstNonEmpty([data['message'], data['errorMessage']]);
        requestId ??= _firstNonEmpty([data['requestId'], data['request_id']]);
        region ??= _firstNonEmpty([data['region'], data['Region']]);
      }
    } catch (_) {
      /* Not JSON. */
    }
  }
  return (code, message ?? '', requestId, region);
}

String? _xmlTag(String body, String tag) {
  final match = RegExp(
    '<$tag(?:\\s[^>]*)?>(.*?)</$tag>',
    caseSensitive: false,
    dotAll: true,
  ).firstMatch(body);
  if (match == null) return null;
  return _decodeXmlEntities(match.group(1)!.trim());
}

String _decodeXmlEntities(String value) {
  var result = value
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'");
  result = result.replaceAllMapped(
    RegExp(r'&#x([0-9a-f]+);', caseSensitive: false),
    (match) {
      try {
        return String.fromCharCode(int.parse(match.group(1)!, radix: 16));
      } catch (_) {
        return match.group(0)!;
      }
    },
  );
  result = result.replaceAllMapped(RegExp(r'&#([0-9]+);'), (match) {
    try {
      return String.fromCharCode(int.parse(match.group(1)!));
    } catch (_) {
      return match.group(0)!;
    }
  });
  return result;
}

String? _firstNonEmpty(Iterable<Object?> values) {
  for (final value in values) {
    if (value == null) continue;
    final text = value.toString().trim();
    if (text.isNotEmpty && text.toLowerCase() != 'null') return text;
  }
  return null;
}

String _sanitizeText(
  String value,
  List<String> secrets, {
  required int maxLength,
}) {
  var result = value;
  final sorted = secrets.where((s) => s.isNotEmpty).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final secret in sorted) {
    for (final form in {
      secret,
      Uri.encodeComponent(secret),
      base64Encode(utf8.encode(secret)),
    }) {
      result = result.replaceAll(form, '[REDACTED]');
    }
  }
  result = result
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  result = HeroDiagnostics.redact(result).toString();
  return result.length > maxLength
      ? '${result.substring(0, maxLength)}…'
      : result;
}

String _httpHint({
  required int status,
  required String? code,
  required String? responseRegion,
  required String expectedRegion,
}) {
  final lower = code?.toLowerCase() ?? '';
  if (responseRegion != null &&
      responseRegion.isNotEmpty &&
      responseRegion != expectedRegion) {
    return 'Bucket 所在区域为 $responseRegion，请把 Region 改为该值';
  }
  if (lower.contains('invalidaccesskeyid')) return 'Access Key ID 无效或已停用';
  if (lower.contains('signaturedoesnotmatch') ||
      lower.contains('invalidsignature')) {
    return '请核对 Secret Access Key、Region 和 Endpoint';
  }
  if (lower.contains('authorizationheadermalformed') ||
      lower.contains('invalidregion') ||
      lower.contains('permanentredirect') ||
      lower.contains('redirect')) {
    return 'Endpoint 与 Region 不匹配';
  }
  if (lower.contains('accesdenied') || lower.contains('accessdenied')) {
    return '凭据没有该 Bucket 的访问权限，请检查对象存储权限';
  }
  if (lower.contains('nosuchbucket')) {
    return 'Bucket 不存在，或 Endpoint / 账号 ID 填错';
  }
  if (lower.contains('nosuchkey')) return '云端对象不存在，可能已被删除';
  if (lower.contains('requesttimetooskewed')) {
    return '设备时间偏差过大，请校准系统时间';
  }
  if (lower.contains('notimplemented') ||
      lower.contains('invalidrequest') ||
      lower.contains('xamzcontentsha256mismatch')) {
    return 'Endpoint、Region 或 path-style 与 S3 协议不兼容';
  }
  if (lower.contains('invalidchecksum') || lower.contains('baddigest')) {
    return '请求校验值不被对象存储接受，请检查 Endpoint 是否为 S3 接口';
  }
  if (status == 301 || status == 302 || status == 307 || status == 308) {
    return 'Endpoint 发生了重定向，请核对服务商提供的 S3 Endpoint 和 Region';
  }
  if (status == 401 || status == 403) {
    return '凭据、签名或服务端权限拒绝了请求';
  }
  if (status == 404) return 'Endpoint 路径、Bucket 或账号 ID 可能填错';
  if (status >= 500) return '对象存储服务端异常，请稍后重试';
  return '请求被对象存储拒绝';
}
