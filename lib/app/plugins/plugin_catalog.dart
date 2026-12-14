import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';

import '../app_updates.dart';
import '../diagnostics.dart';
import '../github_mirrors.dart';
import '../models.dart';
import 'plugin_manager.dart';
import 'plugin_manifest.dart';
import 'plugin_package.dart';
import 'plugin_protocol.dart';

enum PluginTag {
  token('token', 'Token'),
  account('account', '账号'),
  customUrl('custom-url', '自定义地址'),
  cloudDelete('cloud-delete', '云删除'),
  beta('beta', '测试版');

  final String code;
  final String label;

  const PluginTag(this.code, this.label);

  bool get isAuth => this == token || this == account;

  /// Maps a plugin config field role to a display tag. Unknown roles are
  /// ignored so that newer packages stay readable on older clients.
  static PluginTag? fromRole(String? role) => switch (role) {
    'token' => token,
    'account' => account,
    'endpoint' => customUrl,
    _ => null,
  };

  /// Older plugins predate config roles. Infer display-only tags from their
  /// required fields without changing authentication or permission checks.
  static PluginTag? infer(
    String key,
    String label, {
    required bool secret,
    required bool requiredField,
  }) {
    if (!requiredField) return null;
    final normalizedKey = key.toLowerCase();
    final normalizedLabel = label.toLowerCase();
    if (secret &&
        (normalizedKey.contains('token') ||
            normalizedKey.contains('key') ||
            normalizedLabel.contains('token') ||
            normalizedLabel.contains('key') ||
            normalizedLabel.contains('令牌') ||
            normalizedLabel.contains('密钥'))) {
      return token;
    }
    if (!secret &&
        ({
              'account',
              'user',
              'username',
              'email',
              'login',
            }.contains(normalizedKey) ||
            normalizedLabel.contains('账号') ||
            normalizedLabel.contains('用户') ||
            normalizedLabel.contains('邮箱'))) {
      return account;
    }
    if (!secret &&
        (normalizedKey.contains('url') ||
            normalizedKey.contains('endpoint') ||
            normalizedKey.contains('host') ||
            normalizedKey.contains('base'))) {
      return customUrl;
    }
    return null;
  }

  static PluginTag fromJson(Object? value) {
    if (value is! String) {
      throw const HeroFailure('插件目录的插件标签无效');
    }
    return values.firstWhere(
      (tag) => tag.code == value,
      orElse: () => throw const HeroFailure('插件目录包含未知插件标签'),
    );
  }
}

extension PluginTagDerivation on Iterable<HostField> {
  Set<PluginTag> get derivedTags {
    final tags = <PluginTag>{};
    for (final field in this) {
      final tag =
          PluginTag.fromRole(field.role) ??
          PluginTag.infer(
            field.key,
            field.label,
            secret: field.secret,
            requiredField: field.required,
          );
      if (tag != null) tags.add(tag);
    }
    return Set.unmodifiable(tags);
  }

  bool get derivedRequiresAuth =>
      any((field) => field.secret && field.required) ||
      any((field) => PluginTag.fromRole(field.role)?.isAuth ?? false);
}

extension PluginManifestTags on PicoraPluginManifest {
  Set<PluginTag> get derivedTags => Set.unmodifiable({
    ...fields.derivedTags,
    ...authModes.expand((mode) => mode.fields).derivedTags,
    if (delete != null) PluginTag.cloudDelete,
    if (isPrereleaseVersion(version)) PluginTag.beta,
  });

  bool get derivedRequiresAuth =>
      authModes.any((mode) => mode.fields.derivedRequiresAuth) ||
      fields.derivedRequiresAuth;
}

/// `1.2.0-beta.1` is a preview build; `1.2.0+build.5` is not.
bool isPrereleaseVersion(String version) =>
    version.split('+').first.contains('-');

