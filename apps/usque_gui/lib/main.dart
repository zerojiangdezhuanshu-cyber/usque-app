import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'Flagpedia country and region flags',
    ], await rootBundle.loadString('assets/licenses/flagpedia.txt'));
  });
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'BoringTun',
    ], await rootBundle.loadString('assets/licenses/boringtun.txt'));
    yield LicenseEntryWithLineBreaks(const [
      'curve25519-dalek',
    ], await rootBundle.loadString('assets/licenses/curve25519-dalek.txt'));
    yield LicenseEntryWithLineBreaks(const [
      'x25519-dalek',
    ], await rootBundle.loadString('assets/licenses/x25519-dalek.txt'));
  });
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'OpenVPN 3 Core',
      'Mbed TLS',
      'Asio',
      'LZ4',
      'xxHash',
    ], await rootBundle.loadString('assets/licenses/vpngate.txt'));
  });
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'wgcf registration protocol reference',
    ], await rootBundle.loadString('assets/licenses/wgcf.txt'));
  });
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'Proton go-srp algorithm and interoperability vectors',
    ], await rootBundle.loadString('assets/licenses/proton-srp.txt'));
  });
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'Cloudflare Tunnel connector (cloudflared)',
    ], await rootBundle.loadString('assets/licenses/cloudflared.txt'));
  });
  runApp(const UsqueBootstrap());
}
