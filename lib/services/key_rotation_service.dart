import 'dart:math';

import 'package:deltanium_app/config/network.dart';
import 'package:deltanium_app/services/app_logger.dart';
import 'package:deltanium_app/services/auth_service.dart';
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/pq_dsa.dart';
import 'package:deltanium_app/services/pq_kem.dart';
import 'package:deltanium_app/services/pq_key_directory.dart';
import 'package:deltanium_app/services/social_service.dart';
import 'package:deltanium_app/services/wallet_service.dart';

/// The steps of a key rotation, for progress in the UI.
enum RotationStep { checking, bindingNewKey, waitingForBlock, rotating, switching, done }

/// Q5 key rotation: moves the signed-in account to a new key pair (a new recovery phrase), for good.
///
/// 1. The new key publishes its own ML-KEM-1024 and ML-DSA-87 keys (a free first binding) and waits for a block.
/// 2. The new key agrees to take over: ECDSA and ML-DSA signatures over
///    `scope("deltanium/rotate v1\n" + old key + "\n" + new key)` (keys compressed, lowercase).
/// 3. The old key sends a KeyRotation, signed with ECDSA and its bound ML-DSA key: someone who only broke the
///    secp256k1 key (a quantum computer) cannot do it. Central moves all its D to the new key and the chain gives the
///    new key its profile, followers and follows. The old key signs nothing after that.
/// 4. The App switches to the new key. The old phrase stays saved on this device (marked as the old key) so older
///    encrypted items it holds can still be opened; it can no longer act.
class KeyRotationService {
  KeyRotationService._();

  /// What the successor signs: must match the Blockers' SocialTx.RotationStatement and Central's PqBindings.
  static String statement(String oldKey, String newKey) =>
      'deltanium/rotate v1\n${CryptoService.convertToCompressedPublicKey(oldKey).toLowerCase()}\n'
      '${CryptoService.convertToCompressedPublicKey(newKey).toLowerCase()}';

  static String _id() {
    final r = Random.secure();
    return List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  /// Rotates the signed-in account to the key of [newMnemonic] (a phrase the user has written down). Returns null on
  /// success, else why not. [onStep] reports progress.
  static Future<String?> rotate(String newMnemonic, {void Function(RotationStep step)? onStep,
      Duration blockWait = const Duration(minutes: 10)}) async {
    void step(RotationStep s) => onStep?.call(s);
    step(RotationStep.checking);
    final auth = await AuthService().getCurrentAuthInfo();
    final oldKey = auth?['publicKey'];
    final oldMnemonic = auth?['mnemonic'];
    if (oldKey == null || oldMnemonic == null) return 'Not signed in';
    final newKey = CryptoService.normalizePublicKey(
        CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(newMnemonic)));
    if (newKey.toLowerCase() == CryptoService.normalizePublicKey(oldKey).toLowerCase()) return 'The new phrase gives the same key';

    // The old key must have bound its ML-DSA key: its ML-DSA signature is what authorises the rotation.
    final mine = await SocialService.profile(oldKey);
    if (mine == null) return 'No Blocker answered; try again later';
    if (mine.rotatedTo != null) return 'This key already moved to ${mine.rotatedTo}';
    if (mine.dsa == null || mine.dsa != PqDsa.publicKeyBase64(oldMnemonic)) {
      return 'Publish your quantum-resistant keys first (Security), then rotate';
    }

    // 1. The new key binds its own ML-KEM and ML-DSA keys (free, with the proof of work).
    final signAsNew = {'publicKey': newKey, 'mnemonic': newMnemonic};
    final newDsa = PqDsa.publicKeyBase64(newMnemonic);
    final newKem = PqKem.publicKeyBase64(newMnemonic);
    final existing = await SocialService.profile(newKey);
    if (existing?.dsa != newDsa) {
      step(RotationStep.bindingNewKey);
      final work = await PqKeyDirectory.bindWork(newKey, newDsa);
      final r = await WalletService.submitNetworkTx({
        'id': _id(),
        'type': 'ProfileUpdate',
        'from': newKey,
        'fee': 0,
        'data': {
          'profile': {'kem': newKem, 'dsa': newDsa}
        },
      }, extraHeaders: {'X-PQ-Bind-Work': work}, signAs: signAsNew);
      if (!r.ok) return 'The new key could not publish its keys: ${r.map?['error'] ?? r.error}';
      // The Blockers check the rotation against the chain: the new key's binding must be in a block first.
      step(RotationStep.waitingForBlock);
      final end = DateTime.now().add(blockWait);
      while ((await SocialService.profile(newKey))?.dsa != newDsa) {
        if (DateTime.now().isAfter(end)) return 'The new key\'s binding is not on chain yet; try again in a few minutes';
        await Future<void>.delayed(const Duration(seconds: 10));
      }
    }

    // 2. The new key agrees; 3. the old key rotates (signed by the signed-in key, i.e. the old one).
    step(RotationStep.rotating);
    final text = statement(oldKey, newKey);
    final r = await WalletService.submitNetworkTx({
      'id': _id(),
      'type': 'KeyRotation',
      'from': CryptoService.normalizePublicKey(oldKey),
      'fee': 0,
      'data': {
        'successor': newKey,
        'successorSignature': await CryptoService.sign(text, newMnemonic),
        'successorPqSignature': PqDsa.sign(Network.scope(text), newMnemonic),
      },
    });
    if (!r.ok || r.map?['status'] != 'submitted') {
      return 'The rotation was refused: ${r.map?['error'] ?? r.map?['network'] ?? r.error}';
    }

    // 4. Use the new key from now on; keep the old phrase on this device, labelled.
    step(RotationStep.switching);
    final label = auth?['email'] ?? 'user';
    await CryptoService.saveUser('$label (old key)', oldMnemonic, CryptoService.normalizePublicKey(oldKey));
    PqKeyDirectory.clear();
    await AuthService().saveAuthInfo(label, newMnemonic, newKey);
    AppLogger.log('KeyRotation: ${oldKey.substring(0, 10)}… -> ${newKey.substring(0, 10)}…');
    step(RotationStep.done);
    return null;
  }
}
