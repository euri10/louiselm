#!/usr/bin/env node
// docs/phone-journey.html names real files, functions and phone texts.
// Fail when one disappears, so whoever changes it also reviews the page.
import { existsSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(fileURLToPath(new URL('..', import.meta.url)));
const read = (path) => readFileSync(join(root, path), 'utf8');

export function problems(page, source, strings) {
	const data = page.match(/const S=(\[.*?\n\]);/s);
	if (!data) return ['cannot find the step list'];
	const steps = JSON.parse(data[1]);
	const found = steps.length ? [] : ['the step list is empty'];
	steps.forEach((step, index) => {
		if (!step.f?.length) found.push(`step ${index + 1} names no code`);
		for (const [path, names] of step.f ?? []) {
			const text = source(path);
			if (text === undefined) {
				found.push(`step ${index + 1}: no file ${path}`);
				continue;
			}
			for (const name of names) {
				const last = name.split(/[.:]/).at(-1);
				const defined = new RegExp(`\\b(?:fn|fun|function)\\b[^(\\n]*\\b${last}\\b|\\b${last}\\s*=\\s*function\\b`);
				if (!defined.test(text)) found.push(`step ${index + 1}: no function ${name} in ${path}`);
			}
		}
		// Curly quotes in the failure line mark a label the phone really shows.
		// Two are not from the phone app: a Neovim message and an invented example.
		for (const [, label] of step.p.matchAll(/“([^”]+)”/g)) {
			if (/^(Prompt not sent|seen)$/.test(label)) continue;
			if (!strings.includes(label)) found.push(`step ${index + 1}: no phone text “${label}”`);
		}
	});
	return found;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
	const page = read('docs/phone-journey.html');
	const strings = read('android/app/src/main/res/values/strings.xml').replaceAll("\\'", "'");
	const source = (path) => (existsSync(join(root, path)) ? read(path) : undefined);
	const found = problems(page, source, strings);
	// Prove that the check can fail before trusting a clean result.
	const broken = [
		problems(page, () => undefined, strings),
		problems(page, () => '', strings),
		problems(page, source, ''),
		problems('', source, strings),
	];
	if (broken.some((list) => list.length === 0)) found.push('the check accepts a broken page');
	if (/<(?:script|link|img)[^>]+(?:src|href)=/i.test(page)) found.push('the page loads another file');
	if (found.length) {
		console.error(found.map((line) => `phone journey: ${line}`).join('\n'));
		console.error('Review docs/phone-journey.html after a change in the phone, service or Neovim code.');
		process.exit(1);
	}
	console.log('phone journey: every named file, function and phone text exists');
}
