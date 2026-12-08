import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models.dart';
import 'anilist_service.dart';
import 'miruro_resolver.dart';

/// Generic JSON stream API (2.5.0) — the escape hatch for a source
/// the app has no scraper for: point it at any HTTP API that returns
/// a stream URL as JSON (a self-hosted aniwatch / consumet instance,
/// a Cloudflare Worker you wrote for a site, …).
///
/// `urlTemplate` placeholders: `{anilistId}`, `{malId}`, `{episode}`,
/// `{subDub}` (Sub/Dub), `{type}` (sub/dub), `{title}`.
/// `streamPath` (default `url`) and `subtitlesPath` are dot paths
/// into the response; numeric parts index lists (`sources.0.url`).
/// A subtitles entry may be a string or `{url|file, label|lang}`.
/// `referer` (optional) is sent to the API and to the player.
class JsonApiResolver {
  JsonApiResolver({
    required this.name,
    required this.urlTemplate,
    this.streamPath = 'url',
    this.subtitlesPath,
    this.referer,
    http.Client? client,
    AniListService? anilist,
  })  : _client = client ?? http.Client(),
        _anilist = anilist ?? AniListService(client: client);

  final String name;
  final String urlTemplate;
  final String streamPath;
  final String? subtitlesPath;
  final String? referer;
  final http.Client _client;
  final AniListService _anilist;

  String? lastError;

  Future<ResolvedStream?> resolve({
    required Anime anime,
    required int episodeNumber,
    required String subDub,
  }) async {
    lastError = null;
    try {
      int? anilistId = anime.anilistId;
      if (anilistId == null && urlTemplate.contains('{anilistId}')) {
        anilistId = (await _anilist.resolveIdDetailed(anime.title)).id;
        if (anilistId == null) {
          lastError = '$name needs an AniList id for "${anime.title}".';
          return null;
        }
      }
      final String url = buildUrl(
        urlTemplate,
        anilistId: anilistId,
        malId: anime.malId,
        episode: episodeNumber,
        subDub: subDub,
        title: anime.title,
      );
      final Map<String, String> headers = <String, String>{
        'User-Agent': 'AniBee',
        'Accept': 'application/json',
        if (referer != null && referer!.isNotEmpty) 'Referer': referer!,
      };
      final http.Response resp = await _client
          .get(Uri.parse(url), headers: headers)
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        lastError = '$name returned HTTP ${resp.statusCode}.';
        return null;
      }
      final dynamic json =
          jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
      final dynamic stream = readPath(json, streamPath);
      if (stream is! String || !stream.startsWith('http')) {
        lastError = '$name: no stream URL at "$streamPath".';
        return null;
      }
      return ResolvedStream(
        url: stream,
        label: '$name $subDub',
        source: name,
        headers: <String, String>{
          if (referer != null && referer!.isNotEmpty) 'Referer': referer!,
        },
        subtitles: subtitlesPath == null
            ? const <SubtitleInfo>[]
            : parseSubtitles(readPath(json, subtitlesPath!)),
      );
    } catch (e) {
      lastError = '$name failed: $e';
      return null;
    }
  }

  static String buildUrl(
    String template, {
    int? anilistId,
    int? malId,
    required int episode,
    required String subDub,
    required String title,
  }) {
    return template
        .replaceAll('{anilistId}', '${anilistId ?? ''}')
        .replaceAll('{malId}', '${malId ?? ''}')
        .replaceAll('{episode}', '$episode')
        .replaceAll('{subDub}', subDub)
        .replaceAll('{type}', subDub.toLowerCase())
        .replaceAll('{title}', Uri.encodeComponent(title));
  }

  /// Walk a dot path (`a.b.0.c`) through maps and lists.
  static dynamic readPath(dynamic json, String path) {
    dynamic cur = json;
    for (final String part in path.split('.')) {
      if (part.isEmpty) continue;
      final int? idx = int.tryParse(part);
      if (idx != null && cur is List) {
        if (idx < 0 || idx >= cur.length) return null;
        cur = cur[idx];
      } else if (cur is Map) {
        cur = cur[part];
      } else {
        return null;
      }
    }
    return cur;
  }

  static List<SubtitleInfo> parseSubtitles(dynamic raw) {
    if (raw is! List) return const <SubtitleInfo>[];
    final List<SubtitleInfo> out = <SubtitleInfo>[];
    for (final dynamic e in raw) {
      if (e is String && e.startsWith('http')) {
        out.add(SubtitleInfo(label: 'Subtitle ${out.length + 1}', url: e));
      } else if (e is Map) {
        final String url = '${e['url'] ?? e['file'] ?? ''}';
        if (!url.startsWith('http')) continue;
        final String label =
            '${e['label'] ?? e['lang'] ?? e['language'] ?? 'Subtitle ${out.length + 1}'}';
        out.add(SubtitleInfo(label: label, url: url));
      }
    }
    return out;
  }
}
