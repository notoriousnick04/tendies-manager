# Tendies Manager

A rootless package for jailbroken iOS (tested target: Dopamine, iOS 18.5, `iphoneos-arm64`) that installs `.tendies` PosterBoard wallpaper packs, lists what's installed, and removes them.

Current release: **1.4.22 (build 32)**, manifest schema 16.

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
3. The daemon merges PosterBoard's reload flags into its container and global defaults, then restarts PosterBoard and the CollectionsPoster extension so the active lock screen refreshes immediately. Install and remove no longer call `IPSettingsUtilities -setLanguage:` automatically; that heavy locale refresh now runs only when you explicitly tap **Refresh Collections**. Respring `SIGKILL`s SpringBoard first (launchd restarts it immediately) and falls back to `launchctl kickstart -k`; both the method and elapsed time are logged. If a wallpaper does not appear under **Add New Wallpaper → Collections**, tap **Refresh Collections** in the `…` menu or reboot.
4. Swipe left on any item in Tendies to remove it. The `…` menu has Refresh, Show Other Descriptors, Diagnostics, Auto Report (`<status>`)…, Send Logs to Dev…, Remove All Installed, Refresh Collections, and Respring. Community installs show byte progress while downloading.

## Manifest migration (schema 16)

Older 1.4.x installs are repaired automatically on the next request:

- **Schema 4** — re-keys schema 1–3 packs.
- **Schema 5** — adapts schema 4 packs to the device's logical screen class.
- **Schema 6** — moves Collections-shaped descriptors (such as `descriptor/VideoCAML` looping wallpapers) out of Photos into Collections.
- **Schema 7** — normalizes every managed Collections descriptor for iOS 18: string `userInfo` identifier, `versions/1`, `LayeredAnimation` with `contentVersion 2.01`, complete `index.xml`, and removal of template suggestion metadata, snapshots, and foreign-device supplements.
- **Schema 8** — repairs converted descriptors: iOS 26 Marble/Lavender `ParameterizedCA` templates are converted to the legacy `Chip`/`LayeredAnimation` shape with both Background and synthesized transparent Floating planes, `appearanceAware` enabled, default prominent colors, standard Locked/Unlock/Sleep CA state blocks, and canonical looping index metadata.
- **Schema 9** — adds the Collections contents marker `com.apple.posterkit.provider.contents.galleryOptions` to every managed descriptor version folder. The 1.4.11 implementation scanned every provider alphabetically and could copy EmojiPoster's 760-byte archive with a null display-name key.
- **Schema 10** — re-runs normalization and rewrites any galleryOptions archive that lacks a real display-name object. The template scan now only reads stock descriptors inside `com.apple.WallpaperKit.CollectionsPoster` (then the modern Collections extension), skips every managed descriptor path from the manifest, and clones the stock archive with the managed pack's display name. If no stock template exists it writes an embedded XML NSKeyedArchiver archive that also carries the display name. Every write is logged as `galleryOptions written folder=… display=… source=collections:<folder>|embedded bytes=… replaced=0|1|2`. PosterBoard is restarted when anything changed.
- **Schema 11** — strips iOS 26 Liquid Glass CAML nodes from installed `.ca` bundles so they render correctly on iOS 18.
- **Schema 12** — relocates full-screen opaque Floating-plane backdrop layers into the Background plane in managed Collections descriptors, restoring the lock-screen clock when the Floating backdrop covers it (Checkr1n).
- **Schema 13** — applies the same Floating-plane relocation to each poster's per-poster configuration copy (`configurations/<UUID>/versions/<n>/contents/…`), which is what PosterBoard actually renders, and restarts CollectionsPoster so the live lock screen updates without a manual respring.
- **Schema 14** — extends the Floating-plane relocation to full-canvas opaque image layers (not just solid `backgroundColor` layers), copies their referenced assets into the Background plane, and carries their state setters and transitions across so lock/unlock opacity behavior is preserved (OppoFindX7Ultra). Transparent Floating artwork stays in Floating.
- **Schema 15** — backports CAPlayground/iOS 26 `ParameterizedCA` `<style>` blocks to classic iOS 18 `LayeredAnimation` states: `wallpaperPropertyGroups` become `Locked`/`Unlock`/`Sleep` `LKStateSetValue` entries per layer `id`, `wallpaperParallaxGroups` bake the neutral `mapMinTo`/`mapMaxTo` midpoint into the parallax layers, the `floating` subtree is split into the `Chip_Floating` plane with its assets, CAPlayground `<p>` animation tags become `<animation>`, sepia filter intensity is clamped, and `<style>` plus iOS 26 parallax `<animations>` blocks are removed. Also reapplies the backport to active configuration copies (spiderman / Marble / Lavender packs).
- **Schema 16** — refreshes a selected configuration copy whose descriptor identifier no longer exists after remove/reinstall or descriptor re-keying. Matches the configuration's wallpaper display name and bundle set to the single managed descriptor that fits, swaps in the descriptor's newest contents atomically, and updates the configuration's descriptor identifier. Also runs after install and on Refresh Collections.

