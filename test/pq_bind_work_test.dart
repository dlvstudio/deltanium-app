// The free first binding's proof of work (X-PQ-Bind-Work) must match Central's PqBindings.CheckWork.
import 'package:deltanium_app/config/network.dart';
import 'package:deltanium_app/services/pq_key_directory.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const g = '0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798';

  test('the first valid nonce matches the shared vector (same as Central)', () async {
    // Computed independently (Python hashlib); Central's test checks the same numbers.
    expect(await PqKeyDirectory.bindWork(g, 'test-dsa', bits: 12), Network.isMainnet ? '2492' : '274');
  });

  test('the full difficulty finishes', () async {
    final sw = Stopwatch()..start();
    final n = await PqKeyDirectory.bindWork(g, 'another-dsa');
    expect(int.parse(n), greaterThanOrEqualTo(0));
    // ignore: avoid_print
    print('16-bit proof of work: nonce $n in ${sw.elapsedMilliseconds} ms');
  });
}
