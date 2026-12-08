import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:deltanium_app/config/constants.dart';
import 'package:deltanium_app/services/auth_service.dart';
import 'package:deltanium_app/services/call/call_crypto.dart';
import 'package:deltanium_app/services/social_service.dart';
import 'package:deltanium_app/services/wallet_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;

enum CallPhase { idle, calling, ringing, connecting, active, ended }

/// 1-1 audio/video calls, peer to peer (WebRTC), end-to-end protected by [CallCrypto].
///
/// Central only forwards the signed offer/answer (POST /api/call/signal, long poll /api/call/poll) and keeps nothing.
/// The app keeps no call history either: when a call ends, its keys, streams and peer details are dropped.
/// Only people you follow can ring you; other callers are turned away without a sound.
class CallService extends ChangeNotifier {
  CallService._();
  static final CallService instance = CallService._();

  static const Duration ringTimeout = Duration(seconds: 45);
  static const Duration ratchetEvery = Duration(minutes: 5);

  CallPhase phase = CallPhase.idle;
  String? peer;
  String media = 'audio';
  bool outgoing = false;
  String? endReason;
  String? sas;
  bool micOn = true;
  bool cameraOn = true;
  MediaStream? localStream;
  MediaStream? remoteStream;

  String? _me;
  bool _polling = false;
  int _pollGen = 0;
  String? _callId;
  RTCPeerConnection? _pc;
  CallOfferSecrets? _secrets;
  CallOffer? _incoming;
  CallKeys? _keys;
  CallKeys? _nextKeys;
  int _epoch = 0;
  KeyProvider? _keyProvider;
  final List<FrameCryptor> _cryptors = [];
  Timer? _ringTimer;
  Timer? _ratchetTimer;

  bool get busy => phase != CallPhase.idle && phase != CallPhase.ended;

  // ---------------------------------------------------------------- polling

  /// Starts listening for calls for the signed-in key (idempotent; stops by itself on sign-out or a key change).
  void ensureRunning(String publicKey) {
    final me = publicKey.trim().toLowerCase();
    if (_polling && _me == me) return;
    _me = me;
    _polling = true;
    final gen = ++_pollGen;
    unawaited(_pollLoop(gen));
  }

  Future<void> _pollLoop(int gen) async {
    var backoff = 1;
    while (gen == _pollGen) {
      final auth = await AuthService().getCurrentAuthInfo();
      if (auth == null || (auth['publicKey'] ?? '').toLowerCase() != _me) break;
      final r = await WalletService.signedPost('/api/call/poll', const {});
      if (gen != _pollGen) break;
      if (r.ok && r.data is List) {
        backoff = 1;
        for (final m in (r.data as List).cast<Map>()) {
          try {
            await _onMessage(Map<String, dynamic>.from(m));
          } catch (_) {/* one bad message must not stop the loop */}
        }
      } else {
        await Future<void>.delayed(Duration(seconds: backoff));
        backoff = min(backoff * 2, 30);
      }
    }
    if (gen == _pollGen) _polling = false;
  }

  void stop() {
    _pollGen++;
    _polling = false;
    unawaited(_end('signed out', notifyPeer: true));
  }

  Future<void> _onMessage(Map<String, dynamic> m) async {
    final from = (m['from'] ?? '').toString();
    final kind = (m['kind'] ?? '').toString();
    final callId = (m['callId'] ?? '').toString();
    final payload = (m['payload'] ?? '').toString();
    switch (kind) {
      case 'offer':
        await _onOffer(from, callId, payload);
      case 'answer':
        if (callId == _callId && phase == CallPhase.calling && from == peer) await _onAnswer(payload);
      case 'hangup':
      case 'reject':
      case 'busy':
        if (callId == _callId && from == peer) {
          await _end(kind == 'busy' ? 'busy' : (kind == 'reject' ? 'declined' : 'ended'), notifyPeer: false);
        }
    }
  }

  Future<void> _send(String to, String kind, String callId, [String payload = '']) async =>
      WalletService.signedPost('/api/call/signal', {'to': to, 'kind': kind, 'callId': callId, 'payload': payload});

  // ---------------------------------------------------------------- outgoing

