import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../diagnostics.dart';
import '../models.dart';
import 'plugin_protocol.dart';

class PluginPermissions {
  final List<String> networkHosts;
  final bool readSelectedFile, allowInsecureHttp, deleteUploadedFile;
  const PluginPermissions({
    required this.networkHosts,
    required this.readSelectedFile,
    required this.allowInsecureHttp,
    this.deleteUploadedFile = false,
  });
  factory PluginPermissions.fromJson(
    Object? value, {
    int schemaVersion = 1,
    bool hasDelete = false,
  }) {
    if (value is! Map) throw const HeroFailure('缺少 permissions');
    pluginKeys(value, {
      'network',
      'readSelectedFile',
      'allowInsecureHttp',
      if (schemaVersion == 2) 'deleteUploadedFile',
    }, 'permissions');
    final hosts = value['network'];
    if (hosts is! List ||
        hosts.isEmpty ||
        hosts.length > 16 ||
        hosts.any((h) => h is! String)) {
      throw const HeroFailure('network 需要 1–16 个主机');
    }
    for (final flag in [
      'readSelectedFile',
      'allowInsecureHttp',
      'deleteUploadedFile',
    ]) {
      if (value.containsKey(flag) && value[flag] is! bool) {
        throw HeroFailure('$flag 必须是布尔值');
      }
    }
    final result = hosts
        .cast<String>()
        .map(
          (s) => schemaVersion == 2 && s.startsWith('config.')
              ? s
              : s.toLowerCase(),
        )
        .toList();
    for (final host in result) {
      final configured =
          schemaVersion == 2 &&
          RegExp(r'^config\.[A-Za-z][A-Za-z0-9_]{0,39}$').hasMatch(host);
      if (schemaVersion == 2 && (host == '*' || host.startsWith('*.')) ||
          !configured &&
              host != '*' &&
              !RegExp(r'^(\*\.)?[a-z0-9.-]+$').hasMatch(host)) {
        throw const HeroFailure('网络主机权限无效，v2 不支持通配主机');
      }
    }
    if (value['readSelectedFile'] != true) {
      throw const HeroFailure('上传插件需要 readSelectedFile');
    }
    return PluginPermissions(
      networkHosts: result,
      readSelectedFile: true,
      allowInsecureHttp: value['allowInsecureHttp'] == true,
      deleteUploadedFile: schemaVersion == 1
          ? hasDelete
          : value['deleteUploadedFile'] == true,
    );
  }
  Map<String, dynamic> toJson() => {
    'network': networkHosts,
    'readSelectedFile': readSelectedFile,
    'allowInsecureHttp': allowInsecureHttp,
    if (deleteUploadedFile) 'deleteUploadedFile': true,
  };
  bool allowsHost(String host) => networkHosts.any(
    (h) =>
        h == '*' ||
        h == host.toLowerCase() ||
        h.startsWith('*.') && host.toLowerCase().endsWith(h.substring(1)),
  );
}

class PluginConditionalJsonField {
  final String key, config, substring;
  final bool negate;
  final Object? value;

  const PluginConditionalJsonField({
    required this.key,
    required this.config,
    required this.substring,
    required this.negate,
    required this.value,
  });

  factory PluginConditionalJsonField.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const HeroFailure('body.conditionalFields 项必须是对象');
    }
    pluginKeys(raw, {'key', 'value', 'when'}, 'body.conditionalFields');
    final key = raw['key'];
    if (key is! String ||
        key.isEmpty ||
        key.length > 128 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(key)) {
      throw const HeroFailure('body.conditionalFields.key 无效');
    }
    if (!raw.containsKey('value')) {
      throw const HeroFailure('body.conditionalFields.value 缺失');
    }
    final when = raw['when'];
    if (when is! Map) {
      throw const HeroFailure('body.conditionalFields.when 必须是对象');
    }
    pluginKeys(when, {
      'config',
      'contains',
      'notContains',
    }, 'body.conditionalFields.when');
    final config = when['config'];
    final contains = when['contains'];
    final notContains = when['notContains'];
    if (config is! String ||
        !RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,39}$').hasMatch(config) ||
        (contains == null) == (notContains == null)) {
      throw const HeroFailure('body.conditionalFields.when 条件无效');
    }
    final substring = contains ?? notContains;
    if (substring is! String || substring.isEmpty || substring.length > 256) {
      throw const HeroFailure('body.conditionalFields.when 匹配文本无效');
    }
    return PluginConditionalJsonField(
      key: key,
      config: config,
      substring: substring,
      negate: notContains != null,
      value: raw['value'],
    );
  }

  bool matches(Map<String, dynamic> configValues) {
    final source = configValues[config];
    if (source is! String) {
      throw HeroFailure('插件条件字段需要文本配置：$config');
    }
    final contains = source.contains(substring);
    return negate ? !contains : contains;
  }

  Map<String, dynamic> toJson() => {
    'key': key,
    'value': value,
    'when': {
      'config': config,
      if (negate) 'notContains': substring else 'contains': substring,
    },
  };
}

class PluginBodySpec {
  final String type, fileField;
  final Map<String, dynamic> fields;
  final List<PluginConditionalJsonField> conditionalFields;

  const PluginBodySpec({
    required this.type,
    required this.fileField,
    required this.fields,
    this.conditionalFields = const [],
  });

