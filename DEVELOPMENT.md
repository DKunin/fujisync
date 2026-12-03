# Development

Use Xcode 15.3 or later on macOS 14 or later. The Xcode project is checked in and references the local Swift package. The app ships with native C source pinned in the repository. No dependency fetch is required.

```sh
swift test
swift build --product fuji-diagnostics
python3 Tests/NativeProtocol/loopback.py .build/debug/fuji-diagnostics
./Scripts/build.sh
./Scripts/package-dmg.sh
```

The Python loopback test uses local ports 51540–51542 and 55740. Quit any FujiSync app set to PC AutoSave before running that test. It exercises the real C/Swift layer, including LAN registration, fragmented TCP framing, metadata enumeration and verified byte-for-byte imports. It does not simulate full camera firmware. The macOS app and CLI are universal binaries. If you edit `project.yml`, regenerate the checked-in Xcode project with XcodeGen 2.45.3.

## Diagnostics CLI

Run `swift run fuji-diagnostics --help` or use the compiled `fuji-diagnostics` included in the DMG.

```sh
swift run fuji-diagnostics list --mode simulated
mkdir -p "$PWD/build/demo-photos"
swift run fuji-diagnostics download --mode simulated --fault interruptOnce \
  --destination "$PWD/build/demo-photos" --all
swift run fuji-diagnostics list --mode wifi
swift run fuji-diagnostics download --mode wifi --destination "$HOME/Pictures" --handle 1
```

For LAN mode, run `swift run fuji-diagnostics pair --mode autosave`, then register **FujiSyncCLI** from the camera’s PC Auto Save settings. Run `swift run fuji-diagnostics list --mode autosave` before selecting PC Auto Save on the camera. Start PC AutoSave again on the camera for each CLI command. The CLI and menu bar app use distinct PC AutoSave registration names and history. The CLI supports `--history FILE` for repeatable test runs.

## Optional signing and notarization

The default build uses local ad-hoc signing and requires no Apple Developer account. The downloadable 0.1.0 DMG contains an ad-hoc signed app and CLI. If the OS blocks that copy, build from source.

For distribution under your own Apple Developer account, create a notarytool Keychain profile, then run the packaging script with the Developer ID Application identity and that profile. The script signs the application and CLI, signs the DMG, submits it to Apple, staples the accepted result and verifies the image.

```sh
FUJISYNC_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
FUJISYNC_NOTARY_PROFILE="your-notary-profile" \
./Scripts/package-dmg.sh
```
