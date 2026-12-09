/// 应用常量配置
///
/// 后端地址支持 `--dart-define` 覆盖，便于切换测试/生产环境：
/// `flutter run --dart-define=FYSG_API_BASE=https://test.example.com`
class AppConstants {
  AppConstants._();

  // API 相关（可用 dart-define 覆盖，避免写死后一改版全挂）
  static const String apiBaseUrl = String.fromEnvironment(
    'FYSG_API_BASE',
    defaultValue: 'https://www.fysg.org',
  );
  static const String assetBaseUrl = String.fromEnvironment(
    'FYSG_ASSET_BASE',
    // 注意：资源 CDN 曾由服务端迁移（nanqiao.xyz 已下线），
    // 不要写死旧域名；运行时以 /api/app/config 下发的
    // image-domain/audio-domain 为准（见 AssetConfig），此处仅作兜底。
    defaultValue: 'https://sg-file.gooddaycoco.com',
  );
  static const String apiVersion = '5.1.7';
  static const String apiAppName = 'fuyinshige';
  static const String apiDevice = 'web';

  // 网络超时：之前全无 timeout，弱网会永久挂起
  static const Duration networkTimeout = Duration(seconds: 12);
  static const Duration downloadConnectTimeout = Duration(seconds: 15);
  static const Duration downloadReceiveTimeout = Duration(minutes: 5);
  static const int downloadMaxRetries = 3;

  // 默认请求头
  // 注：后端要求浏览器 Referer/Origin 才会放行，此处保留 UA 伪装并集中管理。
  static const Map<String, String> defaultHeaders = {
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36',
    'Referer': 'https://www.fysg.org/',
    'Origin': 'https://www.fysg.org',
  };

  // 缓存时间
  static const Duration searchCacheTtl = Duration(seconds: 45);
  // 歌曲详情在会话内视为常驻（LRU 容量淘汰）：TTL 仅作统一缓存 helper 的占位上限
  static const Duration songDetailsCacheTtl = Duration(days: 3650);
  static const Duration recommendCacheTtl = Duration(minutes: 2);
  static const Duration collectionCacheTtl = Duration(minutes: 2);

  // 缓存容量上限（LRU，防长会话无界增长）
  static const int searchCacheMaxEntries = 100;
  static const int recommendCacheMaxEntries = 20;
  static const int collectionCacheMaxEntries = 20;
  static const int songDetailsCacheMaxEntries = 300;

  // SharedPreferences Keys
  static const String spDownloadedSongs = 'downloaded_songs';
  static const String spPrefetchIndexKey = 'prefetch_song_ids';
  // 服务端下发的资源域名缓存（config 接口的 image-domain/audio-domain），
  // CDN 迁移后冷启动直接用上次的好域名，不等网络。
  static const String spImageDomainKey = 'asset_image_domain';
  static const String spAudioDomainKey = 'asset_audio_domain';
  static const String spQueueCacheKey = 'player_queue_cache';
  static const String spQueueIndexKey = 'player_queue_index';
  static const String spQueueSongIdKey = 'player_queue_song_id';
  static const String spQueuePositionKey = 'player_queue_position_ms';
  static const String spPlaybackModeKey = 'player_playback_mode';
  static const String spSearchHistory = 'search_history';
  static const String spRecentSongs = 'recent_songs';
  static const String spFavoritePlaylists = 'favorite_playlists';

  // 分页
  static const int defaultPageSize = 20;
  static const int defaultPage = 0;

  // 音频相关
  static const int maxSongLoadRetries = 2;
  static const int maxConsecutiveAutoSkips = 3;
  static const int prefetchMaxBytes = 256 * 1024 * 1024; // 256MB

  // 队列上限：展示/持久化/后台展开统一截断，避免 500 首全量网络解析 + SP 膨胀
  static const int maxQueueItems = 200;

  // 持久化防抖：切歌时全量 json.encode 大队列很贵，合并写盘
  static const Duration queuePersistDebounce = Duration(milliseconds: 500);

  // 播放页取色缓存上限（之前无界静态 Map，切歌越多内存越大）
  static const int paletteCacheMaxEntries = 30;

  // UI 相关
  static const double loadMoreTriggerExtent = 600.0;
  static const Duration searchDebounceMs = Duration(milliseconds: 300);
  // 列表预构建范围：之前全 800，过大；按机型取 250~500
  static const double listCacheExtent = 400.0;

  // 图片磁盘缓存：长列表 + 大封面双解码，限制数量与有效期
  static const int imageCacheMaxObjects = 200;
  static const Duration imageCacheStalePeriod = Duration(days: 7);

  // 内存图片缓存上限（默认 100MB/1000 张）：已访问 Tab 的 IndexedStack 会钉住
  // 已解码图片，低端机内存紧，收紧到 64MB/400 张，超出按 LRU 淘汰
  static const int imageMemoryCacheMaxBytes = 64 * 1024 * 1024;
  static const int imageMemoryCacheMaxCount = 400;

  // 启动时等域名刷新失败兜底的最长阻塞：超时后转后台继续，不再让弱网卡 Splash 约 8s
  static const Duration bootAssetRefreshBlockMax = Duration(seconds: 3);

  // 后台播放状态同步节流：之前 position ~10次/s 全量跨 isolate
  static const Duration playbackSyncMinInterval = Duration(seconds: 1);

  // position state 节流：100ms tick -> 500ms 落 state，秒级 UI 足够
  static const Duration positionStateMinInterval = Duration(milliseconds: 500);

  // 网络重试：弱网/5xx 指数退避
  static const int networkMaxRetries = 2;

  // 下载并发上限
  static const int maxConcurrentDownloads = 2;
}
