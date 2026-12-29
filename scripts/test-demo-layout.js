const { test, expect } = require('@playwright/test');

const review = 'louiselm diff: /demo-project/lua/calculator.lua';
const firstPrompt = 'Find and fix the calculator bug.';
const retryPrompt = 'Try the calculator fix again.';
const desktopSizes = [[1920, 1030], [1440, 900], [1280, 720]];

test('mobile and non-isolated browsers get the static tour without Neovim', async ({ page }) => {
  const runtime = [];
  page.on('request', request => {
    if (/\/runtime\/|bundle\.js/.test(request.url())) runtime.push(request.url());
  });
  await page.setViewportSize({ width: 390, height: 800 });
  await page.goto('/demo/?language=zh-CN');
  await expect(page.locator('#fallback-title')).toHaveText('阅读静态导览');
  await expect(page.locator('#guide-step')).toBeHidden();
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.route('**/demo/', async route => {
    const response = await route.fetch();
    const headers = response.headers();
    delete headers['cross-origin-embedder-policy'];
    await route.fulfill({ response, headers });
  });
  await page.goto('/demo/');
  await expect(page.locator('#fallback-title')).toHaveText('Read the static tour');
  await expect(page.locator('#fallback-install-link')).toBeVisible();
  await expect(page.locator('#type-action')).toBeHidden();
  expect(runtime).toEqual([]);
});

test('assistance keeps a manual draft and a second click cannot duplicate the prompt', async ({ page }) => {
  await page.goto('/demo/');
  const grid = page.locator('#grid');
  const type = page.locator('#type-action');
  await expect(type).toBeVisible({ timeout: 45000 });
  const prompt = () => page.evaluate(async () =>
    (await nvim.request('nvim_buf_get_lines', [0, -2, -1, false]))[0]);
  const prefix = await prompt();
  await grid.focus();
  await page.keyboard.press('Shift+A');
  await page.keyboard.type('my draft');
  await expect.poll(prompt).toBe(prefix + 'my draft');
  await type.click();
  await expect(grid).toBeFocused();
  expect(await prompt()).toBe(prefix + 'my draft');
  await expect(page.locator('#step-check')).toContainText('draft is unchanged');
  await page.keyboard.press('Escape');
  await page.keyboard.type(':echo 42');
  await expect(grid).toContainText(':echo 42');
  await type.click();
  await expect(grid).toBeFocused();
  await expect(grid).toContainText(':echo 42');
  await page.keyboard.press('Escape');
  expect(await prompt()).toBe(prefix + 'my draft');
  await page.locator('#reset-demo').click();
  await expect(type).toBeVisible({ timeout: 45000 });
  await type.dblclick();
  await expect(grid).toBeFocused();
  await expect.poll(prompt).toBe(prefix + firstPrompt);
  await type.click();
  await expect(grid).toBeFocused();
  expect(await prompt()).toBe(prefix + firstPrompt);
  await expect(grid).not.toContainText(review);
  await expect(page.locator('#step-progress')).toContainText('Step 1 of 10');
  for (let i = 0; i < 4; i++) await page.locator('#skip-step').click();
  await grid.focus();
  await page.keyboard.press('Escape');
  await page.keyboard.type(':echo 42');
  await expect(grid).toContainText(':echo 42');
  await type.click();
  await expect(grid).toBeFocused();
  await expect(grid).toContainText(':echo 42');
  await page.keyboard.press('Escape');
  await type.click();
  await expect(grid).toContainText(':LouiselmResume');
  await expect(grid).toBeFocused();
  await page.keyboard.type('x');
  await expect(grid).toContainText(':LouiselmResumex');
  await type.click();
  await expect(grid).toBeFocused();
  await expect(grid).toContainText(':LouiselmResumex');
});

test('manual entry and a change of language still require two separate reviews', async ({ page }) => {
  await page.goto('/demo/?profile=core');
  const grid = page.locator('#grid');
  const title = page.locator('#step-title');
  await expect(page.locator('#type-action')).toBeVisible({ timeout: 45000 });
  await grid.focus();
  await page.keyboard.press('Shift+A');
  await page.keyboard.type(firstPrompt);
  await expect(grid).toContainText(firstPrompt);
  await expect(grid).not.toContainText(review);
  await page.keyboard.press('Enter');
  await expect(title).toHaveText('Reject the first edit');
  await page.keyboard.press('d');
  await expect(title).toHaveText('Retry the turn');
  await page.locator('[data-language="zh-CN"]').click();
  await expect(page.locator('#step-input')).toHaveText('请再次尝试修复计算器。');
  await page.locator('#type-action').click();
  await expect(grid).toBeFocused();
  await expect(grid).not.toContainText(review);
  await page.keyboard.press('Enter');
  await expect(grid).toContainText(review);
  await expect(title).toHaveText('接受审查后的修改');
});

