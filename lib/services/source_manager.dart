import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Configurable + recommended sources (2.5.0).
///
/// Three things live here:
///
/// 1. **Manual configuration.** Every built-in source whose address
///    can move (AniKoto, AniSuge, AniKage, Anime-Sama, AnimeSalt) can
///    be pointed at a new domain from the Sources screen. The user can
///    also add *custom* sources. A custom source is a site address
///    plus an *engine* — the scraping logic the app already has. That
///    is the honest limit: a brand-new site only works when it runs
///    an engine AniBee knows (a clone of AniSuge / AniKoto / AniKage
///    / Anime-Sama, any MacCMS (苹果CMS) "provide/vod" resource API —
///    the format most Chinese streaming sites expose, with Chinese
///    subtitles burned in — or a JSON API that returns a stream URL).
///
/// 2. **Health.** A probe per source (reachable / Cloudflare-protected
///    / down / moved to another domain) plus the real outcome of every
///    episode resolve, so dead sources are flagged as they go.
///
/// 3. **Recommendations.** A small JSON feed — by default
///    `sources-feed.json` in TatHow/anibee — lists new domains for the
///    built-ins, recommended new sources and retired ones. The app
///    pulls it (at most every 12 h), falls back to the bundled copy,
///    and turns it into one-tap suggestions on the Sources screen.
///    The feed URL is editable, so it can live anywhere the user
///    controls.
class SourceManager extends ChangeNotifier {
  SourceManager._(this._prefs, this._client);

  /// Default recommendations feed. Lives in the fork the user owns
  /// (not the shut-down upstream anibee-config), so editing that one
  /// file updates every install.
  static const String defaultFeedUrl =
      'https://raw.githubusercontent.com/TatHow/anibee/main/sources-feed.json';

  static const String _overridesKey = 'source_domain_overrides';
  static const String _customKey = 'custom_sources';
  static const String _healthKey = 'source_health';
  static const String _feedUrlKey = 'sources_feed_url';
  static const String _feedCacheKey = 'sources_feed_cache';
  static const String _feedFetchedKey = 'sources_feed_fetched_at';
  static const String _dismissedKey = 'sources_feed_dismissed';
  static const String _autoMirrorKey = 'sources_auto_mirror';

  final SharedPreferences _prefs;
  final http.Client _client;

  Map<String, String> _overrides = <String, String>{};
  List<CustomSourceDef> _custom = <CustomSourceDef>[];
  Map<String, SourceHealth> _health = <String, SourceHealth>{};
  SourcesFeed _feed = SourcesFeed.empty();
  String _feedOrigin = 'none';
  Set<String> _dismissed = <String>{};
  bool _autoMirror = true;
  bool _checking = false;
  bool _fetchingFeed = false;
  String? _feedError;

  /// The app's instance (set by [load]) — lets leaf widgets such as
  /// the server picker read a custom source's language without
  /// threading the manager through every constructor.
  static SourceManager? current;

  /// Called whenever an effective address changes (AppServices pushes
  /// it into the resolvers).
  VoidCallback? onAddressesChanged;

