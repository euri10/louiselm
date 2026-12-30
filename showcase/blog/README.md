# Pictures for the post on managing coding Agents

Edit the three SVGs here. From the repository root, render all three PNGs
into `blog/post-managing-coding-agents/` with the site's Playwright and Chromium.

```sh
PLAYWRIGHT_BROWSERS_PATH=~/.cache/louiselm-deps-browsers node showcase/blog/render.mjs
```

Omit the variable if Chromium is in Playwright’s default cache. Use Noto Sans
for the same text spacing. Add `--check` to compare the PNGs without writing.
Use the same browser and fonts for a byte comparison.

The times and counts come from `louiselm-bsca8.10`. The green marks count
closed tasks. Their positions do not show times. The task card shortens
`louiselm-hqlcl`. The colors come from `docs/coordination-journey.html`.
