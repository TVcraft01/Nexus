// A live check of the shop search, against the real public services.
//
//     dart run tool/shop_search_probe.dart [lat] [lng] [kind]
//
// It prints which service answered, how long it took, and the shops it found.
// The default point is La Plagne, where the fallback chain was first tested:
// every Overpass server refused there and Nominatim answered.
//
// This is not a test: it needs the network, and the network is other people's
// servers. The tests in test/shop_reminders_test.dart prove the parsing and the
// fallback order without a socket; this tool answers "does it work today".
import 'dart:io';

import 'package:nexus/core/shop_kinds.dart';
import 'package:nexus/core/shop_search.dart';

Future<void> main(List<String> args) async {
  final lat = args.isNotEmpty ? double.tryParse(args[0]) : 45.5138;
  final lng = args.length > 1 ? double.tryParse(args[1]) : 6.6976;
  final kind =
      shopKindById(args.length > 2 ? args[2] : 'supermarket') ??
      kShopKinds.first;
  if (lat == null || lng == null) {
    stderr.writeln(
      'Usage: dart run tool/shop_search_probe.dart [lat] [lng] [kind]',
    );
    exitCode = 2;
    return;
  }

  stdout.writeln('Services, in order: ${describeSources()}');
  stdout.writeln('Search: ${kind.label} near $lat, $lng');

  final search = PublicShopSearch();
  final started = DateTime.now();
  final shops = await search.search(kind, lat: lat, lng: lng);
  final elapsed = DateTime.now().difference(started).inMilliseconds;

  stdout.writeln(
    'Answered by: ${search.lastSource ?? 'nothing'} ($elapsed ms)',
  );
  if (shops == null) {
    stdout.writeln('RESULT: no service answered. Fences already armed stay.');
    exitCode = 1;
    return;
  }
  stdout.writeln('RESULT: ${shops.length} shop(s)');
  for (final shop in shops) {
    stdout.writeln('  - ${shop.name} at ${shop.lat}, ${shop.lng} (${shop.id})');
  }
}
