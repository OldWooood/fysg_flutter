import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/song.dart';
import '../providers/shared_preferences_provider.dart';
import '../utils/constants.dart';

final downloadServiceProvider = Provider((ref) {
  final prefs = ref.watch(sharedPreferencesProvider);
  final service = DownloadService(prefs);
  ref.onDispose(service.dispose);
  return service;
});

/// 已下载歌曲列表（下载完成/删除后通过 invalidate 刷新）
final downloadedSongsProvider = FutureProvider.autoDispose<List<Song>>(((
  ref,
) async {
  return ref.watch(downloadServiceProvider).getDownloadedSongs();
}));

/// 简单信号量：替代之前的 `while + delay(200ms)` 忙等。
class _Semaphore {
  _Semaphore(this._slots);

  int _slots;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  Future<void> acquire() {
    if (_slots > 0) {
      _slots--;
      return Future.value();
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  void release() {
    final waiter = _waiters.isEmpty ? null : _waiters.removeFirst();
    if (waiter != null) {
      waiter.complete();
    } else {
      _slots++;
    }
  }
}

class DownloadService {
  final Dio _dio;
  final SharedPreferences _prefs;
  // 下载取消 + 并发控制：之前无 CancelToken、无上限，连续点多首打满带宽
  final Map<int, CancelToken> _activeTokens = {};
  final Map<int, CancelToken> _prefetchTokens = {};
  late final _Semaphore _slots = _Semaphore(
    AppConstants.maxConcurrentDownloads,
  );

  // 已下载 id 内存索引：命中则零 IO；未命中再落盘确认并回填。
  // （之前每次播放都要 exists() 走一次 IO）
  final Set<int> _downloadedIds = {};

  // manifest 与预取索引的内存镜像：首次访问时自 SP 一次性解析建表，
  // 之后增删只维护这份表 + 整表回写（字符串引用复制，无逐条 decode）。
  // 之前每次存/删/查都把整表 JSON 逐条 decode 一遍；且
  // QueueExpander 对每首在线歌曲都做 exists() 检查（200 首队列 = 400 次）。
  Map<int, String>? _manifestById;
  bool _manifestHadDirtyEntries = false;
  Set<int>? _prefetchIds;

  // 预取目录已知总字节数：null 表示未知（首次/删除后），需要扫描重建。
  int? _prefetchKnownBytes;

  // 目录 Future 缓存：之前每次 getLocalFile 都走一次 platform channel
  Future<Directory>? _docDirFuture;
  Future<Directory>? _tmpDirFuture;
  Future<Directory>? _prefetchDirFuture;

  /// [dio] 仅供测试注入；生产走内置配置（超时/请求头）。
  DownloadService(this._prefs, {Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: AppConstants.downloadConnectTimeout,
              receiveTimeout: AppConstants.downloadReceiveTimeout,
              headers: AppConstants.defaultHeaders,
            ),
          );

  void dispose() {
    for (final token in _activeTokens.values) {
      try {
        token.cancel('dispose');
      } catch (_) {}
    }
    for (final token in _prefetchTokens.values) {
      try {
        token.cancel('dispose');
      } catch (_) {}
    }
    _activeTokens.clear();
    _prefetchTokens.clear();
    _dio.close(force: true);
  }

  void cancelDownload(int songId) {
    _activeTokens[songId]?.cancel('user cancel');
    _prefetchTokens[songId]?.cancel('user cancel');
  }

  Future<Directory> _docDir() =>
      _docDirFuture ??= getApplicationDocumentsDirectory();
  Future<Directory> _tmpDir() => _tmpDirFuture ??= getTemporaryDirectory();
  Future<Directory> _prefetchDir() => _prefetchDirFuture ??= _tmpDir().then(
    (tmp) => Directory('${tmp.path}/prefetch'),
  );

  Future<File> _ensureParentExists(File file) async {
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    return file;
  }

  Future<File> getLocalFile(int songId) async {
    final dir = await _docDir();
    return File('${dir.path}/songs/$songId.mp3');
  }

  Future<File> getPrefetchFile(int songId) async {
    final dir = await _prefetchDir();
    return File('${dir.path}/$songId.mp3');
  }

  Future<File> getPrefetchTempFile(int songId) async {
    final dir = await _prefetchDir();
    return File('${dir.path}/$songId.part');
  }

  /// 索引为准：id 不在预取索引中直接返回 false（零 IO）；
  /// 在索引中才落盘确认一次，文件已被系统清理（tmp 目录）则顺手摘索引。
  Future<bool> isPrefetched(int songId) async {
    if (!_prefetchIdSet().contains(songId)) return false;
    final file = await getPrefetchFile(songId);
    final exists = await file.exists();
    if (!exists) {
      _prefetchIdSet().remove(songId);
      await _prefs.setStringList(
        AppConstants.spPrefetchIndexKey,
        _prefetchIds!.map((e) => e.toString()).toList(),
      );
    }
    return exists;
  }

  Map<int, String> _manifestIndex() {
    final existing = _manifestById;
    if (existing != null) return existing;
    final raw =
        _prefs.getStringList(AppConstants.spDownloadedSongs) ?? const [];
    final map = <int, String>{};
    for (final item in raw) {
      final parsed = _safeDecodeManifest(item);
      final rawId = parsed?['id'];
      final id = rawId is int ? rawId : int.tryParse('$rawId');
      if (id == null || id == 0) {
        _manifestHadDirtyEntries = true;
        continue;
      }
      map[id] = item;
    }
    return _manifestById = map;
  }

  Future<void> _writeManifest() => _prefs.setStringList(
    AppConstants.spDownloadedSongs,
    _manifestIndex().values.toList(),
  );

  Set<int> _prefetchIdSet() {
    final existing = _prefetchIds;
    if (existing != null) return existing;
    final raw =
        _prefs.getStringList(AppConstants.spPrefetchIndexKey) ?? const [];
    return _prefetchIds = raw.map(int.tryParse).whereType<int>().toSet();
  }

  Future<void> deletePrefetch(int songId) async {
    final file = await getPrefetchFile(songId);
    if (await file.exists()) {
      await file.delete();
    }
    final tempFile = await getPrefetchTempFile(songId);
    if (await tempFile.exists()) {
      await tempFile.delete();
    }
    await _removePrefetchIndex(songId);
    // 删除后总量未知：下次 enforce 扫描重建一次，避免记账漂移
    _prefetchKnownBytes = null;
  }

  /// 预取：与其他下载共享信号量槽位，支持取消，避免无上限并发打满带宽。
  Future<void> prefetchSong(
    Song song, {
    void Function(int, int)? onProgress,
    CancelToken? cancelToken,
  }) async {
    if (song.url == null) return;

    final finalFile = await getPrefetchFile(song.id);
    if (await finalFile.exists()) {
      // 文件已存在但索引可能缺失（此前崩溃/索引写入失败）：索引为准确认，
      // 这里幂等补登记，否则后续 isPrefetched 永远返回 false。
      final alreadyIndexed = _prefetchIdSet().contains(song.id);
      await _addPrefetchIndex(song.id);
      if (!alreadyIndexed) {
        // 补登记的文件未计入已知总量：置空让下次 enforce 重新扫描
        _prefetchKnownBytes = null;
      }
      return;
    }
    if (!await finalFile.parent.exists()) {
      await finalFile.parent.create(recursive: true);
    }

    final tempFile = await getPrefetchTempFile(song.id);
    if (await tempFile.exists()) {
      await tempFile.delete();
    }

    final token = cancelToken ?? CancelToken();
    _prefetchTokens[song.id] = token;
    await _slots.acquire();
    try {
      await _downloadToFile(
        song.url!,
        tempFile.path,
        onProgress: onProgress,
        cancelToken: token,
      );
      if (await finalFile.exists()) {
        await finalFile.delete();
      }
      await tempFile.rename(finalFile.path);
      await _addPrefetchIndex(song.id);
      // 先取长度再读取 known，避免并发预取在 await 期间互相覆盖增量
      final addedBytes = await finalFile.length();
      final known = _prefetchKnownBytes;
      if (known != null) {
        _prefetchKnownBytes = known + addedBytes;
      }
      await enforcePrefetchLimit();
    } catch (_) {
      if (await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
      rethrow;
    } finally {
      _slots.release();
      if (_prefetchTokens[song.id] == token) {
        _prefetchTokens.remove(song.id);
      }
    }
  }

  Future<void> enforcePrefetchLimit({
    int maxBytes = AppConstants.prefetchMaxBytes,
  }) async {
    // 已知总量未超限时直接跳过：之前每次预取都全目录扫描 + N 次 stat。
    final known = _prefetchKnownBytes;
    if (known != null && known <= maxBytes) return;

    final dir = await _prefetchDir();
    if (!await dir.exists()) {
      _prefetchKnownBytes = 0;
      return;
    }

    final files = <File>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File && entity.path.endsWith('.mp3')) {
        files.add(entity);
      }
    }
    if (files.isEmpty) {
      _prefetchKnownBytes = 0;
      return;
    }

    // 并行 stat：之前逐个 await，预取文件多时扫描明显变慢
    final statList = await Future.wait(files.map((f) => f.stat()));
    final stats = <File, FileStat>{};
    var totalBytes = 0;
    for (var i = 0; i < files.length; i++) {
      stats[files[i]] = statList[i];
      totalBytes += statList[i].size;
    }
    if (totalBytes <= maxBytes) {
      _prefetchKnownBytes = totalBytes;
      return;
    }

    files.sort((a, b) {
      final at = stats[a]?.modified.millisecondsSinceEpoch ?? 0;
      final bt = stats[b]?.modified.millisecondsSinceEpoch ?? 0;
      return at.compareTo(bt);
    });

    for (final file in files) {
      if (totalBytes <= maxBytes) break;
      final size = stats[file]?.size ?? 0;
      try {
        final name = file.uri.pathSegments.last;
        if (name.endsWith('.mp3')) {
          final idPart = name.substring(0, name.length - 4);
          final id = int.tryParse(idPart);
          if (id != null) {
            await _removePrefetchIndex(id);
          }
        }
        await file.delete();
        totalBytes -= size;
      } catch (_) {
        // ignore delete failures
      }
    }
    _prefetchKnownBytes = totalBytes;
  }

  Future<Set<int>> listPrefetchedSongIds() async {
    // 返回副本：调用方（PrefetchManager）会往返回的 Set 里增删
    return Set<int>.from(_prefetchIdSet());
  }

  Future<void> _addPrefetchIndex(int songId) async {
    if (!_prefetchIdSet().add(songId)) return;
    await _prefs.setStringList(
      AppConstants.spPrefetchIndexKey,
      _prefetchIds!.map((e) => e.toString()).toList(),
    );
  }

  Future<void> _removePrefetchIndex(int songId) async {
    if (!_prefetchIdSet().remove(songId)) return;
    await _prefs.setStringList(
      AppConstants.spPrefetchIndexKey,
      _prefetchIds!.map((e) => e.toString()).toList(),
    );
  }

  Future<void> downloadSong(
    Song song, {
    void Function(int, int)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final url = song.url;
    if (url == null || url.isEmpty) {
      throw Exception('Missing audio url for song ${song.id}');
    }

    // 信号量限流：超过上限排队等待，不再忙等轮询
    final token = cancelToken ?? CancelToken();
    _activeTokens[song.id] = token;
    await _slots.acquire();
    try {
      final file = await getLocalFile(song.id);
      await _ensureParentExists(file);
      // 原子写：先 .part 再 rename，杀进程不留残缺 mp3
      final partFile = File('${file.path}.part');
      if (await partFile.exists()) {
        try {
          await partFile.delete();
        } catch (_) {}
      }
      await _downloadToFile(
        url,
        partFile.path,
        onProgress: onProgress,
        cancelToken: token,
      );
      if (await file.exists()) {
        try {
          await file.delete();
        } catch (_) {}
      }
      await partFile.rename(file.path);
      _downloadedIds.add(song.id);

      // Save to manifest（轻快照去歌词）
      await _saveToManifest(song);
    } finally {
      _slots.release();
      if (_activeTokens[song.id] == token) {
        _activeTokens.remove(song.id);
      }
    }
  }

  /// 带重试 + 指数退避的下载：之前无重试、无超时，弱网永久挂起且异常直接 rethrow
  Future<void> _downloadToFile(
    String url,
    String path, {
    void Function(int, int)? onProgress,
    CancelToken? cancelToken,
  }) async {
    Object? lastError;
    for (
      var attempt = 0;
      attempt < AppConstants.downloadMaxRetries;
      attempt++
    ) {
      try {
        await _dio.download(
          url,
          path,
          onReceiveProgress: onProgress,
          cancelToken: cancelToken,
          options: Options(headers: AppConstants.defaultHeaders),
        );
        return;
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) rethrow;
        lastError = e;
        // 最后一试失败则清理残缺文件后抛出可读错误
        if (attempt == AppConstants.downloadMaxRetries - 1) {
          try {
            final partial = File(path);
            if (await partial.exists()) await partial.delete();
          } catch (_) {}
          throw Exception(
            '下载失败(${e.type.name})：${e.message ?? url}，已重试$attempt次',
          );
        }
        await Future<void>.delayed(Duration(seconds: 1 << attempt));
      }
    }
    if (lastError != null) throw lastError;
  }

  /// 安全解析 manifest 条目：脏数据返回 null 而不是抛 FormatException
  Map<String, dynamic>? _safeDecodeManifest(String item) {
    try {
      final map = json.decode(item);
      if (map is Map<String, dynamic>) return map;
      if (map is Map) return Map<String, dynamic>.from(map);
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveToManifest(Song song) async {
    final index = _manifestIndex();
    if (index.containsKey(song.id)) return;
    index[song.id] = json.encode(song.toCacheJson());
    _manifestHadDirtyEntries = false;
    await _writeManifest();
  }

  Future<List<Song>> getDownloadedSongs() async {
    final index = _manifestIndex();
    if (index.isEmpty) {
      if (_manifestHadDirtyEntries) {
        _manifestHadDirtyEntries = false;
        await _prefs.setStringList(AppConstants.spDownloadedSongs, []);
      }
      return [];
    }

    final parsed = <Song>[];
    for (final item in index.values) {
      final map = _safeDecodeManifest(item);
      if (map == null) continue;
      try {
        parsed.add(Song.fromManifest(map));
      } catch (_) {
        continue;
      }
    }
    if (parsed.isEmpty) {
      index.clear();
      _manifestHadDirtyEntries = false;
      await _writeManifest();
      return [];
    }

    // 并行 exists：之前串行 N 次 IO，100 首首开慢；
    // 本会话已确认过的直接走内存索引，不再重复 stat。
    final checks = await Future.wait(
      parsed.map((song) async {
        if (_downloadedIds.contains(song.id)) {
          return (song: song, exists: true);
        }
        try {
          final file = await getLocalFile(song.id);
          return (song: song, exists: await file.exists());
        } catch (_) {
          return (song: song, exists: false);
        }
      }),
    );

    final songs = <Song>[];
    final validIds = <int>{};
    for (final c in checks) {
      if (c.exists) {
        songs.add(c.song);
        validIds.add(c.song.id);
        _downloadedIds.add(c.song.id);
      }
    }

    // 文件已丢失的条目从索引摘除并回写（脏条目在建表时已丢弃，一并借此次回写清掉）
    if (_manifestHadDirtyEntries || validIds.length != index.length) {
      _manifestHadDirtyEntries = false;
      index.removeWhere((id, _) => !validIds.contains(id));
      await _writeManifest();
    }

    return songs;
  }

  /// 内存优先的已下载判断（索引语义）：
  /// - 已确认下载过的 id：零 IO 返回 true；
  /// - manifest 索引中没有的 id：零 IO 返回 false（下载落盘唯一入口在
  ///   downloadSong 且必写 manifest，故无索引即未通过本 App 下载过）；
  /// - 索引中有但尚未确认的：落盘确认一次并回填/摘除。
  Future<bool> isDownloaded(int songId) async {
    if (_downloadedIds.contains(songId)) return true;
    if (!_manifestIndex().containsKey(songId)) return false;
    final file = await getLocalFile(songId);
    final exists = await file.exists();
    if (exists) {
      _downloadedIds.add(songId);
    } else {
      _manifestIndex().remove(songId);
      _manifestHadDirtyEntries = false;
      await _writeManifest();
    }
    return exists;
  }

  void markDownloaded(int songId) => _downloadedIds.add(songId);

  Future<void> deleteDownload(int songId) async {
    final file = await getLocalFile(songId);
    if (await file.exists()) {
      await file.delete();
    }
    _downloadedIds.remove(songId);

    // 只维护内存索引并整表回写：脏条目已在建表时丢弃
    _manifestIndex().remove(songId);
    _manifestHadDirtyEntries = false;
    await _writeManifest();
  }
}
