// Two coordinates, one distance. Small enough to be one file, and used by both
// halves of location reminders: the arrival check and the shop search.
import 'dart:math' as math;

/// Mean Earth radius, metres.
const double earthRadiusM = 6371008.8;

/// Great-circle distance between two fixes, in metres.
///
/// Haversine, not a flat approximation: a 150 m circle is far below the
/// distance where a degree of longitude can be treated as constant, and the
/// cost of the trigonometric form is nothing next to a GPS fix.
double distanceMeters(double lat1, double lng1, double lat2, double lng2) {
  final dLat = _radians(lat2 - lat1);
  final dLng = _radians(lng2 - lng1);
  final a =
      math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(_radians(lat1)) *
          math.cos(_radians(lat2)) *
          math.sin(dLng / 2) *
          math.sin(dLng / 2);
  // asin of the clamped root: rounding can push an identical pair a hair
  // above 1, and asin(>1) is NaN.
  return 2 * earthRadiusM * math.asin(math.min(1, math.sqrt(a)));
}

double _radians(double degrees) => degrees * math.pi / 180;

/// A point [north] and [east] metres from ([lat], [lng]). For tests and for
/// the screen's "500 m from where I searched" rule.
(double, double) offsetMetres(
  double lat,
  double lng,
  double north,
  double east,
) {
  const metresPerDegreeLat = 111195.0;
  final metresPerDegreeLng = metresPerDegreeLat * math.cos(lat * math.pi / 180);
  return (
    lat + north / metresPerDegreeLat,
    lng + east / (metresPerDegreeLng == 0 ? 1 : metresPerDegreeLng),
  );
}
