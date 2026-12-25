const { test, expect } = require('@playwright/test');

async function checkLayout(page, width, height) {
  await page.setViewportSize({ width, height });
  // Allow ResizeObserver, RPC and the resulting redraw to settle.
  await page.waitForTimeout(300);
  const result = await page.evaluate(() => {
    const bounds = (selector) => document.querySelector(selector).getBoundingClientRect().toJSON();
    const grid = document.getElementById('grid');
    const range = document.createRange();
    range.selectNodeContents(grid);
    return {
      viewport: [innerWidth, innerHeight],
      document: [document.documentElement.scrollWidth, document.documentElement.scrollHeight],
      guide: bounds('.demo-guide'), editor: bounds('.editor-panel'),
      grid: bounds('#grid'), content: range.getBoundingClientRect().toJSON(),
      clipped: [...document.querySelectorAll('.demo-guide *')].filter((element) => {
        const rect = element.getBoundingClientRect();
        return rect.height > 0 && (element.scrollHeight > element.clientHeight + 1 ||
          rect.bottom > document.querySelector('.demo-guide').getBoundingClientRect().bottom);
      }).map((element) => element.id || element.className),
    };
  });
  const check = (ok, message) => { if (!ok) throw new Error(`${message}: ${JSON.stringify(result)}`); };
  check(result.document[1] <= height + 1, 'document scrolls vertically');
  check(result.document[0] <= width + 1, 'document scrolls horizontally');
  check(result.guide.bottom <= result.editor.top, 'guide must be above Neovim');
  check(result.editor.bottom <= height + 1, 'terminal bottom is outside viewport');
  check(result.editor.height > height / 2, 'Neovim must receive most of the viewport');
  check(result.content.bottom <= result.grid.bottom + 1, 'rendered Neovim rows overflow');
  check(result.content.right <= result.grid.right + 1, 'rendered Neovim columns overflow');
  check(result.clipped.length === 0, 'guide content is clipped');
  check(result.content.width > 0 && result.content.height > 0, 'Neovim grid must render content');
}

