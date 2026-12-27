# LendScreen

Use a spare Mac as a real extra display for another Mac, over your home network.

macOS sees it as a normal extended display, so you can drag windows onto it and arrange it in System Settings. It is handy for older iMacs that support neither Target Display Mode nor AirPlay to Mac.

![LendScreen's start window, and the pairing window asking whether the codes on both Macs match](docs/screenshot.png)

- One app for both Macs, Apple silicon and Intel
- Hardware H.264 video, up to 60 frames per second
- Encrypted, with a one-time pairing code you compare on both screens
- No account, server, analytics or internet connection needed

## Install

You need macOS 13 or later on both Macs.

1. Download `LendScreen.zip` from Releases and unzip it on **both** Macs.
2. Move LendScreen to Applications and open it. If macOS blocks it because it isn't notarized, try to open it once, then go to **System Settings > Privacy & Security** and choose **Open Anyway**. On macOS 14 or earlier you can also right-click the app and choose **Open**.

## Use

1. On your main Mac, choose **Add a Screen to This Mac**.
2. On the spare Mac, choose **Use This Mac as the Screen**, then pick your main Mac.
3. Check that both show the same code, and confirm on both.
4. On the main Mac, allow Screen Recording when asked, then quit and reopen LendScreen.

Press **Esc** on the spare Mac to stop. On the main Mac, use the menu bar icon.

## Limits

- LendScreen uses `CGVirtualDisplay`, a private macOS API, because there is no public one for creating displays. A macOS update could break it.
- Picture only: no sound, and the spare Mac's keyboard and mouse do not control the main Mac.
- Each Mac remembers one pairing per role.
- 5K screens are streamed at up to 3840 × 2160.
- Wi-Fi quality affects smoothness. Ethernet is best.

## Security

Pairing uses Curve25519 key agreement. The six-digit code lets you detect anyone in the middle, so only confirm when both codes match. The stream then uses TLS 1.2 with the resulting key. The key is stored in `~/Library/Application Support/LendScreen`, readable only by your user account. TLS with a pre-shared key has no forward secrecy: someone who records the traffic and later steals that key could decrypt the recording.

## Build

You need Xcode or its command line tools.

```bash
./test.sh    # pairing, encryption and streaming tests
./build.sh   # dist/LendScreen.app and dist/LendScreen.zip
```

## License

MIT
