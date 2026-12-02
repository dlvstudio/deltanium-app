import 'package:deltanium_app/services/crypto_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const pk = '02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5';
  const other = '02c18dbdac636a944fdc0e3785ccd5c99eae14227b5b23d227f24b07c7b179861d';

  test('saving the same key again keeps one entry and its name', () async {
    SharedPreferences.setMockInitialValues({});
    await CryptoService.saveUser('', 'words', other);
    await CryptoService.saveUser('', 'words', pk, name: 'App Test User');
    await CryptoService.saveUser('', 'words', pk); // signing in saves it again, without the name
    final users = await CryptoService.getSavedUsers();
    expect(users.length, 2);
    expect(users.where((u) => u['pubkey'] == pk).single['name'], 'App Test User');
    expect(users.first['pubkey'], other); // order kept
  });
}
