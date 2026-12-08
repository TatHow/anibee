import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models.dart';
import '../services/source_manager.dart';
import '../settings_store.dart';
import '../theme.dart';

/// Sources (2.5.0): enable/disable, drag to reorder, star = preferred,
/// plus — when a [SourceManager] is given — health status per source,
/// tap-to-edit (move a built-in to a new domain, edit/delete custom
/// sources), "Add source", one-tap suggestions (moved / dead / mirror
/// online / preferred keeps failing / retired) and recommended
/// sources from the feed.
class SourcesScreen extends StatefulWidget {
  const SourcesScreen({super.key, required this.store, this.sources});

  final SettingsStore store;
  final SourceManager? sources;

  @override
  State<SourcesScreen> createState() => _SourcesScreenState();
}

/// Keep the store's source list in step with the manager's custom
/// sources: every custom source has a row (added enabled, at the
/// end); rows for custom sources that no longer exist are dropped.
Future<void> syncCustomSources(SettingsStore store, SourceManager m) async {
  final Set<String> builtIn = defaultSources().map((ProviderSource s) => s.name).toSet();
  final Set<String> custom =
      m.customSources.map((CustomSourceDef d) => d.name).toSet();
  final List<ProviderSource> next = store.sources
      .where((ProviderSource s) =>
          builtIn.contains(s.name) || custom.contains(s.name))
      .toList();
  for (final CustomSourceDef d in m.customSources) {
    final int at = next.indexWhere((ProviderSource s) => s.name == d.name);
    if (at < 0) {
      next.add(ProviderSource(
        name: d.name,
        tagline: d.displayTagline,
        enabled: true,
      ));
    } else if (next[at].tagline != d.displayTagline) {
      next[at] = ProviderSource(
        name: d.name,
        tagline: d.displayTagline,
        enabled: next[at].enabled,
        preferred: next[at].preferred,
      );
    }
  }
  final bool changed = next.length != store.sources.length ||
      List<int>.generate(next.length, (int i) => i).any(
        (int i) =>
            next[i].name != store.sources[i].name ||
            next[i].tagline != store.sources[i].tagline,
      );
  if (changed) await store.setSources(next);
  if (!next.any((ProviderSource s) => s.name == store.preferredServer)) {
    await store.setPreferredServer('Miruro');
  }
}

class _SourcesScreenState extends State<SourcesScreen> {
  SettingsStore get store => widget.store;
  SourceManager? get manager => widget.sources;

  @override
  void initState() {
    super.initState();
    final SourceManager? m = manager;
    if (m != null) {
      syncCustomSources(store, m);
      m.refreshFeed();
      // Auto health check when the last one is older than 6 h.
      final int newest = store.sources
          .map((ProviderSource s) => m.healthOf(s.name).checkedAt)
          .fold<int>(0, (int a, int b) => a > b ? a : b);
      if (DateTime.now().millisecondsSinceEpoch - newest >
          const Duration(hours: 6).inMilliseconds) {
        _checkAll();
      }
    }
  }

  Future<void> _checkAll() async {
    final SourceManager? m = manager;
    if (m == null) return;
    await m.checkAll(
      store.sources.where((ProviderSource s) => s.enabled).map((ProviderSource s) => s.name),
    );
  }

  Future<void> _refresh() async {
    final SourceManager? m = manager;
    if (m == null) return;
    await Future.wait(<Future<void>>[
      m.refreshFeed(force: true),
      _checkAll(),
    ]);
  }

