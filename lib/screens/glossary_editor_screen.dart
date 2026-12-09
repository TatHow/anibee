import 'package:flutter/material.dart';

import '../services/ai_subs/ai_languages.dart';
import '../services/ai_subs/glossary.dart';

/// Edit a show's AI translation glossary (2.6.0). Each row is a
/// name or term from the subtitles and how the translation writes
/// it; editing a row pins it. Pops with true when anything changed.
class GlossaryEditorScreen extends StatefulWidget {
  const GlossaryEditorScreen({
    super.key,
    required this.glossary,
    required this.target,
    required this.store,
  });

  final AnimeGlossary glossary;
  final String target;
  final GlossaryStore store;

  @override
  State<GlossaryEditorScreen> createState() => _GlossaryEditorScreenState();
}

class _GlossaryEditorScreenState extends State<GlossaryEditorScreen> {
  late final TextEditingController _context = TextEditingController(
    text: widget.glossary.context,
  );
  final Map<GlossaryEntry, TextEditingController> _outs =
      <GlossaryEntry, TextEditingController>{};
  bool _changed = false;

  AnimeGlossary get g => widget.glossary;

  TextEditingController _out(GlossaryEntry e) => _outs.putIfAbsent(
    e,
    () => TextEditingController(text: e.outputFor(widget.target)),
  );

  @override
  void dispose() {
    _context.dispose();
    for (final TextEditingController c in _outs.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    if (_context.text.trim() != g.context.trim()) {
      g.context = _context.text.trim();
      _changed = true;
    }
    for (final MapEntry<GlossaryEntry, TextEditingController> m
        in _outs.entries) {
      final GlossaryEntry e = m.key;
      final String typed = m.value.text.trim();
      final String? before = e.custom;
      e.custom = null;
      final String auto = e.outputFor(widget.target);
      e.custom = typed.isEmpty || typed == auto ? null : typed;
      if (e.custom != before) _changed = true;
    }
    if (_changed) await widget.store.save(g);
  }

  Future<void> _addTerm() async {
    final TextEditingController src = TextEditingController();
    final TextEditingController out = TextEditingController();
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('Add a term'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: src,
              decoration: const InputDecoration(
                labelText: 'As it appears in the subtitles',
                hintText: 'Haki',
              ),
            ),
            TextField(
              controller: out,
              decoration: InputDecoration(
                labelText: 'In ${aiLanguageName(widget.target)}',
                hintText: '霸气',
              ),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Add'),
          ),
        ],
      ),
    );
    if (ok == true && src.text.trim().isNotEmpty) {
      setState(() {
        g.entries.insert(
          0,
          GlossaryEntry(
            source: src.text.trim(),
            kind: 'term',
            custom: out.text.trim().isEmpty ? src.text.trim() : out.text.trim(),
          ),
        );
        _changed = true;
      });
    }
    src.dispose();
    out.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<bool>(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, bool? _) async {
        if (didPop) return;
        await _save();
        if (context.mounted) Navigator.of(context).pop(_changed);
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text('Glossary · ${g.title}'),
          actions: <Widget>[
            IconButton(
              tooltip: 'Add a term',
              icon: const Icon(Icons.add_rounded),
              onPressed: _addTerm,
            ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: <Widget>[
            Text(
              'How names and terms are written in '
              '${aiLanguageName(widget.target)}. Kanji names stay in '
              'kanji and names that read better in English stay English. '
              'Change any row to pin your own.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _context,
              maxLines: 4,
              minLines: 2,
              decoration: const InputDecoration(
                labelText: 'About the show (given to the translator)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            for (final GlossaryEntry e in g.entries)
              Dismissible(
                key: ObjectKey(e),
                direction: DismissDirection.endToStart,
                background: Container(
                  alignment: Alignment.centerRight,
                  color: Colors.red.withValues(alpha: 0.6),
                  padding: const EdgeInsets.only(right: 16),
                  child: const Icon(Icons.delete_rounded),
                ),
                onDismissed: (_) => setState(() {
                  g.entries.remove(e);
                  _outs.remove(e)?.dispose();
                  _changed = true;
                }),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(e.source),
                            Text(
                              <String>[
                                if (e.native.isNotEmpty) e.native,
                                e.kind == 'title'
                                    ? 'title'
                                    : e.kind == 'term'
                                    ? 'term'
                                    : (e.main ? 'main character' : 'character'),
                                if (e.custom != null) 'pinned',
                              ].join(' · '),
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _out(e),
                          decoration: const InputDecoration(isDense: true),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