test('Skip is not proof and changing profiles or resetting clears progress', async ({ page }) => {
  await page.goto('/demo/?profile=core');
  const progress = page.locator('#step-progress');
  await expect(page.locator('#skip-step')).toBeVisible({ timeout: 45000 });
  for (let i = 0; i < 6; i++) await page.locator('#skip-step').click();
  // The initial buffer is already active. That is not evidence of switching back.
  await page.waitForTimeout(1000);
  await expect(progress).toContainText('Step 7 of 10');
  await expect(page.locator('#step-check')).not.toContainText('Verified');
  await page.locator('#profile-enhanced').click();
  await expect(progress).toContainText('Step 1 of 10', { timeout: 45000 });
  await page.locator('#skip-step').click();
  await page.locator('#reset-demo').click();
  await expect(progress).toContainText('Step 1 of 10', { timeout: 45000 });
  await expect(page.locator('#step-check')).not.toContainText('Verified');
});

test('a late verification cannot advance past a skipped step', async ({ page }) => {
  await page.goto('/demo/?profile=core');
  await page.locator('#type-action').click({ timeout: 45000 });
  await expect(page.locator('#grid')).toBeFocused();
  await page.keyboard.press('Enter');
  // Click on the first verified frame, before the delayed transition fires.
  await page.waitForFunction(() => {
    if (!document.getElementById('step-check').textContent.includes('Verified')) return false;
    document.getElementById('skip-step').click();
    return true;
  }, null, { timeout: 5000 });
  await page.waitForTimeout(800);
  await expect(page.locator('#step-title')).toHaveText('Reject the first edit');
});