  static Future<SourceManager> load({http.Client? client}) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final SourceManager m = SourceManager._(prefs, client ?? http.Client());
    m._restore();
    await m._loadBundledFeedIfEmpty();
    current = m;
    return m;
  }

  /// Test hook: build from an already-open prefs instance.
  @visibleForTesting
  static SourceManager forTest(SharedPreferences prefs, http.Client client) {
    final SourceManager m = SourceManager._(prefs, client);
    m._restore();
    return m;
  }

  // ------------------------------------------------------------ getters

  List<CustomSourceDef> get customSources =>
      List<CustomSourceDef>.unmodifiable(_custom);
  Map<String, String> get overrides =>
      Map<String, String>.unmodifiable(_overrides);
  SourcesFeed get feed => _feed;
  String get feedOrigin => _feedOrigin;
  String? get feedError => _feedError;
  bool get checking => _checking;
  bool get fetchingFeed => _fetchingFeed;
  bool get autoApplyMirrors => _autoMirror;
  String get feedUrl => _prefs.getString(_feedUrlKey) ?? defaultFeedUrl;
  DateTime? get feedFetchedAt {
    final int? ms = _prefs.getInt(_feedFetchedKey);
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  SourceHealth healthOf(String name) =>
      _health[name] ?? const SourceHealth();

  CustomSourceDef? customByName(String name) {
    for (final CustomSourceDef d in _custom) {
      if (d.name == name) return d;
    }
    return null;
  }

  bool isCustom(String name) => customByName(name) != null;

  /// The address a built-in actually uses: manual override, else the
  /// feed's first mirror (when auto-apply is on), else the bundled
  /// default. Null for sources with no editable address.
  String? effectiveBase(String name) {
    final BuiltInSource? b = kBuiltInSources[name];
    if (b == null) return customByName(name)?.baseUrl;
    final String? manual = _overrides[name];
    if (manual != null && manual.isNotEmpty) return manual;
    if (_autoMirror) {
      final List<String> mirrors =
          _feed.builtins[name]?.mirrors ?? const <String>[];
      if (mirrors.isNotEmpty) return mirrors.first;
    }
    return b.defaultBase;
  }

  /// Where [effectiveBase] came from: 'manual', 'feed' or 'default'.
  String baseOrigin(String name) {
    if ((_overrides[name] ?? '').isNotEmpty) return 'manual';
    if (_autoMirror &&
        (_feed.builtins[name]?.mirrors ?? const <String>[]).isNotEmpty) {
      return 'feed';
    }
    return 'default';
  }

  // ------------------------------------------------------------ edits

  Future<void> setOverride(String name, String? url) async {
    final String clean = normalizeBase(url ?? '');
    if (clean.isEmpty) {
      _overrides.remove(name);
    } else {
      _overrides[name] = clean;
    }
    await _prefs.setString(_overridesKey, jsonEncode(_overrides));
    _health.remove(name);
    await _saveHealth();
    onAddressesChanged?.call();
    notifyListeners();
  }

  Future<void> setAutoApplyMirrors(bool value) async {
    _autoMirror = value;
    await _prefs.setBool(_autoMirrorKey, value);
    onAddressesChanged?.call();
    notifyListeners();
  }

  /// Add or replace (same id) a custom source. Returns an error
  /// message, or null on success.
  Future<String?> upsertCustom(CustomSourceDef def) async {
    final String? problem = def.validate();
    if (problem != null) return problem;
    if (kBuiltInSources.containsKey(def.name)) {
      return '"${def.name}" is a built-in source name. Pick another name.';
    }
    final int clash = _custom.indexWhere(
      (CustomSourceDef d) => d.name == def.name && d.id != def.id,
    );
    if (clash >= 0) return 'A source called "${def.name}" already exists.';
    final int at = _custom.indexWhere((CustomSourceDef d) => d.id == def.id);
    if (at >= 0) {
      final String oldName = _custom[at].name;
      if (oldName != def.name) _health.remove(oldName);
      _custom[at] = def;
    } else {
      _custom.add(def);
    }
    await _saveCustom();
    onAddressesChanged?.call();
    notifyListeners();
    return null;
  }

  Future<void> removeCustom(String id) async {
    final CustomSourceDef? gone = _custom
        .where((CustomSourceDef d) => d.id == id)
        .firstOrNull;
    _custom.removeWhere((CustomSourceDef d) => d.id == id);
    if (gone != null) _health.remove(gone.name);
    await _saveCustom();
    await _saveHealth();
    notifyListeners();
  }

  Future<void> setFeedUrl(String? url) async {
    final String clean = (url ?? '').trim();
    if (clean.isEmpty || clean == defaultFeedUrl) {
      await _prefs.remove(_feedUrlKey);
    } else {
      await _prefs.setString(_feedUrlKey, clean);
    }
    await _prefs.remove(_feedFetchedKey);
    notifyListeners();
  }

  Future<void> dismiss(String noticeId) async {
    _dismissed.add(noticeId);
    await _prefs.setStringList(_dismissedKey, _dismissed.toList());
    notifyListeners();
  }

  // ------------------------------------------------------------ feed

  /// Pull the feed. Throttled to every 12 h unless [force].
  Future<void> refreshFeed({bool force = false}) async {
    if (_fetchingFeed) return;
    final DateTime? last = feedFetchedAt;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < const Duration(hours: 12)) {
      return;
    }
    _fetchingFeed = true;
    _feedError = null;
    notifyListeners();
    try {
      final http.Response resp = await _client
          .get(Uri.parse(feedUrl), headers: <String, String>{
            'User-Agent': 'AniBee',
            'Cache-Control': 'no-cache',
          })
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        _feedError = 'Feed returned HTTP ${resp.statusCode}.';
      } else {
        final SourcesFeed parsed = SourcesFeed.fromJson(
          jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>,
        );
        _feed = parsed;
        _feedOrigin = 'remote';
        await _prefs.setString(_feedCacheKey, utf8.decode(resp.bodyBytes));
        await _prefs.setInt(
          _feedFetchedKey,
          DateTime.now().millisecondsSinceEpoch,
        );
        onAddressesChanged?.call();
      }
    } catch (e) {
      _feedError = 'Could not load the feed: $e';
    } finally {
      _fetchingFeed = false;
      notifyListeners();
    }
  }

  // ------------------------------------------------------------ health

  /// Record a real resolve outcome (called by AppServices).
  Future<void> recordResolve(String name, {required bool ok, String? error}) async {
    final SourceHealth prev = healthOf(name);
    final int now = DateTime.now().millisecondsSinceEpoch;
    _health[name] = ok
        ? prev.copyWith(lastOkAt: now, failStreak: 0, lastError: null)
        : prev.copyWith(
            lastFailAt: now,
            failStreak: prev.failStreak + 1,
            lastError: error,
          );
    await _saveHealth();
    notifyListeners();
  }

  /// Probe every source in [names] (plus feed mirrors of any built-in
  /// that is down, so a working one can be suggested).
  Future<void> checkAll(Iterable<String> names) async {
    if (_checking) return;
    _checking = true;
    notifyListeners();
    try {
      await Future.wait(names.map(checkOne));
      // Down built-ins: probe their feed mirrors so the screen can
      // offer "switch to <mirror> (online)".
      for (final String name in names) {
        if (healthOf(name).state != HealthState.down) continue;
        final List<String> mirrors =
            _feed.builtins[name]?.mirrors ?? const <String>[];
        final String? current = effectiveBase(name);
        for (final String m in mirrors) {
          if (m == current) continue;
          final ProbeResult r = await probe(Uri.parse(m));
          if (r.state == HealthState.online ||
              r.state == HealthState.protected) {
            _health[name] = healthOf(name).copyWith(workingMirror: m);
            break;
          }
        }
      }
      await _saveHealth();
    } finally {
      _checking = false;
      notifyListeners();
    }
  }

  /// Probe one source and store the result.
  Future<void> checkOne(String name) async {
    final Uri? target = probeTarget(name);
    if (target == null) return;
    final ProbeResult r = await probe(
      target,
      expectJson: customByName(name)?.kind == SourceKind.maccms,
    );
    _health[name] = healthOf(name).copyWith(
      state: r.state,
      httpStatus: r.status,
      latencyMs: r.latencyMs,
      checkedAt: DateTime.now().millisecondsSinceEpoch,
      movedTo: r.movedTo,
      probeNote: r.note,
      workingMirror: null,
    );
    await _saveHealth();
    notifyListeners();
  }

  /// What to probe for a source: its site root, or for MacCMS a
  /// one-page list call (an API base 404s on a bare GET).
  Uri? probeTarget(String name) {
    final CustomSourceDef? custom = customByName(name);
    if (custom != null) {
      if (custom.kind == SourceKind.maccms) {
        return Uri.tryParse(
          MacCmsUrls.withQuery(custom.baseUrl, <String, String>{
            'ac': 'list',
            'pg': '1',
          }),
        );
      }
      if (custom.kind == SourceKind.jsonApi) {
        final Uri? u = Uri.tryParse(custom.options['urlTemplate'] ?? '');
        return u == null ? null : Uri(scheme: u.scheme, host: u.host, path: '/');
      }
      return Uri.tryParse('${custom.baseUrl}/');
    }
    final BuiltInSource? b = kBuiltInSources[name];
    if (b == null) return null;
    final String base = b.editable ? effectiveBase(name)! : b.defaultBase;
    return Uri.tryParse('$base/');
  }

  /// GET [url] without auto-redirect so a domain move is visible.
  /// Cloudflare challenges (403/503 + cf-ray / "Just a moment") count
  /// as *protected* — reachable; the on-device resolvers handle them.
  Future<ProbeResult> probe(Uri url, {bool expectJson = false}) async {
    final Stopwatch sw = Stopwatch()..start();
    Uri current = url;
    String? movedTo;
    try {
      for (int hop = 0; hop < 5; hop++) {
        final http.Request req = http.Request('GET', current)
          ..followRedirects = false
          ..headers['User-Agent'] =
              'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
                  'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
                  'Mobile/15E148 Safari/604.1';
        final http.StreamedResponse streamed = await _client
            .send(req)
            .timeout(const Duration(seconds: 8));
        final int code = streamed.statusCode;
        if (code >= 300 && code < 400) {
          final String? loc = streamed.headers['location'];
          await streamed.stream.drain<void>();
          if (loc == null) break;
          final Uri next = current.resolve(loc);
          if (next.host.isNotEmpty &&
              _rootHost(next.host) != _rootHost(url.host)) {
            movedTo = '${next.scheme}://${next.host}';
          }
          current = next;
          continue;
        }
        final String body = await streamed.stream
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 8), onTimeout: () => '');
        sw.stop();
        final bool cloudflare = streamed.headers.containsKey('cf-ray') ||
            body.contains('Just a moment') ||
            body.contains('cf-challenge');
        if (code >= 200 && code < 300) {
          if (expectJson && !_looksLikeMacCms(body)) {
            return ProbeResult(
              HealthState.down,
              status: code,
              latencyMs: sw.elapsedMilliseconds,
              movedTo: movedTo,
              note: 'Answered, but not with a MacCMS JSON list.',
            );
          }
          return ProbeResult(
            HealthState.online,
            status: code,
            latencyMs: sw.elapsedMilliseconds,
            movedTo: movedTo,
          );
        }
        if ((code == 403 || code == 503 || code == 429) && cloudflare) {
          return ProbeResult(
            HealthState.protected,
            status: code,
            latencyMs: sw.elapsedMilliseconds,
            movedTo: movedTo,
            note: 'Behind Cloudflare: reachable, may still play on-device.',
          );
        }
        // An API base or SPA root can 404/405 a bare GET and still
        // work — the server answered, so treat 4xx as reachable.
        if (code >= 400 && code < 500 && !expectJson) {
          return ProbeResult(
            HealthState.online,
            status: code,
            latencyMs: sw.elapsedMilliseconds,
            movedTo: movedTo,
            note: 'Server answered HTTP $code.',
          );
        }
        return ProbeResult(
          HealthState.down,
          status: code,
          latencyMs: sw.elapsedMilliseconds,
          movedTo: movedTo,
          note: 'HTTP $code.',
        );
      }
      return ProbeResult(HealthState.down, movedTo: movedTo, note: 'Too many redirects.');
    } on TimeoutException {
      return const ProbeResult(HealthState.down, note: 'Timed out.');
    } catch (e) {
      return ProbeResult(HealthState.down, note: _shortError(e));
    }
  }

  static bool _looksLikeMacCms(String body) {
    try {
      final dynamic j = jsonDecode(body);
      return j is Map && (j['list'] is List || j['class'] is List);
    } catch (_) {
      return false;
    }
  }

  static String _rootHost(String host) {
    final List<String> parts = host.toLowerCase().split('.');
    if (parts.length <= 2) return parts.join('.');
    return parts.sublist(parts.length - 2).join('.');
  }

  static String _shortError(Object e) {
    final String s = e.toString();
    if (s.contains('Failed host lookup')) return 'Domain does not resolve.';
    if (s.contains('Connection refused')) return 'Connection refused.';
    if (s.contains('HandshakeException')) return 'TLS handshake failed.';
    return s.length > 120 ? '${s.substring(0, 120)}…' : s;
  }

  // ------------------------------------------------------------ notices

  /// Suggestions for the Sources screen, most useful first.
  /// [sourceNames] = the user's current list in order; [preferred] =
  /// the preferred server; [enabled] = which are switched on.
  List<SourceNotice> notices({
    required List<String> sourceNames,
    required Set<String> enabled,
    required String preferred,
  }) {
    final List<SourceNotice> out = <SourceNotice>[];
    void add(SourceNotice n) {
      if (!_dismissed.contains(n.id)) out.add(n);
    }

    for (final String name in sourceNames) {
      final SourceHealth h = healthOf(name);
      final bool editable =
          kBuiltInSources[name]?.editable ?? isCustom(name);
      if (h.movedTo != null && editable && h.movedTo != effectiveBase(name)) {
        add(SourceNotice(
          id: 'moved:$name:${h.movedTo}',
          kind: NoticeKind.moved,
          source: name,
          title: '$name moved to ${Uri.parse(h.movedTo!).host}',
          body: 'Its old address now redirects there. Use the new domain?',
          actionLabel: 'Use new domain',
          value: h.movedTo,
        ));
      }
      if (h.state == HealthState.down && enabled.contains(name)) {
        if (h.workingMirror != null) {
          add(SourceNotice(
            id: 'mirror:$name:${h.workingMirror}',
            kind: NoticeKind.mirror,
            source: name,
            title: '$name is down, a mirror is online',
            body: '${Uri.parse(h.workingMirror!).host} answered the health '
                'check. Switch $name to it?',
            actionLabel: 'Switch',
            value: h.workingMirror,
          ));
        } else {
          add(SourceNotice(
            id: 'down:$name:${h.checkedAt ~/ 86400000}',
            kind: NoticeKind.down,
            source: name,
            title: '$name looks dead',
            body: '${h.probeNote ?? 'It did not answer.'} '
                'Disable it so the app stops trying it?',
            actionLabel: 'Disable',
          ));
        }
      }
    }
    // Preferred source keeps failing while another worked recently.
    final SourceHealth pref = healthOf(preferred);
    if (pref.failStreak >= 3) {
      String? best;
      int bestAt = 0;
      for (final String name in sourceNames) {
        if (name == preferred || !enabled.contains(name)) continue;
        final SourceHealth h = healthOf(name);
        if (h.lastOkAt > bestAt && h.state != HealthState.down) {
          best = name;
          bestAt = h.lastOkAt;
        }
      }
      if (best != null) {
        add(SourceNotice(
          id: 'prefer:$best:${pref.lastFailAt ~/ 3600000}',
          kind: NoticeKind.prefer,
          source: best,
          title: '$preferred failed ${pref.failStreak} times in a row',
          body: '$best played recently. Make it your preferred server?',
          actionLabel: 'Prefer $best',
        ));
      }
    }
    for (final String retired in _feed.retired) {
      if (enabled.contains(retired)) {
        add(SourceNotice(
          id: 'retired:$retired',
          kind: NoticeKind.retired,
          source: retired,
          title: '$retired is retired',
          body: _feed.builtins[retired]?.note.isNotEmpty == true
              ? _feed.builtins[retired]!.note
              : 'The recommendations feed marks it as gone. Disable it?',
          actionLabel: 'Disable',
        ));
      }
    }
    return out;
  }

  /// Feed recommendations the user has not added yet.
  List<CustomSourceDef> get pendingRecommendations {
    return _feed.recommended
        .where(
          (CustomSourceDef r) =>
              !_custom.any((CustomSourceDef c) =>
                  c.id == r.id || c.name == r.name) &&
              !kBuiltInSources.containsKey(r.name),
        )
        .toList();
  }

  bool isNewRecommendation(CustomSourceDef def) =>
      !_dismissed.contains('seen:${def.id}');

  Future<void> markRecommendationsSeen() async {
    bool changed = false;
    for (final CustomSourceDef r in _feed.recommended) {
      changed |= _dismissed.add('seen:${r.id}');
    }
    if (changed) {
      await _prefs.setStringList(_dismissedKey, _dismissed.toList());
    }
  }

  int get unseenRecommendationCount => pendingRecommendations
      .where(isNewRecommendation)
      .length;

  // ------------------------------------------------------------ backup

  Map<String, dynamic> toBackup() => <String, dynamic>{
        'overrides': _overrides,
        'custom': _custom.map((CustomSourceDef d) => d.toJson()).toList(),
        'feedUrl': feedUrl,
        'autoMirror': _autoMirror,
      };

  Future<void> restoreBackup(Map<String, dynamic> json) async {
    final dynamic o = json['overrides'];
    if (o is Map) {
      _overrides = o.map((dynamic k, dynamic v) => MapEntry('$k', '$v'));
      await _prefs.setString(_overridesKey, jsonEncode(_overrides));
    }
    final dynamic c = json['custom'];
    if (c is List) {
      _custom = c
          .whereType<Map<dynamic, dynamic>>()
          .map((Map<dynamic, dynamic> m) =>
              CustomSourceDef.fromJson(m.cast<String, dynamic>()))
          .where((CustomSourceDef d) => d.validate() == null)
          .toList();
      await _saveCustom();
    }
    if (json['feedUrl'] is String) await setFeedUrl(json['feedUrl'] as String);
    if (json['autoMirror'] is bool) {
      _autoMirror = json['autoMirror'] as bool;
      await _prefs.setBool(_autoMirrorKey, _autoMirror);
    }
    onAddressesChanged?.call();
    notifyListeners();
  }

  // ------------------------------------------------------------ storage

  void _restore() {
    try {
      final String? o = _prefs.getString(_overridesKey);
      if (o != null) {
        _overrides = (jsonDecode(o) as Map<String, dynamic>)
            .map((String k, dynamic v) => MapEntry(k, v as String));
      }
    } catch (_) {
      _overrides = <String, String>{};
    }
    try {
      final String? c = _prefs.getString(_customKey);
      if (c != null) {
        _custom = (jsonDecode(c) as List<dynamic>)
            .map((dynamic e) =>
                CustomSourceDef.fromJson(e as Map<String, dynamic>))
            .toList();
      }
    } catch (_) {
      _custom = <CustomSourceDef>[];
    }
    try {
      final String? h = _prefs.getString(_healthKey);
      if (h != null) {
        _health = (jsonDecode(h) as Map<String, dynamic>).map(
          (String k, dynamic v) =>
              MapEntry(k, SourceHealth.fromJson(v as Map<String, dynamic>)),
        );
      }
    } catch (_) {
      _health = <String, SourceHealth>{};
    }
    try {
      final String? f = _prefs.getString(_feedCacheKey);
      if (f != null) {
        _feed = SourcesFeed.fromJson(jsonDecode(f) as Map<String, dynamic>);
        _feedOrigin = 'cached';
      }
    } catch (_) {
      _feed = SourcesFeed.empty();
    }
    _dismissed = (_prefs.getStringList(_dismissedKey) ?? <String>[]).toSet();
    _autoMirror = _prefs.getBool(_autoMirrorKey) ?? true;
  }

  Future<void> _loadBundledFeedIfEmpty() async {
    if (_feedOrigin != 'none') return;
    try {
      final String raw = await rootBundle.loadString('assets/sources_feed.json');
      _feed = SourcesFeed.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      _feedOrigin = 'bundled';
    } catch (_) {
      // No bundled feed — recommendations stay empty until a fetch.
    }
  }

  @visibleForTesting
  void setFeedForTest(SourcesFeed feed) {
    _feed = feed;
    _feedOrigin = 'test';
  }

  Future<void> _saveCustom() => _prefs.setString(
        _customKey,
        jsonEncode(_custom.map((CustomSourceDef d) => d.toJson()).toList()),
      );

  Future<void> _saveHealth() => _prefs.setString(
        _healthKey,
        jsonEncode(_health.map(
          (String k, SourceHealth v) => MapEntry(k, v.toJson()),
        )),
      );

  static String normalizeBase(String raw) {
    String s = raw.trim();
    if (s.isEmpty) return '';
    if (!s.startsWith('http://') && !s.startsWith('https://')) {
      s = 'https://$s';
    }
    return s.replaceAll(RegExp(r'/+$'), '');
  }
}

