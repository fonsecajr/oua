# *OUA* — Offload Unused Apps for macOS

Bring iOS's **Offload Unused Apps** to your Mac, powered by **iCloud Drive**.

Built for 256 GB MacBooks (and anyone tired of gigabyte-heavy apps sitting idle on internal SSDs), **OUA** compresses eligible unused apps to iCloud Drive while leaving a lightweight **clickable placeholder (< 200 KB)** in `/Applications` with the original icon and name.

Click the placeholder anytime — in Finder, Spotlight, or the Dock — and OUA downloads, restores (with Apple code signatures preserved via `ditto`), and launches the app automatically. Your preferences, logins, and app data stay untouched.

<p align="center">
  <img src="web/assets/oua-screenshot.png" alt="OUA — Offload Unused Apps for macOS" width="840" />
</p>
<p align="center">
  <a href="https://oua-macos.vercel.app/#how-it-works">▶ Watch the 12-second animated story</a>
</p>

---

## Features

- **System Apps Always Protected:** All macOS System apps, Utilities, Safari, and OUA itself are locked and never offloaded.
- **Opt-In Control:** Every third-party app starts protected. Toggle **Eligible** only on the apps you want OUA to manage.
- **Safe Atomic Offloading & Real SSD Tracking (New in v1.3):** Atomic backup-and-rollback on admin swaps, ZIP integrity verification before touching originals, automatic iCloud eviction retries on hourly runs, and live **Uploading to iCloud** vs **In iCloud** status with an exact **GB freed** summary.
- **Native macOS HIG & Accessibility (New in v1.3):** Full macOS menu bar (`Settings ⌘,`, `Find ⌘F`, `Reload ⌘R`, `Offload ⌘O`, `Restore ⌘D`), dedicated **Settings** window, native `.toolbar` & `.searchable`, multi-select context menus, high-contrast status pills (`>= 4.5:1`), VoiceOver labels on every control, and quit protection during active transfers.
- **Finder Quick Action:** Flip **Finder Quick Action** ON in **Settings (`⌘,`)**, then in Finder right-click any `.app` → **Quick Actions → Customize…** and check **Offload with OUA** once. After that, right-click any app (or multiple apps) in `/Applications` → **Quick Actions → Offload with OUA** without even opening OUA.
- **iOS-Style Placeholder Icons:** Offloaded apps appear in `/Applications`, Finder, Spotlight, and the Dock at **50% opacity** with **OUA's photorealistic cloud + blue download badge (`↓`)** — instantly recognizable at a glance. Click to restore & launch automatically.
- **Auto-Offload Rules (`1d` / `7d` / `30d` / `90d`):** Enable **Auto-Offload** right inside the app to check at startup and every hour in low-priority background mode — never missing a window if your Mac was powered off.
- **Single-Prompt Batch Queue:** Offload multiple apps in one click — even Mac App Store apps require at most one Touch ID / password prompt per batch.
- **Automatic Post-Archive Cleanup:** Clears safe recreatable caches and triggers `brctl evict` to reclaim SSD space right away.
- **100% Native SwiftUI:** Zero Electron bloat, ~1 MB total bundle size, built & tested exclusively on Apple Silicon (M-series, `arm64`, macOS 14+).

---

## Download & Install

> **Compatibility:** Built and tested exclusively on **Apple Silicon Macs (M-series)** running **macOS 14+** with **iCloud Drive** enabled. The prebuilt v1.3.1 `.dmg` is `arm64` only (Intel Macs are not supported yet).

1. Download **`OUA-1.3.1.dmg`** from the [Latest GitHub Release](https://github.com/fonsecajr/oua/releases/latest).
2. Open the DMG and drag **`OUA.app`** into **`Applications`**.
3. Since this open-source build is currently ad-hoc signed, clear the macOS quarantine attribute once in Terminal before first launch:
   ```bash
   xattr -cr /Applications/OUA.app
   ```
4. Launch **OUA** from `/Applications` (make sure **iCloud Drive** is enabled in *System Settings → Apple Account → iCloud*).
5. *(Optional)* To offload apps directly from Finder, toggle **Finder Quick Action** ON in **OUA Settings (`⌘,`)**, then right-click any app in `/Applications` → **Quick Actions → Customize…** (*System Settings → Extensions → Finder*) and check **Offload with OUA**.

---

## Build from Source

Requires macOS 14+ (Apple Silicon) and Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/fonsecajr/oua.git
cd oua

# Build standalone OUA.app and install to /Applications
./app/scripts/build-app.sh --install

# Package distributable DMG (outputs dist/OUA-1.3.1.dmg)
./app/scripts/build-dmg.sh 1.3.1
```

---

## How It Works Under the Hood

1. Compresses `/Applications/<App>.app` using `ditto -c -k --sequesterRsrc --keepParent` to preserve macOS code signatures, symlinks, and extended attributes.
2. Stores the archive in `iCloud Drive/OUA/<Your Mac>/APP/<App>.app.zip` and requests local eviction via `brctl evict` once synced.
3. Replaces `/Applications/<App>.app` with an ad-hoc signed native placeholder bundle (< 200 KB) containing the original `.icns` icon and a restore launcher.
4. When launched, the placeholder calls `brctl download`, extracts with `ditto -x -k`, atomically swaps itself for the full app, evicts the archive copy, and opens the app.

---

## License

MIT © 2026 André Fonseca