  factory PluginBodySpec.fromJson(Object? value, {required bool upload}) {
    if (value == null && !upload) {
      return const PluginBodySpec(type: 'none', fileField: 'file', fields: {});
    }
    if (value is! Map) throw const HeroFailure('插件请求 body 必须是对象');
    pluginKeys(value, {
      'type',
      'fileField',
      'fields',
      'conditionalFields',
    }, 'body');
    final type = value['type']?.toString() ?? 'multipart';
    if (!['multipart', 'json', 'form', 'binary', 'none'].contains(type)) {
      throw HeroFailure('不支持的插件请求体类型：$type');
    }
    final fields = value['fields'];
    if (fields != null && fields is! Map) {
      throw const HeroFailure('插件请求 body.fields 必须是对象');
    }
    if (fields is Map && fields.keys.any((key) => key is! String)) {
      throw const HeroFailure('插件请求 body.fields 的键必须是文本');
    }
    final conditional = value['conditionalFields'];
    if (value.containsKey('conditionalFields') && type != 'json') {
      throw const HeroFailure('conditionalFields 仅支持 JSON 请求体');
    }
    if (value.containsKey('conditionalFields') &&
        (conditional is! List ||
            conditional.isEmpty ||
            conditional.length > 32)) {
      throw const HeroFailure('body.conditionalFields 必须包含 1–32 项');
    }
    final conditionalFields = conditional == null
        ? <PluginConditionalJsonField>[]
        : (conditional as List)
              .map<PluginConditionalJsonField>(
                PluginConditionalJsonField.fromJson,
              )
              .toList();
    final usedKeys = <String>{if (fields is Map) ...fields.keys.cast<String>()};
    for (final entry in conditionalFields) {
      if (!usedKeys.add(entry.key)) {
        throw HeroFailure('body.conditionalFields 字段重复：${entry.key}');
      }
    }
    return PluginBodySpec(
      type: type,
      fileField: value['fileField']?.toString().trim().isNotEmpty == true
          ? value['fileField'].toString().trim()
          : 'file',
      fields: fields == null ? const {} : Map<String, dynamic>.from(fields),
      conditionalFields: conditionalFields,
    );
  }

  Map<String, dynamic> toJson() => {
    'type': type,
    if (type == 'multipart') 'fileField': fileField,
    if (fields.isNotEmpty) 'fields': fields,
    if (conditionalFields.isNotEmpty)
      'conditionalFields': conditionalFields
          .map((item) => item.toJson())
          .toList(),
  };
}

class PluginResponseSpec extends PluginResponseRules {
  final String urlPath;
  final String? thumbnailPath,
      deleteKeyPath,
      deleteUrlPath,
      urlTemplate,
      thumbnailTemplate;
  const PluginResponseSpec({
    required this.urlPath,
    required this.thumbnailPath,
    required this.deleteKeyPath,
    this.deleteUrlPath,
    this.urlTemplate,
    this.thumbnailTemplate,
    required super.successStatuses,
    super.success,
    super.errorMessagePath,
    super.errorCodePath,
  });
  factory PluginResponseSpec.fromJson(Object? value, {int schemaVersion = 1}) {
    final rules = PluginResponseRules.fromJson(
      value,
      upload: true,
      schemaVersion: schemaVersion,
    );
    final json = value as Map;
    String? path(String key, {bool required = false}) {
      final v = json[key];
      if (v == null && !required) return null;
      if (v is! String || !validPluginPath(v)) {
        throw HeroFailure('response.$key 路径无效');
      }
      return v;
    }

    String? template(String key) {
      final v = json[key];
      if (v == null) return null;
      if (v is! String ||
          v.trim().isEmpty ||
          v.length > 16384 ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(v)) {
        throw HeroFailure('response.$key 模板无效');
      }
      return v;
    }

    final thumbnailPath = path('thumbnail');
    final thumbnailTemplate = template('thumbnailTemplate');
    if (thumbnailTemplate != null && thumbnailPath == null) {
      throw const HeroFailure('response.thumbnailTemplate 需要同时声明 thumbnail 路径');
    }
    return PluginResponseSpec(
      urlPath: path('url', required: true)!,
      thumbnailPath: thumbnailPath,
      deleteKeyPath: path('deleteKey'),
      deleteUrlPath: path('deleteUrl'),
      urlTemplate: template('urlTemplate'),
      thumbnailTemplate: thumbnailTemplate,
      successStatuses: rules.successStatuses,
      success: rules.success,
      errorMessagePath: rules.errorMessagePath,
      errorCodePath: rules.errorCodePath,
    );
  }
  @override
  Map<String, dynamic> toJson() => {
    ...super.toJson(),
    'url': urlPath,
    if (thumbnailPath != null) 'thumbnail': thumbnailPath,
    if (deleteKeyPath != null) 'deleteKey': deleteKeyPath,
    if (deleteUrlPath != null) 'deleteUrl': deleteUrlPath,
    if (urlTemplate != null) 'urlTemplate': urlTemplate,
    if (thumbnailTemplate != null) 'thumbnailTemplate': thumbnailTemplate,
  };
}

class PluginPrepareSpec {
  final String id;
  final PluginRequestSpec request;
  final PluginCacheSpec? cache;
  const PluginPrepareSpec(this.id, this.request, this.cache);
  factory PluginPrepareSpec.fromJson(Object? value) {
    if (value is! Map) throw const HeroFailure('prepare 步骤必须是对象');
    final id = value['id'];
    if (id is! String ||
        !RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,39}$').hasMatch(id)) {
      throw const HeroFailure('prepare.id 无效');
    }
    final request = PluginRequestSpec.fromJson(
      Map<String, dynamic>.from(value)
        ..remove('id')
        ..remove('cache'),
      upload: false,
      prepare: true,
      schemaVersion: 2,
    );
    if (request.responseRules.exports.isEmpty) {
      throw const HeroFailure('前置请求必须明确导出变量');
    }
    if (request.refreshCredentials != null) {
      throw const HeroFailure('前置请求不能触发上传重试');
    }
    return PluginPrepareSpec(
      id,
      request,
      value['cache'] == null ? null : PluginCacheSpec.fromJson(value['cache']),
    );
  }
  Map<String, dynamic> toJson() => {
    'id': id,
    ...request.toJson(),
    if (cache != null) 'cache': cache!.toJson(),
  };
}

class PluginAuthMode {
  final String id, label;
  final List<HostField> fields;
  final List<PluginPrepareSpec> prepare;
  final PluginRequestSpec upload;
  final PluginRequestSpec? delete;

  const PluginAuthMode({
    required this.id,
    required this.label,
    required this.fields,
    required this.prepare,
    required this.upload,
    required this.delete,
  });

