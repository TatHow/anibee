// 0.2.38: bookmark/My List save must appear in Collection.
//
// User video 2026-12-05 02:56: Search "kaiji" -> Kaiji Detail ->
// My List -> To Be Watched (Detail row read "To Be Watched") ->
// Collection > To Be Watched contained only pre-existing GINTAMA.
// Kaiji never appeared.
//
// Root cause: setListStatus/toggleSaved stored the status under
// the canonical key but never persisted the Anime metadata.
// Collection renders mockCatalogue() + store.syncedAnimeList and
// filters by statusOf — a Search title in neither had a stored
// status but no object to render. Detail held the object, so it
// showed the saved state. Saving now remembers the title in the
// synced library, so Collection can resolve it; Detail open also
// re-remembers an already-listed title (heals pre-0.2.38 saves).
import 'package:anibee/models.dart';
import 'package:anibee/screens/collection_screen.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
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

  // Kaiji as Search delivers it (animeFromMedia shape) — NOT in
  // the bundled catalogue, which is exactly why it vanished.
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

  List<Anime> collectionList(SettingsStore store, String status) {
    final List<Anime> catalogue = CollectionScreen.mergeCatalogue(
      mockCatalogue(),
      store.syncedAnimeList,
    );
    return catalogue
        .where((Anime a) => store.statusOf(a) == status)
        .toList();
  }

  test('My List save from Search shape appears in Collection plan',
      () async {
    final SettingsStore store = await SettingsStore.load();
    expect(
      mockCatalogue().any((Anime a) => a.anilistId == 3323),
      isFalse,
      reason: 'fixture must be outside the bundled catalogue',
    );
    await store.setListStatus(kaiji, 'plan');
    final List<Anime> plan = collectionList(store, 'plan');
    expect(plan.map((Anime a) => a.title),
        contains('Kaiji - Ultimate Survivor'));
  });

  test('saved title survives restart (fresh store load)', () async {
    final SettingsStore store = await SettingsStore.load();
    await store.setListStatus(kaiji, 'plan');
    final SettingsStore reopened = await SettingsStore.load();
    final List<Anime> plan = collectionList(reopened, 'plan');
    expect(plan.map((Anime a) => a.title),
        contains('Kaiji - Ultimate Survivor'));
  });

  test('bookmark toggle save appears in Collection plan', () async {
    final SettingsStore store = await SettingsStore.load();
    await store.toggleSaved(kaiji);
    final List<Anime> plan = collectionList(store, 'plan');
    expect(plan.map((Anime a) => a.title),
        contains('Kaiji - Ultimate Survivor'));
  });

  test('remove from list drops it from Collection', () async {
    final SettingsStore store = await SettingsStore.load();
    await store.setListStatus(kaiji, 'plan');
    expect(collectionList(store, 'plan'), isNotEmpty);
    await store.setListStatus(kaiji, null);
    expect(
      collectionList(store, 'plan')
          .any((Anime a) => a.title == 'Kaiji - Ultimate Survivor'),
      isFalse,
    );
    final SettingsStore reopened = await SettingsStore.load();
    expect(
      collectionList(reopened, 'plan')
          .any((Anime a) => a.title == 'Kaiji - Ultimate Survivor'),
      isFalse,
    );
  });
}
