import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const frames = ['started', 'waiting', 'permission', 'tests', 'fix', 'review'];
const scratch = mkdtempSync(join(tmpdir(), 'replays-'));
try {
  function replay(run) {
    const output = join(scratch, run);
    const args = [join(import.meta.dirname, 'replay.mjs')];
    if (run === 'two') args.push('--step');
    execFileSync(process.execPath, args, {
      env: { ...process.env, SHOWCASE_OUTPUT: output }, input: '\n'.repeat(frames.length), timeout: 60000,
    });
    return frames.map(name => {
      const file = join(output, name + '.png');
      const png = readFileSync(file);
      assert.equal(png.toString('hex', 0, 8), '89504e470d0a1a0a');
      return png;
    });
  }
  const first = replay('one');
  const second = replay('two');
  first.forEach((png, i) => assert(png.equals(second[i]), frames[i] + ' changed'));
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
