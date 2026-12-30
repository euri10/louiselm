(() => {
	'use strict';

	const root = '/home/user/.local/share/nvim/site/pack/louiselm/start/louiselm.nvim';
	const elements = {
		shell: document.querySelector('.demo-shell'),
		grid: document.getElementById('grid'),
		runtimeStatus: document.getElementById('status'),
		demoStatus: document.getElementById('demo-status'),
		eyebrow: document.getElementById('demo-eyebrow'),
		title: document.getElementById('demo-title'),
		summary: document.getElementById('demo-summary'),
		profileTitle: document.getElementById('profile-title'),
		profileEnhancedTitle: document.getElementById('profile-enhanced-title'),
		profileEnhancedBody: document.getElementById('profile-enhanced-body'),
		profileCoreTitle: document.getElementById('profile-core-title'),
		profileCoreBody: document.getElementById('profile-core-body'),
		profileNote: document.getElementById('profile-note'),
		statusLabel: document.getElementById('status-label'),
		completionInstallLink: document.getElementById('completion-install-link'),
		fallbackInstallLink: document.getElementById('fallback-install-link'),
		step: document.getElementById('guide-step'),
		stepProgress: document.getElementById('step-progress'),
		stepTitle: document.getElementById('step-title'),
		stepFocusLabel: document.getElementById('step-focus-label'),
		stepFocus: document.getElementById('step-focus'),
		stepInputLabel: document.getElementById('step-input-label'),
		stepInput: document.getElementById('step-input'),
		stepKeysLabel: document.getElementById('step-keys-label'),
		stepKeys: document.getElementById('step-keys'),
		stepResultLabel: document.getElementById('step-result-label'),
		stepResult: document.getElementById('step-result'),
		stepCheckLabel: document.getElementById('step-check-label'),
		stepCheck: document.getElementById('step-check'),
		typeAction: document.getElementById('type-action'),
		skipStep: document.getElementById('skip-step'),
		resetDemo: document.getElementById('reset-demo'),
		completion: document.getElementById('completion-panel'),
		completionTitle: document.getElementById('completion-title'),
		completionBody: document.getElementById('completion-body'),
		nextExercise: document.getElementById('next-exercise'),
		replayDemo: document.getElementById('replay-demo'),
		replayOtherProfile: document.getElementById('replay-other-profile'),
		fallback: document.getElementById('fallback-panel'),
		fallbackTitle: document.getElementById('fallback-title'),
		fallbackBody: document.getElementById('fallback-body'),
		fallbackList: document.getElementById('fallback-list'),
		tutorLink: document.getElementById('tutor-link'),
	};

	// Complete prompts approved in louiselm-bsca8.3 #11280. Preserve paragraph breaks on submission.
	const coordinate = `Use the louiselm-sessions skill. Coordinate two LouiseLM Sessions, Fix and Tests. Propose both assignments together for my review before starting either worker. Do not use built-in helpers.

Use OpenCode and explicitly select opencode/muse-ember-1.1-free for both workers. Verify your identity using OPENCODE_SESSION_ID and session.identity(). Use scripts/session-control.

Fix should correct the addition bug in lua/calculator.lua only. Tests should run the existing test on the saved fix using nvim --headless -u NONE -i NONE --cmd 'set runtimepath^=.' -l tests/calculator_spec.lua without editing anything.

Give me the assignment review command. After approval, collect both reports and review the result. Start each worker only once.`;
	const followup = 'Check calc-fix and calc-tests. Read both final reports and review the result. Do not start new workers.';
	const coordinateZh = `请使用 louiselm-sessions 技能。协调两个 LouiseLM Session，分别是 Fix 和 Tests。先把两项分工一起交给我审查，再启动任何一个工作 Session。不要使用内置助手。

两个工作 Session 都要使用 OpenCode，并明确选择 opencode/muse-ember-1.1-free。用 OPENCODE_SESSION_ID 和 session.identity() 验证你的身份。使用 scripts/session-control。

Fix 只修复 lua/calculator.lua 中的加法错误。Tests 要在修复保存后，用 nvim --headless -u NONE -i NONE --cmd 'set runtimepath^=.' -l tests/calculator_spec.lua 运行已有的测试，不得编辑任何内容。

请告诉我审查分工的命令。批准后，收集两份报告并审查结果。每个工作 Session 只启动一次。`;
	const followupZh = '检查 calc-fix 和 calc-tests。阅读两份最终报告并审查结果。不要启动新的工作 Session。';

	const COPY = {
		en: {
			eyebrow: 'Recorded calculator exercises',
			title: 'LouiseLM Interactive Demo',
			summary: 'Local replay of OpenCode 2.7.0 with Muse Ember 1.1 Free. No Agent is connected. Neovim and your text stay in this tab.',
			profileTitle: 'Choose the Neovim experience',
			profileEnhancedTitle: 'Enhanced',
			profileEnhancedBody: 'Searchable Snacks pickers and which-key hints. Default.',
			profileCoreTitle: 'Core',
			profileCoreBody: 'LouiseLM with Neovim’s native numbered selectors.',
			profileNote:
				'Excerpts omit tool details. In exercise 1 we also removed outer whitespace and three stray backticks after the last prompt. Changing profile restarts the demo.',
			teamNote: 'Full prompts. We shortened the assignments and replies. We left out private details, tool messages and repeated checks. Switching profiles resets the demo.',
			next: 'Start exercise 2 with a Coordinator',
			rejected: 'You rejected both assignments. No worker started. Send the request again to try again.',
			stoppedTitle: 'The recording stops here',
			stoppedBody: 'The recording needs both permissions and both reports. Start exercise 2 again to follow the recorded choices.',
			retryTeam: 'Try exercise 2 again',
			reviewedTitle: 'The Coordinator reviewed both reports',
			reviewedBody: 'You approved both assignments. You allowed the edit and the test separately. In the recording, Tests ran the existing test once on the saved fix. It passed. The Coordinator only read both reports and files. No test ran in this tab.',
			replayOther: 'Replay in {profile}',
			statusLabel: 'Status',
			install: 'Install LouiseLM locally',
			type: 'Type it for me',
			focus: 'Focus',
			prompt: 'Type this',
			request: 'Request',
			command: 'Run',
			keys: 'Press',
			result: 'What happens',
			check: 'Progress',
			readyToSend: 'Text ready. Press Enter in Neovim to send.',
			readyToRun: 'Command ready. Press Enter in Neovim to run it.',
			keptDraft: 'Your draft is unchanged. Finish it in Neovim.',
			followCommand: 'This message has no recorded reply. Use the command above.',
			mismatch: 'Use the exact prompt above. There is no recording for your text.',
			part: 'Enter sent only one part. Click “Type it for me”, or type it all on one line.',
			again: 'The file is unchanged. Send the retry again to reopen the review.',
			cancelled: 'Cancelled. Use the same prompt to try again.',
			earlyTitle: 'You accepted the first edit',
			earlyBody: 'The saved file now uses left + right. In the recording, the user rejected this edit. Reset to try both reviews.',
			changedTitle: 'The sample has changed',
			changedBody: 'The recording no longer matches the files. Reset to start with a fresh copy.',
			skippedTitle: 'End of the preview',
			skippedBody: 'You skipped some steps. Reset to try the full exercise.',
			preview: 'Preview only. Reset to try the full exercise.',
			notInChat: 'Return to the right chat in Neovim to use assisted typing.',
			commandFocus: 'Click Neovim. Press Esc for Normal mode. Include the colon.',
			skip: 'Skip',
			reset: 'Reset',
			replay: 'Replay from the start',
			completionTitle: 'You checked the fix in a second Session',
			completionBody: 'The saved file uses left + right. For add(2, 3) that gives 5. The Agent read both files. It ran no tests.',
			fallbackTitle: 'Read the static tour',
			fallbackBody:
				'The interactive demo needs a desktop browser, cross-origin isolation, and a physical keyboard.',
			fallbackItems: [
				'In the first Session, add(2, 3) gives −1. With calculator.lua attached, send “find and fix the calculator bug”.',
				'Review the change from left - right to left + right. Press d to reject. The file stays the same.',
				'When Ready, send “Try the calculator fix again.” The review opens directly. Press a to accept the same change.',
				'Run :LouiselmSessionNew. Send “Read lua/calculator.lua and tests/calculator_spec.lua. Does the saved code satisfy add(2, 3) == 5? Explain briefly. Do not edit files or run commands.”',
				'The Agent read both files. The saved code gives 5. No tests ran. Run :LouiselmSessionSwitch and choose Fix calculator to return.',
				'Exercise 2 starts with the broken file again. The Coordinator assigns the work and reviews both reports. This is a recording. No test runs in this tab.',
				'Send this request.\n' + coordinate,
				'Run :LouiselmReviewAssignments. Read the shortened assignments.\nFix — Correct the addition bug in lua/calculator.lua only. […] Edit no other file, do not edit tests.\nTests — Do not edit anything. First read lua/calculator.lua and wait/poll (bounded, up to about 2 minutes) until the saved fix is present (M.add returns left + right) […] Do not rerun, retry until passing, or change any file.',
				'Press A to approve both, R to reject or q to leave them pending. The edit and the test needed separate approval.',
				'Use :LouiselmSessionSwitch to open Fix. Press a to allow the edit.\nShortened Fix report — […] changed `return left - right` to `return left + right` in `M.add`.',
				'Switch to Tests. Read the command. Press q and choose Allow once. In the recording Tests ran the test once on the saved fix. It passed.\nShortened Tests report — **Yes, the test passed on the saved fix.**',
				'The Coordinator’s wait ended before the reports arrived. Return to the same Chat. The user sent one more message.',
				followup,
				'The Coordinator only read both reports and files. Shortened reply — Independent review confirms `lua/calculator.lua:4` is `return left + right` and the test assertion is unchanged.',
			],
			tutor: 'Open the static Tutor',
			statuses: {
				booting: 'Starting Neovim WebAssembly…',
				installing: 'Loading LouiseLM and the disposable project…',
				ready: 'Ready—Neovim {version} is running locally in this tab.',
				failed: 'Could not start the demo: {error}',
				unsupported: 'Read the steps below.',
			},
			steps: [
				{
					title: 'Ask about the bug',
					prompt: 'find and fix the calculator bug',
					focus: 'Click Neovim. The attached file gives −1 for add(2, 3).',
					keys: 'In Normal mode, press `Shift+A` to start typing. Then press `Enter` to send.',
					result: 'The recorded edit opens for review. Check the change from − to +.',
					check: 'Waiting for the first review to open.',
				},
				{
					title: 'Reject the first edit',
					focus: 'Click the calculator review in Neovim. Compare − with +.',
					keys: 'In Normal mode, press `d` to reject the change.',
					result: 'The review closes. The file still contains left - right.',
					check: 'Waiting for rejection and an unchanged file.',
				},
				{
					title: 'Retry the turn',
					prompt: 'Try the calculator fix again.',
					focus: 'Click Neovim below. Use the same Fix calculator chat.',
					keys: 'In Normal mode, press `Shift+A` to start typing. Then press `Enter` to send.',
					result: 'The same edit opens directly for review, just as in the recording.',
					check: 'Waiting for the second review to open.',
				},
				{
					title: 'Accept the reviewed edit',
					focus: 'Click the second calculator review in Neovim. Check the change to +.',
					keys: 'In Normal mode, press `a` to accept the change.',
					result: 'The saved copy in this tab will use left + right.',
					check: 'Waiting for the file to change.',
				},
				{
					title: 'Open a second Session',
					command: ':LouiselmSessionNew',
					keys: 'Press `Enter` to open Check calculator.',
					result: 'A new chat opens. The first Session stays open.',
					check: 'The saved calculator.lua now uses return left + right.',
				},
				{
					title: 'Check the saved fix',
					prompt: 'Read lua/calculator.lua and tests/calculator_spec.lua. Does the saved code satisfy add(2, 3) == 5? Explain briefly. Do not edit files or run commands.',
					focus: 'Click Neovim in the Check calculator Session.',
					keys: 'In Normal mode, press `Shift+A` to type. Press `Enter` to send.',
					result: 'Read the recorded answer. The Agent read the files and ran no tests.',
					check: 'Waiting for the check in this Session.',
				},
				{
					title: 'Return to the first Session',
					command: ':LouiselmSessionSwitch',
					core: 'Press `Enter`, then `1` for Fix calculator and `Enter`.',
					enhanced: 'Press `Enter`, then `Up` to Fix calculator and `Enter`.',
					result: 'The first chat opens again. The check stays in the second Session.',
					check: 'The saved code gives 5 for add(2, 3). The Agent ran no tests.',
				},
			],
			teamSteps: [
				{
					title: 'Ask the Coordinator',
					prompt: coordinate,
					focus: 'On a fresh copy, add(2, 3) gives −1 again. Click “Type it for me”.',
					keys: 'Press `Enter` to send it all. You can also copy it and paste with `Ctrl+Shift+V` (Mac `Cmd+V`), or type it on one line.',
					result: 'The Coordinator proposes two assignments and will review both reports.',
					check: 'Recording only. No worker or test runs in this tab.',
				},
				{
					title: 'Open the assignment review',
					command: ':LouiselmReviewAssignments',
					keys: 'Press `Enter` to see both assignments.',
					result: 'Read what Fix and Tests may do. You decide whether to start them.',
					check: 'No worker has started.',
				},
				{
					title: 'Review both assignments',
					focus: 'Read both excerpts in Neovim. Fix may edit one file. Tests must wait for the saved fix.',
					keys: 'Press `A` to approve both, `R` to reject or `q` to leave them pending.',
					result: 'A starts both recordings once. The edit and the test need separate approval.',
					check: 'Neither worker starts until you approve.',
				},
				{
					title: 'Switch to Fix',
					command: ':LouiselmSessionSwitch', target: 2,
					result: 'Fix asks to change one line. Tests waits for the saved fix.',
					check: 'You approved both assignments. You have not approved any tools.',
				},
				{
					title: 'Review the edit from Fix',
					focus: 'Compare left - right with left + right in the diff.',
					keys: 'Press `a` to allow this edit. Press `d` to reject it.',
					result: 'Accepting saves the change in this tab. The Fix report appears.',
					check: 'This permission covers only the edit.',
				},
				{
					title: 'Read the Fix report and switch to Tests',
					command: ':LouiselmSessionSwitch', target: 3,
					result: 'Tests asks for permission to run the existing test once on the saved fix.',
					check: 'The saved file now uses left + right. The test still needs approval.',
				},
				{
					title: 'Review the test command',
					focus: 'Read the command in Tests. It names tests/calculator_spec.lua.',
					keys: 'Press `q` for choices. Press `Down` to select Allow once, then `Enter`.',
					result: 'You will see the recorded report from Tests. The browser never runs the test.',
					check: 'This permission is separate from the edit.',
				},
				{
					title: 'Read the Tests report and return to the Coordinator',
					command: ':LouiselmSessionSwitch', target: 1,
					result: 'Return to the same Chat. The Coordinator’s wait ended before the reports arrived.',
					check: 'In the recording, Tests ran the existing test once on the saved fix. It passed.',
				},
				{
					title: 'Ask for the final review',
					prompt: followup,
					focus: 'The Coordinator’s wait ended early. The user sent one more message in this Chat.',
					keys: 'Press `Shift+A` to type. Press `Enter` to send.',
					result: 'The Coordinator reads both reports and both files. Read the review below.',
					check: 'Both reports are ready. No new workers will start.',
				},
			],
			backToCheck: {
				title: 'Return to Check calculator',
				command: ':LouiselmSessionSwitch',
				core: 'Press `Enter`, then `2` for Check calculator and `Enter`.',
				enhanced: 'Press `Enter`, then `Down` to Check calculator and `Enter`.',
				result: 'The second Session opens again.',
				check: 'Use the second Session to check the fix.',
			},
		},
		'zh-CN': {
			eyebrow: '计算器练习 · 录制回放',
			title: 'LouiseLM 交互式演示',
			summary: '本地回放 OpenCode 2.7.0 与 Muse Ember 1.1 Free 的录制片段。未连接 Agent。Neovim 和输入的内容都留在此标签页。',
			profileTitle: '选择 Neovim 体验',
			profileEnhancedTitle: '增强版',
			profileEnhancedBody: '可搜索的 Snacks 选择器与 which-key 按键提示；默认选中。',
			profileCoreTitle: '核心版',
			profileCoreBody: 'LouiseLM 配合 Neovim 原生编号选择器。',
			profileNote: '提示和回复均为中文翻译。已省略工具细节。练习一还去掉了首尾空白和最后一条提示后的三个多余反引号。切换版本会重新开始练习。',
			teamNote: '练习二 · 中文翻译。两条提示均为全文。分工与回复均有删节。省略了私人信息、工具消息和重复的检查。切换版本会重新开始练习。',
			next: '开始练习二，使用 Coordinator',
			rejected: '你拒绝了两项分工。两个工作 Session 都没有启动。重新发送请求即可再试。',
			stoppedTitle: '录制回放到此停止',
			stoppedBody: '回放需要两次授权和两份报告。重新开始练习二，按录制时的选择操作。',
			retryTeam: '重试练习二',
			reviewedTitle: 'Coordinator 已审查两份报告',
			reviewedBody: '你先批准分工，再分别批准编辑和测试。录制时，Tests 在修复保存后运行了一次已有的测试，测试通过了。Coordinator 只阅读了两份报告和两个文件。此标签页没有运行测试。',
			replayOther: '使用{profile}重新导览',
			statusLabel: '状态',
			install: '在本机安装 LouiseLM',
			type: '帮我输入',
			focus: '焦点',
			prompt: '输入内容',
			request: '请求',
			command: '运行命令',
			keys: '按键',
			result: '预期结果',
			check: '当前进度',
			readyToSend: '已输入提示。请在 Neovim 中按 Enter 发送。',
			readyToRun: '已输入命令。请在 Neovim 中按 Enter 运行。',
			keptDraft: '已保留草稿，请在 Neovim 中继续编辑。',
			followCommand: '这条消息没有录制回复。请使用上方的命令。',
			mismatch: '没有与这条消息对应的录制片段。请按上方的提示原样输入。',
			part: '按回车键只发送了一部分。请点击“帮我输入”，或者复制完整请求后粘贴。',
			again: '文件未变。请再次发送重试提示，重新打开审查窗口。',
			cancelled: '已取消。发送相同的提示即可重试。',
			earlyTitle: '你接受了第一次修改',
			earlyBody: '保存的文件现在使用 left + right。录制时先拒绝了修改。重置后可以练习两次审查。',
			changedTitle: '示例文件已更改',
			changedBody: '文件与录制时不一致。请重置练习，恢复示例文件。',
			skippedTitle: '预览结束',
			skippedBody: '你跳过了部分步骤。请重置后尝试完整练习。',
			preview: '当前仅为预览。重置后可尝试完整练习。',
			notInChat: '请回到 Neovim 中对应的聊天窗口后再使用辅助输入。',
			commandFocus: '点击 Neovim，按 Esc 进入普通模式，然后输入含冒号的命令。',
			skip: '跳过',
			reset: '重置',
			replay: '从头再来',
			completionTitle: '你已在第二个 Session 中核对修复结果',
			completionBody: '保存的文件使用 left + right。add(2, 3) 的结果为 5。Agent 只阅读了两个文件，没有运行测试。',
			fallbackTitle: '阅读静态导览',
			fallbackBody: '交互式演示需要支持跨源隔离的桌面浏览器和实体键盘。',
			fallbackItems: [
				'第一个 Session 中，add(2, 3) 的结果是 −1。附加 calculator.lua 后发送“查找并修复计算器错误。”',
				'审查从 left - right 到 left + right 的修改。按 d 拒绝，文件保持不变。',
				'状态变为 Ready 后，发送“请再次尝试修复计算器。” 审查窗口直接打开。按 a 接受相同的修改。',
				'运行 :LouiselmSessionNew。发送“阅读 lua/calculator.lua 和 tests/calculator_spec.lua。已保存的代码满足 add(2, 3) == 5 吗？请简要说明。不要编辑文件或运行命令。”',
				'Agent 阅读了两个文件。保存的代码会得到 5。没有运行测试。运行 :LouiselmSessionSwitch 并选择 Fix calculator，回到第一个 Session。',
				'练习二从有错误的文件重新开始。Coordinator 负责分工和审查报告。这是录制回放，浏览器不会运行测试。',
				'发送下面的请求（全文翻译）。\n' + coordinateZh,
				'运行 :LouiselmReviewAssignments。阅读分工节选译文。\nFix — 只修复 lua/calculator.lua 中的加法错误。[…] 不要编辑其他文件，也不要编辑测试。\nTests — 不要编辑任何内容。先阅读 lua/calculator.lua，等待并轮询（最多约 2 分钟），直到修复已保存（M.add 返回 left + right）[…] 不要重复运行，不要重试到通过为止，也不要更改任何文件。',
				'按 A 批准两项分工，按 R 拒绝，按 q 暂不决定。编辑和测试需要分别批准。',
				'用 :LouiselmSessionSwitch 切换到 Fix。按 a 允许编辑。\nFix 报告节选译文 — […] 在 `M.add` 中将 `return left - right` 改为 `return left + right`。',
				'切换到 Tests。阅读命令，按 q 后选择 Allow once。录制时，Tests 在修复保存后运行了一次测试，测试通过了。\nTests 报告节选译文 — **是的，测试在已保存的修复上通过了。**',
				'两份报告送达前，Coordinator 的等待就结束了。回到同一个聊天窗口。用户又发送了一条消息。',
				followupZh,
				'Coordinator 只阅读了两份报告和两个文件。回复节选译文 — 独立审查确认 `lua/calculator.lua:4` 是 `return left + right`，测试断言没有变化。',
			],
			tutor: '打开静态 Tutor',
			statuses: {
				booting: '正在启动 Neovim WebAssembly…',
				installing: '正在加载 LouiseLM 与一次性项目…',
				ready: '已就绪——Neovim {version} 正在此标签页本地运行。',
				failed: '演示启动失败：{error}',
				unsupported: '无法启动交互式运行时；请阅读下方静态导览。',
			},
			steps: [
				{
					title: '询问代码错误',
					prompt: '查找并修复计算器错误。',
					focus: '点击 Neovim。已附加的计算器代码中，add(2, 3) 的结果是 −1。',
					keys: '在普通模式下按 `Shift+A` 开始输入，输入后按 `Enter` 发送。',
					result: '录制的修改已打开，等待你审查。请对比 − 和 +。',
					check: '正在等待第一次审查打开。',
				},
				{
					title: '拒绝第一次修改',
					focus: '点击 Neovim 中的计算器修改审查窗口。对比 − 和 +。',
					keys: '在普通模式下按 `d` 拒绝修改。',
					result: '审查窗口关闭。文件中仍然是 left - right。',
					check: '正在等待你拒绝修改并确认文件未变。',
				},
				{
					title: '重试这一轮',
					prompt: '请再次尝试修复计算器。',
					focus: '点击下方 Neovim，回到原来的 Fix calculator 对话。',
					keys: '在普通模式下按 `Shift+A` 开始输入，输入后按 `Enter` 发送。',
					result: '与录制时一样，直接打开相同的修改，等待你再次审查。',
					check: '正在等待第二次审查打开。',
				},
				{
					title: '接受审查后的修改',
					focus: '点击 Neovim 中的第二次审查窗口。确认运算符改为 +。',
					keys: '在普通模式下按 `a` 接受修改。',
					result: '此标签页中的 calculator.lua 现在返回 left + right。',
					check: '正在等待文件更新。',
				},
				{
					title: '打开第二个 Session',
					command: ':LouiselmSessionNew',
					keys: '按 `Enter` 打开 Check calculator。',
					result: '打开新聊天。第一个 Session 仍然保留。',
					check: 'calculator.lua 已保存，内容为 return left + right。',
				},
				{
					title: '核对已保存的修复',
					prompt: '阅读 lua/calculator.lua 和 tests/calculator_spec.lua。已保存的代码满足 add(2, 3) == 5 吗？请简要说明。不要编辑文件或运行命令。',
					focus: '点击 Neovim 中的 Check calculator 聊天窗口。',
					keys: '在普通模式下按 `Shift+A` 开始输入，输入后按 `Enter` 发送。',
					result: '阅读录制的回复。Agent 只阅读了文件，没有运行测试。',
					check: '正在等待这个 Session 核对修复结果。',
				},
				{
					title: '返回第一个 Session',
					command: ':LouiselmSessionSwitch',
					core: '按 `Enter`，再按 `1` 选择 Fix calculator，按 `Enter` 确认。',
					enhanced: '按 `Enter`，再按 `上方向键` 选择 Fix calculator，按 `Enter` 确认。',
					result: '重新打开第一个聊天。核对结果仍在第二个 Session 中。',
					check: '保存的代码中 add(2, 3) 的结果为 5。Agent 没有运行测试。',
				},
			],
			teamSteps: [
				{
					title: '请求 Coordinator 分工',
					prompt: coordinateZh,
					focus: '在全新副本中，add(2, 3) 的结果又是 −1。点击“帮我输入”。',
					keys: '按 `Enter` 发送完整请求。也可以复制后按 `Ctrl+Shift+V`（Mac 按 `Cmd+V`）粘贴。',
					result: 'Coordinator 会提出两项分工，并负责审查两份报告。',
					check: '这是录制回放。此标签页不会启动工作 Session 或运行测试。',
				},
				{
					title: '打开分工审查窗口',
					command: ':LouiselmReviewAssignments',
					keys: '按 `Enter` 查看两项分工。',
					result: '阅读 Fix 和 Tests 可以做什么。由你决定是否启动。',
					check: '两个工作 Session 都还没有启动。',
				},
				{
					title: '审查两项分工',
					focus: '阅读两段节选。Fix 只能编辑一个文件。Tests 要等修复保存。',
					keys: '按 `A` 批准两项分工，按 `R` 拒绝，按 `q` 暂不决定。',
					result: 'A 会启动两段回放，各一次。编辑和测试还要分别批准。',
					check: '批准前两个工作 Session 都不会启动。',
				},
				{
					title: '切换到 Fix',
					command: ':LouiselmSessionSwitch', target: 2,
					result: 'Fix 请求修改一行代码。Tests 等待修复保存。',
					check: '你已批准分工。工具使用还未获批。',
				},
				{
					title: '审查 Fix 的修改',
					focus: '在差异窗口中对比 left - right 和 left + right。',
					keys: '按 `a` 允许这次修改。按 `d` 拒绝。',
					result: '接受后，修改会保存在此标签页。随后会显示 Fix 的报告。',
					check: '本次授权只允许编辑。',
				},
				{
					title: '阅读 Fix 的报告并切换到 Tests',
					command: ':LouiselmSessionSwitch', target: 3,
					result: 'Tests 请求在修复保存后运行一次已有的测试。',
					check: '文件已保存，使用 left + right。测试还需要批准。',
				},
				{
					title: '审查测试命令',
					focus: '阅读 Tests 中的命令。它指定了 tests/calculator_spec.lua。',
					keys: '按 `q` 查看选项。按 `下方向键` 选择 Allow once，再按 `Enter`。',
					result: '你将看到 Tests 的录制报告。浏览器不会运行测试。',
					check: '这次授权与编辑授权相互独立。',
				},
				{
					title: '阅读 Tests 的报告并回到 Coordinator',
					command: ':LouiselmSessionSwitch', target: 1,
					result: '回到同一个聊天窗口。两份报告送达前，Coordinator 的等待就结束了。',
					check: '录制时，Tests 在修复保存后运行了一次已有的测试，测试通过了。',
				},
				{
					title: '请求最终审查',
					prompt: followupZh,
					focus: 'Coordinator 的等待提前结束了。用户在同一个聊天窗口又发送了一条消息。',
					keys: '按 `Shift+A` 输入。按 `Enter` 发送。',
					result: 'Coordinator 阅读两份报告和两个文件。请阅读下方的审查结果。',
					check: '两份报告都已收到。不会启动新的工作 Session。',
				},
			],
			backToCheck: {
				title: '返回 Check calculator',
				command: ':LouiselmSessionSwitch',
				core: '按 `Enter`，再按 `2` 选择 Check calculator，按 `Enter` 确认。',
				enhanced: '按 `Enter`，再按 `下方向键` 选择 Check calculator，按 `Enter` 确认。',
				result: '重新打开第二个 Session。',
				check: '请在第二个 Session 中核对修复结果。',
			},
		},
	};

	const state = {
		phase: 'booting',
		error: null,
		version: null,
		language: 'en',
		profile: 'enhanced',
		exercise: new URLSearchParams(location.search).get('exercise') === '2' ? 2 : 1,
		step: 0,
		skipped: false,
		backToCheck: false,
		notice: undefined,
		turn: 0,
		stop: null,
		checkBuffer: null,
		initialBuffer: null,
	};
	const requestedProfile = new URLSearchParams(location.search).get('profile');
	if (requestedProfile === 'core') state.profile = 'core';
	const requestedLanguage = new URLSearchParams(location.search).get('language');
	if (requestedLanguage === 'zh-CN') state.language = 'zh-CN';
	globalThis.__louiselmDemo = state;
	let checkTimer;

	function text() {
		return COPY[state.language];
	}

	function steps() {
		return state.exercise === 2 ? text().teamSteps : text().steps;
	}

	function switchKeys(target) {
		const english = state.language === 'en';
		const name = ['Coordinator', 'Fix', 'Tests'][target - 1];
		const start = state.position || (target === 1 ? 3 : target - 1);
		const direction = target < start ? (english ? 'Up' : '上方向键') : (english ? 'Down' : '下方向键');
		const keys = state.profile === 'core' ? [target] : Array(Math.abs(target - start)).fill(direction);
		const choice = keys.map(key => '`' + key + '`').join(' ');
		return english ? `Press \`Enter\`, then ${choice} for ${name} and \`Enter\`.`
			: `按 \`Enter\`，再按 ${choice} 选择 ${name}，按 \`Enter\` 确认。`;
	}

	function statusText() {
		const template = text().statuses[state.phase] || text().statuses.booting;
		return template.replace('{version}', state.version || '').replace('{error}', state.error || 'unknown error');
	}

	function setPhase(phase) {
		state.phase = phase;
		elements.demoStatus.textContent = statusText();
		renderStep();
		document.dispatchEvent(new CustomEvent('louiselm-demo-state', { detail: { ...state } }));
	}

	function renderLanguage() {
		const value = text();
		document.documentElement.lang = state.language;
		document.title = value.title;
		elements.eyebrow.textContent = value.eyebrow;
		elements.title.textContent = value.title;
		elements.summary.textContent = value.summary;
		elements.profileTitle.textContent = value.profileTitle;
		elements.profileEnhancedTitle.textContent = value.profileEnhancedTitle;
		elements.profileEnhancedBody.textContent = value.profileEnhancedBody;
		elements.profileCoreTitle.textContent = value.profileCoreTitle;
		elements.profileCoreBody.textContent = value.profileCoreBody;
		elements.profileNote.textContent = state.exercise === 2 ? value.teamNote : value.profileNote;
		elements.statusLabel.textContent = value.statusLabel;
		elements.completionInstallLink.textContent = value.install;
		elements.fallbackInstallLink.textContent = value.install;
		elements.typeAction.textContent = value.type;
		elements.skipStep.textContent = value.skip;
		elements.resetDemo.textContent = value.reset;
		elements.replayDemo.textContent = value.replay;
		const otherProfile = state.profile === 'enhanced' ? value.profileCoreTitle : value.profileEnhancedTitle;
		elements.replayOtherProfile.textContent = value.replayOther.replace('{profile}', otherProfile);
		elements.fallbackTitle.textContent = value.fallbackTitle;
		elements.fallbackBody.textContent = value.fallbackBody;
		elements.fallbackList.replaceChildren(
			...value.fallbackItems.map((item) => Object.assign(document.createElement('li'), { textContent: item })),
		);
		elements.tutorLink.textContent = value.tutor;
		elements.demoStatus.textContent = statusText();
		for (const button of document.querySelectorAll('[data-language]')) {
			button.setAttribute('aria-pressed', String(button.dataset.language === state.language));
		}
		for (const button of document.querySelectorAll('[data-profile]')) {
			button.setAttribute('aria-pressed', String(button.dataset.profile === state.profile));
		}
		elements.shell.dataset.profile = state.profile;
		renderStep();
	}

	function renderStep() {
		elements.nextExercise.hidden = true;
		elements.shell.classList.toggle('-request', state.exercise === 2 && state.step === 0 && !state.stop && state.phase === 'ready');
		if (state.phase !== 'ready') {
			elements.step.hidden = true;
			elements.completion.hidden = true;
			elements.typeAction.hidden = true;
			elements.skipStep.hidden = true;
			return;
		}
		const copy = text();
		const guide = steps();
		if (state.stop || state.step >= guide.length) {
			const end = state.stop || (state.skipped ? 'skipped' : state.exercise === 2 ? 'reviewed' : 'completion');
			elements.completion.classList.toggle('-complete', end === 'completion' || end === 'reviewed');
			elements.nextExercise.hidden = end !== 'completion' && end !== 'stopped';
			elements.nextExercise.textContent = end === 'stopped' ? copy.retryTeam : copy.next;
			elements.completionTitle.textContent = copy[end + 'Title'];
			elements.completionBody.textContent = copy[end + 'Body'];
			elements.step.hidden = true;
			elements.completion.hidden = false;
			elements.typeAction.hidden = true;
			elements.skipStep.hidden = true;
			return;
		}
		const step = state.backToCheck ? copy.backToCheck : guide[state.step];
		const input = step.command || step.prompt;
		elements.step.hidden = false;
		elements.completion.hidden = true;
		elements.stepProgress.textContent = state.language === 'en'
			? `Exercise ${state.exercise} · Step ${state.step + 1} of ${guide.length}`
			: `练习 ${state.exercise} · 步骤 ${state.step + 1} / ${guide.length}`;
		elements.stepTitle.textContent = step.title;
		elements.stepFocusLabel.textContent = text().focus;
		elements.stepFocus.textContent = step.focus || text().commandFocus;
		elements.stepInputLabel.hidden = elements.stepInput.hidden = !input;
		elements.stepInputLabel.textContent =
			step.command ? text().command : step.prompt?.includes('\n\n') ? text().request : text().prompt;
		elements.stepInput.replaceChildren(...(input || '').split(/(?<=\n\n)/).map(paragraph =>
			Object.assign(document.createElement('span'), { textContent: paragraph })));
		elements.stepKeysLabel.textContent = text().keys;
		const keys = step.target ? switchKeys(step.target) : step.keys || step[state.profile];
		elements.stepKeys.replaceChildren(...keys.split('`').map((part, index) =>
			index % 2 ? Object.assign(document.createElement('kbd'), { textContent: part }) : part));
		elements.stepResultLabel.textContent = text().result;
		elements.stepResult.textContent = step.result;
		elements.stepCheckLabel.textContent = text().check;
		elements.stepCheck.textContent = state.skipped ? copy.preview : copy[state.notice] || step.check;
		elements.typeAction.hidden = !input;
		elements.skipStep.hidden = false;
	}

	function showFallback() {
		clearTimeout(checkTimer);
		elements.shell.classList.add('-fallback');
		elements.fallback.hidden = false;
		setPhase('unsupported');
	}

	function fail(error) {
		state.error = error instanceof Error ? error.message : String(error);
		setPhase('failed');
		console.error('LouiseLM demo bootstrap failed', error);
	}

	function loadScript(path) {
		return new Promise((resolve, reject) => {
			const script = document.createElement('script');
			script.src = path;
			script.onload = resolve;
			script.onerror = () => reject(new Error(`could not load ${path}`));
			document.body.append(script);
		});
	}

	async function loadRuntime() {
		const scripts = [
			'runtime/msgpackr.js',
			'runtime/msgpack.js',
			'runtime/msgpackrpc.js',
			'runtime/rpc.js',
			'runtime/app.js',
			'bundle.js',
		];
		if (state.profile === 'enhanced') scripts.push('vendor-bundle.js');
		for (const path of scripts) {
			await loadScript(path);
		}
	}

	function waitForUi() {
		return new Promise((resolve, reject) => {
			const timeout = setTimeout(() => {
				observer.disconnect();
				reject(new Error('Neovim did not attach within 45 seconds'));
			}, 45_000);
			const inspect = () => {
				if (elements.runtimeStatus.textContent === 'UI attached') {
					clearTimeout(timeout);
					observer.disconnect();
					resolve();
				}
			};
			const observer = new MutationObserver(inspect);
			observer.observe(elements.runtimeStatus, { childList: true, characterData: true, subtree: true });
			inspect();
		});
	}

	function fitGrid() {
		const measure = document.createElement('canvas').getContext('2d');
		if (!measure) throw new Error('Could not measure the Neovim font');
		const grid = elements.grid;
		let columns, rows, cellWidth;
		const resize = (width, height) => {
			if (columns === width && rows === height) return;
			columns = width;
			rows = height;
			globalThis.nvim.request('nvim_ui_try_resize', [columns, rows]).catch((error) => {
				observer.disconnect();
				redraw.disconnect();
				fail(error);
			});
		};
		const observer = new ResizeObserver(([entry]) => {
			const style = getComputedStyle(grid);
			measure.font = `${style.fontSize} ${style.fontFamily}`;
			cellWidth = measure.measureText('M').width;
			resize(
				Math.max(1, Math.floor(entry.contentRect.width / cellWidth)),
				Math.max(1, Math.floor(entry.contentRect.height / parseFloat(style.lineHeight))),
			);
		});
		// The runtime pads wide characters with a space. Shrink only an overflowing
		// frame painted at the requested width, never an old frame during resize.
		const redraw = new MutationObserver(() => {
			const excess = grid.scrollWidth - grid.clientWidth;
			if (excess > 0 && grid.textContent.indexOf('\n') === columns) {
				resize(Math.max(1, columns - Math.ceil(excess / cellWidth)), rows);
			}
		});
		// The document owns both observers across back/forward-cache restores.
		observer.observe(grid);
		redraw.observe(grid, { childList: true });
	}

	async function writeFile(path, content) {
		const chunkSize = 12_000;
		for (let offset = 0; offset < content.length || offset === 0; offset += chunkSize) {
			let end = Math.min(offset + chunkSize, content.length);
			if (end < content.length && /[\uD800-\uDBFF]/.test(content[end - 1])) end -= 1;
			const chunk = content.slice(offset, end);
			await globalThis.nvim.request('nvim_exec_lua', [
				`local path, bytes, append = ...
vim.fn.mkdir(vim.fs.dirname(path), "p")
local file, open_error = io.open(path, append and "ab" or "wb")
if not file then error(open_error) end
local ok, write_error = file:write(bytes)
file:close()
if not ok then error(write_error) end
return true`,
				[path, chunk, offset > 0],
			]);
			if (content.length === 0) break;
			if (end !== offset + chunkSize) offset = end - chunkSize;
		}
	}

	async function installFiles() {
		const groups = [globalThis.LOUISELM_DEMO_FILES];
		if (state.profile === 'enhanced') groups.push(globalThis.LOUISELM_DEMO_VENDOR?.files);
		for (const files of groups) {
			if (!Array.isArray(files) || files.length === 0) throw new Error('demo file bundle is empty');
			for (const file of files) await writeFile(file.path, file.content);
		}
	}

	function requestLua(source, args = []) {
		return globalThis.nvim.request('nvim_exec_lua', [source, args]);
	}

	async function initializeLouiseLM() {
		return requestLua(
			`local root, profile, language, exercise = ...
vim.opt.runtimepath:prepend(root)
vim.api.nvim_set_current_dir("/demo-project")
local runtime, runtime_error = require("louiselm.dev.demo").start({ project_root = "/demo-project", language = language, exercise = exercise })
if not runtime then error(runtime_error or "LouiseLM demo failed") end
if profile == "enhanced" then
  local vendor_root = "/home/user/.local/share/nvim/site/pack/louiselm/opt"
  vim.opt.runtimepath:prepend(vendor_root .. "/which-key.nvim")
  vim.opt.runtimepath:prepend(vendor_root .. "/snacks.nvim")
  require("snacks").setup({ picker = { enabled = true, ui_select = true } })
  vim.g.mapleader = " "
  vim.keymap.set("n", "<leader>lsn", "<cmd>LouiselmSessionNew<cr>", { desc = "LouiseLM session new" })
  vim.keymap.set("n", "<leader>lsw", "<cmd>LouiselmSessionSwitch<cr>", { desc = "LouiseLM session switch" })
  local which_key = require("which-key")
  which_key.setup({
    preset = "modern",
    delay = 120,
    notify = false,
    triggers = { { "<leader>", mode = "n" } },
    plugins = {
      marks = false,
      registers = false,
      spelling = { enabled = false },
      presets = {
        operators = false,
        motions = false,
        text_objects = false,
        windows = false,
        nav = false,
        z = false,
        g = false,
      },
    },
    icons = { mappings = false },
  })
  which_key.add({ { "<leader>l", group = "LouiseLM" } })
end
local version = vim.version()
return {
  version = string.format("%d.%d.%d%s", version.major, version.minor, version.patch, version.prerelease and "-dev" or ""),
  current_buffer = vim.api.nvim_buf_get_name(0),
  empty_prompt = vim.api.nvim_buf_get_lines(0, -2, -1, false)[1],
  profile = profile,
}`,
			[root, state.profile, state.language, state.exercise],
		);
	}

	// The review buffer is unnamed. Pair it with the pending permission on
	// the original Session. No draft or transcript text crosses this boundary.
	function inspectNvim() {
		return requestLua(`local initial, exercise = ...
local view = {
  current = vim.api.nvim_buf_get_name(0),
  assignments = vim.b.louiselm_assignments == true,
  sample = require("louiselm.dev.demo").sample_state("/demo-project"),
  review = vim.bo.filetype == "diff"
    and vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] == "louiselm diff: /demo-project/lua/calculator.lua",
}
for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
  if vim.api.nvim_buf_is_loaded(buffer) then
    local replay = vim.b[buffer].louiselm_replay
    if replay and replay.status ~= "disposed" then
      local name = vim.api.nvim_buf_get_name(buffer)
      if name == initial then
        view[exercise == 2 and "coordinator" or "fix"] = replay
        if view.current == name then view.position = 1 end
      elseif replay.worker then
        view[replay.worker] = replay
        if replay.worker == "tests" then view.testsVisible = vim.fn.bufwinid(buffer) ~= -1 end
        if view.current == name then view.position = replay.worker == "fix" and 2 or 3 end
      elseif replay.stage == "check" or replay.stage == "checked" then
        view.check = replay
        view.checkBuffer = name
      end
    end
  end
end
return view`, [state.initialBuffer, state.exercise]);
	}

	function observeTeam(view) {
		const { coordinator, fix, tests, sample, position } = view;
		if (!coordinator || !sample || coordinator.notice === 'changed') return { stop: 'changed' };
		const { stage, notice, turn } = coordinator;
		if (stage === 'coordinate' || stage === 'pending') {
			if (sample !== 'broken') return { stop: 'changed' };
			if (stage === 'coordinate') return { step: 0, notice, turn };
			return { step: view.assignments ? 2 : 1, notice: notice && 'followCommand', turn };
		}
		if (!fix || !tests || fix.stage === 'stopped' || tests.stage === 'stopped') return { stop: 'stopped' };
		if (sample !== (fix.stage === 'reported' ? 'fixed' : 'broken')) return { stop: 'changed' };
		if (stage === 'reviewed') return { step: 9 };
		if (view.review && fix.status === 'waiting_permission') return { step: 4 };
		// A picker over Fix is still a switch. Wait for Tests to own the visible Chat.
		if (!position) return view.testsVisible && tests.status === 'waiting_permission' ? { step: 6 } : null;
		const active = [coordinator, fix, tests][position - 1];
		const switching = { position, notice: active.notice && 'followCommand', turn: active.turn };
		if (fix.stage !== 'reported') return { step: 3, ...switching };
		if (tests.stage !== 'reported') return { step: 5, ...switching };
		if (position !== 1) return { step: 7, ...switching };
		return { step: 8, notice, turn };
	}

	function observe(view) {
		if (state.exercise === 2) return observeTeam(view);
		const { fix, check, current, sample } = view;
		if (!fix || !sample || (state.checkBuffer && state.checkBuffer !== view.checkBuffer)) return { stop: 'changed' };
		if (fix.stage === 'early') return { stop: sample === 'fixed' ? 'early' : 'changed' };
		if (fix.stage !== 'fixed') {
			if (sample !== 'broken' || fix.notice === 'changed') return { stop: 'changed' };
			const review = view.review && fix.status === 'waiting_permission';
			return { step: (fix.stage === 'retry' ? 2 : 0) + Number(review), notice: fix.notice, turn: fix.turn };
		}
		if (sample !== 'fixed') return { stop: 'changed' };
		if (!check) return { step: 4, notice: fix.notice && 'followCommand', turn: fix.turn };
		state.checkBuffer = view.checkBuffer;
		if (check.stage === 'checked' && check.status === 'ready') {
			if (current === view.checkBuffer) return { step: 6, notice: check.notice && 'followCommand', turn: check.turn };
			if (current === state.initialBuffer && state.step >= 6) return { step: 7 };
		}
		if (current === state.initialBuffer) return { step: 5, backToCheck: true };
		if (current !== view.checkBuffer) return null;
		return { step: 5, notice: check.notice, turn: check.turn };
	}

	async function checkProgress() {
		if (state.phase !== 'ready' || state.skipped || state.stop) return;
		try {
			const view = await inspectNvim();
			if (state.phase !== 'ready' || state.skipped) return;
			const next = observe(view);
			if (next && (next.stop || next.step !== state.step || !!next.backToCheck !== state.backToCheck ||
				next.notice !== state.notice || next.turn !== state.turn || next.position !== state.position)) {
				Object.assign(state, { notice: undefined, turn: undefined, backToCheck: false, position: undefined }, next);
				renderStep();
				document.dispatchEvent(new CustomEvent('louiselm-demo-state', { detail: { ...state } }));
			}
		} catch (error) {
			fail(error);
			return;
		}
		if (!state.stop && !state.skipped) checkTimer = setTimeout(checkProgress, 250);
	}

	let emptyPrompt;
	let typing = false;
	async function typeAction() {
		const step = state.step;
		const current = state.backToCheck ? text().backToCheck : steps()[step];
		const command = current?.command;
		const value = command || current?.prompt;
		if (!value || state.phase !== 'ready' || elements.typeAction.hidden || typing) return;
		typing = true;
		try {
			// Check and fill in one editor request. Escape would discard a command in progress.
			const result = await requestLua(
				`local command, value, chat, empty = ...
local mode = vim.fn.mode()
if mode == "c" then return "keptDraft" end
if vim.bo.filetype ~= "louiselm-session" or (mode ~= "n" and mode ~= "i") then return "notInChat" end
if command then
  vim.api.nvim_input((mode == "i" and "\\27" or "") .. value)
  return "readyToRun"
end
if vim.api.nvim_buf_get_name(0) ~= chat then return "notInChat" end
local row = vim.api.nvim_buf_line_count(0) - 1
local line = vim.api.nvim_buf_get_lines(0, row, row + 1, false)[1]
if line ~= empty and line ~= "> " then return "keptDraft" end
-- An empty last line can also be the continuation of a multiline draft.
local namespace = vim.api.nvim_get_namespaces()["louiselm.chat.prompt"]
if not namespace or #vim.api.nvim_buf_get_extmarks(0, namespace, {row, 0}, {row, 0}, {}) == 0 then
  return "keptDraft"
end
local lines = vim.split(value, "\\n", { plain = true })
vim.api.nvim_buf_set_text(0, row, #line, row, #line, lines)
vim.api.nvim_win_set_cursor(0, {row + #lines, #lines[#lines] + (#lines == 1 and #line or 0)})
if mode == "n" then vim.cmd("startinsert!") end
return "readyToSend"`,
				[!!command, value, step === 5 ? state.checkBuffer : state.initialBuffer, emptyPrompt],
			);
			if (state.step !== step || state.phase !== 'ready') return;
			elements.stepCheck.textContent = text()[result];
			elements.grid.focus();
		} catch (error) {
			elements.stepCheck.textContent = error instanceof Error ? error.message : String(error);
		} finally {
			typing = false;
		}
	}

	function restartWithProfile(profile, exercise = 1) {
		if (profile !== 'core' && profile !== 'enhanced') return;
		const url = new URL(location.href);
		url.searchParams.set('profile', profile);
		url.searchParams.set('language', state.language);
		if (exercise === 2) url.searchParams.set('exercise', '2');
		else url.searchParams.delete('exercise');
		location.replace(url);
	}

	async function boot() {
		if (!globalThis.crossOriginIsolated || window.innerWidth < 1024) {
			showFallback();
			return;
		}
		setPhase('booting');
		await loadRuntime();
		await waitForUi();
		fitGrid();
		setPhase('installing');
		await installFiles();
		const initialized = await initializeLouiseLM();
		state.version = initialized.version;
		state.initialBuffer = initialized.current_buffer;
		emptyPrompt = initialized.empty_prompt;
		elements.runtimeStatus.textContent = `LouiseLM ready · ${state.profile === 'enhanced' ? 'Enhanced' : 'Core'}`;
		setPhase('ready');
		checkProgress();
	}

	for (const button of document.querySelectorAll('[data-language]')) {
		button.addEventListener('click', async () => {
			const language = button.dataset.language;
			try {
				if (state.phase === 'ready') {
					await requestLua('local language = ...; vim.api.nvim_cmd({ cmd = "LouiselmDemoLanguage", args = { language } }, {}); return true', [language]);
				}
				state.language = language;
				renderLanguage();
			} catch (error) {
				elements.stepCheck.textContent = error instanceof Error ? error.message : String(error);
			}
		});
	}
	for (const button of document.querySelectorAll('[data-profile]')) {
		button.addEventListener('click', () => {
			if (button.dataset.profile !== state.profile) restartWithProfile(button.dataset.profile);
		});
	}
	elements.typeAction.addEventListener('click', typeAction);
	elements.skipStep.addEventListener('click', () => {
		clearTimeout(checkTimer);
		state.skipped = true;
		state.backToCheck = false;
		state.position = undefined;
		state.step += 1;
		renderStep();
	});
	elements.resetDemo.addEventListener('click', () => restartWithProfile(state.profile));
	elements.nextExercise.addEventListener('click', () => restartWithProfile(state.profile, 2));
	elements.replayDemo.addEventListener('click', () => restartWithProfile(state.profile));
	elements.replayOtherProfile.addEventListener('click', () => {
		restartWithProfile(state.profile === 'enhanced' ? 'core' : 'enhanced');
	});
	renderLanguage();
	boot().catch(fail);
})();
