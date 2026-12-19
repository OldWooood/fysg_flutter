// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class AppLocalizationsEn extends AppLocalizations {
  AppLocalizationsEn([String locale = 'en']) : super(locale);

  @override
  String get home => 'Home';

  @override
  String get browse => 'Browse';

  @override
  String get search => 'Search';

  @override
  String get mine => 'Mine';

  @override
  String get appTitle => 'Gospel Songs';

  @override
  String get recommended => 'Recommended';

  @override
  String get recentlyPlayed => 'Recently Played';

  @override
  String get seeAll => 'See All';

  @override
  String get history => 'History';

  @override
  String get downloaded => 'Downloaded';

  @override
  String get playAll => 'Play All';

  @override
  String get noHistory => 'No history yet';

  @override
  String get noDownloads => 'No downloads yet';

  @override
  String get noLyrics => 'No Lyrics Available';

  @override
  String get searchHint => 'Search songs';

  @override
  String get albums => 'Albums';

  @override
  String get playlists => 'Playlists';

  @override
  String get songTab => 'Song';

  @override
  String get lyricsTab => 'Lyrics';

  @override
  String get searchAction => 'Search';

  @override
  String get noResults => 'No results found';

  @override
  String get searchHistory => 'Search History';

  @override
  String get clearHistory => 'Clear History';

  @override
  String get downloadStarted => 'Download started';

  @override
  String get alreadyDownloaded => 'Already downloaded';

  @override
  String get download => 'Download';

  @override
  String get playlist => 'Playlist';

  @override
  String get loopOrder => 'Order';

  @override
  String get loopShuffle => 'Shuffle';

  @override
  String get loopSingle => 'Loop One';

  @override
  String get favorites => 'Playlist Favorites';

  @override
  String get addFavorite => 'Add to Favorites';

  @override
  String get removeFavorite => 'Remove Favorite';

  @override
  String get noFavorites => 'No favorites yet';

  @override
  String get retry => 'Retry';

  @override
  String get loadFailed => 'Failed to load';

  @override
  String get unknown => 'Unknown';

  @override
  String get unknownArtist => 'Unknown Artist';

  @override
  String get searchEmptyHint => 'Search songs, albums or artists';

  @override
  String get share => 'Share';

  @override
  String shareTextSong(String song) {
    return 'Recommended a gospel song: $song';
  }

  @override
  String get play => 'Play';

  @override
  String get pause => 'Pause';

  @override
  String get emptyPlaylist => 'This playlist is empty';

  @override
  String get cancel => 'Cancel';

  @override
  String get confirm => 'Confirm';

  @override
  String get clearHistoryConfirm => 'Clear all search history?';

  @override
  String get deleted => 'Deleted';

  @override
  String get theme => 'Theme';

  @override
  String get themeSystem => 'System';

  @override
  String get themeLight => 'Light';

  @override
  String get themeDark => 'Dark';

  @override
  String get errorTimeout => 'Request timed out, check network and retry';

  @override
  String get errorRateLimited => 'Too many requests, try again later';

  @override
  String get errorForbidden => 'Access denied, try again later';

  @override
  String get errorServer => 'Server error, try again later';

  @override
  String get errorNetwork => 'Network failed, try again later';

  @override
  String get errorCache => 'Cache failed';

  @override
  String get downloadFailed => 'Download failed';

  @override
  String get removeFromQueue => 'Remove from queue';

  @override
  String songCount(int count) {
    return '$count songs';
  }

  @override
  String playCount(int count) {
    return '$count plays';
  }

  @override
  String errorNotFound(String resource) {
    return '$resource not found';
  }
}
