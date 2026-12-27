**In short:** follow and answer your Sessions from an Android phone, queue your next messages, and let one Session coordinate others.

**New**
- Each Session has its own message queue, with Stop and send.
- One Session can start, follow and collect the work of several child Sessions.
- A paired phone can read your approved Sessions. With actions enabled it can also send, stop, answer and start Sessions.
- Search your past Sessions with Recall, and see token use per Session and Model.
- Continue a Session after its usage limit resets.

**Removed**
- Runs, Parks, preflight and skill management. Remove the `workflows` and `skills.management` settings: setup now refuses them.

**Before you update**
- Update the plugin and the Capture service together. This version needs Capture 0.2.0 for Attention and the phone.
- Phone actions are now off by default. To keep them, add `phone_control = { enabled = true }` to `setup`.
- There is no Android download yet. Build the app from the same source version.
- This is alpha software. Commands and settings can still change.
