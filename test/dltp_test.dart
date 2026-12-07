import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:deltanium_app/services/dltp/dltp_client_io.dart';
import 'package:deltanium_app/services/dltp/dltp_wire.dart';
import 'package:deltanium_app/services/dltp/node_address.dart';
import 'package:deltanium_app/services/dltp/node_proof.dart';
import 'package:deltanium_app/services/store_node_directory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart' as pc;


/// A throwaway self-signed TLS certificate made for this run with openssl (no key is kept in the repo).
/// Returns null when openssl is not installed; the TLS tests are then skipped.
({String certPem, String keyPem})? _makeTestCertificate() {
  try {
    final dir = Directory.systemTemp.createTempSync('dltp-test-');
    final r = Process.runSync('openssl', [
      'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
      '-subj', '/CN=deltanium-node-test',
      '-keyout', '${dir.path}/key.pem', '-out', '${dir.path}/cert.pem',
    ]);
    if (r.exitCode != 0) return null;
    final out = (certPem: File('${dir.path}/cert.pem').readAsStringSync(), keyPem: File('${dir.path}/key.pem').readAsStringSync());
    dir.deleteSync(recursive: true);
    return out;
  } catch (_) {
    return null;
  }
}

final _testCert = _makeTestCertificate();

void main() {
  setUp(() {
    NodeAddress.clear();
    NodeAddress.enabled = true;
  });
  tearDown(() {
    NodeAddress.clear();
    NodeAddress.enabled = false;
  });

  test('tcp endpoint validation', () {
    expect(NodeAddress.parseTcp('tcps://store-1.deltanium.com:7333'), isNotNull);
    expect(NodeAddress.parseTcp('tcp://localhost:7333'), isNotNull);
    expect(NodeAddress.parseTcp('tcp://store-1.deltanium.com:7333'), isNull); // plain TCP only locally
    expect(NodeAddress.parseTcp('tcps://store-1.deltanium.com'), isNull); // port required
    expect(NodeAddress.parseTcp('https://store-1.deltanium.com'), isNull);
    expect(NodeAddress.parseTcp(null), isNull);
  });

  test('a node with both keeps its HTTPS URL and gets a DLTP route with fallback', () {
    final base = NodeAddress.of('https://store-1.deltanium.com/', 'tcps://store-1.deltanium.com:7333');
    expect(base, 'https://store-1.deltanium.com');
    final route = NodeAddress.routeFor(Uri.parse('$base/api/file/download/x'))!;
    expect(route.authority, 'store-1.deltanium.com:7333');
    expect(route.hasHttps, isTrue);
  });

  test('a TCP-only node gets a routable base URL without fallback', () {
    final base = NodeAddress.of('', 'tcps://store-9.example.com:7333');
    expect(base, 'https://store-9.example.com:7333');
    expect(NodeAddress.routeFor(Uri.parse('$base/api/x'))!.hasHttps, isFalse);
  });

  test('web builds (no DLTP) ignore TCP endpoints', () {
    NodeAddress.enabled = false;
    expect(NodeAddress.of('', 'tcps://store-9.example.com:7333'), '');
    expect(NodeAddress.of('https://s.example.com', 'tcps://s.example.com:7333'), 'https://s.example.com');
    expect(NodeAddress.routeFor(Uri.parse('https://s.example.com/api')), isNull);
  });

  test('normalizeNode reads tcpEndpoint and keeps the real HTTPS endpoint', () {
    final n = StoreNodeDirectory.normalizeNode({'id': 'a', 'endpoint': '', 'tcpEndpoint': 'tcps://a.example.com:7333'});
    expect(n['endpoint'], 'https://a.example.com:7333');
    expect(n['httpsEndpoint'], '');
  });

  test('upload primary is a node with HTTPS whenever there is one', () {
    final nodes = [
      {'id': 't1', 'endpoint': 'https://t1:7333', 'httpsEndpoint': ''},
      {'id': 't2', 'endpoint': 'https://t2:7333', 'httpsEndpoint': ''},
      {'id': 'h', 'endpoint': 'https://h', 'httpsEndpoint': 'https://h'},
    ];
    for (var i = 0; i < 20; i++) {
      for (final n in [1, 2, 3]) {
        final picked = StoreNodeDirectory.pickForUpload(nodes, n);
        expect(picked.length, n);
        expect(picked.first['id'], 'h');
      }
    }
  });

  test('frame is length-prefixed JSON', () {
    final f = DltpWire.frame({'id': 1});
    expect(ByteData.sublistView(f).getUint32(0), f.length - 4);
    expect(json.decode(utf8.decode(f.sublist(4))), {'id': 1});
  });

  test('a request to a TCP-only node travels over DLTP, two on one connection', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    var connections = 0;
    server.listen((sock) async {
      connections++;
      final reader = DltpReader(sock);
      final pre = await reader.readExact(7);
      expect(utf8.decode(pre), 'DLTP/1\n');
      sock.add(DltpWire.preface);
      while (true) {
        Map<String, dynamic> req;
        try {
          req = await reader.readFrame();
        } catch (_) {
          break;
        }
        final h = Map<String, dynamic>.from(req['headers'] as Map);
        final body = req['body'] == null ? '' : utf8.decode(base64.decode(req['body'] as String));
        final echo = '${req['method']} ${req['path']} host=${h['Host']} sig=${h['X-Signature']} body=$body';
        sock.add(DltpWire.frame({
          'id': req['id'],
          'status': 201,
          'headers': {'Content-Type': 'text/plain'},
          'body': base64.encode(utf8.encode(echo)),
        }));
      }
      await sock.close();
    });

    final port = server.port;
    final base = NodeAddress.of('', 'tcp://localhost:$port');
    final client = DltpRoutingClient();
    try {
      final r1 = await client.post(Uri.parse('$base/api/post?x=1'), headers: {'X-Signature': 'abc'}, body: 'hi');
      expect(r1.statusCode, 201);
      expect(r1.headers['content-type'], 'text/plain');
      expect(r1.body, 'POST /api/post?x=1 host=localhost:$port sig=abc body=hi');
      final r2 = await client.get(Uri.parse('$base/api/version'));
      expect(r2.body, 'GET /api/version host=localhost:$port sig=null body=');
      expect(connections, 1);
    } finally {
      client.close();
      await server.close();
    }
  });

  // Signed by NBitcoin (the .NET nodes' library): key 0x11..11 over "DLTP-ID|" + sha256("not-a-real-certificate").
  const vecKey = '034f355bdcb7cc0af728ef3cceb9615d90684bb5b2ca5f859ab0f0b704075871aa';
  const vecProof = 'MEQCIE9L3hgzIxnPWN7kxP5+XN+cLTiGw6z8FnEfm+Yc0RjkAiABvaRIaKeKRZF+EgxgPgV65Gwlvfkwyn2dLWRw+UcPVg==';
  final vecCert = utf8.encode('not-a-real-certificate');

  test('node proof made by a .NET node verifies', () {
    expect(NodeProof.verify(expectedPublicKey: vecKey, presentedPublicKey: vecKey, proofBase64: vecProof, certificateDer: vecCert), isTrue);
    expect(NodeProof.verify(expectedPublicKey: vecKey, presentedPublicKey: vecKey, proofBase64: vecProof, certificateDer: utf8.encode('another certificate')), isFalse);
    const other = '02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5';
    expect(NodeProof.verify(expectedPublicKey: other, presentedPublicKey: other, proofBase64: vecProof, certificateDer: vecCert), isFalse);
    expect(NodeProof.verify(expectedPublicKey: vecKey, presentedPublicKey: other, proofBase64: vecProof, certificateDer: vecCert), isFalse);
  });

  // ML-DSA-87 half made by a .NET node (SystemPq.Sign, system context) whose key is the test key 0x0101…01.
  const vecDsa = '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';
  const vecPqProof = 'dfqWlpR8g5XONZpU7v6BdnYFZz5gn2DkxHBSo7dHTVvA+K1iDG4nJWxlocU2A50pMBKLZGfe2cs2HHlC0T3JAumJT7DKZZZ5jnKdHFPkTny62l3fysQ0fDxm0B9iT2P5ViQfQ6HsgBnFlLsI9R4gY1cn4+GlUb0qZ+OFmIq76qJICqoSiBnANnv9U8JKnkMLxfXRmU8d4lJlFhLlxItb+yVbH/6Kt5SCUnl2pWcuBfjwChxFfDdQpF/lsuSLbBiUWl/nuxNIy9bL7Jtjdy/oP+MKQvI3gUaYPj0eAhK+dD2mM9aWkO+Av1dAlRsQNUJvYF8g2zwW7CEUrAQmhzy7GMVpO2e1dvWIXPNhaBLe1CVlc0+Z4S5Bzfn9BS7QvItB/A/IZA4D6+1ygMc8eBTFslysz2kC8E4qXdyPfEM4iz2gCPwV8BUyCnuD/jgstnowYCJ1Kb0NFRk59zBBmD5KGLPOkATIv+pWcAM00Vmvt8rdgFeUYyEmuY8RO+4eYZ9lOD+9DkHcvwJHs6Wmzl3m/xQOiHriLzI1veqfLiqgT10mH+RsAevD3xkfJmNzv+Kv/qO6HRc9Mhoa72mIoTq4jWcxw4KzCddfF8c19dIjzDtNEwxOcQf4+CQsZ1LHbPOLl5Rel0ltQUmJJSl2x7TRMDnAsmKIO1KVGiYacbm4nZ7rQEvcegGARLOBm4xfc/iDYbS2B9dLupgGpap1AJ+uZ2f6ecLQmiDqYMGWX0PdxR7JaV1Shu8DUQmibCeizsVd6ItfDQRH8vWYFPliR8ITJqXut9q4MgDOqJvlQlaeaN34EKz4B0WvjNc5JvGAPoe5mVS05Yu/Z2bP4a5ZR/FTzfitFh5oLstx+Ukt52QNMmE+30bMtpcaEmM71bNNNnnRk2sTqVhm5MzO6Zu2GgTe8jr+EaOFsSSaWd4hNzW4dPUHYkiBXvs6Oke39WkCtliR8hRZAuKilIz0pD2VPz30ysvG0h+NOMw6UZc3rG2Ug8MJ02NEKkZIN+6o6aNGGC2hJcB1IOl9AmJ2B7rgw6r+gqWVx9zrL1fvw29VYDZmBLa67vueAzhs6o0sKsvRPmeJvOVMWnfaKXO9V9BOS4PDHpcbFd1XDp/mMzxJvbuLbn50L+v41p8sufo9EXMpgqumD427zaZAaWTl4usiC94gc+vCANP/OIb3KrPIIulA0ShMjLFPkCr44RKVqanyGNz1oTskuNrqsz8FAfrpFzdn9jYrqRG1g1OYcRCpLls8lYD1tn1/FmLr6pdrN5RNGsfnJAGvHGg65c4xBPtOIX28VW0OjztC4osvy1ZHzcjrzRek0b9uKv1BmRM+T2hQbA7ic2IAuo6mjUdxPRBZhKySb4ThWK19PYMh0UStlOopsSL4UfDMb4Mhfg1PPp26+z/NJ7TembVkxkkVSQE6prVW5mw6lw9CXOhqpBb7VffqQ5EC54DF4jzNHo/Cad6QvfgdCZptXFwj+TLfqwbrCxvvXGMEhOEKpPBaJk572vfFSHXT7N5flGTjqZSUusQVH0YeFTFtLLXtAelYDXGKfUCPecKbCyvprovZ0/h0lHkXygtnNasc41oBMvLfeS3oSNjOC/5/E2R+SdTVW6eKnTkvc0QaZMNO3O/LuxrX4BoHTgzswcxDww49/wsmW6NS4zfmwoLy7ABiz2YPlB2LZj3FcV8Mo/6KLCux6+6B7b5KkEGMKz7GgPU+HYqgqiRZsoWchUIr018fj8YZXpELitnHQZ2P2H9nlQ9P7JcKhnliqcZghXdnWYlh1kJ32sZJ/upAcTyWpyjl2z6qqMAGlWFTn6nj/Pbs7kCJo4pyplKvKmUdM5UoLvco6Bx8Mvz6l+9T5FGsqqed3R5KKBxFPu9YElZ8WZbC2QcFz/+//zbBFnweWrePNe32E4R3iwKudfyYAoZ2tQw5cg6lspmA93y76e5md0cn43KJffqePTmUGArJiiog2pBmaROMWD2JXFx6PN+YrV6b7+RmrofJSyfdxbSfwV/20a5rfEjeuPP1xdswBbH2n53Y7qZojno/gNv+zSOWD1U1Jn2PS85+AaTjar1syVOWcbPgV9XM/kzp/fBqQCGueNRy2+YuvBON+iKqF+AlLr7J6edNV8lg0GLhaPdk6xJBB/zNOJBUC+mycnk+vfb65CWfkaB4gTmneQNXhb8uz/bevsC1ac+GicEH1pcQVC34EESgziGjrxFHyiTQO4MXzaEPBfeU2thLPHJvxnIB7OXyvyjqOOyQnddmqzyNKH/db0yBOcDBeglfpgtBB4VMDI07OIjQZDd6SdZSnFX+BncAgKhbHtfogRu37gYecF2VFLgkKCeAyBE6ompfKzJ1glV+uGw59YBwjFSgtOWgjhvME/UINJd2ssm0xHoCwejs+lhXiZnPPZ3jiJvIOSyjiFcgrsh/0J+iP49UdWZ9yGCD1eSDQ9C6cKlktZtFWhXtQyjmfwGyXBfyiOEADHftiTjCyG+il5pGjxKgrwMExitEp36aqfgOi6JCy9WaH0hvPl5EbA6KXo7Lk/YPgHlwJ6rKMAvwDDUJ6vD2yUphksKGi2iNMQjbhS0nRkR6SlQy+kdDM0G5+FlMgen4lFBNAaflyATgoJswghJtnmdV/wosXBuJIPOEw6EIezmx5fIUzpmpQJmETYTmdkzTsFnNdLViphHNwl8tnBut0IWqzpZ2Ius+oTPazcn86jrOGZ/vgBeo/eAFIllhjt2SmUDAFHrlLqEsdKS/GUiVBPUN+CewDCIYQzJ1CU/Z1UGa1Ohnqy0U76e/3TGr1q53akf/k5a36CYQwXYx7y7f21zTCuOqoiDIaaXOad2BcF8GwIQ7KVfPFiaNlkj33pWk0RELoHTKRsFbhmhwRFzVrQ9PK01Kb/0hm7M1o/BV/whdOoYnMsvv89fj42ePDJLLm4Dc94SX2/rRGewBDXRdwh4RVrzvjm1IP+APS2oWJbcO3hwMqSlgPodnE5AriiUaa7b7QZRod8st3b/MCObZRcOOJofltNQ/zGWcQhlj2OUZsQPVY11Pc5AATvtqLZUmlEbhUtuTY5RwbOuADGoDpOQlumi4hP4L3bQ4VbeosESIbFqnKD8di294VwU0K04LtZTaGcYVaDhFcTk+1z1KlSCoqhwGyUlR3n03K7ZLag8TdGHOppi/0FX6n1HQuiYz2RmYHvyYOEYz7wphiSNHV2urdF+6YB0dLIoQGaMUaq8o82DxCAgEK3KIWEqyyq4ZdOgZjGCgx+CPRw2m5IZNimKNUJkxnM7OZqhGPYVufFoxPrVtvzXFyjW8otHiJTlg94l0OJ+24JWyPTL0aANnNBSvTfi8I8+y6G9IqLZAsOLjFMVH3DooJ2zj8pqbb9qXKKKvd6w1Z+vunqseoPdfFmWRDk8X418yE+4kh+S4yK506mAdoiuMWN5jN3q4tcjseRDS2WguLt40gG5JOHLnZI+Gd5RJEzCFsoMPhBWQDg/46Z4vzQG11CYqKLTginyFmd0BuQRd5uvZVm0ujzEXVK/fWW93bgEVK3THG5RF+a3mWh5rSdY5tbeBsdHbr2ibMfbO1vtse0axyLP0ZDuBQsm5J6krrhQkUC7BsZSoZ4w3prY7oMgfRJPJBLxB9MADzFwjx0SVUv6euggwaRgRTu/3KXMM4iDhIKJDxcllr7ae7prXCbYEhX9REuvfVzw9BI1pRT8mQCMvNpi/Pp2/4Cw2S06Dyb+dCDPY7Cd1duL5hvU5Z5HI/xmseRu8QeTJqfcG+9WrSB8MKyFuI/dBT+FOPMmP8oz/QwD8cDz9LIEOaICXOugqql8bEiod2BAddivsylMrn8DKfhj/jQycQubt3AQN8I9orKfsiyjpD/omWBQjE9fi7ju7vcJs1wkDNpG/klAC1WHjwPgcDiVi2WuH7+ZAZQsv6UvqatBvO69nVJ58zkNOn22PgfZ3yegGUgbMbwmAD7hO5tLt/P0EQ/tUt3kwaOCpELO3fj+2R3Z9PjwaKALvxhi+SQT4wbI/WJKOCa4nB+D9xWiz08lAZRxBcJ1C2LDtlPT2+s7fLRIX0sN2UnVuOliUkkxqFTJRsN9St5vDHEs+f7kD/Mg1XSd5YLlz6L/zgc3z4EBve5eaD0pA5uqRsRu03tz7sTUBw3nSEKmJHN8H4qeTNGEn5GxCu/sfg5I8PUyGd5/nVfWo+24iw4uSX0M499iMBpsuojdQ8/8c6WwGPZW0Wae18qD1ht78GuB2MUKjRvTdUPB3RnHrCutpiFvN8Opb3571Ei8T7yQyPHy/SWdcPA0ip07mx8LSDJEIHGNmDPVEG6ehz9si/QWAqDn67s4awTIQh0g/i+NxM20q/6dPiR5ThrMN7jvBevYMnkdYSo6PEMvBYmDabas+unD8OW0wFUZrmFz7TMOUop1gi3jeHUknsMOFALUeFinq/EkD8xsCjvFVjdXrtPpZJu5/7KqqAFvyhiOTyzBmCdL/SfLuQDrsuhQ2zir3/RjA6DgyqzY901A/KYlrGCa4E9ynD485woV6neLeQWhECbBOWIgP1P+m0zUQkJL1vPpB8Oc12f/lqnFSoJE1RbBBz8Ts/kZ1cV0VuKB7j0fskdB22bNr2JHFcZJ3FPrxGRRaeWrOmQO+1RfWx5/yz38xLJP+AqpetnyYmWMVUzgPonl2OWNBQ6ynlisxSDNILi3VpYQ4omrZa+ePjn2OO8i8aKVBhcKuVghob8o6c1tPjUkH06OFzc4qQBvfveDcjrRbrTovgr9Q3AcBsJlpJAVDJ37hUSvlppeQpc7QBOBzUTG+zsn6YNPvyhKi7NFqwJ8CJdfK//5PTwbWPWKojK00fFBa/2dIKslWYtkHb/fY5uvUQqmtg/4d6qUr5jdXAMwfPqP7gbQzIP9kSlMoVoVFpep0wb/v4cVNvTlNXM1JX3tjSr070NFfXy59exZ78ntnKsWsVZI4Qy0I1nra8do8hFXfxcziBJtDMPZn2V8eB4yYLPxXgpCoEiVjyCWXa8e02qI5jcC68K1py4LwgVbh5NXspd/lGglzx/896NCa26oeUKaUlwFCPJaClgmMlrMA+NrRCTLoL+loplwRkIXyV5NjH9TPKNv6xKpI5VpqlTjxEvMjOjaK0vxsVWTet4GTrGed6Cgx4Syyw05hLHww+hpuZIUQG5Q+4JUdgo8YIkatHY6Ng6+tRET7ulnz8d3NbkHJwotAgUCpyUDjw2nyK+e57zTF9ZHEj/Ppx3jTs5OweZjbZ92J7YBF0YoK7ZiZy03FOCy73t8SEeP67zBvMFPgE9EPOK2s7nsWxHGuay9iYCpt7IHJYoAZGxek8c7bvY39onE/chVkPy3CqgUf6VHZzqZpWJCm6aiCgXCZkMEoRJ1nTDi08CDQyHDmpCF6NJS9K3DBvwEgJ/fXLmGzbcp0J7Iu0ePe6kjMlOVkctluXCUTIz30BoZNJx1m4A5/bAUt90ogxZm5c0Qc7/qHL0nLgzpKeGLqEyU/Ax4vBrnO3sNP+DrTGpCGjPTsP6V9gCVGIxdh/VJUIfl9VF2CTN6wFrtoLVlPgQU2umsKlUY7d64ysRQqr+fIY4OZVOclfguHIo41pyuZBcWyDypZt29ktJ5N/B3I9ntg6zpe1OqypsnMVupy/nQi3stNa3/hxtPH8uItXfJ6BFBc5Jv15vPe73pUEC554I6odaOFXEY68tasjRdSkm8L32xGghiLeyg/IkWMwnhlzmBc5cZkpCrOgANPGN/6p1CXQC9UHy85OpTpnWA6pyQA0wNacd6ClrXXxe/3pGrtRXTYehh3TT2H3S09JZwISw7rUzB1+uoVbupoaQzEE9THULnrRZQU/sADgKw+H33vNlTG4VU5DUBeGbmaNoNedRml+fH0O2slOgNSA5XBXu2hq4c0EIMK94MUADcEogD/Xac5VWvsCBfgs1PWq0hjy5y2a32Yi3ulzi1pPl22IcU+6MM9C7cMWfHn/7+ub5V9IbPY7wYrwwoEhDt813ttdAYlbr6NhCpYRmUYlXWa7YTxj5uP2l3MkjDRqjZ8tu+3DXCc6mZG/fE+6uybRl8IEuQfY3B6nfAKJkx5jZirrs3d+QZATYKRqq0mcpeeqs3X2vILLTxY1O8pLkR1nsriBDI9oqy61v4AAAAAAAAAAAAAAAAAAAAAAAADCRQbJCoxOQ==';

  test('ML-DSA node proof made by a .NET node verifies, in the system context only', () {
    expect(NodeProof.verifyPq(dsaBase64: vecDsa, pqProofBase64: vecPqProof, certificateDer: vecCert), isTrue);
    expect(NodeProof.verifyPq(dsaBase64: vecDsa, pqProofBase64: vecPqProof, certificateDer: utf8.encode('another certificate')), isFalse);
    expect(NodeProof.verifyPq(dsaBase64: vecDsa, pqProofBase64: null, certificateDer: vecCert), isFalse);
    expect(NodeProof.verifyPq(dsaBase64: vecDsa, pqProofBase64: 'AAAA', certificateDer: vecCert), isFalse);
  });

  test('a bound node key is looked up once and kept', () async {
    var calls = 0;
    NodeProof.lookupDsa = (pk) async {
      calls++;
      return pk == vecKey ? vecDsa : null;
    };
    expect(await NodeProof.boundDsa(vecKey), vecDsa);
    expect(await NodeProof.boundDsa(vecKey.toUpperCase()), vecDsa);
    expect(calls, 1);
    expect(await NodeProof.boundDsa('02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5'), isNull);
    NodeProof.lookupDsa = null;
    NodeProof.forgetDsa();
  });

  test('an IP endpoint needs the node key, a host endpoint does not', () {
    expect(NodeAddress.isIpLiteral('203.0.113.7'), isTrue);
    expect(NodeAddress.isIpLiteral('store-1.deltanium.com'), isFalse);
    final base = NodeAddress.of('', 'tcps://203.0.113.7:7333', publicKey: vecKey);
    expect(base, 'https://203.0.113.7:7333');
    final route = NodeAddress.routeFor(Uri.parse('$base/api/x'))!;
    expect(route.keyMode, isTrue);
    expect(route.nodePublicKey, vecKey);
    expect(NodeAddress.of('', 'tcps://198.51.100.9:7333'), ''); // no key: not reachable
    expect(NodeAddress.routeFor(Uri.parse('https://store-1.deltanium.com/api')), isNull);
    expect(NodeAddress.of('https://store-1.deltanium.com', 'tcps://store-1.deltanium.com:7333'), 'https://store-1.deltanium.com');
    expect(NodeAddress.routeFor(Uri.parse('https://store-1.deltanium.com/api'))!.keyMode, isFalse);
  });

  for (final honest in [true, false]) {
    test('IP endpoint over TLS: ${honest ? "the registered node is accepted" : "a different key is refused"}', () async {
      final ctx = SecurityContext()
        ..useCertificateChainBytes(utf8.encode(_testCert!.certPem))
        ..usePrivateKeyBytes(utf8.encode(_testCert!.keyPem));
      final server = await SecureServerSocket.bind(InternetAddress.loopbackIPv4, 0, ctx);
      final nodeKey = BigInt.parse('11' * 32, radix: 16);
      final signingKey = honest ? nodeKey : BigInt.parse('22' * 32, radix: 16);
      server.listen((sock) async {
        final reader = DltpReader(sock);
        await reader.readExact(7);
        sock.add(DltpWire.preface);
        final hello = await reader.readFrame();
        expect(hello['method'], 'HELLO');
        final certDer = _pemToDer(_testCert!.certPem);
        sock.add(DltpWire.frame({
          'id': 0,
          'status': 200,
          'headers': {'X-Node-PubKey': vecKey, 'X-Node-Proof': _sign(signingKey, NodeProof.message(NodeProof.certHash(certDer)))},
        }));
        try {
          final req = await reader.readFrame();
          sock.add(DltpWire.frame({'id': req['id'], 'status': 200, 'headers': {}, 'body': base64.encode(utf8.encode('ok'))}));
        } catch (_) {}
        await sock.close();
      });

      final base = NodeAddress.of('', 'tcps://127.0.0.1:${server.port}', publicKey: vecKey);
      final client = DltpRoutingClient();
      try {
        if (honest) {
          final r = await client.get(Uri.parse('$base/api/version'));
          expect(r.body, 'ok');
        } else {
          await expectLater(client.get(Uri.parse('$base/api/version')), throwsA(isA<DltpException>()));
        }
      } finally {
        client.close();
        await server.close();
      }
    }, skip: _testCert == null ? 'openssl is not installed' : false);
  }

  test('requests for other hosts are untouched', () async {
    var hit = false;
    final client = DltpRoutingClient(inner: _FakeClient(() => hit = true));
    await client.get(Uri.parse('https://api.example.com/x'));
    expect(hit, isTrue);
  });
}

