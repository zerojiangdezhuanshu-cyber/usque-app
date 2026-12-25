import 'dart:io';

const cloudflareDohUrl = 'https://cloudflare-dns.com/dns-query';
const cloudflareDotServer = 'one.one.one.one';
const cloudflareDnsBootstrapIps = <String>[
  '1.1.1.1',
  '1.0.0.1',
  '2606:4700:4700::1111',
  '2606:4700:4700::1001',
];

bool validDirectDnsName(String value) {
  if (value.isEmpty ||
      value.runes.length > 253 ||
      value.trim() != value ||
      InternetAddress.tryParse(value) != null) {
    return false;
  }
  if (value.runes.any((rune) => rune <= 32 || rune == 127) ||
      _invalidNamePattern.hasMatch(value)) {
    return false;
  }
  return value
      .split('.')
      .every(
        (label) =>
            label.isNotEmpty &&
            label.runes.length <= 63 &&
            !label.startsWith('-') &&
            !label.endsWith('-') &&
            label.runes.every(
              (rune) =>
                  rune > 127 ||
                  (rune >= 0x61 && rune <= 0x7a) ||
                  (rune >= 0x41 && rune <= 0x5a) ||
                  (rune >= 0x30 && rune <= 0x39) ||
                  rune == 0x2d,
            ),
      );
}

final RegExp _invalidNamePattern = RegExp(r'[:/\\?#@%*\[\]\s]');
final RegExp _invalidPathPattern = RegExp(r'[?#\\\s]');
final RegExp _dohUrlPattern = RegExp(
  r'^https://([^/:?#]+)(?::([0-9]+))?(/[^?#]*)?$',
  caseSensitive: false,
);

bool validDirectDnsPath(String value) =>
    value.startsWith('/') &&
    !value.startsWith('//') &&
    value.length <= 256 &&
    !value.contains('://') &&
    !_invalidPathPattern.hasMatch(value) &&
    value.codeUnits.every((unit) => unit >= 33 && unit <= 126);

/// UI adapter for the existing persisted server_name, port and doh_path fields.
/// Keep the raw path rather than normalizing/decoding it through Uri, so legacy
/// percent escapes, repeated slashes and custom paths retain their meaning.
class DohEndpoint {
  const DohEndpoint(this.serverName, this.port, this.path);

  final String serverName;
  final int port;
  final String path;

  String get url =>
      'https://$serverName'
      '${port == 0 || port == 443 ? '' : ':$port'}'
      '${path.isEmpty ? '/dns-query' : path}';

  static DohEndpoint? tryParse(String value) {
    final match = _dohUrlPattern.firstMatch(value);
    if (match == null || match.end != value.length) return null;
    final name = match[1]!;
    final port = match[2] == null ? 443 : int.tryParse(match[2]!);
    final path = match[3] ?? '/dns-query';
    if (!validDirectDnsName(name) ||
        port == null ||
        port < 1 ||
        port > 65535 ||
        !validDirectDnsPath(path)) {
      return null;
    }
    return DohEndpoint(name, port, path);
  }
}