class PluginCatalogEntry {
  static const maxIconBytes = 128 * 1024;
  final String id, name, description, author, version, digest, mark;
  final String runtime;
  final Uri downloadUrl, repository;
  final Uri? iconUrl;
  final String? iconDigest;
  final int? iconSize;
  final int size;
  final Set<PluginTag>? tags;
  final bool requiresAuth;
  final AppVersion minAppVersion;

  PluginCatalogEntry._(
    this.id,
    this.runtime,
    this.name,
    this.description,
    this.author,
    this.version,
    this.digest,
    this.mark,
    this.downloadUrl,
    this.repository,
    this.iconUrl,
    this.iconDigest,
    this.iconSize,
    this.size,
    this.tags,
    this.requiresAuth,
    this.minAppVersion,
  );

  factory PluginCatalogEntry.fromJson(Map<String, dynamic> json) {
    String text(String key, int max) {
      final value = json[key];
      if (value is! String || value.isEmpty || value.length > max) {
        throw HeroFailure('插件目录字段无效：$key');
      }
      return value;
    }

    Uri url(String key) {
      final uri = Uri.tryParse(text(key, 2048));
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.fragment.isNotEmpty) {
        throw HeroFailure('插件目录 $key 需要 HTTPS 地址');
      }
      return uri;
    }

    final id = text('id', 80);
    if (!RegExp(r'^[a-z][a-z0-9]*(?:[.-][a-z0-9]+)+$').hasMatch(id)) {
      throw const HeroFailure('插件目录的插件 ID 无效');
    }
    if (!pluginRuntimes.containsKey(json['runtime']) ||
        json['packageVersion'] != 1) {
      throw const HeroFailure('插件目录包含不支持的插件协议');
    }
    final version = text('version', 30);
    AppVersion.parse(version);
    final digest = text('sha256', 64).toLowerCase();
    final size = json['size'];
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        size is! int ||
        size <= 0 ||
        size > PicoraPluginPackage.maxZipBytes) {
      throw const HeroFailure('插件目录的 ZIP 摘要或大小无效');
    }
    Set<PluginTag>? tags() {
      final value = json['tags'];
      if (value == null) return null;
      if (value is! List || value.length > 8) {
        throw const HeroFailure('插件目录的插件标签格式无效');
      }
      final parsed = <PluginTag>{};
      for (final item in value) {
        if (!parsed.add(PluginTag.fromJson(item))) {
          throw const HeroFailure('插件目录包含重复插件标签');
        }
      }
      return Set.unmodifiable(parsed);
    }

    final declaredTags = tags();
    final parsedTags = declaredTags == null || !isPrereleaseVersion(version)
        ? declaredTags
        : Set<PluginTag>.unmodifiable({...declaredTags, PluginTag.beta});
    final requiresAuth = json['requiresAuth'] is bool
        ? json['requiresAuth'] as bool
        : (parsedTags?.any((tag) => tag.isAuth) ?? false);
    final iconUrl = json['iconUrl'];
    final iconDigest = json['iconSha256'];
    final iconSize = json['iconSize'];
    Uri? parsedIconUrl;
    if (iconUrl != null || iconDigest != null || iconSize != null) {
      if (iconUrl is! String ||
          iconDigest is! String ||
          iconSize is! int ||
          iconSize <= 0 ||
          iconSize > maxIconBytes ||
          !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(iconDigest)) {
        throw const HeroFailure('插件目录的图标信息无效');
      }
      final uri = Uri.tryParse(iconUrl);
      if (uri == null ||
          iconUrl.length > 2048 ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment ||
          !RegExp(
            r'\.(png|jpe?g|webp|gif|svg)$',
            caseSensitive: false,
          ).hasMatch(uri.path)) {
        throw const HeroFailure('插件目录的图标地址无效');
      }
      parsedIconUrl = uri;
    }
    return PluginCatalogEntry._(
      id,
      text('runtime', 20),
      text('name', 60),
      text('description', 160),
      text('author', 80),
      version,
      digest,
      json['mark'] is String
          ? (json['mark'] as String).substring(
              0,
              (json['mark'] as String).length.clamp(0, 3),
            )
          : 'P',
      url('downloadUrl'),
      url('repository'),
      parsedIconUrl,
      iconDigest is String ? iconDigest.toLowerCase() : null,
      iconSize is int ? iconSize : null,
      size,
      parsedTags,
      requiresAuth,
      AppVersion.parse(text('minAppVersion', 30)),
    );
  }

  bool supports(String appVersion) =>
      minAppVersion.compareCoreTo(
        AppVersion.parse(appVersion, ignoreDebugSuffix: true),
      ) <=
      0;

  bool isUpdateFor(String installedVersion) =>
      AppVersion.parse(version).compareTo(AppVersion.parse(installedVersion)) >
      0;

  PicoraPluginPackage verify(List<int> bytes) {
    if (bytes.length != size || sha256.convert(bytes).toString() != digest) {
      throw const HeroFailure('插件 ZIP 校验失败，请刷新插件仓库后重试');
    }
    final package = PicoraPluginPackage.decode(bytes);
    final manifest = package.manifest;
    if (package.metadata['runtime'] != runtime ||
        manifest.id != id ||
        manifest.version != version ||
        manifest.name != name ||
        manifest.author != author) {
      throw const HeroFailure('插件包身份或版本与插件目录不一致');
    }
    return package;
  }
}

