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
		replayDemo: document.getElementById('replay-demo'),
		replayOtherProfile: document.getElementById('replay-other-profile'),
		fallback: document.getElementById('fallback-panel'),
		fallbackTitle: document.getElementById('fallback-title'),
		fallbackBody: document.getElementById('fallback-body'),
		fallbackList: document.getElementById('fallback-list'),
		tutorLink: document.getElementById('tutor-link'),
	};

	const COPY = {
		en: {
			eyebrow: 'Recorded calculator exercise',
			title: 'LouiseLM Interactive Demo',
			summary: 'Local replay of OpenCode 2.7.0 with Muse Ember 1.1 Free. No Agent is connected. Neovim and your text stay in this tab.',
			profileTitle: 'Choose the Neovim experience',
			profileEnhancedTitle: 'Enhanced',
			profileEnhancedBody: 'Searchable Snacks pickers and which-key hints. Default.',
			profileCoreTitle: 'Core',
			profileCoreBody: 'LouiseLM with Neovim’s native numbered selectors.',
			profileNote:
				'Excerpts omit tool details, outer whitespace and three stray backticks after the last prompt. Changing profile restarts the exercise.',
			replayOther: 'Replay in {profile}',
			statusLabel: 'Status',
			install: 'Install LouiseLM locally',
			type: 'Type it for me',
			focus: 'Focus',
			prompt: 'Type this',
			command: 'Run',
			keys: 'Press',
			result: 'What happens',
			check: 'Progress',
			readyToSend: 'Text ready. Press Enter in Neovim to send.',
			readyToRun: 'Command ready. Press Enter in Neovim to run it.',
			keptDraft: 'Your draft is unchanged. Finish it in Neovim.',
			followCommand: 'This message has no recorded reply. Use the command above.',
			mismatch: 'Use the exact prompt above. There is no recording for your text.',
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
			profileNote: '提示和回复均为中文翻译。已省略工具细节、首尾空白和最后一条提示后的三个多余反引号。切换版本会重新开始练习。',
			replayOther: '使用{profile}重新导览',
			statusLabel: '状态',
			install: '在本机安装 LouiseLM',
			type: '帮我输入',
			focus: '焦点',
			prompt: '输入内容',
			command: '运行命令',
			keys: '按键',
			result: '预期结果',
			check: '当前进度',
			readyToSend: '已输入提示。请在 Neovim 中按 Enter 发送。',
			readyToRun: '已输入命令。请在 Neovim 中按 Enter 运行。',
			keptDraft: '已保留草稿，请在 Neovim 中继续编辑。',
			followCommand: '这条消息没有录制回复。请使用上方的命令。',
			mismatch: '没有与这条消息对应的录制片段。请按上方的提示原样输入。',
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
		elements.profileNote.textContent = value.profileNote;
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
		if (state.phase !== 'ready') {
			elements.step.hidden = true;
			elements.completion.hidden = true;
			elements.typeAction.hidden = true;
			elements.skipStep.hidden = true;
			return;
		}
		const copy = text();
		if (state.stop || state.step >= copy.steps.length) {
			const end = state.stop || (state.skipped ? 'skipped' : 'completion');
			elements.completion.classList.toggle('-complete', end === 'completion');
			elements.completionTitle.textContent = copy[end + 'Title'];
			elements.completionBody.textContent = copy[end + 'Body'];
			elements.step.hidden = true;
			elements.completion.hidden = false;
			elements.typeAction.hidden = true;
			elements.skipStep.hidden = true;
			return;
		}
		const step = state.backToCheck ? copy.backToCheck : copy.steps[state.step];
		const input = step.command || step.prompt;
		elements.step.hidden = false;
		elements.completion.hidden = true;
		elements.stepProgress.textContent = state.language === 'en'
			? `Step ${state.step + 1} of ${copy.steps.length}`
			: `步骤 ${state.step + 1} / ${copy.steps.length}`;
		elements.stepTitle.textContent = step.title;
		elements.stepFocusLabel.textContent = text().focus;
		elements.stepFocus.textContent = step.focus || text().commandFocus;
		elements.stepInputLabel.hidden = elements.stepInput.hidden = !input;
		elements.stepInputLabel.textContent = step.command ? text().command : text().prompt;
		elements.stepInput.textContent = input || '';
		elements.stepKeysLabel.textContent = text().keys;
		const keys = step.keys || step[state.profile];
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
			`local root, profile, language = ...
vim.opt.runtimepath:prepend(root)
vim.api.nvim_set_current_dir("/demo-project")
local runtime, runtime_error = require("louiselm.dev.demo").start({ project_root = "/demo-project", language = language })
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
			[root, state.profile, state.language],
		);
	}

	// The review buffer is unnamed. Pair it with the pending permission on
	// the original Session. No draft or transcript text crosses this boundary.
	function inspectNvim() {
		return requestLua(`local initial = ...
local view = {
  current = vim.api.nvim_buf_get_name(0),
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
        view.fix = replay
      elseif replay.stage == "check" or replay.stage == "checked" then
        view.check = replay
        view.checkBuffer = name
      end
    end
  end
end
return view`, [state.initialBuffer]);
	}

	function observe(view) {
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
				next.notice !== state.notice || next.turn !== state.turn)) {
				Object.assign(state, { notice: undefined, turn: undefined, backToCheck: false }, next);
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
		const current = state.backToCheck ? text().backToCheck : text().steps[step];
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
vim.api.nvim_buf_set_text(0, row, #line, row, #line, {value})
vim.api.nvim_win_set_cursor(0, {row + 1, #line + #value})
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

	function restartWithProfile(profile) {
		if (profile !== 'core' && profile !== 'enhanced') return;
		const url = new URL(location.href);
		url.searchParams.set('profile', profile);
		url.searchParams.set('language', state.language);
		location.assign(url);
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
		state.step += 1;
		renderStep();
	});
	elements.resetDemo.addEventListener('click', () => restartWithProfile(state.profile));
	elements.replayDemo.addEventListener('click', () => restartWithProfile(state.profile));
	elements.replayOtherProfile.addEventListener('click', () => {
		restartWithProfile(state.profile === 'enhanced' ? 'core' : 'enhanced');
	});
	renderLanguage();
	boot().catch(fail);
})();