  factory PluginAuthMode.fromJson(Object? value, {required int schemaVersion}) {
    if (schemaVersion != 2) {
      throw const HeroFailure('authModes 仅支持 http-v2');
    }
    if (value is! Map) throw const HeroFailure('authModes 项必须是对象');
    pluginKeys(value, {
      'id',
      'label',
      'config',
      'prepare',
      'upload',
      'delete',
    }, 'authModes');
    final id = value['id']?.toString().trim() ?? '';
    if (!RegExp(r'^[a-z][a-z0-9-]{0,31}$').hasMatch(id)) {
      throw const HeroFailure('authModes.id 无效');
    }
    final label = _requiredString(
      Map<String, dynamic>.from(value),
      'label',
      max: 40,
    );
    final rawFields = value['config'];
    if (rawFields is! List || rawFields.length > 20) {
      throw const HeroFailure('authModes.config 必须是字段数组，最多 20 项');
    }
    final fields = <HostField>[];
    final keys = <String>{};
    for (final item in rawFields) {
      if (item is! Map) throw const HeroFailure('鉴权方式配置字段必须是对象');
      pluginKeys(item, {
        'key',
        'label',
        'type',
        'hint',
        'required',
        'default',
        'options',
        'role',
        'input',
      }, '鉴权方式配置字段');
      if (item.containsKey('required') && item['required'] is! bool) {
        throw const HeroFailure('配置字段 required 必须是布尔值');
      }
      final role = item['role']?.toString().trim();
      if (role != null && !RegExp(r'^[a-z][a-z0-9-]{0,23}$').hasMatch(role)) {
        throw HeroFailure('配置字段 role 无效：$role');
      }
      final key = item['key']?.toString().trim() ?? '';
      if (!RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,39}$').hasMatch(key) ||
          !keys.add(key)) {
        throw HeroFailure('鉴权方式配置字段键无效或重复：$key');
      }
      final type = item['type']?.toString() ?? 'text';
      if (!['text', 'secret', 'toggle', 'select'].contains(type)) {
        throw HeroFailure('插件字段 $key 使用了不支持的类型：$type');
      }
      final input = _fieldInput(item['input'], key, type);
      final options = (item['options'] as List?)
          ?.map((option) => option.toString())
          .toList();
      if (type == 'select' && (options == null || options.isEmpty)) {
        throw HeroFailure('插件字段 $key 的 select 缺少 options');
      }
      Object? defaultValue = item['default'];
      if (type == 'toggle') defaultValue = defaultValue == true;
      fields.add(
        HostField(
          key,
          _requiredString(Map<String, dynamic>.from(item), 'label', max: 50),
          hint: item['hint']?.toString() ?? '',
          required: item['required'] == true,
          secret: type == 'secret',
          role: role,
          inputPattern: input?.pattern,
          inputMessage: input?.message,
          defaultValue: defaultValue,
          choices: type == 'select' ? options : null,
        ),
      );
    }
    final rawPrepare = value['prepare'] ?? [];
    if (rawPrepare is! List || rawPrepare.length > 4) {
      throw const HeroFailure('鉴权方式最多 4 个前置请求');
    }
    final prepare = rawPrepare.map(PluginPrepareSpec.fromJson).toList();
    final upload = PluginRequestSpec.fromJson(
      value['upload'],
      upload: true,
      schemaVersion: 2,
    );
    final delete = value['delete'] == null
        ? null
        : PluginRequestSpec.fromJson(
            value['delete'],
            upload: false,
            schemaVersion: 2,
          );
    if (delete != null && delete.refreshCredentials != null) {
      throw const HeroFailure('删除操作不能自动重试');
    }
    return PluginAuthMode(
      id: id,
      label: label,
      fields: fields,
      prepare: prepare,
      upload: upload,
      delete: delete,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'config': fields
        .map(
          (field) => {
            'key': field.key,
            'label': field.label,
            'type': field.isToggle
                ? 'toggle'
                : field.choices != null
                ? 'select'
                : field.secret
                ? 'secret'
                : 'text',
            if (field.hint.isNotEmpty) 'hint': field.hint,
            if (field.required) 'required': true,
            if (field.role != null) 'role': field.role,
            if (field.inputPattern != null)
              'input': {
                'allow': field.inputPattern,
                if (field.inputMessage != null) 'message': field.inputMessage,
              },
            if (field.defaultValue != null) 'default': field.defaultValue,
            if (field.choices != null) 'options': field.choices,
          },
        )
        .toList(),
    if (prepare.isNotEmpty)
      'prepare': prepare.map((step) => step.toJson()).toList(),
    'upload': upload.toJson(),
    if (delete != null) 'delete': delete!.toJson(),
  };
}