class PluginCatalog {
  final List<PluginCatalogEntry> entries;
  final DateTime fetchedAt;
  final Object? refreshError;
  const PluginCatalog(this.entries, this.fetchedAt, {this.refreshError});
  bool get offline => refreshError != null;

  List<PluginCatalogEntry> orderedForInstalled(
    Map<String, String> installedVersions,
  ) {
    bool hasUpdate(PluginCatalogEntry entry) {
      final version = installedVersions[entry.id];
      return version != null && entry.isUpdateFor(version);
    }

    return List.unmodifiable([
      ...entries.where(hasUpdate),
      ...entries.where((entry) => !hasUpdate(entry)),
    ]);
  }

  static List<PluginCatalogEntry> parse(String source) {
    if (utf8.encode(source).length > PluginCatalogService.maxIndexBytes) {
      throw const HeroFailure('插件目录超过 1 MB');
    }
    final value = jsonDecode(source);
    if (value is! Map ||
        value['schemaVersion'] != 1 ||
        value['plugins'] is! List ||
        (value['plugins'] as List).length > 500) {
      throw const HeroFailure('插件目录格式无效');
    }
    final entries = <PluginCatalogEntry>[];
    final ids = <String>{};
    for (final item in value['plugins'] as List) {
      if (item is! Map) throw const HeroFailure('插件目录条目无效');
      final entry = PluginCatalogEntry.fromJson(
        Map<String, dynamic>.from(item),
      );
      if (!ids.add(entry.id)) throw const HeroFailure('插件目录有重复插件 ID');
      entries.add(entry);
    }
    return List.unmodifiable(entries);
  }
}

class PluginCatalogService {
  static const indexUrl =
      'https://raw.githubusercontent.com/Alnitak44/picora-plugins/main/index.json';
  static const maxIndexBytes = 1024 * 1024;
  static const maxIconBytes = PluginCatalogEntry.maxIconBytes;
  final Dio dio;
  final Directory? storageRoot;
  final DateTime Function() now;
  PluginCatalog? _cached;
  final Map<String, Uint8List> _iconCache = {};
  final Map<String, Future<Uint8List?>> _iconPending = {};
  bool _loadedDisk = false;
  String? _route;

