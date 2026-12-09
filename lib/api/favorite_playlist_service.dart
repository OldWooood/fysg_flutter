import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/playlist.dart';
import '../providers/shared_preferences_provider.dart';
import '../utils/constants.dart';

final favoritePlaylistServiceProvider = Provider(
  (ref) => FavoritePlaylistService(ref.watch(sharedPreferencesProvider)),
);

/// 收藏列表（内存态）：与最近播放同一模式，toggle 后直接更新 state，
/// 不再 FutureProvider + invalidate + 全量重新 decode。
final favoritePlaylistsProvider =
    NotifierProvider<FavoritePlaylistsNotifier, List<Playlist>>(
      FavoritePlaylistsNotifier.new,
    );

class FavoritePlaylistsNotifier extends Notifier<List<Playlist>> {
  @override
  List<Playlist> build() {
    return List<Playlist>.unmodifiable(
      ref.watch(favoritePlaylistServiceProvider).snapshot(),
    );
  }

  Future<void> toggleFavorite(Playlist playlist) async {
    final service = ref.read(favoritePlaylistServiceProvider);
    await service.toggleFavorite(playlist);
    state = List<Playlist>.unmodifiable(service.snapshot());
  }
}

class FavoritePlaylistService {
  final SharedPreferences _prefs;

  FavoritePlaylistService(this._prefs);

  List<Playlist>? _cache;

  List<Playlist> _loadFromDisk() {
    final raw = _prefs.getStringList(AppConstants.spFavoritePlaylists) ?? [];
    final result = <Playlist>[];
    for (final item in raw) {
      try {
        final map = json.decode(item) as Map<String, dynamic>;
        result.add(Playlist.fromManifest(map));
      } catch (_) {
        // skip bad entries
      }
    }
    return result;
  }

  /// 同步快照：首次访问逐条容错 decode，之后走内存缓存。
  List<Playlist> snapshot() => _cache ??= _loadFromDisk();

  Future<List<Playlist>> getFavorites() async =>
      List<Playlist>.from(snapshot());

  Future<void> toggleFavorite(Playlist playlist) async {
    final current = List<Playlist>.from(snapshot());
    final index = current.indexWhere(
      (p) => p.id == playlist.id && p.type == playlist.type,
    );
    if (index >= 0) {
      current.removeAt(index);
    } else {
      current.add(playlist);
    }
    _cache = current;
    await _prefs.setStringList(
      AppConstants.spFavoritePlaylists,
      current.map((p) => json.encode(p.toJson())).toList(),
    );
  }
}
