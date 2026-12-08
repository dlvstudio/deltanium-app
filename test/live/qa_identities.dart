// Fixed testnet QA identities for the live tests, kept in a local file (QA_IDENTITIES, mode 0600) that the tests read
// and never print. Each entry carries what ops/testnet-sim/sim.py needs to top it up (pk, d, dsaSeed) and the recovery
// phrase the app uses. Testnet only: these keys hold test D and nothing else.
import 'dart:convert';
import 'dart:io';

import 'package:bip39/bip39.dart' as bip39;
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/pq_dsa.dart';
import 'package:deltanium_app/services/registration_service.dart';

String? qaIdentitiesPath() {
  final p = Platform.environment['QA_IDENTITIES']?.trim() ?? '';
  return p.isEmpty ? null : p;
}

Map<String, dynamic> _entry(String name, String mnemonic) {
  final kp = CryptoService.generateKeyPairFromMnemonic(mnemonic);
  final xi = PqDsa.seedFromMnemonic(mnemonic);
  return {
    'name': 'qa-app-$name',
    'email': 'qa-app-${name.toLowerCase()}@example.test',
    'pk': CryptoService.getPublicKeyHex(kp),
    'd': kp.d!.toRadixString(16).padLeft(64, '0'),
    'dsaSeed': xi.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
    'mnemonic': mnemonic,
  };
}

/// Reads the file, creating any of [names] that are missing (new recovery phrases).
List<Map<String, dynamic>> loadOrCreateQaIdentities(String path, List<String> names) {
  final f = File(path);
  final list = f.existsSync() ? (json.decode(f.readAsStringSync()) as List).cast<Map<String, dynamic>>() : <Map<String, dynamic>>[];
  var changed = false;
  for (final n in names) {
    if (list.any((e) => e['name'] == 'qa-app-$n')) continue;
    list.add(_entry(n, bip39.generateMnemonic()));
    changed = true;
  }
  if (changed) {
    f.writeAsStringSync(json.encode(list));
    Process.runSync('chmod', ['600', path]);
  }
  return list;
}

RegisteredIdentity? qaIdentity(String name) {
  final path = qaIdentitiesPath();
  if (path == null || !File(path).existsSync()) return null;
  final list = (json.decode(File(path).readAsStringSync()) as List).cast<Map<String, dynamic>>();
  final e = list.where((e) => e['name'] == 'qa-app-$name').firstOrNull;
  return e == null ? null : RegisteredIdentity(e['mnemonic'] as String, e['pk'] as String);
}
