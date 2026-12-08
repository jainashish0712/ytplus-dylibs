# GEMINI.md: Handover. Publish `ytplus-dylibs` and get two dylibs from GitHub Actions

> **Purpose:** Gemini picks up from a Claude Code session. All code is written and partly tested.
> Your job: turn the `ytplus-dylibs/` folder from `C:\devroot\ig\combined-changes-2.zip` into a new
> **public** GitHub repo named **`ytplus-dylibs`**, push it, and confirm the Actions run produces
> **two separate dylibs**: `YTAnimBoost.dylib` and `YTLite.dylib`.

- **Repo to create:** `ytplus-dylibs`, **public**, under the logged-in `gh` account.
- **Source:** `C:\devroot\ig\combined-changes-2.zip`, folder `ytplus-dylibs/` (the zip has one folder per repo, named after the repo). It holds the entire YouTube Plus (YTLite) source tree plus the new files, and it's already laid out as the repo root.
- **Working folder to create:** `C:\devroot\ig\ytplus-dylibs`
- **Last updated:** 2026-12-07

---

## 0. Must-honor constraints
1. **Only push the contents of the zip's `ytplus-dylibs/` folder.** Don't push the rest of `combined-changes-2.zip`. Every other folder in it (one per repo, e.g. `taurusspottweak/`, `InstagramDash1440p/`) and its top-level `README.md` belong to other repos.
2. **Never push paid binaries.** The folder contains none, and its `.gitignore` also blocks `*.deb`, `YTLite.dylib` and this `GEMINI.md`. Check with `git status` before committing.
3. **Don't touch `C:\devroot\ig\YTLite`.** It's the user's clone of `dayanch96/YTLite`; leave it as it is.
4. **Don't edit `YTAnimBoost/` or the workflow before the first CI run.** The first run is the first real compile. If it fails, fix only the reported root cause.
5. Report outcomes truthfully. If a step fails, say so and quote the error.
6. **Never undo a fix made on GitHub.** Before every commit, run `git status --short` and compare it with the files that round's section lists. Any other modified or deleted file means the repo has a change the zip doesn't (for example, a fix committed on GitHub). Restore it with `git checkout -- <path>`, don't commit it, and tell the user which file it was. (Round 12's push reverted the CoreGraphics fix this way; see §19.)

---

## 1. What is in the zip's `ytplus-dylibs/` folder

That's the entire YTLite source (Makefile, `.x` and `.h` files, `Utils/`, `layout/`, `Resources/`, `FAQs/`, README, upstream workflows), plus:

| Path | Status | What it is |
|---|---|---|
| `YTAnimBoost/YTAnimBoost.m` | new | Tweak: `window.layer.speed` (faster animations) + an 80–120Hz `preferredFrameRateRange` on each `CAAnimation`. Plain ObjC runtime, so no Substrate dependency. |
| `YTAnimBoost/build.sh` | new | Compiles on macOS with `xcrun clang`. Validates speed (0.25–10), ad-hoc signs, and fails if the result links Substrate or ElleKit. |
| `.github/workflows/build-dylibs.yml` | new | **The workflow.** Runs on push to `main` and by hand. |
| `.github/workflows/main.yml` | modified | One line: adds `CADisableMinimumFrameDurationOnPhone = True` to the IPA Info.plist, which iOS requires before it allows more than 60Hz. |
| `.gitignore` | modified | Blocks `*.deb`, `YTLite.dylib`, extraction folders and `GEMINI.md`. |
| `GEMINI.md` | new | This handover. It's gitignored, so it isn't pushed. |

`build-dylibs.yml` uses one `macos-latest` job. It:
1. Builds `YTAnimBoost.dylib`.
2. Downloads `https://github.com/dayanch96/YTLite/releases/download/v6.0/com.dvntm.ytlite_6.0_iphoneos-arm64.deb` and extracts `YTLite.dylib` plus `YTLite.bundle.zip`, in memory with Python's standard library.
3. Uploads **two artifacts**:
   - `YTAnimBoost-2.0x`, containing `YTAnimBoost.dylib`
   - `YTLite-6.0`, containing `YTLite.dylib` and `YTLite.bundle.zip`
4. Creates a **draft** release `dylibs-<run#>` with all three files. Drafts are visible only to the owner.

The upstream workflows `main.yml` and `cyan_ts.yml` only run when started by hand, so they won't run on push.

---

## 2. Steps (PowerShell)

```powershell
# 0. Extract ONLY the zip's ytplus-dylibs folder; it becomes a fresh C:\devroot\ig\ytplus-dylibs
#    (if that folder already exists, the repo was created before: use the §14 steps instead)
cd C:\devroot\ig
if (Test-Path ytplus-dylibs) { throw "C:\devroot\ig\ytplus-dylibs already exists - stop and ask the user" }
tar -xf combined-changes-2.zip ytplus-dylibs
cd ytplus-dylibs

# 1. Check gh and create the repo (no push yet), then allow Actions to write releases
gh auth status                                   # must show a logged-in account with 'repo' scope
$login = gh api user --jq .login
git init -b main
gh repo create ytplus-dylibs --public --source . --remote origin --description "YTAnimBoost (faster animations + 120Hz) and YouTube Plus dylibs built by GitHub Actions"
gh api -X PUT "repos/$login/ytplus-dylibs/actions/permissions/workflow" -f default_workflow_permissions=write

# 2. Stage and check: about 59 files; NO .deb, NO YTLite.dylib, NO GEMINI.md
git add .
git status --short
#   If any .deb, YTLite.dylib or GEMINI.md is listed, STOP and fix .gitignore.

# 3. Commit and push. The push starts the "Build dylibs" workflow.
git commit -m "YouTube Plus source + YTAnimBoost + dylib build workflow"
git push -u origin main
```

