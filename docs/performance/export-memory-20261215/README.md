# Synthetic transcript export and Markdown memory

15 December 2026 · louiselm-z9x0t · baseline only · 0 of 0 candidates

**Full Markdown parsing produced the largest increase.** In five fresh editors it
added a median 614,568 KiB of proportional set size (PSS) over plain opening.
No step reproduced the roughly 1.83 GiB rise reported on the issue. The
synthetic file matched only the reported byte and line counts.

| Within-editor change | Median PSS change in KiB | Range |
| --- | ---: | ---: |
| External write over idle, plain arm | 0 | 0 to 0 |
| Open over external write, plain arm | 35,448 | 35,412 to 35,448 |
| Export over seeded transcript | 96,701 | 96,184 to 97,164 |
| After export and Lua collection over seed | 8,437 | 8,396 to 8,488 |
| Parse over open | 614,568 | 614,469 to 614,837 |
| After parsed buffer unload and Lua collection over open | 614,036 | 613,685 to 614,313 |

Median export completion took 92.493 ms. Explicit synchronous parsing and redraw
took 2,325.598 ms. Once hidden, the plain and parsed buffers had median editor
PSS of 39,258 and 653,845 KiB and median RPC latency of 9.718 and 5.460 µs.
All post-step probes finished within 358 µs. They exclude client launch and
work in progress, so they cannot rule out stalls during parsing or characterize
interactive latency. Short-term residency after unload cannot distinguish
allocator reuse from live references or establish a leak.

## Reproduction protocol

- Clean `git archive 9f762d52849a568a0e7642cf555c9ceef715817c` of
  `lua`, `tests`, `scripts`, `AGENTS.md` and `docs/agent-testing.md`.
  No source diff. Only the export arm added the archived plugin to runtimepath.
  Linux 7.3.4+deb13-amd64 x86_64, Python 3.13.5, Neovim
  v0.14.0-dev-5+ga130e44f5a RelWithDebInfo, LuaJIT 2.1.1795877850,
  bundled Markdown and inline parsers. Shared host, no CPU pinning.
- One trial at a time under the suite lock. Run a private controller and editor
  in `systemd-run --user --scope -p MemoryMax=3G -p MemoryHigh=2304M -p MemorySwapMax=0 -p TasksMax=16`.
  Empty environment with explicit paths, C.UTF-8, fresh home and temp space on
  tmpfs, no core dumps, 64 MiB file limit, 60 s timeout. Check about every
  20 ms and abort at 2 GiB current usage, any memory event, available host
  memory at or below 5 GiB or positive memory PSI some avg10. Largest observed
  scope peak 694,116 KiB, zero memory events.
- Start `nvim --headless --embed -n -i NONE -u NONE --noplugin` with runtimepath
  restricted to the disposable probe, Neovim runtime and bundled parser root.
  No filetype detection or syntax scripts. Warm up with five embedded
  `nvim_eval("getpid()")` calls. Check idle with one empty buffer in every arm.
- **Export**. Seed a real Chat and Transcript using a minimal in-memory view,
  synthetic inspect state (id synthetic, agent mock, no ACP or broker ID) and
  inert limits subscription. Record 9,166 assistant chunks, each preceded by
  an interaction_requested boundary. Each contains a tilde fence of length
  three around 59 rows (79 in the last). Format rows as `row %06d ` starting
  at 1, padded with x to 59 bytes for the first 240,903 and 58 thereafter.
  Use LF and no trailing newline in each chunk. Collect Lua twice. Invoke
  `Chat:to_markdown` as in `lua/louiselm/ui/chat/command.lua:1123`, timing
  through callback observation. Verify success, no file buffer, mode 0600,
  32,360,132 bytes, 586,651 LF, unmanaged provenance, body SHA-256 and
  identical bodies and decoded manifests across exports. Collect twice again
  with transcript retained. No rendering of a chat view, replay or Session disposal.
- **Plain and trees**. From outside each fresh editor copy the first full
  synthetic export into its home and verify byte equality. Measure before
  opening, then edit and verify buffer bytes and lines. Only trees adds
  `vim.treesitter.start(buf, "markdown")`, `parser:parse(true)` and redraw.
  Check highlighting and tree end row and byte. In both arms use `hide enew`,
  verify listed, loaded and invisible, then unload via `nvim_buf_delete` with
  unload true, verify valid but unloaded and finally collect Lua twice.
- Validate at 1/64, 1/8 and 1/2 scale first, flooring both counts and using
  floor((lines − 7) / 64) groups with excess rows last and excess bytes first.
  Peak scope KiB across arms were 22,848, 97,420 and 353,816. Full-size order
  by round (export E, plain P, trees T) was EPT, PTE, TEP, ETP, TPE.
  Require explicit quit and exit zero.
- `results.csv` gives minimum, median and maximum across five editors per
  step. Time each action by controller monotonic clock, settle 150 ms, read
  editor PSS from smaps_rollup and time 32 sequential embedded getpid RPCs
  (160 pooled per row). Scope peak is cumulative through sampling, including
  controller, verification and file pages. Table changes use paired differences.
  Lower memory and latency are preferable. Ranges describe noise. No gain
  threshold or product delta applies.

All 47 cases passed in transcript, output_provenance and chat_to_markdown
specs with mini.test 1345d191 and the project test init loaded after -u NONE.
Two 1/64 harness diagnostics preceded the valid series. Embedded stdin EOF
returned 1 and the initial runtimepath omitted the parser library. Explicit
quit and the bundled library path fixed the setup. Neither attempt contributes
to results. Only aggregates remain. Other content, editor configuration,
longer lifetimes and the cause of the live observation remain untested.
