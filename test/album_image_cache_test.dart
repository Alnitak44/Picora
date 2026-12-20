import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picora/app/album_image_cache.dart';
import 'package:picora/app/models.dart';
import 'package:picora/app/upload_page.dart';

void main() {
  late Directory root;
  late List<int> imageBytes;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('picora-image-cache-');
    imageBytes = File(
      'assets/validateImage/PicoraValidate.jpeg',
    ).readAsBytesSync();
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('image bytes are downloaded once and reused after restart', () async {
    var downloads = 0;
    final cache = AlbumImageCache(
      directoryProvider: () async => root,
      download: (_) async {
        downloads++;
        return imageBytes;
      },
    );
    const url = 'https://images.example.test/photo.jpg';
    final first = await cache.get(url);
    expect(first, isNotNull);
    expect(await first!.readAsBytes(), imageBytes);

    final restarted = AlbumImageCache(
      directoryProvider: () async => root,
      download: (_) async => throw StateError('unexpected download'),
    );
    final second = await restarted.get(url);
    expect(second!.path, first.path);
    expect(downloads, 1);
  });

  test('concurrent requests share one download', () async {
    final response = Completer<List<int>>();
    var downloads = 0;
    final cache = AlbumImageCache(
      directoryProvider: () async => root,
      download: (_) {
        downloads++;
        return response.future;
      },
    );
    const url = 'https://images.example.test/concurrent.jpg';
    final first = cache.get(url);
    final second = cache.get(url);
    expect(identical(first, second), isTrue);
    response.complete(imageBytes);
    final files = await Future.wait([first, second]);
    expect(files.every((file) => file != null), isTrue);
    expect(downloads, 1);
  });

  test('a failed refresh keeps the stale cached image usable', () async {
    var now = DateTime.utc(2026, 1, 1);
    var fail = false;
    final cache = AlbumImageCache(
      directoryProvider: () async => root,
      download: (_) async {
        if (fail) throw const HttpException('offline');
        return imageBytes;
      },
      now: () => now,
      maxAge: const Duration(hours: 1),
    );
    const url = 'https://images.example.test/stale.jpg';
    final first = await cache.get(url);
    now = now.add(const Duration(hours: 2));
    fail = true;
    final stale = await cache.get(url);
    expect(stale!.path, first!.path);
    expect(await stale.readAsBytes(), imageBytes);
  });

  test(
    'least recently used files are removed when the cache is full',
    () async {
      var now = DateTime.utc(2026, 1, 1);
      final cache = AlbumImageCache(
        directoryProvider: () async => root,
        download: (_) async => imageBytes,
        now: () => now,
        maxEntries: 2,
      );
      final first = await cache.get('https://images.example.test/a.jpg');
      now = now.add(const Duration(minutes: 1));
      final second = await cache.get('https://images.example.test/b.jpg');
      now = now.add(const Duration(minutes: 1));
      await cache.get('https://images.example.test/a.jpg');
      now = now.add(const Duration(minutes: 1));
      final third = await cache.get('https://images.example.test/c.jpg');

      for (var i = 0; i < 30; i++) {
        final files = await root
            .list()
            .where((entity) => entity is File && !entity.path.endsWith('.part'))
            .toList();
        if (files.length <= 2) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await first!.exists(), isTrue);
      expect(await second!.exists(), isFalse);
      expect(await third!.exists(), isTrue);
    },
  );

  testWidgets('album images render from disk without a second request', (
    tester,
  ) async {
    const entry = AlbumEntry({
      'id': 1,
      'name': 'photo.jpg',
      'path': '',
      'url': 'https://images.example.test/widget.jpg',
      'hostSpecificArgA': 'https://images.example.test/widget.jpg',
    }, 'aliyun');
    final cachedFile = File('${root.path}/cached.jpg')
      ..writeAsBytesSync(imageBytes);
    final cache = _ImmediateAlbumImageCache(cachedFile);
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 120,
            height: 120,
            child: EntryImage(entry, cache: cache),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.widget<Image>(find.byType(Image)).image, isA<FileImage>());
    expect(tester.takeException(), isNull);
  });
}

class _ImmediateAlbumImageCache extends AlbumImageCache {
  final File file;
  _ImmediateAlbumImageCache(this.file)
    : super(
        directoryProvider: () async => file.parent,
        download: (_) async => throw StateError('unexpected download'),
      );

  @override
  Future<File?> get(String url) => SynchronousFuture(file);

  @override
  Future<void> remove(String url) async {}
}
