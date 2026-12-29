#!/usr/bin/env node
// Builds the generated inputs of the documentation site from the repository's
// own Markdown, CSV and Luau files. Nothing generated is committed; run it
// before `astro dev` or `astro build` (see the scripts in package.json).
//
//   src/content/docs/       pages (plain .md, four .mdx)
//   src/content/fragments/  plain .md bodies that pages embed through MdFragment
//   src/data/*.json         benchmark, quick-start and example data
//   public/data/            the benchmark CSVs offered for download
//
// Fragments and pages that carry Luau prose are plain .md on purpose: in MDX a
// bare `<A>` or `{ Entity }` is parsed as JSX. The .mdx pages only hold text
// written in this file and are checked for stray `{` and `<`.
//
// Every expectation is checked. A missing section, CSV row, Studio row, an
// inconsistent `rounds`/`frames`, a mismatch between the README and DESIGN.md
// Studio tables, or a relative link to a file that does not exist throws, and
// the process exits 1 with the reason.

import { copyFileSync, existsSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { REPO_URL, withBase } from '../src/lib/site.mjs';

const SITE_DIR = path.resolve(fileURLToPath(new URL('../', import.meta.url)));
const ROOT = path.resolve(SITE_DIR, '../..');
const BLOB_URL = `${REPO_URL}/blob/main/`;
const TREE_URL = `${REPO_URL}/tree/main/`;
const VERBOSE = process.argv.includes('--verbose');

// Nothing about a release is written down here. The Studio session's date and
// version come from the "### <date> session (v<version>)" heading in
// docs/DESIGN.md, and those of the Lune runs from benchmarks/results/*.meta.json. A run
// can be older than the release.
const SESSION_HEADING = /^(\d{1,2} \w+ \d{4}) session \(v(\d+\.\d+\.\d+)\)$/;

// ---------------------------------------------------------------------------
// Small utilities
// ---------------------------------------------------------------------------

function fail(message) {
	throw new Error(message);
}

function assert(condition, message) {
	if (!condition) fail(message);
}

function readText(rel) {
	const abs = path.join(ROOT, rel);
	assert(existsSync(abs), `missing input file: ${rel}`);
	return readFileSync(abs, 'utf8').replace(/^﻿/, '').replace(/\r\n?/g, '\n');
}

function ensureDir(abs) {
	mkdirSync(abs, { recursive: true });
}

function writeOut(abs, text) {
	ensureDir(path.dirname(abs));
	writeFileSync(abs, text.endsWith('\n') ? text : `${text}\n`);
}

function writeJson(rel, data) {
	writeOut(path.join(SITE_DIR, rel), JSON.stringify(data, null, 2));
}

function median(values) {
	const sorted = [...values].sort((a, b) => a - b);
	const mid = sorted.length >> 1;
	return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

function mean(values) {
	return values.reduce((a, b) => a + b, 0) / values.length;
}

function num(text, what) {
	const value = Number(String(text).replace(/,/g, ''));
	assert(Number.isFinite(value), `${what}: "${text}" is not a number`);
	return value;
}

// ---------------------------------------------------------------------------
// Markdown structure (fence-aware)
// ---------------------------------------------------------------------------

const FENCE = /^(\s*(?:>\s?)*)(`{3,}|~{3,})(.*)$/;
const HEADING = /^ {0,3}(#{1,6})[ \t]+(.+?)[ \t]*$/;

/** kind per line: 'text', 'open' (opening fence), 'code', 'close' (closing fence). */
function classify(lines) {
	const kinds = new Array(lines.length);
	let open = null;
	for (let i = 0; i < lines.length; i++) {
		const m = FENCE.exec(lines[i]);
		if (!open) {
			if (m && !(m[2][0] === '`' && m[3].includes('`'))) {
				open = { ch: m[2][0], len: m[2].length };
				kinds[i] = 'open';
			} else {
				kinds[i] = 'text';
			}
		} else if (m && m[2][0] === open.ch && m[2].length >= open.len && m[3].trim() === '') {
			open = null;
			kinds[i] = 'close';
		} else {
			kinds[i] = 'code';
		}
	}
	assert(open === null, 'unterminated code fence');
	return kinds;
}

function headingsOf(lines) {
	const kinds = classify(lines);
	const out = [];
	for (let i = 0; i < lines.length; i++) {
		if (kinds[i] !== 'text') continue;
		const m = HEADING.exec(lines[i]);
		if (m) out.push({ index: i, level: m[1].length, text: m[2].replace(/\s+#+\s*$/, '').trim() });
	}
	return out;
}

/** The text of a heading as the browser sees it, which is what the id is made from. */
function headingPlainText(text) {
	return text
		.replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
		.replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
		.replace(/`/g, '')
		.replace(/[*]/g, '')
		.replace(/<[^>]+>/g, '');
}

/** github-slugger, as Astro's heading ids use it. */
function slugify(text) {
	return headingPlainText(text)
		.toLowerCase()
		.replace(/[^\p{L}\p{M}\p{N}\p{Pc}\- ]/gu, '')
		.replace(/ /g, '-');
}

function slugSetOf(markdown) {
	const seen = new Map();
	const slugs = new Set();
	for (const h of headingsOf(markdown.split('\n'))) {
		const base = slugify(h.text);
		const count = seen.get(base) ?? 0;
		seen.set(base, count + 1);
		slugs.add(count === 0 ? base : `${base}-${count}`);
	}
	return slugs;
}

/** Lines of the section with exactly this heading, up to the next heading of the same or a higher level. */
function section(markdown, level, matcher, label) {
	const lines = markdown.split('\n');
	const heads = headingsOf(lines);
	const found = heads.filter((h) => h.level === level && (typeof matcher === 'string' ? h.text === matcher : matcher(h.text)));
	assert(found.length === 1, `expected exactly one ${'#'.repeat(level)} section "${label ?? matcher}", found ${found.length}`);
	const head = found[0];
	const next = heads.find((h) => h.index > head.index && h.level <= level);
	const end = next ? next.index : lines.length;
	return { title: head.text, level, body: trimBlank(lines.slice(head.index + 1, end)).join('\n') };
}

function trimBlank(lines) {
	let a = 0;
	let b = lines.length;
	while (a < b && lines[a].trim() === '') a++;
	while (b > a && lines[b - 1].trim() === '') b--;
	return lines.slice(a, b);
}

/** Removes the single leading `# Title` line. The page title comes from frontmatter. */
function stripH1(markdown, file) {
	const lines = markdown.split('\n');
	let first = 0;
	while (first < lines.length && lines[first].trim() === '') first++;
	assert(/^# \S/.test(lines[first] ?? ''), `${file} does not start with a "# Title" line`);
	const rest = lines.slice(first + 1);
	const others = headingsOf(rest).filter((h) => h.level === 1);
	assert(others.length === 0, `${file} has a second level-1 heading: "${others[0]?.text}"`);
	return trimBlank(rest).join('\n');
}

/** First fenced blocks of a section: [{ info, code }]. */
function fencedBlocks(markdown) {
	const lines = markdown.split('\n');
	const kinds = classify(lines);
	const blocks = [];
	let current = null;
	for (let i = 0; i < lines.length; i++) {
		if (kinds[i] === 'open') {
			current = { info: FENCE.exec(lines[i])[3].trim(), lines: [], start: i };
		} else if (kinds[i] === 'code') {
			current.lines.push(lines[i]);
		} else if (kinds[i] === 'close') {
			blocks.push({ info: current.info, code: current.lines.join('\n'), start: current.start, end: i });
			current = null;
		}
	}
	return { blocks, lines };
}

// ---------------------------------------------------------------------------
// Link rewriting
// ---------------------------------------------------------------------------

// Repository files that have a page of their own on the site.
const SITE_ROUTES = {
	'docs/API.md': '/api/',
	'docs/DESIGN.md': '/design/',
	'docs/SCHEMA_CHECK.md': '/schema-check/',
	'docs/UPGRADING.md': '/upgrading/',
	'examples/player-state/README.md': '/example/',
	'CHANGELOG.md': '/changelog/',
};

// What a link whose label is just the file path reads as on the site.
const FRIENDLY_LABELS = {
	'docs/API.md': 'the API reference',
	'docs/DESIGN.md': 'the design notes',
	'docs/SCHEMA_CHECK.md': 'the schema check guide',
	'docs/UPGRADING.md': 'the upgrade guide',
	'examples/player-state/README.md': 'the player-state example',
	'CHANGELOG.md': 'the changelog',
};

const slugCache = new Map();
function slugsOfFile(rel) {
	if (!slugCache.has(rel)) slugCache.set(rel, slugSetOf(readText(rel)));
	return slugCache.get(rel);
}

const rewrittenLinks = [];

/**
 * Rewrites one link target. `ctx.srcFile` is the repo-relative path of the file
 * the text came from, `ctx.anchorBase` the route that pure `#anchor` links should
 * point at when the text is embedded in a page other than its own (fragments).
 */
function rewriteTarget(raw, ctx) {
	if (/^(?:https?:|mailto:|tel:)/i.test(raw) || raw.startsWith('//')) return raw;

	if (raw.startsWith('#')) {
		const anchor = raw.slice(1);
		if (anchor) {
			assert(slugsOfFile(ctx.srcFile).has(anchor), `${ctx.srcFile}: link "${raw}" points at a heading that does not exist`);
		}
		return ctx.anchorBase ? `${withBase(ctx.anchorBase)}${raw}` : raw;
	}

	const hash = raw.indexOf('#');
	const rel = hash < 0 ? raw : raw.slice(0, hash);
	const anchor = hash < 0 ? '' : raw.slice(hash + 1);
	assert(rel !== '', `${ctx.srcFile}: empty link target "${raw}"`);
	assert(!/^[a-z][a-z0-9+.-]*:/i.test(rel), `${ctx.srcFile}: unsupported link scheme in "${raw}"`);

	const resolved = path.posix.normalize(path.posix.join(path.posix.dirname(ctx.srcFile), decodeURI(rel)));
	assert(!resolved.startsWith('..') && !path.posix.isAbsolute(resolved), `${ctx.srcFile}: link "${raw}" leaves the repository`);
	const abs = path.join(ROOT, resolved);
	assert(existsSync(abs), `${ctx.srcFile}: link "${raw}" points at ${resolved}, which does not exist`);

	const route = SITE_ROUTES[resolved];
	if (route) {
		if (anchor) assert(slugsOfFile(resolved).has(anchor), `${ctx.srcFile}: link "${raw}" points at "#${anchor}", which is not a heading of ${resolved}`);
		return anchor ? `${withBase(route)}#${anchor}` : withBase(route);
	}

	const isDir = statSync(abs).isDirectory();
	return `${isDir ? TREE_URL : BLOB_URL}${resolved}${anchor ? `#${anchor}` : ''}`;
}

const LINK = /(!?)\[((?:[^\[\]]|\[[^\]]*\])*)\]\(\s*(<[^>]*>|[^)\s]*)(\s+(?:"[^"]*"|'[^']*'))?\s*\)/g;

/** Replaces inline code spans by placeholders so that nothing inside them is rewritten. */
function maskCode(line) {
	const spans = [];
	let out = '';
	let i = 0;
	while (i < line.length) {
		if (line[i] !== '`') {
			out += line[i++];
			continue;
		}
		let n = 0;
		while (line[i + n] === '`') n++;
		let found = -1;
		let j = i + n;
		while (j < line.length) {
			const k = line.indexOf('`', j);
			if (k < 0) break;
			let m = 0;
			while (line[k + m] === '`') m++;
			if (m === n) {
				found = k;
				break;
			}
			j = k + m;
		}
		if (found < 0) {
			out += line.slice(i, i + n);
			i += n;
		} else {
			spans.push(line.slice(i, found + n));
			out += `\u0000${spans.length - 1}\u0000`;
			i = found + n;
		}
	}
	return { out, spans };
}

function unmask(text, spans) {
	return text.replace(/\u0000(\d+)\u0000/g, (_, k) => spans[Number(k)]);
}

function rewriteLinksInLine(line, ctx) {
	const refDef = /^(\s{0,3}\[[^\]]+\]:\s*)(\S+)(.*)$/.exec(line);
	assert(!refDef || /^(?:https?:|mailto:)/i.test(refDef[2]), `${ctx.srcFile}: reference-style link definitions are not supported: ${line.trim()}`);

	const { out, spans } = maskCode(line);
	const replaced = out.replace(LINK, (match, bang, label, rawTarget, title, offset) => {
		let target = rawTarget;
		const angled = target.startsWith('<');
		if (angled) target = target.slice(1, -1);
		if (bang) {
			assert(/^(?:https?:|data:)/i.test(target), `${ctx.srcFile}: relative image "${target}" is not supported`);
			return match;
		}
		const next = rewriteTarget(target, ctx);
		if (next === target) return match;

		let text = unmask(label, spans);
		const bare = target.split('#')[0];
		const normalized = path.posix.normalize(path.posix.join(path.posix.dirname(ctx.srcFile), bare));
		if (text.trim() === bare && FRIENDLY_LABELS[normalized]) {
			let friendly = FRIENDLY_LABELS[normalized];
			const prefix = out.slice(0, offset).replace(/^\s*(?:[-*+]\s+|>\s*|\d+\.\s+)*/, '');
			if (prefix === '' || /[.!?]\s+$/.test(prefix)) friendly = friendly[0].toUpperCase() + friendly.slice(1);
			text = friendly;
		}
		rewrittenLinks.push(`${ctx.srcFile}: ${target} -> ${next}  [${text}]`);
		return `[${text}](${next}${title ?? ''})`;
	});
	return unmask(replaced, spans);
}

/**
 * The transformation applied to everything that is emitted: links to site
 * routes or to GitHub, `lua` fences become `luau`, headings move by `shift`.
 */
function transform(markdown, ctx) {
	const lines = markdown.split('\n');
	const kinds = classify(lines);
	const shift = ctx.shift ?? 0;
	for (let i = 0; i < lines.length; i++) {
		if (kinds[i] === 'open') {
			const m = FENCE.exec(lines[i]);
			const words = m[3].trim().split(/\s+/);
			if (words[0] === 'lua') {
				words[0] = 'luau';
				lines[i] = `${m[1]}${m[2]}${words.join(' ')}`;
			}
		} else if (kinds[i] === 'text') {
			const h = HEADING.exec(lines[i]);
			if (h && shift !== 0) {
				const level = h[1].length + shift;
				assert(level >= 1 && level <= 6, `${ctx.srcFile}: heading "${h[2]}" would move to level ${level}`);
				lines[i] = `${'#'.repeat(level)} ${h[2]}`;
			}
			lines[i] = rewriteLinksInLine(lines[i], ctx);
		}
	}
	return lines.join('\n');
}

/** Plain text of one paragraph of Markdown, for JSON fields that are shown as text. */
function plainText(markdown) {
	return markdown
		.replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
		.replace(/`/g, '')
		.replace(/\s+/g, ' ')
		.trim();
}

// ---------------------------------------------------------------------------
// Frontmatter and page assembly
// ---------------------------------------------------------------------------

function frontmatter({ title, description, template, toc }) {
	const lines = ['---', `title: ${JSON.stringify(title)}`, `description: ${JSON.stringify(description)}`];
	if (template) lines.push(`template: ${template}`);
	lines.push('editUrl: false');
	if (toc) lines.push(`tableOfContents: { minHeadingLevel: ${toc.min}, maxHeadingLevel: ${toc.max} }`);
	lines.push('---', '');
	return lines.join('\n');
}

/**
 * MDX parses `{` and `<` as JSX. The .mdx pages are written in this file, so
 * check that nothing but component lines and code carries them.
 */
function assertMdxSafe(name, text) {
	const lines = text.replace(/^---\n[\s\S]*?\n---\n/, '').split('\n');
	const kinds = classify(lines);
	lines.forEach((line, i) => {
		if (kinds[i] !== 'text') return;
		if (/^\s*(?:import\s|<\/?[A-Z][A-Za-z]*[\s/>])/.test(line)) return;
		const prose = maskCode(line).out;
		assert(!/[{}<]/.test(prose), `${name}:${i + 1}: raw "{", "}" or "<" in MDX prose: ${line.trim()}`);
	});
}

function mdxEscape(text) {
	return text.replace(/[{}<>]/g, (c) => `\\${c}`);
}

// ---------------------------------------------------------------------------
// Data: benchmarks.json
// ---------------------------------------------------------------------------

function parseCsv(text, file) {
	const rows = [];
	let row = [];
	let field = '';
	let quoted = false;
	for (let i = 0; i < text.length; i++) {
		const c = text[i];
		if (quoted) {
			if (c === '"' && text[i + 1] === '"') {
				field += '"';
				i++;
			} else if (c === '"') {
				quoted = false;
			} else {
				field += c;
			}
		} else if (c === '"') {
			quoted = true;
		} else if (c === ',') {
			row.push(field);
			field = '';
		} else if (c === '\n') {
			row.push(field);
			rows.push(row);
			row = [];
			field = '';
		} else {
			field += c;
		}
	}
	if (field !== '' || row.length) {
		row.push(field);
		rows.push(row);
	}
	assert(rows.length > 1, `${file} is empty`);
	const header = rows[0];
	return rows.slice(1).map((cells, n) => {
		assert(cells.length === header.length, `${file}: line ${n + 2} has ${cells.length} fields, expected ${header.length}`);
		return Object.fromEntries(header.map((name, i) => [name, cells[i]]));
	});
}

const WORKLOADS = [
	{ name: 'Booleans', description: '1,000 booleans in one array.' },
	{ name: 'Entities', description: '100 structs of six u8 fields each.' },
	{ name: 'Strings', description: '300 strings of 4 to 16 letters.' },
	{ name: 'Numbers', description: '1,000 u8 numbers in one array.' },
	{ name: 'Dict', description: 'A map of 200 words to u8 values.' },
	{ name: 'Vectors', description: '100 Vector3F32 values.' },
];

const RECEIVE_MODES = [
	{ test: 'Entities (AoS)', schema: '{ Entity }', summary: 'A new array of new tables on every receive.' },
	{ test: 'Entities (refilled)', schema: 'Data.refilled({ Entity })', summary: 'The same tables, refilled in place: copy what you keep.' },
	{ test: 'Entities (view)', schema: 'Data.view(Entity)', summary: 'A read-only view of the buffer; nothing is decoded until you ask.' },
	{ test: 'Entities (view+get)', schema: 'Data.view(Entity)', summary: 'The same view, reading one field of each row with view:get.' },
	{ test: 'Entities (columns)', schema: 'Data.columns(Entity)', summary: 'One array per field, which is a different wire format.' },
];

const DISPLAY_NAMES = {
	QuickNetSquaredNew: 'QuickNet²',
	CelerGenerated: 'Celer (generated)',
};
const CELER_VARIANTS = new Set(['CelerGenerated']);
const displayName = (id) => DISPLAY_NAMES[id] ?? id;

function readVersion() {
	const m = /\bVERSION\s*=\s*"([^"]+)"/.exec(readText('src/init.luau'));
	assert(m, 'src/init.luau has no VERSION = "..."');
	return m[1];
}

function buildBaseline() {
	const rows = parseCsv(readText('benchmarks/results/baseline.csv'), 'baseline.csv');
	const numeric = ['frames', 'median_ms', 'p10_ms', 'p90_ms', 'encode_ms', 'decode_ms', 'fps', 'bytes_per_msg', 'alloc_kb_per_frame'];
	const baseline = rows.map((r, n) => {
		assert(['core', 'receive', 'fivearg'].includes(r.suite), `baseline.csv row ${n + 2}: unknown suite "${r.suite}"`);
		assert(['interpreted', 'native'].includes(r.mode), `baseline.csv row ${n + 2}: unknown mode "${r.mode}"`);
		const out = { suite: r.suite, mode: r.mode, test: r.test };
		for (const key of numeric) out[key] = num(r[key], `baseline.csv row ${n + 2} ${key}`);
		return out;
	});
	for (const mode of ['interpreted', 'native']) {
		for (const w of WORKLOADS) {
			assert(baseline.some((r) => r.suite === 'core' && r.mode === mode && r.test === w.name), `baseline.csv has no core ${mode} ${w.name} row`);
		}
		for (const m of RECEIVE_MODES) {
			assert(baseline.some((r) => r.suite === 'receive' && r.mode === mode && r.test === m.test), `baseline.csv has no receive ${mode} ${m.test} row`);
		}
		assert(baseline.some((r) => r.suite === 'fivearg' && r.mode === mode), `baseline.csv has no fivearg ${mode} row`);
	}
	return baseline;
}

/** benchmarks/results/rivals.meta.json: { version, date, luneblox }, written when rivals.csv is recorded. */
function readRivalsMeta() {
	let meta;
	try {
		meta = JSON.parse(readText('benchmarks/results/rivals.meta.json'));
	} catch (error) {
		fail(`benchmarks/results/rivals.meta.json: ${error instanceof Error ? error.message : error}`);
	}
	assert(meta && typeof meta === 'object' && !Array.isArray(meta), 'rivals.meta.json is not an object');
	const keys = Object.keys(meta).sort().join(',');
	assert(keys === 'date,luneblox,version', `rivals.meta.json: expected exactly version, date and luneblox, found ${keys}`);
	assert(/^\d+\.\d+\.\d+$/.test(meta.version), `rivals.meta.json: version "${meta.version}" is not x.y.z`);
	assert(/^\d{1,2} \w+ \d{4}$/.test(meta.date), `rivals.meta.json: date "${meta.date}" is not like "17 December 2026"`);
	assert(/^\d+\.\d+\.\d+$/.test(meta.luneblox), `rivals.meta.json: luneblox "${meta.luneblox}" is not x.y.z`);
	return { version: meta.version, date: meta.date, luneblox: meta.luneblox };
}

function buildRivals() {
	const meta = readRivalsMeta();
	const rows = parseCsv(readText('benchmarks/results/rivals.csv'), 'rivals.csv');
	assert('total_mean' in rows[0], 'rivals.csv is missing the total_mean column');
	const numeric = ['rounds', 'frames', 'fire_ms', 'fire_p99', 'flush_ms', 'flush_p99', 'decode_ms', 'decode_p99', 'total_ms', 'total_p99', 'fps', 'bytes_per_msg', 'zstd_bytes_per_msg', 'total_mean'];
	const out = rows.map((r, n) => {
		assert(['interpreted', 'native'].includes(r.mode), `rivals.csv row ${n + 2}: unknown mode "${r.mode}"`);
		assert(WORKLOADS.some((w) => w.name === r.test), `rivals.csv row ${n + 2}: unknown test "${r.test}"`);
		const row = { lib: r.lib, displayName: displayName(r.lib), mode: r.mode, test: r.test, status: r.status };
		for (const key of numeric) {
			// A skipped row has empty cells; they read as 0 and `status` says why.
			if (r[key] === '' && r.status !== 'ok') {
				row[key] = 0;
			} else {
				assert(r[key] !== '', `rivals.csv row ${n + 2} ${key} is empty`);
				row[key] = num(r[key], `rivals.csv row ${n + 2} ${key}`);
			}
		}
		row.same = r.same;
		row.error = r.error;
		return row;
	});

	const ok = out.filter((r) => r.status === 'ok');
	assert(ok.length > 0, 'rivals.csv has no ok rows');
	// A row that ran must have returned the data it was sent; only ByteNet's Dict and Strings are skipped.
	for (const r of ok) assert(r.same === 'ok', `rivals.csv: ${r.lib} (${r.mode}) ${r.test} is ok but Same is "${r.same}"`);
	const skipped = out.filter((r) => r.status !== 'ok');
	assert(
		skipped.length === 4 && skipped.every((r) => r.status === 'skip' && r.lib === 'ByteNet' && (r.test === 'Dict' || r.test === 'Strings')),
		`rivals.csv: expected exactly the 4 ByteNet Dict and Strings rows to be skipped, found ${skipped.map((r) => `${r.lib} ${r.mode} ${r.test} (${r.status})`).join(', ') || 'none'}`
	);
	const rounds = new Set(ok.map((r) => r.rounds));
	const frames = new Set(ok.map((r) => r.frames));
	assert(rounds.size === 1, `rivals.csv: rounds differ between ok rows (${[...rounds].join(', ')})`);
	assert(frames.size === 1, `rivals.csv: frames differ between ok rows (${[...frames].join(', ')})`);

	const ids = [];
	for (const r of out) if (!ids.includes(r.lib)) ids.push(r.lib);
	assert(
		ids.includes('Celer') && ids.includes('CelerGenerated') && ids.includes('Roblox'),
		'rivals.csv needs Celer, CelerGenerated and Roblox rows'
	);
	for (const id of ids) {
		for (const mode of ['interpreted', 'native']) {
			const have = out.filter((r) => r.lib === id && r.mode === mode).map((r) => r.test);
			assert(have.length === WORKLOADS.length && WORKLOADS.every((w) => have.includes(w.name)), `rivals.csv: ${id} (${mode}) does not have exactly the six workloads`);
		}
	}
	for (const id of ['Celer', 'CelerGenerated']) {
		for (const w of WORKLOADS) {
			for (const mode of ['interpreted', 'native']) {
				assert(ok.some((r) => r.lib === id && r.mode === mode && r.test === w.name), `rivals.csv: ${id} ${mode} ${w.name} is not ok`);
			}
		}
	}

	const distinctLibs = ids.filter((id) => !CELER_VARIANTS.has(id));
	return {
		version: meta.version,
		date: meta.date,
		luneblox: meta.luneblox,
		rounds: [...rounds][0],
		frames: [...frames][0],
		totalLibs: distinctLibs.length,
		serializedCount: distinctLibs.filter((id) => id !== 'Roblox').length,
		libraries: ids.map((id) => ({ id, displayName: displayName(id) })),
		rows: out,
	};
}

/** `| a | b |` -> ['a', 'b'] */
function tableCells(line) {
	return line.trim().replace(/^\|/, '').replace(/\|$/, '').split('|').map((c) => c.trim());
}

function markdownTable(markdown, what) {
	// The first table: the first run of consecutive lines that start with "|".
	const all = markdown.split('\n');
	const first = all.findIndex((l) => l.trim().startsWith('|'));
	assert(first >= 0, `${what}: no table found`);
	let last = first;
	while (last < all.length && all[last].trim().startsWith('|')) last++;
	const lines = all.slice(first, last);
	assert(lines.length >= 3, `${what}: no table found`);
	const header = tableCells(lines[0]);
	assert(/^\|?[\s:|-]+$/.test(lines[1]), `${what}: table has no separator row`);
	const rows = lines.slice(2).map(tableCells);
	for (const r of rows) assert(r.length === header.length, `${what}: row "${r[0]}" has ${r.length} cells, expected ${header.length}`);
	return { header, rows };
}

/**
 * One table cell: "**111** (109.0)" -> { median: 111, mean: 109 }, "212" -> { median: 212 }, and
 * "107 (103.5) `[88..110]`" -> { median: 107, mean: 103.5, minFps: 88, maxFps: 110 }.
 * A field the cell does not carry is undefined.
 */
function medianMean(cell, what) {
	const m = /^\**\s*([\d.,]+)\s*\**(?:\s*\(\s*([\d.,]+)\s*\))?(?:\s*`?\[\s*([\d.,]+)\s*\.\.\s*([\d.,]+)\s*\]`?)?$/.exec(cell.trim());
	assert(m, `${what}: cannot read "${cell}" as "median", "median (mean)" or "median (mean) [min..max]"`);
	const read = (text) => (text === undefined ? undefined : num(text, what));
	const out = { median: num(m[1], what), mean: read(m[2]), minFps: read(m[3]), maxFps: read(m[4]) };
	if (out.minFps !== undefined) assert(out.minFps <= out.median && out.median <= out.maxFps, `${what}: "${cell}" has a median outside its range`);
	return out;
}

function runList(text, what, count) {
	const runs = text.split(',').map((t) => num(t.trim(), what));
	assert(runs.length === count, `${what}: expected ${count} runs, found ${runs.length}`);
	return runs;
}

function buildStudio(readme, design) {
	// The session is the one "### <date> session (v<version>)" heading of "## Studio results".
	const studioResults = section(design, 2, 'Studio results', 'DESIGN.md Studio results').body;
	const sessions = headingsOf(studioResults.split('\n')).filter((h) => h.level === 3 && SESSION_HEADING.test(h.text));
	assert(sessions.length === 1, `DESIGN.md Studio results: expected exactly one "### <date> session (v<version>)" heading, found ${sessions.length}`);
	const [, date, celerVersion] = SESSION_HEADING.exec(sessions[0].text);
	const session = section(studioResults, 3, sessions[0].text, 'DESIGN.md Studio session').body;
	const flat = session.replace(/\s+/g, ' ');

	const intro = /(\d+)-run Studio session \((\d+) rounds each, (\d+) messages a frame/.exec(flat);
	assert(intro, `DESIGN.md ${date} session: the intro must say "<n>-run Studio session (<n> rounds each, <n> messages a frame"`);
	const [runCount, rounds, firesPerFrame] = intro.slice(1).map(Number);

	// The README table is what the site shows; DESIGN.md holds the runs behind it.
	const perf = section(readme, 2, 'Performance', 'README Performance').body;
	const noteLines = [];
	for (const line of perf.split('\n')) {
		if (line.trim() === '') {
			if (noteLines.length) break;
			continue;
		}
		if (line.trim().startsWith('|')) break;
		noteLines.push(line);
	}
	const sessionNote = plainText(noteLines.join(' '));
	assert(/session/.test(sessionNote) && /Studio/.test(sessionNote), 'README Performance: the session note is missing');
	const noted = /(\d{1,2} \w+ \d{4}), Celer (\d+\.\d+\.\d+)/.exec(sessionNote);
	assert(noted, 'README Performance: the session note must give "(<date>, Celer <version>)"');
	assert(noted[1] === date && noted[2] === celerVersion, `README Performance says ${noted[1]} / Celer ${noted[2]}, DESIGN.md says ${date} / v${celerVersion}`);

	const readmeTable = markdownTable(perf, 'README Performance');
	assert(readmeTable.header[0] === 'Test', 'README Performance table: first column is not "Test"');
	const libraries = readmeTable.header.slice(1);
	const readmeCeler = /^Celer(?: (\d[\d.]*))?$/.exec(libraries.at(-1) ?? '');
	assert(libraries.length === 4 && readmeCeler, `README Performance table: unexpected libraries ${libraries.join(', ')}`);
	assert(readmeCeler[1] === undefined || readmeCeler[1] === celerVersion, `README Performance table says Celer ${readmeCeler[1]}, the session is ${celerVersion}`);
	assert(readmeTable.rows.length === WORKLOADS.length, `README Performance table: expected ${WORKLOADS.length} rows, found ${readmeTable.rows.length}`);
	const readmeRows = new Map(readmeTable.rows.map((r) => [r[0], r.slice(1)]));
	for (const w of WORKLOADS) assert(readmeRows.has(w.name), `README Performance table has no ${w.name} row`);

	// DESIGN.md: the same session with means, then every Celer run.
	const designTable = markdownTable(session, `DESIGN.md ${date} session`);
	assert(designTable.header.length === libraries.length + 1, `DESIGN.md ${date} table has different libraries than the README table`);
	assert(designTable.header.at(-1) === `Celer ${celerVersion}`, `DESIGN.md ${date} table: the last column is "${designTable.header.at(-1)}", expected "Celer ${celerVersion}"`);
	const designRows = new Map(designTable.rows.map((r) => [r[0], r.slice(1)]));

	const runsMatch = /Every Celer run: (.*?)\. Every QuickNet² run: (.*?)\.(?: |$)/.exec(flat);
	assert(runsMatch, `DESIGN.md ${date} session: the "Every Celer run" paragraph is missing`);
	const perTest = (text, what) => {
		const map = new Map();
		for (const part of text.split(';')) {
			const m = /^\s*(\w+) (.+)$/.exec(part);
			assert(m, `${what}: cannot read "${part}"`);
			map.set(m[1], runList(m[2], `${what} ${m[1]}`, runCount));
		}
		return map;
	};
	const celerRuns = perTest(runsMatch[1], 'Every Celer run');
	const quicknet2Runs = perTest(runsMatch[2], 'Every QuickNet² run');
	for (const w of WORKLOADS) {
		assert(celerRuns.has(w.name), `DESIGN.md has no Celer runs for ${w.name}`);
		assert(quicknet2Runs.has(w.name), `DESIGN.md has no QuickNet² runs for ${w.name}`);
	}

	const workloads = WORKLOADS.map((w) => {
		const readmeCells = readmeRows.get(w.name);
		const designCells = designRows.get(w.name);
		assert(designCells, `DESIGN.md ${date} table has no ${w.name} row`);
		const entries = libraries.map((library, i) => {
			const shortName = library.replace(/\s+\d[\d.]*$/, '');
			const isCeler = shortName === 'Celer';
			const shown = medianMean(readmeCells[i], `README ${w.name} ${library}`).median;
			const design = medianMean(designCells[i], `DESIGN.md ${w.name} ${library}`);
			assert(shown === design.median, `${w.name} ${library}: README says ${shown}, DESIGN.md says ${design.median}`);

			const runs = isCeler ? celerRuns.get(w.name) : shortName === 'QuickNet²' ? (quicknet2Runs.get(w.name) ?? []) : [];
			let medianFps = shown;
			if (runs.length) {
				medianFps = median(runs);
				assert(medianFps === shown, `${w.name} ${library}: the runs have median ${medianFps}, the table says ${shown}`);
				if (design.mean !== undefined) {
					assert(Math.abs(mean(runs) - design.mean) < 0.051, `${w.name} ${library}: the runs have mean ${mean(runs).toFixed(2)}, the table says ${design.mean}`);
				}
			}
			return { library, shortName, isCeler, runs, medianFps };
		});
		return { test: w.name, entries };
	});

	const heavy = buildHeavyStress({ session, flat, perf, date, celerVersion, runCount, rounds });
	return { sessionNote, celerVersion, date, runs: runCount, rounds, firesPerFrame, heavyFiresPerFrame: heavy.firesPerFrame, workloads, heavyStress: heavy.workloads };
}

const HEAVY_TESTS = ['Numbers', 'Vectors', 'Booleans'];

function buildHeavyStress({ session, flat, perf, date, celerVersion, runCount, rounds }) {
	// The "At 4× load" table: "median (mean) [min..max]" per library, one row per test.
	const at = session.indexOf('At 4× load');
	assert(at >= 0, `DESIGN.md ${date} session: the 4× load table is missing`);
	const head = /At 4× load \(`FiresPerFrame = (\d+)`, `(\d+)` rounds, (\d+) runs/.exec(flat.slice(flat.indexOf('At 4× load')));
	assert(head, `DESIGN.md ${date} session: "At 4× load" must be followed by "(\`FiresPerFrame = <n>\`, \`<n>\` rounds, <n> runs"`);
	const [firesPerFrame, heavyRounds, heavyRuns] = head.slice(1).map(Number);
	assert(heavyRounds === rounds && heavyRuns === runCount, `DESIGN.md ${date} 4× load: ${heavyRuns} runs of ${heavyRounds} rounds, the session has ${runCount} of ${rounds}`);

	const table = markdownTable(session.slice(at), 'DESIGN.md 4× load');
	const cols = table.header.slice(1);
	assert(cols.join('|') === `Courier|QuickNet|QuickNet²|Celer ${celerVersion}`, `DESIGN.md 4× table has unexpected libraries: ${cols.join(', ')}`);
	assert(table.rows.map((r) => r[0]).join('|') === HEAVY_TESTS.join('|'), `DESIGN.md 4× table rows are ${table.rows.map((r) => r[0]).join(', ')}, expected ${HEAVY_TESTS.join(', ')}`);

	const workloads = table.rows.map((row) => {
		const test = row[0];
		const entries = row.slice(1).map((cell, i) => {
			const what = `4× ${test} ${cols[i]}`;
			const c = medianMean(cell, what);
			assert(c.mean !== undefined && c.minFps !== undefined, `${what}: "${cell}" needs a mean and a [min..max] range`);
			const isCeler = cols[i].startsWith('Celer');
			return { label: cols[i], isCeler, isCurrent: isCeler, medianFps: c.median, meanFps: c.mean, minFps: c.minFps, maxFps: c.maxFps };
		});
		assert(entries.some((e) => e.isCurrent), `4× ${test}: no Celer entry`);
		return { test, title: test, scale: 4, entries };
	});

	// The README sentence quotes the same headline numbers; they must agree with the table.
	const prose = perf.replace(/\s+/g, ' ');
	for (const w of workloads) {
		const m = new RegExp(`\`${w.test}\` at (?:\\*\\*([\\d.]+)\\*\\*|\`([\\d.]+)\`) FPS \\(\`([\\d.]+)\` mean\\)`).exec(prose);
		assert(m, `README Performance: the 4× ${w.test} sentence must read "\`${w.test}\` at **<median>** FPS (\`<mean>\` mean)"`);
		const celer = w.entries.find((e) => e.isCurrent);
		const [shownMedian, shownMean] = [Number(m[1] ?? m[2]), Number(m[3])];
		assert(shownMedian === celer.medianFps && shownMean === celer.meanFps, `README says 4× ${w.test} is ${shownMedian} (${shownMean}), DESIGN.md says ${celer.medianFps} (${celer.meanFps})`);
	}
	return { firesPerFrame, workloads };
}

// A Vectors-only Studio session of MAIN_VECTORS_VERSION, beside copies of the version
// the full Studio session above measured. Optional: delete the CSV once a full
// session of that version or a later one replaces it.
const MAIN_VECTORS_CSV = 'benchmarks/results/studio-vectors-4x.csv';
const MAIN_VECTORS_VERSION = '0.3.2';
const MAIN_VECTORS_LIBRARIES = [
	{ name: 'Celer', design: 'Celer', page: 'Celer {version}', current: true },
	{ name: 'QuickNetSquaredNew', design: 'QuickNet²', page: 'QuickNet²' },
	{ name: 'CelerPrev', design: 'CelerPrev', page: 'Celer {release}', release: true },
	{ name: 'CelerAA', design: 'CelerAA', page: 'Celer {release}, second copy' },
	{ name: 'Courier', design: 'Courier', page: 'Courier' },
	{ name: 'QuickNet', design: 'QuickNet', page: 'QuickNet' },
];

function buildStudioMain({ design, readme, changelog, release }) {
	const version = MAIN_VECTORS_VERSION;
	if (!existsSync(path.join(ROOT, MAIN_VECTORS_CSV))) return null;
	assert(release.localeCompare(version, 'en', { numeric: true }) < 0, `The Studio session (v${release}) already covers v${version}; delete ${MAIN_VECTORS_CSV}`);
	const heads = headingsOf(changelog.split('\n')).filter((h) => h.level === 2 && h.text.startsWith(`${version} - `));
	assert(heads.length === 1, `CHANGELOG.md: expected one "## ${version} - ..." heading for ${MAIN_VECTORS_CSV}`);

	const found = section(design, 2, (t) => t.startsWith('Vector3 fastcalls'), 'DESIGN.md Vector3 fastcalls');
	const flat = found.body.replace(/\s+/g, ' ');
	const head = /Studio Play Solo, 4× load \(`FiresPerFrame = (\d+)`, `Vectors` only, (\d+) rounds/.exec(flat);
	assert(head, 'DESIGN.md Vector3 fastcalls: the Play Solo paragraph must say "Studio Play Solo, 4× load (`FiresPerFrame = <n>`, `Vectors` only, <n> rounds"');
	const [firesPerFrame, rounds] = head.slice(1).map(Number);

	const rows = parseCsv(readText(MAIN_VECTORS_CSV), MAIN_VECTORS_CSV);
	const byLibrary = new Map(MAIN_VECTORS_LIBRARIES.map((l) => [l.name, new Map()]));
	for (const r of rows) {
		assert(r.test === 'Vectors' && r.status === 'ok' && r.lost_pct === '0.0%', `${MAIN_VECTORS_CSV}: run ${r.run} ${r.library} is ${r.test}, ${r.status}, ${r.lost_pct} lost`);
		const runs = byLibrary.get(r.library);
		assert(runs, `${MAIN_VECTORS_CSV}: unexpected library ${r.library}`);
		assert(!runs.has(r.run), `${MAIN_VECTORS_CSV}: run ${r.run} of ${r.library} appears twice`);
		runs.set(r.run, num(r.fps, `${MAIN_VECTORS_CSV} ${r.library} run ${r.run}`));
	}
	const runIds = [...byLibrary.get('Celer').keys()];
	assert(runIds.length > 1, `${MAIN_VECTORS_CSV}: no runs`);
	for (const [name, runs] of byLibrary) {
		assert(runs.size === runIds.length && runIds.every((id) => runs.has(id)), `${MAIN_VECTORS_CSV}: ${name} does not have the same ${runIds.length} runs as Celer`);
	}

	const entries = MAIN_VECTORS_LIBRARIES.map((l) => {
		const fps = runIds.map((id) => byLibrary.get(l.name).get(id));
		return { ...l, page: l.page.replace('{release}', release).replace('{version}', version), medianFps: median(fps), meanFps: mean(fps), minFps: Math.min(...fps), maxFps: Math.max(...fps) };
	});
	const pairedGain = (other) => mean(runIds.map((id) => byLibrary.get('Celer').get(id) - byLibrary.get(other).get(id)));

	// DESIGN.md holds the long form; it has to say what the CSV says.
	const table = markdownTable(found.body.slice(found.body.indexOf('Studio Play Solo, 4× load')), 'DESIGN.md Vector3 fastcalls Play Solo');
	assert(table.rows.length === entries.length, `DESIGN.md Vector3 fastcalls table has ${table.rows.length} rows, the CSV ${entries.length} libraries`);
	for (const e of entries) {
		const row = table.rows.find((r) => r[0] === e.design);
		assert(row, `DESIGN.md Vector3 fastcalls table has no ${e.design} row`);
		const c = medianMean(row[1], `DESIGN.md Vector3 fastcalls ${e.design}`);
		assert(
			c.median === e.medianFps && Math.abs(c.mean - e.meanFps) < 0.051 && c.minFps === e.minFps && c.maxFps === e.maxFps,
			`DESIGN.md Vector3 fastcalls ${e.design}: "${row[1]}", the CSV gives ${e.medianFps} (${e.meanFps.toFixed(1)}) [${e.minFps}..${e.maxFps}]`
		);
	}
	const gains = { release: pairedGain('CelerPrev'), quicknet2: pairedGain('QuickNetSquaredNew') };
	for (const [other, gain] of [['CelerPrev', gains.release], ['QuickNet²', gains.quicknet2]]) {
		const m = new RegExp(`Celer − ${other} \`\\+([\\d.]+)\``).exec(flat);
		assert(m && Math.abs(Number(m[1]) - gain) < 0.051, `DESIGN.md Vector3 fastcalls: "Celer − ${other}" must read \`+${gain.toFixed(1)}\``);
	}

	const celer = entries[0];
	const quicknet2 = entries.find((e) => e.name === 'QuickNetSquaredNew');
	const prev = entries.find((e) => e.release);
	const prose = section(readme, 2, 'Performance', 'README Performance').body.replace(/\s+/g, ' ');
	const said = `Celer ${version} ran at **${celer.medianFps}** FPS against QuickNet² \`${quicknet2.medianFps}\` and ${release}'s \`${prev.medianFps}\``;
	assert(prose.includes(said), `README Performance must say "${said}"`);

	return {
		version,
		firesPerFrame,
		rounds,
		runs: runIds.length,
		entries,
		gains,
		designAnchor: withBase(`/design/#${slugify(found.title)}`),
		changelogAnchor: withBase(`/changelog/#${slugify(heads[0].text)}`),
	};
}

// ---------------------------------------------------------------------------
// Data: quickstart.json and example-files.json
// ---------------------------------------------------------------------------

function buildQuickStart(readme) {
	const body = section(readme, 2, 'Quick start').body;
	const { blocks, lines } = fencedBlocks(body);
	assert(blocks.length === 3, `README Quick start: expected 3 code blocks, found ${blocks.length}`);
	const expected = [
		{ id: 'shared', label: 'Shared', title: 'ReplicatedStorage.Net', comment: '-- ReplicatedStorage.Net' },
		{ id: 'server', label: 'Server', title: 'ServerScriptService.NetServer', comment: '-- server' },
		{ id: 'client', label: 'Client', title: 'StarterPlayerScripts.NetClient', comment: '-- client' },
	];
	const tabs = expected.map((tab, i) => {
		const block = blocks[i];
		assert(block.info === 'lua', `README Quick start block ${i + 1} is not a lua block`);
		const codeLines = block.code.split('\n');
		assert(codeLines[0].trim() === tab.comment, `README Quick start block ${i + 1} should start with "${tab.comment}", not "${codeLines[0]}"`);
		// The tab title carries the location; the comment that said it goes.
		return { id: tab.id, label: tab.label, title: tab.title, code: trimBlank(codeLines.slice(1)).join('\n') };
	});

	const after = lines.slice(blocks[2].end + 1).join('\n');
	const ctx = { srcFile: 'README.md' };
	const paragraph = after.split(/\n\s*\n/).map((p) => p.trim()).find((p) => p.startsWith('Calls go out together'));
	let lead = '';
	if (paragraph) {
		lead = plainText(transform(paragraph, ctx));
		lead = lead.replace(/(?<=[.!?] )([a-z])/g, (c) => c.toUpperCase());
	}
	return { tabs, lead };
}

const EXAMPLE_FILES = [
	{ file: 'shared/Declarations.luau', role: 'Shared: every event, declared once, used by both sides and by the schema check.' },
	{ file: 'shared/Rules.luau', role: 'Shared: the limits the client follows and the server enforces.' },
	{ file: 'server/PlayerState.luau', role: 'Server: checks input, keeps the state, sends snapshots.' },
	{ file: 'client/PlayerView.luau', role: 'Client: moves its own marker at once and takes the others from snapshots.' },
];

function buildExampleFiles(exampleReadme) {
	return {
		files: EXAMPLE_FILES.map(({ file, role }) => {
			const rel = `examples/player-state/${file}`;
			// The README table says what each file does; keep the two honest.
			assert(exampleReadme.includes(`\`${file}\``), `examples/player-state/README.md no longer lists ${file}`);
			return { path: rel, label: path.posix.basename(file), role, code: readText(rel).replace(/\n+$/, '') };
		}),
	};
}

// ---------------------------------------------------------------------------
// Raw CSV downloads
// ---------------------------------------------------------------------------

/** Copies each CSV into public/data/ (cleaned first) and describes it for the page. */
function buildDownloads(baselineVersion, baseline, studio, rivals, studioMain) {
	const dir = path.join(SITE_DIR, 'public/data');
	rmSync(dir, { recursive: true, force: true });
	ensureDir(dir);

	const uniqueBaselineTests = new Set(baseline.map((r) => `${r.suite}/${r.test}`)).size;
	const okCount = rivals.rows.filter((r) => r.status === 'ok').length;
	const skipCount = rivals.rows.length - okCount;
	const skippedLibs = [...new Set(rivals.rows.filter((r) => r.status !== 'ok').map((r) => r.displayName))];
	const breakdown = skipCount > 0 ? `${okCount} ok + ${skipCount} ${skippedLibs.join('/')} skips` : `${okCount} ok`;

	const specs = [
		{
			filename: 'studio-core.csv',
			label: 'Roblox Studio (1x)',
			description: `${studio.firesPerFrame.toLocaleString('en-US')} msgs/frame, ${studio.runs} runs x ${studio.rounds} rounds across ${studio.workloads[0].entries.length} core libraries (v${studio.celerVersion})`,
			expectRows: studio.workloads.length * studio.workloads[0].entries.length * studio.runs,
		},
		{
			filename: 'studio-4x.csv',
			label: 'Roblox Studio (4x stress)',
			description: `${studio.heavyFiresPerFrame.toLocaleString('en-US')} msgs/frame, ${studio.runs} runs x ${studio.rounds} rounds on ${studio.heavyStress.map((w) => w.test).join(', ')} (v${studio.celerVersion})`,
			expectRows: studio.heavyStress.length * studio.heavyStress[0].entries.length * studio.runs,
		},
		{
			filename: 'baseline.csv',
			label: 'Lune throughput',
			description: `${baseline.length} rows (${uniqueBaselineTests} isolated workloads across interpreted and @native) (v${baselineVersion})`,
			expectRows: baseline.length,
		},
		{
			filename: 'rivals.csv',
			label: `${rivals.totalLibs}-library LuneBlox comparison`,
			description: `${rivals.rows.length} rows (${breakdown}), ${rivals.rounds} rounds x ${rivals.frames} frames on 64 MB heap (v${rivals.version})`,
			expectRows: rivals.rows.length,
		},
	];
	if (studioMain) {
		specs.push({
			filename: path.posix.basename(MAIN_VECTORS_CSV),
			label: 'Roblox Studio, Vectors (4x stress)',
			description: `${studioMain.firesPerFrame.toLocaleString('en-US')} msgs/frame, ${studioMain.runs} runs x ${studioMain.rounds} rounds of Vectors: v${studioMain.version} beside two copies of v${studio.celerVersion} and 3 core libraries`,
			expectRows: studioMain.entries.length * studioMain.runs,
		});
	}

	return specs.map(({ expectRows, ...d }) => {
		const rel = `benchmarks/results/${d.filename}`;
		const rows = parseCsv(readText(rel), d.filename).length;
		assert(rows === expectRows, `${rel} has ${rows} data rows, expected ${expectRows}`);
		const bytes = Buffer.byteLength(readFileSync(path.join(ROOT, rel)));
		copyFileSync(path.join(ROOT, rel), path.join(dir, d.filename));
		return { ...d, href: withBase(`/data/${d.filename}`), rows, bytes };
	});
}

// The immutable v0.2.0 Lune results (git show v0.2.0:benchmarks/results/baseline.csv).
const V020_BASELINE = [
	{ suite: 'core', mode: 'interpreted', test: 'Booleans', before: 6.856 },
	{ suite: 'core', mode: 'interpreted', test: 'Entities', before: 7.03 },
	{ suite: 'core', mode: 'interpreted', test: 'Strings', before: 5.511 },
	{ suite: 'core', mode: 'interpreted', test: 'Numbers', before: 3.468 },
	{ suite: 'core', mode: 'interpreted', test: 'Dict', before: 10.092 },
	{ suite: 'core', mode: 'interpreted', test: 'Vectors', before: 3.539 },
	{ suite: 'core', mode: 'native', test: 'Booleans', before: 1.84 },
	{ suite: 'core', mode: 'native', test: 'Entities', before: 4.07 },
	{ suite: 'core', mode: 'native', test: 'Strings', before: 4.887 },
	{ suite: 'core', mode: 'native', test: 'Numbers', before: 3.279 },
	{ suite: 'core', mode: 'native', test: 'Dict', before: 5.697 },
	{ suite: 'core', mode: 'native', test: 'Vectors', before: 0.57 },
	{ suite: 'receive', mode: 'interpreted', test: 'Entities (AoS)', before: 6.987 },
	{ suite: 'receive', mode: 'interpreted', test: 'Entities (refilled)', before: 7.544 },
	{ suite: 'receive', mode: 'interpreted', test: 'Entities (view)', before: 3.177 },
	{ suite: 'receive', mode: 'interpreted', test: 'Entities (view+get)', before: 6.077 },
	{ suite: 'receive', mode: 'interpreted', test: 'Entities (columns)', before: 3.221 },
	{ suite: 'receive', mode: 'native', test: 'Entities (AoS)', before: 4.143 },
	{ suite: 'receive', mode: 'native', test: 'Entities (refilled)', before: 2.394 },
	{ suite: 'receive', mode: 'native', test: 'Entities (view)', before: 1.161 },
	{ suite: 'receive', mode: 'native', test: 'Entities (view+get)', before: 1.866 },
	{ suite: 'receive', mode: 'native', test: 'Entities (columns)', before: 2.378 },
	{ suite: 'fivearg', mode: 'interpreted', test: 'FiveArgs', before: 0.555 },
	{ suite: 'fivearg', mode: 'native', test: 'FiveArgs', before: 0.275 },
];

const IMPROVEMENT_HIGHLIGHTS = [
	'fivearg/native/FiveArgs',
	'core/native/Numbers',
	'core/native/Vectors',
	'receive/interpreted/Entities (refilled)',
	'core/native/Dict',
	'core/interpreted/Dict',
];

// ---------------------------------------------------------------------------
// Fragments and pages
// ---------------------------------------------------------------------------

const BENCH_FRAGMENTS = [
	{ id: 'bench-where-frame', level: 3, title: 'Where the frame goes in Studio' },
	{ id: 'bench-entities-literal', level: 3, title: 'Entities: literal keys' },
	{ id: 'bench-u8-arrays', level: 3, title: '`u8` arrays: three encoders' },
	{ id: 'bench-booleans', level: 3, title: 'Booleans' },
	{ id: 'bench-polish', level: 3, title: 'Codec polish, load-probe hardening, and rejected experiments' },
	{ id: 'bench-v021', level: 2, title: 'Non-Entities codec optimizations (15 December 2026)' },
	{ id: 'bench-v022', level: 2, title: 'Hardening, runtime stats, and dispatch/codec polish (16 December 2026)' },
	{ id: 'bench-v030', level: 2, title: 'Struct codegen, receive-mode, and hot-path optimizations (16 December 2026)' },
	{ id: 'bench-v031', level: 2, title: 'Data.Any hardening and dynamic codec optimizations (16 December 2026)' },
	{ id: 'bench-v032', level: 2, title: 'Vector3 fastcalls and the native `u8` decoder (17 December 2026)' },
	{ id: 'bench-v033', level: 2, title: 'Generated rows from table literals (23 December 2026)' },
];

const PAGES = {
	'getting-started': {
		title: 'Getting started',
		description: 'Install Celer, declare events once, send them from both sides, and find large payloads.',
	},
	'schema-check': {
		title: 'Schema check',
		description: 'Find events that a client and a server declare differently, before you start the game.',
	},
	upgrading: {
		title: 'Upgrading',
		description: 'What to change when moving from Celer 0.1.2, and which schemas need both sides replaced together.',
	},
	api: {
		title: 'API reference',
		description: 'Methods, schemas, receive modes and limits.',
		toc: { min: 2, max: 4 },
	},
	design: {
		title: 'Design',
		description: 'Architecture, security, and the measurements behind Celer.',
	},
	changelog: {
		title: 'Changelog',
		description: 'What changed in each Celer release.',
	},
};

const GETTING_STARTED_SECTIONS = [
	'Install',
	'Quick start',
	'Example, schema check and upgrading',
	'Finding large payloads',
	'Runtime stats and directional types',
	'Coming from QuickNet',
	'Large struct arrays',
];

function main() {
	assert(existsSync(path.join(ROOT, 'src/init.luau')), `${ROOT} does not look like the Celer repository (no src/init.luau)`);
	const version = readVersion();

	const readme = readText('README.md');
	const changelog = readText('CHANGELOG.md');
	const api = readText('docs/API.md');
	const design = readText('docs/DESIGN.md');
	const schemaCheck = readText('docs/SCHEMA_CHECK.md');
	const upgrading = readText('docs/UPGRADING.md');
	const exampleReadme = readText('examples/player-state/README.md');
	const benchmarking = readText('docs/BENCHMARKING.md');

	// ---- clean the generated output -------------------------------------
	const docsDir = path.join(SITE_DIR, 'src/content/docs');
	const fragmentsDir = path.join(SITE_DIR, 'src/content/fragments');
	for (const dir of [docsDir, fragmentsDir]) {
		rmSync(dir, { recursive: true, force: true });
		ensureDir(dir);
	}
	for (const file of ['benchmarks.json', 'quickstart.json', 'example-files.json']) {
		rmSync(path.join(SITE_DIR, 'src/data', file), { force: true });
	}
	ensureDir(path.join(SITE_DIR, 'src/data'));

	// ---- data -----------------------------------------------------------
	const baseline = buildBaseline();
	const { version: baselineVersion } = JSON.parse(readText('benchmarks/results/baseline.meta.json'));
	assert(/^\d+\.\d+\.\d+$/.test(baselineVersion), `baseline.meta.json: version "${baselineVersion}" is not x.y.z`);
	const rivals = buildRivals();
	const studio = buildStudio(readme, design);
	const studioMain = buildStudioMain({ design, readme, changelog, release: studio.celerVersion });
	const benchmarks = {
		version,
		repoUrl: REPO_URL,
		workloads: WORKLOADS,
		receiveModes: RECEIVE_MODES,
		baseline,
		baselineVersion,
		rivals,
		studio,
		downloads: buildDownloads(baselineVersion, baseline, studio, rivals, studioMain),
	};
	const quickstart = buildQuickStart(readme);
	const exampleFiles = buildExampleFiles(exampleReadme);
	writeJson('src/data/benchmarks.json', benchmarks);
	writeJson('src/data/quickstart.json', quickstart);
	writeJson('src/data/example-files.json', exampleFiles);

	// ---- fragments ------------------------------------------------------
	const fragments = {};

	const changelogHeads = headingsOf(changelog.split('\n')).filter((h) => h.level === 2);
	const releaseHead = changelogHeads.find((h) => h.text.startsWith(`${version} - `));
	assert(releaseHead, `CHANGELOG.md: expected a "## ${version} - ..." heading`);
	assert(
		changelogHeads[0].text === 'Unreleased' || changelogHeads[0] === releaseHead,
		`CHANGELOG.md: the newest section is "${changelogHeads[0]?.text}", expected "Unreleased" or "${version} - ..."`
	);
	const latest = section(changelog, 2, releaseHead.text);
	assert(latest.body.length > 0, `CHANGELOG.md: the ${version} section is empty`);
	// Its sub-headings (###) already sit one level under "## What's new".
	fragments['whats-new'] = transform(latest.body, { srcFile: 'CHANGELOG.md', anchorBase: '/changelog/' });

	fragments['example-readme'] = transform(stripH1(exampleReadme, 'examples/player-state/README.md'), {
		srcFile: 'examples/player-state/README.md',
		anchorBase: '/example/',
	});

	for (const f of BENCH_FRAGMENTS) {
		const found = section(design, f.level, f.title);
		assert(found.body.length > 0, `DESIGN.md: "${f.title}" is empty`);
		// The history page puts the heading at level 2, so its sub-headings belong at level 3.
		fragments[f.id] = transform(found.body, { srcFile: 'docs/DESIGN.md', anchorBase: '/design/', shift: 2 - f.level });
	}
	for (const [id, text] of Object.entries(fragments)) writeOut(path.join(fragmentsDir, `${id}.md`), text);

	// ---- plain Markdown pages -------------------------------------------
	const pageBodies = {
		'getting-started': GETTING_STARTED_SECTIONS.map((title) => {
			const s = section(readme, 2, title);
			assert(s.body.length > 0, `README.md: "${title}" is empty`);
			return `## ${title}\n\n${s.body}`;
		}).join('\n\n'),
		'schema-check': stripH1(schemaCheck, 'docs/SCHEMA_CHECK.md'),
		upgrading: stripH1(upgrading, 'docs/UPGRADING.md'),
		api: stripH1(api, 'docs/API.md'),
		design: stripH1(design, 'docs/DESIGN.md'),
		changelog: stripH1(changelog, 'CHANGELOG.md'),
	};
	const pageSources = {
		'getting-started': 'README.md',
		'schema-check': 'docs/SCHEMA_CHECK.md',
		upgrading: 'docs/UPGRADING.md',
		api: 'docs/API.md',
		design: 'docs/DESIGN.md',
		changelog: 'CHANGELOG.md',
	};
	for (const [slug, meta] of Object.entries(PAGES)) {
		const body = transform(pageBodies[slug], { srcFile: pageSources[slug] });
		const toc = meta.toc ?? { min: 2, max: 3 };
		writeOut(path.join(docsDir, `${slug}.md`), `${frontmatter({ ...meta, toc })}\n${body}\n`);
	}
	// The page's own headings are what links point at: make sure none was lost.
	for (const required of ['receive-modes', 'measuring-payloads', 'runtime-counters', 'types']) {
		assert(slugsOfFile('docs/API.md').has(required), `docs/API.md has no "#${required}" heading`);
	}
	assert(slugsOfFile('docs/DESIGN.md').has('studio-results'), 'docs/DESIGN.md has no "## Studio results" heading');

	// ---- MDX pages ------------------------------------------------------
	const mdx = {};

	mdx.index = `${frontmatter({
		title: 'Celer',
		description: 'Runtime-schema binary networking for Roblox: events and functions declared with Luau schemas, batched into one buffer per frame.',
		template: 'splash',
	})}
import HomeLanding from '../../components/HomeLanding.astro';
import MdFragment from '../../components/MdFragment.astro';
import benchmarks from '../../data/benchmarks.json';
import quickstart from '../../data/quickstart.json';

<HomeLanding data={benchmarks} quickstart={quickstart}>
  <MdFragment slot="whats-new" id="whats-new" />
</HomeLanding>
`;

	mdx.example = `${frontmatter({
		title: 'Player-state example',
		description: 'A small game with checked input, a public snapshot, private replies and a request that can fail.',
	})}
import MdFragment from '../../components/MdFragment.astro';
import ExampleFiles from '../../components/ExampleFiles.astro';
import exampleFiles from '../../data/example-files.json';

<MdFragment id="example-readme" />

## Source

The four files that hold the game's logic, as they are in the repository.

<ExampleFiles data={exampleFiles} />
`;

	const workloadList = benchmarks.workloads.map((w) => `- **${w.name}**: ${mdxEscape(w.description[0].toLowerCase() + w.description.slice(1))}`).join('\n');
	assert(benchmarking.includes('lune run benchmarks/throughput.luau') && benchmarking.includes('tools/studio/bench.py'), 'docs/BENCHMARKING.md no longer shows the benchmark commands');

	// Lune medians now against the v0.2.0 checkpoints, computed from baseline.csv.
	assert(V020_BASELINE.length === benchmarks.baseline.length, `v0.2.0 baseline has ${V020_BASELINE.length} rows, baseline.csv has ${benchmarks.baseline.length}`);
	const compared = V020_BASELINE.map((c) => {
		const row = benchmarks.baseline.find((r) => r.suite === c.suite && r.mode === c.mode && r.test === c.test);
		assert(row, `baseline.csv has no ${c.suite} ${c.mode} ${c.test} row`);
		const change = ((row.median_ms - c.before) / c.before) * 100;
		const percent = `${change > 0 ? '+' : change < 0 ? '−' : ''}${Math.abs(change).toFixed(1)}%`;
		return { key: `${c.suite}/${c.mode}/${c.test}`, ...c, now: row.median_ms, change, percent };
	});
	const comparedByKey = new Map(compared.map((c) => [c.key, c]));
	const improvementRows = IMPROVEMENT_HIGHLIGHTS.map((key) => {
		const c = comparedByKey.get(key);
		assert(c, `Missing v0.2.0 improvement highlight ${key}`);
		return `|${c.test}|${c.mode}|${c.before.toFixed(3)}|${c.now.toFixed(3)}|${c.percent}|`;
	}).join('\n');

	const slower = compared.filter((c) => c.change > 0);
	let improvementSummary;
	if (slower.length === 0) {
		improvementSummary = `Six highlighted rows of ${compared.length}; all ${compared.length} rows are faster than v0.2.0.`;
	} else {
		const minSlow = Math.min(...slower.map((c) => c.change)).toFixed(1);
		const maxSlow = Math.max(...slower.map((c) => c.change)).toFixed(1);
		const allSameMode = slower.every((c) => c.mode === slower[0].mode);
		const modeLabel = allSameMode ? `${slower[0].mode} rows` : 'rows';
		const names = slower.map((c) => (allSameMode ? c.test : `${c.test} (${c.mode})`)).join(', ');
		const range = minSlow === maxSlow ? `${minSlow}%` : `${minSlow}% to ${maxSlow}%`;
		improvementSummary = `Six highlighted rows of ${compared.length}; ${slower.length} ${modeLabel} (${names}) are ${range} slower.`;
	}

	const heavyEntry = (testName, label) => {
		const w = benchmarks.studio.heavyStress.find((s) => s.test === testName);
		assert(w, `Studio 4x load has no ${testName} workload`);
		const e = w.entries.find((item) => (label === 'Celer' ? item.isCurrent : item.label === label));
		assert(e, `Studio 4x ${testName} has no ${label} entry`);
		return e;
	};
	let studioMainBlock = '';
	if (studioMain) {
		const best = Math.max(...studioMain.entries.map((e) => e.medianFps));
		const rows = studioMain.entries
			.map((e) => {
				const shown = e.medianFps === best ? `**${e.medianFps}**` : `${e.medianFps}`;
				return `|${e.page}|${shown} (${e.meanFps.toFixed(1)}) \`[${e.minFps}..${e.maxFps}]\`|`;
			})
			.join('\n');
		const signed = (x) => `${x >= 0 ? '+' : '−'}${Math.abs(x).toFixed(1)}`;
		studioMainBlock = `

### Vectors in ${studioMain.version}

The tables above come from the ${benchmarks.studio.celerVersion} session. ${studioMain.version} changes the Vector3 codecs, which now call \`buffer.writevectorf32x3\` and \`buffer.readvectorf32x3\` as builtin fastcalls where Studio 0.751 provides them (see the [changelog](${studioMain.changelogAnchor}) and the [design notes](${studioMain.designAnchor})); its other change, native \`u8\` decoding, does not run in Studio, which interprets. This is a separate ${studioMain.runs}-run session of Vectors at four times the load (${studioMain.firesPerFrame.toLocaleString('en-US')} messages a frame, ${studioMain.rounds} rounds), with two copies of the ${benchmarks.studio.celerVersion} code loaded beside ${studioMain.version}. Frames per second, median (mean) and the range of runs, higher is better:

|Library|FPS|
|---|---|
${rows}

Paired by run, ${studioMain.version} gains ${signed(studioMain.gains.release)} FPS on ${benchmarks.studio.celerVersion} and leads QuickNet² by ${signed(studioMain.gains.quicknet2)}. Six libraries load here instead of four, so every row sits lower than in the 4× table above.`;
	}

	const heavyBooleansCeler = heavyEntry('Booleans', 'Celer');
	const heavyBooleansQn2 = heavyEntry('Booleans', 'QuickNet²');
	const heavyNumbersCeler = heavyEntry('Numbers', 'Celer');
	const heavyNumbersQn2 = heavyEntry('Numbers', 'QuickNet²');

	mdx.benchmarks = `${frontmatter({
		title: 'Benchmarks',
		description: "Celer's throughput in Roblox Studio and under Lune, against other Roblox networking libraries.",
		toc: { min: 2, max: 3 },
	})}
import StudioBenchmarks from '../../components/StudioBenchmarks.astro';
import BenchmarkExplorer from '../../components/BenchmarkExplorer.astro';
import ReceiveModesExplorer from '../../components/ReceiveModesExplorer.astro';
import CsvDownloads from '../../components/CsvDownloads.astro';
import benchmarks from '../../data/benchmarks.json';

How fast Celer is, measured in Roblox Studio and under Lune. The numbers come from \`benchmarks/results/\`. Earlier sessions, per-release studies and rejected experiments are in [Benchmark history](${withBase('/benchmark-history/')}); the methods are in the [design notes](${withBase('/design/#studio-results')}).

## Six workloads

Every benchmark sends the six payloads of Courier's throughput bench, 250 messages a frame:

${workloadList}

## In Roblox Studio (${benchmarks.studio.celerVersion})

<StudioBenchmarks data={benchmarks} />${studioMainBlock}

## v${baselineVersion}, under Lune

<BenchmarkExplorer data={benchmarks} section="lune" />

## Receive modes

<ReceiveModesExplorer data={benchmarks} />

## Against ${benchmarks.rivals.serializedCount - 1} other libraries (${benchmarks.rivals.version})

<BenchmarkExplorer data={benchmarks} section="rivals" />

## How Celer improved

Median milliseconds a frame under Lune, v0.2.0 against v${baselineVersion}. Lower is better. ${improvementSummary}

|Workload|Mode|v0.2.0 ms|v${baselineVersion} ms|Change|
|---|---|---:|---:|---:|
${improvementRows}

In the v${benchmarks.studio.celerVersion} Studio session at four times the load, Celer ran Booleans at ${heavyBooleansCeler.medianFps} FPS against ${heavyBooleansQn2.medianFps} for QuickNet², and Numbers at ${heavyNumbersCeler.medianFps} against ${heavyNumbersQn2.medianFps}. v0.3.1 also hardened \`Data.Any\`: the heap a nested-list decode of 8,384 bytes allocates fell from 3,962.2 KB to 0.0 KB, and native delivery of paired \`Data.Any\` workloads takes 5.2% to 36.8% less time. [Benchmark history](${withBase('/benchmark-history/')}) has each release's full study.

## Download raw CSVs

<CsvDownloads data={benchmarks} />

## Run them yourself

\`\`\`sh
lune run benchmarks/throughput.luau --out build/new.csv
lune run benchmarks/compare.luau benchmarks/results/baseline.csv build/new.csv
python tools/studio/bench.py --libs all --runs 3 --rounds 4 --csv build/studio.csv
\`\`\`

[How to compare against other libraries in Studio](${BLOB_URL}docs/BENCHMARKING.md)
`;

	const history = BENCH_FRAGMENTS.map((f) => `## ${f.title}\n\n<MdFragment id="${f.id}" />`).join('\n\n');
	mdx['benchmark-history'] = `${frontmatter({
		title: 'Benchmark history',
		description: 'Earlier Studio analyses, per-release optimization studies, and rejected benchmark experiments.',
		toc: { min: 2, max: 3 },
	})}
import MdFragment from '../../components/MdFragment.astro';

What was measured earlier, what each release changed, and what was tried and dropped. The current numbers are on [Benchmarks](${withBase('/benchmarks/')}); the long form of every study is in the [design notes](${withBase('/design/')}).

${history}
`;

	for (const [name, text] of Object.entries(mdx)) {
		assertMdxSafe(`${name}.mdx`, text);
		writeOut(path.join(docsDir, `${name}.mdx`), text);
	}

	// ---- report ---------------------------------------------------------
	if (VERBOSE) for (const l of rewrittenLinks) console.log(`  link ${l}`);
	const pageCount = Object.keys(PAGES).length + Object.keys(mdx).length;
	console.log(
		`sync-docs: v${version}; ${pageCount} pages (${Object.keys(PAGES).length} md, ${Object.keys(mdx).length} mdx), ` +
			`${Object.keys(fragments).length} fragments, ` +
			`${benchmarks.baseline.length} baseline rows, ${benchmarks.rivals.rows.length} rival rows ` +
			`(${benchmarks.rivals.totalLibs} libraries, ${benchmarks.rivals.serializedCount} serialized; ${benchmarks.rivals.rounds} rounds x ${benchmarks.rivals.frames} frames), ` +
			`${benchmarks.studio.workloads.length} Studio workloads, ${benchmarks.studio.heavyStress.length} heavy-stress workloads, ` +
			`${quickstart.tabs.length} quick-start tabs, ${exampleFiles.files.length} example files, ${rewrittenLinks.length} rewritten links`,
	);
}

try {
	main();
} catch (error) {
	console.error(`sync-docs: ${error instanceof Error ? error.message : error}`);
	process.exit(1);
}
