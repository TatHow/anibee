// Bookmark / My List save: To Be Watched must survive AniList sync.
//
// User report (0.2.38): "bookmark pe save nhi hora to be watched pe,
// sirf watching pe horha" — saving to Watching works, saving to
// To Be Watched does not. AniList + MAL are connected on his phone.
//
// Trace (Watching vs To Be Watched, line by line):
// - WRITE is symmetric: Detail picker (detail_screen.dart:836-852)
//   writes 'plan' / 'watching' via store.setListStatus (canonical
//   key al:<anilistId>, metadata remembered since 0.2.38), then
//   fire-and-forget pushListStatus maps plan->PLANNING /
//   watching->CURRENT (app_services.dart:248-257).
// - READ is symmetric: Collection tabs filter
//   mergeCatalogue(mockCatalogue(), store.syncedAnimeList) by
//   store.statusOf == 'watching' | 'finished' | 'plan'
//   (collection_screen.dart:117-132). A local-only plan save DOES
//   appear (first test below — the 0.2.38 metadata fix works).
// - The asymmetry is the AniList PULL: pullAnilistList
//   (app_services.dart:318-340) is AniList-wins-always — any entry
//   AniList has overwrites the local explicit status. A title the
//   user started is CURRENT on AniList (play auto-status pushes
//   CURRENT, detail_screen.dart:804-812), so picking To Be Watched
//   locally is reverted to Watching by the next pull whenever the
//   PLANNING push has not landed yet (race with the startup pull)
//   or failed silently (saveListEntry swallowed every failure and
//   pushListStatus ignores its bool). Picking Watching agrees with
//   AniList's CURRENT, so it always "works".
//
// This test replicates Detail's exact write call, Collection's
// exact read (merge + statusOf filter), and the pull merge loop
// from app_services.dart:318-340 (app_services / collection_screen
// are not imported: they pull in the torrent stack, which other
// agents are editing concurrently).
import 'dart:convert';

