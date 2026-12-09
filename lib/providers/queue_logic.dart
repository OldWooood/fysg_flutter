// 播放队列的纯逻辑：从 PlayerNotifier（千行类）抽出便于单测，
// 行为与原内联实现逐字一致（窗口算法、删除索引映射、环形下一首）。

/// 超长队列截断：以点击位置为中心保留窗口（前 [before] 首 + 窗口其余），
/// 避免全量解析 + 快照膨胀。长度不超上限时原样返回（同一列表实例）。
({List<T> window, int index}) centeredQueueWindow<T>(
  List<T> items,
  int index, {
  required int maxItems,
  int before = 20,
}) {
  if (items.length <= maxItems) {
    return (window: items, index: index);
  }
  var start = (index - before).clamp(0, items.length - 1);
  var end = (start + maxItems).clamp(0, items.length);
  if (end - start < maxItems) {
    start = (end - maxItems).clamp(0, items.length);
  }
  return (window: items.sublist(start, end), index: index - start);
}

/// 从队列移除一首后当前索引的变化：
/// - 移除在当前首之前：索引左移一位；
/// - 移除在当前首之后：索引不变；
/// - 移除的正是当前首：下一首顶上（索引不变），但若它是队尾则回到 0。
typedef QueueRemovalPlan = ({
  int newCurrentIndex,
  bool removedIsCurrent,
  bool removedWasLast,
});

QueueRemovalPlan queueRemovalPlan({
  required int queueLength,
  required int currentIndex,
  required int removeIndex,
}) {
  final removedWasLast = removeIndex == queueLength - 1;
  if (removeIndex < currentIndex) {
    return (
      newCurrentIndex: currentIndex - 1,
      removedIsCurrent: false,
      removedWasLast: removedWasLast,
    );
  }
  if (removeIndex > currentIndex) {
    return (
      newCurrentIndex: currentIndex,
      removedIsCurrent: false,
      removedWasLast: removedWasLast,
    );
  }
  return (
    newCurrentIndex: removedWasLast ? 0 : removeIndex,
    removedIsCurrent: true,
    removedWasLast: removedWasLast,
  );
}

/// 环形下一首索引；空队列返回 -1。
int cyclicNextIndex(int currentIndex, int length) =>
    length <= 0 ? -1 : (currentIndex + 1) % length;

/// 环形上一首索引；空队列返回 -1。
int cyclicPreviousIndex(int currentIndex, int length) =>
    length <= 0 ? -1 : (currentIndex - 1 + length) % length;
