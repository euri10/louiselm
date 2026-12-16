# LouiseLM workflow skills

These are the agent skills LouiseLM's own workflow uses. Each directory is one
skill and the exact bytes `louiselm-skills package skills/<name>` captures.

They enter a verified Session only through the usual trusted path: package,
read the Dossier, admit, witness, activate. Nothing in this directory is
trusted because it is here.

Skills here are generic: no home paths, private hosts or accounts.
`scripts/check-public-skills` enforces this in CI.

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

`endorsements/` holds the publisher's signed Endorsements and withdrawals for
these packages. Packaging a skill from this tree imports them automatically.
They can focus your review; they never admit anything. See
`skills-core/README.md`.

`louiselm-grill-me` is an owned fork of Matt Pocock's `grilling` skill
(<https://github.com/mattpocock/skills>, MIT); its notice ships inside the skill
as `LICENSE.upstream`, with ancestry in `UPSTREAM.md`.

`louiselm-caveman-commit` is derived from
[caveman](https://github.com/JuliusBrussee/caveman) by Julius Brussee, under the
MIT License. The full notice is in `LICENSES/caveman-MIT.txt`. It is kept outside
the skill directory so the packaged bytes match the upstream fork.
