# The Beads inspector in the post on managing coding Agents

Run this from the repository root with an existing LouiseLM Beads database.

```sh
node showcase/blog/render.mjs
```

This opens a temporary Neovim with a scripted Agent. The issue ID stays in
the draft. No prompt is sent. `:LouiselmInspectBead` reads `louiselm-hqlcl`
through `br`. The screenshot shows the closed issue as it appears today.
Only the title, ID and status fit in the window. The script checks the
visible lines before saving `blog/post-managing-coding-agents/task-card.png`.

Use the [Neovim showcase tools and theme](../neovim/notes.md).
Add `--check` to compare the capture with the committed PNG without writing.
Use the same Chrome and Noto Sans Mono for a byte comparison.