## 3. Get the dylibs

```powershell
gh run list -R "$login/ytplus-dylibs" --workflow build-dylibs.yml --limit 1
gh run watch <RUN_ID> -R "$login/ytplus-dylibs" --exit-status
gh run download <RUN_ID> -R "$login/ytplus-dylibs" -D C:\devroot\ig\ytplus-dylibs-out
gh release list -R "$login/ytplus-dylibs"        # draft "Dylibs #1: YTAnimBoost 2.0x + YTLite 6.0"
```

**Expected result:**
```
C:\devroot\ig\ytplus-dylibs-out\YTAnimBoost-2.0x\YTAnimBoost.dylib
C:\devroot\ig\ytplus-dylibs-out\YTLite-6.0\YTLite.dylib          (39,144,352 bytes for 6.0)
C:\devroot\ig\ytplus-dylibs-out\YTLite-6.0\YTLite.bundle.zip     (18 files)
```

**Other speeds or versions:** on the Actions tab, open **Build dylibs**, click **Run workflow**, and set `speed` and `ytlite_version`. Or from the CLI:
`gh workflow run build-dylibs.yml -R "$login/ytplus-dylibs" -f speed=1.5 -f ytlite_version=6.0`

---

## 4. Verification posture

**Proven locally (Windows, before handover):**
- The workflow's Python extraction code (taken from the YAML), run on the real 6.0 `.deb`, produced a `YTLite.dylib` **byte-identical** to the user's local one and a bundle zip with 18 files including `Info.plist`. A non-`.deb` input fails with `::error::not a .deb`.
- The `build.sh` speed check rejects `abc`, `50`, `0.2`, an empty value and `1.5.5`, and accepts `2.0`, `2`, `0.25` and `10`.
- All workflow YAML parses. `build.sh` passes `bash -n`. The `.sh` and `.yml` files use LF line endings.
- The folder holds 60 files (8.8 MB), with no `.deb` and no `YTLite.dylib`.

**NOT yet proven (the first CI run proves it):**
- **`YTAnimBoost.m` has never been compiled**, because there was no Xcode on the Windows machine. If it fails, the compiler error in the "Build YTAnimBoost.dylib" step is the thing to fix.
- That `softprops/action-gh-release` (pinned to the same SHA upstream uses) behaves the same on a macOS runner.
- Behaviour on a device: speed, 120Hz, and whether video playback stays at normal speed.

## 5. If something fails
| Symptom | Likely cause or fix |
|---|---|
| "Create draft release" fails with 403 | Workflow permissions are still read-only. Re-run the `gh api -X PUT ... default_workflow_permissions=write` command from step 1, then `gh run rerun <RUN_ID>`. |
| `gh repo create` says the name already exists | Stop and ask the user. Don't push to a repo you didn't create. |
| `download failed: ...` | That `ytlite_version` has no `_iphoneos-arm64.deb` asset. Check `gh release view v<ver> -R dayanch96/YTLite`. |
| `unsupported compression: data.tar.zst` | A future YouTube Plus .deb switched to zstd. Install zstd on the runner (`brew install zstd`), decompress `data.tar.zst` before the tarfile step, and keep the in-memory approach. |
| Compiler error in `YTAnimBoost.m` | Fix only the reported error. Don't restructure the tweak. |
| No run appears after the push | Check that Actions is enabled in the repo settings and that the push went to the **`main`** branch. |

## 6. How the user will use the outputs
- **`YTLite.dylib`** links `@rpath/CydiaSubstrate.framework`, so the injector must supply Substrate or ElleKit (cyan and Feather do).
- **`YTLite.bundle`** (unzipped) must be placed in the app's root folder. The open-source loader looks for `[NSBundle mainBundle] pathForResource:@"YTLite" ofType:@"bundle"`. That's from the 3.0.1 source; it is assumed to be unchanged in 6.0, not verified. YouTube Plus 6.0 still needs its subscription.
- **`YTAnimBoost.dylib`** needs nothing extra.
- **For 120Hz,** the IPA's Info.plist must contain `CADisableMinimumFrameDurationOnPhone = YES`. Without it the faster animations still work, but iOS keeps the screen at 60Hz. At launch the tweak logs `[YTAnimBoost] speed=... maxFPS=... CADisableMinimumFrameDurationOnPhone=...` to the console.
- **Public repo:** anyone signed in to GitHub can download artifacts from a public repo. `YTLite.dylib` is already publicly downloadable from dayanch96's releases, but this makes another copy. The release itself is a draft and stays private.

---

## 7. Round 2 (2026-12-01): device test showed NO speed-up, so this round ships a diagnostic build
The user injected `YTAnimBoost.dylib` and saw no change in animation speed. The cause is unknown: the dylib may not be loading, YouTube may reset the window speed, or YouTube may drive its animations with display links that `layer.speed` doesn't touch. This round only adds measurement; **the tweak's behaviour is unchanged**.

