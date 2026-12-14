// Finding shops near the phone, with OpenStreetMap's public services.
//
// No account, no key, no cloud of ours. Two services are used, in this order:
//
// 1. **Overpass**, at a list of public servers. The first one (mail.ru) is the
//    only one that answered when this was built; overpass-api.de has been
//    known to refuse clients outright, and two other public servers answer with
//    an HTML error page. An HTML page is not a shop list, so every answer is
//    parsed as JSON and a page that is not JSON counts as a failure and moves
//    to the next server.
// 2. **Nominatim**, when every Overpass server fails. It searches the same
//    OpenStreetMap data by name inside a box around the phone, which is enough
//    to find the nearest supermarket.
//
// A plain User-Agent is always sent: both services ask for one and may refuse
// requests without it.
//
// The nearest three are kept and cached beside the reminder, so the next check
// costs no network. The cache is redone when the phone has moved more than
// LocationReminder.moveRefreshM or the answer is older than a day — and never
// while the phone is offline: a failed search returns null and leaves the
// fences already armed untouched.
//
// Query and parse are separate functions, so the tests drive the real query
// text and a real answer without a socket.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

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

/// The public services, in the order tried.
///
/// mail.ru first because it was the only Overpass server that answered during
/// the live check on 2026-12-14; the others are kept because a public server's
/// health changes, and one of them answering is better than none.
const List<String> kOverpassEndpoints = [
  'https://maps.mail.ru/osm/tools/overpass/api/interpreter',
  'https://overpass.kumi.systems/api/interpreter',
  'https://overpass.private.coffee/api/interpreter',
  'https://overpass-api.de/api/interpreter',
];

/// How many shops are kept and fenced. Three is enough to cover the walk from
/// the phone in most directions without arming the whole town.
const int kShopLimit = 3;

/// Every source, in order, until one answers with a real JSON answer.
///
/// An empty list stops the fallback: the service worked and there is nothing
/// there. Only failures (no answer, an HTML page, a timeout) move on. When
/// everything fails, the answer is null and the caller keeps the fences it
/// already has.
class PublicShopSearch implements ShopSearch {
  PublicShopSearch({List<ShopSearch>? sources})
    : sources =
          sources ??
          [
            for (final endpoint in kOverpassEndpoints)
              OverpassShopSearch(endpoint: Uri.parse(endpoint)),
            NominatimShopSearch(),
          ];

  final List<ShopSearch> sources;

  /// Which service answered last: the endpoint's host, `nominatim`, or null
  /// when nothing did. Read by the live probe and by nothing else.
  String? lastSource;

  @override
  Future<List<Shop>?> search(
    ShopKind kind, {
    required double lat,
    required double lng,
    double radiusM = 2000,
  }) async {
    lastSource = null;
    for (final source in sources) {
      final found = await source.search(
        kind,
        lat: lat,
        lng: lng,
        radiusM: radiusM,
      );
      if (found != null) {
        lastSource = switch (source) {
          final OverpassShopSearch overpass => overpass.endpoint.host,
          _ => 'nominatim',
        };
        return found;
      }
    }
    return null;
  }
}

/// The nearest [kShopLimit] shops of this kind, from one Overpass server.
class OverpassShopSearch implements ShopSearch {
  OverpassShopSearch({Future<String> Function(Uri url)? fetch, Uri? endpoint})
    : endpoint = endpoint ?? Uri.parse(kOverpassEndpoints.first),
      _fetch = fetch ?? httpGet;

  final Future<String> Function(Uri url) _fetch;

  /// The server this instance asks. The list lives in [kOverpassEndpoints].
  final Uri endpoint;

  @override
  Future<List<Shop>?> search(
    ShopKind kind, {
    required double lat,
    required double lng,
    double radiusM = 2000,
  }) async {
    final url = overpassUrl(
      kind,
      lat: lat,
      lng: lng,
      radiusM: radiusM,
      endpoint: endpoint,
    );
    final body = await _fetch(url);
    if (body.isEmpty) return null;
    // An HTML error page is a refusal, not a shop list: parseOverpass answers
    // null for it, and the caller moves to the next server.
    final shops = parseOverpass(body);
    if (shops == null) return null;
    return nearestShops(shops, lat: lat, lng: lng);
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
    Uri? endpoint,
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
    return (endpoint ?? Uri.parse(kOverpassEndpoints.first)).replace(
      queryParameters: {'data': query},
    );
  }

