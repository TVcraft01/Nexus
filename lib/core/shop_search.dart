// Finding shops near the phone, with OpenStreetMap's Overpass API.
//
// No account, no key, no cloud of ours: one public query, answered with the
// shops of one kind within a small circle. The nearest three are kept and
// cached beside the reminder, so the next check costs no network. The cache is
// redone when the phone has moved more than [LocationReminder.moveRefreshM] or
// the answer is older than a day — and never while the phone is offline: a
// failed search returns null and leaves the fences already armed untouched.
//
// Query and parse are separate functions, so the tests drive the real query
// text and a real Overpass answer without a socket.
import 'dart:convert';
import 'dart:io';

import 'geo_distance.dart';
import 'shop_kinds.dart';

/// One shop the phone may walk into.
class Shop {
  const Shop({
    required this.id,
    required this.name,
    required this.lat,
    required this.lng,
  });

  /// OpenStreetMap's own id, prefixed with its type: `node/123`. Stable across
  /// searches, which is what lets a fence keep its identity.
  final String id;
  final String name;
  final double lat;
  final double lng;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'lat': lat,
    'lng': lng,
  };

  static Shop? fromJson(Map<String, dynamic>? data) {
    if (data == null) return null;
    final id = data['id']?.toString();
    final name = data['name']?.toString();
    final lat = (data['lat'] as num?)?.toDouble();
    final lng = (data['lng'] as num?)?.toDouble();
    if (id == null || id.isEmpty || lat == null || lng == null) return null;
    return Shop(
      id: id,
      name: name == null || name.isEmpty ? 'Shop' : name,
      lat: lat,
      lng: lng,
    );
  }
}

/// Finds shops of one kind near a point.
///
/// A null answer means the search could not be made (no network, a bad
/// answer). An empty list means it worked and found nothing there. The two
/// read differently on screen, so they are not collapsed.
abstract class ShopSearch {
  Future<List<Shop>?> search(
    ShopKind kind, {
    required double lat,
    required double lng,
    double radiusM = 2000,
  });
}

/// The nearest [limit] shops of this kind, from OpenStreetMap.
class OverpassShopSearch implements ShopSearch {
  OverpassShopSearch({Future<String> Function(Uri url)? fetch})
    : _fetch = fetch ?? _get;

  final Future<String> Function(Uri url) _fetch;

  /// How many shops are kept and fenced. Three is enough to cover the walk
  /// from the phone in most directions without arming the whole town.
  static const int limit = 3;

  @override
  Future<List<Shop>?> search(
    ShopKind kind, {
    required double lat,
    required double lng,
    double radiusM = 2000,
  }) async {
    final url = overpassUrl(kind, lat: lat, lng: lng, radiusM: radiusM);
    final body = await _fetch(url);
    if (body.isEmpty) return null;
    final shops = parseOverpass(body);
    if (shops == null) return null;
    final withDistance = [
      for (final shop in shops)
        (shop: shop, metres: distanceMeters(lat, lng, shop.lat, shop.lng)),
    ]..sort((a, b) => a.metres.compareTo(b.metres));
    return [for (final entry in withDistance.take(limit)) entry.shop];
  }

  /// The request Overpass answers: every filter of the kind, for nodes, ways
  /// and relations (a supermarket is often a building, not a point).
  ///
  /// `out center` makes a way answer with its middle, so a shop drawn as a
  /// polygon still has coordinates. The radius is rounded: Overpass does not
  /// need the last metre of a 2 km circle.
  static Uri overpassUrl(
    ShopKind kind, {
    required double lat,
    required double lng,
    double radiusM = 2000,
  }) {
    final around =
        'around:${radiusM.round()},${lat.toStringAsFixed(6)},'
        '${lng.toStringAsFixed(6)}';
    final lines = <String>[];
    for (final filter in kind.filters) {
      for (final type in const ['node', 'way', 'relation']) {
        lines.add('  $type$filter($around);');
      }
    }
    final query =
        '[out:json][timeout:20];\n(\n${lines.join('\n')}\n);\nout center 40;';
    return Uri.https('overpass-api.de', '/api/interpreter', {'data': query});
  }

  /// The shops in an Overpass answer, or null when the text is not one.
  ///
  /// A shop with no coordinate (a relation with no centre, a way without
  /// geometry) is dropped: a fence needs a centre. A shop with no name is kept
  /// under the kind's label, because the walk matters more than the label.
  static List<Shop>? parseOverpass(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return null;
      final elements = decoded['elements'];
      if (elements is! List) return null;
      final shops = <Shop>[];
      for (final raw in elements) {
        if (raw is! Map) continue;
        final type = raw['type']?.toString() ?? 'node';
        final id = raw['id']?.toString();
        if (id == null || id.isEmpty) continue;
        final center = raw['center'];
        final lat =
            (raw['lat'] as num?)?.toDouble() ??
            (center is Map ? (center['lat'] as num?)?.toDouble() : null);
        final lng =
            (raw['lon'] as num?)?.toDouble() ??
            (center is Map ? (center['lon'] as num?)?.toDouble() : null);
        if (lat == null || lng == null) continue;
        final tags = raw['tags'];
        final name = tags is Map ? tags['name']?.toString() : null;
        shops.add(
          Shop(
            id: '$type/$id',
            name: name == null || name.trim().isEmpty ? 'Shop' : name.trim(),
            lat: lat,
            lng: lng,
          ),
        );
      }
      return shops;
    } catch (_) {
      return null;
    }
  }

  /// The real request, with the User-Agent Overpass's usage policy asks for.
  /// Anything but a 200 is an empty answer, which the caller reads as "no
  /// network" rather than "no shops".
  static Future<String> _get(Uri url) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(url);
      request.headers.set(
        HttpHeaders.userAgentHeader,
        'Nexus/1.0 (location reminders; nearest shops for a task)',
      );
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) return '';
      return await response.transform(utf8.decoder).join();
    } catch (_) {
      return '';
    } finally {
      client.close();
    }
  }
}

/// The distance from [lat], [lng] to the nearest cached shop, or infinity when
/// there is none. Used by the screen to say how close the phone is.
double nearestShopMetres(Iterable<Shop> shops, double lat, double lng) {
  var best = double.infinity;
  for (final shop in shops) {
    final metres = distanceMeters(lat, lng, shop.lat, shop.lng);
    if (metres < best) best = metres;
  }
  return best;
}