  void _snack(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color secondaryText = isDark
        ? AppTheme.textSecondaryDark
        : AppTheme.textSecondaryLight;
    final SourceManager? m = manager;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Sources'),
        actions: <Widget>[
          if (m != null)
            ListenableBuilder(
              listenable: m,
              builder: (BuildContext context, Widget? _) => m.checking
                  ? const Padding(
                      padding: EdgeInsets.all(16),
                      child: SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  : IconButton(
                      tooltip: 'Check all sources',
                      icon: const Icon(Icons.monitor_heart_outlined),
                      onPressed: _refresh,
                    ),
            ),
        ],
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge(<Listenable?>[store, m]),
        builder: (BuildContext context, Widget? _) {
          final List<ProviderSource> sources = store.sources;
          return RefreshIndicator(
            onRefresh: _refresh,
            child: ReorderableListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
              header: _header(sources, secondaryText, isDark),
              footer: _footer(secondaryText, isDark),
              itemCount: sources.length,
              onReorderItem: (int oldIndex, int newIndex) async {
                final List<ProviderSource> next =
                    List<ProviderSource>.of(sources);
                final ProviderSource moved = next.removeAt(oldIndex);
                next.insert(newIndex, moved);
                await store.setSources(next);
              },
              itemBuilder: (BuildContext context, int index) =>
                  _tile(sources, index, secondaryText, isDark),
            ),
          );
        },
      ),
    );
  }

  // ------------------------------------------------------------ header

  Widget _header(
    List<ProviderSource> sources,
    Color secondaryText,
    bool isDark,
  ) {
    final SourceManager? m = manager;
    final List<SourceNotice> notices = m == null
        ? const <SourceNotice>[]
        : m.notices(
            sourceNames: sources.map((ProviderSource s) => s.name).toList(),
            enabled: sources
                .where((ProviderSource s) => s.enabled)
                .map((ProviderSource s) => s.name)
                .toSet(),
            preferred: store.preferredServer,
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(0, 8, 0, 16),
          child: Text(
            m == null
                ? 'Choose which providers to use'
                : 'Choose which providers to use. Tap one to change its '
                    'address; drag to reorder.',
            style: TextStyle(color: secondaryText, fontSize: 14),
          ),
        ),
        for (final SourceNotice n in notices) _noticeCard(n, isDark),
      ],
    );
  }

  Widget _noticeCard(SourceNotice n, bool isDark) {
    final Color accent = Theme.of(context).colorScheme.primary;
    final Color tone = switch (n.kind) {
      NoticeKind.down || NoticeKind.retired => const Color(0xFFFF6B6B),
      NoticeKind.prefer => const Color(0xFFFFC531),
      _ => accent,
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
      decoration: BoxDecoration(
        color: tone.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: tone.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            n.title,
            style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14),
          ),
          const SizedBox(height: 4),
          Text(n.body, style: const TextStyle(fontSize: 13)),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: <Widget>[
              TextButton(
                onPressed: () => manager?.dismiss(n.id),
                child: const Text('Not now'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: tone),
                onPressed: () => _applyNotice(n),
                child: Text(n.actionLabel),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _applyNotice(SourceNotice n) async {
    final SourceManager m = manager!;
    switch (n.kind) {
      case NoticeKind.moved:
      case NoticeKind.mirror:
        await _setAddress(n.source, n.value!);
        await m.checkOne(n.source);
        _snack('${n.source} now uses ${Uri.parse(n.value!).host}.');
      case NoticeKind.down:
      case NoticeKind.retired:
        await _setEnabled(n.source, false);
        _snack('${n.source} disabled.');
      case NoticeKind.prefer:
        await store.setPreferredServer(n.source);
        _snack('${n.source} is now your preferred server.');
    }
    await m.dismiss(n.id);
  }

  Future<void> _setAddress(String name, String url) async {
    final SourceManager m = manager!;
    final CustomSourceDef? custom = m.customByName(name);
    if (custom != null) {
      await m.upsertCustom(custom.copyWith(baseUrl: url));
    } else {
      await m.setOverride(name, url);
    }
  }

  Future<void> _setEnabled(String name, bool enabled) async {
    final List<ProviderSource> next = store.sources
        .map((ProviderSource s) =>
            s.name == name ? s.copyWith(enabled: enabled) : s)
        .toList();
    await store.setSources(next);
  }

  // ------------------------------------------------------------ tiles

  Widget _tile(
    List<ProviderSource> sources,
    int index,
    Color secondaryText,
    bool isDark,
  ) {
    final ProviderSource source = sources[index];
    final Color accent = Theme.of(context).colorScheme.primary;
    final SourceManager? m = manager;
    final SourceHealth? h = m?.healthOf(source.name);
    final bool custom = m?.isCustom(source.name) ?? false;
    final String? status = h == null ? null : _statusLine(h);
    return _Card(
      key: ValueKey<String>(source.name),
      color: isDark ? AppTheme.cardDark : AppTheme.cardLight,
      child: ListTile(
        onTap: m == null ? null : () => _openEditor(source.name),
        leading: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ReorderableDragStartListener(
              index: index,
              child: const Icon(Icons.drag_handle_rounded),
            ),
            const SizedBox(width: 8),
            Stack(
              clipBehavior: Clip.none,
              children: <Widget>[
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    source.name.characters.first,
                    style: TextStyle(
                      color: accent,
                      fontWeight: FontWeight.w900,
                      fontSize: 14,
                    ),
                  ),
                ),
                if (h != null)
                  Positioned(
                    right: -3,
                    bottom: -3,
                    child: Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        color: _healthColor(h),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: isDark ? AppTheme.cardDark : AppTheme.cardLight,
                          width: 2,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
        title: Row(
          children: <Widget>[
            Flexible(
              child: Text(
                source.name,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
              ),
            ),
            if (custom) ...<Widget>[
              const SizedBox(width: 6),
              _pill('Custom', accent),
            ],
            if (source.preferred) ...<Widget>[
              const SizedBox(width: 6),
              const Icon(Icons.star_rounded, color: Color(0xFFFFC531), size: 16),
            ],
          ],
        ),
        subtitle: Text(
          status == null ? source.tagline : '${source.tagline}\n$status',
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
        ),
        isThreeLine: status != null,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            IconButton(
              icon: Icon(
                source.preferred ? Icons.star_rounded : Icons.star_border_rounded,
                color: source.preferred ? const Color(0xFFFFC531) : secondaryText,
              ),
              onPressed: () => store.setPreferredServer(source.name),
            ),
            Switch(
              value: source.enabled,
              onChanged: (bool value) => _setEnabled(source.name, value),
            ),
          ],
        ),
      ),
    );
  }

  Widget _pill(String text, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.18),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          text,
          style: TextStyle(color: color, fontSize: 10, fontWeight: FontWeight.w800),
        ),
      );

  static Color _healthColor(SourceHealth h) {
    if (h.failStreak >= 3) return const Color(0xFFFF9F0A);
    return switch (h.state) {
      HealthState.online => AppTheme.success,
      HealthState.protected => const Color(0xFFFFC531),
      HealthState.down => const Color(0xFFFF453A),
      HealthState.unknown => h.lastOkAt > 0 ? AppTheme.success : Colors.grey,
    };
  }

  static String _ago(int ms) {
    final Duration d = DateTime.now()
        .difference(DateTime.fromMillisecondsSinceEpoch(ms));
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes}m ago';
    if (d.inDays < 1) return '${d.inHours}h ago';
    return '${d.inDays}d ago';
  }

  static String? _statusLine(SourceHealth h) {
    final List<String> parts = <String>[];
    switch (h.state) {
      case HealthState.online:
        parts.add(h.latencyMs == null ? 'Online' : 'Online · ${h.latencyMs} ms');
      case HealthState.protected:
        parts.add('Online (Cloudflare)');
      case HealthState.down:
        parts.add('Down${h.probeNote == null ? '' : ': ${h.probeNote}'}');
      case HealthState.unknown:
        break;
    }
    if (h.failStreak >= 2) {
      parts.add('failed ${h.failStreak}× in a row');
    } else if (h.lastOkAt > 0) {
      parts.add('played ${_ago(h.lastOkAt)}');
    }
    return parts.isEmpty ? null : parts.join(' · ');
  }

  // ------------------------------------------------------------ footer

  Widget _footer(Color secondaryText, bool isDark) {
    final SourceManager? m = manager;
    if (m == null) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Center(
          child: Text(
            'Drag to reorder priority',
            style: TextStyle(color: secondaryText, fontSize: 12),
          ),
        ),
      );
    }
    final List<CustomSourceDef> recs = m.pendingRecommendations;
    final Color card = isDark ? AppTheme.cardDark : AppTheme.cardLight;
    return Column(
      key: const ValueKey<String>('sources-footer'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const SizedBox(height: 4),
        OutlinedButton.icon(
          onPressed: () => _openEditor(null),
          icon: const Icon(Icons.add_rounded),
          label: const Text('Add source'),
        ),
        const SizedBox(height: 24),
        Row(
          children: <Widget>[
            const Text(
              'RECOMMENDED',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.5,
              ),
            ),
            const Spacer(),
            if (m.fetchingFeed)
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (recs.isEmpty)
          Text(
            'Nothing new right now. New sources appear here when the '
            'feed recommends them.',
            style: TextStyle(color: secondaryText, fontSize: 13),
          ),
        for (final CustomSourceDef r in recs)
          _Card(
            color: card,
            child: ListTile(
              title: Row(
                children: <Widget>[
                  Flexible(
                    child: Text(
                      r.name,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (m.isNewRecommendation(r)) ...<Widget>[
                    const SizedBox(width: 6),
                    _pill('NEW', Theme.of(context).colorScheme.primary),
                  ],
                ],
              ),
              subtitle: Text(
                <String>[
                  r.displayTagline,
                  if (r.description.isNotEmpty) r.description,
                  if (r.tags.isNotEmpty) r.tags.join(' · '),
                ].join('\n'),
              ),
              isThreeLine: r.description.isNotEmpty || r.tags.isNotEmpty,
              trailing: FilledButton(
                onPressed: () => _addRecommended(r),
                child: const Text('Add'),
              ),
            ),
          ),
        const SizedBox(height: 16),
        Text(
          'RECOMMENDATIONS FEED',
          style: TextStyle(
            color: secondaryText,
            fontSize: 12,
            fontWeight: FontWeight.w800,
            letterSpacing: 0.5,
          ),
        ),
        const SizedBox(height: 6),
        _Card(
          color: card,
          child: Column(
            children: <Widget>[
              ListTile(
                title: const Text('Feed address'),
                subtitle: Text(
                  '${m.feedUrl}\n${_feedStatus(m)}',
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                isThreeLine: true,
                trailing: const Icon(Icons.edit_outlined),
                onTap: _editFeedUrl,
              ),
              SwitchListTile(
                title: const Text('Follow domain changes'),
                subtitle: const Text(
                  'Use new addresses from the feed for built-in sources '
                  '(your manual addresses always win).',
                ),
                value: m.autoApplyMirrors,
                onChanged: m.setAutoApplyMirrors,
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Text(
          'Each source needs scraping code in the app. A custom source '
          'works when the site runs an engine AniBee knows: a MacCMS '
          'resource API (most Chinese sites), a clone of AniSuge, AniKoto, '
          'AniKage or Anime-Sama, or a JSON API that returns a stream URL.',
          style: TextStyle(color: secondaryText, fontSize: 12),
        ),
      ],
    );
  }

  String _feedStatus(SourceManager m) {
    if (m.feedError != null) {
      return '${m.feedError} Using the ${m.feedOrigin} copy.';
    }
    final DateTime? at = m.feedFetchedAt;
    final String when = at == null ? 'never fetched' : 'updated ${_ago(at.millisecondsSinceEpoch)}';
    return 'v${m.feed.version} · ${m.feedOrigin} · $when';
  }

  Future<void> _addRecommended(CustomSourceDef r) async {
    final SourceManager m = manager!;
    final String? err = await m.upsertCustom(r);
    if (err != null) {
      _snack(err);
      return;
    }
    await syncCustomSources(store, m);
    await m.checkOne(r.name);
    _snack('${r.name} added. Pick it in the server list to try it.');
  }

  Future<void> _editFeedUrl() async {
    final SourceManager m = manager!;
    final TextEditingController c = TextEditingController(text: m.feedUrl);
    final String? next = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('Feed address'),
        content: TextField(
          controller: c,
          keyboardType: TextInputType.url,
          autocorrect: false,
          decoration: const InputDecoration(hintText: 'https://…/sources-feed.json'),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context, ''),
            child: const Text('Reset'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, c.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (next == null) return;
    await m.setFeedUrl(next);
    await m.refreshFeed(force: true);
  }

  @override
  void dispose() {
    manager?.markRecommendationsSeen();
    super.dispose();
  }

  // ------------------------------------------------------------ editor

  Future<void> _openEditor(String? name) async {
    final SourceManager m = manager!;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      sheetAnimationStyle: AppMotion.sheetStyle,
      builder: (BuildContext context) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(context).viewInsets.bottom,
        ),
        child: name != null && kBuiltInSources.containsKey(name)
            ? _BuiltInEditor(manager: m, name: name)
            : _CustomEditor(
                manager: m,
                store: store,
                existing: name == null ? null : m.customByName(name),
              ),
      ),
    );
  }
}

// -------------------------------------------------------------- editors

class _BuiltInEditor extends StatefulWidget {
  const _BuiltInEditor({required this.manager, required this.name});

  final SourceManager manager;
  final String name;

  @override
  State<_BuiltInEditor> createState() => _BuiltInEditorState();
}

class _BuiltInEditorState extends State<_BuiltInEditor> {
  late final TextEditingController _url;

  @override
  void initState() {
    super.initState();
    _url = TextEditingController(
      text: widget.manager.overrides[widget.name] ?? '',
    );
  }

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final SourceManager m = widget.manager;
    final BuiltInSource b = kBuiltInSources[widget.name]!;
    final List<String> mirrors =
        m.feed.builtins[widget.name]?.mirrors ?? const <String>[];
    return ListenableBuilder(
      listenable: m,
      builder: (BuildContext context, Widget? _) {
        final SourceHealth h = m.healthOf(widget.name);
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  widget.name,
                  style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 4),
                Text('Engine: ${b.engine}'),
                const SizedBox(height: 12),
                Text(
                  b.editable
                      ? 'Using ${m.effectiveBase(widget.name)} '
                          '(${m.baseOrigin(widget.name)})'
                      : 'Resolves through ${b.defaultBase}; its address '
                          'cannot be changed.',
                ),
                if (_SourcesScreenState._statusLine(h) != null) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(_SourcesScreenState._statusLine(h)!),
                ],
                if (h.lastError != null && h.failStreak > 0) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(
                    'Last error: ${h.lastError}',
                    style: const TextStyle(fontSize: 12),
                  ),
                ],
                if (b.editable) ...<Widget>[
                  const SizedBox(height: 16),
                  TextField(
                    controller: _url,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: 'Custom address',
                      hintText: b.defaultBase,
                      helperText: 'Leave empty to use the feed / default address.',
                    ),
                  ),
                  if (mirrors.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 12),
                    const Text('Known mirrors (from the feed):'),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: <Widget>[
                        for (final String mirror in mirrors)
                          ActionChip(
                            label: Text(Uri.parse(mirror).host),
                            onPressed: () => _url.text = mirror,
                          ),
                      ],
                    ),
                  ],
                ],
                const SizedBox(height: 16),
                Row(
                  children: <Widget>[
                    TextButton.icon(
                      onPressed: m.checking ? null : () => m.checkOne(widget.name),
                      icon: const Icon(Icons.monitor_heart_outlined),
                      label: const Text('Check now'),
                    ),
                    const Spacer(),
                    if (b.editable)
                      FilledButton(
                        onPressed: () async {
                          await m.setOverride(widget.name, _url.text);
                          await m.checkOne(widget.name);
                          if (context.mounted) Navigator.pop(context);
                        },
                        child: const Text('Save'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _CustomEditor extends StatefulWidget {
  const _CustomEditor({
    required this.manager,
    required this.store,
    this.existing,
  });

  final SourceManager manager;
  final SettingsStore store;
  final CustomSourceDef? existing;

  @override
  State<_CustomEditor> createState() => _CustomEditorState();
}

class _CustomEditorState extends State<_CustomEditor> {
  static const List<String> _languages = <String>[
    'Chinese',
    'English',
    'Japanese',
    'French',
    'Hindi',
    'Spanish',
    'Portuguese',
    'Arabic',
    'Other',
  ];

  late final TextEditingController _name;
  late final TextEditingController _url;
  late final TextEditingController _template;
  late final TextEditingController _streamPath;
  late final TextEditingController _subsPath;
  late final TextEditingController _referer;
  late SourceKind _kind;
  late String _language;
  String? _error;
  String? _testResult;
  bool _testing = false;

  @override
  void initState() {
    super.initState();
    final CustomSourceDef? e = widget.existing;
    _name = TextEditingController(text: e?.name ?? '');
    _url = TextEditingController(text: e?.baseUrl ?? '');
    _template = TextEditingController(text: e?.options['urlTemplate'] ?? '');
    _streamPath = TextEditingController(text: e?.options['streamPath'] ?? '');
    _subsPath = TextEditingController(text: e?.options['subtitlesPath'] ?? '');
    _referer = TextEditingController(text: e?.options['referer'] ?? '');
    _kind = e?.kind ?? SourceKind.maccms;
    _language = e?.language ?? (_kind == SourceKind.maccms ? 'Chinese' : 'English');
    if (!_languages.contains(_language)) _language = 'Other';
  }

  @override
  void dispose() {
    for (final TextEditingController c in <TextEditingController>[
      _name, _url, _template, _streamPath, _subsPath, _referer,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  CustomSourceDef _build() {
    final CustomSourceDef? e = widget.existing;
    final String name = _name.text.trim();
    return CustomSourceDef(
      id: e?.id ??
          'custom-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}',
      name: name,
      kind: _kind,
      baseUrl: SourceManager.normalizeBase(_url.text),
      language: _language,
      tagline: e != null && e.kind == _kind && e.language == _language
          ? e.tagline
          : '',
      description: e?.description ?? '',
      tags: e?.tags ?? const <String>[],
      options: <String, String>{
        if (_kind == SourceKind.jsonApi) ...<String, String>{
          'urlTemplate': _template.text.trim(),
          if (_streamPath.text.trim().isNotEmpty) 'streamPath': _streamPath.text.trim(),
          if (_subsPath.text.trim().isNotEmpty) 'subtitlesPath': _subsPath.text.trim(),
          if (_referer.text.trim().isNotEmpty) 'referer': _referer.text.trim(),
        },
        if (_kind == SourceKind.maccms &&
            (e?.options['preferFrom'] ?? '').isNotEmpty)
          'preferFrom': e!.options['preferFrom']!,
      },
    );
  }

  Future<void> _save() async {
    final CustomSourceDef def = _build();
    final String? oldName = widget.existing?.name;
    final String? err = await widget.manager.upsertCustom(def);
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    // A rename keeps the row's place, switch and star.
    if (oldName != null && oldName != def.name) {
      final List<ProviderSource> next = widget.store.sources
          .map((ProviderSource s) => s.name == oldName
              ? ProviderSource(
                  name: def.name,
                  tagline: def.displayTagline,
                  enabled: s.enabled,
                  preferred: s.preferred,
                )
              : s)
          .toList();
      await widget.store.setSources(next);
      if (widget.store.preferredServer == oldName) {
        await widget.store.setPreferredServer(def.name);
      }
    }
    await syncCustomSources(widget.store, widget.manager);
    await widget.manager.checkOne(def.name);
    if (mounted) Navigator.pop(context);
  }

  Future<void> _test() async {
    final CustomSourceDef def = _build();
    final String? err = def.validate();
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    setState(() {
      _testing = true;
      _error = null;
      _testResult = null;
    });
    Uri? target;
    if (def.kind == SourceKind.maccms) {
      target = Uri.tryParse(MacCmsUrls.withQuery(def.baseUrl, <String, String>{
        'ac': 'list',
        'pg': '1',
      }));
    } else if (def.kind == SourceKind.jsonApi) {
      final Uri? u = Uri.tryParse(def.options['urlTemplate'] ?? '');
      if (u != null) target = Uri(scheme: u.scheme, host: u.host, path: '/');
    } else {
      target = Uri.tryParse('${def.baseUrl}/');
    }
    final ProbeResult r = target == null
        ? const ProbeResult(HealthState.down, note: 'Invalid address.')
        : await widget.manager.probe(
            target,
            expectJson: def.kind == SourceKind.maccms,
          );
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = switch (r.state) {
        HealthState.online => 'Reachable'
            '${r.latencyMs == null ? '' : ' (${r.latencyMs} ms)'}'
            '${def.kind == SourceKind.maccms ? ', MacCMS API answered.' : '.'}',
        HealthState.protected => 'Reachable behind Cloudflare.',
        HealthState.down => 'Not working: ${r.note ?? 'no answer'}',
        HealthState.unknown => 'Unknown.',
      };
      if (r.movedTo != null) {
        _testResult = '$_testResult Redirects to ${r.movedTo}.';
      }
    });
  }

  Future<void> _paste() async {
    final ClipboardData? data = await Clipboard.getData(Clipboard.kTextPlain);
    final String text = data?.text?.trim() ?? '';
    try {
      final dynamic j = jsonDecode(text);
      if (j is! Map<String, dynamic>) throw const FormatException();
      final CustomSourceDef d = CustomSourceDef.fromJson(j);
      setState(() {
        _name.text = d.name;
        _url.text = d.baseUrl;
        _kind = d.kind;
        _language = _languages.contains(d.language) ? d.language : 'Other';
        _template.text = d.options['urlTemplate'] ?? '';
        _streamPath.text = d.options['streamPath'] ?? '';
        _subsPath.text = d.options['subtitlesPath'] ?? '';
        _referer.text = d.options['referer'] ?? '';
        _error = null;
      });
    } catch (_) {
      setState(() => _error = 'The clipboard does not hold a source definition (JSON).');
    }
  }

  @override
  Widget build(BuildContext context) {
    final CustomSourceDef? e = widget.existing;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    e == null ? 'Add source' : 'Edit ${e.name}',
                    style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
                  ),
                ),
                if (e == null)
                  TextButton.icon(
                    onPressed: _paste,
                    icon: const Icon(Icons.content_paste_rounded, size: 18),
                    label: const Text('Paste JSON'),
                  )
                else
                  TextButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(
                        text: const JsonEncoder.withIndent('  ').convert(e.toJson()),
                      ));
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Source copied as JSON.')),
                      );
                    },
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: const Text('Copy JSON'),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _name,
              decoration: const InputDecoration(labelText: 'Name'),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<SourceKind>(
              initialValue: _kind,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Engine'),
              items: <DropdownMenuItem<SourceKind>>[
                for (final SourceKind k in SourceKind.values)
                  DropdownMenuItem<SourceKind>(value: k, child: Text(k.label)),
              ],
              onChanged: (SourceKind? k) => setState(() {
                _kind = k ?? _kind;
                if (_kind == SourceKind.maccms && e == null) _language = 'Chinese';
              }),
            ),
            const SizedBox(height: 6),
            Text(_kind.help, style: const TextStyle(fontSize: 12)),
            const SizedBox(height: 12),
            if (_kind != SourceKind.jsonApi)
              TextField(
                controller: _url,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: _kind == SourceKind.maccms ? 'API address' : 'Site address',
                  hintText: _kind == SourceKind.maccms
                      ? 'https://example.com/api.php/provide/vod/'
                      : 'https://example.com',
                ),
              )
            else ...<Widget>[
              TextField(
                controller: _template,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'URL template',
                  hintText: 'https://api.example.com/watch/{anilistId}/{episode}?type={type}',
                ),
              ),
              TextField(
                controller: _streamPath,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'Stream URL path in the JSON',
                  hintText: 'url  (e.g. sources.0.url)',
                ),
              ),
              TextField(
                controller: _subsPath,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'Subtitles path (optional)',
                  hintText: 'subtitles',
                ),
              ),
              TextField(
                controller: _referer,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: const InputDecoration(labelText: 'Referer (optional)'),
              ),
            ],
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              initialValue: _language,
              decoration: const InputDecoration(labelText: 'Language'),
              items: <DropdownMenuItem<String>>[
                for (final String l in _languages)
                  DropdownMenuItem<String>(value: l, child: Text(l)),
              ],
              onChanged: (String? l) => setState(() => _language = l ?? _language),
            ),
            if (_error != null) ...<Widget>[
              const SizedBox(height: 12),
              Text(_error!, style: const TextStyle(color: Color(0xFFFF453A))),
            ],
            if (_testResult != null) ...<Widget>[
              const SizedBox(height: 12),
              Text(_testResult!),
            ],
            const SizedBox(height: 16),
            Row(
              children: <Widget>[
                if (e != null)
                  TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: const Color(0xFFFF453A),
                    ),
                    onPressed: () async {
                      await widget.manager.removeCustom(e.id);
                      await syncCustomSources(widget.store, widget.manager);
                      if (context.mounted) Navigator.pop(context);
                    },
                    child: const Text('Delete'),
                  ),
                const Spacer(),
                TextButton(
                  onPressed: _testing ? null : _test,
                  child: _testing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Test'),
                ),
                const SizedBox(width: 8),
                FilledButton(onPressed: _save, child: const Text('Save')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Rounded card that ListTile ink can paint on.
class _Card extends StatelessWidget {
  const _Card({super.key, required this.color, required this.child});

  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: color,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: child,
      ),
    );
  }
}
