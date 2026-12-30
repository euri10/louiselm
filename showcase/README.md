# Pictures and film

Everything here uses real screens with invented data. The Agents are scripted.

To rebuild `assets/louiselm-preview.png` from the saved screens, run
`./showcase/publish --readme`. It uses Playwright, Chrome and Noto Sans.
It reads `waiting.png` and `permission.png` from `~/.cache/louiselm-showcase/neovim/`
and `sessions.png` and `permission.png` from `~/.cache/louiselm-showcase/phone/`.
The README, homepage and website link preview use this 1280×640 PNG.
The maintainer can also use it for the GitHub social preview.

Run these from the repository root after a change to the screens they show.

```sh
node showcase/neovim/replay.mjs                # the checkout story in Neovim
./showcase/phone/render                        # the same story on Android
./showcase/publish --readme                    # just the preview
node showcase/neovim/tour.mjs                  # edit, Handoff and phone setup in Neovim
./showcase/film/render <your Beads Session id>  # the film
./showcase/publish                             # write the final files to assets/
```

The Neovim replays take a few seconds. The Android and film commands build the app,
so commit or set aside unfinished Android work first. Look at every file in
`assets/` before you commit it. See the notes for [Neovim](neovim/notes.md),
[Android](phone/notes.md) and the [film](film/notes.md).

The tour uses `/tmp/shop` as its project and stops if that folder exists.
Its QR code opens louiselm.com and cannot pair a phone.