class PluginRequestSpec {
  final String method, url;
  final Map<String, dynamic> headers, query;
  final Map<int, String> errorMessages;
  final PluginBodySpec body;
  final PluginResponseSpec? response;
  final PluginResponseRules responseRules;
  final PluginCredentialRefresh? refreshCredentials;
  final List<String> credentialSteps;
  final bool followRedirects;
  final int timeoutSeconds, maxRedirects;
  const PluginRequestSpec({
    required this.method,
    required this.url,
    required this.headers,
    required this.query,
    required this.errorMessages,
    required this.body,
    required this.response,
    required this.responseRules,
    required this.followRedirects,
    required this.timeoutSeconds,
    this.maxRedirects = 5,
    this.refreshCredentials,
    this.credentialSteps = const [],
  });
  factory PluginRequestSpec.fromJson(
    Object? value, {
    required bool upload,
    bool prepare = false,
    int schemaVersion = 1,
  }) {
    if (value is! Map) throw const HeroFailure('请求必须是对象');
    pluginKeys(value, {
      'method',
      'url',
      'headers',
      'query',
      'errors',
      'body',
      'response',
      'followRedirects',
      'timeoutSeconds',
      if (schemaVersion == 2) 'credentials',
      if (schemaVersion == 2) ...['maxRedirects', 'refreshCredentials'],
    }, '请求');
    final method = (value['method']?.toString() ?? (prepare ? 'GET' : 'POST'))
        .toUpperCase();
    final methods = prepare
        ? ['GET', 'HEAD', 'POST']
        : upload
        ? ['POST', 'PUT', 'PATCH']
        : ['POST', 'DELETE', 'GET'];
    if (!methods.contains(method)) throw const HeroFailure('请求方法不受支持');
    final url = value['url'];
    if (url is! String || url.isEmpty || url.length > 16384) {
      throw const HeroFailure('请求 URL 无效');
    }
    Map<String, dynamic> object(String key) {
      if (value[key] == null) return {};
      if (value[key] is! Map || (value[key] as Map).length > 64) {
        throw HeroFailure('$key 必须是对象，最多 64 项');
      }
      return Map<String, dynamic>.from(value[key]);
    }

    final headers = object('headers'),
        query = object('query'),
        errors = object('errors');
    for (final key in headers.keys) {
      if (!RegExp(r'^[A-Za-z][A-Za-z0-9-]{0,63}$').hasMatch(key) ||
          {
            'host',
            'content-length',
            'proxy-authorization',
            'proxy-connection',
            'connection',
            'transfer-encoding',
            'upgrade',
          }.contains(key.toLowerCase())) {
        throw HeroFailure('插件不能设置 $key 请求头');
      }
    }
    final timeout = value['timeoutSeconds'] ?? 60,
        max = value['maxRedirects'] ?? 5;
    if (timeout is! int ||
        timeout < 5 ||
        timeout > 300 ||
        max is! int ||
        max < 0 ||
        max > 5) {
      throw const HeroFailure('请求超时或重定向次数无效');
    }
    if (value.containsKey('followRedirects') &&
        value['followRedirects'] is! bool) {
      throw const HeroFailure('followRedirects 必须是布尔值');
    }
    final credentials = value['credentials'];
    final credentialSteps = <String>[];
    if (credentials != null) {
      if (upload || prepare) {
        throw const HeroFailure('credentials 仅用于删除请求');
      }
      if (credentials is! Map) throw const HeroFailure('credentials 必须是对象');
      pluginKeys(credentials, {'steps'}, 'credentials');
      final steps = credentials['steps'];
      if (steps is! List ||
          steps.isEmpty ||
          steps.length > 4 ||
          steps.any(
            (id) =>
                id is! String ||
                !RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,39}$').hasMatch(id),
          ) ||
          steps.toSet().length != steps.length) {
        throw const HeroFailure('credentials.steps 需要 1–4 个唯一前置步骤 ID');
      }
      credentialSteps.addAll(steps.cast<String>());
    }
    final body = PluginBodySpec.fromJson(value['body'], upload: upload);
    if (body.conditionalFields.isNotEmpty && (!prepare || schemaVersion != 2)) {
      throw const HeroFailure('conditionalFields 仅用于 http-v2 前置请求');
    }
    if (!upload && ['multipart', 'binary'].contains(body.type)) {
      throw const HeroFailure('前置和删除操作不能发送文件');
    }
    if (['GET', 'HEAD'].contains(method) && body.type != 'none') {
      throw const HeroFailure('GET/HEAD 不能带请求体');
    }
    if (body.type == 'multipart' && body.fields.containsKey(body.fileField)) {
      throw const HeroFailure('不能覆盖文件字段');
    }
    final response = upload
        ? PluginResponseSpec.fromJson(
            value['response'],
            schemaVersion: schemaVersion,
          )
        : null;
    final rules =
        response ??
        PluginResponseRules.fromJson(
          value['response'],
          upload: false,
          schemaVersion: schemaVersion,
        );
    if (!prepare && rules.exports.isNotEmpty) {
      throw const HeroFailure('导出字段仅用于前置请求');
    }
    final errorMessages = <int, String>{};
    for (final entry in errors.entries) {
      final status = int.tryParse(entry.key);
      if (status == null ||
          status < 100 ||
          status > 599 ||
          entry.value is! String ||
          (entry.value as String).isEmpty) {
        throw const HeroFailure('errors 状态码或提示无效');
      }
      errorMessages[status] = entry.value as String;
    }
    return PluginRequestSpec(
      method: method,
      url: url,
      headers: headers,
      query: query,
      errorMessages: errorMessages,
      body: body,
      response: response,
      responseRules: rules,
      followRedirects: value['followRedirects'] == true,
      timeoutSeconds: timeout,
      maxRedirects: max,
      refreshCredentials: value['refreshCredentials'] == null
          ? null
          : PluginCredentialRefresh.fromJson(value['refreshCredentials']),
      credentialSteps: List.unmodifiable(credentialSteps),
    );
  }
  Map<String, dynamic> toJson() => {
    'method': method,
    'url': url,
    if (headers.isNotEmpty) 'headers': headers,
    if (query.isNotEmpty) 'query': query,
    'followRedirects': followRedirects,
    if (timeoutSeconds != 60) 'timeoutSeconds': timeoutSeconds,
    if (maxRedirects != 5) 'maxRedirects': maxRedirects,
    if (errorMessages.isNotEmpty)
      'errors': errorMessages.map((k, v) => MapEntry('$k', v)),
    if (body.type != 'none') 'body': body.toJson(),
    'response': responseRules.toJson(),
    if (credentialSteps.isNotEmpty) 'credentials': {'steps': credentialSteps},
    if (refreshCredentials != null)
      'refreshCredentials': refreshCredentials!.toJson(),
  };
}

class PicoraPluginManifest {
  final int schemaVersion;
  final String id, name, version, description, author;
  final String? homepage;
  final String mark;
  final Color color;
  final PluginPermissions permissions;
  final List<HostField> fields;
  final PluginRequestSpec upload;
  final PluginRequestSpec? delete;
  final List<PluginPrepareSpec> prepare;
  final List<String> requires;
  final List<PluginAuthMode> authModes;
  final Map<String, Uint8List> resources;

  const PicoraPluginManifest({
    required this.schemaVersion,
    required this.id,
    required this.name,
    required this.version,
    required this.description,
    required this.author,
    required this.homepage,
    required this.mark,
    required this.color,
    required this.permissions,
    required this.fields,
    required this.upload,
    required this.delete,
    this.resources = const {},
    this.prepare = const [],
    this.requires = const [],
    this.authModes = const [],
  });

  String get hostId => 'plugin.$id';
  PluginAuthMode? authMode(String? id) {
    for (final mode in authModes) {
      if (mode.id == id) return mode;
    }
    return null;
  }

  List<HostField> get allFields => [
    ...fields,
    ...authModes.expand((mode) => mode.fields),
  ];

  factory PicoraPluginManifest.parse(String source) {
    Object? decoded;
    try {
      decoded = jsonDecode(source);
    } on FormatException catch (error) {
      throw HeroFailure('插件 JSON 无效：${error.message}');
    }
    if (decoded is! Map) throw const HeroFailure('插件清单必须是 JSON 对象');
    return PicoraPluginManifest.fromJson(Map<String, dynamic>.from(decoded));
  }