Changed files (copy them over the existing `ytplus-dylibs` checkout and push to `main`; nothing else changes):
- `YTAnimBoost/YTAnimBoost.m`: adds a `#if YTAB_DIAG` on-screen panel. It shows each window's layer.speed, a 1.0s self-test animation's real duration, CA animation counts by calling binary, display links by calling binary, and the maxFPS / plist key / Low Power state. The normal build compiles none of it.
- `YTAnimBoost/build.sh`: honours `EXTRA_CFLAGS`.
- `.github/workflows/build-dylibs.yml`: also builds `YTAnimBoost-diag.dylib`. It's added to the `YTAnimBoost-<speed>x` artifact and to the draft release.

```powershell
# from inside the ytplus-dylibs checkout (NOT C:\devroot\ig\YTLite)
# (history: this round is superseded; to bring the checkout up to date use the §14 steps)
tar -xf C:\devroot\ig\combined-changes-2.zip ytplus-dylibs/YTAnimBoost ytplus-dylibs/.github/workflows/build-dylibs.yml
Copy-Item -Recurse -Force ytplus-dylibs\* .   ; Copy-Item -Recurse -Force ytplus-dylibs\.github .
Remove-Item -Recurse -Force ytplus-dylibs
git add -A
git status --short     # expect: M YTAnimBoost/YTAnimBoost.m, M YTAnimBoost/build.sh, M .github/workflows/build-dylibs.yml, A YTAnimBoost/check-dylib.py
git commit -m "YTAnimBoost: diagnostic build + LiveContainer load check" ; git push
```
This is the first compile of the diag code. If it fails, fix only the reported error.
The user injects **`YTAnimBoost-diag.dylib` instead of** `YTAnimBoost.dylib` (never both) and sends screenshots of the panel.

## 8. LiveContainer (the user's actual setup: iPhone, no Mac, latest YouTube inside LiveContainer)
- **CI gate:** the step "Check both dylibs can load in LiveContainer" runs `YTAnimBoost/check-dylib.py`. It fails the run unless every dylib has a plain arm64 slice, is MH_DYLIB, and depends only on `/usr/lib/`, `/System/Library/` or `@rpath/CydiaSubstrate.framework/CydiaSubstrate`. LiveContainer's TweakLoader dlopens that last one from its own Frameworks folder before any tweak loads. Tested locally: the real YTLite 6.0 passes; a jailbreak dependency path, an arm64e-only slice and a non-Mach-O file all fail.
- **User setup in LiveContainer**, per LiveContainer's docs at livecontainer.github.io/docs/guides/tweaks:
  1. In the Tweaks tab, create a folder (e.g. `YTPlus`) and put `YTLite.dylib` plus **one** of `YTAnimBoost.dylib` / `YTAnimBoost-diag.dylib` in it.
  2. In YouTube's app settings in LiveContainer, set **Tweak Folder** to that folder. Leave "Don't Inject TweakLoader" and "Don't Load TweakLoader" off.
  3. LiveContainer signs the tweaks before launch automatically; the `Sign` button in the Tweaks tab forces it.
  4. **`YTLite.bundle` does not go in the tweak folder.** TweakLoader only loads `.dylib`/`.framework` files. YTLite finds its bundle with `[NSBundle mainBundle] pathForResource:@"YTLite" ofType:@"bundle"`, and under LiveContainer mainBundle is the guest YouTube.app. So unzip `YTLite.bundle.zip` and put the `YTLite.bundle` folder **inside LiveContainer's `Applications/<YouTube>.app/` folder**. The 6.0 binary contains the `YTLite`, `mainBundle`, `pathForResource:ofType:` and `bundleWithPath:` strings, which matches the 3.0.1 lookup; that it is the same code is inferred, not proven.
  5. If a dylib fails to load, LiveContainer shows a **"Failed to load tweaks"** alert with the dlopen error. If no alert appears, the dylibs loaded.
- **Diag panel line `loaded:`** shows whether TweakLoader, CydiaSubstrate and YTLite.dylib are in the process, and whether `YTLite.bundle` is found in the app. **`plistKey app=… host(…)=…`** shows the 120Hz Info.plist key in YouTube's plist and in LiveContainer's own (the real process). Which one Core Animation reads under LiveContainer is unverified.
- **Update, same day: the user confirmed both tweaks load in LiveContainer.** The Tweak Folder hadn't been set. Next open question: is 120Hz actually active? The diag panel now has a **`120Hz probe`** line: every 10s it runs a 1s CADisplayLink asking for 80–120Hz and shows the measured rate (≈120 = this process may render at 120Hz, ≈60 = capped). That probe is also counted under "display links started by" as YTAnimBoost-diag.dylib.
- **Diag perf:** the caller-image lookup (`dladdr`) is now cached per call site, so the diag build doesn't add main-thread lag while the user compares touch latency with and without the tweak.

