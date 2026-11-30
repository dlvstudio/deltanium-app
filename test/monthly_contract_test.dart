import 'package:deltanium_app/models/storage_contract.dart';
import 'package:deltanium_app/services/store_placement.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a paid month runs to the same day next month, capped to its last day', () {
    expect(StorePlacement.monthAfter(DateTime.utc(2026, 11, 30, 9, 50)), DateTime.utc(2026, 12, 30, 9, 50));
    expect(StorePlacement.monthAfter(DateTime.utc(2027, 1, 31)), DateTime.utc(2027, 2, 28));
    expect(StorePlacement.monthAfter(DateTime.utc(2026, 12, 15)), DateTime.utc(2027, 1, 15));
    // Central and the Stores accept at most 32 days for one month.
    final d = StorePlacement.monthAfter(DateTime.utc(2026, 1, 31)).difference(DateTime.utc(2026, 1, 31));
    expect(d.inDays <= 32, isTrue);
  });

  test('the signed envelope carries the content Central re-hashes and both signatures', () {
    final c = StorageContract(
      contractId: 'c1', contractType: 'TimeFixed', appPublicKey: '02aa', storageNodePublicKey: '03bb',
      startDateUnix: 100, endDateUnix: 200, totalFileSize: 2060, totalFee: 0.05, totalFeeCanonical: '0.0500000000',
      fileIds: ['post', 'post-f1'], contractHash: 'h', messageToSign: '', appSignature: 'a', storageNodeSignature: 's',
      createdAtUnix: 99, status: 'Active',
    );
    final e = c.signedEnvelope();
    expect((e['content'] as Map)['totalFee'], '0.0500000000');
    expect((e['content'] as Map)['endDateUnix'], 200);
    expect((e['content'] as Map)['fileIds'], ['post', 'post-f1']);
    expect([e['contractHash'], e['appSignature'], e['storageNodeSignature']], ['h', 'a', 's']);
  });
}
