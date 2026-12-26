# Local verification before pushing (Flutter 3.44.1)

CI (`.github/workflows/flutter-build.yml`) pins **Flutter 3.44.1**. A push to
`main` must be verified locally first — `ad5a700` was pushed with no compile
check ("No Flutter SDK in CI for this push") and the Android build failed.

## Toolchain in this sandbox (persistent)

| Tool | Path |
| --- | --- |
| Flutter 3.44.1 (Dart 3.12.1) | `/home/z/my-project/tools/flutter` |
| Android SDK (cmdline-tools, platform 36, build-tools 36.0.0) | `/home/z/my-project/tools/android-sdk` |

```bash
export PATH=/home/z/my-project/tools/flutter/bin:$PATH
export ANDROID_SDK_ROOT=/home/z/my-project/tools/android-sdk
cd metroflow_flutter
```

## Required checks before every push

```bash
flutter pub get                 # resolves (already done once)
flutter analyze | grep -c "error •"   # MUST print 0 — count the errors explicitly!
flutter test                    # dashboard_screen_test + widget_test must pass
```

**Count the errors — do not eyeball the list.** `flutter analyze` prints
warnings/infos alphabetically and it is easy to miss errors deeper in the
list (the ad5a700 push shipped a `unchecked_use_of_nullable_value` error in
`video_call_screen.dart` this way and broke the CI APK build for three runs).

**`flutter build bundle --release` is NOT a Dart compile gate** — it only
assembles the asset bundle (AssetManifest/fonts/NOTICES) and exits 0 even
with compile errors in lib/. The full Dart AOT compile (the same
`dart_build` target that failed on CI) only runs inside Gradle, which needs
the NDK and does not fit this sandbox — so `flutter analyze` with an
explicit error count is the strictest local Dart check available.

## Note on the Gradle side

`android/app/build.gradle.kts` pins `ndkVersion 28.2.13676358` and the CI
cleanup step deletes preinstalled NDks, so every CI build re-downloads the
NDK — historically flaky (integrity-checked fallback is in place). A failed
run with all local checks green should be retried once before assuming a
code regression.
