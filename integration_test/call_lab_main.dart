// Call lab: a real WebRTC call between two peer connections in one page, keyed by the app's own handshake
// (CallCrypto: hybrid-signed offer/answer, ML-KEM-1024 + ECDH) with frames encrypted by FrameCryptor, as in
// CallService. Build with `flutter build web -t integration_test/call_lab_main.dart`, serve it next to
// e2ee.worker.dart.js and open it in Chrome with fake media (--use-fake-device-for-media-stream
// --use-fake-ui-for-media-stream). Results are printed to the console as "CALLLAB ..." lines.
// Uses the public BIP39 test phrases only.
import 'dart:async';
import 'dart:convert';

import 'package:deltanium_app/services/call/call_crypto.dart';
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/pq_dsa.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

void log(String s) => debugPrint('CALLLAB $s');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const Directionality(textDirection: TextDirection.ltr, child: Text('call lab')));
  try {
    final ok1 = await run(tamper: false);
    final ok2 = await run(tamper: true);
    log('RESULT ${ok1 && ok2 ? 'PASS' : 'FAIL'}');
  } catch (e, st) {
    log('ERROR $e $st');
    log('RESULT FAIL');
  }
}

Future<bool> run({required bool tamper}) async {
  const phraseA = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
  const phraseB = 'zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo wrong';
  final a = CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(phraseA));
  final b = CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(phraseB));
  final dsaA = PqDsa.publicKeyBase64(phraseA);
  final dsaB = PqDsa.publicKeyBase64(phraseB);
  final label = tamper ? 'wrong-key' : 'normal';

  final media = await navigator.mediaDevices.getUserMedia({'audio': true, 'video': true});
  final media2 = await navigator.mediaDevices.getUserMedia({'audio': true, 'video': true});
  final config = {'iceServers': <Map<String, dynamic>>[], 'sdpSemantics': 'unified-plan', 'encodedInsertableStreams': true};
  final pcA = await createPeerConnection(config);
  final pcB = await createPeerConnection(config);
  for (final t in media.getTracks()) {
    await pcA.addTrack(t, media);
  }
  for (final t in media2.getTracks()) {
    await pcB.addTrack(t, media2);
  }

  Future<String> gathered(RTCPeerConnection pc) async {
    final done = Completer<void>();
    pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete && !done.isCompleted) done.complete();
    };
    await done.future.timeout(const Duration(seconds: 4), onTimeout: () {});
    return (await pc.getLocalDescription())!.sdp!;
  }

  // Offer (A), signed and checked like the app does.
  await pcA.setLocalDescription(await pcA.createOffer({}));
  final (offerEnv, secrets) = CallCrypto.makeOffer(
      callId: 'lab-$label', from: a, to: b, media: 'video', sdp: await gathered(pcA), mnemonic: phraseA);
  final offer = CallCrypto.openOffer(offerEnv, fromKey: a, fromDsa: dsaA, me: b);
  await pcB.setRemoteDescription(RTCSessionDescription(offer.sdp, 'offer'));
  await pcB.setLocalDescription(await pcB.createAnswer({}));
  final (answerEnv, keysB) = CallCrypto.makeAnswer(offer: offer, from: b, to: a, sdp: await gathered(pcB), mnemonic: phraseB);
  final (answer, keysA) = CallCrypto.openAnswer(answerEnv, secrets, fromKey: b, fromDsa: dsaB, me: a);
  log('$label sas A="${keysA.sas}" B="${keysB.sas}" same=${keysA.sas == keysB.sas}');

  final states = <String>[];
  Future<void> encrypt(RTCPeerConnection pc, CallKeys k, String who, {bool wrongReceive = false}) async {
    final kp = await frameCryptorFactory.createDefaultKeyProvider(KeyProviderOptions(
      sharedKey: false,
      ratchetSalt: Uint8List.fromList(utf8.encode('deltanium/call v1')),
      ratchetWindowSize: 0,
      failureTolerance: -1,
      discardFrameWhenCryptorNotReady: true,
    ));
    await kp.setKey(participantId: 'me', index: 0, key: k.send);
    await kp.setKey(participantId: 'peer', index: 0, key: wrongReceive ? Uint8List(32) : k.receive);
    for (final s in await pc.getSenders()) {
      final c = await frameCryptorFactory.createFrameCryptorForRtpSender(
          participantId: 'me', sender: s, algorithm: Algorithm.kAesGcm, keyProvider: kp);
      await c.setKeyIndex(0);
      await c.setEnabled(true);
    }
    for (final r in await pc.getReceivers()) {
      final c = await frameCryptorFactory.createFrameCryptorForRtpReceiver(
          participantId: 'peer', receiver: r, algorithm: Algorithm.kAesGcm, keyProvider: kp);
      c.onFrameCryptorStateChanged = (id, st) => states.add('$who:${st.name}');
      await c.setKeyIndex(0);
      await c.setEnabled(true);
    }
  }

  await encrypt(pcA, keysA, 'A');
  await encrypt(pcB, keysB, 'B', wrongReceive: tamper);
  await pcA.setRemoteDescription(RTCSessionDescription(answer.sdp, 'answer'));

  final connected = Completer<void>();
  pcA.onConnectionState = (s) {
    if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected && !connected.isCompleted) connected.complete();
  };
  await connected.future.timeout(const Duration(seconds: 15), onTimeout: () => log('$label not connected'));
  await Future<void>.delayed(const Duration(seconds: 6));

  Future<(int, int)> decoded(RTCPeerConnection pc) async {
    var video = 0, audio = 0;
    for (final r in await pc.getStats()) {
      if (r.type == 'inbound-rtp') {
        final v = r.values;
        if (v['kind'] == 'video') video += (v['framesDecoded'] as num? ?? 0).toInt();
        if (v['kind'] == 'audio') audio += (v['totalSamplesReceived'] as num? ?? 0).toInt();
      }
    }
    return (video, audio);
  }

  final (vA, aA) = await decoded(pcA);
  final (vB, aB) = await decoded(pcB);
  log('$label decoded A<-B video=$vA audio=$aA  B<-A video=$vB audio=$aB  states=${states.toSet()}');
  await pcA.close();
  await pcB.close();
  for (final t in [...media.getTracks(), ...media2.getTracks()]) {
    await t.stop();
  }

  if (!tamper) {
    final ok = keysA.sas == keysB.sas && vA > 20 && vB > 20 && !states.any((s) => s.contains('Failed'));
    log('$label ${ok ? 'PASS' : 'FAIL'}: both ends decrypt each other\'s video');
    return ok;
  }
  // B holds the wrong key: A (right key) still decodes B's video, B decodes nothing of A's and reports failures.
  final ok = vA > 20 && vB < 5 && states.any((s) => s.startsWith('B:') && s.contains('DecryptionFailed'));
  log('$label ${ok ? 'PASS' : 'FAIL'}: a wrong key decrypts nothing');
  return ok;
}
