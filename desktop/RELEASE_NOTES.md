Deltanium for desktop. Free to download. Your keys stay on your computer.

**Windows (64-bit):** download `Deltanium-Windows-x64.zip`, extract it, and run `Deltanium.exe`.
The app is not code-signed yet, so Windows SmartScreen may say "Windows protected your PC".
Click **More info** → **Run anyway**.

**macOS (Apple Silicon and Intel):** open `Deltanium-macOS.dmg` and drag **Deltanium** to Applications.
The app is not notarized yet. The first time, macOS will refuse to open it. Go to
**System Settings → Privacy & Security** and click **Open Anyway**.

**New in 1.4.9: quantum-resistant by default.** Update before **2026-12-08 12:00 UTC**: from then on the network
only accepts requests that carry an ML-DSA signature, which older versions cannot make.
- Your account publishes its post-quantum keys (ML-KEM-1024, ML-DSA-87) by itself after you sign in. They come from
  your recovery phrase, so there is nothing new to back up. Publishing them is free.
- Everything you sign is signed twice, with ECDSA and ML-DSA-87; keys for private posts and messages are wrapped with
  secp256k1 and ML-KEM-1024. Someone who breaks only secp256k1 gets nothing.
- Followers and subscribers posts use a monthly group key, given to each follower over ML-KEM. This replaces proxy
  re-encryption (PRE), which had no post-quantum form. Posts made with PRE in older versions can no longer be opened.
- Move your account to a new key: your D, profile, follows and stored files move with it.
- Nodes that published an ML-DSA key must prove it when the app connects to them.
- Vietnamese throughout, and a wider desktop layout.

Check your download against `SHA256SUMS.txt`. Source code: this repository. Third-party licenses: `THIRD_PARTY_NOTICES.txt`.
