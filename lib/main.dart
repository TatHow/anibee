import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'app_shell.dart';
import 'screens/lock_screen.dart';
import 'screens/sources_screen.dart';
import 'services/app_services.dart';
import 'services/error_log.dart';
import 'services/provider_config.dart';
import 'services/source_manager.dart';
import 'settings_store.dart';
import 'theme.dart';
import 'widgets/splash_view.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 2.4.7: a build/layout throw must never present as the blank
  // uniform-grey screen the user videoed on the Collection tab
  // (release-mode default ErrorWidget is a plain grey box). Show
  // a readable dark fallback in the app's own colours instead;
  // the rest of the app (nav, other tabs) stays usable.
  // 2.4.8: record the actual exception + stack (Settings →
  // About → Last app error) before showing the fallback — in
  // 2.4.7 the Collection throw reached the user as a bare
  // "Something went wrong" with nothing to screenshot.
  FlutterError.onError = (FlutterErrorDetails details) {
    ErrorLog.record(details);
    FlutterError.presentError(details);
  };
  WidgetsBinding.instance.platformDispatcher.onError =
      (Object error, StackTrace stack) {
        ErrorLog.record(FlutterErrorDetails(exception: error, stack: stack));
        return true;
      };
  ErrorLog.load();
  ErrorWidget.builder = (FlutterErrorDetails details) {
    ErrorLog.record(details);
    return Container(
      color: AppTheme.bgDark,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: const Text(
        'Something went wrong here.\nPlease switch tabs and try again.',
        textAlign: TextAlign.center,
        style: TextStyle(
          color: Colors.white70,
          fontSize: 14,
          fontWeight: FontWeight.w600,
          height: 1.5,
        ),
      ),
    );
  };
  MediaKit.ensureInitialized();
  final SettingsStore store = await SettingsStore.load();
  // Remote provider config: fetched on launch, bundled fallback when
  // offline (see lib/services/provider_config.dart).
  final ProviderConfigService configService =
      await ProviderConfigService.load();
  // M2 real services: AniList, Miruro resolver, Debrid, OAuth.
  // The config service is passed in so MAL token refresh can use the
  // config's client ID (0.2.3: client IDs live in the remote config,
  // never typed in by the user).
  // 2.5.0: configurable + recommended sources (domain overrides,
  // custom sources, health, recommendations feed).
  final SourceManager sourceManager = await SourceManager.load();
  final AppServices services = AppServices.create(
    configService: configService,
    sourceManager: sourceManager,
  );
  // Pull the recommendations feed in the background (throttled to
  // every 12 h) — never blocks launch.
  unawaited(sourceManager.refreshFeed());
  // Custom sources get (and keep) a row in the server list.
  await syncCustomSources(store, sourceManager);
  // 0.2.10: local airing alerts — init once, never prompts here
  // (permission is asked once at first use from the Home airing
  // section). A failed init must never block launch.
  try {
    await services.airingNotifications.init();
  } catch (_) {
    // Notifications are best-effort.
  }
  // 0.2.5: drop download rows the M1 simulation left behind (they
  // claim 'downloaded' but no file was ever saved — tapping them
  // did nothing). Real records + files are untouched.
  await services.downloads.pruneStale(store);
  // 0.2.40: streamed torrent files auto-delete on app close —
  // the purge runs at launch (iOS can't guarantee kill-time
  // code, so the files are gone by the next launch at the
  // latest). Explicit Downloads are never touched.
  try {
    services.torrents.attachStore(store);
    await services.torrents.purgeStreamCache(store);
  } catch (_) {
    // Purge is best-effort — never block launch.
  }
  runApp(
    AniBeeApp(store: store, configService: configService, services: services),
  );
}

class AniBeeApp extends StatefulWidget {
  const AniBeeApp({
    super.key,
    required this.store,
    required this.configService,
    required this.services,
  });

  final SettingsStore store;
  final ProviderConfigService configService;
  final AppServices services;

  @override
  State<AniBeeApp> createState() => _AniBeeAppState();
}

class _AniBeeAppState extends State<AniBeeApp> {
  late int _accentIndex = widget.store.accentIndex;
  late ThemeMode _themeMode = widget.store.themeMode;

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_onStoreChanged);
  }

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    super.dispose();
  }

  /// 0.2.39 motion/jank: only accent + theme mode rebuild the
  /// MaterialApp. The old root ListenableBuilder rebuilt the
  /// whole app (incl. pushed Detail/Player routes) on EVERY
  /// store notify — download progress ticks included.
  void _onStoreChanged() {
    if (widget.store.accentIndex != _accentIndex ||
        widget.store.themeMode != _themeMode) {
      setState(() {
        _accentIndex = widget.store.accentIndex;
        _themeMode = widget.store.themeMode;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final Color accent = kAccentOptions[_accentIndex].color;
    return MaterialApp(
      title: 'AniBee',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(accent),
      darkTheme: AppTheme.dark(accent),
      themeMode: _themeMode,
      home: _RootGate(
        store: widget.store,
        configService: widget.configService,
        services: widget.services,
      ),
    );
  }
}

/// Shows the app lock on launch when enabled + a PIN is set.
class _RootGate extends StatefulWidget {
  const _RootGate({
    required this.store,
    required this.configService,
    required this.services,
  });

  final SettingsStore store;
  final ProviderConfigService configService;
  final AppServices services;

  @override
  State<_RootGate> createState() => _RootGateState();
}

class _RootGateState extends State<_RootGate> {
  bool _unlocked = false;

  /// Zeus-style splash (0.2.8): the native launch screen shows the
  /// logo instantly on tap; this Flutter-side hold keeps it up for
  /// ~1s so the splash actually reads, then fades to Home (or the
  /// lock screen). Total feel: ~1-2s, like Zeus.
  bool _showSplash = true;
  double _splashOpacity = 1.0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Timer(const Duration(milliseconds: 1000), () {
        if (!mounted) return;
        setState(() => _splashOpacity = 0);
        Timer(const Duration(milliseconds: 400), () {
          if (mounted) setState(() => _showSplash = false);
        });
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final bool locked =
        widget.store.appLockEnabled && widget.store.hasPin && !_unlocked;
    final Widget content = locked
        ? LockScreen(
            mode: LockMode.unlock,
            store: widget.store,
            onUnlocked: () => setState(() => _unlocked = true),
          )
        : AppShell(
            store: widget.store,
            configService: widget.configService,
            services: widget.services,
          );
    if (!_showSplash) return content;
    return Stack(
      children: <Widget>[
        content,
        SplashView(opacity: _splashOpacity),
      ],
    );
  }
}
