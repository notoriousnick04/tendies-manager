# Tendies Manager

A rootless package for jailbroken iOS (tested target: Dopamine, iOS 18.5, `iphoneos-arm64`) that installs `.tendies` PosterBoard wallpaper packs, lists what's installed, and removes them.

## Install (Sileo)

Add this source in Sileo:

```
https://notoriousnick04.github.io/tendies-manager/
```

Or tap: [Add to Sileo](sileo://source/https://notoriousnick04.github.io/tendies-manager/)

Then install **Tendies Manager** (`com.killywilly.tendiesmanager`). The package installs:

- `/var/jb/Applications/TendiesManager.app` — UIKit app (Tendies)
- `/var/jb/usr/libexec/tendiesd` — root LaunchDaemon (`com.killywilly.tendiesd`)
- `/var/jb/Library/LaunchDaemons/com.killywilly.tendiesd.plist`

## Use

1. Open **Tendies**, tap **+**, pick a `.tendies` file (ZIP with one or more PosterBoard descriptor folders). Or switch to the **Community** tab to browse and install wallpapers from the [CAPlayground community catalog](https://caplayground.vercel.app/wallpapers) directly.
2. The daemon unpacks it, selects the target provider from suggestion metadata or the top-level descriptor container (`video-descriptor` goes to Photos, `descriptor/VideoCAML` and other Collections descriptors stay in Collections), adapts each descriptor to the device's logical screen class (for example `414w-896h@2x~iphone` on iPhone 11): it rewrites `logicalScreenClass`, `Wallpaper.plist` asset filename references, matching directory/asset names, `productTypes`, and `userInfo` references. It also copies each descriptor into the PosterBoard extension store (Collections gets dual-injected into `com.apple.WallpaperKit.CollectionsPoster` and `com.apple.Posters.CollectionsPosterApp` when both exist) and re-keys it with a fresh five-digit identifier — `descriptor.identifier`, `userInfo.wallpaperRepresentingIdentifier`, and `Wallpaper.plist`'s top-level `identifier`.
3. The daemon merges PosterBoard's reload flags into its container and global defaults, then restarts PosterBoard. The app also calls `IPSettingsUtilities -setLanguage:` so Collections rebuilds. Respring uses `launchctl kickstart -k` first (fast launchd restart) and falls back to `SIGKILL` on SpringBoard; both the method and elapsed time are logged. Wait a few minutes under **Add New Wallpaper → Collections**; if a wallpaper still does not appear, tap **Refresh Collections** in the `…` menu or reboot.
4. Swipe left on any item in Tendies to remove it. The `…` menu has Refresh, Show Other Descriptors, Diagnostics (daemon version, device model, logical screen class, manifest schema, PosterBoard container, descriptor counts/IDs per extension, manifest/live/missing counts, pref flags), Send Logs to Dev, Remove All Installed, Refresh Collections, and Respring. Schema 8 migration repairs older 1.4.x installs automatically by re-keying schema 1–3 packs, adapting schema 4–5 packs to the device screen class, moving Collections-shaped descriptors (such as `descriptor/VideoCAML` looping wallpapers) out of Photos into Collections (schema 6), and normalizing every managed Collections descriptor for iOS 18 (schema 7): string `userInfo` identifier, `versions/1`, `LayeredAnimation` with `contentVersion 2.01`, complete `index.xml`, and removal of template suggestion metadata, snapshots, and foreign-device supplements. Schema 8 repairs converted descriptors: iOS 26 Marble/Lavender `ParameterizedCA` templates are converted to the legacy `Chip`/`LayeredAnimation` shape with both Background and synthesized transparent Floating planes, `appearanceAware` enabled, default prominent colors, standard Locked/Unlock/Sleep CA state blocks, and canonical looping index metadata.
5. **Send Logs to Dev** collects diagnostics, device/OS/screen-class details, the installed manifest, per-descriptor identifiers/paths/screen class/product types, datastore summary, and the tail of `/var/jb/var/log/tendiesd.log`, uploads the bundle to paste.rs (dpaste fallback), copies the link, and offers a prefilled GitHub issue containing that link. Submit the issue so the developer can read the log bundle without manual copy-paste.

## Files on device

- Manifest: `/var/mobile/Library/TendiesManager/installed.json`
- Daemon log: `/var/jb/var/log/tendiesd.log`
- Socket: `/var/jb/var/run/tendiesd.sock`

## Build from source

Requires clang with `ld64.lld`, `dpkg-deb`, an iPhoneOS SDK, and `ldid`.

```bash
./scripts/build.sh     # -> build/pkg/com.killywilly.tendiesmanager_<version>_iphoneos-arm64.deb
./scripts/mkrepo.sh    # -> docs/Packages, Packages.gz, Packages.xz, Release, docs/debs/
```

Toolchain expectations: `.toolchain/iPhoneOS16.5.sdk` and `.toolchain/ldid` (override with `IOS_SDK` / `LDID`).

## Repo layout

```
Sources/daemon/   tendiesd: TMStore (logic), TMServer (socket), TMZip (miniz), TMUtil
Sources/app/      UIKit app: AppDelegate, TMWallpapersViewController, TMClient
Resources/        Info.plist + generated app icons
packaging/        control, postinst, prerm, launchd plist, entitlements
scripts/          build.sh, mkrepo.sh, gen_icon.py
docs/             GitHub Pages Sileo repo (Packages*, Release, debs/, index.html)
```