class _FakeClient extends http.BaseClient {
  _FakeClient(this.onSend);
  final void Function() onSend;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    onSend();
    return http.StreamedResponse(Stream.value(utf8.encode('ok')), 200);
  }
}

List<int> _pemToDer(String pem) => base64.decode(pem
    .split(RegExp(r'\r?\n'))
    .map((l) => l.trim())
    .where((l) => l.isNotEmpty && !l.startsWith('-----'))
    .join());

String _sign(BigInt d, String message) {
  final domain = pc.ECDomainParameters('secp256k1');
  final signer = pc.Signer('SHA-256/DET-ECDSA')..init(true, pc.PrivateKeyParameter<pc.ECPrivateKey>(pc.ECPrivateKey(d, domain)));
  final sig = signer.generateSignature(Uint8List.fromList(utf8.encode(message))) as pc.ECSignature;
  var s = sig.s;
  if (s > domain.n >> 1) s = domain.n - s;
  List<int> enc(BigInt v) {
    var b = v.toRadixString(16);
    if (b.length.isOdd) b = '0$b';
    final bytes = [for (var i = 0; i < b.length; i += 2) int.parse(b.substring(i, i + 2), radix: 16)];
    return bytes.first >= 0x80 ? [0, ...bytes] : bytes;
  }
  final r = enc(sig.r), ss = enc(s);
  return base64.encode([0x30, r.length + ss.length + 4, 0x02, r.length, ...r, 0x02, ss.length, ...ss]);
}
