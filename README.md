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
2. The daemon unpacks it, copies each descriptor into the PosterBoard extension store (Collections gets dual-injected into `com.apple.WallpaperKit.CollectionsPoster` and `com.apple.Posters.CollectionsPosterApp` when both exist), and re-keys the descriptor with a same-length identifier while preserving the pack's asset filenames and directories.
3. Tap **Respring** in the install alert (or run it from the `…` menu) to refresh the wallpaper picker. The wallpaper appears under Collections.
4. Swipe left on any item in Tendies to remove it. The `…` menu has Refresh, Show Other Descriptors, Remove All Installed, Refresh Collections (non-destructive; calls `IPSettingsUtilities -setLanguage:`), and Respring.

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