// ------------------------------------------------------------------ models

/// A built-in source the app ships scraping logic for.
class BuiltInSource {
  const BuiltInSource({
    required this.name,
    required this.defaultBase,
    required this.engine,
    this.editable = true,
  });

  final String name;
  final String defaultBase;

  /// Human description of the scraping engine (shown when editing).
  final String engine;

  /// False when the address cannot be moved (Miruro resolves through
  /// a fixed third-party API, not its own domain).
  final bool editable;
}

const Map<String, BuiltInSource> kBuiltInSources = <String, BuiltInSource>{
  'Miruro': BuiltInSource(
    name: 'Miruro',
    defaultBase: 'https://core.justanime.to',
    engine: 'justanime API + MegaPlay',
    editable: false,
  ),
  'AniKoto': BuiltInSource(
    name: 'AniKoto',
    defaultBase: 'https://anikoto.cz',
    engine: 'AniKoto (AnimeWave AJAX)',
  ),
  'AniSuge': BuiltInSource(
    name: 'AniSuge',
    defaultBase: 'https://anisuge.tv',
    engine: 'AniSuge (AnimeWave clone)',
  ),
  'AniKage': BuiltInSource(
    name: 'AniKage',
    defaultBase: 'https://anikage.cc',
    engine: 'AniKage (SvelteKit JSON API)',
  ),
  'Anime-Sama': BuiltInSource(
    name: 'Anime-Sama',
    defaultBase: 'https://anime-sama.to',
    engine: 'Anime-Sama (French)',
  ),
  'AnimeSalt': BuiltInSource(
    name: 'AnimeSalt',
    defaultBase: 'https://animesalt.cx',
    engine: 'AnimeSalt (WordPress, Hindi)',
  ),
};