  factory PicoraPluginManifest.fromJson(
    Map<String, dynamic> json, {
    Map<String, Uint8List> resources = const {},
  }) {
    validatePluginProgram(json);
    final schemaVersion = json['schemaVersion'];
    if (schemaVersion is! int || !{1, 2}.contains(schemaVersion)) {
      throw const HeroFailure('仅支持 schemaVersion 1 / 2');
    }
    pluginKeys(json, {
      'schemaVersion',
      'id',
      'name',
      'version',
      'description',
      'author',
      'homepage',
      'mark',
      'color',
      'permissions',
      'config',
      'upload',
      'delete',
      if (schemaVersion == 2) ...['prepare', 'requires', 'authModes'],
    }, '程序');
    final requires = json['requires'] ?? <String>[];
    if (requires is! List ||
        requires.any(
          (r) => r is! String || !pluginV2Capabilities.contains(r),
        )) {
      throw const HeroFailure('插件要求的能力不受当前客户端支持');
    }
    final capabilities = requires.cast<String>().toSet();
    final allowObjectPath = capabilities.contains('nested-path');
    final id = json['id']?.toString().trim().toLowerCase() ?? '';
    if (!RegExp(r'^[a-z][a-z0-9]*(?:[.-][a-z0-9]+)+$').hasMatch(id) ||
        id.length > 80) {
      throw const HeroFailure('插件 ID 应使用反向域名格式，例如 com.example.host');
    }
    final name = _requiredString(json, 'name', max: 60);
    final version = _requiredString(json, 'version', max: 30);
    final description = _requiredString(json, 'description', max: 160);
    final author = _requiredString(json, 'author', max: 80);
    final homepage = _optionalString(json['homepage']);
    if (homepage != null) {
      final uri = Uri.tryParse(homepage);
      if (uri == null ||
          !['http', 'https'].contains(uri.scheme) ||
          uri.host.isEmpty) {
        throw const HeroFailure('插件 homepage 必须是 HTTP 或 HTTPS 地址');
      }
    }
    final rawFields = json['config'];
    if (rawFields is! List) throw const HeroFailure('插件 config 必须是字段数组');
    final fields = <HostField>[];
    final keys = <String>{};
    for (final item in rawFields) {
      if (item is! Map) throw const HeroFailure('插件配置字段必须是对象');
      pluginKeys(item, {
        'key',
        'label',
        'type',
        'hint',
        'required',
        'default',
        'options',
        'role',
        'input',
      }, '配置字段');
      if (item.containsKey('required') && item['required'] is! bool) {
        throw const HeroFailure('配置字段 required 必须是布尔值');
      }
      final role = item['role']?.toString().trim();
      if (role != null && !RegExp(r'^[a-z][a-z0-9-]{0,23}$').hasMatch(role)) {
        throw HeroFailure('配置字段 role 无效：$role');
      }
      final key = item['key']?.toString().trim() ?? '';
      if (!RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,39}$').hasMatch(key) ||
          !keys.add(key) ||
          key == 'authMode') {
        throw HeroFailure('插件配置字段键无效或重复：$key');
      }
      final type = item['type']?.toString() ?? 'text';
      if (!['text', 'secret', 'toggle', 'select'].contains(type)) {
        throw HeroFailure('插件字段 $key 使用了不支持的类型：$type');
      }
      final input = _fieldInput(item['input'], key, type);
      final options = (item['options'] as List?)
          ?.map((option) => option.toString())
          .toList();
      if (type == 'select' && (options == null || options.isEmpty)) {
        throw HeroFailure('插件字段 $key 的 select 缺少 options');
      }
      Object? defaultValue = item['default'];
      if (type == 'toggle') defaultValue = defaultValue == true;
      fields.add(
        HostField(
          key,
          _requiredString(Map<String, dynamic>.from(item), 'label', max: 50),
          hint: item['hint']?.toString() ?? '',
          required: item['required'] == true,
          secret: type == 'secret',
          role: role,
          inputPattern: input?.pattern,
          inputMessage: input?.message,
          defaultValue: defaultValue,
          choices: type == 'select' ? options : null,
        ),
      );
    }
    if (fields.length > 30) throw const HeroFailure('插件配置字段不能超过 30 个');
    final rawAuthModes = json['authModes'] ?? <Object?>[];
    if (rawAuthModes is! List || rawAuthModes.length > 8) {
      throw const HeroFailure('authModes 必须包含 1–8 种鉴权方式');
    }
    final authModes = rawAuthModes
        .map(
          (value) =>
              PluginAuthMode.fromJson(value, schemaVersion: schemaVersion),
        )
        .toList();
    final mark = (json['mark']?.toString().trim().toUpperCase() ?? 'P');
    if (mark.isEmpty || mark.length > 3) {
      throw const HeroFailure('插件 mark 需要 1–3 个字符');
    }
    final permissions = PluginPermissions.fromJson(
      json['permissions'],
      schemaVersion: schemaVersion,
      hasDelete: json['delete'] != null,
    );
    for (final permission in permissions.networkHosts.where(
      (h) => h.startsWith('config.'),
    )) {
      final field = [
        ...fields,
        for (final mode in authModes) ...mode.fields,
      ].where((f) => f.key == permission.substring(7));
      if (field.isEmpty || field.single.secret) {
        throw const HeroFailure('网络端点必须引用当前配置的非密码字段');
      }
    }
    final rawPrepare = json['prepare'] ?? [];
    if (rawPrepare is! List || rawPrepare.length > 4) {
      throw const HeroFailure('最多 4 个前置请求');
    }
    final prepare = rawPrepare.map(PluginPrepareSpec.fromJson).toList();
    void validateConditionalFields(
      List<PluginPrepareSpec> steps,
      Iterable<HostField> configFields,
    ) {
      final conditionalSteps = steps.where(
        (step) => step.request.body.conditionalFields.isNotEmpty,
      );
      if (conditionalSteps.isEmpty) return;
      if (!capabilities.contains('conditional-json-fields')) {
        throw const HeroFailure('条件 JSON 字段需要声明 conditional-json-fields 能力');
      }
      for (final step in conditionalSteps) {
        for (final conditional in step.request.body.conditionalFields) {
          final matching = configFields.where(
            (field) => field.key == conditional.config,
          );
          if (matching.isEmpty ||
              matching.single.secret ||
              matching.single.isToggle ||
              matching.single.choices != null) {
            throw HeroFailure('条件字段只能引用当前插件的文本配置：${conditional.config}');
          }
        }
      }
    }

