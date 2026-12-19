// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Chinese (`zh`).
class AppLocalizationsZh extends AppLocalizations {
  AppLocalizationsZh([String locale = 'zh']) : super(locale);

  @override
  String get home => '首页';

  @override
  String get browse => '发现';

  @override
  String get search => '搜索';

  @override
  String get mine => '我的';

  @override
  String get appTitle => '福音诗歌';

  @override
  String get recommended => '每日推荐';

  @override
  String get recentlyPlayed => '最近播放';

  @override
  String get seeAll => '查看全部';

  @override
  String get history => '播放历史';

  @override
  String get downloaded => '已下载';

  @override
  String get playAll => '全部播放';

  @override
  String get noHistory => '暂无播放记录';

  @override
  String get noDownloads => '暂无下载内容';

  @override
  String get noLyrics => '暂无歌词';

  @override
  String get searchHint => '搜索歌曲';

  @override
  String get albums => '专辑';

  @override
  String get playlists => '歌单';

  @override
  String get songTab => '音乐';

  @override
  String get lyricsTab => '歌词';

  @override
  String get searchAction => '搜索';

  @override
  String get noResults => '未找到相关结果';

  @override
  String get searchHistory => '搜索历史';

  @override
  String get clearHistory => '清空记录';

  @override
  String get downloadStarted => '开始下载';

  @override
  String get alreadyDownloaded => '文件已存在';

  @override
  String get download => '下载';

  @override
  String get playlist => '列表';

  @override
  String get loopOrder => '顺序';

  @override
  String get loopShuffle => '随机';

  @override
  String get loopSingle => '单曲';

  @override
  String get favorites => '歌单收藏';

  @override
  String get addFavorite => '收藏';

  @override
  String get removeFavorite => '取消收藏';

  @override
  String get noFavorites => '暂无收藏';

  @override
  String get retry => '重试';

  @override
  String get loadFailed => '加载失败';

  @override
  String get unknown => '未知';

  @override
  String get unknownArtist => '未知歌手';

  @override
  String get searchEmptyHint => '搜索歌曲、专辑或歌手';

  @override
  String get share => '分享';

  @override
  String shareTextSong(String song) {
    return '推荐一首福音诗歌：$song';
  }

  @override
  String get play => '播放';

  @override
  String get pause => '暂停';

  @override
  String get emptyPlaylist => '这个歌单是空的';

  @override
  String get cancel => '取消';

  @override
  String get confirm => '确定';

  @override
  String get clearHistoryConfirm => '确定清空全部搜索历史？';

  @override
  String get deleted => '已删除';

  @override
  String get theme => '主题';

  @override
  String get themeSystem => '跟随系统';

  @override
  String get themeLight => '浅色';

  @override
  String get themeDark => '深色';

  @override
  String get errorTimeout => '请求超时，请检查网络后重试';

  @override
  String get errorRateLimited => '请求过于频繁，请稍后重试';

  @override
  String get errorForbidden => '访问被拒绝，请稍后重试';

  @override
  String get errorServer => '服务器错误，请稍后重试';

  @override
  String get errorNetwork => '网络连接失败，请稍后重试';

  @override
  String get errorCache => '缓存操作失败';

  @override
  String get downloadFailed => '下载失败';

  @override
  String get removeFromQueue => '从列表中移除';

  @override
  String songCount(int count) {
    return '$count 首';
  }

  @override
  String playCount(int count) {
    return '$count 次播放';
  }

  @override
  String errorNotFound(String resource) {
    return '$resource不存在';
  }
}
