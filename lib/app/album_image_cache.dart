import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

typedef AlbumImageDownloader = Future<List<int>> Function(String url);

class AlbumImageCache {
  final Future<Directory> Function() _directoryProvider;
  final AlbumImageDownloader _download;
  final DateTime Function() _now;
  final Duration maxAge;
  final int maxEntries;
  final int maxBytes;
  final int maxFileBytes;
  final Map<String, Future<File?>> _pending = {};
  bool _pruning = false;

  AlbumImageCache({
    Future<Directory> Function()? directoryProvider,
    AlbumImageDownloader? download,
    DateTime Function()? now,
    this.maxAge = const Duration(days: 30),
    this.maxEntries = 400,
    this.maxBytes = 256 * 1024 * 1024,
    this.maxFileBytes = 64 * 1024 * 1024,
  }) : _directoryProvider =
           directoryProvider ??
           (() async => Directory(
             p.join(
               (await getTemporaryDirectory()).path,
               'picora-album-images',
             ),
           )),
       _download = download ?? _downloadBytes,
       _now = now ?? DateTime.now;

  static final instance = AlbumImageCache();
  static final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 30),
      sendTimeout: const Duration(seconds: 30),
      followRedirects: true,
      maxRedirects: 5,
      responseType: ResponseType.bytes,
      validateStatus: (status) =>
          status != null && status >= 200 && status < 300,
    ),
  );

  static Future<List<int>> _downloadBytes(String url) async {
    final response = await _dio.get<List<int>>(url);
    final bytes = response.data;
    if (bytes == null || bytes.isEmpty) {
      throw const HttpException('图片响应为空');
    }
    return bytes;
  }

  Future<File?> get(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !['http', 'https'].contains(uri.scheme)) {
      return Future.value(null);
    }
    final running = _pending[url];
    if (running != null) return running;
    late final Future<File?> future;
    future = _load(url).whenComplete(() {
      if (identical(_pending[url], future)) _pending.remove(url);
    });
    _pending[url] = future;
    return future;
  }

  Future<File?> _load(String url) async {
    final directory = await _directoryProvider();
    await directory.create(recursive: true);
    final file = File(p.join(directory.path, _keyFor(url)));
    final partial = File('${file.path}.part');
    File? stale;
    try {
      if (await file.exists()) {
        final stat = await file.stat();
        if (stat.size > 0) {
          if (_now().difference(stat.modified) < maxAge) {
            await _touch(file);
            return file;
          }
          stale = file;
        } else {
          await file.delete();
        }
      }
      final bytes = await _download(url);
      if (bytes.isEmpty) throw const HttpException('图片响应为空');
      if (bytes.length > maxFileBytes) {
        throw const HttpException('图片文件过大，已停止缓存');
      }
      await partial.writeAsBytes(bytes, flush: true);
      if (await file.exists()) await file.delete();
      await partial.rename(file.path);
      await _touch(file);
      _schedulePrune(directory);
      return file;
    } catch (_) {
      if (await partial.exists()) {
        try {
          await partial.delete();
        } catch (_) {}
      }
      if (stale != null && await stale.exists()) {
        await _touch(stale);
        return stale;
      }
      rethrow;
    }
  }

  Future<void> remove(String url) async {
    try {
      final directory = await _directoryProvider();
      final file = File(p.join(directory.path, _keyFor(url)));
      if (await file.exists()) await file.delete();
      final partial = File('${file.path}.part');
      if (await partial.exists()) await partial.delete();
    } catch (_) {}
  }

  Future<void> _touch(File file) async {
    try {
      await file.setLastModified(_now());
    } catch (_) {}
  }

  void _schedulePrune(Directory directory) {
    if (_pruning) return;
    _pruning = true;
    unawaited(() async {
      try {
        await _prune(directory);
      } catch (_) {
        // Cache cleanup must never affect image loading.
      } finally {
        _pruning = false;
      }
    }());
  }

  Future<void> _prune(Directory directory) async {
    final entries = <({File file, DateTime modified, int size})>[];
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File || entity.path.endsWith('.part')) continue;
      try {
        final stat = await entity.stat();
        entries.add((file: entity, modified: stat.modified, size: stat.size));
      } catch (_) {}
    }
    if (entries.length <= 1) return;
    entries.sort((a, b) => a.modified.compareTo(b.modified));
    var total = entries.fold<int>(0, (sum, entry) => sum + entry.size);
    var count = entries.length;
    for (final entry in entries) {
      if (count <= maxEntries && total <= maxBytes) break;
      if (count <= 1) break;
      try {
        await entry.file.delete();
        count--;
        total -= entry.size;
      } catch (_) {}
    }
  }

  static String _keyFor(String url) =>
      sha256.convert(utf8.encode(url)).toString();
}
