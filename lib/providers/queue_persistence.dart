import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../models/song.dart';
import '../utils/app_log.dart';
import '../utils/constants.dart';
import 'shared_preferences_provider.dart';

/// 从上帝类 `PlayerNotifier` 抽出的队列持久化职责：
///
/// - 之前每次切歌都全量 `json.encode(整个queue)` + `setStringList`，
///   大队列下是 O(n) 主线程序列化；现加 500ms 防抖合并写盘。
/// - 脏 manifest 条目跳过，不抛异常。
/// - 队列快照改存单文件 `queue_cache.json`（单次写盘），不再用
///   SharedPreferences StringList（大列表易超限且读写慢）；
///   首次读取自动迁移旧 SP 数据并清理旧 key。
/// - 统一截断到 [AppConstants.maxQueueItems]，避免 500 首快照撑爆磁盘。
class QueuePersistence {
  QueuePersistence(this._ref);

  final Ref _ref;
  Future<File>? _cacheFileFuture;
  Timer? _queueDebounce;
  Timer? _stateDebounce;
  List<Song>? _pendingQueueSnapshot;
  ({int currentIndex, int? currentSongId, int positionMs})?
  _pendingPlaybackState;
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    _queueDebounce?.cancel();
    _stateDebounce?.cancel();
    _pendingQueueSnapshot = null;
    _pendingPlaybackState = null;
  }

  Future<File> _cacheFile() =>
      _cacheFileFuture ??= getApplicationDocumentsDirectory().then(
        (dir) => File('${dir.path}/queue_cache.json'),
      );

  List<Song> _cap(List<Song> queue) =>
      queue.length <= AppConstants.maxQueueItems
      ? queue
      : queue.sublist(0, AppConstants.maxQueueItems);

  /// 立即写队列快照（冷启动恢复/切歌首帧用），防抖写走 schedule 系方法。
  Future<void> persistQueueCacheNow(List<Song> queue) async {
    if (_disposed || queue.isEmpty) return;
    try {
      final capped = _cap(queue);
      // 轻量快照去歌词：500 首 * 几十KB LRC 会撑爆 SP 且启动 decode 卡顿
      final encoded = json.encode(capped.map((s) => s.toCacheJson()).toList());
      final file = await _cacheFile();
      await file.writeAsString(encoded, flush: true);
      // 迁移清理：文件写成功后删掉旧 SP 大 key
      try {
        final prefs = _ref.read(sharedPreferencesProvider);
        if (prefs.containsKey(AppConstants.spQueueCacheKey)) {
          await prefs.remove(AppConstants.spQueueCacheKey);
        }
      } catch (_) {}
    } catch (e) {
      AppLog.d('persistQueueCache failed: $e');
    }
  }

  /// 清空队列缓存与播放状态（队列清空时调用，避免重启后恢复旧队列）。
  Future<void> clearQueueCache() async {
    if (_disposed) return;
    _queueDebounce?.cancel();
    _stateDebounce?.cancel();
    _pendingQueueSnapshot = null;
    _pendingPlaybackState = null;
    try {
      final file = await _cacheFile();
      if (await file.exists()) await file.delete();
    } catch (e) {
      AppLog.d('clearQueueCache file failed: $e');
    }
    try {
      final prefs = _ref.read(sharedPreferencesProvider);
      await prefs.remove(AppConstants.spQueueIndexKey);
      await prefs.remove(AppConstants.spQueueSongIdKey);
      await prefs.remove(AppConstants.spQueuePositionKey);
      await prefs.remove(AppConstants.spQueueCacheKey);
    } catch (e) {
      AppLog.d('clearQueueCache prefs failed: $e');
    }
  }

  void schedulePersistQueueCache(List<Song> queue) {
    _queueDebounce?.cancel();
    final snapshot = List<Song>.from(_cap(queue));
    _pendingQueueSnapshot = snapshot;
    _queueDebounce = Timer(AppConstants.queuePersistDebounce, () {
      _pendingQueueSnapshot = null;
      persistQueueCacheNow(snapshot);
    });
  }

  /// 退后台/杀进程前把防抖中未落盘的队列+状态一次性刷盘，
  /// 否则 500ms 内被杀会导致文件是旧队列、index 是新 index，重启错位。
  Future<void> flushPending({
    int? currentIndex,
    int? currentSongId,
    int? positionMs,
  }) async {
    if (_disposed) return;
    _queueDebounce?.cancel();
    _stateDebounce?.cancel();
    final queueSnapshot = _pendingQueueSnapshot;
    _pendingQueueSnapshot = null;
    final pendingState = _pendingPlaybackState;
    _pendingPlaybackState = null;
    if (queueSnapshot != null && queueSnapshot.isNotEmpty) {
      await persistQueueCacheNow(queueSnapshot);
    }
    final index = currentIndex ?? pendingState?.currentIndex;
    if (index != null && index >= 0) {
      await persistPlaybackStateNow(
        currentIndex: index,
        currentSongId: currentSongId ?? pendingState?.currentSongId,
        positionMs: positionMs ?? pendingState?.positionMs ?? 0,
        includePosition: true,
      );
    } else if (pendingState != null) {
      await persistPlaybackStateNow(
        currentIndex: pendingState.currentIndex,
        currentSongId: pendingState.currentSongId,
        positionMs: pendingState.positionMs,
        includePosition: true,
      );
    }
  }

  /// 启动恢复统一入口：优先读文件，缺失再回退旧 SP 并迁移。
  Future<List<Song>> loadQueueCache() async {
    try {
      final file = await _cacheFile();
      if (await file.exists()) {
        final raw = await file.readAsString();
        final songs = decodeCachedQueueJson(raw);
        if (songs.isNotEmpty) return _cap(songs);
      }
    } catch (e) {
      AppLog.d('loadQueueCache file failed: $e');
    }
    try {
      final prefs = _ref.read(sharedPreferencesProvider);
      final raw = prefs.getStringList(AppConstants.spQueueCacheKey);
      if (raw == null || raw.isEmpty) return const [];
      final songs = decodeCachedQueue(raw);
      if (songs.isNotEmpty) {
        // 顺手迁移到文件，下次不再读 SP
        await persistQueueCacheNow(songs);
      }
      return _cap(songs);
    } catch (e) {
      AppLog.d('loadQueueCache legacy failed: $e');
      return const [];
    }
  }

  Future<void> persistPlaybackStateNow({
    required int currentIndex,
    required int? currentSongId,
    required int positionMs,
    required bool includePosition,
  }) async {
    if (_disposed || currentIndex < 0) return;
    try {
      final prefs = _ref.read(sharedPreferencesProvider);
      await prefs.setInt(AppConstants.spQueueIndexKey, currentIndex);
      if (includePosition) {
        await prefs.setInt(AppConstants.spQueuePositionKey, positionMs);
      }
      if (currentSongId != null) {
        await prefs.setInt(AppConstants.spQueueSongIdKey, currentSongId);
      }
    } catch (_) {
      // 忽略持久化失败
    }
  }

  void schedulePersistPlaybackState({
    required int currentIndex,
    required int? currentSongId,
    required int positionMs,
    bool includePosition = false,
  }) {
    _stateDebounce?.cancel();
    _pendingPlaybackState = (
      currentIndex: currentIndex,
      currentSongId: currentSongId,
      positionMs: positionMs,
    );
    _stateDebounce = Timer(AppConstants.queuePersistDebounce, () {
      _pendingPlaybackState = null;
      persistPlaybackStateNow(
        currentIndex: currentIndex,
        currentSongId: currentSongId,
        positionMs: positionMs,
        includePosition: includePosition,
      );
    });
  }

  Future<void> persistPlaybackMode(String modeName) async {
    if (_disposed) return;
    try {
      final prefs = _ref.read(sharedPreferencesProvider);
      await prefs.setString(AppConstants.spPlaybackModeKey, modeName);
    } catch (_) {}
  }

  String? loadPlaybackMode() {
    try {
      final prefs = _ref.read(sharedPreferencesProvider);
      return prefs.getString(AppConstants.spPlaybackModeKey);
    } catch (_) {
      return null;
    }
  }
}

/// 冷启动恢复时解析缓存队列，脏数据逐条跳过。
List<Song> decodeCachedQueue(List<String> raw) {
  final cachedSongs = <Song>[];
  for (final item in raw) {
    try {
      final map = json.decode(item);
      if (map is Map<String, dynamic>) {
        cachedSongs.add(Song.fromManifest(map));
      } else if (map is Map) {
        cachedSongs.add(Song.fromManifest(Map<String, dynamic>.from(map)));
      }
    } catch (_) {
      // skip bad entries
    }
  }
  return cachedSongs;
}

/// 新文件格式：单个 JSON 数组字符串。
List<Song> decodeCachedQueueJson(String raw) {
  try {
    final decoded = json.decode(raw);
    if (decoded is! List) return const [];
    final songs = <Song>[];
    for (final item in decoded) {
      try {
        if (item is Map<String, dynamic>) {
          songs.add(Song.fromManifest(item));
        } else if (item is Map) {
          songs.add(Song.fromManifest(Map<String, dynamic>.from(item)));
        }
      } catch (_) {
        // skip bad entries
      }
    }
    return songs;
  } catch (_) {
    return const [];
  }
}
