# WorldLens 0.8.3 test-fixture validation

The signed debug APK was compiled and verified in run 46683292613, commit 36b36e659f4f50b87a42cbd32b3630b86a993315. The first runner's saved-photo test mock used a text HTTP response without UTF-8 headers despite including a curved apostrophe. This validation branch uses an explicit UTF-8 response and verifies that the real selected-image POST contains that photo's ID and original question.

Only the test file changes. All compiled application source hashes match the already-built APK's source. This job validates tests and does not compile or distribute another APK.
