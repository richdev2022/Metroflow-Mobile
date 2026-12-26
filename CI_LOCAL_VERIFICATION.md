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
flutter analyze                 # must report ZERO errors (warnings/infos tolerated)
flutter test                    # dashboard_screen_test + widget_test must pass
flutter build bundle --release  # full Dart AOT release compile + asset validation
```

`flutter build bundle --release` is the local stand-in for the CI APK/AAB Dart
build — it runs the same kernel + AOT snapshot pipeline without needing
Gradle/NDK (which does not fit this sandbox's disk). Only Gradle-native
failures (NDK download flake, runner disk exhaustion — both documented
failure modes in the workflow) can still only be caught in CI.

## Note on the Gradle side

`android/app/build.gradle.kts` pins `ndkVersion 28.2.13676358` and the CI
cleanup step deletes preinstalled NDks, so every CI build re-downloads the
NDK — historically flaky (integrity-checked fallback is in place). A failed
run with all local checks green should be retried once before assuming a
code regression.
