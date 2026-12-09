import 'dart:async';
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../api/image_cache_service.dart';

/// 封面主色提取（替代已停更的 palette_generator）。
///
/// 流程：ResizeImage 在引擎解码阶段就降采样到 48px（之前用 image 包先解码
/// 全分辨率原图再 copyResize，内存峰值一张可达数 MB，且为它多带一个依赖）；
/// 直方图统计本身放到 isolate。调用方自行做 token 防串扰与 LRU（见 player_page）。
Future<Color?> extractCoverColor(String url) async {
  try {
    final provider = ResizeImage(
      CachedNetworkImageProvider(
        url,
        headers: ImageCacheService.headers,
        cacheManager: ImageCacheService.cacheManager,
      ),
      width: 48,
      height: 48,
      policy: ResizeImagePolicy.fit,
    );
    final stream = provider.resolve(const ImageConfiguration());
    final completer = Completer<ui.Image>();
    late ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.complete(info.image);
      },
      onError: (error, stackTrace) {
        stream.removeListener(listener);
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    );
    stream.addListener(listener);

    final image = await completer.future;
    try {
      final byteData = await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (byteData == null) return null;
      final bytes = byteData.buffer.asUint8List(
        byteData.offsetInBytes,
        byteData.lengthInBytes,
      );
      return await compute(_dominantColorFromRgba, (
        bytes,
        image.width,
        image.height,
      ));
    } finally {
      image.dispose();
    }
  } catch (_) {
    return null;
  }
}

/// isolate 入口：12bit 量化直方图，取最大簇均值（输入为已降采样的 RGBA 像素）。
/// 低饱和/极暗/极亮像素跳过，避免渐变背景发灰。
Color? _dominantColorFromRgba((Uint8List, int, int) input) {
  final (bytes, width, height) = input;
  try {
    final buckets = <int, List<int>>{};
    for (var i = 0; i < width * height; i++) {
      final offset = i * 4;
      if (offset + 2 >= bytes.length) break;
      final r = bytes[offset];
      final g = bytes[offset + 1];
      final b = bytes[offset + 2];
      final maxC = r > g ? (r > b ? r : b) : (g > b ? g : b);
      final minC = r < g ? (r < b ? r : b) : (g > b ? g : b);
      if (maxC < 24 || minC > 232) continue;
      if (maxC - minC < 18) continue;
      final key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4);
      (buckets[key] ??= [0, 0, 0, 0])[0]++;
      buckets[key]![1] += r;
      buckets[key]![2] += g;
      buckets[key]![3] += b;
    }
    if (buckets.isEmpty) return null;
    var bestKey = buckets.keys.first;
    var bestCount = 0;
    for (final entry in buckets.entries) {
      if (entry.value[0] > bestCount) {
        bestCount = entry.value[0];
        bestKey = entry.key;
      }
    }
    final best = buckets[bestKey]!;
    final n = best[0];
    return Color.fromARGB(255, best[1] ~/ n, best[2] ~/ n, best[3] ~/ n);
  } catch (_) {
    return null;
  }
}
