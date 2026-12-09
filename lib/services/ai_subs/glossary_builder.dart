/// "Get context" (2.6.0): build a show's glossary from AniList, then
/// let the on-device model (when there is one) fill what AniList
/// leaves out — the family / given split of all-kanji names (竈門炭治郎
/// → 竈門 | 炭治郎, so "Tanjiro" alone maps to 炭治郎) and a two-line
/// brief of the premise and tone.
library;

import 'package:anibee_ai_subs/anibee_ai_subs.dart';

import '../anilist_service.dart';
import 'ai_text.dart';
import 'glossary.dart';

class GlossaryBuildResult {
  const GlossaryBuildResult(this.glossary, this.usedModel, this.message);
  final AnimeGlossary? glossary;
  final bool usedModel;
  final String message;
}

Future<GlossaryBuildResult> buildGlossaryForAnime({
  required int anilistId,
  required AniListService anilist,
  required AnibeeAiSubs ai,
  GlossaryStore? store,
}) async {
  final GlossaryStore s = store ?? GlossaryStore();
  final Map<String, dynamic>? data = await anilist.queryGraphQL(
    kGlossaryQuery,
    <String, Object?>{'id': anilistId},
  );
  if (data == null || data['Media'] == null) {
    return const GlossaryBuildResult(
      null,
      false,
      'Couldn\'t reach AniList. Check the connection and try again.',
    );
  }
  final AnimeGlossary fresh = glossaryFromAnilist(anilistId, data);
  final AiCapabilities caps = await ai.capabilities('en');
  bool usedModel = false;
  if (caps.fmAvailable) {
    usedModel = await splitKanjiNames(fresh, ai) | usedModel;
    final String? brief = await _brief(fresh, ai);
    if (brief != null) {
      fresh.context = brief;
      usedModel = true;
    }
  }
  final AnimeGlossary merged = mergeGlossary(fresh, await s.load(anilistId));
  await s.save(merged);
  final int names = merged.entries.where((GlossaryEntry e) => e.kind == 'character').length;
  return GlossaryBuildResult(
    merged,
    usedModel,
    'Context ready: $names names${usedModel ? ', checked by Apple Intelligence' : ''}.',
  );
}

/// Ask the model to split all-kanji native names whose parts AniList
/// doesn't give. Only answers whose parts rebuild the name exactly
/// are kept. True when anything was filled.
Future<bool> splitKanjiNames(AnimeGlossary g, AnibeeAiSubs ai) async {
  final List<GlossaryEntry> todo = <GlossaryEntry>[
    for (final GlossaryEntry e in g.entries)
      if (e.kind == 'character' &&
          containsHan(e.native) &&
          splitNativeName(e.native).length == 1 &&
          e.aliases.length >= 2 &&
          e.nativeAliases.length >= 2 &&
          e.nativeAliases[0].isEmpty)
        e,
  ];
  if (todo.isEmpty) return false;
  bool any = false;
  for (int at = 0; at < todo.length; at += 15) {
    final List<GlossaryEntry> chunk = todo.skip(at).take(15).toList();
    try {
      final String answer = await ai.respond(
        instructions:
            'You are an expert on Japanese names. For each numbered person, '
            'split the Japanese name into family name and given name, '
            'copying the characters exactly. Reply with one line per '
            'person formatted as "number: family | given" and nothing else.',
        prompt: <String>[
          for (int i = 0; i < chunk.length; i++)
            '${i + 1}: ${chunk[i].native} (${chunk[i].source})',
        ].join('\n'),
        maxTokens: 40 * chunk.length + 40,
      );
      final List<String>? lines = parseNumberedLines(answer, chunk.length);
      if (lines == null) continue;
      for (int i = 0; i < chunk.length; i++) {
        final List<String> parts = lines[i].split(RegExp(r'[|｜]'));
        if (parts.length != 2) continue;
        final String family = parts[0].trim();
        final String given = parts[1].trim();
        if (family.isEmpty || given.isEmpty) continue;
        if ('$family$given' != chunk[i].native.replaceAll(RegExp(r'\s'), '')) {
          continue;
        }
        chunk[i].nativeAliases[0] = given;
        chunk[i].nativeAliases[1] = family;
        any = true;
      }
    } catch (_) {
      // Keep the AniList glossary as it is.
    }
  }
  return any;
}

Future<String?> _brief(AnimeGlossary g, AnibeeAiSubs ai) async {
  if (g.context.trim().length < 60) return null;
  try {
    final String answer = await ai.respond(
      instructions:
          'You write short briefs for anime subtitle translators. Plain '
          'text, no lists, no markdown, at most two sentences.',
      prompt:
          'Anime: ${g.title}\nSynopsis: ${g.context}\n\nDescribe the '
          'setting, who the main characters are and the tone, so a '
          'translator picks the right register.',
      maxTokens: 140,
    );
    final String t = answer.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (t.length < 30 || t.toLowerCase().startsWith('sorry')) return null;
    return t.length > 420 ? '${t.substring(0, 417)}…' : t;
  } catch (_) {
    return null;
  }
}
