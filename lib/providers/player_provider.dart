import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';

import '../api/download_service.dart';
import '../api/fysg_service.dart';
import '../api/recently_played_service.dart' show recentSongsProvider;
import '../audio/app_audio_handler.dart';
import '../models/song.dart';
import '../utils/app_log.dart';
import '../utils/constants.dart';
import 'prefetch_manager.dart';
import 'queue_expander.dart';
import 'queue_logic.dart';
import 'queue_persistence.dart';
import 'shared_preferences_provider.dart';
import 'song_resolver.dart';

final fysgServiceProvider = Provider((ref) {
  final service = FysgService();
  ref.onDispose(service.dispose);
  return service;
});

final playerMiniStateProvider = Provider<({Song? currentSong, bool isPlaying})>(
  (ref) {
    return ref.watch(
      playerProvider.select(
        (state) => (currentSong: state.currentSong, isPlaying: state.isPlaying),
      ),
    );
  },
);

final playerQueueStateProvider =
    Provider<({List<Song> queue, int currentIndex, PlaybackMode mode})>((ref) {
      return ref.watch(
        playerProvider.select(
          (state) => (
            queue: state.queue,
            currentIndex: state.currentIndex,
            mode: state.mode,
          ),
        ),
      );
    });

// Riverpod 3：StateNotifierProvider/StateNotifier 已移除，改用 NotifierProvider。
// 依赖改在 build() 内用 ref.watch 获取（实例在 build 重跑时保留，仅 state 会重置；
// 下方 service 均为稳定单例，不会触发重跑）。
final playerProvider = NotifierProvider<PlayerNotifier, FysgPlayerState>(
  PlayerNotifier.new,
);

enum PlaybackMode { sequence, shuffle, single }

class FysgPlayerState {
  final bool isPlaying;
  final Song? currentSong;
  final Duration position;
  final Duration duration;
  final List<Song> queue;
  final int currentIndex;
  final PlaybackMode mode;
  final double speed;

  const FysgPlayerState({
    this.isPlaying = false,
    this.currentSong,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.queue = const [],
    this.currentIndex = -1,
    this.mode = PlaybackMode.sequence,
    this.speed = 1.0,
  });

