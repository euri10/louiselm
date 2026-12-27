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

## Connected recording

[The film launcher](../film/notes.md) runs the separate
`answerOverHttps` case. It supplies a fresh pairing and scoped grant
to the app. The standalone pictures above still use typed story replies.