## 9. Round 3 (2026-12-01): no ads, 1440p default, touch-delay analysis
The user wants three things: no ads, a default quality of 1440p (or the closest available) with a small picker, and an analysis of YouTube's own touch delay followed by a fix. **Same three files as §7 change again** (`YTAnimBoost/YTAnimBoost.m`, `YTAnimBoost/check-dylib.py` unchanged, `.github/workflows/build-dylibs.yml`). Copy them and push the same way.
- **New CI job `upstream` (ubuntu):** builds PoomSmart's MIT-licensed **YouTube-X** (ad blocking, commit 9a8e60a, 2026-10-23) and **YouChooseQuality** (default quality + a picker in YouTube Settings, commit 700ed1c, 2026-10-06), **unmodified**, with the exact Theos/toolchain/SDK setup from `.github/actions/build-tweaks` and the YouTubeHeader/PSHeader commits pinned. It uses `THEOS_PACKAGE_SCHEME=rootless`, so the dylibs link `@rpath/CydiaSubstrate`, which LiveContainer provides; check-dylib.py enforces this. Artifact: `NoAds-DefaultQuality` (`YouTubeX.dylib`, `YouChooseQuality.dylib`, `YouChooseQuality.bundle.zip`).
- **New job `release`:** creates one draft release with every file, using `gh`. softprops was removed, since two jobs can't safely share one draft.
- **YTAnimBoost normal build:** registers fallback values for YouChooseQuality's preferences (enabled, `144060` = 1440p60 for all 5 scenarios). The user's own picks in YouChooseQuality's settings override them.
- **Diag build adds:**
  - whether YouTubeX and YouChooseQuality are loaded
  - whether their YouTube target classes exist in this YouTube version
  - the formats offered for the current video
  - per-touch timings: down→first reaction, up→first reaction, up→action, and which recognizer or control fired
  - the worst up→action time
  - views whose taps wait for a double tap
  - a **tap-the-panel experiment** that sets `delaysContentTouches = NO` on every scroll view; relaunching turns it off
  - The panel is now at the bottom, above the tab bar.
- **Not proven yet:** that the upstream job builds against the pinned header commit (the headers are newer than the tweaks), and that 1440p is offered at all to a sideloaded YouTube. YTUHD's README says sideloaded apps often lose the private entitlements needed for hardware VP9 decode, and YouTube's software VP9 decoder was removed in 20.47.3. The panel's `formats offered` line will show it.
- **User setup:** put `YouTubeX.dylib` and `YouChooseQuality.dylib` in the same LiveContainer tweak folder. Unzip `YouChooseQuality.bundle.zip` into LiveContainer's `Applications/YouTube.app/`, next to `YTLite.bundle`; it provides the settings labels. If YouTube Plus stays installed, leave its own "Playback quality" settings at Default so the two don't fight.

## 10. Round 4 (2026-12-01): touch-delay fix shipped directly, at the user's request ("delay is <500ms, fix it")
`YTAnimBoost/YTAnimBoost.m` only. The **normal build** now removes the two standard iOS waits:
1. `UIScrollView.delaysContentTouches` is forced to NO through the setter hook plus `didMoveToWindow`. It removes the ~150ms hold before cells and buttons in feeds react; dragging still cancels the touch.
2. On every tap recognizer with `numberOfTapsRequired >= 2`, UIKit's private `maximumIntervalBetweenSuccessiveTaps` is lowered to `DOUBLE_TAP_WINDOW` (0.2s), guarded by `respondsToSelector`, and only ever lowered. Single taps that wait on a double tap fire sooner. Double taps (e.g. seek) still work if the second tap comes within 0.2s.
The diag panel's touch-delay experiment and the panel tap were removed. The panel ignores touches again and shows `touch fixes: … on N recognizers`. If N is 0, the private property isn't present on this iOS version.
Not proven: the private property name on the user's iOS version (the panel's N shows it), and whether YouTube's remaining delay has another cause (the panel's `LAST TOUCH` / `worst up->action` lines show it).