    validateConditionalFields(prepare, fields);
    final available = <String, Set<String>>{};
    void validatePrepare(
      List<PluginPrepareSpec> steps,
      Set<String> configKeys,
    ) {
      final local = <String, Set<String>>{};
      final previous = <PluginPrepareSpec>[];
      for (final step in steps) {
        if (local.containsKey(step.id)) {
          throw const HeroFailure('前置请求 ID 重复');
        }
        _validatePluginTemplates(
          step.request.toJson(),
          configKeys,
          local,
          resources,
          operation: 'prepare',
          schemaVersion: schemaVersion,
          allowObjectPath: allowObjectPath,
        );
        _validateSensitiveHeaders(step.request, previous);
        local[step.id] = step.request.responseRules.exports.keys.toSet();
        previous.add(step);
      }
      available.addAll(local);
    }

    validatePrepare(prepare, keys);
    if (authModes.isNotEmpty) {
      if (!capabilities.contains('auth-modes')) {
        throw const HeroFailure('多鉴权方式需要声明 auth-modes 能力');
      }
      if (authModes.map((mode) => mode.id).toSet().length != authModes.length) {
        throw const HeroFailure('authModes.id 不能重复');
      }
      final sharedKeys = fields.map((field) => field.key).toSet();
      final modeKeys = <String>{};
      for (final mode in authModes) {
        for (final field in mode.fields) {
          if (!modeKeys.add(field.key) ||
              sharedKeys.contains(field.key) ||
              field.key == 'authMode') {
            throw HeroFailure('鉴权方式字段键不能重复或与公共字段冲突：${field.key}');
          }
        }
      }
    }
    final upload = authModes.isEmpty
        ? PluginRequestSpec.fromJson(
            json['upload'],
            upload: true,
            schemaVersion: schemaVersion,
          )
        : authModes.first.upload;
    if (authModes.isEmpty) {
      final uploadJson = upload.toJson();
      final urlTemplate = upload.response?.urlTemplate;
      final thumbnailTemplate = upload.response?.thumbnailTemplate;
      if (urlTemplate != null || thumbnailTemplate != null) {
        if (schemaVersion != 2 ||
            !capabilities.contains('response-url-template')) {
          throw const HeroFailure('响应 URL 模板需要声明 response-url-template 能力');
        }
        _validatePluginTemplates(
          {
            if (urlTemplate != null) 'urlTemplate': urlTemplate,
            if (thumbnailTemplate != null)
              'thumbnailTemplate': thumbnailTemplate,
          },
          keys,
          available,
          resources,
          operation: 'response',
          schemaVersion: schemaVersion,
          allowObjectPath: allowObjectPath,
        );
      }
      final responseJson = uploadJson['response'];
      if (responseJson is Map) {
        responseJson
          ..remove('urlTemplate')
          ..remove('thumbnailTemplate');
      }
      _validatePluginTemplates(
        uploadJson,
        keys,
        available,
        resources,
        operation: 'upload',
        schemaVersion: schemaVersion,
        allowObjectPath: allowObjectPath,
      );
      _validateSensitiveHeaders(upload, prepare);
      if (upload.refreshCredentials != null &&
          upload.refreshCredentials!.steps.any(
            (id) => !prepare.any((step) => step.id == id && step.cache != null),
          )) {
        throw const HeroFailure('刷新必须引用有缓存的前置请求');
      }
    }
    final delete = authModes.isEmpty
        ? json['delete'] == null
              ? null
              : PluginRequestSpec.fromJson(
                  json['delete'],
                  upload: false,
                  schemaVersion: schemaVersion,
                )
        : authModes.any((mode) => mode.delete != null)
        ? authModes.firstWhere((mode) => mode.delete != null).delete
        : null;
    if (authModes.isEmpty && delete != null) {
      if (!permissions.deleteUploadedFile) {
        throw const HeroFailure('需要显式 deleteUploadedFile 权限');
      }
      if (delete.refreshCredentials != null) {
        throw const HeroFailure('删除操作不能自动重试');
      }
      if (delete.credentialSteps.isNotEmpty) {
        if (!capabilities.contains('delete-credentials')) {
          throw const HeroFailure('删除凭证需要声明 delete-credentials 能力');
        }
        if (delete.credentialSteps.any(
          (id) => !prepare.any((step) => step.id == id),
        )) {
          throw const HeroFailure('删除请求引用了不存在的前置步骤');
        }
      }
      _validatePluginTemplates(
        delete.toJson(),
        keys,
        {
          for (final step in delete.credentialSteps)
            step: prepare
                .where((item) => item.id == step)
                .expand((item) => item.request.responseRules.exports.keys)
                .toSet(),
        },
        resources,
        operation: 'delete',
        schemaVersion: schemaVersion,
        allowObjectPath: allowObjectPath,
      );
      _validateSensitiveHeaders(delete, prepare);
      if (schemaVersion == 2 && !_hasDeleteReference(delete.toJson())) {
        throw const HeroFailure('删除必须使用单张图片的删除凭证或链接');
      }
    }
    for (final mode in authModes) {
      final modeKeys = {...keys, ...mode.fields.map((field) => field.key)};
      final modeAvailable = <String, Set<String>>{...available};
      for (final step in mode.prepare) {
        if (modeAvailable.containsKey(step.id)) {
          throw const HeroFailure('前置请求 ID 重复');
        }
        _validatePluginTemplates(
          step.request.toJson(),
          modeKeys,
          modeAvailable,
          resources,
          operation: 'prepare',
          schemaVersion: schemaVersion,
          allowObjectPath: allowObjectPath,
        );
        modeAvailable[step.id] = step.request.responseRules.exports.keys
            .toSet();
      }
      validateConditionalFields(mode.prepare, [...fields, ...mode.fields]);
      final urlTemplate = mode.upload.response?.urlTemplate;
      final thumbnailTemplate = mode.upload.response?.thumbnailTemplate;
      if (urlTemplate != null || thumbnailTemplate != null) {
        if (!capabilities.contains('response-url-template')) {
          throw const HeroFailure('响应 URL 模板需要声明 response-url-template 能力');
        }
        _validatePluginTemplates(
          {
            if (urlTemplate != null) 'urlTemplate': urlTemplate,
            if (thumbnailTemplate != null)
              'thumbnailTemplate': thumbnailTemplate,
          },
          modeKeys,
          modeAvailable,
          resources,
          operation: 'response',
          schemaVersion: schemaVersion,
          allowObjectPath: allowObjectPath,
        );
      }
      final uploadJson = mode.upload.toJson();
      final responseJson = uploadJson['response'];
      if (responseJson is Map) {
        responseJson
          ..remove('urlTemplate')
          ..remove('thumbnailTemplate');
      }
      _validatePluginTemplates(
        uploadJson,
        modeKeys,
        modeAvailable,
        resources,
        operation: 'upload',
        schemaVersion: schemaVersion,
        allowObjectPath: allowObjectPath,
      );
      _validateSensitiveHeaders(mode.upload, [...prepare, ...mode.prepare]);
      if (mode.upload.refreshCredentials != null &&
          mode.upload.refreshCredentials!.steps.any(
            (id) =>
                !modeAvailable.containsKey(id) ||
                ![
                  ...prepare,
                  ...mode.prepare,
                ].any((step) => step.id == id && step.cache != null),
          )) {
        throw const HeroFailure('刷新必须引用有缓存的前置请求');
      }
      if (mode.delete != null) {
        if (!permissions.deleteUploadedFile) {
          throw const HeroFailure('需要显式 deleteUploadedFile 权限');
        }
        if (mode.delete!.credentialSteps.isNotEmpty) {
          if (!capabilities.contains('delete-credentials')) {
            throw const HeroFailure('删除凭证需要声明 delete-credentials 能力');
          }
          if (mode.delete!.credentialSteps.any(
            (id) => ![...prepare, ...mode.prepare].any((step) => step.id == id),
          )) {
            throw const HeroFailure('删除请求引用了不存在的前置步骤');
          }
        }
        _validatePluginTemplates(
          mode.delete!.toJson(),
          modeKeys,
          {
            for (final step in mode.delete!.credentialSteps)
              step: [...prepare, ...mode.prepare]
                  .where((item) => item.id == step)
                  .expand((item) => item.request.responseRules.exports.keys)
                  .toSet(),
          },
          resources,
          operation: 'delete',
          schemaVersion: schemaVersion,
          allowObjectPath: allowObjectPath,
        );
        _validateSensitiveHeaders(mode.delete!, [...prepare, ...mode.prepare]);
        if (!_hasDeleteReference(mode.delete!.toJson())) {
          throw const HeroFailure('删除必须使用单张图片的删除凭证或链接');
        }
      }
    }
    return PicoraPluginManifest(
      schemaVersion: schemaVersion,
      resources: resources,
      id: id,
      name: name,
      version: version,
      description: description,
      author: author,
      homepage: homepage,
      mark: mark,
      color: _parseColor(json['color']?.toString()),
      permissions: permissions,
      fields: fields,
      upload: upload,
      delete: delete,
      prepare: prepare,
      requires: requires.cast<String>(),
      authModes: authModes,
    );
  }

  HostSpec toHostSpec({Uint8List? iconBytes, String? iconFormat}) => HostSpec(
    hostId,
    name,
    '$description · 插件',
    mark,
    color,
    fields,
    iconBytes: iconBytes,
    iconFormat: iconFormat,
    pluginId: id,
    pluginVersion: version,
    authModes: authModes
        .map(
          (mode) => PluginAuthChoice(
            id: mode.id,
            label: mode.label,
            fields: mode.fields,
            supportsDelete: mode.delete != null,
          ),
        )
        .toList(),
    permissionSummary: [
      '读取待上传文件',
      '访问 ${permissions.networkHosts.join('、')}',
      if (permissions.allowInsecureHttp) '允许明文 HTTP',
      if (delete != null) '删除选中的单张云端图片（默认关闭）',
    ],
  );

  Map<String, dynamic> toJson() => {
    'schemaVersion': schemaVersion,
    'id': id,
    'name': name,
    'version': version,
    'description': description,
    'author': author,
    if (homepage != null) 'homepage': homepage,
    'mark': mark,
    'color':
        '#${color.toARGB32().toRadixString(16).substring(2).toUpperCase()}',
    'permissions': permissions.toJson()
      ..removeWhere(
        (key, _) => schemaVersion == 1 && key == 'deleteUploadedFile',
      ),
    'config': fields
        .map(
          (field) => {
            'key': field.key,
            'label': field.label,
            'type': field.isToggle
                ? 'toggle'
                : field.choices != null
                ? 'select'
                : field.secret
                ? 'secret'
                : 'text',
            if (field.hint.isNotEmpty) 'hint': field.hint,
            if (field.required) 'required': true,
            if (field.role != null) 'role': field.role,
            if (field.inputPattern != null)
              'input': {
                'allow': field.inputPattern,
                if (field.inputMessage != null) 'message': field.inputMessage,
              },
            if (field.defaultValue != null) 'default': field.defaultValue,
            if (field.choices != null) 'options': field.choices,
          },
        )
        .toList(),
    if (prepare.isNotEmpty)
      'prepare': prepare.map((step) => step.toJson()).toList(),
    if (requires.isNotEmpty) 'requires': requires,
    if (authModes.isNotEmpty)
      'authModes': authModes.map((mode) => mode.toJson()).toList(),
    if (authModes.isEmpty) 'upload': upload.toJson(),
    if (authModes.isEmpty && delete != null) 'delete': delete!.toJson(),
  };

  String encode() => const JsonEncoder.withIndent('  ').convert(toJson());
}

