# Checkout in Neovim

Run `node showcase/neovim/replay.mjs` from the repository root.
It writes six PNGs to `~/.cache/louiselm-showcase/neovim/`.
Use `--step` to pause after each picture and press Enter to continue.
The replay needs Node 24, the repository's Playwright and
`.deps/snacks.nvim`, Chrome, Noto Sans Mono, util-linux script,
Neovim, SQLite and Python 3.

The editor reads only Catppuccin from the installed Neovim packages.
It uses Frappe from `~/.local/share/nvim/site/pack/core/opt/nvim`
(commit `0fc09c2756ba025daca0ade5134665cadd78c5c9`).
The showcase disables italics to keep letters inside their terminal cells.

The editor runs in a temporary home. The scripted Agent reports an invented
Model and context counts. The replay approves the assignments, closes
the full command with q and selects Allow once in the Tests Session. The Agent reports a result without running
npm. With `--external`, it waits for another responder in the disposable
editor. It starts no phone or service. For a real phone answer over local
HTTPS, use [the film launcher](../film/notes.md).

Run `node showcase/neovim/check.mjs` to compare two fresh runs, one stepped.
The replay checks the visible text before saving each frame.

Once both offline captures exist, run `./showcase/publish --readme`.
It saves the full Session picker in `neovim/waiting.png` and the Android
request in `phone/permission.png` as separate WebP files in `assets/`.

## The tour

Run `node showcase/neovim/tour.mjs` for the edit, Handoff and phone setup
pictures. It writes six PNGs to `~/.cache/louiselm-showcase/tour/`. Two runs
give the same files. The Agents are named codex and claude, but
`tour_agent.py` plays both with invented limits. `tour_phone.py` stands in
for the capture service.
