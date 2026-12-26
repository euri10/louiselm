# LouiseLM workflow skills

Each `louiselm-*` directory holds one skill and its supporting files.

Skills here are generic: no home paths, private hosts or accounts.
`scripts/check-public-skills` enforces this in CI.

## Check the installed skills

Before recovery, compare the shared installation with the maintainer's
catalog and pinned sources. This command only reports differences.

```sh
python3 -B "$HOME/.config/agentskills/scripts/build_installation.py" --check
```

The check exits with status 1 if managed skills differ or the check cannot
finish. Review the reported paths before rebuilding.

If only `.system/` differs, the check lists those paths and exits with status
0. Keep the refreshed bundle. A rebuild restores the catalog snapshots only
until Codex refreshes them at startup.

## Recover installed helpers

The maintainer's agentskills catalog copies each `SKILL.md` and links bundled
resources to a shared pinned checkout. If the instructions open but the
verify-chat or usage-reflect scripts are missing, run this command from the
repository root with the trusted dotfiles installer.

```sh
./scripts/restore-skill-source "$HOME/dotfiles/install/bootstrap/skill-sources.py"
```

This calls the installer's single-source restore for a missing checkout.
It checks the catalog links and compares the three installed scripts with
their Git blobs at the reviewed pin. It leaves existing checkouts, catalog
entries and generated files alone. A pin update requires separate review
and a catalog rebuild. Run the installed verify-chat smoke check separately
to test the pinned helper against your plugin version.

## Package sources

`louiselm-grill-me` is an owned fork of Matt Pocock's `grilling` skill
(<https://github.com/mattpocock/skills>, MIT); its notice ships inside the skill
as `LICENSE.upstream`, with ancestry in `UPSTREAM.md`.

`louiselm-caveman-commit` is derived from
[caveman](https://github.com/JuliusBrussee/caveman) by Julius Brussee, under the
MIT License. The full notice is in `LICENSES/caveman-MIT.txt`. It is kept outside
the skill directory so the packaged bytes match the upstream fork.
