# Tendies Manager

A rootless package for jailbroken iOS (tested target: Dopamine, iOS 18.5, `iphoneos-arm64`) that installs `.tendies` PosterBoard wallpaper packs, lists what's installed, and removes them.

Current release: **1.4.33 (build 43)**, manifest schema 18.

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

### Clear Icons

The same Sileo source also ships **Clear Icons** (`com.killywilly.clearicons`), a SpringBoard tweak that re-renders every home screen, dock, folder, and App Library icon with an iOS 26-style liquid glass treatment on iOS 18: a live backdrop blur behind each icon tile (gaussian blur + saturation via `CABackdropLayer`, with a `UIVisualEffectView` fallback), translucent desaturated artwork above it, plus bloom, top sheen, and a specular glass rim overlay.

The tweak installs to `/var/jb/Library/MobileSubstrate/DynamicLibraries/ClearIcons.dylib` + `ClearIcons.plist` (filter `com.apple.SpringBoard`, requires ElleKit, which Dopamine provides). On iOS 18 it hooks `SBIconImageView -updateImageContentsWithImage:imageAppearance:isRealContentsImage:animated:`, `-setDisplayedImage:`, layout/superview changes, and `SBFolderIconImageView -layoutSubviews`, `-configureGridMiniLayer:`, `-fulfillGridLayerForPageElement:`, and `-folderIconImageCache:didUpdateImagesForFolderIcon:imageAppearance:`; folder preview tiles get the same glass underlay with their internal `MTMaterialView` background suppressed, and every mini app icon inside the folder preview is re-rendered as a translucent glass tile with its own sheen and rim via `SBIconGridImage` cell patching, so folder tiles, their inner preview icons, and icons inside opened folders all match the rest of the home screen. The glass rim, bloom, and sheen are baked directly into each processed icon bitmap (with no extra overlay layers), each icon uses a single `CABackdropLayer` for its live backdrop, and folder tiles reuse a cached single-layer overlay image; notification badges stay above the icon image, and folder open/close transitions suppress the icon glass treatment while folder content is hosted inside the icon view, avoiding a white rim flash. The arm64e slice is built with chained fixups and pointer-auth relocations so SpringBoard loads it. Install resprings SpringBoard automatically; remove it in Sileo to respring back to stock icons.

Preferences live in `/var/mobile/Library/Preferences/com.killywilly.clearicons.plist`:

| key | type | default | meaning |
|---|---|---|---|
| `enabled` | bool | `true` | master switch |
| `style` | int | `0` | `0` light clear, `1` dark clear, `2` auto (follows UI style) |
| `alpha` | float | `0.62` | icon tile opacity, clamped `0.25`–`1.0` (lower = clearer) |

Edit the plist (Filza or `defaults`), then respring. A `com.killywilly.clearicons.changed` Darwin notification reloads prefs live and clears the render cache without a respring.

## Use

1. Open **Tendies**, tap **+**, pick a `.tendies` file (ZIP with one or more PosterBoard descriptor folders). Or switch to the **Community** tab to browse and install wallpapers from the CAPlayground catalog and the Nugget Custom catalog (passcode themes and Apple templates are excluded). Filter by source with the segmented control and search by name, creator, description, or source.
2. The daemon unpacks it, selects the target provider from suggestion metadata or the top-level descriptor container (`video-descriptor` goes to Photos, `descriptor/VideoCAML` and other Collections descriptors stay in Collections), adapts each descriptor to the device's logical screen class (for example `414w-896h@2x~iphone` on iPhone 11): it rewrites `logicalScreenClass`, `Wallpaper.plist` asset filename references, matching directory/asset names, `productTypes`, and `userInfo` references. It also copies each descriptor into the PosterBoard extension store (Collections gets dual-injected into `com.apple.WallpaperKit.CollectionsPoster` and `com.apple.Posters.CollectionsPosterApp` when both exist) and re-keys it with a fresh five-digit identifier — `descriptor.identifier`, `userInfo.wallpaperRepresentingIdentifier`, and `Wallpaper.plist`'s top-level `identifier`. Installed packs stay as shipped; the daemon does not rewrite CAML.
3. The daemon merges PosterBoard's reload flags into its container and global defaults, then restarts PosterBoard and the CollectionsPoster extension so the active lock screen refreshes immediately. Install and remove no longer call `IPSettingsUtilities -setLanguage:` automatically; that heavy locale refresh now runs only when you explicitly tap **Refresh Collections**. Respring `SIGKILL`s SpringBoard first (launchd restarts it immediately) and falls back to `launchctl kickstart -k`; both the method and elapsed time are logged. If a wallpaper does not appear under **Add New Wallpaper → Collections**, tap **Refresh Collections** in the `…` menu or reboot.
4. Swipe left on any item to remove it; managed rows also offer **Rebuild**, which re-extracts the stored original `.tendies` archive, re-keys and re-normalizes every descriptor for the current device, extracts every CAML layer from each wallpaper plane, recomposes the full layer tree at the same bounds/positions/transforms, validates the recomposed CAML, and repacks the rebuilt descriptors into a fresh canonical `.tendies` archive (`/var/mobile/Library/TendiesManager/archives/<recordID>-rebuilt.tendies`, validated by extracting it again) while keeping the original archive for future rebuilds. It replaces the installed folders atomically, refreshes stale configurations, and restarts PosterBoard. Installs without a stored archive fall back to repairing the installed descriptor in place, then still repack the recomposed result. Before Rebuild swaps anything, it saves the previous installed descriptor folders and manifest record under `/var/mobile/Library/TendiesManager/backups/<recordID>/`; when that restore point exists, managed rows also offer **Restore**, which validates the backup, atomically swaps the previous folders back with rollback, restores the saved manifest record, removes the rebuilt archive, refreshes stale configurations, consumes the backup, and restarts PosterBoard. Rebuild replaces any earlier restore point for that wallpaper, so Restore always reverses the latest rebuild. Removing a wallpaper deletes its backup, and Remove All Installed clears every backup. Installed rows show a **Rebuilt** badge when a rebuild has been applied since install or the last restore. Installed rows are informational and not selectable. The `…` menu has Refresh, Show Other Descriptors, Diagnostics, Auto Report (`<status>`)…, Send Logs to Dev…, Remove All Installed, Refresh Collections, and Respring. Community installs show byte progress while downloading.

