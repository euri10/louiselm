# LouiseLM Android capture

The app opens on **Sessions**. Tap **Record a note** at the bottom to
start the recorder. Check the timer, then tap **Stop and save**. The app
keeps the original audio and metadata in private storage. This works before
pairing, offline, with Neovim stopped and with Session control disabled.
A note never enters a Session draft. Open the **⋮** menu for **Saved** or
**Settings**. Settings holds pairing, recording uploads, notifications,
Session access, Action history, the offline storage limit and
[temporary screenshots](#temporary-screenshots).

## Temporary screenshots

LouiseLM blocks screenshots and screen recording by default where Android
supports it. On Android 13 or later, open **⋮ → Settings → Screenshots**.
Read the warning and tap **Allow screenshots** to return to Sessions. Use
the usual Android buttons, such as **Power + Volume down** on a Pixel.
Tap **Screenshots on · Turn off** at the top to stop.

While this is on, screen recording and screen sharing can also show messages,
drafts and other visible information. Use sample text for feedback. Android
saves the pictures. They can stay on your phone or sync to a photo service
after you turn screenshots off. LouiseLM never sends them. Check each image
before you share it.

Leaving the app, locking the phone or rotating it ends the permission.
Opening a Settings detail page or a private dialog such as Send review also
turns it off before showing the content. Pairing and approval codes stay
protected. Returning to the previous screen never turns screenshots back on.
Recents previews stay disabled. Android 11 and 12 keep screenshots blocked
because the separate [Recents control](https://developer.android.com/reference/android/app/Activity#setRecentsScreenshotEnabled(boolean))
requires Android 13.

## Install a release

[Get the signed Android app (0.2.2)](https://github.com/euri10/louiselm/releases/tag/android-v0.2.2).
For uploads and Session access, the app needs the
[Capture service](../capture-service/README.md#set-up-the-service) on a Linux computer.
You need Android 11 or newer. You can also [build the app](#build).

1. On the phone, download `louiselm-android-VERSION.apk` and open it.
2. Android asks you to allow installs from your browser. Allow it for this
   installation, then turn it off again.
3. To update, open the newer file. Recordings, drafts and pairing stay.

To check the app on a computer first, open the same release and download these
three files into one folder. Replace `VERSION` with the number, such as `0.2.2`.

- `louiselm-android-VERSION.apk` is the app.
- `louiselm-android-VERSION.json` describes the build.
- `louiselm-android-VERSION.sha256` holds the checksums of the other two.

Then run `sha256sum --check louiselm-android-VERSION.sha256`. Both lines should
say `OK`.

A release cannot replace an app you built yourself, because the signatures
differ. Uninstalling the old app deletes its recordings and pairing, so upload
your recordings first. Then install the release and pair again.

Push notifications need app 0.2.0, Capture 0.3.0 and
[your own free Firebase project](#set-up-push-notifications). You do not need
to build the app for them. App 0.1.0 has no push notifications.

If the app says **Update needed**, update the part it names. Your recordings
stay on the phone until they can be sent.

## Build

Use JDK 25 as in CI. Install Android SDK Platform 37.0, Build Tools 36.0.0
and Platform Tools. Gradle finds the SDK through `ANDROID_HOME` or an ignored
`local.properties` file in this directory:

```properties
sdk.dir=/absolute/path/to/Android/Sdk
```

From `android/` in a full checkout, run the tests and build. You need no
device or Firebase files.

```sh
./gradlew test lint assembleDebug
```

The APK is at `app/build/outputs/apk/debug/app-debug.apk`. To install it,
connect an Android 11 (API 30) or newer device.

```sh
./gradlew installDebug
```

The build contains no Firebase settings. The app gets them from your laptop,
see [Set up push notifications](#set-up-push-notifications).

You can record offline. Pair with a receiver to upload recordings and opt in
to notifications. Building, installing and pairing the app
grant no Session access. For that, [enroll the phone](#phone-control-workspace).

### Side-by-side physical QA

Use the `qa` build when the normal `dev.louiselm.capture` app contains real
pairing or recordings. It uses the same runtime code, with package ID
`dev.louiselm.capture.qa`, label **LouiseLM QA**, and separate app storage and
Android Keystore identity. Debug and release package IDs remain unchanged.
No second Android user or Google account is required.

```sh
./gradlew test lint lintQa assembleDebug assembleQa
# Verify this exact APK before installing; never substitute app-debug.apk.
apkanalyzer manifest application-id app/build/outputs/apk/qa/app-qa.apk
adb -s DEVICE_SERIAL install --user 0 app/build/outputs/apk/qa/app-qa.apk
```

The package check must print `dev.louiselm.capture.qa`. Install without `-r`
for a fresh fixture: an existing QA installation must not be overwritten or
cleared without deciding whether its data is disposable. Open **LouiseLM QA**,
verify it is unpaired with zero recordings, and pair only to the disposable
QA receiver. Preserve the original app, its data, and the production receiver.
This bypasses the need for secondary-user enrollment; it does not repair an
OEM setup-wizard failure. Run the same physical acceptance cases below.

`test` includes pure JUnit tests and Robolectric Activity/View/lifecycle tests
on the JVM; no device is needed for those tests. Activity fixtures retain
Android 14/API 34 physical-regression coverage and exercise receiver permissions
on Android 17/API 37. They use isolated app storage, a shadow recorder, and
separately controlled background/UI queues. Run from a complete repository
checkout: the bundled-question tests use the shared
`tests/fixtures/grok_ask_user_question.json` fixture outside `android/`.
Robolectric is pinned to 4.18.1
for API 37 support; its SharedSecrets module export applies only to JVM tests.
Run just that regression with:

```sh
./gradlew :app:testDebugUnitTest --tests dev.louiselm.capture.MainActivityTest
```

Kotlin warnings and Android Lint warnings/errors fail the build. Narrow exceptions
document receiver SPKI trust and checked credential persistence.
CI uses JDK 25 and runs `test lint lintQa assembleDebug assembleQa`, then checks
the packaged QA application ID;
physical checks remain necessary for hardware, pairing/Keystore and real
background scheduling. Development rules are in
[AGENTS.md](AGENTS.md).

Tap **Scan QR code** to allow the camera. Point it at the code in Neovim.
CameraX shows a live preview inside the protected window. Bundled ML Kit
reads QR codes on the phone. Frames are never saved or uploaded. Back,
pause and lock stop scanning. If Android stops asking, allow Camera under
**App settings** → **Permissions** and scan again.

Pairing and uploads use HTTPS with
the stable receiver public-key identity carried by the version-2 one-time QR;
routine TLS certificate renewal with that key remains trusted. The long-lived
device credential and receiver identity are encrypted by Android Keystore.
WorkManager retries only network, timeout, rate-limit, and server failures.

On Android 17+, Pair, Sync, and Refresh request Nearby devices permission for
direct access to the private receiver. Denial or revocation leaves offline
recording available. Grant access in app settings and retry the receiver action;
background uploads stop with an actionable failure while permission is missing.
The permission flow is framework-tested; physical Android 17 receiver access,
QR scanning, and recording have not yet been verified.

App data opts out of Android backup. Android 12+ extraction rules explicitly
exclude all app storage domains from cloud backup and device-to-device transfer,
including recordings and device-bound pairing credentials. Older devices retain
`allowBackup=false`. The packaged policy is regression-tested; OEM transfer
behavior has not been physically verified. See
[Android backup rules](https://developer.android.com/identity/data/autobackup).

Configure one private receiver profile before running
`:LouiselmPhone`. The receiver refuses pairing while it is loopback-only.
The Android app does not support version-1 exact-certificate pairing offers.

Each pending capture records its receiver-key owner separately from the
immutable audio and capture manifest. Captures made before pairing remain
unowned until the first-pair confirmation states their count. Scanning a QR
with the same receiver identity offers **Update address** or **Renew pairing**.
When the pinned laptop confirms it no longer knows this phone, choose **Pair
phone** on Home. Scan a new code for that laptop and confirm **Renew pairing**
directly. The pairing check posts the device ID and version 1 with the bearer
to `/v1/pairing-status`. Only HTTP 200 with the exact body `unknown_pairing`
means both are absent. A partial match, unavailable registry, older service or
connection failure cannot trigger this shortcut.
Update address verifies `/v1/health` through the existing pin and changes only the
endpoint, preserving the device credential and queue. After revocation, scan a
fresh QR and choose Renew pairing: it exchanges the one-use offer for a new
credential and immediately retries pending uploads without moving ownership or
changing original recordings/capture IDs. A rejected or expired offer leaves
the saved pairing and recordings unchanged. Back cancels the confirmation.
Moving pending captures to a different receiver identity requires a separate
confirmation that states the affected count; reassignment resets upload retry
state but never changes or removes the original audio or capture UUID.

With pairing and network permission in place, saving a recording schedules
its upload even if the capture screen closes before you see the confirmation.
WorkManager waits for connectivity. If the app stops between saving and
scheduling, reopening the capture screen restores missing work for the paired
receiver without replacing an existing retry.

**Settings** → **Recording uploads** shows the endpoint, pending count and oldest age, last
successful sync, and the latest actionable upload failure. **Sync now** remains
the manual WorkManager retry path.

The receiver accepts recordings up to 20 MiB. If a recording exceeds that
limit or the receiver returns HTTP 413, the phone keeps the original and
shows its UUID under **Latest failure**. It still counts as pending and needs
attention. Later recordings can sync. Neither **Sync now** nor a restart
resends the rejected recording to the same receiver. Moving the queue to a
different receiver resets the rejection, and the phone checks the size again.
For long sessions, stop and save shorter recordings separately.

## Phone-control workspace

Phone control requires an already-paired receiver that supports the phone-control
protocol. For the computer settings and enrollment groups that enable Send,
see [Send from a personal desktop](../capture-service/README.md#send-from-a-personal-desktop).
Use the matching receiver, Neovim plugin and phone build. Update the
receiver and its local command first, then the plugin, then the phone.

1. Open `:LouiselmPhone` and choose **Pair phone**. On the phone choose **Set
   up access** and scan the QR code. Check the address and the destination of
   any waiting notes before confirming. The QR works once for up to ten
   minutes, even if you close the view. Pairing grants no Session access.
2. Select the phone by name and pairing time. Stop if uncertain. Use the
   arrow keys and Enter to review folders, Agents and permissions. Space
   toggles a choice. The starting folder is Neovim’s working directory.
   **Read content** is required. Approval covers current and future Sessions
   in those folders for the selected Agents. Actions are off by default.
   To allow them, select **Operate Sessions** and add
   `phone_control = { enabled = true },` to the owning editor's `setup`.
   Choose **Continue** to review. Press `s` to start the two minutes. On a paired
   phone open **Settings** → **Phone access**. Tap **Continue** once.
3. Compare all eight digits on the unlocked phone and laptop. Only for a
   match, type `approve` and press Enter in Neovim. Type `refuse` and press
   Enter for a mismatch. Esc cancels an active offer. Closing the window or
   losing focus clears its private display. After a lost reply check the
   selected phone on the laptop before starting another offer.
4. Keep the phone unlocked. It checks automatically and opens reading before
   showing **Ready**. Tap **Open Sessions**. After a disconnect, return to
   **Phone access** to check the saved request.

If the laptop service restarts, tap **Refresh** on the phone. Choose the
Session again. The next action needs a new unlock. Check the history of any
pending Send before trying another one.

If the phone shows **Set up access** but the laptop still lists an approval,
tap **Set up access**. In `:LouiselmPhone`, select that phone and choose
**Set up access again**. Review the previous choices and continue from step 2.
Compare the new codes. The old approval stays in place until you approve
the replacement.

To remove access, choose **Turn off Session access**. Type `off` and press
Enter. Refresh on the phone and check that live Sessions and offline copies
are gone. Uploads and pairing are kept. **Forget phone** requires typing
`forget` and ends both pairing and Session access.

With **Read content** (`read`) approved, unlock the phone and open **Sessions**. You can read without another prompt. The separate Android
Keystore read key only works while the phone is unlocked. It can read
authorized Session content (including conversation, queue and action evidence),
mark the exact displayed live answer as read and request voice transcriptions
(including retry and cancel). It can never Send, answer, stop, change a
queue or settings, or create a Session.

If the app says your phone’s keys are still locked, lock the phone and
unlock it with your fingerprint or PIN. Reading retries automatically.
Keep your existing pairing.

To send a prompt, answer a request, stop a turn, change the queue or settings,
or create a Session, also approve **Operate Sessions** (`operate_sessions`).
The first action asks for a strong biometric or your device credential.
This opens an Act period with a temporary signing key. The phone reserves no
action identity until the proof succeeds. Cancelling, failing or timing out
does not submit an action and keeps typed text. The status shows **Fingerprint
needed to act** before the first action and the time left after authentication.
Individual acting requests use the working key without another prompt.

Phone drafts, selected context, offline copies and voice metadata need only
the unlocked phone. They provide no online acting authority. Screen-off
discards read authority and decrypted content but not an established Act
period. Its key is process-only. The period ends five minutes after the last
admitted real interaction signed with the Act key, one hour after opening or
at app process restart. Read-key traffic and background polling cannot extend
it. **Lock actions**
discards the Act key immediately and requests the exact period end on the
computer without locking reads or drafts. If ending cannot be confirmed
(for example offline), the computer's original deadlines still bind; work
already admitted is not cancelled. A cut controller must be selected and
reviewed again; it is never silently retargeted. **Refresh** reopens read
authority without prompting. Disabling workspace access on the computer leaves
capture pairing and recordings intact. Forgetting the phone also revokes pairing.

Neovim connects to the local service after setup. By default, you can
list and open approved Sessions on the unlocked phone. You can read a
pending request and keep local drafts. When you see “Read only. Reply in
Neovim.”, answer in the editor. An existing Act period cannot override
this setting. To act from the phone, add
`phone_control = { enabled = true },` to that editor's `setup`, approve
**Operate Sessions** on the computer and authenticate on the phone.
Pairing alone allows capture. It grants no Session access.

Home lists live Sessions in the approved project and Agent scope,
even without Attention. The phone checks every page across editors before
sorting the list. Errors come first, followed by permission requests, unread
answers, other warnings, work in progress and idle Sessions. A red card
means an error or **Usage limit reached**, even with an unread answer.
Yellow cards distinguish **Permission needed** (key), **Unread answer**
(envelope) and temporary states. Blue means work in progress. Green means
the Session is idle and ready for more work.

Each card shows the state, project, name and a short ID starting with the
Agent. Tap the copy button beside the name or ID to copy the full value
without opening the Session or reading its answer. A disabled button means
that field is missing or incomplete. Tap elsewhere on the card to open it.

With **Operate Sessions**, swipe a card right and tap **Close**. Review any
work that would stop. The result appears above **Record a note** even at
the bottom of a long list. A confirmed close clears automatically. Use
**Dismiss message** to clear a refusal or an uncertain result. Dismissing
the message leaves **Action history** intact and never sends Close again.

The list refreshes while visible. Tap the circular arrow (**Refresh**) to check
again. Use Back or the **Sessions** arrow to return from a Session. Refresh never extends an Act period.
Open **Settings** for **Action history**. **Lock actions** stays
available while an Act period is open.

**No open Sessions** means the running editors have no live Sessions in your
scope. A separate message tells you when Neovim has stopped, the laptop is
unreachable or the list is out of date. If an editor cannot check a Session's
project folder, the phone warns you and omits that Session. Other Sessions
in scope remain visible. Try **Refresh** after restoring the folder. A
disconnected editor or ended Session never redirects you to a replacement.

Open a row or tap its notification to read the current request or newest
answer. Back or **Sessions** returns to the list without answering. A
disconnected or replaced controller or an ended Session never redirects you
to another Session. Scroll up from the answer to see your last message on
the right. Tap a tool count to see the calls, then tap a call for its output.
The count flags failures and shows active work. Tap **Thinking** to read
the Agent’s thinking when available. It stays out of **Add to draft**.
Encrypted Saved copies keep the same collapsed rows. Opening these rows
does not acknowledge an answer.

The Agent’s name appears above its replies. Live and saved
answers show headings, emphasis, lists and code. In Markdown tables, each
row becomes a group of labelled values so long cells can wrap. Links show
their address as text. You can select and copy what you see. **Add to draft**
keeps the original Markdown. Truncated answers and unsupported or unfinished
markup stay plain. Expand **Earlier messages** when present to read the
rest of the page.
**Load older messages** fetches more history when available. The phone keeps
up to 500 entries and reports any gaps after a refresh.

An unread answer counts as read when any part of the intact answer appears
in the foreground on the unlocked phone. Even for a long answer, you can
go Back without scrolling to the end or replying. A notification, an offline
copy and older or truncated messages leave it unread. Permission requests
stay pending. If the connection drops, the phone tries again after one
second, then after two more seconds. It only retries while the same answer
is visible and the phone is unlocked. It stops if the receiver refuses.
The phone checks with Neovim for the updated state, even if the reply was
lost. Reading in Neovim updates the next fresh list.

While the Agent works, tap **Stop** beside **Reply** or **Send** and confirm.
Changes already made stay in place. When the Agent confirms cancellation,
the phone shows **Stopped** and a **Paused** count if messages are waiting.
Tap **Continue** below those messages to resume them. With no waiting messages,
the phone says **The Agent stopped.**

The three-dot **Session menu** also offers **Stop Session**. Use it to stop
a pending replacement even after the original turn ends. The menu includes
**Keep offline** and **Details and settings**. Details shows the controller
and Session IDs, queue availability, voice routing and copy guidance.
If content is missing or hidden, one notice appears above the conversation.
Open a tool group to see which tools are marked **Shortened**.
Rotating the phone silently reopens the same authorized live Session and
restores its loaded history and scroll where possible. Draft text and Submitted
message cards reload from encrypted local storage. Rotation never resends
a message or continues a pending replacement.
The selected live Session also shows the Agent-confirmed Model, reasoning effort
and access mode when advertised. With Read content and Operate Sessions, use
**Change settings** while the Session is idle to select an advertised value and
tap **Apply**. Change the Model first when choosing an effort for that Model;
the next selection uses the Agent's refreshed choices. A change stays pending
until the Agent confirms it and Neovim records the result; the Session then
updates automatically. Values are unavailable while the result is unresolved.
An unknown outcome is not resent: inspect action history and refresh after a
proven no-effect fence. Unavailable values remain
unavailable, and Agent access mode does not override LouiseLM permission policy.
**View last turn settings** shows the values retained when the most recent turn
was dispatched, even if the current settings have since changed.

In an ordinary live Session, **Read content** shows pending requests above
the conversation. To respond, you also need **Operate Sessions** and an Act
period. For a complete, current request, review your response and tap **Answer**.

- For a permission request, choose one of the offered options.
- For a question set, choose one or more options as allowed for each question.
  You can add notes.
- For a plan, choose **Approve**, **Request changes** (with optional feedback)
  or **Abandon**.

The first valid response from the phone or desktop wins. Incomplete or
shortened requests, history entries and offline copies are read-only.
See the [Answer formats](../docs/phone-control-wire.md#signed-request-and-first-payload)
for details.

The phone retains the original Answer identity and checks it with fresh Read
authority if the reply is interrupted. An unknown outcome is not resent; another
attempt requires proof of no effect and a fence, followed by a fresh review.
Owner acceptance confirms its local response, not delivery to the Agent.
Background refresh does not extend either authority period.

Open the Sessions menu for **New Session**. It appears when an editor allows
Operate Sessions, even before a project is available. If several Neovim windows
qualify, choose one first. Tap **Project** or **Agent** to see the choices.
Check the full path when two folders have the same name. **Load more** shows
more projects. Back returns to the choices you made, then closes the sheet.

On the laptop, check `:pwd` in the project directory and run
`:LouiselmPhoneProject`. Choose the approved folder if several cover this
directory. Review both paths and press Enter to offer the exact project, or
Esc to cancel. Repeat once per project. Approving a folder never scans its
children. Reopen **New Session** or tap **Try again**.

Run the same command to withdraw a project from that folder. This affects
all phones with Operate Sessions under that approval. A second approved
folder can still offer it. Existing Sessions and phone access stay in place.
The command requires the updated capture service and a fresh Neovim setup.

The phone remembers the project path and Agent from the last confirmed
creation in encrypted local storage for this pairing. It suggests them only
when the computer still offers both. Otherwise it fills in single choices.
Only **Create Session** starts a Session. The app opens that exact Session.
You can do this even when the Sessions list is empty.
The computer checks the project and Agent again. An uncertain creation stays
protected against retries. Physical Keystore and authentication acceptance
is tracked in `louiselm-qbr.12.22`.

The Session composer offers one **Send**. When the Session is idle, Send works
normally, with a review if there is selected context or a chosen destination.
While the Agent works, a hint above **Send** names both choices. Send opens
one review with the typed message. The same review opens while an earlier
interruption is being handled. Each choice has one short
line. **Add to queue** goes behind current work and
earlier messages. **Stop current work and do this next** pauses waiting
work until **Continue** and keeps changes already made. Only the new
message goes next, after the Agent confirms cancellation of that turn
and the computer rechecks permission. An unavailable choice shows its reason
in the same place. Open **Details** for the exact target, current work, turn
IDs, selected context and the full effects of each choice. The reserved
interruption can still be available with 20 ordinary messages waiting.
An ordinary append can still be available with an interruption in progress.
If neither can act, Send is disabled with the reason above it. Plain **Stop** leaves your text in the box.

If the phone still shows the page from before your last Send, the review
checks the current work first. Neither choice can act during that check.
If the Agent has finished, review the box and tap **Send** again.
If the computer confirms that a Send cannot run, the phone checks the Session
and puts the text back in an untouched box. A newer edit stays in place.
The previous message keeps its own copy. Nothing is sent again automatically.

The choice is the confirmation; closing the review does nothing, and a changed
Session, turn, queue or message requires a new review. Opening the review
does not ask for a fingerprint. The selected action opens an Act period only
if needed. Cancelling or failing Act authentication leaves the message in
the box and records no action. After proof succeeds and the review is still
current, the phone saves an encrypted copy of the exact
reviewed text and stores a private, payload-free operation identity before
sending. It checks retained owner evidence while the app is open with read
access. A lost response is not confirmation, and reopening never resends.
Retrying an uncertain attempt requires owner evidence that the original had no
effect and was fenced, followed by a Session refresh and review.
The phone can retire local pending identities after a confirmed outcome and
the required draft or review checks. Unresolved actions and ambiguous removed
history remain protected. Workspace action history and the computer's
permanent replay guards are retained separately.

**Stop current work and do this next** uses the existing Stop-and-send action:
it reserves the reviewed message (outside the ordinary queue) and stops the
exact turn; stopping does not undo changes. The replacement is dispatched only after
cancellation is acknowledged and a separate authorization succeeds. If the
first reply is lost while the same Act period and Session remain open,
the phone checks the original action and matching reservation before proceeding;
it does not resend the first action. The checks can resume after a brief app
switch. Screen-off clears the pending continuation, not the Act period. Ending
the Act period, Activity destruction or a changed Session identity also
prevents automatic continuation.
Refresh Sessions and inspect action history and the reserved replacement before
deciding what to do.
Cancellation acknowledgement alone does not confirm replacement delivery.
When the replacement finishes normally and the queue is empty and certain,
the next Send goes straight to the Agent.
Older waiting messages, including ordinary Sends added during cancellation
or pause, stay paused until an explicit **Continue**.

After an ordinary Send the **New message** box is empty. The phone shows
**Sending…** until the computer answers, and Send stays off for that moment.
Normal progress needs nothing more: the conversation shows your message, and
the waiting list shows a queued one. The microphone stays in the message box.

If the result is still unknown after about six seconds, if the Send was
refused or interrupted, or if the Session is no longer live, the exact reviewed
message and context appear in a read-only **Previous message** card with a
status and the next step. After **Stop current work and do this next** the card
appears at once and follows each step. **Saved** lists every retained copy. Typing there creates a separate local edit. **Not sent yet.
Saved on this phone.** confirms a successful local save. **Clear text** clears
only that edit and its selected context.

If the Agent confirms cancellation or ends a Send with an error such as a
usage limit, you can send a new message. This also applies to a queued
Send or a replacement. The earlier message may have run. **Send again**
copies it into an empty box for review. Only **Send** submits it. **Drop it**
removes the saved copy after confirmation.

**Copy to box** copies the previous text and context into an empty **New message** box,
without sending anything or changing the previous outcome. **Remove saved
copy** removes just that local text; it does not cancel the previous send,
change action history, remove the new message, or make another Send safe.
If the phone cannot identify the previous send, the message may still
run. You can confirm **Remove saved copy**. The phone keeps a marker with
no text. Send stays locked for that Session on this phone, even after a
restart. Check the original Session on the laptop.

An unavailable **Send** has the reason immediately above it. A known queued
or dispatched message need not block a new ordinary Send. The interrupting
choice still needs a stoppable turn and no pending replacement. An unknown
previous result blocks affected sends, even after copying or removing the
saved copy, clearing the box or typing new text. A stopped/error Session also
reports that it is not live. **Check previous send** shows only the affected
message’s retained text, a short status and a next step. When the phone
can isolate one missing record, **View send history** on the saved message
opens the same read-only view. **Check previous send** stays beside the reason
Send is unavailable, even with a long edit.

Missing history tells you neither whether the message arrived nor whether
the Session ended. The phone shows the last known Session state separately
when it can match the exact Session. If a refresh fails after you’ve seen
the result for one action, the view keeps that last result labelled. Check
the original Session on your computer. Do not resend while the result is uncertain.
Open **Details** for selected context and the exact action records, including
the linked stop and replacement actions. Opening and refreshing history
use read access.
Only authoritative proof of no effect and a durable fence can make a new
review of the earlier send safe. Removing a saved copy leaves its history and
uncertainty intact.
For different work, explicitly choose another live Session and review the
message there, subject to the existing authority and independence guards.

Only exact completion evidence clears a submitted copy automatically.
For a replacement, the computer records when the replacement turn finishes.
Cancelling the previous turn or removing the reservation cannot prove that
the replacement finished.

Waiting messages appear in dashed bubbles below the work status. The heading
names the Agent and shows the count. The first message says **Runs next**.
Once the Agent gets a message, its queue bubble disappears. You can still
see the message in the conversation when its history is available.
For a longer list, tap a two-line preview to read more or **Show … more**
to reveal the remaining messages. Tap the three dots on a waiting message to
cancel, move or replace it. A read-only Session shows the messages without
these controls.

A blue outline marks a replacement while the Agent stops. The other messages
stay paused. If the phone says **Check this message**, check in Neovim before
sending it again. The phone never resends it automatically.

**New message** stays at the bottom. Scroll inside the panel to review a
long draft or a warning while **Send** stays above the keyboard.

Tap the three dots and choose **Replace**. **New text for waiting message**
is saved on the phone, independently of the composer. **Not sent yet. Saved on this phone.**
acknowledges the local edit. Replace reviews the exact waiting entry and queue
revision. It cancels that entry and admits a new frozen message in
the same position, never modifying active work. A cancelled Act prompt keeps
the text and creates neither an action nor a submitted copy.

Once a Replace action is tracked, its exact reviewed text and source appear
in a read-only **Previous change** card, separate from the empty next box.
Acceptance is not completion; the card reports the known result or uncertainty
from the exact action evidence, not from whether the waiting entry is visible.
**Recover queue replacement** and **Saved** reopen both the previous
change and any newer text after restart or screen-off, even for a vanished
entry. **Close** leaves the waiting queue unchanged. If that entry is still
waiting, open its Session, tap the three dots on that message, tap **Replace**,
match the Entry ID and saved text, then tap **Replace** again. Recovery never retargets the change.
**Copy to box** copies into an empty new-text
box without acting. **Remove saved copy** removes only the previous saved
text, not its action history or uncertainty guard. If the original action
cannot be identified, the phone keeps the copy. **Clear text** clears only the
next edit. Exact confirmed completion clears only its own submitted copy,
never a newer edit (even if the text matches). Check unresolved queue changes
in action history or on the computer; editing text does not authorize a retry.

**Your feedback** and **Your notes** save on the phone for the original plan
or question. Choose the plan response or question action explicitly. Once an
answer is tracked, the text it includes moves to a read-only **Previous
feedback** or **Previous notes** card with the last known outcome. Acceptance
confirms a response write. Exact completion clears only the submitted copy.
Newer edits and notes omitted from the response stay in their own boxes.

**Copy to box** fills an empty box locally. **Remove saved copy** deletes
only that text from the phone and leaves the original action and its history
intact. Check an unresolved answer in action history. Retrying requires proof
that the earlier attempt had no effect and cannot run. **Saved** reopens
the previous text and next edit after restart or screen-off, with the original
plan or question identified even if the target has disappeared.

In all three recovery editors, **Close** sends nothing. New notes and feedback
stay separate from the earlier answer. Saving runs in the background. Check
for **Not sent yet. Saved on this phone.** after editing. If the box already has
text, select and copy the previous text directly to keep your edits intact.

All editors share the composer’s encrypted storage and limits. The action
journal carries the text record IDs and ciphertext revisions.

### Saved

Open **Saved** from the Sessions menu on an unlocked phone, even offline.
**Drafts**, **Offline** and **Voice** show how many items are on this phone.
The first tab with work opens first. Back from an item returns to that tab.
Drafts include question notes, plan feedback and queue edits. A draft can
outlive a Session. Opening a draft leaves it unsent.

Swipe right and tap **Delete**, or hold a row and select several in one tab.
TalkBack offers **Select** and **Delete** on the row. Swipe a locked row to
hear and see why it is locked. Unsent text is locked only while the phone
still checks a send of that exact version.

A row marked **Submitted** is a copy of text you already sent. Deleting it asks
for confirmation and has no Undo. It does not cancel the send or undo work. If
the phone cannot identify the send, **Send** stays locked for that Session.

The item says **Removing** while the phone deletes it. TalkBack announces
the change. You can leave a laptop refresh running. If removal fails, the
phone shows the reason. Check the item before trying again.

While the phone has read access, it checks earlier sends even after the
Session ends or the phone gets a new approval. A confirmed completion clears
the exact submitted copy. Open a retained message to check the result.
**Remove saved copy** deletes only the local copy. The action may still run.
Its history and the guard against a duplicate send stay in place.

For drafts and downloads, **Undo** restores the last group, including context
and bookmarks. It lasts about eight seconds, longer with some accessibility
settings. Opening another item, changing tabs, deleting again, leaving the
screen or locking the phone ends Undo. Restarting never undoes a deletion.

The phone keeps a copy of each Session you open, so you can read it offline.
Copies without a bookmark are removed after 30 days.
Tap a bookmark to keep an offline copy or release it. Change the limit in
**Settings → Offline storage**. Use **More voice recordings** to load another
page. If a store fails, the others remain available. Try **Retry loading saved
data**. Ordinary notes and upload status stay on the capture screen.

The composer keeps a separate phone draft for each receiver and exact
controller/Session. Tap **Reply** to open the saved draft, keyboard and
Session voice input. Typing or dictating leaves the message unsent.
In a read-only Session, use **Saved** to edit a local draft or work from a
saved copy. Its independent local key needs only an unlocked device, including
in airplane mode.
Edits save in the background. Screen-off encrypts any outstanding composer
edits before clearing the editor; their ciphertext is saved before the next
local-data load. Wait for saving to finish before leaving the app.
A failed save keeps the last saved version
and reports that the current edit was not saved. Each submitted snapshot is
stored separately under the same local draft key, alongside any next draft;
both survive app restart and screen-off. Unknown outcomes retain the submitted
copy and its pending identity. If local cleanup fails, the phone reports it
and checks again while authorized. **Clear text** removes the unsent
message only. At most 128 saved records (including submitted copies),
8 MiB per record and 64 MiB total are retained; sending needs room to retain the
reviewed text before transmission, and freeing space requires a discard.

Open **Reply** to see the plus buttons beside live messages. If a permission
request has the bottom button, **Reply** is in the Session menu. Read-only
and offline views keep the plus buttons available for local drafts.
Use a plus button (**Add to draft**) to freeze
that entry and its source in the current draft. Later refreshes and removal of a
downloaded copy do not change the selection. **Saved** reopens saved work
offline, including work detached from a missing or revoked source. Detached
context can contain sensitive excerpts. Tap **Use in another Session** to
choose an authorized Session. Review the text and context before sending. When a draft includes
context, the phone displays the complete text and selected excerpts as they will
be sent, including their source labels. The complete Send is limited to 4095
UTF-8 bytes. Reopening or changing computers never resends an uncertain action.

Drafts use a device-only wrapping key separate from downloads, pairing and online
keys. There is no separate authentication prompt, idle deadline or absolute
deadline for local data. A temporary key error leaves drafts in place; use
**Retry loading saved data**. A selected Session still shows its composer, but
editing is disabled if its saved data cannot be opened safely.

This is a clean break for both dev.louiselm.capture and dev.louiselm.capture.qa:
drafts encrypted with the former per-operation key are unreadable, just like
drafts whose current key is permanently lost. The app asks before deleting the
affected draft records and resetting their key. Cancel keeps them untouched.
Original recordings, voice associations and pending action identities are separate.

### Session voice recordings

Open an authorized Session on the unlocked phone to record a voice instruction.
A Session marked “Read only. Reply in Neovim.” has no voice recorder. **Record a
note** on the Home screen always works.
The screen discloses the phone → paired computer → OpenAI transcription
route. **Stop voice recording** saves the original locally and requests
transcription through the paired computer when the configured capability and
current read authority permit it. Read content authorizes submission,
cancellation, explicit retries and results without an Act period.
Unavailable and offline requests remain pending until read authority is available. No recording,
playback, reconnect, or transcription request sends a Session prompt.

Locking the phone or leaving the Activity stops an active recording. On the
unlocked phone, **Saved** shows each recording's Session name,
date, duration, status and any saved preview. Tap the row, then **Details**
to review the recording UUID and the original receiver, project, Agent,
controller and Session identifiers. Interrupted recordings ask whether to
request transcription or keep them without requesting transcription.
Keeping an original does not prevent explicitly requesting transcription later.
The list works offline after restart and can play a saved original; playback stops
when the app backgrounds or locks. A recording exceeding 20 MiB remains on the
phone but cannot use the transfer route. A failed or incomplete capture
is retained and reported; an unfinalized audio container may not be recoverable.

A damaged **Record a note** file is shown on the first screen and under
**Settings › Recording uploads**. It stays on the phone until you tap
**Delete damaged recordings** and confirm.

Session voice originals use the existing capture storage format in a separate
local collection, outside ordinary thought uploads and draft/cache quotas. Their
associated source and draft revision are encrypted with an independent device-only
key, so resetting a lost draft key does not delete the recording association.
Local metadata access requires an unlocked device, independently of the draft
key. Android 15 and later enforce unlocked-device use in Keystore for voice
metadata; on earlier Android releases the existing voice key is retained and the
store checks the device lock, avoiding loss of recording associations.

Delete a Session recording only if you no longer need it. This phone may hold
the only copy. Confirm once for the selection. There is no Undo. Recording,
saving, uploading and transcription block deletion. Deleting here leaves
laptop history and independent drafts alone.

With current workspace read access, **Saved → ⋮ → Laptop voice history** reads
already archived recordings within the current Read content grant. It labels
the original controller, Session, project and Agent, even if that Session has
ended. A result fills its original draft only if the exact recorded revision is
still present, empty and untouched. Otherwise choose a currently authorized
Session and explicitly **Insert transcript** or **Replace draft with
transcript**. Review and edit the device-local draft before any Send; the
archived audio and original transcript remain unchanged. History requires an
online receiver and is unavailable when read authority ends.
The phone checks laptop history for older requests when it reconnects.
Open a failed recording in **Saved → Voice** to see why it failed. **Try again**
starts a new set of attempts on the laptop. Cancellation stops retries.
If the laptop refused the upload or the Session ended before acceptance,
the phone stops trying. The same applies to a recording made before the phone
knew its Session's Agent and project, and to a cancelled recording that the
laptop never received. You can delete these phone copies. If the phone
cannot open the sound, it may be lost. Open the row to review the warning
before deleting the copy.

Finish recording before discarding its draft.
Clearing a draft in the Session composer requests cancellation of its voice
job. This needs an active connection and permission. Deleting the draft from
**Saved** only removes the local draft. An in-flight result can still
arrive in history without recreating the discarded draft.
Review the original in bounded pages. If the entire transcript and its selected
context cannot fit the available draft storage, Insert and Replace leave the
draft unchanged and explain the limit. To send the transcript, review the
draft in the selected Session and tap **Send**.

### Saved offline copies

Opened Session pages save automatically while the phone is unlocked; no
separate cache authentication is needed.
**Keep offline** downloads the available older pages for the selected Session.
Each saved page shows the same notices and tool labels as the live view.
If the download stopped early, the last saved page says that older messages
were not saved. A failed refresh leaves the previous copy in place.

Use **Saved** on the unlocked phone to read without a computer or
network connection. Each copy shows its original computer, controller and
Session, its last successful refresh and a stale-state warning. A saved copy is
not authority to operate a live Session, including after a Neovim restart.
Copies use a device-only download key, separate from pairing, phone-control and
draft keys. Its Keystore wrapping key requires an unlocked device without a
separate user-authentication requirement. Local access has no idle/absolute
timer and decrypted presentation is cleared on screen lock or Activity
destruction. Screen-off also drops the local and read keys. Unlocking the phone
silently reloads the selected Session, offline copy or detached draft and
restores its scroll position, including loaded conversation history when still
available. Brief app switching hides protected content and turns off
[temporary screenshots](#temporary-screenshots). Text explicitly copied out
cannot be recalled. The upgrade discards old-format downloaded copies, including
pins, and saves them again from current authorized reads.

On Android 12–14, unlocked-device Keystore keys can be lost when a secure screen
lock is removed and can temporarily be unavailable after some biometric unlocks.
Use your device credential to unlock normally if access fails; LouiseLM retains
drafts until confirmed key-loss deletion.

The default download limit is 512 MiB, adjustable from **Saved**, and
the limit is 200 Sessions including kept copies. Unpinned copies expire 30 days
after opening and are evicted least-recently-opened first as space is needed.
Kept copies do not expire or get evicted routinely; unpin or remove them, or
raise the byte limit, when needed. While the app is foregrounded and connected
with the phone unlocked and current read authorization active, it refreshes kept
copies without resetting their open age or renewing online authority. A failed or oversized
refresh keeps the previous copy and
marks it out of date. The workspace warning reflects the retained incomplete or
out-of-date kept copies, independently of routine live Session updates.
**Saved** shows the status of each saved copy. An unreadable copy can
be removed after confirmation; retry a temporary key-access failure first.

An observed authenticated workspace revocation or a different paired computer
removes the affected downloaded copies, including pins. A network failure alone
does not, and a disconnected phone cannot learn about a remote revocation until
it reconnects. Same-computer endpoint changes retain copies. Drafts, selected
draft context and original recordings are separate and are not removed with a
downloaded copy.

## Attention notifications

Home lists live Sessions you have permission to read. A notification opens
the original Session. If it has ended, the phone says **This Session has
ended.** The alert cannot open a recorded result or dismiss editor Attention.
Use Neovim for recorded results and dismissal. Saved drafts, offline copies
and recordings stay in place. Home ignores any old inbox cache.

**Upgrading an inbox build.** Update that app before it contacts a receiver
without `GET /v1/attention`. Older inbox builds treat the empty 404 as an
operator error. They can leave old cards on screen, cancel alerts and block
notifications for that pairing. The block survives an app update. If this
happened, renew the pairing and enable notifications again. The receiver
still accepts uploads. Old dismissal and recorded-answer requests fail as
unsupported and change nothing. Builds that already open directly on
Sessions and use private wakes do not need a new pairing for this change.

### Set up push notifications

A push goes from your laptop through Google Firebase to your phone. You use
your own Firebase project, so nobody else can send to your phone. It is free
and needs no payment card. Alerts never contain Session text.

You need app 0.2.0, Capture 0.3.0 and a phone with Google Play services.

1. In the [Firebase console](https://console.firebase.google.com), create a
   project. You can turn Google Analytics off.
2. Add an Android app with the package name `dev.louiselm.capture`. Download
   `google-services.json` and skip the other steps on that page.
3. Open the same project in the
   [Google Cloud console](https://console.cloud.google.com/iam-admin/serviceaccounts).
   Create a service account with the role **Firebase Cloud Messaging API
   Admin**. Create a JSON key for it.
4. Put both files on your laptop, outside any Git checkout. Protect the key:

   ```sh
   chmod 600 ~/.config/louiselm/firebase-sender.json
   ```

5. Add this to `~/.config/louiselm/capture.env` with full paths:

   ```sh
   LOUISELM_ATTENTION_ENABLED=true
   LOUISELM_PUSH_ENABLED=true
   GOOGLE_APPLICATION_CREDENTIALS=/home/you/.config/louiselm/firebase-sender.json
   LOUISELM_FIREBASE_APP_CONFIG=/home/you/.config/louiselm/google-services.json
   ```

6. Restart the service: `systemctl --user restart louiselm-capture.service`.
   If something is wrong with the files, its log says which one to check.
7. On the phone, open **Settings → Notifications** and tap **Enable
   notifications**.

The sender key can send to your phones. Never share it. It stays on the laptop.
The phone receives only the values from `google-services.json`, which Google
[does not treat as secret](https://firebase.google.com/docs/projects/api-keys).

If the app says **Set up your laptop first**, the laptop has no usable settings
or runs an older Capture. Fix it and tap **Try again**.

If you limit the Firebase API key to certain Android apps, allow the package
`dev.louiselm.capture` with the SHA-1 of the published signing certificate,
`DF:26:A4:90:73:E7:14:4D:1A:64:A6:CF:FA:68:17:3E:84:3C:45:A1`. An app you built yourself has
another certificate.

The QA app `dev.louiselm.capture.qa` needs its own Android app in the project.
One `google-services.json` can hold both. Follow the [reviewed QA provisioning
procedure](https://github.com/euri10/louiselm/blob/main/infra/firebase/README.md#side-by-side-android-notification-qa)
for the maintainer's project.

### How it works

1. Pair the app to the private receiver, with its notification endpoints enabled.
2. Tap **Enable notifications**, allow Android notification permission (API 33+),
   and allow Nearby devices access when required (API 37+).
3. Keep Tailscale connected while registration reaches the receiver. The app asks
   it for the Firebase settings of its own package, starts Firebase with them
   and saves them, so Android can later start the app for a message.
   Settings then says **Notifications are on**. Use **Open notification settings**
   to change the sound or turn them off. If Android blocks them, Settings says so.
4. Trigger a real eligible Attention transition, then background the app. Expect
   only **LouiseLM needs your attention** and fixed generic text. Tap it to open
   the originating Session. The phone must be unlocked with approved Read content
   access to that project and Agent. Reading never authorizes acting.

Firebase auto-registration is initially off. Only a successful in-app opt-in and
paired installation registration enable SDK background maintenance. When the
laptop moves to another Firebase project, the app first leaves the old one. If
that project no longer answers, it moves on after five tries. A registration refresh updates
that paired device via authenticated `PUT /v1/attention/installation` with `{"fid":"..."}`; pairing changes
unregister messaging, delete the old Firebase Installation ID (FID), and invalidate old wake references. WorkManager performs
network-constrained registration and wake retries with backoff. It fetches
only opaque references from the paired receiver. It never fetches Session
content or marks an answer seen. A generic alert appears even before this
lookup finishes. Once resolved, simultaneous Sessions have separate alerts.
An early tap on a combined wake asks you to choose a separate alert. An
expired reference cannot open a replacement. Open Sessions to find current
work if the 24-hour notification reference has expired.

Reading an answer on the phone or in Neovim clears its alert when the open
app next confirms the change with the receiver. If the app is closed, open
it to refresh. A locked phone, a failed refresh or an expired reference
leaves the alert alone. Removing an alert never marks an answer read.

Revoked or rejected pairing stops background registration/fetch until pairing is
repaired. Credentials remain Keystore-owned; work requests carry only an opaque
pairing revision and, for SDK callbacks, the FID to compare with the current installation.
Notification references and generations are app-private
and scoped to that pairing. Background fetching does not mark anything seen.

The sender uses high-priority, collapsible **data-only** FCM messages with exactly
one decimal `generation` value. It must not send an FCM `notification` block:
Android would display that block in the background before app validation. The
app rejects malformed, duplicate and older wake-ups. It never
puts Session IDs, remote display text, or conversation content into notifications.
Do not use Firebase Console notification campaigns as this protocol's test.

The manifest enables FID mode. The worker uses `register()`/`unregister()` and
`onRegistered()`; callback work for the exact current FID skips `register()` to
avoid a callback/work loop. A stale callback cannot supply the receiver address:
the worker reads it from Firebase Installations and checks it again after registration.
See the [Firebase registration API](https://firebase.google.com/docs/reference/android/com/google/firebase/messaging/FirebaseMessaging).

When moving from token registration to FIDs, update the APK and receiver
together. The receiver retires stored token addresses while
preserving pairings and confirmed generations. On the first enabled refresh after
the APK update, Android rotates the old installation and registers the new FID.
No re-pairing or capture deletion is needed; push pauses until this registration succeeds.

FCM is best-effort: OS battery policy, connectivity, and force-stop can delay or
prevent delivery. Reopen after force-stop. An FCM acknowledgement confirms
submission only. Tests on one Android phone confirmed background delivery
(`louiselm-qbr.9.9`) and delivery after the FID upgrade (`louiselm-qbr.9.24`).

## Physical acceptance checklist

For the Pixel Send, recovery, queue replacement, plan feedback and question
notes rounds, do not ask the maintainer to operate TalkBack. Automated checks
must cover meaningful labels, reading and focus order within each visual
group, access to all **Details** content and usable touch targets. You can
also record the accessibility hierarchy order from a UI dump. Record the
operator’s unaided answers separately (`louiselm-bqree.9` #7590,
`louiselm-ltc88` #7591 and `louiselm-em4c9` #7592).

- Phone-lock local data (steps 1, 7 and 8 of `louiselm-qbr.12.65.6`): update the
  existing QA app without clearing data. Confirm the old-draft warning on first
  launch and that cancellation deletes nothing. Confirm the deletion only for
  disposable old drafts; original audio and pending-action evidence must remain.
  Select a Session and check the composer, saved draft and voice controls without
  a separate local prompt. Save a draft and copy, reopen in airplane mode and
  check that both are readable without another prompt and Send cannot dispatch.
  Record the exact APK/build and observations.
- Saved (`louiselm-fvihx.10`). In isolated QA data, keep a draft, copy and Session
  recording together. Rename and end the Session. Give another Session the same
  name. Find the original group offline, play the original, check transcription
  status and open the copy. Lock and unlock the phone. Check that the draft
  remains detached and nothing is sent. Record the build, recording UUID and
  first observations.
- Previous message and Send recovery (`louiselm-bqree.2/.3/.6`): in the isolated QA app,
  send reviewed text, then repeat with **Send** → **Stop current work and do
  this next** and a held replacement.
  Confirm the exact text is read-only in **Previous message**, the
  **New message** box is empty, and the card does not claim
  completion. Type a new message without sending. Confirm **Not sent yet.
  Saved on this phone.** describes that text. Open Send and ask the operator to explain the
  two choices, including where two older messages go, what happens to
  changes already made, and why the earlier stop-and-send disables only the
  interruption. Ask before explaining. Check that the exact IDs and full
  effects are reachable when **Details** is open. Cancel without
  acting. Check waiting order and pause with ordinary append,
  a full ordinary list with the reserved interruption, plain Stop, and no
  implicit Continue. Physical understanding is tracked in `louiselm-bqree.9`.
  Check the waiting queue, screen-off/reopen and app restart.
  Use fresh examples for two separate cases. In the crash mock, the Agent
  stops after dispatch and the Send outcome is unknown. In the second case,
  the Session stays live but the phone cannot find the Send history.
  In each case, ask what the operator would do next from the composer.
  Then open **Check previous send** or the matching **View send history**
  shortcut. Ask what the screen tells them before explaining or opening
  **Details**. Check the affected text if retained,
  the status and the instruction to check the Session on the computer.
  Queue replacement controls stay in the workspace. Inspect the exact
  records under **Details**. Confirm that inspection causes no Act prompt
  or changes to action or queue evidence.
  In the crash case, **Copy to box** must copy the exact previous text into
  an empty box and create no action. Have the operator observe **Remove
  saved copy** and ask what changed while the editable copy is still visible.
  Use **Clear text** and type a different message. Confirm Send stays off,
  both reasons are visible and the operator understands that local removal
  leaves the earlier Send unresolved.
  Confirm exact completion or explicit local removal clears only its own card
  and preserves any newer saved edit. Record the APK/build, Session and action
  identities, unchanged phone pending evidence and both native seals, and
  human answers in `louiselm-bqree.9`. Keep .2/.3/.6 open
  until their exact physical acceptance.
- Queue Replace previous change (`louiselm-ltc88`): in the isolated QA app,
  replace an exact waiting message and repeat with a held/uncertain
  response. Reopen **Recover queue replacement** with a separate new edit,
  then restart and screen-off/unlock, including when the old entry disappears.
  Ask the operator to identify the previous change, unsent text and actual
  outcome, and explain **Copy to box**, **Remove saved copy** and **Clear text**.
  Check the original source/entry identity and unchanged
  action/queue evidence after local edits or cancelled proof. Confirm exact
  completion consumes only the previous copy, not the newer edit, and an
  unknown change cannot be retried merely by removing text. Record the exact
  APK/build, Session and action identities and human observations in the
  parent issue; this task's automated gates are not physical acceptance.
- Plan feedback and question notes (`louiselm-ltc88`): on the isolated QA
  app, answer a plan with feedback and a question set with notes. Repeat with
  an unresolved or refused response and a newer local edit. Reopen the
  original source in **Saved** after screen-off and restart, including
  when the target has disappeared. Ask the operator to identify the previous
  text, the next edit, the reported outcome and why answering is unavailable.
  Check local copy and removal and confirm the action evidence is unchanged.
  Record the exact APK, Session and action identities and operator observations
  on the parent issue.
- Selected Session rotation (`louiselm-bqree.4`): select a live QA Session
  from the list, load older messages and scroll away from the top. With a
  submitted replacement and a separate unsent draft, rotate portrait to
  landscape and back. Confirm the exact controller and Session, history,
  scroll and both texts remain, with no new prompt, Send, Stop, replacement
  dispatch or queue action. Record the installed APK and unchanged action/queue
  evidence; repeat the screen-off/unlock check.
- Home (`louiselm-fvihx.12`). On an approved isolated Pixel build, check
  an update with existing notes, drafts, saved copies, pairing, grant and
  settings. Record the build and capture UUIDs. Check the timer and save
  during refresh and offline. Compare Home with the editor before and after
  reading on each device. Check creation from empty, Back, rotation, lock,
  denied permissions, upload recovery and **Lock actions** during an Act period.
  Record the maintainer’s first impressions and decision separately.
- Session cards (`louiselm-fvihx.8`). Use disposable Sessions with similar
  names. Check the two yellow symbols and red usage limit against the editor.
  Paste each copied field and compare it with the original. Check large text
  and accessibility focus while the list reorders. Open a card and go Back.
  Check that the same card stays in view and no tap selects a different Session.
- Session voice (`louiselm-qbr.12.22`): in the isolated QA app, record the APK
  build, original Session identity and each recording UUID. Check explicit Stop
  and screen lock while recording in both orders, then reopen offline after an
  app restart. With multiple retained recordings, locate the desired row by its
  Session, short ID and recording time/duration. Check the exact association in
  Details, including with TalkBack, and that screen lock dismisses Details.
  Confirm the original plays, its Session association is unchanged,
  an interrupted recording requires a post-unlock choice, and pending or
  unavailable transcription status is truthful. With the explicitly configured
  test receiver, check protected transcription and draft review separately.
  Confirm ordinary thought capture still works and no Session prompt was sent.
- FID upgrade (`louiselm-qbr.9.23`): record the APK and receiver builds, upgrade
  both without clearing app data, then reopen/refresh an opted-in pairing.
  Confirm the pairing and one recorded capture UUID survive, push resumes for
  a new generation, and an already-confirmed generation produces no reminder.
  Record actual phone delivery separately from the receiver's submission status.
- Upgrade without clearing data. Record the old and new builds and the UUID
  of a test recording. Check that pairing, the recording, a draft and a saved
  copy survive. Open Home and its menu, then reopen offline. No old inbox
  cards, recorded answers or dismissal controls should appear.
- With two unread live answers and a pending permission, read just one
  answer on the phone. Check that only that answer clears in Neovim.
  End the other Session and tap its alert. Expect **This Session has ended.**
  In Neovim, check that the stopped turn remains in Attention. Dismiss
  it with `d` and confirm the permission remains pending. With a separate
  recorded turn, use `R` and check that only displayed results clear.
- Notifications: record the configured APK/package/build and paired test device.
  Deny notification permission first: recording and Sessions must remain
  usable. Grant it and enable notifications; confirm receiver installation registration
  without logging the FID. On API 30 verify the notification channel can also
  be disabled without breaking capture.
- Trigger a new eligible Attention generation with the app backgrounded. Verify
  only the fixed generic copy. Trigger a second Session while the first streams.
  Tap both alerts in reverse order, once from cold start and once with the app
  open. Confirm each exact Session. Try an ended Session, a locked phone and a
  read-only grant. Check the editor still shows pending permission requests. Repeat
  the same or an older generation and check there is no duplicate alert.
  Trigger a new eligible event and check for a new alert. Reopen/restart the app and repeat to check durable deduplication.
- Disconnect Tailscale but leave internet available. Trigger a wake-up and
  confirm the generic notification still appears. Tap and verify the connection error. Restore
  Tailscale and retry before expiry. The original Session must open without
  any implicit action.
- Revoke pairing and refresh: background registration/fetch must stop. Renew
  pairing and enable again; verify notification delivery resumes for the new
  paired device. Replace the receiver and verify old queued work cannot publish
  an old notification into the new pairing. Check unrelated alerts survive.
- With a long list and large text, scroll to the last card. Check the recorder
  stays above the navigation bar. Disconnect and refresh. Check old colours
  disappear, then reconnect and check that only live Sessions return.

- On Android 17, deny Nearby devices access from Pair or Sync; verify offline
  recording still saves. Grant access and retry Pair, Sync, and Refresh. Revoke
  access with pending captures; verify originals remain and Sync resumes after
  access is restored.
- In **LouiseLM QA**, pair with a disposable receiver and start with an empty
  queue. Disconnect, record, tap Stop and immediately close the screen.
  Reopen offline and check for one pending recording. Reconnect without
  tapping **Sync now** or recording again. Verify one matching UUID at the
  receiver, zero pending on the phone and the original audio still present.
  Repeat with the app backgrounded during recording so `onStop` saves it.
- Record while offline, stop, force-stop the app, reopen it, and confirm the
  capture remains queued.
- Start recording, background the app, and confirm `onStop` saves the capture.
- Pair from `:LouiselmCapturePair`, then inspect the same UUID in
  `:LouiselmCaptureInbox`.
- Interrupt an upload, reconnect, and confirm the receiver contains one capture
  with that UUID rather than duplicates.
- In **LouiseLM QA**, queue a recording over 20 MiB offline and a small one
  with a later UUID in sort order. Reconnect to the disposable receiver, tap
  **Sync now**, restart the app and sync again. Verify the large UUID stays
  local with unchanged audio, no uploaded marker and a visible size warning.
  The receiver should acknowledge the small UUID once and never receive the
  oversized body.
- Reboot the phone with queued work and confirm WorkManager eventually uploads
  after connectivity returns.
- Revoke the device with `louiselm-capture revoke-device`, record again, and
  confirm upload needs operator attention while the original remains local.
- Scan a fresh QR for that same receiver and choose Renew pairing; verify a
  fresh device registration and successful upload of the retained recording
  under its original UUID. Its local audio and manifest must remain unchanged.
- Renew the receiver certificate with the same key and confirm uploads continue;
  replace the receiver key and confirm the app rejects the new identity.
- Change the configured URL while retaining the receiver key, scan a fresh QR,
  choose Keep pairing, and confirm the endpoint changes without a new device credential or queue
  reassignment.
- With pending captures, scan a QR for a different receiver key. Cancel once
  and confirm ownership is unchanged; confirm once and verify the displayed
  count migrates while every original UUID and audio file remains intact.

Automated tests never use a real microphone, receiver, credential, or network.