/// The engines a custom source can use. Each one is real scraping
/// code in the app; a site works only if it runs that engine.
enum SourceKind {
  maccms('maccms', 'MacCMS resource API (苹果CMS)',
      'The JSON API most Chinese streaming / resource sites expose at '
          '…/api.php/provide/vod/. Returns m3u8 links; anime there usually '
          'has Chinese subtitles burned in.'),
  anisuge('anisuge', 'AniSuge-style site',
      'A clone of anisuge.tv (AnimeWave family: /filter search, '
          '/ajax/episode/list, MegaPlay embeds).'),
  anikoto('anikoto', 'AniKoto-style site',
      'A clone of anikoto.cz (#list-items search, /ajax/server, '
          'MegaPlay embeds).'),
  anikage('anikage', 'AniKage-style site',
      'A clone of anikage.cc (/api/media/anime/… JSON API).'),
  animesama('animesama', 'Anime-Sama mirror',
      'Another anime-sama domain (French VOSTFR / VF).'),
  jsonApi('json', 'JSON stream API',
      'Any API that returns a stream URL as JSON for an AniList id + '
          'episode — e.g. a self-hosted aniwatch / consumet instance, or '
          'your own scraper.');

  const SourceKind(this.id, this.label, this.help);
  final String id;
  final String label;
  final String help;