Any migration failure leaves the manifest schema at the last completed stage so the next request retries.

## Diagnostics and automatic reports

**Diagnostics** in the `…` menu shows daemon version, device model, logical screen class, manifest schema, PosterBoard container, descriptor counts/IDs per extension, manifest/live/missing counts, preference flags, PosterBoard SQLite status (`tables` and `poster` row count), GalleryCache entry count, health warnings, and the last automatic report status.

**Automatic reports** run without manual action:

- On app launch (throttled: at most once per build per 15 minutes).
- After a successful install.
- After an install failure, remove failure or partial remove, list-load failure (deduplicated while the same error persists), refresh failure, or reset failure.

Each report asks the daemon for a `collectlogs` bundle tagged with a `reason` and includes:

- Health warnings (schema state, missing extensions root, missing managed entries, descriptor problems, missing/invalid SQLite poster table, remaining GalleryCache entries).
- A read-only snapshot of PosterBoard's `PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3` (table row counts plus `poster`, `posterAttributes`, and `posterRoleMembership` samples).
- GalleryCache listing with bounded plist/raw content summaries for each cache entry.
- Full internals of every managed descriptor: identifier, descriptor-root and version-root file listings, contents listing, configurableOptions sidecar summary, `galleryOptions` archive shape (objects, display key/value, completeness), `userInfo`, `Wallpaper.plist` fields, asset references and whether referenced `.ca` bundles exist, CA `index.xml` keys, and `main.caml` health (`<states>`, `<stateTransitions>`, `<CALayer>`).
- Full internals of stock Collections descriptors too, so the stock galleryOptions shape is visible in the bundle.
- Crash-report scan for `CollectionsPoster` / `PosterBoard` / wallpaper entries under `/var/mobile/Library/Logs/{CrashReporter,DiagnosticReports}` (bounded head of the newest 12 matches).
- Datastore summary, installed manifest, and the tail of `/var/jb/var/log/tendiesd.log`. The bundle is capped at 900 KiB with an explicit truncation marker.

The bundle is uploaded to paste.rs (dpaste fallback). The app persists the report URL, prefilled GitHub issue URL, timestamp, reason, status, and any error in app defaults. Open **Auto Report (`<status>`)…** in the `…` menu to see the last report, tap **Open GitHub Issue** to submit the prefilled issue with the bundle link, or **Copy Report Link**. No GitHub token is embedded, so the issue submission is the one tap left to the user; the log bundle itself is already uploaded and the report URL is recorded.

**Send Logs to Dev…** remains as a manual fallback. It uploads the same bundle with reason `manual` and offers the same Open GitHub Issue / Copy Link actions.

## Files on device

- Manifest: `/var/mobile/Library/TendiesManager/installed.json`
- Daemon log: `/var/jb/var/log/tendiesd.log`
- Socket: `/var/jb/var/run/tendiesd.sock`
- App report state: `NSUserDefaults` keys `TMReportLastURL`, `TMReportLastIssueURL`, `TMReportLastDate`, `TMReportLastReason`, `TMReportLastStatus`, `TMReportLastError`

## Build from source

Requires clang with `ld64.lld`, `dpkg-deb`, an iPhoneOS SDK, and `ldid`.

```bash
./scripts/build.sh     # -> build/pkg/com.killywilly.tendiesmanager_<version>_iphoneos-arm64.deb
./scripts/mkrepo.sh    # -> docs/Packages, Packages.gz, Packages.xz, Release, docs/debs/
```

Toolchain expectations: `.toolchain/iPhoneOS16.5.sdk` and `.toolchain/ldid` (override with `IOS_SDK` / `LDID`). `tendiesd` links `libsqlite3` from the SDK for the diagnostic snapshot.

## Repo layout

```
Sources/daemon/   tendiesd: TMStore (logic), TMServer (socket), TMZip (miniz), TMUtil
Sources/app/      UIKit app: AppDelegate, TMWallpapersViewController, TMClient, TMDiagnosticsReporter
Resources/        Info.plist + generated app icons
packaging/        control, postinst, prerm, launchd plist, entitlements
scripts/          build.sh, mkrepo.sh, gen_icon.py
docs/             GitHub Pages Sileo repo (Packages*, Release, debs/, index.html)
```