## 11. Round 5 (2026-12-01): built-in ad blocker + miniplayer single tap
- **New `YTAnimBoost/YTNoAds.m`**, compiled into YTAnimBoost.dylib; `build.sh` compiles both `.m` files. It is a plain-runtime port (no Substrate) of PoomSmart/YouTube-X @9a8e60a (MIT): every ad hook, covering video ads, feed/search/watch-next sections, YTArraySectionViewModel entries, external ad slots, Shorts ads, the product list and product overlay. It also adds the older YouTube-X hooks YouTube Plus 3.0.1 carries: the ads context decorators, isMonetized, the YTSectionListViewController promoted sections, and the elementData ad-logging check (no description scan). It removes ads from the data, so no placeholder cells remain. 30 hooks; missing targets are skipped, and the diag panel's `ads:` line lists them with blocked counts. It doesn't port YouTube-X's non-ad hooks (background playback, upgrade dialog). It does keep YouTube-X's `post_shelf` rule, which hides all community-post shelves.
- **Miniplayer:** at touch-down, double-tap recognizers on views narrower than 60% of the window are set to Failed, so the single tap (expand) fires on finger-up. "Double-tap" means `numberOfTapsRequired >= 2`, or a waited-on recognizer whose class name contains "DoubleTap". Pan and long-press are untouched. Panel: `miniplayer double-taps skipped N`.
- Not proven: compile, the hooks against the user's YouTube version (panel `ads: … missing …`), and whether YouTube's miniplayer double-tap is attached to the small player view (if `skipped` stays 0, it isn't).

## 12. Round 6 (2026-12-01): everything in one pass, with crash-safe fallbacks (user: no more roundtrips)
`YTAnimBoost/YTNoAds.m` was rewritten and `YTAnimBoost/YTAnimBoost.m` hardened. Nothing else changed.
- **Ads, 4 layers (40 hooks):** (1) request/response: no ad context or signals, empty ad lists; (2) data: feed, search, watch-next, entries, ad slots, Shorts; (3) element: an ad element builds nothing, as in YouTube Plus 3.0.1; (4) layout: `ASCollectionView sizeForElement:` returns CGSizeZero for a node with an exact ad marker, as in YouTube Plus 3.0.1's statement_banner handling. Also added: paid-promotion cards (`setPaidContentWithPlayerData:`, `player_overlay_paid_content`) and NoYTPremium promo/upsell pop-ups. Most of these selectors also appear in the YouTube Plus 6.0 binary. The `sizeForElement:` / `isValidSlotType:` / `displaySections…` hooks don't appear there and are guarded like everything else.
- **Fallbacks:** every filter runs in `@try` and returns YouTube's unmodified data on any exception (`errors caught N` on the diag panel). The original method is always called outside the `@try`. Every class or selector is looked up by name; missing ones are skipped and listed. The elementData cache uses weak, pointer-identity keys.
- **Miniplayer:** a double-tap recognizer is failed at touch-down if its view is drawn narrower than 60% of the window. Fallback: or if the touched view is inside a "*Player*" view 80pt to 60% wide. Each state change is in `@try`.
- **Touch/120Hz fallbacks:** the private tap-interval KVC and the CAAnimation copy/hint are each in `@try`; on failure the system default is kept.
- Still unproven: compile (first CI run), and on-device behaviour.

## 13. Round 7 (2026-12-01): AnimBoost.dylib, a separate tweak for ANY app (3 separate dylibs now)
- **New `AnimBoost/AnimBoost.m` + `AnimBoost/AnimBoost.plist`**: a generic tweak, only Apple classes, no Substrate. Built in the macOS job with `SOURCES=AnimBoost/AnimBoost.m bash YTAnimBoost/build.sh`; `build.sh` now takes `SOURCES` and derives `-install_name` from the output name. It gets its own separate **artifact `AnimBoost`** and is attached to the draft release. `check-dylib.py` covers it.
  - Window `layer.speed` with a continuous clock (timeOffset): lowering the speed at runtime doesn't freeze spinners.
  - Refresh rate is **forced max (120) or forced 60, never in between**, applied to animations and to display links the app didn't configure. Display links are skipped when a game engine (Unity, Godot, Unreal, cocos2d) is loaded.
  - **Floating HUD** in the app's own key window (deliberately not a separate window, to avoid status-bar, rotation and key-window side effects):
    - a draggable, edge-snapping pill `2x · 120`
    - tap it for runtime selectors: **speed `Off | 1.25x | 1.5x | 2x | 3x | 4x`** and **`60Hz | 120Hz`**
    - a status line with a 120Hz probe, the host plist key, Low Power and whether the config was found
    - "Hide HUD" and "Reset"; a 3-finger long press restores the HUD
    - choices are saved per app in NSUserDefaults
  - Config precedence: HUD > plist `Apps[bundleID]` > plist globals > defaults. `Enabled: false` makes it do nothing in that app.
- **`YTAnimBoost.m`**: its hint is now forced `(max,max,max)` instead of 80–max (the diag probe too). Speed and 120Hz are applied only if `ANIMBOOST_CORE` is unset one run-loop turn after launch. AnimBoost sets it in its constructor, so with both in YouTube the HUD controls speed and nothing doubles. The diag panel shows `speed/120Hz owner`.
- **User setup (LiveContainer):** put `AnimBoost.dylib` (plus `AnimBoost.plist` if wanted) in an app's tweak folder, or in the root `Tweaks` folder for all apps. First targets: Spotify, Google Photos and other Google apps.
- Not proven: compile, the HUD's look and behaviour on device, and 120Hz under LiveContainer (depends on LiveContainer's own Info.plist key, which the HUD status line shows).

## 14. Round 8 (2026-12-02): separate directories + independent CI jobs. Push to the SAME branch (`main`)
**Layout** (repo root = the `ytplus-dylibs/` folder of `C:\devroot\ig\combined-changes-2.zip`):
- `AnimBoost/`: generic any-app tweak (`AnimBoost.m`, `AnimBoost.plist`)
- `YTAnimBoost/`: YouTube-only tweak (`YTAnimBoost.m`, `YTNoAds.m`)
- `tools/`: shared `build-dylib.sh <speed> <out.dylib> <sources...>` and `check-dylib.py`. These **moved** from `YTAnimBoost/build.sh` and `YTAnimBoost/check-dylib.py`, which no longer exist.

**CI** (`build-dylibs.yml`): independent jobs `animboost` (macOS), `youtube` (macOS: YTAnimBoost + diag, plus YTLite extraction) and `upstream` (Linux, optional extras). `release` runs with `!cancelled()` and attaches whatever was built, so one failure doesn't hide the others.
**Artifacts from one push:** `AnimBoost`, `YTAnimBoost-2.0x`, `YTLite-6.0`, `NoAds-DefaultQuality`, plus one draft release `dylibs-<run#>` containing them all.

