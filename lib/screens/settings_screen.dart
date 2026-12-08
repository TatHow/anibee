import 'dart:async';
import 'dart:io';

import '../widgets/motion.dart';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:reicon_flutter/reicon_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_services.dart';
import '../services/backup_service.dart';
import '../services/error_log.dart';
import '../services/oauth_service.dart';
import '../services/provider_config.dart';
import '../settings_store.dart';
import '../theme.dart';
import '../widgets/oauth_webview.dart';
import '../widgets/page_route.dart';
import '../widgets/premium_picker.dart';
import '../widgets/reicon_icon.dart';
import '../widgets/settings_background.dart';
import '../widgets/settings_row.dart';
import '../widgets/top_notification.dart';
import 'downloads_screen.dart';
import 'lock_screen.dart';
import 'player_settings_screen.dart';
import 'sources_screen.dart';

/// Settings — the full list, matching the approved mockup:
/// Accounts, Appearance, Player, Servers, Downloads, Debrid, App Lock.
/// Every row carries a matching Reicon icon (reicon.dev, MIT).
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({
    super.key,
    required this.store,
    required this.configService,
    required this.services,
    this.onPlayDownload,
  });

  final SettingsStore store;
  final ProviderConfigService configService;
  final AppServices services;

  /// Tapping a downloaded row plays the local file (wired from
  /// AppShell, which owns the player navigation).
  final ValueChanged<String>? onPlayDownload;

  /// Row icons: white in dark mode, accent in light mode — full
  /// contrast on the tinted tile (the M1.1 icons rendered dark-on-dark
  /// because the Reicon colour never reached the stroke; see
  /// ReiconIcon's colorFilter fix).
  Widget _icon(String pathData, BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    return ReiconIcon(
      pathData,
      size: 18,
      color: isDark ? Colors.white : Theme.of(context).colorScheme.primary,
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color primaryText = isDark
        ? AppTheme.textPrimaryDark
        : AppTheme.textPrimaryLight;

    return ListenableBuilder(
      listenable: store,
      builder: (BuildContext context, Widget? _) {
        return Stack(
          children: <Widget>[
            // 0.2.8: approved anime-art background — a very dark,
            // heavily blurred poster collage under a dark overlay
            // (dark mode only; light mode keeps the plain background).
            const SettingsBackground(),
            ListView(
              padding: const EdgeInsets.only(bottom: 110),
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 56, 16, 0),
                  child: Text(
                    'Settings',
                    style: TextStyle(
                      color: primaryText,
                      fontSize: 20,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ),
                // 0.2.4: rebuilds when the provider config refreshes, so
                // the "Login setup in progress" status flips to
                // "Not connected • Tap to log in" the moment the OAuth
                // client IDs land in anibee-config — no restart needed.
                ListenableBuilder(
                  listenable: configService,
                  builder: (BuildContext context, Widget? _) {
                    return SettingsSection(
                      title: 'ACCOUNTS',
                      children: <Widget>[
                        _AccountTile(
                          name: 'AniList',
                          color: const Color(0xFF2F7CF6),
                          icon: Reicon.outline.userCircle,
                          status: store.anilistConnected
                              ? 'Connected as ${store.anilistUsername ?? 'AniList user'}'
                              : configService.config.anilistClientId.isEmpty
                              ? 'Login setup in progress'
                              : 'Not connected • Tap to log in',
                          buttonLabel: store.anilistConnected
                              ? 'Logout'
                              : 'Login',
                          onButton: () => store.anilistConnected
                              ? _logoutAccount(context, 'AniList')
                              : _loginAnilist(context),
                        ),
                        const SettingsDivider(),
                        _AccountTile(
                          name: 'MyAnimeList',
                          color: const Color(0xFFEC5A9E),
                          icon: Reicon.outline.star,
                          status: store.malConnected
                              ? 'Connected as ${store.malUsername ?? 'MAL user'}'
                              : configService.config.malClientId.isEmpty
                              ? 'Login setup in progress'
                              : 'Not connected • Tap to log in',
                          buttonLabel: store.malConnected ? 'Logout' : 'Login',
                          onButton: () => store.malConnected
                              ? _logoutAccount(context, 'MyAnimeList')
                              : _loginMal(context),
                        ),
                      ],
                    );
                  },
                ),
                SettingsSection(
                  title: 'NOTIFICATIONS',
                  children: <Widget>[
                    SettingsTile(
                      title: 'Airing episode alerts',
                      subtitle: store.anilistConnected
                          ? 'Notify 15 minutes before a followed anime airs'
                          : 'Connect AniList to enable',
                      leading: _icon(Reicon.outline.bell, context),
                      trailing: Switch(
                        value: store.airingNotifications,
                        onChanged: store.anilistConnected
                            ? (bool value) async {
                                await store.setAiringNotifications(value);
                                if (!value) {
                                  await services.airingNotifications
                                      .cancelAll();
                                }
                              }
                            : null,
                      ),
                    ),
                  ],
                ),
                SettingsSection(
                  title: 'APPEARANCE',
                  children: <Widget>[
                    SettingsTile(
                      title: 'Theme',
                      leading: _icon(Reicon.outline.moon, context),
                      trailing: Text(
                        switch (store.themeMode) {
                          ThemeMode.dark => 'Dark',
                          ThemeMode.light => 'Light',
                          ThemeMode.system => 'System',
                        },
                        style: TextStyle(
                          color: primaryText,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      showChevron: true,
                      onTap: () => _pickTheme(context),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      title: 'Accent color',
                      leading: _icon(Reicon.outline.palette, context),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          for (int i = 0; i < kAccentOptions.length; i++)
                            Padding(
                              padding: const EdgeInsets.only(left: 2),
                              child: InkWell(
                                onTap: () => store.setAccentIndex(i),
                                customBorder: const CircleBorder(),
                                child: SizedBox(
                                  width: 30,
                                  height: 30,
                                  child: Center(
                                    child: AnimatedContainer(
                                      duration: AppMotion.enter,
                                      curve: AppMotion.enterCurve,
                                      width: 22,
                                      height: 22,
                                      decoration: BoxDecoration(
                                        color: kAccentOptions[i].color,
                                        shape: BoxShape.circle,
                                        border: i == store.accentIndex
                                            ? Border.all(
                                                color: primaryText,
                                                width: 2,
                                              )
                                            : Border.all(
                                                color: isDark
                                                    ? AppTheme.trackDark
                                                    : AppTheme.trackLight,
                                              ),
                                      ),
                                      child: i == store.accentIndex
                                          ? Icon(
                                              Icons.check_rounded,
                                              size: 14,
                                              color: AppTheme.onAccent(
                                                kAccentOptions[i].color,
                                              ),
                                            )
                                          : null,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      title: 'Navigation Style',
                      leading: _icon(Reicon.outline.layout, context),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          _NavStylePill(
                            label: 'Liquid Glass',
                            selected: store.navStyle == 'glass',
                            onTap: () => store.setNavStyle('glass'),
                          ),
                          const SizedBox(width: 6),
                          _NavStylePill(
                            label: 'Blurry',
                            selected: store.navStyle == 'blurry',
                            onTap: () => store.setNavStyle('blurry'),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                SettingsSection(
                  title: 'PLAYER',
                  children: <Widget>[
                    SettingsTile(
                      title: 'Player settings',
                      leading: _icon(Reicon.outline.play, context),
                      showChevron: true,
                      onTap: () => Navigator.of(context).push(
                        SmoothPageRoute<void>(
                          builder: (BuildContext context) =>
                              PlayerSettingsScreen(store: store),
                        ),
                      ),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      title: 'Skip Intro',
                      leading: _icon(Reicon.outline.fastForward, context),
                      trailing: Switch(
                        value: store.skipIntro,
                        onChanged: store.setSkipIntro,
                      ),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      title: 'Autoplay next episode',
                      subtitle: 'Plays the next episode when one ends',
                      leading: _icon(Reicon.outline.arrowRight, context),
                      trailing: Switch(
                        value: store.autoplayNext,
                        onChanged: store.setAutoplayNext,
                      ),
                    ),
                  ],
                ),
                SettingsSection(
                  title: 'SERVERS',
                  children: <Widget>[
                    SettingsTile(
                      title: 'Preferred server',
                      leading: _icon(Reicon.outline.server, context),
                      trailing: Text(
                        store.preferredServer,
                        style: TextStyle(
                          color: primaryText,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      showChevron: true,
                      onTap: () => _pickServer(context),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      title: 'Fallback providers',
                      leading: _icon(Reicon.outline.refresh, context),
                      trailing: Switch(
                        value: store.fallbackProviders,
                        onChanged: store.setFallbackProviders,
                      ),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      title: 'Sources',
                      leading: _icon(Reicon.outline.globe, context),
                      showChevron: true,
                      onTap: () => Navigator.of(context).push(
                        SmoothPageRoute<void>(
                          builder: (BuildContext context) =>
                              SourcesScreen(
                                store: store,
                                sources: services.sourceManager,
                              ),
                        ),
                      ),
                    ),
                  ],
                ),
                SettingsSection(
                  title: 'DOWNLOADS',
                  children: <Widget>[
                    SettingsTile(
                      title: 'Downloads',
                      leading: _icon(Reicon.outline.download, context),
                      showChevron: true,
                      onTap: () => Navigator.of(context).push(
                        SmoothPageRoute<void>(
                          builder: (BuildContext context) => DownloadsScreen(
                            store: store,
                            services: services,
                            onPlayDownload: onPlayDownload,
                          ),
                        ),
                      ),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      title: 'Download quality',
                      leading: _icon(Reicon.outline.film, context),
                      trailing: Text(
                        store.downloadQuality,
                        style: TextStyle(
                          color: primaryText,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      showChevron: true,
                      onTap: () => _pickQuality(context),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      title: 'Wi-Fi only',
                      leading: _icon(Reicon.outline.wifi, context),
                      trailing: Switch(
                        value: store.wifiOnly,
                        onChanged: store.setWifiOnly,
                      ),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      title: 'Auto-delete watched downloads',
                      leading: _icon(Reicon.outline.trash, context),
                      trailing: Switch(
                        value: store.autoDeleteDownloads,
                        onChanged: store.setAutoDeleteDownloads,
                      ),
                    ),
                    const SettingsDivider(),
                    _TorrentCacheTile(store: store, services: services),
                  ],
                ),
                SettingsSection(
                  title: 'BACKUP',
                  children: <Widget>[
                    SettingsTile(
                      title: 'Export backup',
                      leading: _icon(Reicon.outline.upload, context),
                      showChevron: true,
                      onTap: () => _exportBackup(context),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      title: 'Import backup',
                      leading: _icon(Reicon.outline.download, context),
                      showChevron: true,
                      onTap: () => _importBackup(context),
                    ),
                  ],
                ),
                SettingsSection(
                  title: 'DEBRID',
                  children: <Widget>[
                    _DebridTile(
                      name: 'TorBox',
                      icon: Reicon.outline.key,
                      apiKey: store.torboxApiKey,
                      verified: store.torboxVerified,
                      account: store.torboxAccount,
                      onTap: () => _editDebridKey(
                        context,
                        name: 'TorBox',
                        currentKey: store.torboxApiKey,
                        onSave: (String? key) async {
                          await store.setTorboxApiKey(key);
                          if (!context.mounted) return;
                          await _verifyDebrid(context, 'TorBox', key);
                        },
                      ),
                    ),
                    const SettingsDivider(),
                    _DebridTile(
                      name: 'Real-Debrid',
                      icon: Reicon.outline.key,
                      apiKey: store.realDebridApiKey,
                      verified: store.realDebridVerified,
                      account: store.realDebridAccount,
                      onTap: () => _editDebridKey(
                        context,
                        name: 'Real-Debrid',
                        currentKey: store.realDebridApiKey,
                        onSave: (String? key) async {
                          await store.setRealDebridApiKey(key);
                          if (!context.mounted) return;
                          await _verifyDebrid(context, 'Real-Debrid', key);
                        },
                      ),
                    ),
                  ],
                ),
                SettingsSection(
                  title: 'APP LOCK',
                  children: <Widget>[
                    SettingsTile(
                      title: 'App Lock',
                      leading: _icon(Reicon.outline.lock, context),
                      trailing: Switch(
                        value: store.appLockEnabled,
                        onChanged: (bool value) =>
                            _toggleAppLock(context, value),
                      ),
                    ),
                    if (store.appLockEnabled) ...<Widget>[
                      const SettingsDivider(),
                      SettingsTile(
                        title: 'Face ID',
                        leading: _icon(Reicon.outline.shieldCheck, context),
                        trailing: Switch(
                          value: store.faceIdEnabled,
                          onChanged: store.setFaceIdEnabled,
                        ),
                      ),
                      const SettingsDivider(),
                      SettingsTile(
                        title: 'Change passcode',
                        leading: _icon(Reicon.outline.fingerprint, context),
                        showChevron: true,
                        onTap: () => _changePasscode(context),
                      ),
                    ],
                  ],
                ),
                // 0.2.32 ABOUT section (Zeus About-card layout):
                // Developer / Discord / GitHub / Version rows in
                // one dark card; the provider-config line stays
                // below it. The version comes from the bundle
                // via package_info_plus — never hardcoded.
                const SettingsAboutSection(),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                  child: Center(
                    child: ListenableBuilder(
                      listenable: configService,
                      builder: (BuildContext context, Widget? _) {
                        return Text(
                          'Provider config v${configService.version} '
                          '• ${configService.source.name}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: isDark
                                ? AppTheme.textSecondaryDark
                                : AppTheme.textSecondaryLight,
                            fontSize: 11,
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  /// 0.2.8: every message in the app is a top notification now —
  /// no bottom SnackBar anywhere (see lib/widgets/top_notification.dart).
  void _notify(
    BuildContext context,
    String message, {
    bool success = false,
    String? detail,
  }) {
    TopNotification.show(context, message, success: success, detail: detail);
  }

  /// Shorten a diagnostic URL for the notification's detail line.
  String _shortUrl(String url) {
    return url.length <= 90 ? url : '${url.substring(0, 90)}…';
  }

  // ---------------------------------------------------------- accounts

  /// AniList login (0.2.3): one tap opens the bottom-sheet webview
  /// with AniList's own authorize page — no client ID dialog anywhere.
  /// The client ID comes from the remote provider config (set by the
  /// app developer); until it is configured, the button shows a
  /// "setup in progress" state instead of asking the user for it.
  /// Implicit grant — the token comes back in the redirect fragment.
  ///
  /// 0.2.8 (Zeus-mirror): the redirect is `http://localhost`.
  /// 0.2.9: the token parser is host-agnostic, so the client's
  /// registered Redirect URL no longer has to match anything — the
  /// user's client 57814 has "anibee:// anilist-auth" (with a space)
  /// and that URL now parses fine. The webview intercepts the
  /// redirect three ways; if every automatic path fails, the sheet's
  /// paste fallback returns the token the user copied off the PIN
  /// page. Every failure shows the last URL the webview reached, so
  /// the next phone test proves where the flow died instead of
  /// another blind "no token returned".
  Future<void> _loginAnilist(BuildContext context) async {
    // 0.2.4: pick up client IDs the moment they land in the remote
    // config — no rebuild, no restart. A failed refresh keeps the
    // last-good config, so login still works with what we have.
    try {
      await configService.refresh();
    } catch (_) {}
    if (!context.mounted) return;
    final String clientId = configService.config.anilistClientId;
    if (clientId.isEmpty) {
      _notify(
        context,
        'AniList login is being set up — please try again soon.',
      );
      return;
    }
    if (!context.mounted) return;
    final OAuthLoginResult result = await showOAuthLogin(
      context: context,
      title: 'Log in to AniList',
      authUrl: OAuthService.anilistAuthUrl(clientId),
      redirectScheme: 'anibee',
      domain: 'anilist.co',
      subtitle: 'Sign in to AniList to sync what you watch.',
      pasteLabel: 'Paste token',
    );
    final Uri? redirect = result.redirect;
    if (redirect == null) {
      if (!context.mounted) return;
      // Closed before any redirect: only report when the flow got
      // past the authorize page — a plain Close stays silent, but a
      // mid-flow death shows its last page.
      final String? lastUrl = result.lastUrl;
      final String authUrl = OAuthService.anilistAuthUrl(clientId);
      if (lastUrl != null && lastUrl != authUrl) {
        _notify(
          context,
          'AniList login did not complete.',
          detail: 'Last page: ${_shortUrl(lastUrl)}',
        );
      }
      return;
    }
    final String? token = OAuthService.parseAnilistRedirect(redirect);
    if (token == null) {
      if (!context.mounted) return;
      final String detail = 'Last page: ${_shortUrl(redirect.toString())}';
      // The provider may have redirected with an error instead of a
      // token (fragment: #error=unsupported_grant_type&...): show the
      // readable reason, not the generic "no token" line.
      final String? error = Uri.splitQueryString(redirect.fragment)['error'];
      if (error != null && error.isNotEmpty) {
        _notify(
          context,
          OAuthService.readableOAuthError(provider: 'AniList', error: error),
          detail: detail,
        );
      } else if (OAuthService.isAnilistPinUrl(redirect)) {
        // 0.2.6: Authorize was tapped and AniList reached the PIN
        // page but no token arrived — name the step so the user
        // knows it got that far instead of a generic failure.
        _notify(
          context,
          'AniList login completed but no token was found — try again.',
          detail: detail,
        );
      } else {
        _notify(
          context,
          'AniList login failed — no token returned.',
          detail: detail,
        );
      }
      return;
    }
    try {
      final ({int id, String name}) viewer = await services.anilist.viewer(
        token,
      );
      await store.setAnilistSession(token, viewer.name);
      // 0.2.11: pull the AniList list right after login — AniList
      // wins on this first sync, so Collection fills with the
      // user's real list immediately.
      int synced = 0;
      try {
        synced = await services.pullAnilistList(
          store: store,
          force: true,
          firstSync: true,
        );
      } catch (_) {
        synced = 0;
      }
      if (!context.mounted) return;
      _notify(
        context,
        'Connected to AniList as ${viewer.name}.'
        '${synced > 0 ? ' $synced titles synced.' : ''}',
        success: true,
      );
    } catch (e) {
      if (!context.mounted) return;
      // 0.2.9: the raw exception goes to the log only — the user
      // sees one short line, never a technical dump.
      debugPrint('AniList login failed: $e');
      _notify(context, 'AniList login failed — try again.');
    }
  }

  /// MAL login (0.2.3): one tap opens the bottom-sheet webview with
  /// MAL's own authorize page. Client ID from the remote provider
  /// config; "setup in progress" until it is configured. Authorization
  /// Code + PKCE plain.
  ///
  /// 0.2.8: same Zeus-mirror as AniList — redirect
  /// `http://localhost`, intercepted three ways, same last-URL
  /// diagnostic, same paste fallback (the code, copied from the
  /// sheet's last-URL line). 0.2.9: the code parser is host-agnostic
  /// like AniList's, so the registered Redirect URL shape no longer
  /// matters. The MAL client ID is still empty in the remote config,
  /// so this cannot be phone-verified until the user sends a real one.
  Future<void> _loginMal(BuildContext context) async {
    // 0.2.4: same remote-config refresh as AniList (see above).
    try {
      await configService.refresh();
    } catch (_) {}
    if (!context.mounted) return;
    final String clientId = configService.config.malClientId;
    if (clientId.isEmpty) {
      _notify(
        context,
        'MyAnimeList login is being set up — please try again soon.',
      );
      return;
    }
    if (!context.mounted) return;
    final String verifier = OAuthService.generateVerifier();
    final String state = OAuthService.generateVerifier().substring(0, 16);
    final OAuthLoginResult result = await showOAuthLogin(
      context: context,
      title: 'Log in to MyAnimeList',
      authUrl: OAuthService.malAuthUrl(
        clientId: clientId,
        verifier: verifier,
        state: state,
      ),
      redirectScheme: 'anibee',
      domain: 'myanimelist.net',
      subtitle: 'Sign in to MyAnimeList to sync what you watch.',
      pasteLabel: 'Paste code',
      malState: state,
    );
    final Uri? redirect = result.redirect;
    if (redirect == null) {
      if (!context.mounted) return;
      final String? lastUrl = result.lastUrl;
      final String authUrl = OAuthService.malAuthUrl(
        clientId: clientId,
        verifier: verifier,
        state: state,
      );
      if (lastUrl != null && lastUrl != authUrl) {
        _notify(
          context,
          'MyAnimeList login did not complete.',
          detail: 'Last page: ${_shortUrl(lastUrl)}',
        );
      }
      return;
    }
    final String? code = OAuthService.parseMalRedirect(redirect, state);
    if (code == null) {
      if (!context.mounted) return;
      final String detail = 'Last page: ${_shortUrl(redirect.toString())}';
      final String? error = redirect.queryParameters['error'];
      if (error != null && error.isNotEmpty) {
        _notify(
          context,
          OAuthService.readableOAuthError(
            provider: 'MyAnimeList',
            error: error,
          ),
          detail: detail,
        );
      } else {
        _notify(
          context,
          'MyAnimeList login failed — no code returned.',
          detail: detail,
        );
      }
      return;
    }
    try {
      final MalTokens tokens = await services.oauth.exchangeMalCode(
        clientId: clientId,
        code: code,
        verifier: verifier,
      );
      if (!tokens.isValid) {
        if (!context.mounted) return;
        _notify(context, 'MyAnimeList login failed — bad token response.');
        return;
      }
      final String name = await services.oauth.malMe(tokens.accessToken);
      await store.setMalSession(
        accessToken: tokens.accessToken,
        refreshToken: tokens.refreshToken,
        expiry: DateTime.now().add(Duration(seconds: tokens.expiresInSeconds)),
        username: name,
      );
      if (!context.mounted) return;
      _notify(context, 'Connected to MyAnimeList as $name.', success: true);
    } catch (e) {
      if (!context.mounted) return;
      // 0.2.9: the raw exception goes to the log only — the user
      // sees one short line, never a technical dump.
      debugPrint('MyAnimeList login failed: $e');
      _notify(context, 'MyAnimeList login failed — try again.');
    }
  }

  Future<void> _logoutAccount(BuildContext context, String name) async {
    final bool? confirm = await showAppDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text('Log out of $name?'),
        content: const Text('Your local lists stay on this device.'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Log out'),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    if (name == 'AniList') {
      await store.setAnilistSession(null, null);
    } else {
      await store.setMalSession();
    }
    if (!context.mounted) return;
    _notify(context, 'Logged out of $name.');
  }

  // ------------------------------------------------------------ debrid

  /// Verify a saved Debrid key with a real API call and store the
  /// verified state — "Connected" means the key actually works.
  Future<void> _verifyDebrid(
    BuildContext context,
    String name,
    String? key,
  ) async {
    if (key == null || key.isEmpty) return;
    _notify(context, 'Verifying $name…');
    final String? account = name == 'TorBox'
        ? await services.debrid.verifyTorbox(key)
        : await services.debrid.verifyRealDebrid(key);
    if (!context.mounted) return;
    if (account != null) {
      if (name == 'TorBox') {
        await store.setTorboxVerified(true, account);
      } else {
        await store.setRealDebridVerified(true, account);
      }
      if (!context.mounted) return;
      _notify(context, '$name connected as $account.', success: true);
    } else {
      if (name == 'TorBox') {
        await store.setTorboxVerified(false, null);
      } else {
        await store.setRealDebridVerified(false, null);
      }
      if (!context.mounted) return;
      _notify(
        context,
        '$name key did not verify — check the key and try again.',
      );
    }
  }

  Future<void> _pickTheme(BuildContext context) async {
    final ThemeMode? picked = await showPremiumPicker<ThemeMode>(
      context: context,
      title: 'Theme',
      selected: store.themeMode,
      options: const <PremiumPickerOption<ThemeMode>>[
        PremiumPickerOption(
          value: ThemeMode.dark,
          label: 'Dark',
          icon: Icons.dark_mode_rounded,
        ),
        PremiumPickerOption(
          value: ThemeMode.light,
          label: 'Light',
          icon: Icons.light_mode_rounded,
        ),
        PremiumPickerOption(
          value: ThemeMode.system,
          label: 'System',
          icon: Icons.devices_rounded,
        ),
      ],
    );
    if (picked != null) await store.setThemeMode(picked);
  }

  Future<void> _pickServer(BuildContext context) async {
    final String? picked = await showPremiumPicker<String>(
      context: context,
      title: 'Preferred server',
      subtitle: 'The first server tried for every episode.',
      selected: store.preferredServer,
      options: <PremiumPickerOption<String>>[
        for (final s in store.sources.where((s) => s.enabled))
          PremiumPickerOption<String>(
            value: s.name,
            label: s.name,
            icon: Icons.bolt_rounded,
          ),
      ],
    );
    if (picked != null) await store.setPreferredServer(picked);
  }

  Future<void> _pickQuality(BuildContext context) async {
    final String? picked = await showPremiumPicker<String>(
      context: context,
      title: 'Download quality',
      selected: store.downloadQuality,
      options: const <PremiumPickerOption<String>>[
        PremiumPickerOption(value: '480p', label: '480p'),
        PremiumPickerOption(value: '720p', label: '720p'),
        PremiumPickerOption(value: '1080p', label: '1080p'),
      ],
    );
    if (picked != null) await store.setDownloadQuality(picked);
  }

  /// Backup export (0.2.11): write the versioned JSON to a temp
  /// file and open the iOS share sheet so the user can save it in
  /// Files / send it anywhere. No tokens, keys or PIN in the file.
  Future<void> _exportBackup(BuildContext context) async {
    try {
      final File file = await BackupService.exportToFile(store);
      if (!context.mounted) return;
      await SharePlus.instance.share(
        ShareParams(
          files: <XFile>[XFile(file.path)],
          subject: 'AniBee backup',
          text: 'AniBee backup — watch history + settings.',
        ),
      );
    } catch (_) {
      if (!context.mounted) return;
      _notify(context, 'Backup export failed — try again.');
    }
  }

  /// Backup import (0.2.11): pick the .json from Files, validate
  /// the version, restore lists + positions + settings.
  Future<void> _importBackup(BuildContext context) async {
    final PlatformFile? picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: <String>['json'],
    );
    final String? path = picked?.path;
    if (path == null) return;
    final Map<String, dynamic>? data = BackupService.parseBackupText(
      await File(path).readAsString(),
    );
    if (data == null) {
      if (!context.mounted) return;
      _notify(context, 'Could not read this backup file.');
      return;
    }
    final ({bool ok, String message, int lists}) result =
        await BackupService.importBackup(store, data);
    if (!context.mounted) return;
    _notify(
      context,
      result.message,
      success: result.ok,
      detail: result.ok ? '${result.lists} list entries restored.' : null,
    );
  }

  Future<void> _editDebridKey(
    BuildContext context, {
    required String name,
    required String? currentKey,
    required Future<void> Function(String?) onSave,
  }) async {
    final TextEditingController controller = TextEditingController(
      text: currentKey ?? '',
    );
    final String? result = await showAppDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text('$name API key'),
        content: TextField(
          controller: controller,
          obscureText: true,
          decoration: const InputDecoration(hintText: 'Paste your API key'),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(''),
            child: const Text('Clear'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (result != null) {
      await onSave(result.isEmpty ? null : result.trim());
    }
  }

  Future<void> _toggleAppLock(BuildContext context, bool enable) async {
    if (!enable) {
      await store.setAppLockEnabled(false);
      return;
    }
    if (store.hasPin) {
      await store.setAppLockEnabled(true);
      return;
    }
    final bool? set = await Navigator.of(context).push<bool>(
      SmoothPageRoute<bool>(
        builder: (BuildContext context) =>
            LockScreen(mode: LockMode.setup, store: store),
      ),
    );
    if (set == true) {
      await store.setAppLockEnabled(true);
    }
  }

  Future<void> _changePasscode(BuildContext context) async {
    await Navigator.of(context).push(
      SmoothPageRoute<void>(
        builder: (BuildContext context) =>
            LockScreen(mode: LockMode.setup, store: store),
      ),
    );
  }
}

/// Small pill for the Navigation Style choice (Liquid Glass / Blurry).
class _NavStylePill extends StatelessWidget {
  const _NavStylePill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final Color accent = Theme.of(context).colorScheme.primary;
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: AnimatedContainer(
        duration: AppMotion.enter,
        curve: AppMotion.enterCurve,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: selected
              ? accent
              : (isDark ? AppTheme.trackDark : const Color(0xFFE8E8EF)),
          borderRadius: BorderRadius.circular(10),
          border: selected
              ? null
              : Border.all(color: Colors.white.withValues(alpha: 0.14)),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected
                ? AppTheme.onAccent(accent)
                : (isDark
                      ? AppTheme.textSecondaryDark
                      : AppTheme.textSecondaryLight),
            fontSize: 12,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

class _AccountTile extends StatelessWidget {
  const _AccountTile({
    required this.name,
    required this.color,
    required this.icon,
    required this.status,
    required this.buttonLabel,
    required this.onButton,
  });

  final String name;
  final Color color;
  final String icon;
  final String status;
  final String buttonLabel;
  final VoidCallback onButton;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        children: <Widget>[
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(10),
            ),
            alignment: Alignment.center,
            child: ReiconIcon(icon, size: 20, color: Colors.white),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: isDark
                        ? AppTheme.textPrimaryDark
                        : AppTheme.textPrimaryLight,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  status,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: isDark
                        ? AppTheme.textSecondaryDark
                        : AppTheme.textSecondaryLight,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          ElevatedButton(
            onPressed: onButton,
            style: ElevatedButton.styleFrom(
              backgroundColor: color,
              foregroundColor: AppTheme.onAccent(color),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: Text(buttonLabel),
          ),
        ],
      ),
    );
  }
}

class _DebridTile extends StatelessWidget {
  const _DebridTile({
    required this.name,
    required this.icon,
    required this.apiKey,
    required this.verified,
    required this.account,
    required this.onTap,
  });

  final String name;
  final String icon;
  final String? apiKey;

  /// True only when the key passed a real API verify call.
  final bool verified;
  final String? account;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final bool hasKey = apiKey != null && apiKey!.isNotEmpty;
    return SettingsTile(
      title: name,
      leading: ReiconIcon(
        icon,
        size: 18,
        color: isDark ? Colors.white : Theme.of(context).colorScheme.primary,
      ),
      subtitle: verified
          ? 'Connected${account != null ? ' as $account' : ''}'
          : hasKey
          ? 'Key saved • not verified — tap to retry'
          : 'Not connected • Tap to add API key',
      trailing: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: verified
              ? AppTheme.success.withValues(alpha: 0.15)
              : Theme.of(context).colorScheme.primary.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          verified ? 'Connected' : 'Add key',
          style: TextStyle(
            color: verified
                ? AppTheme.success
                : Theme.of(context).colorScheme.primary,
            fontSize: 11,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
      onTap: onTap,
    );
  }
}

/// Settings ABOUT section (0.2.32 — replaces the 0.2.12 footer):
/// one dark card in the Zeus About-card layout — rows with a
/// rounded-square icon, title + grey subtitle, chevron on the
/// link rows. Developer / Discord / GitHub / Version. The
/// version comes from the bundle via package_info_plus —
/// `version` is the pubspec version (0.2.32), never a hardcoded
/// string. [versionLabel] is a test seam: when given, it is
/// shown as-is instead of loading PackageInfo (no platform
/// channel in widget tests). The user's own AniBee Discord
/// server (invite https://discord.gg/QswuXVq6QF, never expires,
/// verified 2026-12-02). No Zeus rows are copied — no 'Based on
/// SkyStream', no Telegram, no 'Legion', no ZEUS footer.
class SettingsAboutSection extends StatefulWidget {
  const SettingsAboutSection({super.key, this.versionLabel});

  final String? versionLabel;

  @override
  State<SettingsAboutSection> createState() => _SettingsAboutSectionState();
}

class _SettingsAboutSectionState extends State<SettingsAboutSection> {
  String _versionLabel = '';

  @override
  void initState() {
    super.initState();
    if (widget.versionLabel != null) {
      _versionLabel = widget.versionLabel!;
      return;
    }
    PackageInfo.fromPlatform()
        .then((PackageInfo info) {
          if (mounted) {
            setState(() {
              _versionLabel = info.version;
            });
          }
        })
        .catchError((Object _) {
          // No version available (e.g. platform channel missing) —
          // the Version row simply shows no trailing number.
        });
  }

  Future<void> _openGitHub() async {
    try {
      await launchUrl(
        Uri.parse('https://github.com/sezkc16'),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      // Best-effort: a failed launch must never crash Settings.
    }
  }

  Future<void> _openDiscord() async {
    try {
      await launchUrl(
        Uri.parse('https://discord.gg/QswuXVq6QF'),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      // Best-effort: a failed launch must never crash Settings.
    }
  }

  /// Row icon: white in dark mode, accent in light mode — same
  /// as the SettingsScreen rows (the tile wraps it in the
  /// tinted rounded square).
  Widget _tileIcon(String pathData) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    return ReiconIcon(
      pathData,
      size: 18,
      color: isDark ? Colors.white : Theme.of(context).colorScheme.primary,
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color primaryText = isDark
        ? AppTheme.textPrimaryDark
        : AppTheme.textPrimaryLight;
    return SettingsSection(
      title: 'ABOUT',
      children: <Widget>[
        SettingsTile(
          title: 'Developer',
          subtitle: 'Toji',
          leading: _tileIcon(Reicon.outline.code),
        ),
        const SettingsDivider(),
        SettingsTile(
          title: 'Discord',
          subtitle: 'Join the AniBee server',
          leading: _tileIcon(Reicon.outline.chat),
          showChevron: true,
          onTap: _openDiscord,
        ),
        const SettingsDivider(),
        SettingsTile(
          title: 'GitHub',
          subtitle: 'github.com/sezkc16',
          leading: _tileIcon(Reicon.outline.link),
          showChevron: true,
          onTap: _openGitHub,
        ),
        const SettingsDivider(),
        SettingsTile(
          title: 'Version',
          subtitle: 'AniBee for iOS',
          leading: _tileIcon(Reicon.outline.infoCircle),
          trailing: _versionLabel.isEmpty
              ? null
              : Text(
                  _versionLabel,
                  style: TextStyle(
                    color: primaryText,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
        ),
        // 2.4.8 diagnostic: only present after an error was
        // captured. Tapping shows the full exception + stack,
        // selectable and copyable, so it can be screenshotted
        // and sent back instead of a bare fallback message.
        ValueListenableBuilder<String?>(
          valueListenable: ErrorLog.lastError,
          builder: (BuildContext context, String? error, Widget? _) {
            if (error == null || error.isEmpty) {
              return const SizedBox.shrink();
            }
            return Column(
              children: <Widget>[
                const SettingsDivider(),
                SettingsTile(
                  title: 'Last app error',
                  subtitle: 'Tap to view and copy the error details',
                  leading: _tileIcon(Reicon.outline.infoCircle),
                  showChevron: true,
                  onTap: () => _showLastError(context, error),
                ),
              ],
            );
          },
        ),
      ],
    );
  }

  void _showLastError(BuildContext context, String error) {
    showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('Last app error'),
          content: SingleChildScrollView(
            child: SelectableText(
              error,
              style: const TextStyle(fontSize: 12, height: 1.4),
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: error));
                if (dialogContext.mounted) {
                  Navigator.of(dialogContext).pop();
                }
              },
              child: const Text('Copy'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Close'),
            ),
          ],
        );
      },
    );
  }
}

/// Torrent cache row. 2.4.9: streaming/prefetch hold pieces in
/// memory only (nothing on device storage), so this shows the
/// live RAM window while streaming plus any legacy streamed
/// files left by older builds, which Clear cache deletes.
/// Explicit Downloads are never touched.
class _TorrentCacheTile extends StatefulWidget {
  const _TorrentCacheTile({required this.store, required this.services});

  final SettingsStore store;
  final AppServices services;

  @override
  State<_TorrentCacheTile> createState() => _TorrentCacheTileState();
}

class _TorrentCacheTileState extends State<_TorrentCacheTile> {
  int? _bytes;
  bool _clearing = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _refresh();
    // Live RAM window size while streaming (2.4.9).
    _timer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final int bytes = await widget.services.torrents.streamCacheSizeBytes(
      widget.store,
    );
    if (mounted) setState(() => _bytes = bytes);
  }

  Future<void> _clear() async {
    if (_clearing) return;
    setState(() => _clearing = true);
    final int freed = await widget.services.torrents.purgeStreamCache(
      widget.store,
    );
    if (!mounted) return;
    setState(() => _clearing = false);
    await _refresh();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          freed > 0
              ? 'Torrent cache cleared — ${formatBytes(freed)} freed.'
              : 'Torrent cache is already empty.',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final int? bytes = _bytes;
    final int memoryBytes = widget.services.torrents.memoryCacheBytes;
    return SettingsTile(
      title: 'Torrent cache',
      subtitle: bytes == null
          ? 'Calculating…'
          : memoryBytes > 0
          ? 'Streaming in memory only — ${formatBytes(memoryBytes)} in use, '
                'nothing saved to storage'
          : bytes == 0
          ? 'Empty — streaming uses memory only, nothing is saved'
          : '${formatBytes(bytes)} left by older versions',
      leading: ReiconIcon(
        Reicon.outline.trash,
        size: 18,
        color: isDark ? Colors.white : Theme.of(context).colorScheme.primary,
      ),
      trailing: TextButton(
        onPressed: (_clearing || bytes == null || bytes == 0) ? null : _clear,
        child: Text(_clearing ? 'Clearing…' : 'Clear cache'),
      ),
    );
  }
}