({String? pattern, String? message})? _fieldInput(
  Object? raw,
  String key,
  String type,
) {
  if (raw == null) return null;
  if (raw is! Map) {
    throw HeroFailure('配置字段 $key 的 input 必须是对象');
  }
  pluginKeys(raw, {'allow', 'message'}, '配置字段 input');
  if (!{'text', 'secret'}.contains(type)) {
    throw HeroFailure('配置字段 $key 的 input 仅支持文本或密码字段');
  }
  final allow = raw['allow'];
  if (allow is! String || allow.trim().isEmpty || allow.length > 200) {
    throw HeroFailure('配置字段 $key 的 input.allow 必须是 1–200 字符的正则');
  }
  try {
    RegExp(allow);
  } on FormatException {
    throw HeroFailure('配置字段 $key 的 input.allow 不是有效正则');
  }
  if (!RegExp(r'^\[[^\[\]]+\]$').hasMatch(allow)) {
    throw HeroFailure('配置字段 $key 的 input.allow 必须是字符集写法，例如 [A-Za-z0-9._-]');
  }
  final message = raw['message']?.toString().trim() ?? '';
  if (message.length > 80) {
    throw HeroFailure('配置字段 $key 的 input.message 不能超过 80 字符');
  }
  return (pattern: allow, message: message.isEmpty ? null : message);
}

