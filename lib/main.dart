import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'audio/app_audio_handler.dart';
import 'api/asset_config.dart';
import 'api/fysg_service.dart';
import 'l10n/app_localizations.dart';
import 'providers/shared_preferences_provider.dart';
import 'providers/theme_provider.dart';
import 'ui/main_screen.dart';
import 'ui/theme/app_theme.dart';
import 'utils/app_log.dart';
import 'utils/constants.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 收紧内存图片缓存上限（默认约 100MB）：长列表滚动 + 已访问 Tab 钉住解码图，
  // 低端机上容易把内存吃满，64MB 上限外按 LRU 淘汰
  final imageCache = PaintingBinding.instance.imageCache;
  imageCache.maximumSizeBytes = AppConstants.imageMemoryCacheMaxBytes;
  imageCache.maximumSize = AppConstants.imageMemoryCacheMaxCount;
  await bootAndRun();
}

/// 启动并跑 App：先跑极轻 Splash，避免 AudioService/SP 串行阻塞黑屏；
/// 后台并行初始化，任一失败都降级进入只读浏览模式。
/// 重试走同一入口，不再递归 main()（避免重复 ensureInitialized 语义混乱）。
Future<void> bootAndRun() async {
  // 先跑一个极轻的 Splash，避免 AudioService/SP 串行阻塞导致的黑屏。
  // 后台并行初始化，任一失败都允许降级进入只读浏览模式。
  runApp(const _BootSplash());

  final errors = <String>[];
  SharedPreferences? prefs;
  try {
    final loaded = await SharedPreferences.getInstance().timeout(
      const Duration(seconds: 5),
    );
    prefs = loaded;
    // 冷启动先用上次的资源域名，随后后台刷新（CDN 迁移后自动跟随）。
    AssetConfig.loadFromPrefs(loaded);
  } catch (e) {
    AppLog.d('Boot prefs failed (degraded mode): $e');
    errors.add('$e');
  }

  // 资源域名刷新与音频初始化互不依赖：并行执行。
  // 域名刷新只阻塞等待上限时长，超时后转后台继续（旧域名在 prefs 里可用，
  // 已解析的列表项可能用到旧域名，下一次请求自然跟上），避免弱网卡 Splash 约 8s。
  final domainRefresh = prefs == null ? null : _refreshAssetDomains(prefs);
  final guardedRefresh = domainRefresh?.catchError((Object e, StackTrace st) {
    AppLog.d('Boot asset domains refresh failed: $e');
  });
  await Future.wait([
    _initAudio(errors),
    if (guardedRefresh != null)
      guardedRefresh.timeout(
        AppConstants.bootAssetRefreshBlockMax,
        onTimeout: () {},
      ),
  ]);

  runApp(
    ProviderScope(
      overrides: [
        if (prefs != null) sharedPreferencesProvider.overrideWithValue(prefs),
      ],
      child: MyApp(
        hasPrefs: prefs != null,
        bootError: errors.isEmpty ? null : errors.join('; '),
      ),
    ),
  );
}

Future<void> _initAudio(List<String> errors) async {
  try {
    await AppAudioService.init().timeout(const Duration(seconds: 8));
  } catch (e) {
    AppLog.d('Boot audio failed (degraded mode): $e');
    errors.add('$e');
  }
}

/// 域名刷新失败不算致命（沿用上次域名/内置兜底），只记日志。
Future<void> _refreshAssetDomains(SharedPreferences prefs) async {
  final service = FysgService();
  try {
    await service.fetchAssetDomains().timeout(const Duration(seconds: 8));
    await AssetConfig.saveToPrefs(prefs);
  } catch (e) {
    AppLog.d('Boot asset domains refresh failed: $e');
  } finally {
    service.dispose();
  }
}

class _BootSplash extends StatelessWidget {
  const _BootSplash();

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.music_note, size: 64, color: Color(0xFF3949AB)),
              SizedBox(height: 16),
              CircularProgressIndicator(),
            ],
          ),
        ),
      ),
    );
  }
}

class MyApp extends ConsumerWidget {
  final bool hasPrefs;
  final String? bootError;
  const MyApp({super.key, required this.hasPrefs, this.bootError});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!hasPrefs) {
      // SP 不可用时的降级提示页（仍可重试；音频/列表走内存态）
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: const [Locale('zh'), Locale('en')],
        home: Scaffold(
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.error_outline, size: 48),
                  const SizedBox(height: 12),
                  Text(bootError ?? 'init failed'),
                  const SizedBox(height: 12),
                  ElevatedButton(
                    onPressed: () => bootAndRun(),
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    final themeMode = ref.watch(themeModeProvider);
    return MaterialApp(
      onGenerateTitle: (context) => AppLocalizations.of(context).appTitle,
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      darkTheme: AppTheme.darkTheme,
      themeMode: themeMode,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('zh'), Locale('en')],
      home: const MainScreen(),
    );
  }
}