**Sync the checkout** (mirror, so the two moved files are deleted in the repo too), commit, then push to `main`:
```powershell
cd C:\devroot\ig
# extract into a staging folder: the zip's folder has the same name as the checkout, never extract it over the checkout
$stage = "C:\devroot\ig\ytplus-dylibs-stage"
if (Test-Path $stage) { throw "$stage already exists - stop and ask the user" }
New-Item -ItemType Directory $stage | Out-Null
tar -xf combined-changes-2.zip -C $stage ytplus-dylibs
if (-not (Test-Path "$stage\ytplus-dylibs\YTReverb\YTReverb.m")) { throw "extract failed - stop and ask the user" }
robocopy "$stage\ytplus-dylibs" ytplus-dylibs /MIR /XD .git /NFL /NDL /NJH /NJS
if ($LASTEXITCODE -ge 8) { throw "robocopy failed: $LASTEXITCODE" }
Remove-Item -Recurse -Force $stage
cd ytplus-dylibs
git add -A
git status --short   # expect: A AnimBoost/*, A tools/*, D YTAnimBoost/build.sh, D YTAnimBoost/check-dylib.py, M ... (no .deb, no YTLite.dylib, no GEMINI.md)
git commit -m "AnimBoost (any app) + separate directories and independent CI jobs"
git push origin main
```
If `C:\devroot\ig\ytplus-dylibs` is not the checkout, clone it first (`gh repo clone <login>/ytplus-dylibs C:\devroot\ig\ytplus-dylibs`). Never run this against `C:\devroot\ig\YTLite`.

## 15. Round 9 (2026-12-01): YTReverb.dylib, reverb + pitch for YouTube (4th separate dylib)
The user asked for the Instagram reverb tweak (`C:\devroot\ig\instreverblib\InstagramReverb.m` + `InstagramReverbUI.m`) on YouTube, reusing what's possible.
- **New folder `YTReverb/`:** `YTReverb.h`, `YTReverb.m` (engine), `YTReverbUI.m` (floating 🎛️ button + panel). Apple frameworks only, no Substrate, no fishhook.
- **Reused from instreverblib:**
  - the DSP verbatim (reverb, pitch shifter, per-stream instances)
  - the AudioQueue tap and the AVPlayerItem MTAudioProcessingTap
  - the AudioUnit render-callback wrapper, which now actually processes float audio (the Instagram one only forwarded)
  - the GOT patcher, limited to images inside the app bundle
  - the panel UI: enable switch, Pitch/Reverb/Room sliders with +/- buttons, Reset
- **Dropped (Instagram-only):** FNF wrapper, Wi-Fi spoofer, 1440p/perf pills, volume bar, cache cleaner, crash logger.
- **New for YouTube:** an `AVSampleBufferAudioRenderer` path (hooks `enqueueSampleBuffer:`, `flush` and `flushFromSourceTime:completionHandler:`).
  - Each buffer is decoded to float PCM with AudioConverter (AAC, Opus or PCM), processed, and enqueued instead of the original, with the same timestamp and attachments.
  - If something fails for a format, that format passes through untouched.