  static SourceKind? fromId(String? id) {
    for (final SourceKind k in SourceKind.values) {
      if (k.id == id) return k;
    }
    return null;
  }
}

/// A user-added (or feed-recommended) source.
class CustomSourceDef {
  const CustomSourceDef({
    required this.id,
    required this.name,
    required this.kind,
    required this.baseUrl,
    this.language = 'English',
    this.tagline = '',
    this.description = '',
    this.tags = const <String>[],
    this.options = const <String, String>{},
  });

  factory CustomSourceDef.fromJson(Map<String, dynamic> json) {
    final SourceKind kind =
        SourceKind.fromId(json['kind'] as String?) ?? SourceKind.jsonApi;
    final String name = (json['name'] as String? ?? '').trim();
    return CustomSourceDef(
      id: (json['id'] as String?)?.trim().isNotEmpty == true
          ? (json['id'] as String).trim()
          : 'custom-${name.toLowerCase().replaceAll(RegExp(r'\s+'), '-')}',
      name: name,
      kind: kind,
      baseUrl: SourceManager.normalizeBase(json['baseUrl'] as String? ?? ''),
      language: json['language'] as String? ?? 'English',
      tagline: json['tagline'] as String? ?? '',
      description: json['description'] as String? ?? '',
      tags: (json['tags'] as List<dynamic>? ?? <dynamic>[])
          .map((dynamic e) => '$e')
          .toList(),
      options: (json['options'] as Map<String, dynamic>? ??
              <String, dynamic>{})
          .map((String k, dynamic v) => MapEntry(k, '$v')),
    );
  }

