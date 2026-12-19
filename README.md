# Floss Finder — DMC / Anchor (Android)

Offline Flutter application for comparing a sampled thread colour with DMC and Anchor catalogues.

## Important catalogue note

The HEX/RGB values are screen approximations compiled from public colour charts, not manufacturer-certified spectrophotometer measurements. Thread, dye lot, light source, camera sensor and display calibration all affect the result. Treat the top-five list as a shortlist, not a guaranteed identification.

The GitHub Actions workflow generates `assets/colors.json` from the referenced public datasets and refuses to build unless it validates exactly 454 DMC and 444 Anchor records. Review the upstream data terms before redistribution. No palette is invented or silently substituted. The app itself performs all matching locally after installation.

## Build APK without Android Studio

1. Create an empty GitHub repository.
2. Upload the contents of this folder to its root (including `.github`).
3. Open **Actions** and enable workflows if GitHub asks.
4. Run **Build Android APK** from the Actions tab, or push to `main`.
5. Open the completed workflow run → **Artifacts** → download `floss-finder-apk`.
6. Extract the ZIP and install `app-release.apk` on Android. Allow installation from the browser/file manager if Android asks.

The workflow uses the Flutter stable channel and a hosted Ubuntu runner. No Android Studio is needed on your computer.

## Local build (optional)

Install Flutter SDK and Android command-line build prerequisites, then run:

```bash
flutter create --platforms=android --org app.flossfinder .
flutter pub get
python tool/build_catalog.py
flutter build apk --release
```

APK output: `build/app/outputs/flutter-apk/app-release.apk`.

## App behaviour

- Camera mode: live camera preview; tap **Снять и измерить** to capture and measure the centre area.
- Gallery mode: choose an image and tap the thread in the image.
- Radius slider controls the sampling radius in source-image pixels (scaled from the displayed control).
- Sampling sorts pixels by luminance and averages the middle 50%, discarding the darkest and brightest quarters.
- White calibration: sample a neutral white sheet and apply per-channel gain to later samples. Reset is available.
- CIELAB conversion and CIEDE2000 ranking are local.
- Saved list persists on the device and can be copied as text.

## Data sources used by the catalogue generator

- DMC CSV: `makebead/craft-color-codes` (`data/csv/dmc-floss.csv`), filtered to non-discontinued catalogue rows.
- Anchor chart: PatternHoop Anchor chart (444 shades; HEX values described by the chart as approximate).

The generator validates row counts, required fields, and duplicate brand/code keys. If an upstream format changes or counts do not match, CI fails rather than producing a partial/demo catalogue.
