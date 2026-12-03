# pqcrypto 0.4.5, patched for Deltanium

Copied from pub.dev `pqcrypto` 0.4.5 (MIT, see LICENSE): `lib/`, `LICENSE`, `pubspec.yaml`, `README.md` only.

One change, in `lib/src/algos/kyber/kem.dart` (`decapsulate`): the constant-time select mask.

Upstream computes `eqMask = (((diff | -diff) >> 31) & 0xFF) ^ 0xFF`. On the Dart VM that is right. Compiled to
JavaScript, `|` returns an unsigned 32-bit number, so for a ciphertext that does not re-encrypt (diff > 0) the mask is
0xFE instead of 0x00 and ML-KEM's implicit rejection returns a mix of K' and K_bar instead of K_bar. NIST's ACVP
decapsulation vectors catch it: `flutter test --platform chrome test/pq_kem_test.dart`.

Patched: `eqMask = ((diff - 1) >> 31) & 0xFF` (diff is in [0, 2^31)).

Drop this copy and go back to the pub.dev package once upstream fixes it and the test passes in Chrome.
