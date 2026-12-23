# Cloud Only

SwiftUI menu bar app that evicts local copies of iCloud Drive files. Repo:
https://github.com/ANcpLua/cloud-only. Installs to `~/Applications` via `install.sh`.
Tests: `run-tests.sh` (swift-testing against a scripted `FakeCloud`; no Xcode on this Mac,
Command Line Tools only).

## Architecture (v2.1.0, functional style, mandated by the owner)

- `Cloud.swift` is the single effect boundary (evict, brctl, resource values, stat, package
  lookup, settle, fileproviderd queue reading, directory-level brctl, subdirectory listing,
  Finder window closing) and the only place a thrown error becomes a value
  (`EvictionReply`). `Tool.run` runs a command line tool with a deadline and can stop it at
  the first useful stdout line.
- `Sweep.swift` holds two pure pipelines over an injected `Cloud`: `Sweep` (plan plain vs
  package members -> ask -> confirm by observed st_blocks drop, brctl stragglers) and
  `QueueCancel` (read bird's queue -> close Finder windows on the Drive -> `brctl evict` the
  root and every top-level non-package folder -> read again -> verdict from the two readings).
- `CloudDriveEngine` = FSEvents + persisted index (injected `IndexStore`) + queue + the
  watchdog: a landing (a path that occupied nothing and now does) or a non-empty queue
  reading schedules one `.watchdog` pass after a debounce of 30 s, capped at 60 s after the
  first trigger; so do copies that the saved index or a census lists. A poll every minute
  re-reads the queue, retries held `.uploading`/`.notUploaded` items once they finish, and
  reclaims orphaned `ClonedFiles` when idle. Events are the fast path; with the watchdog on, a
  census every 10 minutes finds what no event reported (v2.5.7). A cold launch starts with one, a
  launch from the saved index runs its first a minute later. A renamed folder is one
  event for the folder and none for its files, so the engine rescans it (v2.5.5). Triggers: `.automatic` census only, `.manual` and
  `.headless` removal then queue, `.cancelQueue` queue only, `.watchdog` removal then queue
  with no button. The watchdog switch is the `autoClearEnabled` default.
- `VideoDedupe.swift` implements perceptual bottom-layer video deduplication: decodes 12
  fractional frames via native `AVFoundation` (with `ffmpeg`/`ffprobe`
  fallback for non-Apple containers), computes dual 64-bit hashes (full-frame horizontal dHash
  plus 60% center-crop vertical dHash with black-frame variance masking) and 3-frame Laplacian
  sharpness, ranks quality strictly (resolution > frame rate > visual sharpness > smaller file
  at equal quality > cleaner filename), moves worse copies to macOS Trash (`NSFileManager.trashItem`),
  and persists fingerprints in `~/Library/Application Support/CloudOnly/video-fingerprints.json`
  so future renamed or lower-quality copies are caught even after iCloud offloads the winner
  (using `lstat` only, never triggering iCloud downloads). Exposed via `--dedupe`, the menu bar
  folder picker, and automatic pre-upload dedupe (`autoDedupeEnabled`).
- No scattered validation, no try/catch padding. Delete dead paths instead of keeping them.
  Fix stale tests and comments instead of preserving them.

## Load-bearing constraint

Never census the Drive with Foundation `URLResourceValues` and ubiquitous keys. Every lookup
is an XPC round trip to `fileproviderd`; at 30k items the walk takes 25 minutes and pins the
daemon at 218 %. Use plain `stat`: `st_blocks * 512 > 0` means materialized, `== 0` means
dataless placeholder (38 to 62 ms for 30k entries). Sparse files are the only zero-block
non-empty shape and occupy no disk either, so the predicate never points at real bytes.
Touch FileProvider only inside the eviction path, only for indexed files.

Never `readdir` a cloud-only folder (`SF_DATALESS` in `st_flags`): it blocks until
fileproviderd has fetched the listing from iCloud, and the folder holds nothing local. Measured
2026-12-23 on 27.3: with 3,699 such folders in the Drive the scan held the engine queue for over
20 minutes, so the watchdog removed nothing and 7.8 GB stayed; v2.5.2 skips them and had it down
to 0.13 GB 90 s after launch. Since v2.5.3 the check covers the folder a scan starts at and the
video collector too. Since v2.5.7 the process also sets
`IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES` to `IOPOL_MATERIALIZE_DATALESS_FILES_OFF`, so
opening or listing something cloud-only fails with `EDEADLK` instead of blocking; `stat` and
`lstat` still work. Tools the app starts itself (`brctl`, `ffmpeg`) inherit that; `bird`,
`fileproviderd` and Finder do not.

