import 'package:flutter/foundation.dart';

import 'lru_cache.dart';

/// 歌词行数据
@immutable
class LyricLine {
  final Duration offset;
  final String text;

  /// 是否带时间戳（LRC 同步歌词）；纯文本回退歌词为 false。
  final bool timed;

  const LyricLine({
    required this.offset,
    required this.text,
    this.timed = true,
  });
}

/// 是否为可同步的歌词（带时间戳）。
bool isSyncedLyrics(List<LyricLine> lyrics) =>
    lyrics.isNotEmpty && lyrics.first.timed;

final _timestampRegex = RegExp(r'\[(\d{1,3}):(\d{2})(?:\.(\d{1,3}))?\]');
final _metadataRegex = RegExp(r'^\[[a-zA-Z]+:.*\]$');

/// 解析歌词：优先按带时间戳的 LRC 解析；若整段没有任何时间戳，
/// 回退为逐行纯文本歌词（非同步），避免接口返回纯文本时整首歌词丢失。
List<LyricLine> parseLyrics(String? lrc) {
  if (lrc == null || lrc.isEmpty) return const [];

  final lyrics = <LyricLine>[];
  final timestampRegex = _timestampRegex;

  for (final line in lrc.split('\n')) {
    final matches = timestampRegex.allMatches(line);
    if (matches.isEmpty) continue;

    // Extract text by removing all timestamps
    final text = line.replaceAll(timestampRegex, '').trim();
    if (text.isEmpty) continue;

    // Add a line for each timestamp found using the cleaned text
    for (final match in matches) {
      final minutes = int.parse(match.group(1)!);
      final seconds = int.parse(match.group(2)!);
      final fractionRaw = match.group(3);
      final milliseconds = fractionRaw == null
          ? 0
          : int.parse(fractionRaw.padRight(3, '0').substring(0, 3));

      lyrics.add(
        LyricLine(
          offset: Duration(
            minutes: minutes,
            seconds: seconds,
            milliseconds: milliseconds,
          ),
          text: text,
        ),
      );
    }
  }

  if (lyrics.isEmpty) {
    // 没有可解析的时间戳：回退成纯文本歌词（过滤 LRC 元数据标签与空行）
    for (final rawLine in lrc.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty || _metadataRegex.hasMatch(line)) continue;
      lyrics.add(LyricLine(offset: Duration.zero, text: line, timed: false));
    }
    return List.unmodifiable(lyrics);
  }

  lyrics.sort((a, b) => a.offset.compareTo(b.offset));
  return List.unmodifiable(lyrics);
}

/// 解析结果缓存上限：一首歌一条，长会话不无界增长。
const int _parseCacheMaxEntries = 30;

/// 按 songId 缓存解析结果（含原始歌词引用用于失效判断）。
/// 播放页的 provider 会随队列/详情合并重建，之前每次都重新正则解析；
/// 歌词内容变化（详情补齐）时 source 不相等自动重算。
final _parseCache = LruCache<int, ({String? source, List<LyricLine> lines})>(
  maxEntries: _parseCacheMaxEntries,
);

List<LyricLine> parseLyricsCached(int songId, String? lyrics) {
  final cached = _parseCache.get(songId);
  if (cached != null && cached.source == lyrics) {
    return cached.lines;
  }
  final lines = parseLyrics(lyrics);
  _parseCache.put(songId, (source: lyrics, lines: lines));
  return lines;
}

@visibleForTesting
void clearLyricsCache() => _parseCache.clear();

/// 二分查找当前播放位置对应的歌词行，未开始或非同步歌词返回 -1。
int findCurrentLyricIndex(List<LyricLine> lyrics, Duration position) {
  if (!isSyncedLyrics(lyrics)) return -1;
  var low = 0;
  var high = lyrics.length - 1;
  var answer = -1;
  while (low <= high) {
    final mid = (low + high) >> 1;
    if (lyrics[mid].offset <= position) {
      answer = mid;
      low = mid + 1;
    } else {
      high = mid - 1;
    }
  }
  return answer;
}