## Manifest migration (schema 18)

Older 1.4.x installs are repaired automatically on the next request:

- **Schema 4** — re-keys schema 1–3 packs.
- **Schema 5** — adapts schema 4 packs to the device's logical screen class.
- **Schema 6** — moves Collections-shaped descriptors (such as `descriptor/VideoCAML` looping wallpapers) out of Photos into Collections.
- **Schema 7** — normalizes every managed Collections descriptor for iOS 18: string `userInfo` identifier, `versions/1`, `LayeredAnimation` with `contentVersion 2.01`, complete `index.xml`, and removal of template suggestion metadata, snapshots, and foreign-device supplements.
- **Schema 8** — marks the retired descriptor-repair stage complete.
- **Schema 9** — adds the Collections contents marker `com.apple.posterkit.provider.contents.galleryOptions` to every managed descriptor version folder.
- **Schema 10** — re-runs normalization and rewrites any galleryOptions archive that lacks a real display-name object.
- **Schema 11–16** — retired legacy backporter stages. Schema 16's stale-configuration refresh is retained: a selected configuration copy whose descriptor identifier no longer exists after remove/reinstall or descriptor re-keying is matched by display name and bundle set, updated atomically, and repointed to the current descriptor identifier. It also runs after install and on Refresh Collections.
- **Schema 17** — retired: marked the manifest current after the manual backporter was removed.
- **Schema 18** — drops stale `backportedAt` timestamps from manifest records. `TMCaml.c` is now read-only: it parses, classifies and structurally validates CAML for probe and lab tooling without rewriting any file.

Any migration failure leaves the manifest schema at the last completed stage so the next request retries.

## Preflight

The Community install flow downloads the pack, then calls the daemon's `probe` op before touching PosterBoard. Probe unpacks the archive into a temporary staging directory, reports descriptors, bundles, CAML families, missing assets, glass/sepia/parallax planes, and warnings, and fails closed on malformed CAML or empty archives. Probe and lab tooling classify CAML read-only (`classic`, `parameterized-ca`, `liquid-glass`). The app aborts the install on blockers and carries preflight warnings into the install result.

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
- Stored original archives (for Rebuild): `/var/mobile/Library/TendiesManager/archives/<recordID>.tendies`
- Rebuilt archives (repacked from recomposed descriptors): `/var/mobile/Library/TendiesManager/archives/<recordID>-rebuilt.tendies`
- Rebuild restore points (for Restore): `/var/mobile/Library/TendiesManager/backups/<recordID>/` — `entries/<n>/`, `record.json` (pre-rebuild manifest record), and `entries.json` (extension/folder to backup entry map)
- Daemon log: `/var/jb/var/log/tendiesd.log`
- Socket: `/var/jb/var/run/tendiesd.sock`
- App report state: `NSUserDefaults` keys `TMReportLastURL`, `TMReportLastIssueURL`, `TMReportLastDate`, `TMReportLastReason`, `TMReportLastStatus`, `TMReportLastError`

## Build from source

Requires clang with `ld64.lld`, `dpkg-deb`, an iPhoneOS SDK, and `ldid`.

```bash
./scripts/build.sh            # -> build/pkg/com.killywilly.tendiesmanager_<version>_iphoneos-arm64.deb
./scripts/build-clearicons.sh # -> build/pkg/com.killywilly.clearicons_<version>_iphoneos-arm64.deb
./scripts/mkrepo.sh           # -> docs/Packages, Packages.gz, Packages.xz, Release, docs/debs/
```

Toolchain expectations: `.toolchain/iPhoneOS16.5.sdk`, `.toolchain/ldid`, and `.toolchain/ld64.lld` (override with `IOS_SDK`, `LDID`, `LD64_LLD`). The bundled `ld64.lld` is LLVM 23.1.7 with arm64e authenticated-pointer chained-fixup support backported; stock LLVM 23 `ld64.lld` rejects `ARM64_RELOC_AUTHENTICATED_POINTER` and crashes on ICF auth relocs. `ClearIcons` ships a universal arm64 + real arm64e dylib (SpringBoard on A12+ is arm64e). `tendiesd` links `libsqlite3` from the SDK for the diagnostic snapshot.

## Repo layout

```
Sources/daemon/     tendiesd: TMStore (logic), TMServer (socket), TMZip (miniz), TMUtil
Sources/app/        UIKit app: AppDelegate, TMWallpapersViewController, TMClient, TMDiagnosticsReporter
Sources/clearicons/ ClearIcons.mm (SpringBoard SBIconImageView hook), ClearIcons.plist
Resources/          Info.plist + generated app icons
packaging/          control, postinst, prerm, launchd plist, entitlements
packaging/clearicons/ control, postinst, postrm for the tweak
scripts/            build.sh, build-clearicons.sh, mkrepo.sh, gen_icon.py
docs/             GitHub Pages Sileo repo (Packages*, Release, debs/, index.html)
```