  FysgPlayerState copyWith({
    bool? isPlaying,
    Song? currentSong,
    bool clearCurrentSong = false,
    Duration? position,
    Duration? duration,
    List<Song>? queue,
    int? currentIndex,
    PlaybackMode? mode,
    double? speed,
  }) {
    return FysgPlayerState(
      isPlaying: isPlaying ?? this.isPlaying,
      currentSong: clearCurrentSong ? null : (currentSong ?? this.currentSong),
      position: position ?? this.position,
      duration: duration ?? this.duration,
      queue: queue ?? this.queue,
      currentIndex: currentIndex ?? this.currentIndex,
      mode: mode ?? this.mode,
      speed: speed ?? this.speed,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FysgPlayerState &&
          runtimeType == other.runtimeType &&
          isPlaying == other.isPlaying &&
          currentSong == other.currentSong &&
          position == other.position &&
          duration == other.duration &&
          listEquals(queue, other.queue) &&
          currentIndex == other.currentIndex &&
          mode == other.mode &&
          speed == other.speed;

  @override
  int get hashCode => Object.hash(
    isPlaying,
    currentSong,
    position,
    duration,
    Object.hashAll(queue),
    currentIndex,
    mode,
    speed,
  );
}

class PlayerNotifier extends Notifier<FysgPlayerState>
    implements AppAudioHandlerDelegate {
  final AudioPlayer _audioPlayer = AudioPlayer();
  late final FysgService _service;
  late final DownloadService _downloadService;
  int _queueBuildToken = 0;
  bool _suppressIndexSync = false;
  bool _expansionInFlight = false;
  ProcessingState _processingState = ProcessingState.idle;
  final Map<int, int> _songLoadRetryCount = {};
  bool _queueStateRestored = false;
  int? _lastHistorySongId;
  DateTime _lastPositionPersist = DateTime.now();
  // 后台同步节流：position ~10次/s，不节流则持续跨 isolate
  DateTime _lastPlaybackSync = DateTime.fromMillisecondsSinceEpoch(0);
  bool? _lastSyncPlaying;
  ProcessingState? _lastSyncProcessing;
  DateTime _lastPositionStateUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  int _consecutiveAutoSkips = 0;
  bool _failureHandling = false;
  late final QueuePersistence _persistence;
  late final QueueExpander _expander;
  late final PrefetchManager _prefetch;
  static const _songResolver = SongResolver();

  /// 冷启动恢复队列时待使用的续播位置，
  /// 在队列展开完成、真正加载音源时一次性消费
  Duration _pendingRestorePosition = Duration.zero;

  /// 播放中定期持久化进度的间隔，避免频繁写 SharedPreferences
  static const _positionPersistInterval = Duration(seconds: 5);

  // Stream 订阅管理，防止内存泄漏
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  bool _isDisposed = false;
  bool _initialized = false;

  @override
  FysgPlayerState build() {
    _service = ref.watch(fysgServiceProvider);
    _downloadService = ref.watch(downloadServiceProvider);
    _persistence = QueuePersistence(ref);
    _expander = QueueExpander(
      service: _service,
      downloads: _downloadService,
      resolver: _songResolver,
    );
    _prefetch = PrefetchManager(
      downloads: _downloadService,
      onPrefetchReady: _onPrefetchReady,
    );
    // build 重跑时实例保留：只初始化一次，避免重复订阅/恢复队列
    if (!_initialized) {
      _initialized = true;
      // 异步初始化必须捕获错误：否则任何一次早期异常都会变成
      // unhandled async error，并让后续订阅/队列恢复全部中断。
      unawaited(
        _init().catchError((Object e, StackTrace st) {
          AppLog.d('Player init failed: $e\n$st');
        }),
      );
      // Notifier 没有可 override 的 dispose（同步），cancel 的 Future 无法 await，
      // 用 unawaited 显式标记“故意不等待”；同时解绑音频通知 delegate，
      // 防止静态单例持有已释放对象。
      ref.onDispose(() {
        _isDisposed = true;
        for (final subscription in _subscriptions) {
          unawaited(subscription.cancel());
        }
        _subscriptions.clear();
        AppAudioService.handler?.detachDelegate(this);
        _persistence.dispose();
        unawaited(_audioPlayer.dispose());
      });
    }
    return const FysgPlayerState();
  }

  bool get _mounted => !_isDisposed;

  static PlaybackMode _parsePlaybackMode(String? raw) {
    return switch (raw) {
      'shuffle' => PlaybackMode.shuffle,
      'single' => PlaybackMode.single,
      _ => PlaybackMode.sequence,
    };
  }

  Future<void> _applyPlaybackMode(PlaybackMode mode) async {
    try {
      switch (mode) {
        case PlaybackMode.sequence:
          await _audioPlayer.setLoopMode(LoopMode.all);
          await _audioPlayer.setShuffleModeEnabled(false);
          break;
        case PlaybackMode.shuffle:
          await _audioPlayer.setLoopMode(LoopMode.all);
          await _audioPlayer.setShuffleModeEnabled(true);
          break;
        case PlaybackMode.single:
          await _audioPlayer.setLoopMode(LoopMode.one);
          await _audioPlayer.setShuffleModeEnabled(false);
          break;
      }
    } catch (e) {
      AppLog.d('Apply playback mode failed: $e');
    }
  }

  Future<void> _init() async {
    final restoredMode = _parsePlaybackMode(_persistence.loadPlaybackMode());

    // Set the playlist as audio source to enable media controls
    try {
      await _audioPlayer.setAudioSources(const []);
      await _applyPlaybackMode(restoredMode);
    } catch (e) {
      AppLog.d('Error initializing audio player: $e');
    }

    // 注意：不能在 build() 同步阶段读取 state（Riverpod 会抛
    // “Tried to read the state of an uninitialized provider”），
    // 否则 _init 在第一个 await 前就中断，playerStateStream 等订阅
    // 永远不会注册，表现为播放按钮/进度一直不更新。等首次 await 后再读。
    if (_mounted && restoredMode != state.mode) {
      state = state.copyWith(mode: restoredMode);
    }

    // 接入通知栏/锁屏/耳机的播放控制指令
    AppAudioService.handler?.attachDelegate(this);

    // 使用订阅列表管理所有 Stream 订阅
    _subscriptions.add(
      _audioPlayer.playerStateStream.listen(
        (playerState) {
          _processingState = playerState.processingState;
          // 成功加载并播放后重置连续失败/重试状态
          if (playerState.playing &&
              playerState.processingState == ProcessingState.ready) {
            _consecutiveAutoSkips = 0;
            final current = state.currentSong;
            if (current != null) _songLoadRetryCount[current.id] = 0;
          }
          _syncBackgroundPlayback();
          if (!_mounted || state.isPlaying == playerState.playing) return;
          state = state.copyWith(isPlaying: playerState.playing);
          if (playerState.playing) {
            _logHistoryIfNeeded();
          } else {
            // 暂停时持久化位置，保证下次冷启动可续播
            _persistPlaybackState(includePosition: true);
          }
        },
        onError: (Object e, StackTrace st) {
          AppLog.d('PlayerStateStream error: $e');
        },
      ),
    );

    _subscriptions.add(
      _audioPlayer.currentIndexStream.listen(
        (index) {
          if (_suppressIndexSync) return;
          if (index != null && index < state.queue.length && _mounted) {
            _songLoadRetryCount[state.queue[index].id] = 0;
            _prefetch.resetForNewSong();
            final song = state.queue[index];
            if (state.currentIndex != index) {
              state = state.copyWith(
                currentIndex: index,
                currentSong: song,
                position: Duration.zero,
                duration: _audioPlayer.duration ?? Duration.zero,
              );
              _persistPlaybackState();
              _syncBackgroundNowPlaying(song);
              _logHistoryIfNeeded();
            }
          }
        },
        onError: (Object e, StackTrace st) {
          AppLog.d('CurrentIndexStream error: $e');
        },
      ),
    );

    _subscriptions.add(
      _audioPlayer.positionStream.listen(
        (position) {
          if (!_mounted || state.position == position) return;
          // position state 节流到 500ms：秒级 UI 足够，高频 copyWith 只增 GC
          final now = DateTime.now();
          final secondChanged = position.inSeconds != state.position.inSeconds;
          if (!secondChanged &&
              now.difference(_lastPositionStateUpdate) <
                  AppConstants.positionStateMinInterval) {
            return;
          }
          _lastPositionStateUpdate = now;
          state = state.copyWith(position: position);
          _syncBackgroundPlayback();
          _maybePersistPosition();
          _maybePrefetchNext(position);
        },
        onError: (Object e, StackTrace st) {
          AppLog.d('PositionStream error: $e');
        },
      ),
    );

    _subscriptions.add(
      _audioPlayer.speedStream.listen(
        (speed) {
          if (!_mounted || state.speed == speed) return;
          state = state.copyWith(speed: speed);
        },
        onError: (Object e, StackTrace st) {
          AppLog.d('SpeedStream error: $e');
        },
      ),
    );

    _subscriptions.add(
      _audioPlayer.durationStream.listen(
        (duration) {
          final nextDuration = duration ?? Duration.zero;
          if (!_mounted || state.duration == nextDuration) return;
          state = state.copyWith(duration: nextDuration);
          // 拿到真实时长后回填锁屏/通知栏 MediaItem，使系统进度条可拖动并显示总时长
          _syncBackgroundNowPlaying(state.currentSong);
        },
        onError: (Object e, StackTrace st) {
          AppLog.d('DurationStream error: $e');
        },
      ),
    );

    _subscriptions.add(
      _audioPlayer.errorStream.listen(
        (error) {
          if (!_mounted || _suppressIndexSync) return;
          AppLog.d(
            'Playback error (${error.code}, index=${error.index}): ${error.message}',
          );
          unawaited(_handleSongLoadFailure('player_error_${error.code}'));
        },
        onError: (Object e, StackTrace st) {
          AppLog.d('ErrorStream error: $e');
        },
      ),
    );

    // 注：LoopMode 已处理 completed 自动下一首，无需手动监听 playbackEventStream；
    // 播放错误统一由 errorStream + 各播放 Future 的错误处理接入 _handleSongLoadFailure。

    await _restoreQueueState();
  }

  /// 统一处理播放器异步操作失败：捕获 Future 错误并转交加载失败处理器，
  /// 避免 play/seek 失败成为未捕获的异步异常或让播放静默卡住。
  Future<void> _runPlayerAction(
    Future<void> Function() action,
    String reason, {
    bool handleLoadFailure = true,
  }) async {
    try {
      await action();
    } catch (e, st) {
      AppLog.d('$reason failed: $e\n$st');
      if (handleLoadFailure && _mounted) {
        await _handleSongLoadFailure(reason);
      }
    }
  }

  void _startPlayback() {
    unawaited(_runPlayerAction(() => _audioPlayer.play(), 'play'));
  }

  void _resetFailureStateForManualAction() {
    _consecutiveAutoSkips = 0;
    final song = state.currentSong;
    if (song != null) _songLoadRetryCount[song.id] = 0;
  }

  Future<void> playSong(
    Song song, {
    bool keepQueue = false,
    int retryCount = 0,
  }) async {
    _resetFailureStateForManualAction();
    try {
      // If we are playing from a queue and this song is in the queue, just seek to it
      if (keepQueue && state.queue.isNotEmpty) {
        final index = state.queue.indexWhere((s) => s.id == song.id);
        if (index != -1) {
          if (_audioPlayer.sequence.length == state.queue.length) {
            await _audioPlayer.seek(Duration.zero, index: index);
            _startPlayback();
          } else {
            await logQueue(List<Song>.from(state.queue), index);
          }
          return;
        }
      }

      // Single song or new queue
      await logQueue([song], 0);
    } catch (e) {
      AppLog.d("Error playing song (retry $retryCount): $e");
      if (retryCount < AppConstants.maxSongLoadRetries) {
        await Future<void>.delayed(const Duration(seconds: 1));
        return playSong(song, keepQueue: keepQueue, retryCount: retryCount + 1);
      }
      await _handleSongLoadFailure('play_song_failed');
    }
  }

  Future<void> _handleSongLoadFailure(String reason) async {
    if (!_mounted || _failureHandling) return;
    final currentSong = state.currentSong;
    if (currentSong == null) return;
    // 单曲队列下无下一首可跳，避免 next(auto:true) 死循环跳歌
    if (state.queue.length <= 1) {
      AppLog.d(
        'Single-song queue, stop retry for ${currentSong.id}, reason: $reason',
      );
      _songLoadRetryCount[currentSong.id] = 0;
      return;
    }

    _failureHandling = true;
    try {
      final retries = (_songLoadRetryCount[currentSong.id] ?? 0) + 1;
      _songLoadRetryCount[currentSong.id] = retries;

      if (retries <= AppConstants.maxSongLoadRetries) {
        AppLog.d(
          'Retry loading song ${currentSong.id} ($retries/${AppConstants.maxSongLoadRetries}), reason: $reason',
        );
        try {
          await _audioPlayer.seek(Duration.zero);
          _startPlayback();
          return;
        } catch (e) {
          AppLog.d('Retry failed for song ${currentSong.id}: $e');
        }
      }

      // 连续自动跳歌熔断：重试耗尽的坏资源连续出现时停下来，而不是无限 next()
      _consecutiveAutoSkips++;
      if (_consecutiveAutoSkips > AppConstants.maxConsecutiveAutoSkips) {
        AppLog.d(
          'Too many consecutive auto-skips ($_consecutiveAutoSkips), stop auto-next',
        );
        _songLoadRetryCount[currentSong.id] = 0;
        try {
          await _audioPlayer.pause();
        } catch (_) {}
        return;
      }
      AppLog.d(
        'Skip song ${currentSong.id} after retries exhausted, reason: $reason',
      );
      _songLoadRetryCount[currentSong.id] = 0;
      next(auto: true);
    } finally {
      _failureHandling = false;
    }
  }

  void _maybePrefetchNext(Duration position) {
    final nextIndex = _resolveNextIndexForPrefetch();
    if (nextIndex == null) return;
    if (nextIndex < 0 || nextIndex >= state.queue.length) return;
    _prefetch.maybePrefetch(
      position: position,
      duration: state.duration,
      queue: state.queue,
      nextSong: state.queue[nextIndex],
    );
  }

  /// 预取落盘后将播放器队列中下一首的在线 AudioSource 热替换为本地文件，
  /// 确保当前播放队列立即用到预取文件而非再次走网络流。
  Future<void> _onPrefetchReady(Song song, File file) async {
    if (!_mounted || _suppressIndexSync) return;
    final idx = state.queue.indexWhere((s) => s.id == song.id);
    if (idx < 0 || idx == state.currentIndex) return;
    if (_audioPlayer.sequence.length != state.queue.length) return;
    final existingSource = _audioPlayer.sequence[idx];
    if (existingSource is UriAudioSource &&
        existingSource.uri.isScheme('file')) {
      return;
    }
    final token = _queueBuildToken;
    _suppressIndexSync = true;
    try {
      await _audioPlayer.insertAudioSource(idx, AudioSource.file(file.path));
      if (!_mounted || token != _queueBuildToken) return;
      await _audioPlayer.removeAudioSourceAt(idx + 1);
    } catch (e) {
      AppLog.d('Swap prefetched source failed for ${song.id}: $e');
    } finally {
      if (token == _queueBuildToken) {
        _suppressIndexSync = false;
      }
    }
  }

  int? _resolveNextIndexForPrefetch() {
    if (state.queue.isEmpty || state.currentIndex < 0) return null;
    switch (state.mode) {
      case PlaybackMode.single:
        return null;
      case PlaybackMode.sequence:
        return cyclicNextIndex(state.currentIndex, state.queue.length);
      case PlaybackMode.shuffle:
        return _audioPlayer.nextIndex;
    }
  }

  Future<DownloadResult?> downloadCurrentSong({
    void Function(int received, int total)? onProgress,
  }) async {
    final song = state.currentSong;
    if (song == null) return null;

    try {
      if (await _downloadService.isDownloaded(song.id)) {
        return DownloadResult.alreadyDownloaded;
      }
      final url = song.url;
      if (url == null || url.isEmpty) {
        return DownloadResult.failed;
      }

      if (onProgress == null) {
        // Start download in background
        _downloadService
            .downloadSong(song)
            .then((_) {
              AppLog.d('Downloaded ${song.name}');
              _downloadService.markDownloaded(song.id);
              // 下载完成后刷新"已下载"列表
              if (_mounted) ref.invalidate(downloadedSongsProvider);
            })
            .catchError((Object e) {
              AppLog.d('Download error: $e');
            });
        return DownloadResult.started;
      }

      try {
        await _downloadService.downloadSong(song, onProgress: onProgress);
        _downloadService.markDownloaded(song.id);
        if (_mounted) ref.invalidate(downloadedSongsProvider);
        return DownloadResult.started;
      } catch (e) {
        AppLog.d('Download error: $e');
        return DownloadResult.failed;
      }
    } catch (e) {
      AppLog.d('Download error: $e');
      return DownloadResult.failed;
    }
  }

  void cancelCurrentDownload() {
    final song = state.currentSong;
    if (song != null) _downloadService.cancelDownload(song.id);
  }

  Future<void> logQueue(
    List<Song> songs,
    int index, {
    bool auto = false,
  }) async {
    if (songs.isEmpty) return;
    if (index < 0 || index >= songs.length) return;
    if (!auto) _resetFailureStateForManualAction();

    // 超长队列截断：以点击位置为中心保留窗口，避免 500 首全量解析 + 快照膨胀
    final window = centeredQueueWindow<Song>(
      songs,
      index,
      maxItems: AppConstants.maxQueueItems,
    );
    final songsToPlay = window.window;
    index = window.index;

    final buildToken = ++_queueBuildToken;
    _expansionInFlight = false;
    final preferred = await _expander.buildEntry(songsToPlay[index]);
    if (!_mounted || buildToken != _queueBuildToken) return;
    var firstPlayable = preferred;
    var chosenOriginalIndex = index;
    if (firstPlayable == null) {
      for (var offset = 0; offset < songsToPlay.length; offset++) {
        final originalIndex = (index + offset) % songsToPlay.length;
        final song = songsToPlay[originalIndex];
        firstPlayable = await _expander.buildEntry(song);
        if (!_mounted || buildToken != _queueBuildToken) return;
        if (firstPlayable != null) {
          chosenOriginalIndex = originalIndex;
          break;
        }
      }
    }

    if (firstPlayable == null) {
      AppLog.d('No playable songs in queue');
      return;
    }

    final displayQueue = List<Song>.from(songsToPlay);
    final safeDisplayIndex =
        (chosenOriginalIndex >= 0 && chosenOriginalIndex < displayQueue.length)
        ? chosenOriginalIndex
        : index;
    // 立即用已解析的条目替换展示列表中的当前项（如补全后的 url/歌词），
    // 避免展开完成前后 currentSong 缺字段（下载/分享/歌词都会受影响）。
    displayQueue[safeDisplayIndex] = firstPlayable.song;

    // Show full list immediately; keep index stream from remapping to stale index 0.
    state = state.copyWith(
      queue: displayQueue,
      currentIndex: safeDisplayIndex,
      currentSong: displayQueue[safeDisplayIndex],
      position: Duration.zero,
      duration: Duration.zero,
    );
    _persistQueueCache();
    _persistPlaybackState();
    _syncBackgroundNowPlaying(displayQueue[safeDisplayIndex]);
    _suppressIndexSync = true;

    try {
      await _audioPlayer.setAudioSources(
        [firstPlayable.source],
        initialIndex: 0,
        preload: true,
      );
    } catch (e) {
      AppLog.d('setAudioSources(first) failed: $e, retry with fresh url');
      // 首个音源加载失败（过期 url 等）：刷新详情拿新地址重试一次，
      // 重试仍失败则复位标记并走失败处理，避免 _suppressIndexSync 永久为 true。
      final refreshed = await _expander.buildEntry(
        songsToPlay[safeDisplayIndex],
        refreshUrl: true,
      );
      if (!_mounted || buildToken != _queueBuildToken) return;
      if (refreshed == null) {
        _suppressIndexSync = false;
        _handleSongLoadFailure('first_source_failed');
        return;
      }
      firstPlayable = refreshed;
      try {
        await _audioPlayer.setAudioSources(
          [firstPlayable.source],
          initialIndex: 0,
          preload: true,
        );
        if (!_mounted || buildToken != _queueBuildToken) return;
        final updatedQueue = List<Song>.from(state.queue);
        if (safeDisplayIndex >= 0 && safeDisplayIndex < updatedQueue.length) {
          updatedQueue[safeDisplayIndex] = firstPlayable.song;
        }
        state = state.copyWith(
          queue: updatedQueue,
          currentSong: firstPlayable.song,
        );
      } catch (e2) {
        AppLog.d('setAudioSources(first) retry failed: $e2');
        if (buildToken == _queueBuildToken) _suppressIndexSync = false;
        _handleSongLoadFailure('first_source_retry_failed');
        return;
      }
    }

    if (!_mounted || buildToken != _queueBuildToken) return;
    try {
      await _audioPlayer.seek(Duration.zero, index: 0);
    } catch (e) {
      AppLog.d('seek after setAudioSources failed: $e');
    }
    // 播放失败由 _startPlayback 内的 Future 错误处理捕获并走失败重试/跳歌。
    _startPlayback();

    _expansionInFlight = true;
    unawaited(
      _expandQueueInBackground(
        songs: songsToPlay,
        currentSongSnapshot: firstPlayable.song,
        buildToken: buildToken,
      ),
    );
  }

  void _logHistoryIfNeeded() {
    final song = state.currentSong;
    if (song == null) return;
    if (_lastHistorySongId == song.id) return;
    _lastHistorySongId = song.id;
    ref.read(recentSongsProvider.notifier).add(song);
  }

  Future<void> restoreCachedQueue() async {
    await _restoreQueueState();
  }

  Future<void> _restoreQueueState() async {
    if (_queueStateRestored) return;
    _queueStateRestored = true;

    try {
      // 文件级队列快照（自动回退并迁移旧 SP 数据）
      final cachedSongs = await _persistence.loadQueueCache();
      if (cachedSongs.isEmpty) return;

      // 使用通过 Riverpod 注入的 SharedPreferences 实例（仅读轻量 index/position）
      final prefs = ref.read(sharedPreferencesProvider);

      final savedIndex = prefs.getInt(AppConstants.spQueueIndexKey) ?? 0;
      final savedId = prefs.getInt(AppConstants.spQueueSongIdKey);
      final savedPositionMs =
          prefs.getInt(AppConstants.spQueuePositionKey) ?? 0;
      var index = savedIndex.clamp(0, cachedSongs.length - 1);
      if (savedId != null) {
        final byId = cachedSongs.indexWhere((s) => s.id == savedId);
        if (byId != -1) {
          index = byId;
        }
      }

      // 冷启动先刷新当前歌曲详情：缓存的 url 可能已过期，
      // 先拿到新地址再进播放器，避免整队 setAudioSources 因一个坏地址失败。
      var restoreSongs = cachedSongs;
      try {
        final refreshed = await _expander
            .buildEntry(cachedSongs[index], refreshUrl: true)
            .timeout(const Duration(seconds: 8));
        if (refreshed != null) {
          restoreSongs = List<Song>.from(cachedSongs);
          restoreSongs[index] = refreshed.song;
        }
      } catch (e) {
        AppLog.d('Restore refresh failed, use cached url: $e');
      }

      state = state.copyWith(
        queue: restoreSongs,
        currentIndex: index,
        currentSong: restoreSongs[index],
        isPlaying: false,
        position: Duration(milliseconds: savedPositionMs),
        duration: Duration.zero,
      );
      _syncBackgroundNowPlaying(restoreSongs[index]);

      _suppressIndexSync = true;
      final buildToken = ++_queueBuildToken;
      // 记录待恢复位置，待队列展开加载音源时通过 initialPosition 生效
      // （音源未加载前直接 seek 不会生效）
      if (savedPositionMs > 0) {
        _pendingRestorePosition = Duration(milliseconds: savedPositionMs);
      }
      _expansionInFlight = true;
      unawaited(
        _expandQueueInBackground(
          songs: restoreSongs,
          currentSongSnapshot: restoreSongs[index],
          buildToken: buildToken,
        ),
      );
    } catch (e) {
      AppLog.d('Restore queue failed: $e');
      _suppressIndexSync = false;
      _pendingRestorePosition = Duration.zero;
    }
  }

  Future<void> _persistQueueCache() async {
    if (state.queue.isEmpty || state.currentIndex < 0) return;
    _persistence.schedulePersistQueueCache(state.queue);
  }

  Future<void> _persistPlaybackState({bool includePosition = false}) async {
    if (state.queue.isEmpty || state.currentIndex < 0) return;
    if (includePosition) {
      // 含位置的关键写立即落盘；纯 index 写走防抖
      await _persistence.persistPlaybackStateNow(
        currentIndex: state.currentIndex,
        currentSongId: state.currentSong?.id,
        positionMs: state.position.inMilliseconds,
        includePosition: true,
      );
    } else {
      _persistence.schedulePersistPlaybackState(
        currentIndex: state.currentIndex,
        currentSongId: state.currentSong?.id,
        positionMs: state.position.inMilliseconds,
      );
    }
  }

  Future<void> _expandQueueInBackground({
    required List<Song> songs,
    required Song currentSongSnapshot,
    required int buildToken,
  }) async {
    try {
      // 并发解析（本地文件/详情请求混合），保持原始顺序。
      // 邻近优先：先解当前及前后，首屏可更快就绪；并发 3 限流省流量。
      final entries = List<PlayableEntry?>.filled(songs.length, null);
      var startIndex = songs.indexWhere((s) => s.id == currentSongSnapshot.id);
      if (startIndex < 0) startIndex = 0;
      final order = QueueExpander.expandOrder(songs.length, startIndex);
      var cursor = 0;
      Future<void> worker() async {
        while (true) {
          final orderPos = cursor++;
          if (orderPos >= order.length) return;
          final index = order[orderPos];
          if (!_mounted || buildToken != _queueBuildToken) return;
          try {
            entries[index] = await _expander.buildEntry(songs[index]);
          } catch (e) {
            AppLog.d('Expand entry failed for ${songs[index].id}: $e');
            entries[index] = null;
          }
        }
      }

      const concurrency = 3;
      await Future.wait(
        List.generate(concurrency, (_) => worker(), growable: false),
      );

      // 按当前 state.queue 对齐展开结果：展开期间用户可能删除了非当前歌曲，
      // 或详情合并更新了当前歌曲字段，不能直接用旧快照整体覆盖。
      final playableSongs = <Song>[];
      final sources = <AudioSource>[];
      var snapshotPos = 0;
      for (final song in state.queue) {
        while (snapshotPos < songs.length && songs[snapshotPos].id != song.id) {
          snapshotPos++;
        }
        if (snapshotPos >= songs.length) continue;
        final entry = entries[snapshotPos];
        snapshotPos++;
        if (entry == null) continue;
        final merged = _mergeSong(entry.song, song);
        playableSongs.add(merged);
        sources.add(entry.source);
      }

      if (!_mounted ||
          buildToken != _queueBuildToken ||
          playableSongs.isEmpty) {
        if (buildToken == _queueBuildToken) {
          _suppressIndexSync = false;
        }
        return;
      }

      var currentIndex = playableSongs.indexWhere(
        (song) => _isSameSong(song, currentSongSnapshot),
      );
      if (currentIndex < 0) {
        currentIndex = playableSongs.indexWhere(
          (song) => song.id == currentSongSnapshot.id,
        );
      }
      if (currentIndex < 0) {
        if (buildToken == _queueBuildToken) _suppressIndexSync = false;
        return;
      }

      final resumePosition = _audioPlayer.playing
          ? _audioPlayer.position
          : _pendingRestorePosition;
      final isColdRestore =
          _pendingRestorePosition > Duration.zero ||
          _audioPlayer.sequence.isEmpty;
      _pendingRestorePosition = Duration.zero;
      final shouldResume = _audioPlayer.playing;

      try {
        if (!isColdRestore && _audioPlayer.sequence.length == 1) {
          // 当前已在播放首曲：用前后增量插入代替全量 setAudioSources，
          // 避免重置底层解码管线引发播放中断/重缓冲卡顿。
          if (currentIndex > 0) {
            await _audioPlayer.insertAudioSources(
              0,
              sources.sublist(0, currentIndex),
            );
          }
          if (!_mounted || buildToken != _queueBuildToken) return;
          if (currentIndex + 1 < sources.length) {
            await _audioPlayer.addAudioSources(
              sources.sublist(currentIndex + 1),
            );
          }
        } else {
          await _audioPlayer.setAudioSources(
            sources,
            initialIndex: currentIndex,
            initialPosition: resumePosition,
            preload: true,
          );
        }
        if (state.mode == PlaybackMode.shuffle) {
          await _audioPlayer.setShuffleModeEnabled(true);
        }
      } catch (e) {
        AppLog.d('setAudioSources(expand) failed: $e');
        // 后台展开失败不打断当前播放：只复位标记，不触碰 state/position。
        if (buildToken == _queueBuildToken) _suppressIndexSync = false;
        _pendingRestorePosition = Duration.zero;
        return;
      }

      if (!_mounted || buildToken != _queueBuildToken) return;

      state = state.copyWith(
        queue: playableSongs,
        currentIndex: currentIndex,
        currentSong: playableSongs[currentIndex],
      );
      _syncBackgroundNowPlaying(playableSongs[currentIndex]);
      _suppressIndexSync = false;

      if (shouldResume && !_audioPlayer.playing) {
        _startPlayback();
      }
    } catch (e) {
      AppLog.d('Expand queue failed: $e');
      if (buildToken == _queueBuildToken) _suppressIndexSync = false;
      _pendingRestorePosition = Duration.zero;
    } finally {
      if (buildToken == _queueBuildToken) _expansionInFlight = false;
    }
  }

  Future<void> ensureCurrentSongDetailsLoaded() async {
    final song = state.currentSong;
    if (song == null) return;
    await ensureSongDetailsLoaded(song.id);
  }

  Future<void> ensureSongDetailsLoaded(int songId) async {
    Song? baseSong;
    if (state.currentSong?.id == songId) {
      baseSong = state.currentSong;
    } else {
      for (final song in state.queue) {
        if (song.id == songId) {
          baseSong = song;
          break;
        }
      }
    }
    if (baseSong == null) return;
    if ((baseSong.lyrics?.isNotEmpty ?? false)) return;

    // 统一复用 FysgService 内的 LRU 缓存与 inFlight 请求去重
    final cached = _service.getCachedSongDetails(songId);
    if (cached != null) {
      _mergeSongDetailsIntoState(cached);
      return;
    }

    final result = await _service.getSongDetails(songId);
    if (!_mounted) return;
    result.when(
      ok: (details) {
        _mergeSongDetailsIntoState(details);
      },
      err: (error) {
        AppLog.d('Failed to load song details for $songId: ${error.message}');
      },
    );
  }

  void _mergeSongDetailsIntoState(Song detailedSong) {
    Song? mergedCurrentSong = state.currentSong;
    var currentSongChanged = false;
    if (mergedCurrentSong?.id == detailedSong.id) {
      final merged = _mergeSong(mergedCurrentSong!, detailedSong);
      if (!_isSameSong(mergedCurrentSong, merged)) {
        mergedCurrentSong = merged;
        currentSongChanged = true;
      }
    }

    var queueChanged = false;
    final mergedQueue = <Song>[];
    for (final song in state.queue) {
      if (song.id != detailedSong.id) {
        mergedQueue.add(song);
        continue;
      }
      final merged = _mergeSong(song, detailedSong);
      mergedQueue.add(merged);
      if (!_isSameSong(song, merged)) {
        queueChanged = true;
      }
    }

    if (!currentSongChanged && !queueChanged) return;
    state = state.copyWith(
      currentSong: mergedCurrentSong,
      queue: queueChanged ? mergedQueue : state.queue,
    );
    _syncBackgroundNowPlaying(state.currentSong);
  }

  void _syncBackgroundNowPlaying(Song? song) {
    final handler = AppAudioService.handler;
    if (handler == null) return;
    handler.setNowPlaying(song, duration: state.duration);
    if (song != null) {
      // 切歌必须立即同步锁屏，否则封面/标题延迟 1s
      _syncBackgroundPlayback(force: true);
    }
  }

  void _syncBackgroundPlayback({bool force = false}) {
    final handler = AppAudioService.handler;
    if (handler == null) return;
    // 节流：1s 内且播放状态/加载状态未变则跳过跨 isolate 同步
    final now = DateTime.now();
    final playing = _audioPlayer.playing;
    if (!force &&
        now.difference(_lastPlaybackSync) <
            AppConstants.playbackSyncMinInterval &&
        _lastSyncPlaying == playing &&
        _lastSyncProcessing == _processingState) {
      return;
    }
    _lastPlaybackSync = now;
    _lastSyncPlaying = playing;
    _lastSyncProcessing = _processingState;
    handler.setPlayback(
      isPlaying: playing,
      hasCurrentSong: state.currentSong != null,
      position: _audioPlayer.position,
      bufferedPosition: _audioPlayer.bufferedPosition,
      speed: _audioPlayer.speed,
      processingState: _processingState,
    );
  }

  Song _mergeSong(Song base, Song details) =>
      _songResolver.mergeSong(base, details);

  bool _isSameSong(Song a, Song b) => _songResolver.isSameSong(a, b);

  Future<void> _maybePersistPosition() async {
    if (!_audioPlayer.playing) return;
    final now = DateTime.now();
    if (now.difference(_lastPositionPersist) < _positionPersistInterval) return;
    _lastPositionPersist = now;
    await _persistPlaybackState(includePosition: true);
  }

  /// 供 App 生命周期回调在退到后台时立即保存进度
  Future<void> persistPlaybackStateNow() async {
    _lastPositionPersist = DateTime.now();
    // 退后台时把防抖中未落盘的队列也刷掉，否则重启时 index/queue 错位。
    await _persistence.flushPending(
      currentIndex: state.currentIndex,
      currentSongId: state.currentSong?.id,
      positionMs: state.position.inMilliseconds,
    );
  }

  // --- 通知栏 / 锁屏 / 耳机线控指令入口 ---
  @override
  void onPlay() {
    _resetFailureStateForManualAction();
    _startPlayback();
  }

  @override
  void onPause() => unawaited(
    _runPlayerAction(_audioPlayer.pause, 'pause', handleLoadFailure: false),
  );

  @override
  void onSkipToNext() => next();

  @override
  void onSkipToPrevious() => previous();

  @override
  void onSeek(Duration position) => seek(position);

  @override
  void onStop() => stopPlayback();

  void togglePlayPause() {
    if (_audioPlayer.playing) {
      unawaited(
        _runPlayerAction(_audioPlayer.pause, 'pause', handleLoadFailure: false),
      );
      return;
    }
    // 冷启动恢复失败/展开中时 sequence 可能为空：此时空 play() 无反应，
    // 表现为“重启后点播放没反应”。有队列则重建当前队再播。
    final hasSource = _audioPlayer.sequence.isNotEmpty;
    if (!hasSource && state.queue.isNotEmpty && state.currentIndex >= 0) {
      final idx = state.currentIndex.clamp(0, state.queue.length - 1);
      unawaited(logQueue(List<Song>.from(state.queue), idx));
      return;
    }
    _resetFailureStateForManualAction();
    _startPlayback();
  }

  void stopPlayback() {
    unawaited(
      _runPlayerAction(_audioPlayer.stop, 'stop', handleLoadFailure: false),
    );
    state = state.copyWith(isPlaying: false);
    _persistPlaybackState(includePosition: true);
  }

  void seek(Duration position) {
    unawaited(_runPlayerAction(() => _audioPlayer.seek(position), 'seek'));
  }

  void toggleMode() {
    final modes = PlaybackMode.values;
    final nextIndex = (state.mode.index + 1) % modes.length;
    final newMode = modes[nextIndex];
    state = state.copyWith(mode: newMode);
    unawaited(_applyPlaybackMode(newMode));
    unawaited(_persistence.persistPlaybackMode(newMode.name));
  }

  void next({bool auto = false}) {
    if (!auto) _resetFailureStateForManualAction();
    final currentSong = state.currentSong;
    if (currentSong != null) {
      _songLoadRetryCount[currentSong.id] = 0;
    }
    if (state.queue.length <= 1) {
      // 单曲队列下 seekToNext 无意义，直接重播当前
      unawaited(
        _runPlayerAction(() => _audioPlayer.seek(Duration.zero), 'restart'),
      );
      if (auto) _startPlayback();
      return;
    }
    // 后台展开尚未完成时，_audioPlayer 里只有首曲，直接按队列索引切过去
    if (_audioPlayer.sequence.length < state.queue.length) {
      final nextIndex = cyclicNextIndex(state.currentIndex, state.queue.length);
      unawaited(logQueue(List<Song>.from(state.queue), nextIndex, auto: auto));
      return;
    }
    if (auto && state.mode == PlaybackMode.single && state.queue.length > 1) {
      final nextIndex = cyclicNextIndex(state.currentIndex, state.queue.length);
      unawaited(
        _runPlayerAction(
          () => _audioPlayer.seek(Duration.zero, index: nextIndex),
          'seek_next',
        ),
      );
      _startPlayback();
      return;
    }
    unawaited(_runPlayerAction(_audioPlayer.seekToNext, 'seek_next'));
  }

  void previous() {
    _resetFailureStateForManualAction();
    if (state.queue.length > 1 &&
        _audioPlayer.sequence.length < state.queue.length) {
      final prevIndex = cyclicPreviousIndex(
        state.currentIndex,
        state.queue.length,
      );
      unawaited(logQueue(List<Song>.from(state.queue), prevIndex));
      return;
    }
    unawaited(_runPlayerAction(_audioPlayer.seekToPrevious, 'seek_previous'));
  }

  /// 从当前播放队列中移除指定索引歌曲。
  Future<void> removeFromQueue(int index) async {
    if (index < 0 || index >= state.queue.length) return;
    if (state.queue.length <= 1) {
      _queueBuildToken++;
      _suppressIndexSync = false;
      _expansionInFlight = false;
      _pendingRestorePosition = Duration.zero;
      _songLoadRetryCount.clear();
      _consecutiveAutoSkips = 0;
      try {
        await _audioPlayer.stop();
        await _audioPlayer.setAudioSources(const []);
      } catch (_) {}
      state = state.copyWith(
        isPlaying: false,
        clearCurrentSong: true,
        position: Duration.zero,
        duration: Duration.zero,
        queue: const [],
        currentIndex: -1,
      );
      // 清空持久化队列与播放状态，避免重启后旧队列被恢复
      await _persistence.clearQueueCache();
      _syncBackgroundNowPlaying(null);
      _syncBackgroundPlayback(force: true);
      return;
    }

    final nextQueue = List<Song>.from(state.queue)..removeAt(index);
    final isPlayerSynced =
        !_expansionInFlight &&
        _audioPlayer.sequence.length == state.queue.length;
    final plan = queueRemovalPlan(
      queueLength: state.queue.length,
      currentIndex: state.currentIndex,
      removeIndex: index,
    );

    // 队列展开尚未完成（播放器 sequence 只有首曲）：直接按剩余队列重建，
    // 同时作废旧展开，避免展开完成时用旧快照把被删歌曲加回来。
    if (!isPlayerSynced) {
      await logQueue(nextQueue, plan.newCurrentIndex);
      return;
    }

    if (index < state.currentIndex) {
      final newIndex = plan.newCurrentIndex;
      _suppressIndexSync = true;
      try {
        await _audioPlayer.removeAudioSourceAt(index);
      } catch (_) {}
      _suppressIndexSync = false;
      state = state.copyWith(queue: nextQueue, currentIndex: newIndex);
      _persistQueueCache();
      _persistPlaybackState();
    } else if (index > state.currentIndex) {
      _suppressIndexSync = true;
      try {
        await _audioPlayer.removeAudioSourceAt(index);
      } catch (_) {}
      _suppressIndexSync = false;
      state = state.copyWith(queue: nextQueue);
      _persistQueueCache();
    } else {
      // 移除的是当前正在播放的歌曲
      final newIndex = plan.newCurrentIndex;
      _suppressIndexSync = true;
      try {
        await _audioPlayer.removeAudioSourceAt(index);
        if (newIndex == 0 && index >= nextQueue.length) {
          await _audioPlayer.seek(Duration.zero, index: 0);
        }
      } catch (_) {}
      _suppressIndexSync = false;
      final nextSong = nextQueue[newIndex];
      state = state.copyWith(
        queue: nextQueue,
        currentIndex: newIndex,
        currentSong: nextSong,
        position: Duration.zero,
        duration: _audioPlayer.duration ?? Duration.zero,
      );
      _persistQueueCache();
      _persistPlaybackState();
      _syncBackgroundNowPlaying(nextSong);
    }
  }
}

enum DownloadResult { started, alreadyDownloaded, failed }
