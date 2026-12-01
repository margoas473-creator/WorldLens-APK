# WorldLens Flutter Android 0.8.3+100

Primary mobile app for the 0.8.3 backend. Application ID: `org.aidescribesworld.ai_describes_world`.

Use the original developer toolchain: Flutter 3.47.6, JDK with javac (JDK 21 was used previously), Android SDK platforms 35 and 36, NDK 28.2.13676358, CMake 3.22.1. Install/accept Android SDK licenses on the development machine. Refer to [Windows setup](../SETUP_WINDOWS.md).

From the project root on Windows run `./Build_WorldLens_APK.ps1`. The default output is a debug APK signed by the Android debug keystore and intended for the classroom. The script checks `flutter analyze` and `flutter test` before `flutter build apk --debug`. For a release, configure your private `android/key.properties` and keystore, then run the script with `-Release`.

The corrected app routes typed/voice questions to server-side question history. The Assistant page offers Automatic, Current camera, and Recent memory; explicit source selections use the exact photo identifier. Past questions are resolved by the server. Experimental depth measurement and distance alerts stay disabled unless explicitly supported by the server.

Connect to trusted HTTPS and the updated 0.8.3 backend. Never disable TLS verification. See [device test plan](../docs/evaluation/final_test_plan.md). This revision has not been compiled in the current restricted host. iOS remains an unverified scaffold.