## Facts already paid for

- `du` reports logical size for dataless files (603 GB for a Drive occupying 0.6 MB). Always
  measure `st_blocks * 512`.
- Ubiquitous resource values lie: `ubiquitousItemIsUploaded` returns false for fully synced
  files while `brctl evict <file>` frees them instantly. Do not pre-gate on
  isUploaded/isUploading. Attempt eviction, fall back to file-level `brctl evict` (exit 0 =
  evicted), verify by observed `st_blocks` drop. Removing the old gate freed 35 GB.
- `NSFileProviderErrorNonEvictable (-2008)` covers several states. Read resource values after
  the refusal: `ubiquitousItemUploadingError` set = upload failed (`.uploadFailed`);
  `ubiquitousItemIsUploading` = still uploading; `isAliasFile` or
  `ubiquitousItemIsUploaded == true` = kept local for good (`.keptLocal`). Only then
  "waiting to upload".
- A real upload stall exists too: fresh files at bird `needs-upload` with uploading error
  NSCocoaErrorDomain 4355 while on low battery, resumed once charging. `brctl status` lists
  genuinely unclean items. Neither diagnosis is the default; test one file with `brctl evict`
  and check `st_blocks` first.
- Package members (`project.pbxproj` inside `.xcodeproj`): the API throws NSCocoaErrorDomain 4,
  `brctl evict <member>` crashes (exit 134), `brctl evict <package>` frees nothing. The engine
  groups members by enclosing package, evicts the package once via the API, never brctl, and
  reports `.packageMember`. Never use directory-level `brctl evict` on a
  package.
- Moving cloud-only files out of iCloud Drive forces a full download first, then a
  deletion-sync per file.
- bird fills free space on its own with Optimize Mac Storage on ("speculative content
  policy", `fileproviderctl dump` shows `refresh speculative policy: yes`). Apple documents
  it, there is no switch. On Tahoe 26.4+ Finder merely showing a folder queues its cloud-only
  contents. Measured 2026-09-05 on 26.6.2: a 30 GB queue re-formed within 20 minutes of being
  cleared, and the Mac was on battery, where bird transfers in bursts with minutes of idle.
- Switching iCloud Drive off and on makes fileproviderd build a new database (`Creation reason:
  domainCreation` in the dump) and fill the Mac again. Measured 2026-12-23 on 27.3: within 6
  minutes of switching it on, 86 files (11.3 GB) landed, all 86 marked `speculativeFullfiled`,
  and 100 more (20 GB) waited as `speculative set`. The `download progress:` line does not show
  that set, so the app reads the queue as empty, and `brctl evict` on one waiting file left it
  in the set. The app can only remove what has landed.
- Finder's "Downloading N items (X of Y)" is `fileproviderctl dump` line ~105,
  `download progress: ... Completed: X of Y`; with nothing queued the line has no Completed
  fragment. X counts only the staging bytes of the file in flight, so it hovers near 100 MB
  while gigabytes land. Pass `-l com.apple.CloudDocs.iCloudDriveFileProvider` (~3.4 MB,
  <1 s) instead of an unbounded `dump` (90+ MB, 24 s), and close the pipe on early stop.
- Per-file `brctl evict` on queued placeholders, `killall Finder`, `killall fileproviderd`
  and `killall bird` do not touch the queue; the intent is persisted and reloads. `brctl
  evict` on the Drive root halved it, the same on every top-level folder cleared it. Closing
  Finder windows on the Drive first, or Tahoe re-queues the folder.
- Foundation's `resolvingSymlinksInPath` turns `/private/var` back into `/var`; FSEvents
  reports `/private/var`. The engine root goes through `realpath(3)` (`DriveScanner.realPath`)
  so temp-directory tests see their events. Unresolved, the watchdog tests hang forever.
- `ByteCountFormatter` follows the locale (this Mac prints "8,5 GB"). Tests build expected
  strings through `ByteText.string`, never literals with a decimal point.
- Full Disk Access is bound to the app's code requirement. With the ad hoc signature that was
  the build's hash, so each install lost it, and switching the old entry off and on in System
  Settings did not renew it (`tccd` kept logging "Failed to match existing code requirement",
  2026-12-23). `install.sh` signs with a self-signed certificate it creates once in
  `~/Library/Application Support/CloudOnly/signing`; deleting that folder costs the
  grant at the next install.
- The iCloud account plist `AccountID` keeps the Apple ID address from sign-in time; an Apple
  ID rename does not rewrite it. Expected, not a fault.

## Conventions

Public text: no em dashes, no emojis, claims verified before they are written down.
