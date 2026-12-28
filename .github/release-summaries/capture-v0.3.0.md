**In short:** the service can now turn on push notifications in the published Android app. Before this, only an app you built yourself had them.

**New**
- A paired phone gets the Firebase app settings from your laptop. Set `LOUISELM_FIREBASE_APP_CONFIG` to your `google-services.json`. The sender key stays on the laptop.
- If the file is missing or wrong, the service still starts and its log says what to fix.

**Before you update**
- Update this service before you install Android app 0.2.0. Otherwise your notifications stop until you do.
- Without push you need no new settings.
- The download is for Linux x86-64 with glibc 2.39 or newer.

[Set up push notifications](https://github.com/euri10/louiselm/blob/main/android/README.md#set-up-push-notifications)