- **Also new:** settings persist in NSUserDefaults (`YTReverb.*`), and the button position is remembered.
- **The panel shows a live status:** buffers per path (player renderer, AVPlayer, AudioQueue, AudioUnit, AVAudioEngine starts), the audio format, and why anything was left untouched.
- **Unverified.** Which path YouTube really uses (the renderer path is my best inference, not confirmed). It has never been compiled (there's no compiler on Windows). There may be small A/V offset if the decoder adds latency.
- **CI:** new independent job `ytreverb` (macOS) produces the artifact `YTReverb`. `release` now needs it too.
- **Push:** same §14 steps; `git status` should show `A YTReverb/*` and `M .github/workflows/build-dylibs.yml`, `M tools/build-dylib.sh`. Commit message: "YTReverb: reverb + pitch for YouTube".

## 16. Round 10 (2026-12-07): YTReverb faint background buzz fixed
The user heard a very faint background buzz with YTReverb on.
- **Cause (measured with a line-for-line Python port of the DSP):** the output soft clip inherited from the Instagram code, `x(27+x²)/(27+9x²)`, bent every sample. On loud music at default settings it added intermodulation at −39 dB in the band 10–200 Hz around the music, against −61 dB without it.
- **Fix:** it is replaced by a peak limiter that is exactly transparent below 0.98. At default settings it never engaged in tests (full-scale music, noise and drums peaked at 0.59–0.75 in the mix). NaN samples now become silence.
- **Also:** pitch history is written while pitch is at 0, so turning pitch on doesn't replay stale audio. The renderer path closes timestamp gaps under 10 ms between decoded buffers.
- **HUD:** the panel has a new line, `retimed N · limited N`. The panel is 10 pt taller.
- **Unchanged:** the reverb and the pitch shifter, still the Instagram algorithms (Round 11 changes how the pitch shifter reads its delay line).
- **Push:** same §14 steps. If Round 9 was already pushed, `git status` shows `M YTReverb/YTReverb.m` and `M YTReverb/YTReverbUI.m`. Commit message: "YTReverb: fix faint background buzz (soft clip -> transparent limiter)". If Round 9 was not pushed yet, push it as Round 9 describes; it includes this fix. If Round 10 was not pushed yet either, push Rounds 10 and 11 together (see §17).

## 17. Round 11 (2026-12-07): YTReverb background hiss fixed
The user heard a faint background hiss with YTReverb on.
- **Cause (measured with a float32 line-for-line Python port of the new C code):** the pitch shifter from the Instagram code read its delay line with linear interpolation. With pitch at −0.4 semitones, the read position's fraction sweeps 0→1 about every 44 samples, so the interpolation error is re-modulated at about 1 kHz. That puts fizz around every high frequency, which is heard as hiss on cymbals and "s" sounds. Relative to the tone itself: −25 dB at 8 kHz, −16 dB at 12 kHz.
  - The Round 10 soft-clip fix doesn't touch this: on music with highs, the hiss band (4–20 kHz) measured −43.8 dB both with and without the soft clip. Reverb alone adds nothing; it is linear and time-invariant.
- **Fix:** the delay line is read with a 16-point Kaiser-windowed sinc (β 8, table of 256 phases, computed once at load). The 2-tap Hann crossfade, pitch ratio, window and smoothing are unchanged. The read is 8 samples (0.2 ms) later, so every point is already written.
- **Measured:** hiss band on music with highs: −47 → −108 dB at the default −0.4 semitones, and −34…−47 → −83…−108 dB across −4…+4 semitones. The buzz and warble bands are unchanged at every setting; at ±1 semitone and beyond they come from the 2-tap crossfade design, which is not changed.
- **Cost:** 16 multiply-adds per channel per tap; the table is 16 KB.
- **Unverified:** compile (it uses only `sin`, `sqrt`, `fmax` and `fabs` from math.h, already available through Foundation), and the result on device.
- **Zero-CI check with the old build:** tap Pitch "+" twice (−0.4 → 0.0). At 0 the pitch shifter is bypassed. If the hiss goes away, this was the cause.
- **Push:** same §14 steps. `git status` shows `M YTReverb/YTReverb.m` (plus Round 10's files if Round 10 wasn't pushed). Commit message: "YTReverb: fix background hiss (pitch shifter: windowed-sinc read instead of linear interpolation)".

## 18. Round 12 (2026-12-07): YTReverb debug info removed, 16-band EQ, 3 EQ presets
The user asked for three things: remove the panel's debug info, add a simple 16-band EQ with movable bands, and add 3 custom presets just above Reset. Then they set the rule for Reset: "reset is like all above params to default but EQ switches to preset 1 (custom, not default; default is flat / EQ off)".
- **Debug info removed:** the panel's status text, the 1-second timer that refreshed it, `YTReverb_StatusText`, and every counter and note behind it in `YTReverb.m` (per-path buffer counts, format/skip notes, retimed/limited counts, the AVAudioEngine start hook). The audio logic is unchanged: format fallbacks, retiming and the limiter all stay.
- **EQ engine (`YTReverb.m`):**
  - 16 peaking filters (RBJ Audio EQ Cookbook), Q 2.3, on the final mix (after reverb and pitch), before the limiter. Default bands 25, 38, 59, 91, 140, 215, 330, 510, 785 Hz, 1.2, 1.9, 2.9, 4.4, 6.8, 10.4, 16 kHz; ±12 dB.
  - Bands at 0 dB are skipped; with every band flat the EQ stage is skipped and the audio is bit-exact.
  - Auto headroom: the mix is lowered by the biggest boost, smoothed per sample. A new stream starts at the right level.
  - The bands follow the panel every 8 samples and glide (1 dB and 1/6 octave per 1024 samples). A band that switches on starts from the signal it sits on.
    - Measured: updating once per audio buffer left −45 dB clicks on a preset switch; every 8 samples gives −66 dB worst case, for any buffer size.
  - Filters run in double precision (float32 measured −55 dB error at 20–25 Hz, 48 kHz).
  - Every path reports its real sample rate: renderer from the decoded format, AVPlayer tap via a new `prepare` callback, AudioQueue from the tap format, AudioUnit from the stream format. A band at or above 0.45 × sample rate is skipped.
- **Fixed while there** (my review plus an independent review):
  - **Pitch to or from 0 st clicked.** The old code switched hard between the direct input and the shifter's delayed read, for example on Reset from 0 st or stepping 0 ↔ ±0.2 st. It now crossfades over 512 samples and the shifter keeps running during the fade. Measured on a port: −26 dB clicks → ≤ −76 dB. At 0 st with no fade running, the audio is still bit-exact.
  - **Switching processing off and on replayed old audio** (up to 23 ms of it, plus the old reverb tail). The instance is now cleared on that switch, the same as after a seek. To support this, the AudioQueue, AVPlayer-tap and AudioUnit callbacks sync parameters every buffer, even while processing is off; the audio stays untouched while off.
  - **A new stream (every seek or new video) started without EQ headroom**, so a boosted EQ played about 11 ms too loud. The headroom gain now starts at its target.
  - **An EQ band gliding back to 0 dB switched off in one step.** It now stays on at exactly unity until its filter state has settled (< 1e-6), so there is no step.
  - **VoiceOver:**
    - The EQ strip's 16 elements are now created once and updated in place; rebuilding them lost VoiceOver focus.
    - The Pitch, Reverb and Room sliders now speak their real values ("−0.4 semitones", "35 percent wet", "0.65") instead of a percentage of the slider.
  - **AudioUnit path:** the stream format is re-checked after the app changes it, so a later switch to Int16 is never processed as float.
  - **AVPlayer path:** one tap per audio track; it used to be one tap shared by all tracks.
  - **Buffer bounds:** the frame count is capped by each buffer's byte size, so a short buffer is never read or written past its end.
  - **Out-of-memory crash:** if re-creating the instance after a seek fails (out of memory), the audio passes through untouched instead of crashing.
  - **Not changed** (reviewer's suspicions that need a device to confirm):
    - On the YouTube renderer path, changes apply to audio as it is queued, so they may be heard only after what YouTube has already buffered.
    - The status bar and rotation could stay stale in full-screen video.
    - LiveContainer's main bundle at load time (the renderer path doesn't depend on it).
- **Settings and presets:**
  - Pitch, reverb mix, room and the on/off switch are saved as they change, under `YTReverb.Pitch`, `YTReverb.Wet`, `YTReverb.Room` and `YTReverb.Enabled` (the same keys as before this round, so earlier values carry over).
  - There are 3 **EQ** presets. Each holds the 16 band frequencies and gains, starts flat (= EQ off, the default), and saves every EQ change into the selected preset. Pitch, reverb and room are not part of a preset.
  - Keys: `YTReverb.Presets` (array of 3 dictionaries `{EQFreq: [16], EQGain: [16]}`) and `YTReverb.Preset` (selected index).
  - Saved values are validated on load. Invalid frequencies fall back to the default set for that preset; invalid gains fall back to 0 dB band by band.
  - **Reset:** pitch −0.4, reverb 35 %, room 0.65, processing on, and EQ preset 1 is selected **as saved**. Reset never erases a preset; "Flat" sets the selected preset's gains to 0 dB.
- **Panel (`YTReverbUI.m`):** after Room come:
  - an "EQ" row with a "Flat" button (all gains of the selected preset to 0 dB)
  - a 16-bar strip: tap a bar or slide across it to pick a band; VoiceOver reads "Band n, frequency, gain"
  - a Freq row: `[-]`/`[+]` move 1/12 octave, a log-scale slider limited to between the neighbouring bands (bands stay in order, ≥1/12 octave apart, 20 Hz–18 kHz)
  - a Gain row: 1 dB steps
  - a "Preset 1 | 2 | 3" segmented control (VoiceOver: "EQ preset"), just above Reset
  
  The panel is 190 × 296.5 pt; the height is computed from the layout metrics.
- **API (`YTReverb.h`):** removed `YTReverb_StatusText`. Added `YTReverb_SetEQGain/GetEQGain/SetEQFreq/GetEQFreq/GetEQFreqRange/FlatEQ/SelectPreset/GetPreset`, plus `YTREVERB_EQ_BANDS` and `YTREVERB_PRESETS`.
- **Verified (Python ports of the C code in the Claude scratchpad: `eq_sim.py`, `eq_click.py`, `eq_tick.py`, `eq_settle.py`, `pitch_fade.py`):**
  - Each band peaks at its own frequency at exactly the set gain, at 44.1 and 48 kHz.
  - It is stable at every allowed frequency and gain.
  - It is bit-exact when flat, including after gliding back to flat.
  - A preset switch that changes all 16 bands leaves −66 dB worst case away from the music, at 1024, 4096 and 471-frame buffers.
  - Pitch fade (`pitch_fade.py`): around 0 → −0.4, −0.4 → 0, 0 → +0.2 and +0.2 → −0.2 st, the energy above 4 kHz on a 300 + 700 Hz signal is ≤ −76 dB (−26 dB with the old hard switch).
  - Band switch-off (`eq_settle.py`): a band leaving 0 dB adds no step, and the audio is bit-exact again once the headroom gain is back at 1.
  - 20,000 random frequency edits keep the bands ordered and spaced.
- **Unverified:** compile, the panel's look on device, and the EQ by ear.
- **Push:** same §14 steps. `git status` shows `M YTReverb/YTReverb.h`, `M YTReverb/YTReverb.m` and `M YTReverb/YTReverbUI.m` (plus earlier rounds' files if they weren't pushed). Commit message: "YTReverb: 16-band EQ with 3 EQ presets, Reset keeps presets, click and robustness fixes, remove debug info".

## 19. Round 13 (2026-12-08): CI fix, CoreGraphics link restored
Run 47825363574 (commit `be83af7` "Eq and noise check fix", the Round 12 push) failed:
- **YTReverb and AnimBoost jobs:** both compiled with no warnings, then failed to link: `Undefined symbols for architecture arm64: _CGContextFillRect, _CGAffineTransformMakeScale, _CGPointZero, _CGRectGetMaxX ...`.
  - Cause: commit `48dae83` "Link CoreGraphics in tools/build-dylib.sh" was made on GitHub only, and the zip's `tools/build-dylib.sh` didn't have it, so the Round 12 push reverted that line. The rule in §0.6 now prevents this.
- **YTAnimBoost job:** "The job was not acquired by Runner of type hosted even after multiple attempts". This is GitHub's macOS runner capacity, not the code. It runs again on the next push.

**Fix:**
- `tools/build-dylib.sh` links `-framework CoreGraphics` again (the same line as `48dae83`).
- `.gitignore` now equals the repo's copy. It had two lines that existed only on GitHub (`/GEMINI - Copy.md`, `/handover.md`), so it shows no change.

**Push:** same §14 steps. `git status --short` should show only `M tools/build-dylib.sh` and `M GEMINI.md`. Per §0.6, restore anything else instead of committing it; this includes `D` for `Makefile.make`, `YTAnimBoost/build.sh` or `YTAnimBoost/check-dylib.py`, which exist only on GitHub and are not used by CI. Commit message: "Restore CoreGraphics link (reverted by the Round 12 push)".

**Expected:** all four build jobs pass. The Round 12 YTReverb code already compiled cleanly in the failed run; only the link step was missing.
