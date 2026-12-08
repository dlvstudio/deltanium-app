// One-off setup for the live tests: makes the fixed QA identities (file QA_IDENTITIES, never printed) and has each
// publish its ML-KEM / ML-DSA keys the way the app does after sign-in (free first binding with proof of work).
// Then top them up with test D: SIM_USERS=$QA_IDENTITIES python3 -I ops/testnet-sim/sim.py topup 1000000
// Runs only with LIVE_TESTNET=1, DELTANIUM_NATIVE_CRYPTO=1 and QA_SETUP=1.
import 'dart:io';

import 'package:deltanium_app/config/network.dart';
import 'package:deltanium_app/services/auth_service.dart';
import 'package:deltanium_app/services/pq_key_directory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'qa_identities.dart';

void main() {
  final enabled = Platform.environment['LIVE_TESTNET'] == '1' &&
      Platform.environment['DELTANIUM_NATIVE_CRYPTO'] == '1' &&
      Platform.environment['QA_SETUP'] == '1' &&
      qaIdentitiesPath() != null;

  test('QA identities exist and have published their post-quantum keys', () async {
    expect(Network.name, 'deltanium-test');
    SharedPreferences.setMockInitialValues({});
    final list = loadOrCreateQaIdentities(qaIdentitiesPath()!, ['A', 'B', 'C']);
    for (final e in list) {
      await AuthService().setCurrentUser({'email': e['email'], 'mnemonic': e['mnemonic'], 'publicKey': e['pk']});
      PqKeyDirectory.clear();
      final ok = await PqKeyDirectory.ensurePublished();
      // ignore: avoid_print
      print('${e['name']} ${(e['pk'] as String).substring(0, 10)} keys published: $ok');
      expect(ok, isTrue, reason: '${e['name']} published ML-KEM and ML-DSA');
    }
    PqKeyDirectory.clear();
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 5)));
}
