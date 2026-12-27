# ColorOS Touch

> **Language**: [简体中文](README.md) | English

[![Latest release](https://img.shields.io/github/v/release/4tide/ColorOSTouch?style=flat-square&label=latest%20release)](https://github.com/4tide/ColorOSTouch/releases/latest)
[![Module version](https://img.shields.io/badge/module%20version-2.4.2-007ec6?style=flat-square)](https://github.com/4tide/ColorOSTouch/blob/main/module/module.prop)
[![Platform](https://img.shields.io/badge/platform-ColorOS%2013%2B%20%7C%20Android%2013%2B-3ddc84?style=flat-square&logo=android&logoColor=white)](#prerequisites)
[![License: MITNC-1.1](https://img.shields.io/badge/License-MITNC--1.1-red.svg)](LICENSE)
[![Release workflow](https://img.shields.io/github/actions/workflow/status/4tide/ColorOSTouch/release.yml?branch=main&style=flat-square&label=release%20workflow)](https://github.com/4tide/ColorOSTouch/actions/workflows/release.yml)
[![Stars](https://img.shields.io/github/stars/4tide/ColorOSTouch?style=flat-square&label=stars&logo=github)](https://github.com/4tide/ColorOSTouch/stargazers)
[![Forks](https://img.shields.io/github/forks/4tide/ColorOSTouch?style=flat-square&label=forks&logo=github)](https://github.com/4tide/ColorOSTouch/forks)
[![Issues](https://img.shields.io/github/issues/4tide/ColorOSTouch?style=flat-square&label=issues&logo=github)](https://github.com/4tide/ColorOSTouch/issues)
[![Last commit](https://img.shields.io/github/last-commit/4tide/ColorOSTouch?style=flat-square&label=last%20commit&logo=github)](https://github.com/4tide/ColorOSTouch/commits/main)

A KernelSU / Magisk module that switches ColorOS touch sampling rate presets based on the foreground app. The module is disabled by default and can be enabled after installation from a module manager that supports WebUI.

<table style="width:auto">
  <tr><th>Overview</th><th>Rules</th></tr>
  <tr>
    <td><img src="assets/screenshots/overview.png" width="220" alt="Overview page"></td>
    <td><img src="assets/screenshots/rules.png" width="220" alt="Rules page"></td>
  </tr>
</table>

> **Official build**
>
> The module invokes vendor touch HAL commands and changes system runtime state. Evaluate the risks, back up important data, and keep a verified older package before use. Any issue caused by using this module is your own responsibility.
>
> This project is not affiliated with OPPO / ColorOS.

## Package and listener backends

[Releases](https://github.com/4tide/ColorOSTouch/releases) provide a single package, `ColorOSTouch-vX.Y.Z.zip`, containing both event listeners:

| Listener backend | Applies to | Description |
| --- | --- | --- |
| Shell | All devices | Reads events through `logcat`; runs no native code. |
| Rust | `arm64-v8a` | A native listener reads and merges events with lower CPU; falls back to Shell when unavailable. |

Choose **Prefer Rust** or **Prefer Shell** in WebUI → Preferences (top-right) → Listener backend. The service reloads the listener preference immediately. Unsaved rule edits remain in the editor. Upgrades preserve the preference, and new installs default to Shell. If a saved Rust preference is no longer supported, you can still select Shell.

With Rust preferred, the listener temporarily falls back to Shell if file/ABI checks fail, after three failed cold-start attempts, or after three failures and at least 60 seconds since the first failure of a previously ready listener: the diagnostics page shows a banner, “Detect again” retries Rust, and it is retried automatically after 30 minutes. The fallback does not survive a reboot.

## Features

- Select a touch sampling rate preset per foreground app, with a separately configurable global preset.
- Disabled by default; the switch, rules, mappings, app names, and the special-app list survive upgrades.
- WebUI with overview, rule editing, diagnostics, app name mapping, and advanced settings.
- On screen-off the global preset is restored and foreground queries pause; on the lock screen or when the foreground app cannot be confirmed the global preset is restored and low-frequency calibration continues while the screen is on. The worker verifies the supervisor, listener, and logcat identities every 5 seconds and rebuilds them after an unexpected exit or stop.
- The module requests no network permission and does not access the internet.

## Prerequisites

- ColorOS 13+ / Android 13+.
- Rooted with KernelSU or Magisk; a manager with WebUI support is recommended. WebUI depends on the JavaScript bridge injected by the manager (KernelSU provides `window.ksu`); Magisk alone does not provide it.
- The Rust listener supports `arm64-v8a` only; other devices use the Shell listener automatically with the same package.

A kernel lock is required: `flock` must be available from the system or the module manager BusyBox.

## Installation

1. Download the package from [Releases](https://github.com/4tide/ColorOSTouch/releases).
2. Install the ZIP in the KernelSU / Magisk manager and reboot.
3. Open the module WebUI and enable the module on the overview page.
4. Add apps and target presets on the Rules page.

### Upgrade

Install the new ZIP over the existing module. The switch, rules, mappings, app names, watchlist, and listener backend choice are preserved: the installer migrates the current ColorOSTouch directory first and falls back to an older ColorOSDynamic install. The legacy observer mode is migrated to watchlist polling. Upgrading from the old two-package layout needs no uninstall; the package takes over as a single merged module.

When upgrading from 1.0.1 to 2.0.0, the installer migrates the configuration and marks the old `ColorOSDynamic` module for disabling and removal; after the reboot only the `ColorOSTouch` module remains, so do not touch the old module afterwards. The old runtime directory `/data/adb/ColorOSDynamic` is no longer used and can be deleted manually once the upgrade is confirmed.

### Uninstall

Uninstall the module in the manager and reboot. The uninstall script disables the service first, then the manager removes the module files.

## Usage

- “Last applied” in the WebUI means the vendor command returned success; the module cannot read the actual hardware frequency.
- The diagnostics page shows the backend type of the installed package, service state, foreground app, detection mode, and recent logs.
- Edge gestures of the in-game assistant in some games may be affected by the touch preset; if this happens, disable the matching rule in the WebUI first and report it.

## Listening and screen-off

Both listener backends share the same rules and hardware commands. Explicit events update the foreground directly; ambiguous focus events query the system. An explicit app switch is followed by one authoritative confirmation at least 500 milliseconds later; consecutive focus/conflict events are coalesced into a bounded number of queries, avoiding repeated `dumpsys` calls during app startup. While the screen is on, the foreground is calibrated once every 60 seconds; watchlist apps can use a shorter interval. After screen-off is confirmed, the global preset is restored and foreground queries pause. A power check still runs about once per minute while the screen is off, so one missing wake event cannot leave monitoring paused. When the lock screen is showing or its state cannot be confirmed, only the global preset is used.

State is published only when it changes; there is no periodic disk heartbeat. Shell owns configuration, state, rules, and HAL calls. The Shell listener reads events through `logcat`; the Rust listener reads, classifies, and merges events natively, falling back to the Shell event source as described above when it is unavailable, with the reason shown on the diagnostics page. The WebUI refresh timer only runs on the visible overview page; logs are read on demand.

## Self-healing and fallback

- The WebUI uses the system `sha256sum` to check profile revisions. Changing the backend preserves other saved settings. If another editor saves while you have a draft, the WebUI keeps your draft and reports a conflict. Note the changes you want to keep before choosing Discard to load the latest settings.
- If the service has not confirmed a save, choose **Detect again** in Diagnostics to reload from disk, or use **Retry start**. Failed screen-off restoration is retried automatically with increasing delays. If restoration fails while disabling the module, choose **Retry global preset restoration** in Diagnostics.
- If the supervisor is terminated, the worker takes over within one check cycle: it starts a new supervisor and hands over before exiting; the new supervisor takes over and evicts the old worker on startup, so at most one process writes the HAL at any time.
- The supervisor runs with `oom_score_adj=-1000` and detaches from the caller's process group; the worker and listener stay reclaimable and are rebuilt by the supervisor if they run away.
- After `disable`, the worker restores the global preset and exits within one cycle even if the supervisor is gone; `enable` verifies that the service actually started and restores the previous switch state on failure instead of leaving a false “enabled”.
- “Retry start” on the diagnostics page restarts the worker without changing the current preset; `service.sh diag` prints each layer's PID, OOM adjustment, file descriptor count, and restart-related state for `adb` troubleshooting.

## Development and packaging

```sh
node --test tools/test_rate_layout.js
bash tools/test_service_logic.sh
cargo fmt --manifest-path native/Cargo.toml -- --check
cargo clippy --locked --all-targets --manifest-path native/Cargo.toml -- -D warnings
cargo test --locked --manifest-path native/Cargo.toml
bash tools/package_module.sh --worktree
```

The packaging script uses Python 3 by default, falls back to `python` on Windows, and honours `COLOROS_PYTHON` (Python 3.8+). It packages the module content at `HEAD` by default; `--worktree` reads local changes. Every package also includes the repository `LICENSE` at the archive root. `--worktree` alone produces a development package without the native listener; providing the Rust binary as well produces the merged release package:

```sh
rustup target add aarch64-linux-android
ANDROID_NDK_HOME=/path/to/ndk bash tools/build_native.sh
bash tools/package_module.sh --worktree --rust native/target/aarch64-linux-android/release/touch-listener
```

Test binary for isolated x86_64 emulator verification only (never included in a release ZIP):

```sh
rustup target add x86_64-linux-android
ANDROID_NDK_HOME=/path/to/ndk bash tools/build_native.sh --target x86_64
```

The WebUI interaction test needs Playwright installed locally:

```sh
npm i playwright
node tools/test_webui.js
```

To run `tools/verify_on_device.sh` on an Android emulator, push the script, `tools/event_fixtures.tsv`, and the contents of the repository's `module/` directory into a fresh `/data/local/tmp/coloros-verify.*` directory and its `module/` subdirectory. The script writes `module/edition.conf` and the default backend depending on whether `module/bin/touch-listener` exists, and tests both listeners; release ZIPs still accept only arm64 Android ELF. Run the default suite and each fault test in separate, freshly prepared directories as the shell user. The harness supplies mock system queries, event input and touch commands.

```sh
# Run each line in its own coloros-verify.* directory.
TOUCH_TEST_REGRESSIONS=1 /system/bin/sh verify_on_device.sh
# Use a disposable copy with a test listener. This case replaces the test binary.
TOUCH_TEST_RUST_FAIL=1 /system/bin/sh verify_on_device.sh
```

The first suite covers concurrent edits, stale restoration records, missed reloads, screen-off retries, startup failures, focus timing, multiple displays, lock state and Shell timestamp boundaries. The second checks rule reloads and Shell retry delays after Rust fallback.

`tools/measure_listener.sh` reports CPU ticks and context switches for the supervisor, worker, listener and logcat. It aborts the run if their identities change during sampling. Short-lived children are excluded from these counters. Measure scheduler wakeups separately with Perfetto.

```sh
# On-device isolated measurement (put the Rust test binary in module/bin/ first)
adb shell "cd /data/local/tmp/coloros-measure.XXXX && /system/bin/sh measure_listener.sh 3"
```

## Release process

1. Update `version` and `versionCode` in `module/module.prop`.
2. Run **Draft module release** manually in Actions.
3. Inspect the generated `ColorOSTouch-vX.Y.Z.zip` (merged package).
4. Publish the draft.

The workflow first runs shell syntax checks, Node tests, and cargo fmt/clippy/test, then builds the arm64 Rust listener and creates the draft release.

## On-device power and compatibility acceptance

Compare module disabled, Shell listener, and Rust listener on the same ColorOS phone. First make every group use the same touch preset to measure listener cost, then enable normal rules to verify real-world touch behaviour and whole-device power. Record three scenarios separately: idle with the screen on, timed app switching, and idle with the screen off. Unplug charging during the test, keep brightness, refresh rate, network, and the interaction script identical, and interleave the groups.

Record CPU time, scheduler wakeups, and process starts for the module process and its children with Perfetto. Cross-check `dumpsys` counts, HAL calls, and foreground-switch latency. Use the device's readable fuel gauge or power rail for energy. Also test split screen, floating windows, lock screen/AOD, listener interruption, and long screen-off periods. Consider making Rust the default only when, at equal correctness and switch latency, its process CPU time or wakeup count improves by at least 20% over Shell and exceeds the run-to-run noise.

## Feedback

Report issues through [GitHub Issues](https://github.com/4tide/ColorOSTouch/issues) and include the device model, ColorOS version, listener backend (Shell / Rust), reproduction steps, and diagnostics logs.

## Author and license

Author / maintainer: **4tide**

Currently released under the [MITNC-1.1 License](LICENSE) (MIT + No Capture License).

> Note: `NC` stands for **No Capture**, not NonCommercial. Individuals and organizations that are not an Excluded Party may freely use, modify, redistribute, and sell the Work, including for commercial purposes. MITNC-1.1 is a source-available license, not an OSI-approved open source license. Earlier versions released under the MIT License before the license change remain under MIT.
