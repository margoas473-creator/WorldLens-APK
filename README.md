# WorldLens 0.8.3 — Android build-only repository

This is not an APK. The GitHub Actions job reconstructs the exact corrected Flutter source from the original public project's pinned commit plus nine changed source files. All 135 file hashes must match before it can build.

Use an authorized repository and a branch called `worldlens-0.8.3-apk`. The workflow compiles and verifies a debug APK, then uploads an artifact named `WorldLens-0.8.3-debug`. It does not deploy to the Play Store, run a server, or publish private backend data. No API token, database, signing key, model cache, or private captures are included.

The local source reconstruction and workflow YAML were validated; hosted Android compilation itself has not run. A hosted runner needs network access and available Actions minutes. The debug APK is for classroom testing; it is not a production release.
