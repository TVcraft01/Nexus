// What URL Nexus is allowed to hand to another app.
//
// `open.url` also arrives from a paired peer, so the string is untrusted. Only
// ordinary public web links are opened: http/https, a real host, no user-info,
// no control characters, and never a loopback, private, link-local or local
// name that could reach a service on this device or its LAN.
import 'dart:io' show InternetAddress;

/// Refusal shown when a URL is not an ordinary public web link.
const String kOpenUrlRefused =
    'I only open public web links. That link stays closed.';

/// Normalizes [raw] into a Uri when it is a safe public http(s) link, or null.
Uri? safeOpenUri(String raw) {
  final String text = raw.trim();
  if (text.isEmpty || text.length > 2048) return null;
  if (text.contains(RegExp(r'[\x00-\x1f\x7f\\]'))) return null;
  // Anything with a scheme must be http(s). Bare names get https:// so
  // "open example.com" still works; "javascript:..." does not.
  final bool hasScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(text);
  final String candidate = hasScheme ? text : 'https://$text';
  final Uri? uri = Uri.tryParse(candidate);
  if (uri == null) return null;
  final String scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (!uri.hasAuthority || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return null;
  }
  if (uri.host.contains(RegExp(r'[\s%]'))) return null;
  if (!_publicHost(uri.host)) return null;
  return uri;
}

bool _publicHost(String rawHost) {
  final String host = rawHost
      .toLowerCase()
      .replaceFirst(RegExp(r'\.$'), '');
  if (host.isEmpty) return false;
  if (host == 'localhost' ||
      host.endsWith('.localhost') ||
      host.endsWith('.local') ||
      host.endsWith('.internal') ||
      host.endsWith('.home.arpa')) {
    return false;
  }
  final InternetAddress? address = InternetAddress.tryParse(host);
  if (address != null) {
    final List<int> bytes = address.rawAddress;
    if (address.isLoopback ||
        address.isLinkLocal ||
        address.isMulticast ||
        bytes.every((int b) => b == 0)) {
      return false;
    }
    if (bytes.length == 4) {
      final int a = bytes[0];
      final int b = bytes[1];
      if (a == 0 || a == 10 || a == 127 || a >= 224) return false;
      if (a == 100 && b >= 64 && b <= 127) return false; // CGNAT
      if (a == 169 && b == 254) return false;
      if (a == 172 && b >= 16 && b <= 31) return false;
      if (a == 192 && b == 168) return false;
      if (a == 198 && (b == 18 || b == 19)) return false;
      return true;
    }
    if (bytes.length == 16) {
      // fc00::/7 unique local and fe80::/10 link local are covered by flags;
      // IPv4-mapped addresses (::ffff:a.b.c.d) follow the IPv4 checks.
      final bool mapped =
          bytes.sublist(0, 10).every((int b) => b == 0) &&
          bytes[10] == 0xff &&
          bytes[11] == 0xff;
      if (mapped) {
        final int a = bytes[12];
        final int b = bytes[13];
        if (a == 0 || a == 10 || a == 127 || a >= 224) return false;
        if (a == 169 && b == 254) return false;
        if (a == 172 && b >= 16 && b <= 31) return false;
        if (a == 192 && b == 168) return false;
        return true;
      }
      if ((bytes[0] & 0xfe) == 0xfc) return false; // fc00::/7
      return true;
    }
  }
  // A public DNS name has at least one dot and ordinary label characters.
  if (!host.contains('.')) return false;
  return RegExp(r'^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$')
      .hasMatch(host);
}