  final String id;
  final String name;
  final SourceKind kind;

  /// Site root, or for MacCMS the API endpoint
  /// (…/api.php/provide/vod/). Unused by [SourceKind.jsonApi].
  final String baseUrl;

  /// Main language for the server picker's language filter.
  final String language;
  final String tagline;
  final String description;
  final List<String> tags;

  /// Engine options. jsonApi: `urlTemplate` (required), `streamPath`,
  /// `subtitlesPath`, `referer`. maccms: `preferFrom` (play-group
  /// name to prefer, e.g. `lzm3u8`).
  final Map<String, String> options;

  String get displayTagline {
    if (tagline.isNotEmpty) return tagline;
    return '$language • ${kind.label}';
  }

  String? validate() {
    if (name.trim().isEmpty) return 'Give the source a name.';
    if (name.length > 30) return 'Keep the name under 30 characters.';
    if (kind == SourceKind.jsonApi) {
      final String t = options['urlTemplate'] ?? '';
      final Uri? u = Uri.tryParse(t);
      if (t.isEmpty || u == null || !u.hasScheme || u.host.isEmpty) {
        return 'Enter the API URL template (https://…{anilistId}…{episode}).';
      }
      if (!t.contains('{episode}')) {
        return 'The URL template needs an {episode} placeholder.';
      }
      return null;
    }
    final Uri? u = Uri.tryParse(baseUrl);
    if (baseUrl.isEmpty || u == null || u.host.isEmpty) {
      return 'Enter the site address (https://…).';
    }
    return null;
  }

