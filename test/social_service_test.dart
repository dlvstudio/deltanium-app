import 'package:deltanium_app/services/social_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a chain profile reads what the Blocker returns', () {
    final p = ChainProfile.fromJson({
      'publicKey': '02ab',
      'name': 'Ánh',
      'bio': 'hi',
      'avatar': 'file1',
      'birthDate': '1995-06-15',
      'hasProfile': true,
      'followers': 3,
      'following': 1,
    });
    expect(p.name, 'Ánh');
    expect(p.birthDate, '1995-06-15');
    expect(p.hasProfile, isTrue);
    expect(p.followers, 3);
  });

  test('a key that never set a profile has an empty one', () {
    final p = ChainProfile.fromJson({'publicKey': '02ab', 'hasProfile': false, 'followers': 0, 'following': 0});
    expect(p.hasProfile, isFalse);
    expect(p.name, isNull);
  });
}
