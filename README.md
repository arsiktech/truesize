# Truesize

A native macOS disk map that shows **what deleting something would actually free**, not just how big it looks.

Every block in the map is a folder or file. Its area is the space you would get back after emptying the Trash. Click a folder to zoom in. Select anything to see its three sizes, then **Reveal in Finder** or **Move to Trash**.

## Why the numbers differ from Finder

APFS makes "size" ambiguous. Truesize reads the raw metadata the kernel keeps for every file (`getattrlistbulk(2)`) and shows three figures:

| Figure | Source | What it means |
|---|---|---|
| Finder shows | `ATTR_FILE_TOTALSIZE` | File length. Sparse disk images and cloud-only files look huge here. |
| On disk | `ATTR_FILE_ALLOCSIZE` | Blocks allocated, like `du`. APFS clones are counted once per copy. |
| You'd get back | `ATTR_CMNEXT_PRIVATESIZE` + clone/link attribution | Blocks no other file uses. |

The folder-level figure adds the shared blocks of clone families (`ATTR_CMNEXT_CLONEID` + `ATTR_CMNEXT_CLONE_REFCNT`) and hard-link sets whose every member is inside that folder. Partial clones (a clone that was later edited) share blocks with files APFS does not name. For those, Truesize shows a range ("at least X, up to Y") instead of guessing.

The capacity bar adds up to the volume's own used space (`ATTR_VOL_SPACEUSED`). The unexplained remainder is shown as its own block, "Not in any folder".

## Opening

The app keeps the last scan of each disk or folder (about 25 MB for 2.8 million items, LZFSE-compressed). When you open the app, the last map appears in about a second. A fresh scan runs behind it, then replaces it without losing your place. Your open folder and selection are kept by path.

## Safety

- Move to Trash only. Nothing is deleted permanently.
- Before trashing, the app checks `lsof` for apps holding files inside. It blocks the action if any do.
- iCloud Drive, Photos libraries, Syncthing folders and cloud storage are marked as synced, with a warning that deletion spreads to other devices.
- You can trash apps and app data, with a warning about what that means. System folders and the top-level home and Library folders can't be trashed, though their contents can. Mail, Messages and Photos storage must be cleaned inside those apps.
- If an app has files open inside the item, the sheet names it and switches to a red button. It doesn't block you, as in Finder.
- After you empty the Trash, the app measures the real free-space change and shows it next to the prediction.

## Build and run

```sh
scripts/build-app.sh          # builds dist/Truesize.app (release, ad-hoc signed)
open dist/Truesize.app
```

For a complete map, grant **Full Disk Access** in System Settings › Privacy & Security, then rescan. Without it, Mail, Messages and some app folders are counted as "Not in any folder". Rebuilding changes the ad-hoc signature, so macOS may ask for the grant again.

Requires macOS 15 or later. Built with Swift 6.4 and SwiftPM, no dependencies.

## Verify

```sh
swift test                         # fixture tests: clones, sparse, hard links, partial clones, stat parity, treemap, history
scripts/verify-reclaim.sh          # predicted vs measured free space after deleting test files (scratch dir only)
.build/release/truesize-cli scan /System/Volumes/Data/Users/$USER/Library   # compare "disk" with: du -skx <same path>
open -n dist/Truesize.app --args --scan ~/Library/Developer --tour /tmp/truesize-tour --appearance dark
```

`--tour` steps through the main states and renders each window to PNG off-screen. Use it to check the UI without taking over the desktop.

## Layout

- `Sources/TruesizeCore`: scanner (`BulkReader`, `Scanner`), tree, classification, treemap layout, volume figures, SQLite scan history.
- `Sources/Truesize`: SwiftUI app (map canvas, inspector, sidebar, trash sheet, UI tour).
- `Sources/truesize-cli`: the same scanner for benchmarks and verification (`probe`, `scan`, `measure`).
- `Tests/TruesizeCoreTests`: fixture tests built from real clones, sparse files and hard links.