  CustomSourceDef copyWith({String? id, String? name, String? baseUrl}) {
    return CustomSourceDef(
      id: id ?? this.id,
      name: name ?? this.name,
      kind: kind,
      baseUrl: baseUrl ?? this.baseUrl,
      language: language,
      tagline: tagline,
      description: description,
      tags: tags,
      options: options,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'kind': kind.id,
        'baseUrl': baseUrl,
        'language': language,
        if (tagline.isNotEmpty) 'tagline': tagline,
        if (description.isNotEmpty) 'description': description,
        if (tags.isNotEmpty) 'tags': tags,
        if (options.isNotEmpty) 'options': options,
      };
}

/// The recommendations feed (sources-feed.json).
class SourcesFeed {
  const SourcesFeed({
    required this.version,
    required this.updatedAt,
    required this.builtins,
    required this.recommended,
    required this.retired,
  });

  factory SourcesFeed.fromJson(Map<String, dynamic> json) {
    final Map<String, FeedBuiltIn> builtins = <String, FeedBuiltIn>{};
    final dynamic b = json['builtins'];
    if (b is Map<String, dynamic>) {
      b.forEach((String k, dynamic v) {
        if (v is Map<String, dynamic>) builtins[k] = FeedBuiltIn.fromJson(v);
      });
    }
    return SourcesFeed(
      version: (json['version'] as num?)?.toInt() ?? 0,
      updatedAt: json['updated_at'] as String? ?? '',
      builtins: builtins,
      recommended: (json['recommended'] as List<dynamic>? ?? <dynamic>[])
          .whereType<Map<String, dynamic>>()
          .map(CustomSourceDef.fromJson)
          .where((CustomSourceDef d) => d.validate() == null)
          .toList(),
      retired: (json['retired'] as List<dynamic>? ?? <dynamic>[])
          .map((dynamic e) => '$e')
          .toList(),
    );
  }

  factory SourcesFeed.empty() => const SourcesFeed(
        version: 0,
        updatedAt: '',
        builtins: <String, FeedBuiltIn>{},
        recommended: <CustomSourceDef>[],
        retired: <String>[],
      );

  final int version;
  final String updatedAt;
  final Map<String, FeedBuiltIn> builtins;
  final List<CustomSourceDef> recommended;
  final List<String> retired;
}

class FeedBuiltIn {
  const FeedBuiltIn({required this.mirrors, this.note = ''});

  factory FeedBuiltIn.fromJson(Map<String, dynamic> json) => FeedBuiltIn(
        mirrors: (json['mirrors'] as List<dynamic>? ?? <dynamic>[])
            .map((dynamic e) => SourceManager.normalizeBase('$e'))
            .where((String s) => s.isNotEmpty)
            .toList(),
        note: json['note'] as String? ?? '',
      );

