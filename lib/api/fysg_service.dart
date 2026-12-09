import 'package:dio/dio.dart';

import '../models/playlist.dart';
import '../models/search_suggestion.dart';
import '../models/song.dart';
import '../utils/app_log.dart';
import '../utils/constants.dart';
import '../utils/lru_cache.dart';
import '../utils/result.dart';
import 'asset_config.dart';

/// 分页结果：携带 total 后 UI 可用精确 hasMore，不再靠 `length >= size` 猜。
/// 实测 fysg.org 的 /songs、/playlists 均支持 page/size 并返回 data.count。
class PagedList<T> {
  final List<T> items;
  final int total;
  final int page;
  final int size;

  const PagedList({
    required this.items,
    required this.total,
    required this.page,
    required this.size,
  });

  bool get hasMore =>
      total >= 0 ? (page + 1) * size < total : items.length >= size;
}

class FysgService {
  static const String _apiBaseUrl = AppConstants.apiBaseUrl;

  static const Map<String, String> _commonQueryParams = {
    '_app': AppConstants.apiAppName,
    '_device': AppConstants.apiDevice,
    '_version': AppConstants.apiVersion,
    '_deviceId': '',
    '_cvr': '0',
  };

  /// 弱网/超时/5xx 指数退避重试；4xx（除 429 外语义明确）直接映射不重试。
  /// dio 统一承担 API + 下载两条链路，不再同时依赖 http。
  Future<Response<dynamic>> _get(
    String path, {
    Map<String, String>? query,
    CancelToken? cancelToken,
  }) async {
    Object? lastError;
    for (
      var attempt = 0;
      attempt <= AppConstants.networkMaxRetries;
      attempt++
    ) {
      try {
        final response = await _dio.get<dynamic>(
          path,
          queryParameters: {..._commonQueryParams, ...?query},
          cancelToken: cancelToken,
        );
        final status = response.statusCode ?? 0;
        if (status >= 500) {
          lastError = NetworkError.server(status);
        } else {
          return response;
        }
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) rethrow;
        if (_isRetryable(e)) {
          lastError = e;
        } else {
          final status = e.response?.statusCode;
          if (status != null) _throwForStatus(status, path);
          throw AppError.network('请求失败：${e.message ?? path}');
        }
      } catch (e) {
        lastError = e;
      }
      if (attempt < AppConstants.networkMaxRetries) {
        await Future<void>.delayed(
          Duration(milliseconds: 400 * (1 << attempt)),
        );
      }
    }
    final err = lastError;
    if (err is NetworkError) throw err;
    if (err is DioException) {
      final status = err.response?.statusCode ?? 0;
      if (status >= 500) throw NetworkError.server(status);
      if (status == 429) throw NetworkError.rateLimited();
      throw NetworkError.timeout('请求超时，请检查网络后重试');
    }
    throw AppError.network('请求超时，请检查网络后重试');
  }

  static bool _isRetryable(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.connectionError:
      case DioExceptionType.transformTimeout:
      case DioExceptionType.unknown:
        return true;
      case DioExceptionType.badResponse:
        final status = e.response?.statusCode ?? 0;
        return status >= 500;
      case DioExceptionType.cancel:
      case DioExceptionType.badCertificate:
        return false;
    }
  }

  /// 统一状态码映射：之前仅分 200/>=500/else，401/404/429 全归“请求失败”
  Never _throwForStatus(int statusCode, String action) {
    if (statusCode == 401 || statusCode == 403) {
      throw NetworkError.forbidden(statusCode);
    } else if (statusCode == 404) {
      throw AppError.notFound(action);
    } else if (statusCode == 429) {
      throw NetworkError.rateLimited();
    } else if (statusCode >= 500) {
      throw NetworkError.server(statusCode);
    } else {
      throw AppError.network('请求失败: $statusCode');
    }
  }

  // 全局统一的歌曲详情 LRU 缓存（PlayerNotifier 与 QueueExpander 共享此份，不再各持一份）
  final LruCache<int, _CacheEntry<Song>> _songDetailsCache =
      LruCache<int, _CacheEntry<Song>>(
        maxEntries: AppConstants.songDetailsCacheMaxEntries,
      );
  final Map<int, Future<Song>> _songDetailsInFlight = {};
  final LruCache<String, _CacheEntry<List<SearchSuggestion>>>
  _searchSuggestionsCache = LruCache(
    maxEntries: AppConstants.searchCacheMaxEntries,
  );
  final Map<String, Future<List<SearchSuggestion>>> _searchSuggestionsInFlight =
      {};
  final LruCache<String, _CacheEntry<PagedList<Song>>> _searchSongsCache =
      LruCache(maxEntries: AppConstants.searchCacheMaxEntries);
  final Map<String, Future<PagedList<Song>>> _searchSongsInFlight = {};
  final LruCache<String, _CacheEntry<PagedList<Song>>> _recommendedSongsCache =
      LruCache(maxEntries: AppConstants.recommendCacheMaxEntries);
  final Map<String, Future<PagedList<Song>>> _recommendedSongsInFlight = {};
  final LruCache<String, _CacheEntry<PagedList<Playlist>>> _collectionCache =
      LruCache(maxEntries: AppConstants.collectionCacheMaxEntries);
  final Map<String, Future<PagedList<Playlist>>> _collectionInFlight = {};
  final LruCache<String, _CacheEntry<PagedList<Song>>> _collectionSongsCache =
      LruCache(maxEntries: AppConstants.collectionCacheMaxEntries);
  final Map<String, Future<PagedList<Song>>> _collectionSongsInFlight = {};
  final Dio _dio;

  /// 同步读取已缓存的歌曲详情（命中时自动刷新 LRU 顺序）。
  Song? getCachedSongDetails(int songId) => _songDetailsCache.get(songId)?.data;

  FysgService({Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              baseUrl: _apiBaseUrl,
              connectTimeout: AppConstants.networkTimeout,
              receiveTimeout: AppConstants.networkTimeout,
              headers: AppConstants.defaultHeaders,
              responseType: ResponseType.json,
            ),
          );

  void dispose() {
    _dio.close(force: true);
  }

  // 检查缓存是否新鲜
  bool _isFresh(DateTime timestamp, Duration ttl) {
    return DateTime.now().difference(timestamp) < ttl;
  }

  /// 通用「TTL 缓存 + 并发去重」：此前搜索建议/搜索/推荐/歌单/歌单歌曲/详情
  /// 六处各写一份几乎相同逻辑（复制 + 维护成本翻倍），统一到这里。
  /// - [shareInFlight] 为 false 时每调用方独立发请求（搜索建议带 CancelToken 时），
  ///   互不取消，但成功结果仍回填共享缓存；
  /// - [bypassCacheRead] 为 true 时不查缓存、不共享在途请求（详情 forceRefresh），
  ///   结果仍回填缓存；
  /// - [copy] 对可变结果（如建议列表）做保护性复制，避免调用方改动污染缓存。
  Future<Result<T, AppError>> _cachedFetch<K, T>({
    required K key,
    required LruCache<K, _CacheEntry<T>> cache,
    required Map<K, Future<T>> inFlight,
    required Duration ttl,
    required Future<T> Function() fetch,
    bool shareInFlight = true,
    bool bypassCacheRead = false,
    T Function(T value)? copy,
  }) async {
    if (!bypassCacheRead) {
      final cached = cache.get(key);
      if (cached != null && _isFresh(cached.timestamp, ttl)) {
        return Result.ok(copy != null ? copy(cached.data) : cached.data);
      }
    }

    final existing = shareInFlight ? inFlight[key] : null;
    final request = existing ?? fetch();
    if (shareInFlight && existing == null) {
      inFlight[key] = request;
    }
    try {
      final result = await request;
      if (existing == null) {
        cache.put(key, _CacheEntry(timestamp: DateTime.now(), data: result));
      }
      return Result.ok(copy != null ? copy(result) : result);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        return Result.err(NetworkError('已取消', 'cancelled'));
      }
      AppLog.d('Cached fetch failed ($key): $e');
      return Result.err(AppError.unknown(e));
    } on AppError catch (e) {
      return Result.err(e);
    } catch (e) {
      AppLog.d('Cached fetch failed ($key): $e');
      return Result.err(AppError.unknown(e));
    } finally {
      if (shareInFlight && existing == null) {
        inFlight.remove(key);
      }
    }
  }

  static int _extractCount(Map<dynamic, dynamic> data) {
    for (final key in ['count', 'total', 'totalCount']) {
      final raw = data[key];
      final n = raw is int ? raw : int.tryParse('$raw');
      if (n != null) return n;
    }
    return -1;
  }

  /// dio 已按 json 解析；兼容 Map / List / 原始字符串三种形态。
  static Map<String, dynamic>? _responseMap(Response<dynamic> response) {
    final data = response.data;
    if (data is Map<String, dynamic>) return data;
    if (data is Map<dynamic, dynamic>) {
      return Map<String, dynamic>.from(data);
    }
    return null;
  }

  static List<Song> _parseSongList(dynamic list) {
    if (list is! List) return const [];
    return list
        .whereType<Map<dynamic, dynamic>>()
        .map(
          (item) => Song.fromJson(
            Map<String, dynamic>.from(item),
            assetBase: AssetConfig.imageBase,
            audioBase: AssetConfig.audioBase,
          ),
        )
        .toList();
  }

  /// 拉取服务端资源域名（image-domain/audio-domain），CDN 迁移时自动跟随。
  /// 失败不抛异常：调用方保留旧域名继续工作。
  Future<Map<String, String>> fetchAssetDomains() async {
    try {
      final response = await _get('/api/app/config');
      final jsonResponse = _responseMap(response);
      final data = jsonResponse?['data'];
      if (data is Map<dynamic, dynamic> && data['settings'] is List) {
        final domains = AssetConfig.parseDomains(data['settings'] as List);
        if (domains.isNotEmpty) {
          AssetConfig.applyDomains(domains);
        }
        return domains;
      }
    } catch (e) {
      AppLog.d('fetchAssetDomains failed: $e');
    }
    return const {};
  }

  /// 网页端同款：播放前按 id 批量换取真实播放地址（type=songUrl），
  /// 返回 id -> 相对路径（如 `/%E4%BD%A0...mp3`，已做 URL 编码）。
  /// 列表接口的 url 字段只做展示兜底，不直接用于播放。
  Future<Result<Map<int, String>, AppError>> getSongPlayUrls(
    List<int> ids,
  ) async {
    final valid = ids.where((id) => id != 0).toSet().toList();
    if (valid.isEmpty) return Result.ok(const {});
    try {
      final response = await _get(
        '/api/app/resourcesByIds',
        query: {'ids': valid.join(','), 'type': 'songUrl'},
      );
      final jsonResponse = _responseMap(response);
      final data = jsonResponse?['data'];
      if (data is! List) return Result.ok(const {});
      final urls = <int, String>{};
      for (final item in data) {
        if (item is! Map) continue;
        final id = int.tryParse('${item['id'] ?? ''}');
        final url = item['url'];
        if (id != null && id != 0 && url is String && url.isNotEmpty) {
          urls[id] = url;
        }
      }
      return Result.ok(urls);
    } on AppError catch (e) {
      return Result.err(e);
    } catch (e) {
      return Result.err(AppError.unknown(e));
    }
  }

  /// 获取搜索建议
  ///
  /// 返回 Result 类型以便调用方处理错误。传入独立 cancelToken 的请求不共享在途
  /// 请求，避免调用方 A 取消自己的 token 时把调用方 B 复用的请求一并取消。
  Future<Result<List<SearchSuggestion>, AppError>> getSearchSuggestions(
    String query, {
    int size = AppConstants.defaultPageSize,
    CancelToken? cancelToken,
  }) async {
    final normalized = query.trim();
    if (normalized.isEmpty) return Result.ok(const []);

    return _cachedFetch<String, List<SearchSuggestion>>(
      key: '${normalized.toLowerCase()}|$size',
      cache: _searchSuggestionsCache,
      inFlight: _searchSuggestionsInFlight,
      ttl: AppConstants.searchCacheTtl,
      shareInFlight: cancelToken == null,
      copy: (v) => List<SearchSuggestion>.from(v),
      fetch: () =>
          _fetchSearchSuggestions(normalized, size, cancelToken: cancelToken),
    );
  }

  Future<List<SearchSuggestion>> _fetchSearchSuggestions(
    String query,
    int size, {
    CancelToken? cancelToken,
  }) async {
    try {
      final response = await _get(
        '/api/app/songs-random-name',
        query: {'name': query, 'size': size.toString()},
        cancelToken: cancelToken,
      );

      final jsonResponse = _responseMap(response);
      if (jsonResponse == null) return [];
      if (jsonResponse['code'] == 0 && jsonResponse['data'] != null) {
        final data = jsonResponse['data'];
        if (data is List) {
          return data
              .whereType<Map<dynamic, dynamic>>()
              .map(
                (item) =>
                    SearchSuggestion.fromJson(Map<String, dynamic>.from(item)),
              )
              .toList();
        } else if (data is Map<dynamic, dynamic> && data['list'] != null) {
          return (data['list'] as List)
              .whereType<Map<dynamic, dynamic>>()
              .map(
                (item) =>
                    SearchSuggestion.fromJson(Map<String, dynamic>.from(item)),
              )
              .toList();
        }
      }
      return [];
    } on AppError {
      rethrow;
    } on DioException catch (e) {
      // 取消语义原样透传：上层 Result 会映射成 'cancelled'，
      // 之前统一包成网络失败导致 UI 的取消分支永远命中不了。
      if (e.type == DioExceptionType.cancel) rethrow;
      AppLog.d('Error fetching suggestions: $e');
      throw AppError.network('获取搜索建议失败');
    } catch (e) {
      AppLog.d('Error fetching suggestions: $e');
      throw AppError.network('获取搜索建议失败');
    }
  }

  /// 搜索歌曲（分页版，携带 total）
  Future<Result<PagedList<Song>, AppError>> searchSongsPaged(
    String query, {
    int page = AppConstants.defaultPage,
    int size = AppConstants.defaultPageSize,
  }) async {
    final normalized = query.trim();
    if (normalized.isEmpty) {
      return Result.ok(
        PagedList(items: const [], total: 0, page: page, size: size),
      );
    }

    return _cachedFetch<String, PagedList<Song>>(
      key: '${normalized.toLowerCase()}|$page|$size',
      cache: _searchSongsCache,
      inFlight: _searchSongsInFlight,
      ttl: AppConstants.searchCacheTtl,
      fetch: () => _fetchSearchSongs(normalized, page, size),
    );
  }

  Future<PagedList<Song>> _fetchSearchSongs(
    String query,
    int page,
    int size,
  ) async {
    try {
      final response = await _get(
        '/api/app/songs',
        query: {
          'name': query,
          'page': page.toString(),
          'size': size.toString(),
        },
      );

      final jsonResponse = _responseMap(response);
      if (jsonResponse == null) {
        return PagedList(items: const [], total: -1, page: page, size: size);
      }
      if (jsonResponse['code'] == 0 && jsonResponse['data'] != null) {
        final data = jsonResponse['data'];
        if (data is Map<dynamic, dynamic> && data['list'] != null) {
          return PagedList(
            items: _parseSongList(data['list']),
            total: _extractCount(data),
            page: page,
            size: size,
          );
        } else if (data is List) {
          return PagedList(
            items: _parseSongList(data),
            total: data.length,
            page: page,
            size: size,
          );
        }
      }
      return PagedList(items: const [], total: -1, page: page, size: size);
    } on AppError {
      rethrow;
    } catch (e) {
      AppLog.d('Error searching songs: $e');
      throw AppError.network('搜索歌曲失败');
    }
  }

  /// 获取推荐歌曲（分页版）
  Future<Result<PagedList<Song>, AppError>> getRecommendedSongsPaged({
    int page = AppConstants.defaultPage,
    int size = AppConstants.defaultPageSize,
  }) async {
    return _cachedFetch<String, PagedList<Song>>(
      key: '$page|$size',
      cache: _recommendedSongsCache,
      inFlight: _recommendedSongsInFlight,
      ttl: AppConstants.recommendCacheTtl,
      fetch: () => _fetchRecommendedSongs(page, size),
    );
  }

  Future<PagedList<Song>> _fetchRecommendedSongs(int page, int size) async {
    try {
      // Using "Top Played Monthly" as recommendation
      final response = await _get(
        '/api/app/songs',
        query: {
          'page': page.toString(),
          'size': size.toString(),
          'sort': 'playM',
        },
      );
      final jsonResponse = _responseMap(response);
      if (jsonResponse == null) {
        return PagedList(items: const [], total: -1, page: page, size: size);
      }
      if (jsonResponse['code'] == 0 && jsonResponse['data'] != null) {
        final data = jsonResponse['data'];
        if (data is Map<dynamic, dynamic> && data['list'] != null) {
          return PagedList(
            items: _parseSongList(data['list']),
            total: _extractCount(data),
            page: page,
            size: size,
          );
        }
      }
      return PagedList(items: const [], total: -1, page: page, size: size);
    } on AppError {
      rethrow;
    } catch (e) {
      AppLog.d('Error fetching recommended songs: $e');
      throw AppError.network('获取推荐歌曲失败');
    }
  }

  /// 获取歌曲详情（详情缓存有界 LRU）
  Future<Result<Song, AppError>> getSongDetails(
    int songId, {
    bool forceRefresh = false,
  }) async {
    return _cachedFetch<int, Song>(
      key: songId,
      cache: _songDetailsCache,
      inFlight: _songDetailsInFlight,
      ttl: AppConstants.songDetailsCacheTtl,
      bypassCacheRead: forceRefresh,
      shareInFlight: !forceRefresh,
      fetch: () => _fetchSongDetails(songId),
    );
  }

  Future<Song> _fetchSongDetails(int songId) async {
    try {
      final response = await _get('/api/app/songs/$songId');

      final jsonResponse = _responseMap(response);
      if (jsonResponse == null) {
        throw AppError.cache('无效的歌曲数据格式');
      }
      dynamic songData = jsonResponse;
      if (jsonResponse['data'] != null) {
        songData = jsonResponse['data'];
      }
      if (songData is! Map) {
        throw AppError.cache('无效的歌曲数据格式');
      }

      return Song.fromJson(
        Map<String, dynamic>.from(songData),
        assetBase: AssetConfig.imageBase,
        audioBase: AssetConfig.audioBase,
      );
    } on AppError {
      rethrow;
    } catch (e) {
      AppLog.d('Error fetching song details ($songId): $e');
      throw AppError.network('获取歌曲详情失败');
    }
  }

  // --- Playlist / Album APIs ---

  Future<Result<PagedList<Playlist>, AppError>> _fetchCollectionPaged(
    String endpoint, {
    int page = AppConstants.defaultPage,
    int size = AppConstants.defaultPageSize,
    String type = 'playlist',
  }) {
    return _cachedFetch<String, PagedList<Playlist>>(
      key: '$endpoint|$type|$page|$size',
      cache: _collectionCache,
      inFlight: _collectionInFlight,
      ttl: AppConstants.collectionCacheTtl,
      fetch: () =>
          _doFetchCollection(endpoint, page: page, size: size, type: type),
    );
  }

  Future<PagedList<Playlist>> _doFetchCollection(
    String endpoint, {
    int page = AppConstants.defaultPage,
    int size = AppConstants.defaultPageSize,
    String type = 'playlist',
  }) async {
    try {
      final response = await _get(
        '/api/app/$endpoint',
        query: {'page': page.toString(), 'size': size.toString()},
      );

      final jsonResponse = _responseMap(response);
      if (jsonResponse == null) {
        return PagedList(items: const [], total: -1, page: page, size: size);
      }
      if (jsonResponse['code'] == 0 && jsonResponse['data'] != null) {
        final data = jsonResponse['data'];
        if (data is Map<dynamic, dynamic> && data['list'] != null) {
          final items = (data['list'] as List)
              .whereType<Map<dynamic, dynamic>>()
              .map((item) {
                return Playlist.fromJson(
                  Map<String, dynamic>.from(item),
                  type,
                  assetBase: AssetConfig.imageBase,
                );
              })
              .toList();
          return PagedList(
            items: items,
            total: _extractCount(data),
            page: page,
            size: size,
          );
        }
      }
      return PagedList(items: const [], total: -1, page: page, size: size);
    } on AppError {
      rethrow;
    } catch (e) {
      AppLog.d('Error fetching collection $endpoint: $e');
      throw AppError.unknown(e);
    }
  }

  Future<Result<PagedList<Playlist>, AppError>> getPlaylistsPaged({
    int page = AppConstants.defaultPage,
    int size = AppConstants.defaultPageSize,
  }) async {
    return _fetchCollectionPaged(
      'playlists',
      page: page,
      size: size,
      type: 'playlist',
    );
  }

  Future<Result<PagedList<Playlist>, AppError>> getAlbumsPaged({
    int page = AppConstants.defaultPage,
    int size = AppConstants.defaultPageSize,
  }) async {
    return _fetchCollectionPaged(
      'albums',
      page: page,
      size: size,
      type: 'album',
    );
  }

  Future<Result<PagedList<Song>, AppError>> getCollectionSongsPaged(
    String type,
    int id, {
    int page = AppConstants.defaultPage,
    int size = AppConstants.defaultPageSize,
  }) async {
    String paramKey;

    if (type == 'album') {
      paramKey = 'album';
    } else if (type == 'playlist') {
      paramKey = 'playlist';
    } else {
      return Result.ok(
        PagedList(items: const [], total: 0, page: page, size: size),
      );
    }

    return _cachedFetch<String, PagedList<Song>>(
      key: '$type|$id|$page|$size',
      cache: _collectionSongsCache,
      inFlight: _collectionSongsInFlight,
      ttl: AppConstants.collectionCacheTtl,
      fetch: () =>
          _doFetchCollectionSongs(paramKey, '$id', page: page, size: size),
    );
  }

  Future<PagedList<Song>> _doFetchCollectionSongs(
    String paramKey,
    String paramValue, {
    int page = AppConstants.defaultPage,
    int size = AppConstants.defaultPageSize,
  }) async {
    try {
      final response = await _get(
        '/api/app/songs',
        query: {
          paramKey: paramValue,
          'page': page.toString(),
          'size': size.toString(),
        },
      );
      final jsonResponse = _responseMap(response);
      if (jsonResponse == null) {
        return PagedList(items: const [], total: -1, page: page, size: size);
      }
      if (jsonResponse['code'] == 0 && jsonResponse['data'] != null) {
        final data = jsonResponse['data'];
        if (data is Map<dynamic, dynamic> && data['list'] != null) {
          return PagedList(
            items: _parseSongList(data['list']),
            total: _extractCount(data),
            page: page,
            size: size,
          );
        }
      }
      return PagedList(items: const [], total: -1, page: page, size: size);
    } on AppError {
      rethrow;
    } catch (e) {
      AppLog.d('Error fetching collection songs: $e');
      throw AppError.unknown(e);
    }
  }
}

/// 缓存条目包装类
class _CacheEntry<T> {
  final DateTime timestamp;
  final T data;

  const _CacheEntry({required this.timestamp, required this.data});
}
