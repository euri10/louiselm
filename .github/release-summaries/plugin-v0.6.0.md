**In short:** an easier first chat, safer recovery when an Agent stops or crashes, and a bug report you can write inside Neovim.

**New**
- `:LouiselmBugReport` opens a report on your computer. You edit and review it first. `y` copies it, Enter copies it and opens an empty form on GitHub. Nothing is sent until you submit the form yourself.
- Resume shows the conversation at once.
- The Tutor (`:LouiselmTutor`) has two real exercises: review a fix, then let a Coordinator lead two workers.

**Better**
- After an Agent crash, Resume says that sending is blocked and why. You choose to drop the interrupted message or send it once more. LouiseLM never sends it again by itself.
- If an Agent stays silent after Stop, you can close that Session and keep your draft.
- Closing a Session also stops the programs its Agent started in the same process group.
- After you reject an edit, your next message goes out directly.
- Inline replaces your selection only when the reply is complete.
- Attachments you erase from a prompt are no longer sent.
- Session Overview lists only successful edits and counts only changed lines.

**Before you update**
- Resume shows recent conversations first. Choose **Search full history** for older ones, or press Ctrl-L in Snacks.
- The file picker now skips ignored files. If it cannot apply your ignore rules, type the path yourself.
- The optional Google example now uses `agy acp`. If you change to it, sign in again in a terminal.
- Recall and Usage are separate tools. Build and install them again to get their fixes.
- Your settings, saved Sessions and permissions from 0.5.0 keep working.

The list below is made automatically from the commits. It also names a website change and a short `za` trial that is not in this release.