test('skipping to Retry cannot turn the first proposal into a second review', async ({ page }) => {
  await page.goto('/demo/?profile=core');
  const skip = page.locator('#skip-step');
  await skip.click({ timeout: 45000 });
  await skip.click();
  await expect(page.locator('#step-input')).toHaveText(retryPrompt);
  await page.locator('#type-action').click();
  const grid = page.locator('#grid');
  await expect(grid).toBeFocused();
  await expect(grid).toContainText(retryPrompt);
  await page.keyboard.press('Enter');
  await expect(grid).toContainText(review);
  await page.waitForTimeout(1000);
  await expect(page.locator('#step-title')).toHaveText('Retry the turn');
  await expect(page.locator('#step-check')).not.toContainText('Verified');
});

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
          element.scrollWidth > element.clientWidth + 1 ||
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
      const submit = async (value) => {
        await expect(page.locator('#step-input')).toHaveText(value);
        await page.locator('#type-action').click();
        await expect(grid).toBeFocused();
        await expect(page.locator('#mode')).toContainText(value.startsWith(':') ? 'cmdline' : 'insert');
        await expect(page.locator('#step-check')).toContainText('Enter');
        await expect(grid).not.toContainText(review);
        if (value.startsWith(':')) await expect(grid).toContainText(value);
        else expect(await transcript()).toContain(value);
        await page.keyboard.press('Enter');
      };
      // Snacks starts on `start`: the first row, or the current Session when switching.
      const choose = async (command, position, label, start = 1) => {
        const choice = profile === 'core' ? [String(position)] :
          position === start ? [] : [position < start ? (english ? 'Up' : '上方向键') : (english ? 'Down' : '下方向键')];
        await expect(page.locator('#step-keys kbd')).toHaveText(['Enter', ...choice, 'Enter']);
        await submit(command);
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
      await expect(page.locator('#step-input-label')).toHaveText(english ? 'Type this' : '输入内容');
      await expect(page.locator('#step-keys-label')).toHaveText(english ? 'Press' : '按键');
      await expect(page.locator('#step-result-label')).toHaveText(english ? 'What happens' : '预期结果');
      await expect(page.locator('#step-focus')).toContainText('Neovim');
      await expect(page.locator('#step-keys')).toContainText(english ? 'Normal' : '普通模式');
      await expect(page.locator('#step-keys kbd')).toHaveText(['Shift+A', 'Enter']);
      await expect(page.locator('#step-result')).toContainText(english ? 'review' : '审查');
      const original = await calculator();
      expect(original).toContain('  return left - right');
      await submit(english ? firstPrompt : '查找并修复计算器错误。');
      await expect(grid).toContainText(review);
      await expect(title).toHaveText(english ? 'Reject the first edit' : '拒绝第一次修改');
      await expect(page.locator('#type-action')).toBeHidden();
      await expect(page.locator('#step-input')).toBeHidden();
      await expect(page.locator('#step-keys kbd')).toHaveText('d');
      await page.keyboard.press('d');
      await expect(title).toHaveText(english ? 'Retry the turn' : '重试这一轮');
      await expect(page.locator('#step-keys kbd')).toHaveText(['Shift+A', 'Enter']);
      await expect(grid).not.toContainText(review);
      expect(await calculator()).toEqual(original);

      await submit(english ? retryPrompt : '请再次尝试修复计算器。');
      await expect(grid).toContainText(review);
      await expect(title).toHaveText(english ? 'Accept the reviewed edit' : '接受审查后的修改');
      await expect(page.locator('#type-action')).toBeHidden();
      await expect(page.locator('#step-input')).toBeHidden();
      await expect(page.locator('#step-keys kbd')).toHaveText('a');
      expect(await calculator()).toEqual(original);
      await page.keyboard.press('a');
      await expect(title).toHaveText(english ? 'Resume a saved Session' : '恢复已保存的 Session');
      expect(await calculator()).toEqual(original.map(line => line.replace('left - right', 'left + right')));

      await choose(':LouiselmResume', 1, 'your-codex-here/scripted-resume-1');
      await expect(grid).toContainText('source=loaded');
      await expect.poll(transcript).toContain(english
        ? 'Session saved. Resume can restore this history.' : 'Session 已保存；Resume 可以恢复这段历史。');
      expect(await transcript()).toContain(english ? 'Inspect the calculator test failure.' : '检查计算器测试为何失败。');
      await expect(title).toHaveText(english ? 'Create a Session on another Agent' : '在另一个 Agent 上创建 Session');
      await choose(':LouiselmSessionNew', 2, 'your-claude-here');
      await expect(grid).toContainText('your-claude-here/scripted-new-3');
      await expect(title).toHaveText(english ? 'Switch back without losing either Session' : '切回且不丢失 Session');
      await choose(':LouiselmSessionSwitch', 1, 'demo-1 · Fix calculator', 3);
      await expect(title).toHaveText(english ? 'Inspect a simulated Agent limit' : '查看模拟的 Agent 限额');
      await expect(grid).toContainText('Scripted quota 0%');
      await submit(':LouiselmLimits');
      // The guide closes Limits on verification. Observe the detail on the frame it renders.
      await page.waitForFunction(() => document.getElementById('grid').textContent.includes('Reached: rate_limit'),
        null, { timeout: 5000 });

      await expect(title).toHaveText(english ? 'Review a Handoff to another Agent' : '审查交给另一个 Agent 的 Handoff');
      await choose(':LouiselmHandOff', 2, 'your-claude-here');
      await expect(grid).toContainText('<replace with the concrete action the target must take>');
      await expect(page.locator('#step-input')).toHaveText('verify the calculator fix');
      await expect(page.locator('#step-keys kbd')).toHaveText(['Enter', 'h', 'Shift+C', 'Esc', 'Ctrl+S']);
      await expect(page.locator('#type-action')).toBeHidden();
      for (const [width, height] of desktopSizes) await checkLayout(page, width, height);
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
      await choose(':LouiselmSessionSwitch', 1, 'demo-1 · Fix calculator', 4);
      await expect(grid).toContainText('louiselm://demo-1');
      await expect(page.locator('#completion-panel')).toBeVisible();
      await expect(page.locator('#completion-title')).toContainText(english ? 'completed' : '已完成');
      for (const [width, height] of desktopSizes) await checkLayout(page, width, height);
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
        if (expected < 10) {
          for (const field of ['focus', 'keys', 'result', 'check']) {
            await expect(page.locator(`#step-${field}`)).toHaveText(/\S/);
          }
          await expect(page.locator('#step-input')).toBeVisible({ visible: ![1, 3].includes(expected) });
        }
        for (const [width, height] of desktopSizes) {
          await test.step(`guide ${expected + 1}/11 at ${width}x${height}`, async () => {
            await checkLayout(page, width, height);
          });
        }
        if (expected < 10) await page.locator('#skip-step').click();
      }
      await expect(page.locator('#completion-panel')).toBeVisible();
      await expect(page.locator('#completion-body')).toContainText(language === 'en' ? 'skipped' : '跳过');
    });
  }
}