  /// Calls [to]. Returns an error text for the UI, or null when the call is ringing.
  Future<String?> call(String to, {required bool video}) async {
    if (busy) return 'already in a call';
    final auth = await AuthService().getCurrentAuthInfo();
    if (auth == null) return 'not signed in';
    final me = auth['publicKey']!;
    final target = to.trim().toLowerCase();
    final profile = await SocialService.profile(target);
    if (profile?.dsa == null) return 'no-pq';
    _reset();
    phase = CallPhase.calling;
    peer = target;
    outgoing = true;
    media = video ? 'video' : 'audio';
    _callId = _newCallId();
    notifyListeners();
    try {
      await _openMedia(video);
      await _newPeerConnection();
      final offer = await _pc!.createOffer({'offerToReceiveAudio': true, 'offerToReceiveVideo': video});
      await _pc!.setLocalDescription(offer);
      final sdp = await _gatheredSdp();
      final (env, secrets) = CallCrypto.makeOffer(
          callId: _callId!, from: me, to: target, media: media, sdp: sdp, mnemonic: auth['mnemonic']!);
      _secrets = secrets;
      final r = await WalletService.signedPost(
          '/api/call/signal', {'to': target, 'kind': 'offer', 'callId': _callId, 'payload': env});
      if (!r.ok) {
        await _end(r.status == 429 ? 'too many calls' : 'failed', notifyPeer: false);
        return endReason;
      }
      if (r.map?['delivered'] != true) {
        await _end('unreachable', notifyPeer: false);
        return 'unreachable';
      }
      _ringTimer = Timer(ringTimeout, () => _end('no answer', notifyPeer: true));
      return null;
    } catch (e) {
      await _end('failed', notifyPeer: true);
      return 'failed';
    }
  }

  Future<void> _onAnswer(String envelope) async {
    final auth = await AuthService().getCurrentAuthInfo();
    final dsa = (await SocialService.profile(peer!))?.dsa;
    if (auth == null || dsa == null || _secrets == null) return _end('failed', notifyPeer: true);
    try {
      final (answer, keys) =
          CallCrypto.openAnswer(envelope, _secrets!, fromKey: peer!, fromDsa: dsa, me: auth['publicKey']!);
      _secrets = null;
      _ringTimer?.cancel();
      phase = CallPhase.connecting;
      await _startEncryption(keys, caller: true);
      await _pc!.setRemoteDescription(RTCSessionDescription(answer.sdp, 'answer'));
      notifyListeners();
    } on CallCryptoError {
      await _end('not secure', notifyPeer: true);
    }
  }

  // ---------------------------------------------------------------- incoming

  Future<void> _onOffer(String from, String callId, String envelope) async {
    final auth = await AuthService().getCurrentAuthInfo();
    if (auth == null) return;
    final me = auth['publicKey']!;
    if (busy) return _send(from, 'busy', callId);
    // Only people I follow can ring me; others are turned away quietly.
    if (!await SocialService.follows(me, from)) return _send(from, 'reject', callId);
    final dsa = (await SocialService.profile(from))?.dsa;
    if (dsa == null) return _send(from, 'reject', callId);
    final CallOffer offer;
    try {
      offer = CallCrypto.openOffer(envelope, fromKey: from, fromDsa: dsa, me: me);
    } on CallCryptoError {
      return _send(from, 'reject', callId);
    }
    _reset();
    phase = CallPhase.ringing;
    peer = from.toLowerCase();
    outgoing = false;
    media = offer.media;
    _callId = callId;
    _incoming = offer;
    _ringTimer = Timer(ringTimeout, () => _end('missed', notifyPeer: false));
    notifyListeners();
  }

  /// Answers the ringing call ([video] false answers a video call with audio only).
  Future<void> accept({bool video = true}) async {
    if (phase != CallPhase.ringing || _incoming == null) return;
    final auth = await AuthService().getCurrentAuthInfo();
    if (auth == null) return _end('failed', notifyPeer: true);
    _ringTimer?.cancel();
    phase = CallPhase.connecting;
    notifyListeners();
    try {
      final offer = _incoming!;
      await _openMedia(video && offer.media == 'video');
      await _newPeerConnection();
      await _pc!.setRemoteDescription(RTCSessionDescription(offer.sdp, 'offer'));
      final answer = await _pc!.createAnswer({});
      await _pc!.setLocalDescription(answer);
      final sdp = await _gatheredSdp();
      final (env, keys) = CallCrypto.makeAnswer(
          offer: offer, from: auth['publicKey']!, to: peer!, sdp: sdp, mnemonic: auth['mnemonic']!);
      _incoming = null;
      await _startEncryption(keys, caller: false);
      await _send(peer!, 'answer', _callId!, env);
    } catch (_) {
      await _end('failed', notifyPeer: true);
    }
  }