String _requiredString(
  Map<String, dynamic> json,
  String key, {
  required int max,
}) {
  final value = json[key]?.toString().trim() ?? '';
  if (value.isEmpty || value.length > max) {
    throw HeroFailure('插件 $key 不能为空且不能超过 $max 个字符');
  }
  return value;
}

String? _optionalString(Object? value) {
  final text = value?.toString().trim() ?? '';
  return text.isEmpty ? null : text;
}

Color _parseColor(String? value) {
  final text = value?.trim() ?? '#6377E8';
  if (!RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(text)) {
    throw const HeroFailure('插件 color 必须使用 #RRGGBB 格式');
  }
  return Color(0xFF000000 | int.parse(text.substring(1), radix: 16));
}

void _validatePluginTemplates(
  Object? node,
  Set<String> keys,
  Map<String, Set<String>> available,
  Map<String, Uint8List> resources, {
  required String operation,
  required int schemaVersion,
  required bool allowObjectPath,
}) {
  final credentialDelete = operation == 'delete' && available.isNotEmpty;
  if (node is Map) {
    for (final value in node.values) {
      _validatePluginTemplates(
        value,
        keys,
        available,
        resources,
        operation: operation,
        schemaVersion: schemaVersion,
        allowObjectPath: allowObjectPath,
      );
    }
  } else if (node is List) {
    for (final value in node) {
      _validatePluginTemplates(
        value,
        keys,
        available,
        resources,
        operation: operation,
        schemaVersion: schemaVersion,
        allowObjectPath: allowObjectPath,
      );
    }
  } else if (node is String) {
    final expressions = RegExp(r'\$\{([^}]+)\}').allMatches(node);
    if (node.replaceAll(RegExp(r'\$\{([^}]+)\}'), '').contains(r'${')) {
      throw const HeroFailure('模板变量没有闭合');
    }
    for (final match in expressions) {
      final text = match.group(1)!.trim();
      final function = RegExp(
        r'^(base64|sha256|hmacSha256|basicAuth|normalizeBaseUrl|assetText|urlEncode)\((.*)\)$',
      ).firstMatch(text);
      for (final ref
          in function == null
              ? [text]
              : function.group(2)!.split(',').map((s) => s.trim())) {
        final parts = ref.split('.');
        final valid =
            ref == 'uuid' ||
            {'time.millis', 'time.unix'}.contains(ref) ||
            ref.startsWith('config.') &&
                keys.contains(ref.substring(7)) &&
                (operation != 'delete' || credentialDelete) ||
            operation == 'response' &&
                (ref == 'value' || ref.startsWith('response.')) ||
            parts.length == 3 &&
                parts[0] == 'steps' &&
                (available[parts[1]]?.contains(parts[2]) ?? false) &&
                (operation != 'delete' || credentialDelete) ||
            ref.startsWith('file.') &&
                operation == 'upload' &&
                {
                  'file.name',
                  'file.mime',
                  'file.bytes',
                  'file.base64',
                  if (allowObjectPath) 'file.objectPath',
                  if (schemaVersion == 1) 'file.path',
                }.contains(ref) ||
            ref.startsWith('upload.') &&
                operation == 'delete' &&
                {
                  'upload.url',
                  'upload.deleteKey',
                  'upload.deleteUrl',
                }.contains(ref) ||
            ref.startsWith('assets/') &&
                resources.containsKey(ref) &&
                !(schemaVersion == 2 && operation == 'delete') &&
                operation != 'response';
        if (!valid) throw const HeroFailure('模板引用了未声明或越权的变量');
      }
    }
  }
}

void _validateSensitiveHeaders(
  PluginRequestSpec request,
  Iterable<PluginPrepareSpec> steps,
) {
  final exports = <String, Map<String, PluginExportSpec>>{
    for (final step in steps) step.id: step.request.responseRules.exports,
  };
  final sensitive = RegExp(
    r'(^|[-_])(authorization|cookie|token|api[-_]?key|secret|auth)([-_]|$)',
    caseSensitive: false,
  );
  for (final entry in request.headers.entries) {
    if (!sensitive.hasMatch(entry.key.trim())) continue;
    final value = entry.value;
    if (value is! String) continue;
    for (final match in RegExp(r'\$\{([^}]+)\}').allMatches(value)) {
      for (final ref in RegExp(
        r'\bsteps\.([A-Za-z][A-Za-z0-9_]*)\.([A-Za-z][A-Za-z0-9_]*)\b',
      ).allMatches(match.group(1)!)) {
        final export = exports[ref.group(1)]?[ref.group(2)];
        if (export != null && !export.secret) {
          throw HeroFailure('${entry.key} 请求头只能引用 secret 导出');
        }
      }
    }
  }
}

bool _hasDeleteReference(Object? value) {
  if (value is Map) return value.values.any(_hasDeleteReference);
  if (value is List) return value.any(_hasDeleteReference);
  if (value is! String) return false;
  return RegExp(r'\$\{([^}]+)\}')
      .allMatches(value)
      .any(
        (m) =>
            RegExp(r'\bupload\.(deleteKey|deleteUrl)\b').hasMatch(m.group(1)!),
      );
}