  final List<String> mirrors;
  final String note;
}

enum HealthState { unknown, online, protected, down }

class ProbeResult {
  const ProbeResult(
    this.state, {
    this.status,
    this.latencyMs,
    this.movedTo,
    this.note,
  });

  final HealthState state;
  final int? status;
  final int? latencyMs;
  final String? movedTo;
  final String? note;
}

class SourceHealth {
  const SourceHealth({
    this.state = HealthState.unknown,
    this.httpStatus,
    this.latencyMs,
    this.checkedAt = 0,
    this.lastOkAt = 0,
    this.lastFailAt = 0,
    this.failStreak = 0,
    this.lastError,
    this.movedTo,
    this.probeNote,
    this.workingMirror,
  });

  factory SourceHealth.fromJson(Map<String, dynamic> j) => SourceHealth(
        state: HealthState.values.firstWhere(
          (HealthState s) => s.name == j['state'],
          orElse: () => HealthState.unknown,
        ),
        httpStatus: (j['httpStatus'] as num?)?.toInt(),
        latencyMs: (j['latencyMs'] as num?)?.toInt(),
        checkedAt: (j['checkedAt'] as num?)?.toInt() ?? 0,
        lastOkAt: (j['lastOkAt'] as num?)?.toInt() ?? 0,
        lastFailAt: (j['lastFailAt'] as num?)?.toInt() ?? 0,
        failStreak: (j['failStreak'] as num?)?.toInt() ?? 0,
        lastError: j['lastError'] as String?,
        movedTo: j['movedTo'] as String?,
        probeNote: j['probeNote'] as String?,
        workingMirror: j['workingMirror'] as String?,
      );

  final HealthState state;
  final int? httpStatus;
  final int? latencyMs;
  final int checkedAt;
  final int lastOkAt;
  final int lastFailAt;
  final int failStreak;
  final String? lastError;
  final String? movedTo;
  final String? probeNote;
  final String? workingMirror;

  static const Object _keep = Object();

  SourceHealth copyWith({
    HealthState? state,
    int? httpStatus,
    int? latencyMs,
    int? checkedAt,
    int? lastOkAt,
    int? lastFailAt,
    int? failStreak,
    Object? lastError = _keep,
    Object? movedTo = _keep,
    Object? probeNote = _keep,
    Object? workingMirror = _keep,
  }) {
    return SourceHealth(
      state: state ?? this.state,
      httpStatus: httpStatus ?? this.httpStatus,
      latencyMs: latencyMs ?? this.latencyMs,
      checkedAt: checkedAt ?? this.checkedAt,
      lastOkAt: lastOkAt ?? this.lastOkAt,
      lastFailAt: lastFailAt ?? this.lastFailAt,
      failStreak: failStreak ?? this.failStreak,
      lastError: identical(lastError, _keep) ? this.lastError : lastError as String?,
      movedTo: identical(movedTo, _keep) ? this.movedTo : movedTo as String?,
      probeNote:
          identical(probeNote, _keep) ? this.probeNote : probeNote as String?,
      workingMirror: identical(workingMirror, _keep)
          ? this.workingMirror
          : workingMirror as String?,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'state': state.name,
        if (httpStatus != null) 'httpStatus': httpStatus,
        if (latencyMs != null) 'latencyMs': latencyMs,
        'checkedAt': checkedAt,
        'lastOkAt': lastOkAt,
        'lastFailAt': lastFailAt,
        'failStreak': failStreak,
        if (lastError != null) 'lastError': lastError,
        if (movedTo != null) 'movedTo': movedTo,
        if (probeNote != null) 'probeNote': probeNote,
        if (workingMirror != null) 'workingMirror': workingMirror,
      };
}

enum NoticeKind { moved, mirror, down, prefer, retired }

class SourceNotice {
  const SourceNotice({
    required this.id,
    required this.kind,
    required this.source,
    required this.title,
    required this.body,
    required this.actionLabel,
    this.value,
  });

  final String id;
  final NoticeKind kind;
  final String source;
  final String title;
  final String body;
  final String actionLabel;

  /// The new address for moved/mirror notices.
  final String? value;
}

/// URL helpers shared with the MacCMS resolver.
class MacCmsUrls {
  /// Append [query] to a MacCMS API base that may or may not already
  /// carry a query string or trailing slash.
  static String withQuery(String base, Map<String, String> query) {
    final Uri u = Uri.parse(base);
    final Map<String, String> merged = <String, String>{
      ...u.queryParameters,
      ...query,
    };
    String path = u.path;
    if (path.isEmpty) path = '/';
    return u.replace(path: path, queryParameters: merged).toString();
  }
}
