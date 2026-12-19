import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fysg_flutter/models/song.dart';
import 'package:fysg_flutter/providers/queue_expander.dart';
import 'package:fysg_flutter/providers/queue_persistence.dart';
import 'package:fysg_flutter/providers/shared_preferences_provider.dart';
import 'package:fysg_flutter/utils/constants.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
}

void main() {
  test('clearQueueCache 删除队列缓存文件与播放状态 key', () async {
    final tempRoot = await Directory.systemTemp.createTemp('fysg_queue_test');
    addTearDown(() async {
      try {
        await tempRoot.delete(recursive: true);
      } catch (_) {}
    });
    PathProviderPlatform.instance = _FakePathProvider(tempRoot.path);
    SharedPreferences.setMockInitialValues({
      AppConstants.spQueueIndexKey: 2,
      AppConstants.spQueueSongIdKey: 9,
      AppConstants.spQueuePositionKey: 1234,
      AppConstants.spQueueCacheKey: ['{"id":9,"name":"x"}'],
    });
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    );
    addTearDown(container.dispose);
    final persistence = container.read(
      Provider((ref) => QueuePersistence(ref)),
    );

    await persistence.persistQueueCacheNow([const Song(id: 1, name: 'a')]);
    final file = File('${tempRoot.path}/queue_cache.json');
    expect(await file.exists(), isTrue);

    await persistence.clearQueueCache();
    expect(await file.exists(), isFalse);
    expect(prefs.getInt(AppConstants.spQueueIndexKey), isNull);
    expect(prefs.getInt(AppConstants.spQueueSongIdKey), isNull);
    expect(prefs.getInt(AppConstants.spQueuePositionKey), isNull);
    expect(prefs.getStringList(AppConstants.spQueueCacheKey), isNull);
  });

  group('decodeCachedQueueJson', () {
    test('parses file format and skips dirty entries', () {
      final songs = decodeCachedQueueJson(
        '[{"id":1,"name":"a"},"not-a-map",42,{"id":2,"name":"b"}]',
      );
      expect(songs.map((s) => s.id).toList(), [1, 2]);
    });

    test('returns empty on garbage', () {
      expect(decodeCachedQueueJson('{{{'), isEmpty);
      expect(decodeCachedQueueJson('{"a":1}'), isEmpty);
    });
  });

  group('decodeCachedQueue legacy', () {
    test('skips bad lines', () {
      final songs = decodeCachedQueue(['{"id":1,"name":"a"}', 'garbage']);
      expect(songs.length, 1);
      expect(songs.first.id, 1);
    });
  });

  group('QueueExpander.expandOrder', () {
    test('starts at current and alternates outward', () {
      final order = QueueExpander.expandOrder(5, 2);
      expect(order.first, 2);
      expect(order.toSet(), {0, 1, 2, 3, 4});
      expect(order.length, 5);
    });

    test('clamps out-of-range start', () {
      final order = QueueExpander.expandOrder(3, 99);
      expect(order.length, 3);
      expect(order.first, 2);
    });
  });
}
