"""Check the diagnostics a plugin consumer actually gets from LuaLS."""

import json
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
# Keep these calls out of executable Lua. Each diagnostic must point at its
# own bad input. A failed import or missing generated type is not a pass.
CASES = [
    ('local plugin = require("louiselm")', None),
    ('plugin.setup({ keymaps = true, agents = { mock = { command = "example", provider = "demo" } } })', None),
    ('plugin.setup({ keymaps = "yes" })', "assign-type-mismatch"),
    ('plugin.setup({ agents = { mock = { command = "example" } } })', "missing-fields"),
    ('plugin.setup("not a table")', "param-type-mismatch"),
    ('AccidentalGlobal = 1', "global-element"),
    ('local function unused() end', "unused-function"),
    ('---@param label string?', None),
    ('local function lowercase(label)', None),
    ('  return label:lower()', "need-check-nil"),
    ('end', None),
    ('return lowercase', None),
]


def main():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        config = json.loads((ROOT / ".luarc.json").read_text())
        config["workspace.library"] = [str(ROOT / "lua")]
        (root / ".luarc.json").write_text(json.dumps(config))
        consumer = root / "consumer.lua"
        consumer.write_text("\n".join(line for line, _ in CASES) + "\n")
        result = subprocess.run(
            ["lua-language-server", "--check", ".", "--checklevel=Warning",
             "--check_format=json", "--check_out_path=diagnostics.json", "--logpath=logs"],
            cwd=root, stdin=subprocess.DEVNULL, timeout=60,
        )
        if result.returncode != 1:
            raise SystemExit(f"Expected LuaLS to reject the invalid calls, got exit {result.returncode}")
        diagnostics = json.loads((root / "diagnostics.json").read_text())
        actual = {(item["range"]["start"]["line"], item["code"])
                  for item in diagnostics.get(consumer.resolve().as_uri(), [])}
        expected = {(line, code) for line, (_, code) in enumerate(CASES) if code}
        if actual != expected:
            raise SystemExit(f"Missing LuaLS diagnostics {sorted(expected - actual)}, "
                             f"unexpected {sorted(actual - expected)}")


if __name__ == "__main__":
    main()