for (const profile of ['core', 'enhanced']) {
  for (const language of ['en', 'zh-CN']) {
    test(`${profile} / ${language}: follow the tour through real decisions`, async ({ page }) => {
      await page.goto(`/demo/?profile=${profile}&language=${language}`);
      const grid = page.locator('#grid');
      const title = page.locator('#step-title');
      const english = language === 'en';
      const calculator = () => page.evaluate(() => globalThis.nvim.request('nvim_call_function',
        ['readfile', ['/demo-project/lua/calculator.lua', 'b']]));
      // The grid pads double-width characters. Check the original replay text in the active buffer.
      const transcript = () => page.evaluate(async () =>
        (await globalThis.nvim.request('nvim_buf_get_lines', [0, 0, -1, false])).join('\n'));
      const submit = async () => {
        await page.locator('#type-action').click();
        await expect(grid).toBeFocused();
        await page.keyboard.press('Enter');
      };
      // Snacks starts on `start`: the first row, or the current Session when switching.
      const choose = async (position, label, start = 1) => {
        await submit();
        const separator = profile === 'core' ? ':' : '.';
        await expect(grid).toContainText(`${position}${separator} ${label}`);
        if (profile === 'core') {
          await page.keyboard.press(String(position));
        } else {
          const key = position < start ? 'ArrowUp' : 'ArrowDown';
          for (let step = Math.abs(position - start); step > 0; step -= 1) await page.keyboard.press(key);
        }
        await page.keyboard.press('Enter');
      };

      await expect(page.locator('#type-action')).toBeVisible({ timeout: 45000 });
      await expect(title).toHaveText(english ? 'Ask about the bug' : '询问代码错误');
      const original = await calculator();
      expect(original).toContain('  return left - right');
      const review = 'louiselm diff: /demo-project/lua/calculator.lua';
      await submit();
      await expect(grid).toContainText(review);
      await expect(title).toHaveText(english ? 'Reject the first edit' : '拒绝第一次修改');
      await page.keyboard.press('d');
      await expect(title).toHaveText(english ? 'Retry the turn' : '重试这一轮');
      await expect(grid).not.toContainText(review);
      expect(await calculator()).toEqual(original);

      await submit();
      await expect(grid).toContainText(review);
      await expect(title).toHaveText(english ? 'Accept the reviewed edit' : '接受审查后的修改');
      expect(await calculator()).toEqual(original);
      await page.keyboard.press('a');
      await expect(title).toHaveText(english ? 'Resume a saved Session' : '恢复已保存的 Session');
      expect(await calculator()).toEqual(original.map(line => line.replace('left - right', 'left + right')));

      await choose(1, 'your-codex-here/scripted-resume-1');
      await expect(grid).toContainText('source=loaded');
      await expect.poll(transcript).toContain(english
        ? 'Session saved. Resume can restore this history.' : 'Session 已保存；Resume 可以恢复这段历史。');
      expect(await transcript()).toContain(english ? 'Inspect the calculator test failure.' : '检查计算器测试为何失败。');
      await expect(title).toHaveText(english ? 'Create a Session on another Agent' : '在另一个 Agent 上创建 Session');
      await choose(2, 'your-claude-here');
      await expect(grid).toContainText('your-claude-here/scripted-new-3');
      await expect(title).toHaveText(english ? 'Switch back without losing either Session' : '切回且不丢失 Session');
      await choose(1, 'demo-1 · Fix calculator', 3);
      await expect(title).toHaveText(english ? 'Inspect a simulated Agent limit' : '查看模拟的 Agent 限额');
      await expect(grid).toContainText('Scripted quota 0%');
      await submit();
      // The guide closes Limits on verification. Observe the detail on the frame it renders.
      await page.waitForFunction(() => document.getElementById('grid').textContent.includes('Reached: rate_limit'),
        null, { timeout: 5000 });

      await expect(title).toHaveText(english ? 'Review a Handoff to another Agent' : '审查交给另一个 Agent 的 Handoff');
      await choose(2, 'your-claude-here');
      await expect(grid).toContainText('<replace with the concrete action the target must take>');
      // Find the placeholder, move onto its opening bracket, and change to end of line.
      await page.keyboard.type('/replace');
      await page.keyboard.press('Enter');
      await page.keyboard.type('hCverify the calculator fix');
      await page.keyboard.press('Escape');
      await expect(grid).toContainText('verify the calculator fix');
      await page.keyboard.press('Control+s');
      await expect.poll(transcript).toContain(english ? 'Handoff received.' : '已收到 Handoff。');
      const handoff = await transcript();
      expect(handoff).toContain('your-claude-here/scripted-new-4');
      expect(handoff).toContain('takeover task: verify the calculator fix');
      await expect(title).toHaveText(english ? 'Return to the original Session' : '返回原始 Session');
      await choose(1, 'demo-1 · Fix calculator', 4);
      await expect(grid).toContainText('louiselm://demo-1');
      await expect(page.locator('#completion-panel')).toBeVisible();
    });

    test(`${profile} / ${language}: every guide state fits at desktop sizes`, async ({ page }) => {
      const response = await page.goto(`/demo/?profile=${profile}&language=${language}`);
      expect(response.headers()['cross-origin-opener-policy']).toBe('same-origin');
      expect(response.headers()['cross-origin-embedder-policy']).toBe('require-corp');
      await page.waitForFunction(() => ['ready', 'failed'].includes(globalThis.__louiselmDemo?.phase), null, { timeout: 45000 });
      const state = await page.evaluate(() => globalThis.__louiselmDemo);
      expect(state.phase, state.error || 'demo startup').toBe('ready');
      expect(state.initialBuffer).toMatch(/^louiselm:\/\/demo-/);
      // Freeze automatic progress timers so each guide step can be measured at
      // every size; Skip still drives the real renderer and step-entry actions.
      await page.clock.install({ time: new Date(0) });
      await page.clock.pauseAt(new Date(60_000));
      // Exercise real Skip/rendering, including the longest instruction and completion.
      for (let expected = 0; expected <= 10; expected += 1) {
        const step = await page.evaluate(() => globalThis.__louiselmDemo.step);
        if (step !== expected) throw new Error(`Expected guide step ${expected}, got ${step}`);
        for (const [width, height] of [[1920, 1030], [1440, 900], [1280, 720]]) {
          await test.step(`guide ${expected + 1}/11 at ${width}x${height}`, async () => {
            await checkLayout(page, width, height);
          });
        }
        if (expected < 10) await page.locator('#skip-step').click();
      }
      await expect(page.locator('#completion-panel')).toBeVisible();
    });
  }
}
