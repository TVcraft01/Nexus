// Location reminders, driven the way the feature promises: local only, a
// circle checked by distance, one fire per arrival, and an honest permission
// answer.
//
// The pure half is first: the haversine distance, the arrival edge, the JSON
// that survives a restart. Then the fences the platform is handed, then the
// permission messages, then the screen itself — add, list, delete, and a
// denial that keeps the form and offers system settings.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_tools.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/location_access.dart';
import 'package:nexus/core/location_reminders.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/location_reminders_view.dart';
import 'package:nexus/ui/theme.dart';

/// One degree of latitude, in metres. Close enough at test distances and
/// independent of the haversine under test.
const double _metresPerDegreeLat = 111195;

LocationReminder _at({
  String id = 'lr-1',
  String title = 'Pick up milk',
  String note = '',
  String place = 'Corner shop',
  double lat = 51.5,
  double lng = -0.1,
  double radiusM = LocationReminder.defaultRadiusM,
  bool repeat = false,
  bool fired = false,
}) => LocationReminder(
  id: id,
  title: title,
  note: note,
  placeName: place,
  lat: lat,
  lng: lng,
  radiusM: radiusM,
  repeat: repeat,
  fired: fired,
);

/// A fix [metres] north of the reminder's centre.
(double, double) _northOf(LocationReminder reminder, double metres) =>
    (reminder.lat + metres / _metresPerDegreeLat, reminder.lng);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('distance', () {
    test('the same point is zero metres', () {
      expect(distanceMeters(51.5, -0.1, 51.5, -0.1), closeTo(0, 0.001));
    });

    test('a thousandth of a degree of latitude is about 111 m', () {
      expect(distanceMeters(51.5, -0.1, 51.501, -0.1), closeTo(111.2, 1));
    });

    test('London to Paris is about 343 km', () {
      expect(
        distanceMeters(51.5074, -0.1278, 48.8566, 2.3522),
        closeTo(343556, 300),
      );
    });

    test('the order of the points does not change the distance', () {
      final one = distanceMeters(51.5, -0.1, 51.6, -0.2);
      final other = distanceMeters(51.6, -0.2, 51.5, -0.1);
      expect(one, closeTo(other, 0.001));
    });
  });

  group('arrival', () {
    test('the default circle is 150 m, and a typed radius is clamped', () {
      expect(LocationReminder.defaultRadiusM, 150);
      expect(
        LocationReminder.create(
          title: 'Milk',
          placeName: 'Shop',
          lat: 1,
          lng: 2,
        ).radiusM,
        150,
      );
      expect(LocationReminder.clampRadius(5), LocationReminder.minRadiusM);
      expect(LocationReminder.clampRadius(90000), LocationReminder.maxRadiusM);
    });

    test('inside the circle on first check fires once', () {
      final reminder = _at();
      final (lat, lng) = _northOf(reminder, 100);
      final first = checkArrival(
        reminder,
        lat: lat,
        lng: lng,
        wasInside: false,
      );
      expect(first.inside, isTrue);
      expect(first.fire, isTrue);

      // Still standing there on the next check: no second fire.
      final second = checkArrival(
        reminder,
        lat: lat,
        lng: lng,
        wasInside: first.inside,
      );
      expect(second.fire, isFalse);
    });

    test('outside the circle never fires', () {
      final reminder = _at();
      final (lat, lng) = _northOf(reminder, 200);
      final check = checkArrival(
        reminder,
        lat: lat,
        lng: lng,
        wasInside: false,
      );
      expect(check.inside, isFalse);
      expect(check.fire, isFalse);
    });

    test('the radius edge is inclusive', () {
      final reminder = _at(radiusM: 150);
      final (lat, lng) = _northOf(reminder, 149.9);
      expect(
        checkArrival(reminder, lat: lat, lng: lng, wasInside: false).fire,
        isTrue,
      );
    });

    test('leaving and coming back fires a repeat reminder again', () {
      final reminder = _at(repeat: true);
      final (nearLat, nearLng) = _northOf(reminder, 80);
      final (farLat, farLng) = _northOf(reminder, 300);
      final arrival = checkArrival(
        reminder,
        lat: nearLat,
        lng: nearLng,
        wasInside: false,
      );
      expect(arrival.fire, isTrue);
      final gone = checkArrival(
        reminder,
        lat: farLat,
        lng: farLng,
        wasInside: arrival.inside,
      );
      expect(gone.inside, isFalse);
      final back = checkArrival(
        reminder,
        lat: nearLat,
        lng: nearLng,
        wasInside: gone.inside,
      );
      expect(back.fire, isTrue);
    });

    test('a done one-shot reminder never fires again', () {
      final returnTrip = _at().markFired();
      final (lat, lng) = _northOf(returnTrip, 20);
      expect(returnTrip.isDone, isTrue);
      expect(
        checkArrival(returnTrip, lat: lat, lng: lng, wasInside: false).fire,
        isFalse,
      );
    });

    test('settling marks a one-shot done and a repeat still armed', () {
      final oneShot = _at().settle(DateTime(2026, 12, 14, 9));
      expect(oneShot.isDone, isTrue);
      expect(oneShot.lastFiredAt, isNull);

      final repeat = _at(repeat: true).settle(DateTime(2026, 12, 14, 9));
      expect(repeat.isDone, isFalse);
      expect(repeat.lastFiredAt, DateTime(2026, 12, 14, 9));
    });
  });

  group('stored form', () {
    test('a round trip keeps title, note, circle and repeat', () {
      final original = _at(note: 'The one on the corner', repeat: true);
      final read = LocationReminder.fromJson(original.toJson());
      expect(read, isNotNull);
      expect(read!.title, 'Pick up milk');
      expect(read.note, 'The one on the corner');
      expect(read.placeName, 'Corner shop');
      expect(read.lat, closeTo(51.5, 0.0001));
      expect(read.lng, closeTo(-0.1, 0.0001));
      expect(read.radiusM, 150);
      expect(read.repeat, isTrue);
    });

    test('a line written before titles existed still loads', () {
      final read = LocationReminder.fromJson({
        'id': 'p-1',
        'what': 'buy milk',
        'whereQuery': 'grocery store',
        'placeName': 'Tesco, London',
        'lat': 51.5,
        'lng': -0.1,
      });
      expect(read, isNotNull);
      expect(read!.title, 'buy milk');
      expect(read.note, '');
      expect(read.repeat, isFalse);
    });

    test('a torn line refuses itself, and no centre means no fence', () {
      expect(LocationReminder.fromJson(null), isNull);
      expect(LocationReminder.fromJson({'id': 'lr-1'}), isNull);
      expect(
        LocationReminder.fromJson({
          'id': 'lr-1',
          'title': 'Milk',
          'placeName': 'Shop',
        }),
        isNull,
      );
    });

    test('the store adds, marks and deletes one reminder', () async {
      final tmp = await Directory.systemTemp.createTemp('loc_store');
      addTearDown(() => tmp.delete(recursive: true));
      final path = '${tmp.path}/s.json';
      final store = NexusStore(explicitPath: path);
      final reminder = _at();
      store.addPlaceReminder(reminder.toJson());
      expect(store.markPlaceReminderFired('lr-1'), isTrue);
      expect(store.markPlaceReminderFired('lr-none'), isFalse);
      await store.save();

      final reloaded = NexusStore(explicitPath: path);
      await reloaded.load();
      final lines = reloaded.placeReminders
          .map(LocationReminder.fromJson)
          .whereType<LocationReminder>()
          .toList();
      expect(lines, hasLength(1));
      expect(lines.single.isDone, isTrue);

      expect(reloaded.removePlaceReminder('lr-1'), isTrue);
      expect(reloaded.removePlaceReminder('lr-1'), isFalse);
      expect(reloaded.placeReminders, isEmpty);
    });

    test('a repeat arrival updates the stored last time', () async {
      final tmp = await Directory.systemTemp.createTemp('loc_repeat');
      addTearDown(() => tmp.delete(recursive: true));
      final store = NexusStore(explicitPath: '${tmp.path}/s.json')
        ..addPlaceReminder(_at(repeat: true).toJson());
      final at = DateTime(2026, 12, 14, 8, 30);
      expect(store.markPlaceReminderArrived('lr-1', at), isTrue);
      final read = LocationReminder.fromJson(store.placeReminders.single);
      expect(read!.isDone, isFalse);
      expect(read.lastFiredAt, at);
    });
  });

  group('platform fences', () {
    late List<MethodCall> calls;

    setUp(() {
      calls = [];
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
    });

    test(
      'one fence, with the words and the circle the notification needs',
      () async {
        final reminder = _at(note: 'Corner shop', repeat: true);
        await LocationGeofences().sync([reminder]);
        final syncs = [
          for (final call in calls)
            if (call.method == 'syncLocationGeofences') call,
        ];
        expect(syncs, hasLength(1));
        final fence =
            ((syncs.single.arguments as Map)['fences'] as List).single as Map;
        expect(fence['id'], 'lr-1');
        expect(fence['title'], 'Pick up milk');
        expect(fence['note'], 'Corner shop');
        expect(fence['placeName'], 'Corner shop');
        expect(fence['radiusM'], 150);
        expect(fence['lat'], closeTo(51.5, 0.0001));
        expect(fence['lng'], closeTo(-0.1, 0.0001));
        expect(fence['repeat'], isTrue);
        expect(
          fence['notificationId'],
          LocationGeofences.notificationId('lr-1'),
        );
      },
    );

    test(
      'a done reminder is never fenced, and its old fence is dropped',
      () async {
        final fences = LocationGeofences();
        final reminder = _at();
        await fences.sync([reminder]);
        calls.clear();
        await fences.sync([reminder.markFired()]);
        final removals = [
          for (final call in calls)
            if (call.method == 'removeLocationGeofences') call,
        ];
        expect(removals, hasLength(1));
        expect((removals.single.arguments as Map)['ids'], ['lr-1']);
        expect(
          calls.where((call) => call.method == 'syncLocationGeofences'),
          isEmpty,
        );
      },
    );

    test('a repeat reminder stays armed after its arrival mark', () async {
      final fences = LocationGeofences();
      final reminder = _at(repeat: true);
      await fences.sync([reminder]);
      calls.clear();
      await fences.sync([reminder.settle(DateTime(2026, 12, 14, 9))]);
      expect(
        calls.where((call) => call.method == 'removeLocationGeofences'),
        isEmpty,
      );
    });

    test('notification ids are stable and distinct', () {
      final first = LocationGeofences.notificationId('lr-abc');
      expect(LocationGeofences.notificationId('lr-abc'), first);
      expect(first >= 0 && first <= 0x7fffffff, isTrue);
      expect(LocationGeofences.notificationId('lr-abd'), isNot(first));
    });

    test('collecting fires clears what the platform recorded', () async {
      const channel = MethodChannel('dev.nexus.nexus/location');
      var read = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method != 'takeFiredLocationIds') return null;
            if (read) return <String>[];
            read = true;
            return ['lr-1'];
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final fences = LocationGeofences(channel: channel);
      expect(await fences.takeFiredIds(), ['lr-1']);
      expect(await fences.takeFiredIds(), isEmpty);
    });
  });

  group('permission', () {
    late Map<String, dynamic>? answer;

    setUp(() {
      answer = null;
      const channel = MethodChannel('dev.nexus.nexus/location');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => answer);
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
    });

    test('granted is granted, with no message', () async {
      answer = {'ok': true};
      final result = await ReminderLocation.requestAlways();
      expect(result.granted, isTrue);
      expect(result.message, isNull);
    });

    test('a denial says what still works, and points at settings', () async {
      answer = {'ok': false, 'permanentlyDenied': false};
      final result = await ReminderLocation.requestAlways();
      expect(result.granted, isFalse);
      expect(result.message, contains('Always'));
      expect(result.message, contains('Settings'));
    });

    test('denied forever says exactly what to change', () async {
      answer = {'ok': false, 'permanentlyDenied': true};
      final result = await ReminderLocation.requestAlways();
      expect(result.granted, isFalse);
      expect(result.message, contains('Location is off'));
      expect(result.message, contains('Always'));
    });

    test('the reason is one plain sentence about this phone', () {
      expect(ReminderLocation.reason, contains('location'));
      expect(ReminderLocation.reason, contains('this phone'));
    });
  });

  group('the assistant path', () {
    test('off refuses, and fences nothing', () async {
      final kept = <LocationReminder>[];
      final setup = LocationReminderSetup();
      final said = await setup.register(
        allowed: false,
        title: 'buy milk',
        place: 'Corner shop',
        lat: 51.5,
        lng: -0.1,
        known: kept,
        onPersist: kept.add,
      );
      expect(said, contains('off'));
      expect(kept, isEmpty);
    });

    test('a name with no coordinates points at the screen', () async {
      final kept = <LocationReminder>[];
      final said = await LocationReminderSetup().register(
        allowed: true,
        title: 'buy milk',
        place: 'Corner shop',
        known: kept,
        onPersist: kept.add,
      );
      expect(said, contains('Location reminders screen'));
      expect(kept, isEmpty);
    });

    test('coordinates save the reminder and answer in one sentence', () async {
      const channel = MethodChannel('dev.nexus.nexus/location');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final kept = <LocationReminder>[];
      final said =
          await LocationReminderSetup(
            geofences: LocationGeofences(channel: channel),
          ).register(
            allowed: true,
            title: 'buy milk',
            place: 'Corner shop',
            lat: 51.5,
            lng: -0.1,
            note: 'The one on the corner',
            repeat: true,
            known: kept,
            onPersist: kept.add,
          );
      expect(kept, hasLength(1));
      expect(kept.single.note, 'The one on the corner');
      expect(kept.single.repeat, isTrue);
      expect(
        said,
        'I will remind you to buy milk when you arrive at Corner '
        'shop.',
      );
      expect(
        calls.where((call) => call.method == 'syncLocationGeofences'),
        hasLength(1),
      );
    });

    test('the runner gates the tool, then passes the coordinates', () async {
      final seen = <(String, String, double?, double?, ShopKind?)>[];
      final runner = LocalToolRunner(
        fetch: (name, from) async => 'unused',
        locationRemindersAllowed: () => false,
        remindAtPlace: (what, where, lat, lng, shop) async {
          seen.add((what, where, lat, lng, shop));
          return 'fenced';
        },
      );
      final refusal = await runner.run(
        const ToolCall(NexusTool.setLocationReminder, {
          'what': 'buy milk',
          'where': 'Corner shop',
          'lat': 51.5,
          'lng': -0.1,
        }),
      );
      expect(refusal, contains('off'));
      expect(seen, isEmpty);

      final on = LocalToolRunner(
        fetch: (name, from) async => 'unused',
        locationRemindersAllowed: () => true,
        remindAtPlace: (what, where, lat, lng, shop) async {
          seen.add((what, where, lat, lng, shop));
          return 'fenced for $what at $where';
        },
      );
      expect(
        await on.run(
          const ToolCall(NexusTool.setLocationReminder, {
            'what': 'buy milk',
            'where': 'Corner shop',
            'lat': '51.5',
            'lng': '-0.1',
          }),
        ),
        'fenced for buy milk at Corner shop',
      );
      expect(seen.single, ('buy milk', 'Corner shop', 51.5, -0.1, null));
    });

    test('the place tool asks for a place, not a time', () {
      expect(
        toolRefusal(
          ToolCall(NexusTool.setLocationReminder, {
            'what': 'take milk',
            'when': '18:00',
          }),
          'remind me to take milk at 6pm',
        ),
        'the ask names a time, not a place or a shop',
      );
      expect(
        toolRefusal(
          ToolCall(NexusTool.setLocationReminder, {
            'what': 'buy milk',
            'where': 'Corner shop',
          }),
          'remind me to buy milk when I get to the corner shop',
        ),
        isNull,
      );
    });
  });

  group('the screen', () {
    Future<MeshService> boot(WidgetTester tester, String path) async {
      late MeshService mesh;
      await tester.runAsync(() async {
        final store = NexusStore(explicitPath: path);
        store.autoUpdate = false;
        store.broadcastDiscovery = false;
        mesh = MeshService(
          identity: DeviceInfo(
            id: 'loc-screen-device',
            name: 'Location Phone',
            platform: 'android',
          ),
          store: store,
        );
      });
      addTearDown(() => tester.runAsync(mesh.stop));
      return mesh;
    }

    Future<void> pump(WidgetTester tester, MeshService mesh) async {
      tester.view.physicalSize = const Size(420, 2200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNexusTheme(),
          home: LocationRemindersView(mesh: mesh),
        ),
      );
      await tester.pump();
    }

    Future<void> fillAndSave(WidgetTester tester) async {
      // The form opens on the shop-kind choice; these tests walk a place.
      await tester.tap(find.text('A place I pick'));
      await tester.pump();
      await tester.enterText(find.byType(TextField).at(0), 'Pick up milk');
      await tester.enterText(find.byType(TextField).at(1), 'The corner one');
      await tester.enterText(find.byType(TextField).at(2), 'Corner shop');
      await tester.enterText(find.byType(TextField).at(3), '51.5');
      await tester.enterText(find.byType(TextField).at(4), '-0.1');
      await tester.tap(find.text('Save reminder'));
      await tester.pump();
      // The form's route finishes leaving before the list is the only place
      // its words appear.
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('denied on the first reminder: keeps the form and offers '
        'settings', (tester) async {
      final tmp = Directory.systemTemp.createTempSync('loc_denied');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final mesh = await boot(tester, '${tmp.path}/s.json');
      ReminderLocation.debugRequestOverride = () async =>
          const LocationPermissionResult(
            granted: false,
            message:
                'Location is off for Nexus. Open Settings and set '
                'Location to “Always”.',
          );
      addTearDown(() => ReminderLocation.debugRequestOverride = null);

      await pump(tester, mesh);
      expect(find.text('No place reminders yet'), findsOneWidget);
      await tester.tap(find.text('Add reminder'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await fillAndSave(tester);

      expect(find.textContaining('Location is off'), findsOneWidget);
      expect(find.text('Open settings'), findsOneWidget);
      expect(find.text('Save reminder'), findsOneWidget);
      expect(mesh.store.placeReminders, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('granted: the reminder is listed, stored and can be deleted', (
      tester,
    ) async {
      final tmp = Directory.systemTemp.createTempSync('loc_granted');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final mesh = await boot(tester, '${tmp.path}/s.json');
      ReminderLocation.debugRequestOverride = () async =>
          const LocationPermissionResult(granted: true);
      addTearDown(() => ReminderLocation.debugRequestOverride = null);

      await pump(tester, mesh);
      await tester.tap(find.text('Add reminder'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await fillAndSave(tester);

      expect(find.text('Pick up milk'), findsOneWidget);
      expect(find.textContaining('150 m'), findsWidgets);
      expect(mesh.store.placeReminders, hasLength(1));
      expect(mesh.store.locationReminders, isTrue);

      await tester.tap(find.byTooltip('Delete Pick up milk'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(mesh.store.placeReminders, isEmpty);
      expect(find.text('No place reminders yet'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a bad latitude is refused before anything is asked', (
      tester,
    ) async {
      final tmp = Directory.systemTemp.createTempSync('loc_bad');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final mesh = await boot(tester, '${tmp.path}/s.json');
      var asked = 0;
      ReminderLocation.debugRequestOverride = () async {
        asked++;
        return const LocationPermissionResult(granted: true);
      };
      addTearDown(() => ReminderLocation.debugRequestOverride = null);

      await pump(tester, mesh);
      await tester.tap(find.text('Add reminder'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('A place I pick'));
      await tester.pump();
      await tester.enterText(find.byType(TextField).at(0), 'Pick up milk');
      await tester.enterText(find.byType(TextField).at(2), 'Corner shop');
      await tester.enterText(find.byType(TextField).at(3), '200');
      await tester.enterText(find.byType(TextField).at(4), '-0.1');
      await tester.tap(find.text('Save reminder'));
      await tester.pump();

      expect(find.textContaining('between -90 and 90'), findsOneWidget);
      expect(asked, 0);
      expect(mesh.store.placeReminders, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