import 'package:anibee/models.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall call) async => null,
    );
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  // Kaiji as Search delivers it (animeFromMedia shape) — NOT in the
  // bundled catalogue. The title from the user's video.
  const Anime kaiji = Anime(
    id: 'anilist-3323',
    title: 'Kaiji - Ultimate Survivor',
    rating: 4.2,
    year: 2007,
    episodeCount: 26,
    genres: <String>['Psychological', 'Thriller'],
    synopsis: 'Test anime.',
    gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
    anilistId: 3323,
  );

  // Collection's exact read (collection_screen.dart:117-132):
  // mergeCatalogue(mockCatalogue(), synced) filtered by statusOf.
  List<Anime> collectionList(SettingsStore store, String status) {
    final Map<int, Anime> byAnilistId = <int, Anime>{};
    final List<Anime> catalogue = <Anime>[];
    for (final Anime a in mockCatalogue()) {
      catalogue.add(a);
      if (a.anilistId != null) byAnilistId[a.anilistId!] = a;
    }
    for (final Anime s in store.syncedAnimeList) {
      final int? id = s.anilistId;
      if (id != null && byAnilistId.containsKey(id)) {
        catalogue[catalogue.indexOf(byAnilistId[id]!)] = s;
      } else if (!catalogue.any((Anime a) => a.id == s.id)) {
        catalogue.add(s);
      }
    }
    return catalogue.where((Anime a) => store.statusOf(a) == status).toList();
  }

  bool inCollection(SettingsStore store, String status, String title) =>
      collectionList(store, status).any((Anime a) => a.title == title);

  // The pull merge loop, replicated exactly from
  // app_services.dart:318-340 (AniList-wins overwrite included).
  Future<void> pullMerge(
    SettingsStore store,
    List<AnilistListEntry> entries,
  ) async {
    for (final AnilistListEntry entry in entries) {
      final String localStatus = switch (entry.status) {
        'COMPLETED' => 'finished',
        'PLANNING' => 'plan',
        _ => 'watching',
      };
      final String? existing = store.explicitStatusOf(entry.anime);
      if (existing == null || existing != localStatus) {
        await store.setListStatus(entry.anime, localStatus);
      }
      if (entry.progress > 0) {
        await store.markProgress(entry.anime, entry.progress);
      }
      await store.upsertSyncedAnime(entry.anime);
    }
  }

  // AniList double: Viewer + a MediaListCollection snapshot where
  // Kaiji is CURRENT with progress (he started it — play auto-status
  // pushed CURRENT), plus the SaveMediaListEntry mutation. The
  // snapshot stays CURRENT even after a PLANNING push: that is the
  // stale-snapshot race (pull fetched before the push landed) and
  // the failed-push case, which are indistinguishable to the pull.
  AniListService fakeAnilist({int mutationFailures = 0}) {
    int mutationCalls = 0;
    return AniListService(
      client: MockClient((http.Request request) async {
        final Map<String, dynamic> body =
            jsonDecode(request.body) as Map<String, dynamic>;
        final String query = body['query'] as String? ?? '';
        Map<String, dynamic> data;
        if (query.contains('DeleteMediaListEntry')) {
          data = <String, dynamic>{
            'DeleteMediaListEntry': <String, dynamic>{'deleted': true},
          };
        } else if (query.contains('MediaList(mediaId')) {
          data = <String, dynamic>{
            'MediaList': <String, dynamic>{'id': 777},
          };
        } else if (query.contains('SaveMediaListEntry')) {
          mutationCalls++;
          if (mutationCalls <= mutationFailures) {
            return http.Response('rate limited', 429);
          }
          final Map<String, dynamic> vars =
              body['variables'] as Map<String, dynamic>;
          data = <String, dynamic>{
            'SaveMediaListEntry': <String, dynamic>{
              'id': 1,
              'status': vars['status'],
            },
          };
        } else if (query.contains('MediaListCollection')) {
          data = <String, dynamic>{
            'MediaListCollection': <String, dynamic>{
              'lists': <Object>[
                <String, dynamic>{
                  'entries': <Object>[
                    <String, dynamic>{
                      'status': 'CURRENT',
                      'progress': 3,
                      'media': <String, dynamic>{
                        'id': 3323,
                        'idMal': 3323,
                        'title': <String, dynamic>{
                          'romaji': 'Kaiji - Ultimate Survivor',
                          'english': 'Kaiji - Ultimate Survivor',
                          'native': 'Kaiji - Ultimate Survivor',
                        },
                        'coverImage': <String, dynamic>{
                          'large': 'https://cdn.example.com/kaiji.jpg',
                          'extraLarge': null,
                        },
                        'format': 'TV',
                        'episodes': 26,
                        'seasonYear': 2007,
                        'averageScore': 84,
                        'genres': <String>['Psychological'],
                        'description': 'Test.',
                        'status': 'FINISHED',
                      },
                    },
                  ],
                },
              ],
            },
          };
        } else {
          data = <String, dynamic>{
            'Viewer': <String, dynamic>{'id': 42, 'name': 'tester'},
          };
        }
        return http.Response(
          jsonEncode(<String, dynamic>{'data': data}),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      }),
    );
  }

  test(
    'local To Be Watched save appears in Collection + survives restart',
    () async {
      final SettingsStore store = await SettingsStore.load();
      // Detail's exact write call for the To Be Watched pick.
      await store.setListStatus(kaiji, 'plan');
      expect(inCollection(store, 'plan', kaiji.title), isTrue);
      final SettingsStore reopened = await SettingsStore.load();
      expect(inCollection(reopened, 'plan', kaiji.title), isTrue);
    },
  );

  test(
    'local Watching save appears in Collection + survives restart',
    () async {
      final SettingsStore store = await SettingsStore.load();
      await store.setListStatus(kaiji, 'watching');
      expect(inCollection(store, 'watching', kaiji.title), isTrue);
      final SettingsStore reopened = await SettingsStore.load();
      expect(inCollection(reopened, 'watching', kaiji.title), isTrue);
    },
  );

  test('REPRO: To Be Watched save survives an AniList pull whose '
      'snapshot still says CURRENT', () async {
    final SettingsStore store = await SettingsStore.load();
    final AniListService anilist = fakeAnilist();
    // He started Kaiji earlier: explicit watching + progress, the
    // state play auto-status leaves behind.
    await store.setListStatus(kaiji, 'watching');
    await store.markProgress(kaiji, 3);
    // My List -> To Be Watched: Detail's write + pushListStatus's
    // AniList half (plan -> PLANNING).
    await store.setListStatus(kaiji, 'plan');
    await anilist.saveListEntry('token', 3323, 'PLANNING');
    expect(
      inCollection(store, 'plan', kaiji.title),
      isTrue,
      reason: 'visible before the pull',
    );
    // Collection open / app restart: pull merges the stale CURRENT
    // snapshot. The local plan pick must NOT be reverted.
    final List<AnilistListEntry> entries = await anilist.fetchUserList('token');
    await pullMerge(store, entries);
    expect(
      inCollection(store, 'plan', kaiji.title),
      isTrue,
      reason: 'To Be Watched must survive the pull',
    );
    expect(inCollection(store, 'watching', kaiji.title), isFalse);
    final SettingsStore reopened = await SettingsStore.load();
    expect(
      inCollection(reopened, 'plan', kaiji.title),
      isTrue,
      reason: 'and after a restart',
    );
  });

  test('pending intent survives an app restart (new service instance)',
      () async {
    final SettingsStore store = await SettingsStore.load();
    await store.setListStatus(kaiji, 'plan');
    await fakeAnilist().saveListEntry('token', 3323, 'PLANNING');
    // Restart: fresh store + fresh AniListService, intent must come
    // back from SharedPreferences, not memory.
    final SettingsStore reopened = await SettingsStore.load();
    final List<AnilistListEntry> entries =
        await fakeAnilist().fetchUserList('token');
    await pullMerge(reopened, entries);
    expect(inCollection(reopened, 'plan', kaiji.title), isTrue);
    expect(inCollection(reopened, 'watching', kaiji.title), isFalse);
  });

  test('control: Watching save survives the same CURRENT pull', () async {
    final SettingsStore store = await SettingsStore.load();
    final AniListService anilist = fakeAnilist();
    await store.setListStatus(kaiji, 'watching');
    await anilist.saveListEntry('token', 3323, 'CURRENT');
    final List<AnilistListEntry> entries = await anilist.fetchUserList('token');
    await pullMerge(store, entries);
    expect(inCollection(store, 'watching', kaiji.title), isTrue);
  });

  test('PLANNING push retries a rate-limited attempt instead of '
      'silently dropping the save', () async {
    final AniListService anilist = fakeAnilist(mutationFailures: 1);
    final bool ok = await anilist.saveListEntry(
      'token',
      3323,
      'PLANNING',
      retryDelay: Duration.zero,
    );
    expect(ok, isTrue);
  });

  test(
    'remove from list drops it from Collection + survives restart',
    () async {
      final SettingsStore store = await SettingsStore.load();
      await store.setListStatus(kaiji, 'plan');
      expect(inCollection(store, 'plan', kaiji.title), isTrue);
      await store.setListStatus(kaiji, null);
      expect(inCollection(store, 'plan', kaiji.title), isFalse);
      final SettingsStore reopened = await SettingsStore.load();
      expect(inCollection(reopened, 'plan', kaiji.title), isFalse);
    },
  );

  test(
    'remove is not resurrected by an AniList pull (0.2.39)',
    () async {
      final SettingsStore store = await SettingsStore.load();
      final AniListService anilist = fakeAnilist();
      await store.setListStatus(kaiji, 'watching');
      // Detail Remove: local clear + pushListRemoval's service
      // call. The fake snapshot still says CURRENT afterwards
      // (stale snapshot / delete not yet reflected) — the pull
      // must drop it via the REMOVE intent, not resurrect it.
      await store.setListStatus(kaiji, null);
      final bool ok = await anilist.deleteListEntry(
        'token',
        3323,
        retryDelay: Duration.zero,
      );
      expect(ok, isTrue);
      final List<AnilistListEntry> entries = await anilist.fetchUserList(
        'token',
      );
      expect(
        entries.where((AnilistListEntry e) => e.anime.anilistId == 3323),
        isEmpty,
      );
      await pullMerge(store, entries);
      expect(inCollection(store, 'watching', kaiji.title), isFalse);
      final SettingsStore reopened = await SettingsStore.load();
      expect(inCollection(reopened, 'watching', kaiji.title), isFalse);
    },
  );
}
