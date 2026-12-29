# Pictures and film

Everything here uses real screens with invented data. The Agents are scripted.
Run these from the repository root after a change to the screens they show.

```sh
node showcase/neovim/replay.mjs                # the checkout story in Neovim
./showcase/phone/render                        # the same story on Android
./showcase/publish --readme                    # just the two full screens in assets/
node showcase/neovim/tour.mjs                  # edit, Handoff and phone setup in Neovim
node showcase/github.mjs                       # the preview for the GitHub settings
./showcase/film/render <your Beads Session id>  # the film
./showcase/publish                             # write the final files to assets/
```

The Neovim replays take a few seconds. The Android and film commands build the app,
so commit or set aside unfinished Android work first. Look at every file in
`assets/` before you commit it. See the notes for [Neovim](neovim/notes.md),
[Android](phone/notes.md) and the [film](film/notes.md).

The tour uses `/tmp/shop` as its project and stops if that folder exists.
Its QR code opens louiselm.com and cannot pair a phone.
