import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/l10n/countries/zh_cn.dart';

/// Exit country/region from ipinfo.io (no token).
///
/// Only queried while the VPN is connected, so the request itself exits
/// through the tunnel and ipinfo sees the real exit IP; when the engine
/// already reports an exit IPv4 it is looked up directly
/// (`https://ipinfo.io/<ip>/json`), otherwise `https://ipinfo.io/json`
/// resolves the caller's (tunneled) address. Country code is mapped to a
/// Chinese name locally; region/city are shown as ipinfo returns them.
/// Results are cached per exit IP for the process; failures return null
/// and the UI hides the row. Never blocks the UI: 5s timeout, async only.
class ExitGeo {
  const ExitGeo({this.ip, this.countryCode, this.region, this.city});

  final String? ip;
  final String? countryCode;
  final String? region;
  final String? city;

  String get countryZh =>
      kCountriesZhCn[countryCode?.trim().toUpperCase()] ?? (countryCode ?? '');

  /// e.g. 日本 · Tokyo · Tokyo (country in Chinese, region/city as-is).
  String get label => <String?>[
    countryZh,
    region,
    city,
  ].whereType<String>().where((v) => v.trim().isNotEmpty).join(' · ');

  bool get isEmpty => label.isEmpty;
}

class ExitGeoIpinfo {
  ExitGeoIpinfo._();

  static final Map<String, ExitGeo?> _cache = {};
  static final Map<String, Future<ExitGeo?>> _inflight = {};

  static Future<ExitGeo?> fetch({String? exitIp}) {
    // Only a literal IP may go into the path; anything else (corrupt
    // engine state with '/' or '..') falls back to the self lookup
    // instead of steering the request to another ipinfo endpoint.
    final parsed = exitIp == null
        ? null
        : InternetAddress.tryParse(exitIp.trim());
    final ip = parsed?.address;
    final key = (ip != null && ip.isNotEmpty) ? ip : 'self';
    if (_cache.containsKey(key)) return Future.value(_cache[key]);
    return _inflight.putIfAbsent(key, () async {
      try {
        final result = await _request(ip).timeout(
          const Duration(seconds: 5),
        );
        // Only cache a real result for a known exit IP. Caching null
        // (non-200 / empty body) would hide the row forever for that IP,
        // and caching 'self' would keep showing the previous exit's
        // region after a reconnect through a different exit.
        if (result != null && key != 'self') {
          if (_cache.length >= 64) _cache.clear();
          _cache[key] = result;
        }
        return result;
      } on Object {
        // Do not cache failures: a later reconnect may succeed.
        return null;
      } finally {
        _inflight.remove(key);
      }
    });
  }

  static Future<ExitGeo?> _request(String? ip) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..userAgent = 'ZERO';
    try {
      final uri = Uri.parse(
        ip != null && ip.isNotEmpty
            ? 'https://ipinfo.io/${Uri.encodeComponent(ip)}/json'
            : 'https://ipinfo.io/json',
      );
      final request = await client.getUrl(uri);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close();
      if (response.statusCode != 200) return null;
      // ipinfo's JSON is a few hundred bytes; cap the body so a broken
      // or hostile endpoint cannot stream unbounded data into memory.
      final buffer = StringBuffer();
      await for (final chunk in response.transform(utf8.decoder)) {
        buffer.write(chunk);
        if (buffer.length > 65536) return null;
      }
      final body = buffer.toString();
      final json = jsonDecode(body);
      if (json is! Map) return null;
      String? field(String name) {
        final v = json[name];
        return v is String && v.trim().isNotEmpty ? v.trim() : null;
      }

      final country = field('country');
      final geo = ExitGeo(
        ip: field('ip'),
        // Only a real ISO alpha-2 code is shown/mapped; anything else
        // from the payload is dropped rather than displayed raw.
        countryCode:
            country != null && RegExp(r'^[A-Za-z]{2}$').hasMatch(country)
                ? country.toUpperCase()
                : null,
        region: field('region'),
        city: field('city'),
      );
      return geo.isEmpty ? null : geo;
    } finally {
      client.close(force: true);
    }
  }
}
