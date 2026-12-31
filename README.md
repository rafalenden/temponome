# Temponome

A macOS menu bar application that detects the BPM (beats per minute) of audio playing on your Mac, or of music around you through the microphone.

## Features

- **Menu Bar Integration**: Lives in your status bar for easy access
- **Selectable Audio Source**: Listens to system audio (default) or the microphone
- **Real-time BPM Detection**: Analyzes the selected audio source to detect tempo
  - Typical detection completes in ~5–8 seconds after several tempo estimates agree and the audio's rhythm supports them
  - Silence gating avoids false positives; keeps listening until music is present
  - Intros or breakdowns without a clear beat keep the app listening (up to ~20 s) instead of showing a guess
- **Clean Interface**: 
  - Displays an animated loader while detecting
  - Colors the detected BPM by confidence: green (high), orange (medium), or red (low), with a text label in the tooltip
  - Confidence colors adapt to the menu bar appearance: lighter on dark backgrounds and darker on light backgrounds
  - Configurable auto-hide for the result (Never/10s/30s/60s)
- **Hybrid Tempo Detection**: Combines aubio beat tracking with an onset-grid check to reject common rhythmic aliases before displaying a consensus tempo

## How to Use

1. Build and run the app using Xcode
2. The app will appear in your menu bar as a music note (♪)
3. Click the icon to start BPM detection
4. The icon will animate while detecting
5. Once detected, the BPM number will be displayed
6. Click again to detect a new BPM. The value auto-hides after a configurable delay (default 10s). Right‑click the icon to change auto-hide to Never/10s/30s/60s.
7. To choose what to measure, right‑click the icon and pick **Audio Source** → **System Audio** or **Microphone**. The choice is remembered; changing it while detecting restarts detection with the new source. The microphone option uses the input device selected in System Settings → Sound.

## Requirements

- App deployment target: macOS 14.4
- Apple silicon (arm64). Intel builds are not supported by the bundled aubio library.
- Audio Capture permission (NSAudioCaptureUsageDescription) for system audio
- Microphone permission (NSMicrophoneUsageDescription), requested only when detecting from the microphone
- Xcode 15.3 or later for building (includes the macOS 14.4 SDK; see [Apple’s release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-15_3-release-notes))
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) for generating the project (`brew install xcodegen`)

## Building

Option A — Make tasks (recommended):

- `make test` — regenerate project with xcodegen and run unit tests
- `make build` — regenerate and build Debug
- `make run` — build and open the app
- `make dev` — clean, build, run, and tail logs

Option B — Xcode:

1. Run `make generate`, then open `Temponome.xcodeproj` in Xcode
2. Build and run the project
3. On first run, grant Audio Capture permission when prompted (used for system audio capture via Core Audio Taps). Microphone permission is requested the first time you detect from the microphone.

### Xcode Cloud

The Xcode project, app/test Info.plists, and entitlements are generated from
`project.yml` and are intentionally excluded from Git. The
[`ci_scripts/ci_post_clone.sh`](ci_scripts/ci_post_clone.sh) script installs XcodeGen
if needed and generates these files after Xcode Cloud clones the repository.
This uses Apple's [post-clone script support](https://developer.apple.com/documentation/xcode/writing-custom-build-scripts).

Commit and push the script before starting another Cloud build. Keep the workflow
configured to use `Temponome.xcodeproj` at the repository root and the `Temponome`
scheme for the Archive action.

## Technical Details

- Uses aubio tempo detection plus a transient-onset grid estimator to resolve octave and 2:3 rhythmic aliases (for example, 116 BPM versus 174 BPM). The estimator prefers a distinct eighth-note grid, falls back to sixteenth notes for syncopated rhythms, and preserves fast tempos within the supported range. A grid cannot override a tracker tempo with clearly stronger beat-period evidence, preventing swung subdivisions from being mistaken for a faster straight rhythm. Onset detection uses a lower silence cutoff to preserve quiet attacks at reduced playback levels; result delivery still uses the overall signal gate
- Analyzes BPM in the range of 60-200 BPM
- Runs as a background menu bar application (LSUIElement)
- CoreAudio device IO callback implemented in Swift via @convention(c), no Objective‑C bridging required
- Energy-based gating prevents emitting BPM during silence/very low levels; repeated estimates must reach consensus before a BPM is displayed
- Confidence combines two factors: how many recent tempo observations agree and how tightly they cluster (repeatability), and how strongly the buffered audio repeats at the reported beat or two-beat period, or its onsets align with a distinct rhythmic grid (rhythmic support). Green is 0.75 or above, orange is 0.4 to below 0.75, and red is below 0.4. Timeout results are capped at medium confidence. A stable tempo is only displayed early once the audio corroborates it; otherwise the detector keeps listening for up to ~20 s and then shows the best candidate with low confidence. Aubio's beat tracker keeps reporting a period even for audio with no beat, and re-reading it looks like agreement, which is why repeatability alone is not enough. A half- or double-time reading can still be wrong. Aubio's raw confidence is logged for diagnostics only.
- Unified logging via `os.Logger` under subsystem `com.enden.temponome`; categories: `app`, `ui`, `capture`, `recorder`, `detector`. Stream logs with `make log`.

## Architecture

- **AppDelegate**: Main application setup
- **StatusBarController**: Manages the menu bar item and UI states
- **AudioSource**: The selectable sources, persisted in `Preferences`
- **AudioCapture**: Captures the selected source. System audio uses Core Audio Taps (macOS 14.4+) and requires only `NSAudioCaptureUsageDescription` — no screen recording permission. The microphone reads the default input device directly.
- **AudioRecorder (Swift)**: Low‑level CoreAudio IO proc driver that downmixes input to mono Float32 buffers and forwards them to Swift without Objective‑C.
- **BPMDetector**: Processes audio data and detects beats per minute

The app is designed to be lightweight and non-intrusive, running only when actively detecting BPM.

## Open Source & Licensing

This project is open-source software licensed under the **GNU General Public License, Version 3 (GPLv3)**. 

Temponome integrates the **aubio** library (`aubio.framework`), which is also licensed under the **GPLv3**. Because aubio is licensed under the GPL, any derivative work or application distributing it must also be licensed under the GPLv3 to maintain license compatibility.

A copy of the complete license is available in the [LICENSE](./LICENSE) file.
