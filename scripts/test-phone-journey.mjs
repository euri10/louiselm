#!/usr/bin/env node
// The three offline guides list the real code behind each part or step.
import { existsSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(fileURLToPath(new URL('..', import.meta.url)));
const read = (path) => readFileSync(join(root, path), 'utf8');

function defines(text, path, name) {
	if (!/^[\w.:]+$/.test(name)) return false;
	const id = name.replaceAll('.', '\\.');
	// Keep the Lua owner. A different table's new() is not this constructor.
	if (path.endsWith('.lua')) {
		return new RegExp('^\\s*(?:local\\s+)?(?:function\\s+' + id + '|' + id + '\\s*=\\s*function)\\s*\\(', 'm').test(text);
	}
	// Rust visibility can include a module path. Kotlin can name a receiver.
	return new RegExp('^\\s*(?:\\w+(?:\\([^)\\n]*\\))?\\s+)*(?:fn|fun)\\s+(?:<[^>\\n]+>\\s+)?(?:\\w+\\.)?' + id + '\\s*[(<]', 'm').test(text);
}

export function problems(page, source, strings, phone = false) {
	const data = page.match(/const S=(\[.*?\n\]);/s);
	if (!data) return ['cannot find the step list'];
	const steps = JSON.parse(data[1]);
	const found = steps.length ? [] : ['the step list is empty'];
	steps.forEach((step, index) => {
		const where = 'step ' + (index + 1);
		if (!step.f?.some(([, names]) => names.length)) found.push(where + ' names no code');
		const files = [];
		for (const [path, names] of step.f ?? []) {
			const text = source(path);
			if (text === undefined) {
				found.push(where + ': no file ' + path);
				continue;
			}
			files.push(text);
			for (const name of names) {
				if (!defines(text, path, name)) found.push(where + ': no function ' + name + ' in ' + path);
			}
		}
		// In the original phone guide only the failure line quotes Android labels.
		// The other guides reserve curly quotes throughout for actual screen text.
		const story = phone ? step.p : JSON.stringify(step);
		const android = phone || step.f?.some(([path]) => path.endsWith('.kt'));
		for (const [, label] of story.matchAll(/“([^”]+)”/g)) {
			if (phone && /^(Prompt not sent|seen)$/.test(label)) continue;
			if (android && strings.includes(`>${label}<`)) continue;
			if (!android && files.some(text => text.includes(`"${label}"`) || text.includes(`"${label}: "`))) continue;
			found.push(where + ': no screen text “' + label + '”');
		}
	});
	return found;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
	const strings = read('android/app/src/main/res/values/strings.xml').replaceAll("\\'", "'");
	const source = (path) => (existsSync(join(root, path)) ? read(path) : undefined);
	const index = read('docs/index.md');
	for (const guide of ['phone-journey', 'map', 'chat-journey', 'records-journey', 'usage-recall-journey', 'capture-journey', 'android-journey', 'sessions-journey', 'permissions-journey', 'coordination-journey']) {
		const path = 'docs/' + guide + '.html';
		const page = source(path) ?? '';
		const phone = guide === 'phone-journey';
		const found = problems(page, source, strings, phone);
		if (!index.includes('https://louiselm.com/docs/' + guide + '/')) found.push('missing docs index link');
		if (/<(?:script|link|img)[^>]+(?:src|href)=|@import|url\(/i.test(page)) found.push('the page loads another file');
		// Require each diagnostic, so an unrelated failure cannot satisfy a test.
		const emptyFiles = problems(page, () => '', '', phone);
		for (const [broken, reason] of [
			[problems(page, () => undefined, strings, phone), 'no file'],
			[emptyFiles, 'no function '],
			[emptyFiles, 'no screen text'],
			[problems('', source, strings, phone), 'cannot find the step list'],
		]) {
			if (!broken.some(line => line.includes(reason))) found.push('missing diagnostic: ' + reason);
		}
		if (found.length) {
			console.error(found.map(line => path + ': ' + line).join('\n'));
			process.exitCode = 1;
		} else {
			console.log(path + ': every named file, function and screen text exists');
		}
	}
}
