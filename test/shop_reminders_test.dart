// Task reminders: "remind me to buy milk", with no place.
//
// The words pick a kind of shop, Overpass finds the nearest three, one fence
// is armed on each, and one notification says what to do. The cache is redone
// when the phone moves 500 m or the answer is a day old, and a failed search
// keeps the fences already armed. A place reminder still works beside them.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_tools.dart';
import 'package:nexus/core/geo_distance.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/location_access.dart';
import 'package:nexus/core/location_reminders.dart';
import 'package:nexus/core/shop_kinds.dart';
import 'package:nexus/core/shop_search.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/task_shops.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/location_reminders_view.dart';
import 'package:nexus/ui/theme.dart';

final _supermarket = kShopKinds.first;

/// Three shops, deliberately out of order, plus one far away.
List<Shop> _threeShops() => const [
  Shop(id: 'node/30', name: 'Far Tesco', lat: 51.52, lng: -0.1),
  Shop(id: 'node/10', name: 'Corner Market', lat: 51.501, lng: -0.1),
  Shop(id: 'node/20', name: 'High Street Tesco', lat: 51.505, lng: -0.1),
  Shop(id: 'node/40', name: 'Co-op', lat: 51.5004, lng: -0.1002),
];

/// A shop search on script: the tests decide the answer.
class _FakeSearch implements ShopSearch {
  _FakeSearch(this.answer);

  List<Shop>? answer;
  int calls = 0;
  ShopKind? kind;

