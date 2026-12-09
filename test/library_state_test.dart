import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fysg_flutter/api/favorite_playlist_service.dart';
import 'package:fysg_flutter/api/search_history_service.dart';
import 'package:fysg_flutter/models/playlist.dart';
import 'package:fysg_flutter/providers/shared_preferences_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    );
  });

  tearDown(() => container.dispose());

  test('SearchHistoryNotifier：新增置顶、去重、清空同步到内存态', () async {
    final notifier = container.read(searchHistoryProvider.notifier);

    await notifier.addQuery(' grace ');
    await notifier.addQuery('hope');
    expect(container.read(searchHistoryProvider), ['hope', 'grace']);

    // 大小写不敏感去重并置顶（保持 service 既有语义）
    await notifier.addQuery('GRACE');
    expect(container.read(searchHistoryProvider), ['GRACE', 'hope']);

    await notifier.clearHistory();
    expect(container.read(searchHistoryProvider), isEmpty);
  });

  test('FavoritePlaylistsNotifier：toggle 增删即时反映且落盘可恢复', () async {
    const playlist = Playlist(id: 7, name: '收藏歌单', type: 'playlist');
    final notifier = container.read(favoritePlaylistsProvider.notifier);

    await notifier.toggleFavorite(playlist);
    expect(container.read(favoritePlaylistsProvider), [playlist]);

    await notifier.toggleFavorite(playlist);
    expect(container.read(favoritePlaylistsProvider), isEmpty);

    await notifier.toggleFavorite(playlist);
    final restored = await container
        .read(favoritePlaylistServiceProvider)
        .getFavorites();
    expect(restored, [playlist]);
  });
}
