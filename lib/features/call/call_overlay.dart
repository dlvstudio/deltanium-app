import 'package:deltanium_app/l10n/app_lang.dart';
import 'package:deltanium_app/services/call/call_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Shows the current call (ringing, calling, in call) above the whole app. Nothing about a call is kept after it ends.
class CallOverlay extends StatefulWidget {
  final Widget child;
  const CallOverlay({super.key, required this.child});

  @override
  State<CallOverlay> createState() => _CallOverlayState();
}

class _CallOverlayState extends State<CallOverlay> {
  final _local = RTCVideoRenderer();
  final _remote = RTCVideoRenderer();
  bool _ready = false;
  final _call = CallService.instance;

  @override
  void initState() {
    super.initState();
    _init();
    _call.addListener(_changed);
  }

  Future<void> _init() async {
    await _local.initialize();
    await _remote.initialize();
    if (mounted) setState(() => _ready = true);
  }

  void _changed() {
    if (!_ready) return;
    if (_local.srcObject != _call.localStream) _local.srcObject = _call.localStream;
    if (_remote.srcObject != _call.remoteStream) _remote.srcObject = _call.remoteStream;
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _call.removeListener(_changed);
    _local.dispose();
    _remote.dispose();
    super.dispose();
  }

  static String endText(String? reason) => CallOverlayText.endText(reason);

  String _short(String? pk) => pk == null || pk.length < 12 ? (pk ?? '') : '${pk.substring(0, 8)}…${pk.substring(pk.length - 4)}';

  @override
  Widget build(BuildContext context) {
    final p = _call.phase;
    return Stack(children: [
      widget.child,
      if (p != CallPhase.idle)
        Positioned.fill(
          child: Material(
            color: const Color(0xF2101814),
            child: SafeArea(child: _body(p)),
          ),
        ),
    ]);
  }

  Widget _body(CallPhase p) {
    final video = _call.media == 'video';
    final showRemote = video && _call.remoteStream != null && (p == CallPhase.active || p == CallPhase.connecting);
    final status = switch (p) {
      CallPhase.calling => tr('call.calling'),
      CallPhase.ringing => tr(video ? 'call.incomingVideo' : 'call.incomingAudio'),
      CallPhase.connecting => tr('call.connecting'),
      CallPhase.active => tr('call.e2ee'),
      CallPhase.ended => endText(_call.endReason),
      CallPhase.idle => '',
    };
    return Stack(children: [
      if (showRemote) Positioned.fill(child: RTCVideoView(_remote, objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover)),
      if (video && _call.localStream != null && _call.cameraOn)
        Positioned(
          right: 16,
          top: 16,
          width: 120,
          height: 160,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: RTCVideoView(_local, mirror: true, objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover),
          ),
        ),
      Column(children: [
        const SizedBox(height: 48),
        if (!showRemote) ...[
          const CircleAvatar(radius: 44, backgroundColor: Color(0xFF2E5E4E), child: Icon(Icons.person, size: 48, color: Colors.white)),
          const SizedBox(height: 16),
        ],
        Text(_short(_call.peer), style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        Text(status, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 14)),
        if (_call.sas != null && (p == CallPhase.active || p == CallPhase.connecting)) ...[
          const SizedBox(height: 16),
          Text(_call.sas!, style: const TextStyle(fontSize: 34, letterSpacing: 8)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 6),
            child: Text(tr('call.sas'), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white60, fontSize: 12)),
          ),
        ],
        const Spacer(),
        Padding(padding: const EdgeInsets.only(bottom: 40), child: _controls(p, video)),
      ]),
    ]);
  }

  Widget _round(IconData icon, Color color, String label, VoidCallback? onTap) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Material(
            color: color,
            shape: const CircleBorder(),
            child: IconButton(iconSize: 30, padding: const EdgeInsets.all(16), icon: Icon(icon, color: Colors.white), onPressed: onTap),
          ),
          const SizedBox(height: 6),
          Text(label, style: const TextStyle(color: Colors.white70, fontSize: 12)),
        ]),
      );

  Widget _controls(CallPhase p, bool video) {
    if (p == CallPhase.ringing) {
      return Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        _round(Icons.call_end, Colors.red, tr('call.decline'), _call.decline),
        if (video) _round(Icons.call, Colors.teal, tr('call.acceptAudio'), () => _call.accept(video: false)),
        _round(video ? Icons.videocam : Icons.call, Colors.green, tr('call.accept'), () => _call.accept(video: video)),
      ]);
    }
    if (p == CallPhase.ended) return const SizedBox(height: 90);
    return Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      _round(_call.micOn ? Icons.mic : Icons.mic_off, Colors.white24, tr('call.mic'), _call.toggleMic),
      if (video) _round(_call.cameraOn ? Icons.videocam : Icons.videocam_off, Colors.white24, tr('call.camera'), _call.toggleCamera),
      if (video) _round(Icons.cameraswitch, Colors.white24, tr('call.flip'), _call.switchCamera),
      _round(Icons.call_end, Colors.red, tr('call.hangup'), _call.hangUp),
    ]);
  }
}

/// How a call ended, as shown to the user (also used by the chat screen).
class CallOverlayText {
  static String endText(String? reason) => switch (reason) {
        'declined' => tr('call.end.declined'),
        'busy' => tr('call.end.busy'),
        'unreachable' => tr('call.end.unreachable'),
        'no answer' => tr('call.end.noAnswer'),
        'missed' => tr('call.end.missed'),
        'not secure' => tr('call.end.notSecure'),
        'connection lost' => tr('call.end.lost'),
        'too many calls' => tr('call.end.tooMany'),
        'failed' => tr('call.end.failed'),
        _ => tr('call.end.ended'),
      };
}
