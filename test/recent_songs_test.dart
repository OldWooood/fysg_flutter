import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fysg_flutter/api/recently_played_service.dart';
import 'package:fysg_flutter/models/song.dart';
import 'package:fysg_flutter/providers/shared_preferences_provider.dart';
import 'package:fysg_flutter/utils/constants.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('RecentSongsNotifier：去重置顶，只有一份列表实例', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    );
    addTearDown(container.dispose);

    final notifier = container.read(recentSongsProvider.notifier);
    notifier.add(const Song(id: 1, name: 'a'));
    notifier.add(const Song(id: 2, name: 'b'));
    notifier.add(const Song(id: 1, name: 'a-new'));

    final list = container.read(recentSongsProvider);
    expect(list.map((s) => s.id), [1, 2]);
    expect(list.first.name, 'a-new');
  });

  test('RecentSongsNotifier：超过 500 条截断最旧', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    );
    addTearDown(container.dispose);

    final notifier = container.read(recentSongsProvider.notifier);
    for (var i = 0; i < 505; i++) {
      notifier.add(Song(id: i, name: 'song$i'));
    }

    final list = container.read(recentSongsProvider);
    expect(list, hasLength(RecentlyPlayedService.maxSongs));
    expect(list.first.id, 504);
    expect(list.map((s) => s.id), isNot(contains(0)));
  });

  test('schedulePersist 同步更新内存快照，刷新 provider 不回退旧历史', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    );
    addTearDown(container.dispose);

    container
        .read(recentSongsProvider.notifier)
        .add(const Song(id: 3, name: 'c'));
    expect(
      container.read(recentlyPlayedServiceProvider).snapshot().single.id,
      3,
    );

    container.invalidate(recentSongsProvider);
    expect(container.read(recentSongsProvider).single.id, 3);
  });

  test('snapshot 从磁盘恢复（脏数据跳过）', () async {
    SharedPreferences.setMockInitialValues({
      AppConstants.spRecentSongs: [
        json.encode({'id': 5, 'name': 'from-disk'}),
        'not-a-json-object',
      ],
    });
    final prefs = await SharedPreferences.getInstance();
    final service = RecentlyPlayedService(prefs);

    final songs = service.snapshot();
    expect(songs.single.id, 5);
    expect(songs.single.name, 'from-disk');
    service.dispose();
  });

  test('schedulePersist 防抖合并写入，快照去歌词', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final service = RecentlyPlayedService(
      prefs,
      persistDebounce: const Duration(milliseconds: 20),
    );
    addTearDown(service.dispose);

    service.schedulePersist([
      const Song(id: 1, name: 'a', lyrics: '[00:01.00]very long lrc'),
    ]);
    service.schedulePersist([const Song(id: 2, name: 'b')]);

    await Future<void>.delayed(const Duration(milliseconds: 60));

    final raw = prefs.getStringList(AppConstants.spRecentSongs);
    expect(raw, hasLength(1));
    expect(raw!.single, contains('"id":2'));
    expect(raw.single, isNot(contains('lrc')));
  });

  test('schedulePersist：encode 推迟到防抖触发且只编码最终列表', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final service = RecentlyPlayedService(
      prefs,
      persistDebounce: const Duration(milliseconds: 20),
    );
    addTearDown(service.dispose);

    _CountingSong.encodeCount = 0;
    service.schedulePersist([_CountingSong(1), _CountingSong(2)]);
    service.schedulePersist([_CountingSong(3)]);
    // 防抖窗口内不应发生任何编码（之前先全量 encode 再等防抖）
    expect(_CountingSong.encodeCount, 0);

    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(_CountingSong.encodeCount, 1);
    expect(
      prefs.getStringList(AppConstants.spRecentSongs)!.single,
      contains('"id":3'),
    );
  });
}

class _CountingSong extends Song {
  _CountingSong(int id) : super(id: id, name: 'song$id');

  static int encodeCount = 0;

  @override
  Map<String, dynamic> toCacheJson() {
    encodeCount++;
    return super.toCacheJson();
  }
}