  @override
  Future<List<Shop>?> search(
    ShopKind kind, {
    required double lat,
    required double lng,
    double radiusM = 2000,
  }) async {
    calls++;
    this.kind = kind;
    return answer;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('choosing the kind of shop', () {
    test('everyday words pick the shop that sells them', () {
      expect(shopKindForTask('buy milk').kind.id, 'supermarket');
      expect(shopKindForTask('buy milk').wasGuessed, isFalse);
      expect(shopKindForTask('pick up medicine').kind.id, 'pharmacy');
      expect(shopKindForTask('buy a lamp').kind.id, 'hardware');
      expect(shopKindForTask('get bread').kind.id, 'bakery');
      expect(shopKindForTask('fill the car with petrol').kind.id, 'fuel');
      expect(shopKindForTask('buy flowers').kind.id, 'florist');
      expect(shopKindForTask('get dog food').kind.id, 'pet');
    });

    test('the first matching kind wins, and a whole word is required', () {
      // "painting" is not a hardware run; "paint" is.
      expect(shopKindForTask('buy painting').kind.id, 'supermarket');
      expect(shopKindForTask('buy paint').kind.id, 'hardware');
    });

    test('an unclear task falls back to the supermarket and says so', () {
      final suggestion = shopKindForTask('buy something');
      expect(suggestion.kind.id, 'supermarket');
      expect(suggestion.wasGuessed, isTrue);
      expect(suggestion.word, isNull);
    });

    test('a kind round-trips through its id', () {
      for (final kind in kShopKinds) {
        expect(shopKindById(kind.id)?.id, kind.id);
      }
      expect(shopKindById('not-a-shop'), isNull);
    });
  });

  group('Overpass', () {
    test('the query asks for the kind, in a 2 km circle', () {
      final url = OverpassShopSearch.overpassUrl(
        _supermarket,
        lat: 51.5,
        lng: -0.1,
      );
      expect(url.host, 'maps.mail.ru');
      final query = url.queryParameters['data']!;
      expect(query, contains('around:2000,51.500000,-0.100000'));
      expect(query, contains('node["shop"="supermarket"]'));
      expect(query, contains('way["shop"="supermarket"]'));
      expect(query, contains('relation["shop"="supermarket"]'));
      expect(query, contains('out center'));
    });

    test('nodes, ways and unnamed shops all become places', () {
      final shops = OverpassShopSearch.parseOverpass('''
{"elements":[
 {"type":"node","id":1,"lat":51.5,"lon":-0.1,"tags":{"name":"Tesco"}},
 {"type":"way","id":2,"center":{"lat":51.501,"lon":-0.101},"tags":{"name":"Co-op"}},
 {"type":"node","id":3,"lat":51.502,"lon":-0.102},
 {"type":"way","id":4,"tags":{"name":"No centre"}}
]}''');
      expect(shops, isNotNull);
      expect(shops, hasLength(3));
      expect(shops!.first.name, 'Tesco');
      expect(shops[1].name, 'Co-op');
      expect(shops[1].id, 'way/2');
      expect(shops[2].name, 'Shop');
    });

    test('torn answers are no answer, never no shops', () {
      expect(OverpassShopSearch.parseOverpass('not json'), isNull);
      expect(OverpassShopSearch.parseOverpass('{"elements":"no"}'), isNull);
    });

    test('the nearest three come back, sorted', () async {
      final search = OverpassShopSearch(
        fetch: (url) async => '''
{"elements":[
 {"type":"node","id":10,"lat":51.501,"lon":-0.1,"tags":{"name":"Corner Market"}},
 {"type":"node","id":20,"lat":51.505,"lon":-0.1,"tags":{"name":"High Street Tesco"}},
 {"type":"node","id":30,"lat":51.52,"lon":-0.1,"tags":{"name":"Far Tesco"}},
 {"type":"node","id":40,"lat":51.5004,"lon":-0.1002,"tags":{"name":"Co-op"}}
]}''',
      );
      final shops = await search.search(_supermarket, lat: 51.5, lng: -0.1);
      expect(shops, hasLength(3));
      expect(shops!.first.name, 'Co-op');
      expect(shops[1].name, 'Corner Market');
      expect(shops[2].name, 'High Street Tesco');
    });

    test('a failed request is null, not an empty list', () async {
      final offline = OverpassShopSearch(fetch: (url) async => '');
      expect(await offline.search(_supermarket, lat: 51.5, lng: -0.1), isNull);
    });

    test('an HTML error page counts as a failure, not as no shops', () async {
      final busy = OverpassShopSearch(
        fetch: (url) async => '<html><body>504 Gateway Time-out</body></html>',
      );
      expect(await busy.search(_supermarket, lat: 51.5, lng: -0.1), isNull);
    });
  });

  group('falling back between services', () {
    const answer = '''
{"elements":[
 {"type":"node","id":1,"lat":51.501,"lon":-0.1,
  "tags":{"name":"Spar"}}
]}''';

    test('the first server that answers with JSON wins', () async {
      final search = PublicShopSearch(
        sources: [
          OverpassShopSearch(
            endpoint: Uri.parse('https://one.example/api/interpreter'),
            fetch: (url) async => '<html>busy</html>',
          ),
          OverpassShopSearch(
            endpoint: Uri.parse('https://two.example/api/interpreter'),
            fetch: (url) async => answer,
          ),
          NominatimShopSearch(fetch: (url) async => '[]'),
        ],
      );
      final shops = await search.search(_supermarket, lat: 51.5, lng: -0.1);
      expect(shops, hasLength(1));
      expect(shops!.single.name, 'Spar');
      expect(search.lastSource, 'two.example');
    });

    test('when every Overpass server fails, Nominatim is asked', () async {
      final asked = <Uri>[];
      final search = PublicShopSearch(
        sources: [
          OverpassShopSearch(
            fetch: (url) async {
              asked.add(url);
              return '<html>busy</html>';
            },
          ),
          NominatimShopSearch(
            fetch: (url) async {
              asked.add(url);
              return '[{"lat":"51.501","lon":"-0.1",'
                  '"display_name":"Spar, La Plagne, France",'
                  '"osm_type":"node","osm_id":"42"}]';
            },
          ),
        ],
      );
      final shops = await search.search(_supermarket, lat: 51.5, lng: -0.1);
      expect(shops, hasLength(1));
      expect(shops!.single.name, 'Spar');
      expect(search.lastSource, 'nominatim');
      expect(asked.last.host, 'nominatim.openstreetmap.org');
    });

    test('the default list tries mail.ru first and keeps a JSON check', () {
      expect(kOverpassEndpoints.first, contains('maps.mail.ru'));
      expect(kOverpassEndpoints, contains(contains('kumi')));
      expect(kOverpassEndpoints, contains(contains('private.coffee')));
      expect(kOverpassEndpoints, contains(contains('overpass-api.de')));
    });

    test('a working server with no shops stops the fallback', () async {
      var nominatimAsked = false;
      final search = PublicShopSearch(
        sources: [
          OverpassShopSearch(fetch: (url) async => '{"elements":[]}'),
          NominatimShopSearch(
            fetch: (url) async {
              nominatimAsked = true;
              return '[]';
            },
          ),
        ],
      );
      expect(await search.search(_supermarket, lat: 51.5, lng: -0.1), isEmpty);
      expect(nominatimAsked, isFalse);
    });

    test('nothing answering is null, never an empty list', () async {
      final search = PublicShopSearch(
        sources: [
          OverpassShopSearch(fetch: (url) async => 'oops'),
          NominatimShopSearch(fetch: (url) async => '<html/>'),
        ],
      );
      expect(await search.search(_supermarket, lat: 51.5, lng: -0.1), isNull);
      expect(search.lastSource, isNull);
    });
  });

  group('Nominatim fallback', () {
    test('the query is the kind, inside a box around the phone', () {
      final url = NominatimShopSearch.nominatimUrl(
        _supermarket,
        lat: 45.5138,
        lng: 6.6976,
      );
      expect(url.host, 'nominatim.openstreetmap.org');
      expect(url.queryParameters['q'], 'supermarket');
      expect(url.queryParameters['bounded'], '1');
      expect(url.queryParameters['format'], 'jsonv2');
      expect(url.queryParameters['viewbox'], contains(','));
      final box = url.queryParameters['viewbox']!
          .split(',')
          .map(double.parse)
          .toList();
      expect(box, hasLength(4));
      // Longitude first, then latitude: the corners of a 2 km square.
      expect(box[0], lessThan(6.6976));
      expect(box[1], greaterThan(45.5138));
      expect(box[2], greaterThan(6.6976));
      expect(box[3], lessThan(45.5138));
    });

    test('results outside the circle are dropped, nearest first', () async {
      final search = NominatimShopSearch(
        fetch: (url) async => '''
[
 {"lat":"45.55","lon":"6.75","display_name":"Far Shop, La Plagne",
  "osm_type":"node","osm_id":"1"},
 {"lat":"45.5139","lon":"6.6977","display_name":"Spar, La Plagne",
  "name":"Spar","osm_type":"node","osm_id":"2"}
]''',
      );
      final shops = await search.search(
        _supermarket,
        lat: 45.5138,
        lng: 6.6976,
      );
      expect(shops, hasLength(1));
      expect(shops!.single.name, 'Spar');
      expect(shops.single.id, 'node/2');
    });

    test('an unnamed place takes the first part of its address', () async {
      final shops = NominatimShopSearch.parseNominatim(
        '[{"lat":"45.5138","lon":"6.6976",'
        '"display_name":"Spar, La Plagne, France",'
        '"osm_type":"way","osm_id":"9"}]',
      );
      expect(shops!.single.name, 'Spar');
      expect(shops.single.id, 'way/9');
    });

    test('a torn Nominatim answer is no answer', () {
      expect(NominatimShopSearch.parseNominatim('<html/>'), isNull);
    });
  });

  group('the shop cache', () {
    final now = DateTime(2026, 12, 14, 9);
    final task = LocationReminder.createTask(
      title: 'buy milk',
      kind: _supermarket,
    );

    test('a task with no shops always needs a search', () {
      expect(task.needsShopSearch(fix: (51.5, -0.1), now: now), isTrue);
    });

    test('a fresh answer is reused until the phone moves 500 m', () {
      final searched = task.withShops(
        _threeShops(),
        fix: (51.5, -0.1),
        at: now,
      );
      expect(searched.shops, hasLength(3));
      expect(
        searched.needsShopSearch(
          fix: (51.5, -0.1),
          now: now.add(const Duration(hours: 2)),
        ),
        isFalse,
      );
      final (nearLat, nearLng) = offsetMetres(51.5, -0.1, 400, 0);
      expect(
        searched.needsShopSearch(fix: (nearLat, nearLng), now: now),
        isFalse,
      );
      final (farLat, farLng) = offsetMetres(51.5, -0.1, 600, 0);
      expect(searched.needsShopSearch(fix: (farLat, farLng), now: now), isTrue);
    });

    test('an answer over a day old needs a search; no fix does not', () {
      final searched = task.withShops(
        _threeShops(),
        fix: (51.5, -0.1),
        at: now,
      );
      expect(
        searched.needsShopSearch(
          fix: (51.5, -0.1),
          now: now.add(const Duration(hours: 25)),
        ),
        isTrue,
      );
      expect(
        searched.needsShopSearch(
          fix: null,
          now: now.add(const Duration(hours: 25)),
        ),
        isTrue,
      );
      expect(searched.needsShopSearch(fix: null, now: now), isFalse);
    });

    test('the nearest three are kept, whatever order they arrive in', () {
      final searched = task.withShops(
        _threeShops(),
        fix: (51.5, -0.1),
        at: now,
      );
      expect(searched.shops.map((s) => s.name), [
        'Co-op',
        'Corner Market',
        'High Street Tesco',
      ]);
    });

    test('a refresh with no network changes nothing and says why', () async {
      final searched = task.withShops(
        _threeShops(),
        fix: (51.5, -0.1),
        at: now,
      );
      final refresher = TaskShopRefresher(
        search: _FakeSearch(null),
        currentFix: () async => (51.5, -0.1),
      );
      final outcome = await refresher.refresh([
        searched,
      ], at: now.add(const Duration(hours: 25)));
      expect(outcome.changed, isFalse);
      expect(outcome.message, contains('No connection'));
      expect(outcome.reminders.single.shops, hasLength(3));
    });
  });

  group('fences for a task', () {
    test('one fence per shop, one notification id for all of them', () async {
      final calls = <MethodCall>[];
      const channel = MethodChannel('dev.nexus.nexus/location');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final task =
          LocationReminder.createTask(
            title: 'buy milk',
            kind: _supermarket,
          ).withShops(
            _threeShops(),
            fix: (51.5, -0.1),
            at: DateTime(2026, 12, 14, 9),
          );
      await LocationGeofences(channel: channel).sync([task]);
      final fences = ((calls.single.arguments as Map)['fences'] as List)
          .cast<Map>();
      expect(fences, hasLength(3));
      expect(fences.map((f) => f['id']), everyElement(contains('#node/')));
      expect(fences.map((f) => f['notificationId']).toSet(), {
        LocationGeofences.notificationId(task.id),
      });
      expect(fences.first['message'], 'You need to buy milk.');
      expect(fences.first['title'], 'buy milk');
      expect(fences.first['radiusM'], 150);
    });

    test('an arrival at any shop fires once, and leaves every fence', () async {
      final task =
          LocationReminder.createTask(
            title: 'buy milk',
            kind: _supermarket,
          ).withShops(
            _threeShops(),
            fix: (51.5, -0.1),
            at: DateTime(2026, 12, 14, 9),
          );
      final shop = task.shops[1];
      final outside = checkArrival(
        task,
        lat: 51.6,
        lng: -0.1,
        wasInside: false,
      );
      expect(outside.fire, isFalse);
      final arrival = checkArrival(
        task,
        lat: shop.lat,
        lng: shop.lng,
        wasInside: false,
      );
      expect(arrival.inside, isTrue);
      expect(arrival.fire, isTrue);
      expect(
        checkArrival(task, lat: shop.lat, lng: shop.lng, wasInside: true).fire,
        isFalse,
      );

      final calls = <MethodCall>[];
      const channel = MethodChannel('dev.nexus.nexus/location');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final fences = LocationGeofences(channel: channel);
      await fences.sync([task]);
      final done = task.settle(DateTime(2026, 12, 14, 10));
      expect(done.isDone, isTrue);
      await fences.sync([done]);
      final removed = [
        for (final call in calls)
          if (call.method == 'removeLocationGeofences')
            ...(call.arguments as Map)['ids'] as List,
      ];
      expect(removed, hasLength(3));
      expect(removed, everyElement(contains(task.id)));
    });

    test('a fence id maps back to its reminder', () {
      expect(LocationReminder.reminderIdForFence('lr-1'), 'lr-1');
      expect(LocationReminder.reminderIdForFence('lr-1#node/2'), 'lr-1');
    });

    test('a task survives the store, shops and all', () async {
      final tmp = await Directory.systemTemp.createTemp('task_store');
      addTearDown(() => tmp.delete(recursive: true));
      final path = '${tmp.path}/s.json';
      final task =
          LocationReminder.createTask(
            title: 'buy milk',
            note: 'semi skimmed',
            kind: _supermarket,
          ).withShops(
            _threeShops(),
            fix: (51.5, -0.1),
            at: DateTime(2026, 12, 14, 9),
          );
      final store = NexusStore(explicitPath: path)
        ..addPlaceReminder(task.toJson());
      await store.save();
      final reloaded = NexusStore(explicitPath: path);
      await reloaded.load();
      final read = LocationReminder.fromJson(reloaded.placeReminders.single);
      expect(read, isNotNull);
      expect(read!.isTask, isTrue);
      expect(read.shopKind!.id, 'supermarket');
      expect(read.shops, hasLength(3));
      expect(read.note, 'semi skimmed');
      expect(read.searchedAt, DateTime(2026, 12, 14, 9));
    });
  });

  group('the assistant, with no place', () {
    test('it picks the kind, finds shops and names the kind', () async {
      final kept = <LocationReminder>[];
      final search = _FakeSearch(_threeShops());
      final setup = LocationReminderSetup(
        search: search,
        currentFix: () async => (51.5, -0.1),
      );
      final said = await setup.registerTask(
        allowed: true,
        title: 'buy milk',
        known: kept,
        onPersist: kept.add,
      );
      expect(kept, hasLength(1));
      expect(kept.single.isTask, isTrue);
      expect(kept.single.shops, hasLength(3));
      expect(search.kind!.id, 'supermarket');
      expect(said, contains('buy milk'));
      expect(said, contains('nearest 3'));
      expect(said, contains('supermarket'));
    });

    test('"buy a lamp" is a hardware run, and the answer says so', () async {
      final kept = <LocationReminder>[];
      final setup = LocationReminderSetup(
        search: _FakeSearch(_threeShops()),
        currentFix: () async => (51.5, -0.1),
      );
      final said = await setup.registerTask(
        allowed: true,
        title: 'buy a lamp',
        known: kept,
        onPersist: kept.add,
      );
      expect(kept.single.shopKind!.id, 'hardware');
      expect(said, contains('hardware'));
    });

    test('off refuses, and saves nothing', () async {
      final kept = <LocationReminder>[];
      final said =
          await LocationReminderSetup(
            search: _FakeSearch(_threeShops()),
            currentFix: () async => (51.5, -0.1),
          ).registerTask(
            allowed: false,
            title: 'buy milk',
            known: kept,
            onPersist: kept.add,
          );
      expect(said, contains('off'));
      expect(kept, isEmpty);
    });

    test('no network: saved, nothing armed, and it says so', () async {
      final kept = <LocationReminder>[];
      final said =
          await LocationReminderSetup(
            search: _FakeSearch(null),
            currentFix: () async => (51.5, -0.1),
          ).registerTask(
            allowed: true,
            title: 'buy milk',
            known: kept,
            onPersist: kept.add,
          );
      expect(kept, hasLength(1));
      expect(kept.single.shops, isEmpty);
      expect(said, contains('connection'));
      expect(said, contains('nothing is armed'));
    });

    test('no fix: saved, and it asks for the phone to be opened', () async {
      final kept = <LocationReminder>[];
      final said =
          await LocationReminderSetup(
            search: _FakeSearch(_threeShops()),
            currentFix: () async => null,
          ).registerTask(
            allowed: true,
            title: 'buy milk',
            known: kept,
            onPersist: kept.add,
          );
      expect(kept, hasLength(1));
      expect(said, contains('do not know where you are'));
    });

    test('the tool accepts a task ask, and refuses a time-only ask', () {
      expect(
        toolRefusal(
          const ToolCall(NexusTool.setLocationReminder, {
            'what': 'buy milk',
            'shop': 'supermarket',
          }),
          'remind me to buy milk',
        ),
        isNull,
      );
      expect(
        toolRefusal(
          const ToolCall(NexusTool.setLocationReminder, {
            'what': 'take milk',
            'when': '18:00',
          }),
          'remind me to take milk at 6pm',
        ),
        isNotNull,
      );
    });

    test('the runner passes the chosen kind through', () async {
      ShopKind? seen;
      final runner = LocalToolRunner(
        fetch: (name, from) async => 'unused',
        locationRemindersAllowed: () => true,
        remindAtPlace: (what, where, lat, lng, shop) async {
          seen = shop;
          return 'finding shops';
        },
      );
      expect(
        await runner.run(
          const ToolCall(NexusTool.setLocationReminder, {
            'what': 'buy milk',
            'shop': 'pharmacy',
          }),
        ),
        'finding shops',
      );
      expect(seen!.id, 'pharmacy');
    });
  });

  group('the screen, with a task', () {
    testWidgets('add a task: the shops it found are listed and stored', (
      tester,
    ) async {
      final tmp = Directory.systemTemp.createTempSync('task_screen');
      addTearDown(() => tmp.deleteSync(recursive: true));
      late MeshService mesh;
      final search = _FakeSearch(_threeShops());
      await tester.runAsync(() async {
        final store = NexusStore(explicitPath: '${tmp.path}/s.json');
        store.autoUpdate = false;
        store.broadcastDiscovery = false;
        mesh = MeshService(
          identity: DeviceInfo(
            id: 'task-screen-device',
            name: 'Task Phone',
            platform: 'android',
          ),
          store: store,
        );
      });
      addTearDown(() => tester.runAsync(mesh.stop));
      ReminderLocation.debugRequestOverride = () async =>
          const LocationPermissionResult(granted: true);
      addTearDown(() => ReminderLocation.debugRequestOverride = null);

      tester.view.physicalSize = const Size(420, 2200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexusTheme(),
          home: LocationRemindersView(
            mesh: mesh,
            shopSearch: search,
            currentFix: () async => (51.5, -0.1),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Add reminder'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // The form opens on "Shops near me": only the title is needed.
      expect(find.text('Kind of shop'), findsOneWidget);
      await tester.enterText(find.byType(TextField).at(0), 'Buy milk');
      await tester.tap(find.text('Save reminder'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      // The shop search and the store write are real async work; give the
      // event loop real time before reading what the screen saved.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();

      expect(find.text('Buy milk'), findsOneWidget);
      expect(find.textContaining('Supermarket'), findsWidgets);
      expect(mesh.store.placeReminders, hasLength(1));
      final saved = LocationReminder.fromJson(mesh.store.placeReminders.single);
      expect(saved!.isTask, isTrue);
      expect(saved.shops, hasLength(3));
      expect(search.calls, 1);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
