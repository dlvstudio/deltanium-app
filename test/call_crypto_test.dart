import 'dart:convert';
import 'dart:math';

import 'package:deltanium_app/services/call/call_crypto.dart';
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/pq_dsa.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const phraseA = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
  const phraseB = 'zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo wrong';
  const phraseC = 'legal winner thank year wave sausage worth useful legal winner thank yellow';
  late String a, b, c, dsaA, dsaB, dsaC;
  final now = DateTime.utc(2026, 12, 8, 12);

  setUpAll(() {
    a = CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(phraseA));
    b = CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(phraseB));
    c = CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(phraseC));
    dsaA = PqDsa.publicKeyBase64(phraseA);
    dsaB = PqDsa.publicKeyBase64(phraseB);
    dsaC = PqDsa.publicKeyBase64(phraseC);
  });

  (String, CallOfferSecrets) offer({String callId = 'call-1', DateTime? at}) => CallCrypto.makeOffer(
      callId: callId, from: a, to: b, media: 'video', sdp: 'v=0 sdp-of-A fingerprint:AA', mnemonic: phraseA, now: at ?? now);

  test('both ends derive the same keys, crosswise, and the same SAS', () {
    final (env, secrets) = offer();
    final o = CallCrypto.openOffer(env, fromKey: a, fromDsa: dsaA, me: b, now: now);
    expect(o.sdp, contains('sdp-of-A'));
    expect(o.media, 'video');
    final (ans, keysB) = CallCrypto.makeAnswer(offer: o, from: b, to: a, sdp: 'v=0 sdp-of-B', mnemonic: phraseB, now: now);
    final (answer, keysA) = CallCrypto.openAnswer(ans, secrets, fromKey: b, fromDsa: dsaB, me: a, now: now);
    expect(answer.sdp, contains('sdp-of-B'));
    expect(keysA.send, keysB.receive);
    expect(keysA.receive, keysB.send);
    expect(keysA.send, isNot(keysA.receive), reason: 'one key per direction');
    expect(keysA.sas, keysB.sas);
    expect(keysA.sas.split(' '), hasLength(4));
    expect(keysA.send.length, 32);

    // Ratcheting on both ends keeps them in step and changes the keys.
    final oldSend = List<int>.from(keysA.send);
    final rA = CallCrypto.ratchet(keysA, caller: true);
    final rB = CallCrypto.ratchet(keysB, caller: false);
    expect(rA.send, rB.receive);
    expect(rA.send, isNot(oldSend));
    keysA.forget();
    expect(keysA.send.every((x) => x == 0), isTrue, reason: 'old keys wiped');
    expect(rA.send, rB.receive, reason: 'wiping old keys leaves the new ones intact');
  });

  test('every call gets fresh keys', () {
    final (e1, s1) = offer(callId: 'x1');
    final (e2, s2) = offer(callId: 'x1');
    final k1 = CallCrypto.makeAnswer(
        offer: CallCrypto.openOffer(e1, fromKey: a, fromDsa: dsaA, me: b, now: now), from: b, to: a, sdp: 's', mnemonic: phraseB, now: now).$2;
    final k2 = CallCrypto.makeAnswer(
        offer: CallCrypto.openOffer(e2, fromKey: a, fromDsa: dsaA, me: b, now: now), from: b, to: a, sdp: 's', mnemonic: phraseB, now: now).$2;
    expect(k1.send, isNot(k2.send));
    expect(s1.offerBody, isNot(s2.offerBody));
  });

  String tamper(String env, String Function(String body) f) {
    final m = json.decode(env) as Map<String, dynamic>;
    m['body'] = f(m['body'] as String);
    return json.encode(m);
  }

  test('a changed SDP (e.g. Central swapping the DTLS fingerprint) is refused', () {
    final (env, _) = offer();
    final bad = tamper(env, (b) => b.replaceAll('fingerprint:AA', 'fingerprint:EE'));
    expect(() => CallCrypto.openOffer(bad, fromKey: a, fromDsa: dsaA, me: b, now: now), throwsA(isA<CallCryptoError>()));
  });

  test('an offer signed by someone else, or with a forged ML-DSA half, is refused', () {
    final (env, _) = offer();
    // C claims to be A: ECDSA by A's key fails.
    final (envC, _) = CallCrypto.makeOffer(callId: 'c', from: a, to: b, media: 'audio', sdp: 's', mnemonic: phraseC, now: now);
    expect(() => CallCrypto.openOffer(envC, fromKey: a, fromDsa: dsaA, me: b, now: now), throwsA(isA<CallCryptoError>()));
    // Right ECDSA but ML-DSA checked against another bound key: refused.
    expect(() => CallCrypto.openOffer(env, fromKey: a, fromDsa: dsaC, me: b, now: now), throwsA(isA<CallCryptoError>()));
    // ML-DSA half swapped for C's signature over the same text: refused.
    final m = json.decode(env) as Map<String, dynamic>;
    final (envC2, _) = CallCrypto.makeOffer(callId: 'call-1', from: a, to: b, media: 'video', sdp: 's', mnemonic: phraseC, now: now);
    m['pq'] = (json.decode(envC2) as Map)['pq'];
    expect(() => CallCrypto.openOffer(json.encode(m), fromKey: a, fromDsa: dsaA, me: b, now: now), throwsA(isA<CallCryptoError>()));
  });

  test('an offer for someone else, or too old, is refused', () {
    final (env, _) = offer();
    expect(() => CallCrypto.openOffer(env, fromKey: a, fromDsa: dsaA, me: c, now: now), throwsA(isA<CallCryptoError>()));
    expect(() => CallCrypto.openOffer(env, fromKey: a, fromDsa: dsaA, me: b, now: now.add(const Duration(minutes: 2))),
        throwsA(isA<CallCryptoError>()));
  });

  test('an answer to another offer or call is refused', () {
    final (env1, secrets1) = offer(callId: 'one');
    final (env2, _) = offer(callId: 'two');
    final o2 = CallCrypto.openOffer(env2, fromKey: a, fromDsa: dsaA, me: b, now: now);
    final (ans2, _) = CallCrypto.makeAnswer(offer: o2, from: b, to: a, sdp: 's', mnemonic: phraseB, now: now);
    expect(() => CallCrypto.openAnswer(ans2, secrets1, fromKey: b, fromDsa: dsaB, me: a, now: now), throwsA(isA<CallCryptoError>()));
    expect(env1, isNotEmpty);
  });

  test('the SAS changes when anyone stands in the middle', () {
    // A man in the middle (C) answers A's offer as himself and makes his own offer to B: the two SAS differ.
    final rnd = Random(7);
    final (envA, secretsA) = offer(callId: 'm');
    final oA = CallCrypto.openOffer(envA, fromKey: a, fromDsa: dsaA, me: b, now: now);
    final (_, keysForged) = CallCrypto.makeAnswer(offer: oA, from: b, to: a, sdp: 's', mnemonic: phraseB, now: now, random: rnd);
    final (ansReal, keysB) = CallCrypto.makeAnswer(offer: oA, from: b, to: a, sdp: 's', mnemonic: phraseB, now: now);
    final (_, keysA) = CallCrypto.openAnswer(ansReal, secretsA, fromKey: b, fromDsa: dsaB, me: a, now: now);
    expect(keysA.sas, keysB.sas);
    expect(keysForged.sas, isNot(keysA.sas));
  });
}
