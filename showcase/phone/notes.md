# Checkout on Android

From the repository root, run `./showcase/phone/render`. It needs the local
Android SDK, the cached Gradle build and the Robolectric SDK jars in
`~/.m2/repository`. It runs offline.

Open `~/.cache/louiselm-showcase/phone/story.png` at about 900 pixels wide.
It shows three crops side by side. The middle one is just before Answer.
The same folder holds the full screens in `sessions.png`, `permission.png`
and `result.png`. They show the light app window at 1080 × 2424 with
115% text size and no system icons.

The command sets `-PlouiselmShowcase` and uses a temporary Gradle init
script to include `android/app/src/test/showcase` in this test run.
It opens MainActivity with test keys. The app reads typed replies from
the checkout story through PhoneControlClient. It signs and saves the
Answer before the test transport sees it. Only the first choice on the
current Tests request releases the result. Each visible text field must
match the reviewed list before the test saves a screen.

## For the film

Use a disposable Neovim, project and capture service in a private network
namespace. Start with `capture-service/src/phone_control/http_interaction_tests.rs`
and `PhonePermissionEndToEndTest.kt`. They already connect the app to a
real permission request. The existing permission test picks Reject.

1. Run the checkout Agent in that editor. Approve both assignments there.
   Wait for Tests to request permission. Keep the editor open.
2. Pair the Robolectric app with that receiver. Pin its temporary HTTPS identity.
   Grant read and action access to the project. Use the test keys and
   biometric fixture for Robolectric. Keep the production HTTPS transport.
3. Find Tests in the live Session list. Check the command and both labels.
   Pick Allow once and tap Answer. The app needs an Act period to submit.
4. Check that the Agent received exactly one selected reply for this request.
   Wait for the card to disappear, the test result to appear on the phone
   and the Coordinator to review both results. Capture at those events.
   Repeat from a clean start for a desktop answer.
