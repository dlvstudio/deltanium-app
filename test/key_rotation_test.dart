import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/key_rotation_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the rotation statement is the Blockers\' and Central\'s: compressed lowercase keys', () {
    const phraseA = 'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
    const phraseB = 'zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo wrong';
    final a = CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(phraseA));
    final b = CryptoService.getPublicKeyHex(CryptoService.generateKeyPairFromMnemonic(phraseB));
    expect(a.length, 66);
    expect(KeyRotationService.statement(a.toUpperCase(), b), 'deltanium/rotate v1\n${a.toLowerCase()}\n${b.toLowerCase()}');
  });
}