  PluginCatalogService({Dio? dio, this.storageRoot, DateTime Function()? now})
    : dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 20),
              receiveTimeout: const Duration(seconds: 30),
              maxRedirects: 5,
            ),
          ),
      now = now ?? DateTime.now;

  Future<File> _cacheFile() async => File(
    '${(storageRoot ?? await getApplicationSupportDirectory()).path}/picora-plugin-index.json',
  );

  Future<File> _iconCacheFile(PluginCatalogEntry entry) async => File(
    '${(storageRoot ?? await getApplicationSupportDirectory()).path}/picora-plugin-icons/${entry.iconDigest}',
  );

  Future<Uint8List?> fetchIcon(PluginCatalogEntry entry) {
    final source = entry.iconUrl;
    final digest = entry.iconDigest;
    final size = entry.iconSize;
    if (source == null || digest == null || size == null) {
      return Future.value(null);
    }
    final cached = _iconCache[digest];
    if (cached != null) return Future.value(cached);
    final pending = _iconPending[digest];
    if (pending != null) return pending;
    final future = _fetchIcon(entry, source, digest, size);
    _iconPending[digest] = future;
    future.whenComplete(() {
      if (identical(_iconPending[digest], future)) _iconPending.remove(digest);
    });
    return future;
  }

  Future<Uint8List?> _fetchIcon(
    PluginCatalogEntry entry,
    Uri source,
    String digest,
    int size,
  ) async {
    try {
      final file = await _iconCacheFile(entry);
      if (await file.exists() && await file.length() == size) {
        final bytes = await file.readAsBytes();
        if (sha256.convert(bytes).toString() == digest) {
          _iconCache[digest] = bytes;
          return bytes;
        }
        await file.delete();
      }
    } catch (error, stack) {
      HeroDiagnostics.instance.record('读取插件图标缓存', error, stack: stack);
    }
    final routes = GitHubMirrors.instance.requestRoutes(
      source,
      headers: dio.options.headers,
    );
    Object? lastError;
    StackTrace? lastStack;
    for (var index = 0; index < routes.length; index++) {
      final mirror = routes[index];
      final url = GitHubMirrors.instance
          .resolve(source, headers: dio.options.headers, mirror: mirror)
          .toString();
      try {
        final cancel = CancelToken();
        final response = await dio.get<List<int>>(
          url,
          options: Options(responseType: ResponseType.bytes),
          cancelToken: cancel,
          onReceiveProgress: (received, total) {
            if (received > size || total > size) {
              cancel.cancel('插件图标超过大小限制');
            }
          },
        );
        final bytes = response.data ?? <int>[];
        if (bytes.length != size ||
            sha256.convert(bytes).toString() != digest) {
          throw const HeroFailure('插件图标校验失败');
        }
        final data = Uint8List.fromList(bytes);
        _iconCache[digest] = data;
        try {
          final file = await _iconCacheFile(entry);
          await file.parent.create(recursive: true);
          final pending = File('${file.path}.pending');
          await pending.writeAsBytes(data, flush: true);
          await pending.rename(file.path);
        } catch (error, stack) {
          HeroDiagnostics.instance.record('保存插件图标缓存', error, stack: stack);
        }
        if (index > 0) {
          try {
            await GitHubMirrors.instance.select(mirror.id);
          } catch (_) {
            // Mirror preference is best-effort.
          }
        }
        return data;
      } catch (error, stack) {
        if (error is DioException && error.type == DioExceptionType.cancel) {
          lastError = const HeroFailure('插件图标超过大小限制');
        } else {
          lastError = error;
        }
        lastStack = stack;
        if (index + 1 < routes.length) {
          HeroDiagnostics.instance.record(
            '自动切换插件图标镜像',
            error,
            stack: stack,
            context: {'mirror': mirror.id, 'next': routes[index + 1].id},
          );
        }
      }
    }
    HeroDiagnostics.instance.record(
      '加载插件图标 ${entry.id}',
      lastError ?? const HeroFailure('插件图标加载失败'),
      stack: lastStack,
    );
    return null;
  }

  Future<PluginCatalog> load({bool forceRefresh = false}) async {
    final sourceUri = Uri.parse(indexUrl);
    final routes = GitHubMirrors.instance.requestRoutes(
      sourceUri,
      headers: dio.options.headers,
    );
    final urls = [
      for (final mirror in routes)
        GitHubMirrors.instance
            .resolve(sourceUri, headers: dio.options.headers, mirror: mirror)
            .toString(),
    ];
    final url = urls.first;
    if (!_loadedDisk) {
      _loadedDisk = true;
      try {
        final file = await _cacheFile();
        if (await file.exists() && await file.length() <= maxIndexBytes * 2) {
          final value = jsonDecode(await file.readAsString()) as Map;
          if (value['cacheVersion'] != 5) throw const FormatException();
          final date = DateTime.parse(value['fetchedAt'] as String);
          _route = value['route'] as String?;
          _cached = PluginCatalog(
            PluginCatalog.parse(value['source'] as String),
            date,
          );
        }
      } catch (error, stack) {
        HeroDiagnostics.instance.record('读取插件目录缓存', error, stack: stack);
      }
    }
    final cached = _cached;
    final age = cached == null ? null : now().difference(cached.fetchedAt);
    if (!forceRefresh &&
        _route == url &&
        age != null &&
        !age.isNegative &&
        age < const Duration(hours: 12)) {
      return cached!;
    }
    Object? lastError;
    StackTrace? lastStack;
    for (var index = 0; index < urls.length; index++) {
      final routeUrl = urls[index];
      final mirror = routes[index];
      try {
        final cancel = CancelToken();
        final response = await dio.get<List<int>>(
          routeUrl,
          options: Options(responseType: ResponseType.bytes),
          cancelToken: cancel,
          onReceiveProgress: (received, total) {
            if (received > maxIndexBytes || total > maxIndexBytes) {
              cancel.cancel('插件目录超过 1 MB');
            }
          },
        );
        final bytes = response.data ?? <int>[];
        if (bytes.length > maxIndexBytes) {
          throw const HeroFailure('插件目录超过 1 MB');
        }
        final source = utf8.decode(bytes);
        final catalog = PluginCatalog(PluginCatalog.parse(source), now());
        _cached = catalog;
        _route = routeUrl;
        if (index > 0) {
          try {
            await GitHubMirrors.instance.select(mirror.id);
          } catch (error, stack) {
            HeroDiagnostics.instance.record(
              '保存插件仓库镜像',
              error,
              stack: stack,
              context: {'mirror': mirror.id},
            );
          }
        }
        try {
          final file = await _cacheFile();
          await file.parent.create(recursive: true);
          final pending = File('${file.path}.pending');
          await pending.writeAsString(
            jsonEncode({
              'cacheVersion': 5,
              'fetchedAt': catalog.fetchedAt.toIso8601String(),
              'route': routeUrl,
              'source': source,
            }),
            flush: true,
          );
          await pending.rename(file.path);
        } catch (error, stack) {
          HeroDiagnostics.instance.record('保存插件目录缓存', error, stack: stack);
        }
        return catalog;
      } catch (error, stack) {
        lastError = error;
        lastStack = stack;
        if (index + 1 < urls.length) {
          HeroDiagnostics.instance.record(
            '自动切换插件仓库镜像',
            error,
            stack: stack,
            context: {'mirror': mirror.id, 'next': routes[index + 1].id},
          );
        }
      }
    }
    HeroDiagnostics.instance.record('刷新插件仓库', lastError!, stack: lastStack);
    if (cached == null) Error.throwWithStackTrace(lastError, lastStack!);
    return PluginCatalog(
      cached.entries,
      cached.fetchedAt,
      refreshError: lastError,
    );
  }

  Future<PicoraPluginPackage> download(
    PluginCatalogEntry entry,
    PicoraPluginManager manager,
  ) async {
    final Uint8List bytes = await manager.fetch(
      entry.downloadUrl,
      validate: entry.verify,
    );
    return entry.verify(bytes);
  }
}
