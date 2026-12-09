import 'package:flutter_test/flutter_test.dart';
import 'package:fysg_flutter/models/playlist.dart';
import 'package:fysg_flutter/models/song.dart';
import 'package:fysg_flutter/providers/player_provider.dart';
import 'package:fysg_flutter/providers/queue_logic.dart';

void main() {
  group('centeredQueueWindow', () {
    final items = List<int>.generate(500, (i) => i);

    test('未超上限时原样返回同一列表', () {
      final small = [1, 2, 3];
      final result = centeredQueueWindow(small, 1, maxItems: 200);
      expect(identical(result.window, small), isTrue);
      expect(result.index, 1);
    });

    test('中间点击：窗口以点击前 20 首为起点', () {
      final result = centeredQueueWindow(items, 250, maxItems: 200);
      expect(result.window.length, 200);
      expect(result.window.first, 230);
      expect(result.window.last, 429);
      expect(result.index, 20);
    });

    test('靠前点击：窗口从头部开始', () {
      final result = centeredQueueWindow(items, 5, maxItems: 200);
      expect(result.window.first, 0);
      expect(result.window.last, 199);
      expect(result.index, 5);
    });

    test('靠后点击：窗口回拉贴住尾部，点击点不丢失', () {
      final result = centeredQueueWindow(items, 490, maxItems: 200);
      expect(result.window.length, 200);
      expect(result.window.first, 300);
      expect(result.window.last, 499);
      expect(result.window[result.index], 490);
    });

    test('最后一首：窗口贴尾且索引指向末尾', () {
      final result = centeredQueueWindow(items, 499, maxItems: 200);
      expect(result.window.last, 499);
      expect(result.index, 199);
    });
  });

  group('queueRemovalPlan', () {
    test('移除当前首之前：索引左移', () {
      final plan = queueRemovalPlan(
        queueLength: 5,
        currentIndex: 3,
        removeIndex: 1,
      );
      expect(plan.newCurrentIndex, 2);
      expect(plan.removedIsCurrent, isFalse);
    });

    test('移除当前首之后：索引不变', () {
      final plan = queueRemovalPlan(
        queueLength: 5,
        currentIndex: 1,
        removeIndex: 4,
      );
      expect(plan.newCurrentIndex, 1);
      expect(plan.removedIsCurrent, isFalse);
      expect(plan.removedWasLast, isTrue);
    });

    test('移除当前首（非队尾）：下一首顶上、索引不变', () {
      final plan = queueRemovalPlan(
        queueLength: 5,
        currentIndex: 2,
        removeIndex: 2,
      );
      expect(plan.newCurrentIndex, 2);
      expect(plan.removedIsCurrent, isTrue);
      expect(plan.removedWasLast, isFalse);
    });

    test('移除当前首且为队尾：回到 0', () {
      final plan = queueRemovalPlan(
        queueLength: 5,
        currentIndex: 4,
        removeIndex: 4,
      );
      expect(plan.newCurrentIndex, 0);
      expect(plan.removedIsCurrent, isTrue);
      expect(plan.removedWasLast, isTrue);
    });
  });

  group('cyclic next/previous', () {
    test('环绕', () {
      expect(cyclicNextIndex(4, 5), 0);
      expect(cyclicNextIndex(0, 5), 1);
      expect(cyclicPreviousIndex(0, 5), 4);
      expect(cyclicPreviousIndex(2, 5), 1);
    });

    test('空队列返回 -1', () {
      expect(cyclicNextIndex(0, 0), -1);
      expect(cyclicPreviousIndex(0, 0), -1);
    });
  });

  group('value equality', () {
    test('FysgPlayerState 按字段（含队列内容）相等', () {
      const song = Song(id: 1, name: 'n');
      final a = FysgPlayerState(
        isPlaying: true,
        currentSong: song,
        position: const Duration(seconds: 5),
        queue: const [song],
        currentIndex: 0,
      );
      final b = FysgPlayerState(
        isPlaying: true,
        currentSong: song,
        position: const Duration(seconds: 5),
        queue: const [Song(id: 1, name: 'n')],
        currentIndex: 0,
      );
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a.copyWith(position: const Duration(seconds: 6)), isNot(b));
    });

    test('Playlist 按字段相等', () {
      const a = Playlist(id: 1, name: 'n', cover: 'c', count: 3, type: 'album');
      const b = Playlist(id: 1, name: 'n', cover: 'c', count: 3, type: 'album');
      const c = Playlist(id: 1, name: 'n', cover: 'c', count: 4, type: 'album');
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(c));
    });
  });
}
