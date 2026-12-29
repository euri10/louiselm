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
			eyebrow: 'Experimental browser demo',
			title: 'LouiseLM Interactive Demo',
			summary: 'Real Neovim and LouiseLM, running locally in this tab. The guided Agent behavior is scripted.',
			profileTitle: 'Choose the Neovim experience',
			profileEnhancedTitle: 'Enhanced',
			profileEnhancedBody: 'Searchable Snacks pickers and which-key hints. Preselected.',
			profileCoreTitle: 'Core',
			profileCoreBody: 'LouiseLM with Neovim’s native numbered selectors.',
			profileNote:
				'Snacks and which-key are pinned, self-hosted demo extras—not LouiseLM dependencies. Changing profile restarts the tour.',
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
			verified: 'Verified in Neovim.',
			skippedTitle: 'End of the tour',
			skippedBody: 'You skipped some steps. Replay the tour to try them all.',
			notInChat: 'Return to the chat in Neovim to use assisted typing.',
			commandFocus: 'Click Neovim. Press Esc for Normal mode, then type the command with its colon.',
			scriptedProposal: 'I inspected the attached calculator',
			scriptedRejected: 'No file changed.',
			scriptedHandoff: 'Handoff received.',
			skip: 'Skip',
			reset: 'Reset',
			replay: 'Replay from the start',
			completionTitle: 'You completed the LouiseLM tour',
			completionBody:
				'You used real Session, permission, Resume, limit, and Handoff UI—without installing anything.',
			fallbackTitle: 'Read the static tour',
			fallbackBody:
				'The interactive demo needs a desktop browser, cross-origin isolation, and a physical keyboard.',
			fallbackItems: [
				'Prompt a named Agent Session with attached editor context.',
				'Review and accept or reject a proposed file edit.',
				'Resume, switch, inspect limits, and review a Handoff.',
			],
			tutor: 'Open the static Tutor',
			statuses: {
				booting: 'Starting Neovim WebAssembly…',
				installing: 'Loading LouiseLM and the disposable project…',
				ready: 'Ready—Neovim {version} is running locally in this tab.',
				failed: 'Could not start the demo: {error}',
				unsupported: 'Interactive runtime unavailable; the static tour is ready below.',
			},
			steps: [
				{
					title: 'Ask about the bug',
					prompt: 'Find and fix the calculator bug.',
					focus: 'Click Neovim below. The calculator file is already attached.',
					keys: 'In Normal mode, press `Shift+A` to start typing. Then press `Enter` to send.',
					result: 'The Agent proposes a change to calculator.lua and waits for your review.',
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
					result: 'A second proposal opens for review. The file is still unchanged.',
					check: 'Waiting for the second review to open.',
				},
				{
					title: 'Accept the reviewed edit',
					focus: 'Click the second calculator review in Neovim. Check the change to +.',
					keys: 'In Normal mode, press `a` to accept the change.',
					result: 'The copy of calculator.lua in this tab now returns left + right.',
					check: 'Waiting for the file to change.',
				},
				{
					title: 'Resume a saved Session',
					core: '`Enter`, then `1` for scripted-resume-1 and `Enter`.',
					enhanced: '`Enter`, then `Enter` again on scripted-resume-1.',
					result: 'The saved conversation opens in a separate chat.',
					check: 'Waiting for the saved messages.',
				},
				{
					title: 'Create a Session on another Agent',
					core: '`Enter`, then `2` for your-claude-here and `Enter`.',
					enhanced: '`Enter`, then `Down` to your-claude-here and `Enter`.',
					result: 'A new chat opens with your-claude-here. The other Sessions stay open.',
					check: 'Waiting for the new Session.',
				},
				{
					title: 'Switch back without losing either Session',
					core: '`Enter`, then `1` for Fix calculator and `Enter`.',
					enhanced: '`Enter`, then `Up` twice to Fix calculator and `Enter`.',
					result: 'You return to Fix calculator with its conversation intact.',
					check: 'Waiting for the original Session.',
				},
				{
					title: 'Inspect a simulated Agent limit',
					keys: '`Enter` to open the limits for your-codex-here.',
					result: 'The limits view briefly shows “Reached: rate_limit” before the tour moves on.',
					check: 'Waiting for the simulated limit.',
				},
				{
					title: 'Review a Handoff to another Agent',
					core: '`Enter`, then `2` for your-claude-here and `Enter`.',
					enhanced: '`Enter`, then `Down` to your-claude-here and `Enter`.',
					result: 'A Handoff draft opens. Review it before sending the task to the other Agent.',
					check: 'Waiting for the Handoff draft.',
					draft: {
						focus: 'Click the Handoff draft in Neovim. Replace the takeover task.',
						keys: 'In Normal mode, type /replace. Press `Enter`, `h`, then `Shift+C`. Type the task. Press `Esc`, then `Ctrl+S`.',
						result: 'The other Agent receives the task and the conversation in a new Session.',
						check: 'Waiting for the other Agent to confirm receipt.',
					},
				},
				{
					title: 'Return to the original Session',
					core: '`Enter`, then `1` for Fix calculator and `Enter`.',
					enhanced: '`Enter`, then `Up` three times to Fix calculator and `Enter`.',
					result: 'Fix calculator reopens. The Handoff stays in its own Session.',
					check: 'Waiting for the original Session.',
				},
			],
		},
		'zh-CN': {
			eyebrow: '实验性浏览器演示',
			title: 'LouiseLM 交互式演示',
			summary: '真正的 Neovim 与 LouiseLM 在此标签页本地运行；引导中的 Agent 行为由脚本驱动。',
			profileTitle: '选择 Neovim 体验',
			profileEnhancedTitle: '增强版',
			profileEnhancedBody: '可搜索的 Snacks 选择器与 which-key 按键提示；默认选中。',
			profileCoreTitle: '核心版',
			profileCoreBody: 'LouiseLM 配合 Neovim 原生编号选择器。',
			profileNote: 'Snacks 与 which-key 是固定版本、自托管的演示附加项，并非 LouiseLM 依赖。切换体验会重新开始导览。',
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
			verified: '已在 Neovim 中验证。',
			skippedTitle: '导览结束',
			skippedBody: '你跳过了部分步骤。可以重新开始，尝试所有步骤。',
			notInChat: '请回到 Neovim 的聊天窗口后再使用辅助输入。',
			commandFocus: '点击 Neovim，按 Esc 进入普通模式，然后输入含冒号的命令。',
			scriptedProposal: '我检查了已附加的计算器',
			scriptedRejected: '文件没有变化。',
			scriptedHandoff: '已收到 Handoff。',
			skip: '跳过',
			reset: '重置',
			replay: '从头再来',
			completionTitle: '你已完成 LouiseLM 导览',
			completionBody: '你使用了真实的 Session、权限、Resume、限额与 Handoff 界面，无需安装任何内容。',
			fallbackTitle: '阅读静态导览',
			fallbackBody: '交互式演示需要支持跨源隔离的桌面浏览器和实体键盘。',
			fallbackItems: [
				'向带编辑器上下文的命名 Agent Session 提交提示。',
				'审查、接受或拒绝文件修改。',
				'恢复与切换 Session、查看限额并审查 Handoff。',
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
					focus: '点击下方的 Neovim。计算器文件已附加。',
					keys: '在普通模式下按 `Shift+A` 开始输入，输入后按 `Enter` 发送。',
					result: 'Agent 提出对 calculator.lua 的修改，等待你审查。',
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
					result: '第二次修改提案打开，等待你审查。文件还没有改变。',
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
					title: '恢复已保存的 Session',
					core: '按 `Enter`，再按 `1` 选择 scripted-resume-1，按 `Enter` 确认。',
					enhanced: '按 `Enter`，选中 scripted-resume-1 后再按 `Enter`。',
					result: '已保存的对话在单独的聊天窗口中打开。',
					check: '正在等待加载已保存的消息。',
				},
				{
					title: '在另一个 Agent 上创建 Session',
					core: '按 `Enter`，再按 `2` 选择 your-claude-here，按 `Enter` 确认。',
					enhanced: '按 `Enter`，再按 `下方向键` 选择 your-claude-here，按 `Enter` 确认。',
					result: '与 your-claude-here 的新对话打开。其他 Session 仍然保留。',
					check: '正在等待新 Session。',
				},
				{
					title: '切回且不丢失 Session',
					core: '按 `Enter`，再按 `1` 选择 Fix calculator，按 `Enter` 确认。',
					enhanced: '按 `Enter`，再按两次 `上方向键` 选择 Fix calculator，按 `Enter` 确认。',
					result: '回到 Fix calculator，原有对话仍然保留。',
					check: '正在等待切回原始 Session。',
				},
				{
					title: '查看模拟的 Agent 限额',
					keys: '按 `Enter` 查看 your-codex-here 的限额。',
					result: '限额窗口短暂显示“Reached: rate_limit”，随后导览进入下一步。',
					check: '正在等待模拟限额。',
				},
				{
					title: '审查交给另一个 Agent 的 Handoff',
					core: '按 `Enter`，再按 `2` 选择 your-claude-here，按 `Enter` 确认。',
					enhanced: '按 `Enter`，再按 `下方向键` 选择 your-claude-here，按 `Enter` 确认。',
					result: 'Handoff 草稿打开。请先审查，再将任务发送给另一个 Agent。',
					check: '正在等待 Handoff 草稿。',
					draft: {
						focus: '点击 Neovim 中的 Handoff 草稿，替换接手任务。',
						keys: '在普通模式下输入 /replace，依次按 `Enter`、`h`、`Shift+C`。输入任务后按 `Esc`，再按 `Ctrl+S`。',
						result: '另一个 Agent 在新 Session 中收到任务和对话内容。',
						check: '正在等待另一个 Agent 确认收到任务。',
					},
				},
				{
					title: '返回原始 Session',
					core: '按 `Enter`，再按 `1` 选择 Fix calculator，按 `Enter` 确认。',
					enhanced: '按 `Enter`，再按三次 `上方向键` 选择 Fix calculator，按 `Enter` 确认。',
					result: '重新打开 Fix calculator。Handoff 仍在独立的 Session 中。',
					check: '正在等待切回原始 Session。',
				},
			],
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
		handoffDraft: false,
		initialBuffer: null,
	};
	const requestedProfile = new URLSearchParams(location.search).get('profile');
	if (requestedProfile === 'core') state.profile = 'core';
	const requestedLanguage = new URLSearchParams(location.search).get('language');
	if (requestedLanguage === 'zh-CN') state.language = 'zh-CN';
	globalThis.__louiselmDemo = state;
	const BROKEN_EXPRESSION = 'return left - right';
	const FIXED_EXPRESSION = 'return left + right';
	const stepDefinitions = [
		{ check: (view) => view.calculatorReview },
		{
			check: (view) => view.file.includes(BROKEN_EXPRESSION) &&
				scriptedCount(view.buffers[state.initialBuffer], 'scriptedRejected') > 0,
		},
		{
			check: (view) => view.calculatorReview &&
				scriptedCount(view.buffers[state.initialBuffer], 'scriptedProposal') >= 2,
		},
		{ check: (view) => view.file.includes(FIXED_EXPRESSION) },
		{
			command: ':LouiselmResume',
			check: (view) => view.currentText.includes('source=loaded') && view.currentText.includes('scripted-resume-1'),
		},
		{ command: ':LouiselmSessionNew', check: (view) => view.currentText.startsWith('# your-claude-here/scripted-new-') },
		{ command: ':LouiselmSessionSwitch', check: (view) => view.current === state.initialBuffer },
		{
			command: ':LouiselmLimits',
			enter: () => requestLua('vim.cmd.LouiselmDemoLimit(); return true'),
			check: (view) => view.current.startsWith('louiselm://limits/') && view.currentText.includes('Reached: rate_limit'),
		},
		{
			command: ':LouiselmHandOff',
			enter: () => requestLua('if vim.api.nvim_buf_get_name(0):match("^louiselm://limits/") then vim.api.nvim_buf_delete(0, { force = true }) end; return true'),
			check: (view) => scriptedCount(view.currentText, 'scriptedHandoff') > 0,
		},
		{ command: ':LouiselmSessionSwitch', check: (view) => view.current === state.initialBuffer },
	];
	let waitForChange = false;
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
		if (state.step >= stepDefinitions.length) {
			elements.completionTitle.textContent = state.skipped ? text().skippedTitle : text().completionTitle;
			elements.completionBody.textContent = state.skipped ? text().skippedBody : text().completionBody;
			elements.step.hidden = true;
			elements.completion.hidden = false;
			elements.typeAction.hidden = true;
			elements.skipStep.hidden = true;
			return;
		}
		const step = text().steps[state.step];
		const current = state.handoffDraft ? step.draft : step;
		const command = !state.handoffDraft && stepDefinitions[state.step].command;
		const input = state.handoffDraft ? 'verify the calculator fix' : command || step.prompt;
		elements.step.hidden = false;
		elements.completion.hidden = true;
		elements.stepProgress.textContent = `${state.language === 'en' ? 'Step' : '步骤'} ${state.step + 1} ${state.language === 'en' ? 'of' : '/'} ${stepDefinitions.length} · ${state.language === 'en' ? 'about 7 minutes' : '约 7 分钟'}`;
		elements.stepTitle.textContent = step.title;
		elements.stepFocusLabel.textContent = text().focus;
		elements.stepFocus.textContent = current.focus || text().commandFocus;
		elements.stepInputLabel.hidden = elements.stepInput.hidden = !input;
		elements.stepInputLabel.textContent = command ? text().command : text().prompt;
		elements.stepInput.textContent = input || '';
		elements.stepKeysLabel.textContent = text().keys;
		const keys = current.keys || current[state.profile];
		elements.stepKeys.replaceChildren(...keys.split('`').map((part, index) =>
			index % 2 ? Object.assign(document.createElement('kbd'), { textContent: part }) : part));
		elements.stepResultLabel.textContent = text().result;
		elements.stepResult.textContent = current.result;
		elements.stepCheckLabel.textContent = text().check;
		elements.stepCheck.textContent = current.check;
		elements.typeAction.hidden = !input || state.handoffDraft;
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
  vim.keymap.set("n", "<leader>lr", "<cmd>LouiselmResume<cr>", { desc = "LouiseLM resume session" })
  vim.keymap.set("n", "<leader>lsn", "<cmd>LouiselmSessionNew<cr>", { desc = "LouiseLM session new" })
  vim.keymap.set("n", "<leader>lsw", "<cmd>LouiselmSessionSwitch<cr>", { desc = "LouiseLM session switch" })
  vim.keymap.set("n", "<leader>lH", "<cmd>LouiselmHandOff<cr>", { desc = "LouiseLM hand off session" })
  vim.keymap.set("n", "<leader>lL", "<cmd>LouiselmLimits<cr>", { desc = "LouiseLM inspect limits" })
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

	// Changing language only affects future replies. Earlier proposals stay in their original language.
	function scriptedCount(transcript = '', field) {
		return transcript.split('\n').filter((line) =>
			Object.values(COPY).some((copy) => line.startsWith(copy[field]))).length;
	}

	async function inspectNvim() {
		const result = await requestLua(`local result = {
  current = vim.api.nvim_buf_get_name(0),
  calculatorReview = vim.bo.filetype == "diff"
    and vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] == "louiselm diff: /demo-project/lua/calculator.lua",
  buffers = {},
  file = "",
}
for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
  if vim.api.nvim_buf_is_valid(buffer) then
    local name = vim.api.nvim_buf_get_name(buffer)
    if name:match("^louiselm[:%-]") then
      result.buffers[name] = table.concat(vim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\\n")
    end
  end
end
local ok, lines = pcall(vim.fn.readfile, "/demo-project/lua/calculator.lua")
if ok then result.file = table.concat(lines, "\\n") end
return result`);
		result.currentText = result.buffers[result.current] || '';
		return result;
	}

	async function enterStep() {
		const step = state.step;
		renderStep();
		const enter = stepDefinitions[step]?.enter;
		if (enter) {
			try {
				await enter();
			} catch (error) {
				console.warn('LouiseLM demo step setup failed', error);
			}
		}
		if (step === state.step && step < stepDefinitions.length) scheduleCheck(100);
	}

	function advance(skipped = false) {
		clearTimeout(checkTimer);
		state.skipped ||= skipped;
		// After Skip the target may already be visible, especially the original Session.
		waitForChange = skipped;
		state.handoffDraft = false;
		state.step += 1;
		document.dispatchEvent(new CustomEvent('louiselm-demo-state', { detail: { ...state } }));
		enterStep();
	}

	function scheduleCheck(delay = 300) {
		clearTimeout(checkTimer);
		checkTimer = setTimeout(checkProgress, delay);
	}

	async function checkProgress() {
		const step = state.step;
		if (state.phase !== 'ready' || step >= stepDefinitions.length) return;
		try {
			const view = await inspectNvim();
			if (step !== state.step || state.phase !== 'ready') return;
			const draft = !!text().steps[step].draft && view.current.startsWith('louiselm://handoff-');
			if (draft !== state.handoffDraft) {
				state.handoffDraft = draft;
				renderStep();
			}
			if (!stepDefinitions[step].check(view)) {
				waitForChange = false;
			} else if (!waitForChange) {
				elements.stepCheck.textContent = text().verified;
				elements.typeAction.hidden = true;
				checkTimer = setTimeout(advance, 450);
				return;
			}
		} catch (error) {
			console.debug('LouiseLM demo verification is waiting for Neovim input', error);
		}
		if (step === state.step) scheduleCheck();
	}

	let emptyPrompt;
	let typing = false;
	async function typeAction() {
		const step = state.step;
		const command = stepDefinitions[step]?.command;
		const value = command || text().steps[step]?.prompt;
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
				[!!command, value, state.initialBuffer, emptyPrompt],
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
		enterStep();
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
	elements.skipStep.addEventListener('click', () => advance(true));
	elements.resetDemo.addEventListener('click', () => location.reload());
	elements.replayDemo.addEventListener('click', () => location.reload());
	elements.replayOtherProfile.addEventListener('click', () => {
		restartWithProfile(state.profile === 'enhanced' ? 'core' : 'enhanced');
	});
	renderLanguage();
	boot().catch(fail);
})();