  Future<void> decline() async => _end('declined', notifyPeer: true, kind: 'reject');

  Future<void> hangUp() async => _end('ended', notifyPeer: true);

  // ---------------------------------------------------------------- media

  Future<void> _openMedia(bool video) async {
    localStream = await navigator.mediaDevices.getUserMedia({
      'audio': {'echoCancellation': true, 'noiseSuppression': true},
      'video': video ? {'facingMode': 'user', 'width': 1280, 'height': 720} : false,
    });
    cameraOn = video;
    micOn = true;
  }

  Future<List<Map<String, dynamic>>> _iceServers() async {
    try {
      final r = await http.get(Uri.parse('${AppConstants.apiBaseUrl}/call/ice')).timeout(const Duration(seconds: 8));
      final list = (json.decode(r.body) as Map)['iceServers'] as List;
      return list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    } catch (_) {
      return [
        {'urls': 'stun:stun.l.google.com:19302'}
      ];
    }
  }

  Future<void> _newPeerConnection() async {
    final pc = await createPeerConnection({
      'iceServers': await _iceServers(),
      'sdpSemantics': 'unified-plan',
      // Frames are encrypted (FrameCryptor) before DTLS-SRTP; this keeps WebRTC from refusing them on some builds.
      'encodedInsertableStreams': true,
    });
    _pc = pc;
    for (final t in localStream!.getTracks()) {
      await pc.addTrack(t, localStream!);
    }
    pc.onTrack = (RTCTrackEvent e) async {
      if (e.streams.isNotEmpty) remoteStream = e.streams.first;
      if (e.receiver != null) await _encryptReceiver(e.receiver!);
      notifyListeners();
    };
    pc.onConnectionState = (RTCPeerConnectionState s) {
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected && phase == CallPhase.connecting) {
        phase = CallPhase.active;
        _ratchetTimer ??= Timer.periodic(ratchetEvery, (_) => _ratchet());
        notifyListeners();
      } else if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _end('connection lost', notifyPeer: true);
      }
    };
  }

  /// Non-trickle ICE: the SDP carries every candidate, so the offer and answer are each one signed message.
  Future<String> _gatheredSdp() async {
    final done = Completer<void>();
    _pc!.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete && !done.isCompleted) done.complete();
    };
    if (_pc!.iceGatheringState == RTCIceGatheringState.RTCIceGatheringStateComplete && !done.isCompleted) {
      done.complete();
    }
    await done.future.timeout(const Duration(seconds: 4), onTimeout: () {});
    return (await _pc!.getLocalDescription())!.sdp!;
  }

  // ---------------------------------------------------------------- frame encryption

  // Key ring slots: epoch e uses slot e % 16 for both directions.
  static int _slot(int epoch) => epoch % 16;

  Future<void> _startEncryption(CallKeys keys, {required bool caller}) async {
    _keys = keys;
    _nextKeys = CallCrypto.ratchet(keys, caller: caller);
    _epoch = 0;
    _outgoingCaller = caller;
    sas = keys.sas;
    _keyProvider = await frameCryptorFactory.createDefaultKeyProvider(KeyProviderOptions(
      sharedKey: false,
      ratchetSalt: Uint8List.fromList(utf8.encode('deltanium/call v1')),
      ratchetWindowSize: 0,
      failureTolerance: -1,
      discardFrameWhenCryptorNotReady: true,
    ));
    await _keyProvider!.setKey(participantId: 'me', index: _slot(0), key: keys.send);
    await _keyProvider!.setKey(participantId: 'peer', index: _slot(0), key: keys.receive);
    // The peer may move to the next keys a moment before we do: have them ready.
    await _keyProvider!.setKey(participantId: 'peer', index: _slot(1), key: _nextKeys!.receive);
    for (final s in await _pc!.getSenders()) {
      final c = await frameCryptorFactory.createFrameCryptorForRtpSender(
          participantId: 'me', sender: s, algorithm: Algorithm.kAesGcm, keyProvider: _keyProvider!);
      await c.setKeyIndex(_slot(0));
      await c.setEnabled(true);
      _cryptors.add(c);
    }
    for (final r in await _pc!.getReceivers()) {
      await _encryptReceiver(r);
    }
    notifyListeners();
  }

  bool _outgoingCaller = false;
  final Set<String> _receiversDone = {};

  Future<void> _encryptReceiver(RTCRtpReceiver r) async {
    if (_keyProvider == null || r.track == null || !_receiversDone.add(r.receiverId)) return;
    final c = await frameCryptorFactory.createFrameCryptorForRtpReceiver(
        participantId: 'peer', receiver: r, algorithm: Algorithm.kAesGcm, keyProvider: _keyProvider!);
    await c.setKeyIndex(_slot(_epoch));
    await c.setEnabled(true);
    _cryptors.add(c);
  }

  Future<void> _ratchet() async {
    if (_keyProvider == null || _nextKeys == null) return;
    final old = _keys!;
    _keys = _nextKeys;
    _nextKeys = CallCrypto.ratchet(_keys!, caller: _outgoingCaller);
    _epoch++;
    await _keyProvider!.setKey(participantId: 'me', index: _slot(_epoch), key: _keys!.send);
    await _keyProvider!.setKey(participantId: 'peer', index: _slot(_epoch + 1), key: _nextKeys!.receive);
    for (final c in _cryptors) {
      await c.setKeyIndex(_slot(_epoch));
    }
    old.forget();
  }

  // ---------------------------------------------------------------- controls

  Future<void> toggleMic() async {
    micOn = !micOn;
    for (final t in localStream?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      t.enabled = micOn;
    }
    notifyListeners();
  }

  Future<void> toggleCamera() async {
    cameraOn = !cameraOn;
    for (final t in localStream?.getVideoTracks() ?? const <MediaStreamTrack>[]) {
      t.enabled = cameraOn;
    }
    notifyListeners();
  }

  Future<void> switchCamera() async {
    final t = localStream?.getVideoTracks();
    if (t != null && t.isNotEmpty) await Helper.switchCamera(t.first);
  }

  // ---------------------------------------------------------------- end

  Future<void> _end(String reason, {required bool notifyPeer, String kind = 'hangup'}) async {
    if (phase == CallPhase.idle || phase == CallPhase.ended) return;
    final to = peer, id = _callId;
    endReason = reason;
    phase = CallPhase.ended;
    notifyListeners();
    if (notifyPeer && to != null && id != null) unawaited(_send(to, kind, id));
    await _teardown();
    // Show "ended" briefly, then forget the call entirely (no history is kept).
    Timer(const Duration(seconds: 2), () {
      if (phase == CallPhase.ended) {
        _reset();
        notifyListeners();
      }
    });
  }

  Future<void> _teardown() async {
    _ringTimer?.cancel();
    _ratchetTimer?.cancel();
    _ratchetTimer = null;
    for (final c in _cryptors) {
      try {
        await c.dispose();
      } catch (_) {}
    }
    _cryptors.clear();
    _receiversDone.clear();
    try {
      await _keyProvider?.dispose();
    } catch (_) {}
    _keyProvider = null;
    for (final t in localStream?.getTracks() ?? const <MediaStreamTrack>[]) {
      try {
        await t.stop();
      } catch (_) {}
    }
    try {
      await localStream?.dispose();
    } catch (_) {}
    try {
      await _pc?.close();
    } catch (_) {}
    _pc = null;
    localStream = null;
    remoteStream = null;
    _keys?.forget();
    _nextKeys?.forget();
    _keys = null;
    _nextKeys = null;
    _secrets?.forget();
    _secrets = null;
    _incoming = null;
  }

  void _reset() {
    phase = CallPhase.idle;
    peer = null;
    _callId = null;
    sas = null;
    endReason = null;
    _epoch = 0;
  }

  static String _newCallId() {
    final r = Random.secure();
    return List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }
}
