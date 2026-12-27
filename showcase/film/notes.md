# Checkout on two screens

Run `./showcase/film/render` from the repository root. Outside a Codex shell,
pass your Beads Session id as the first argument for scratch ownership.
Open `~/.cache/louiselm-showcase/film/film.mp4`. The same folder holds
`poster.png` and a VP9 WebM if smaller.

Use Linux with unprivileged user, mount, PID and network namespaces,
util-linux, iproute2, the [editor](../neovim/notes.md) and
[Android](../phone/notes.md) prerequisites, the pinned Rust toolchain,
cached Cargo dependencies and FFmpeg with libx264 and libvpx-vp9.
The command runs offline. It needs one free build scratch slot.

The launcher mounts an empty /run and enables only loopback. It builds the
capture service and a test pairing helper from a scratch manifest. Pairing
uses the real registry, like the personal phone startup test. Only the
temporary checkout project and demo Agent get read and operate_sessions
access. The Android test uses MainActivity, the production HTTPS client,
the temporary receiver pin and the existing test keys and biometric fixture.

The replay checks every typed prefix. The app opens Tests, selects Allow once
and waits for the terminal to confirm the request is still open. Then it taps
Answer. Only a matching ACP response lets the scripted Agent report success.
The app refreshes after Neovim shows the result. The Coordinator reads both
completed results. The replay counts responses again after editor exit.

The compositor crops real screens, holds frames for reading and adds captions
below. No commands run in the fictional checkout. The Agent supplies the
example test result. Only the finished local media survives scratch cleanup.