  /// The shops in an Overpass answer, or null when the text is not one.
  ///
  /// A shop with no coordinate (a relation with no centre, a way without
  /// geometry) is dropped: a fence needs a centre. A shop with no name is kept
  /// under `Shop`, because the walk matters more than the label.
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
}

/// The fallback: Nominatim's name search, bounded to a box around the phone.
///
/// It is not a tag search like Overpass: it looks for the words "supermarket"
/// near the phone. That is less exact about what the shop sells, and it is the
/// reason it is second. It answers with real OpenStreetMap places, and it
/// answered when every Overpass server refused.
class NominatimShopSearch implements ShopSearch {
  NominatimShopSearch({Future<String> Function(Uri url)? fetch})
    : _fetch = fetch ?? httpGet;

  final Future<String> Function(Uri url) _fetch;

  static const int limit = 20;

  @override
  Future<List<Shop>?> search(
    ShopKind kind, {
    required double lat,
    required double lng,
    double radiusM = 2000,
  }) async {
    final body = await _fetch(
      nominatimUrl(kind, lat: lat, lng: lng, radiusM: radiusM),
    );
    if (body.isEmpty) return null;
    final shops = parseNominatim(body);
    if (shops == null) return null;
    // The bounding box is square; the circle is not. Drop what is outside so
    // a shop 3 km away in a corner is not armed.
    final inside = [
      for (final shop in shops)
        if (distanceMeters(lat, lng, shop.lat, shop.lng) <= radiusM) shop,
    ];
    return nearestShops(inside, lat: lat, lng: lng);
  }

  /// The request: the kind's words, bounded to a box around the phone.
  static Uri nominatimUrl(
    ShopKind kind, {
    required double lat,
    required double lng,
    double radiusM = 2000,
  }) {
    final dLat = radiusM / 111195.0;
    final cosLat = math.cos(lat * math.pi / 180);
    final dLng = radiusM / (111195.0 * (cosLat.abs() < 0.01 ? 0.01 : cosLat));
    final viewbox =
        '${(lng - dLng).toStringAsFixed(5)},'
        '${(lat + dLat).toStringAsFixed(5)},'
        '${(lng + dLng).toStringAsFixed(5)},'
        '${(lat - dLat).toStringAsFixed(5)}';
    return Uri.https('nominatim.openstreetmap.org', '/search', {
      'q': kind.query.isEmpty ? kind.label.toLowerCase() : kind.query,
      'format': 'jsonv2',
      'limit': '$limit',
      'bounded': '1',
      'viewbox': viewbox,
    });
  }

  /// The shops in a Nominatim answer, or null when the text is not one.
  static List<Shop>? parseNominatim(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! List) return null;
      final shops = <Shop>[];
      for (final raw in decoded) {
        if (raw is! Map) continue;
        final lat = double.tryParse(raw['lat']?.toString() ?? '');
        final lng = double.tryParse(raw['lon']?.toString() ?? '');
        final type = raw['osm_type']?.toString() ?? 'node';
        final id = raw['osm_id']?.toString();
        if (lat == null || lng == null || id == null || id.isEmpty) continue;
        final name = raw['name']?.toString();
        final display = raw['display_name']?.toString() ?? '';
        shops.add(
          Shop(
            id: '$type/$id',
            name: (name != null && name.trim().isNotEmpty)
                ? name.trim()
                : display.split(',').first.trim(),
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
}

/// The nearest [kShopLimit] shops, sorted by distance from the phone.
List<Shop> nearestShops(
  Iterable<Shop> shops, {
  required double lat,
  required double lng,
}) {
  final withDistance = [
    for (final shop in shops)
      (shop: shop, metres: distanceMeters(lat, lng, shop.lat, shop.lng)),
  ]..sort((a, b) => a.metres.compareTo(b.metres));
  return [for (final entry in withDistance.take(kShopLimit)) entry.shop];
}

/// The one GET both services share: a plain User-Agent (both ask for one),
/// JSON accepted, and anything but a 200 answered as empty text — which every
/// caller reads as "this service did not answer".
Future<String> httpGet(Uri url) async {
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

/// A readable list of the services tried, for the live probe.
String describeSources() => [
  ...kOverpassEndpoints,
  'https://nominatim.openstreetmap.org/search',
].join(' -> ');
