import {readFileSync, statSync, existsSync, realpathSync} from 'node:fs';
import {resolve, dirname, relative, isAbsolute} from 'node:path';
import {pathToFileURL} from 'node:url';
import {runInNewContext} from 'node:vm';

const modes = ['summary', 'events', 'assets', 'content', 'overview'];
const views = ['regions', 'original', 'comparison', 'grid', 'scroll', 'yomi', 'result'];
const help = `Usage: node tools/refresh-trace/inspect_trace.mjs REPORT --capture KEY
  [--task ID] [--view result] [--mode ${modes.join('|')}]
  [--event NAME] [--sequence N] [--offset N] [--limit 1..30]
  [--fields fields.reason,boxes] [--slice START:END] [--asset RELATIVE_FILE]
REPORT is a trace folder, index.html, events.jsonl, or copied context text file.
Content reads require --mode content --asset FILE; arrays/strings can be sliced.
No report code or asset code is executed. Output is bounded; follow nextOffset.
`;

export function parseArgs(args) {
  const options = {};
  if (args.includes('--help')) return {help: true};
  options.input = args.shift();
  if (!options.input || options.input.startsWith('--')) throw Error(help);
  const allowed = ['capture', 'task', 'view', 'mode', 'event', 'sequence', 'offset', 'limit', 'fields', 'slice', 'asset'];
  while (args.length) {
    const key = args.shift()?.replace(/^--/, '');
    if (!allowed.includes(key) || !args.length || args[0].startsWith('--') || key in options) throw Error('Invalid or duplicate option: '+key);
    options[key] = args.shift();
  }
  for (const [key, fallback] of [['offset', 0], ['limit', 30]]) {
    options[key] = Number(options[key] ?? fallback);
    if (!Number.isSafeInteger(options[key]) || options[key] < (key === 'limit' ? 1 : 0) || (key === 'limit' && options[key] > 30)) throw Error('Invalid '+key);
  }
  if (options.sequence !== undefined && (!/^\d+$/.test(options.sequence) || !Number.isSafeInteger(Number(options.sequence)))) throw Error('Invalid sequence');
  if (options.slice && !/^\d+:\d+$/.test(options.slice)) throw Error('Invalid slice START:END');
  if (options.slice) {
    options.slice = options.slice.split(':').map(Number);
    if (!options.slice.every(Number.isSafeInteger) || options.slice[1] < options.slice[0]) throw Error('Invalid slice');
  }
  options.mode ??= 'summary';
  if (!modes.includes(options.mode)) throw Error('Unknown mode');
  if (options.slice && !options.fields) throw Error('--slice requires --fields');
  if ((options.event || options.sequence !== undefined) && options.mode !== 'events') throw Error('--event/--sequence require --mode events');
  if (options.view && !views.includes(options.view)) throw Error('Unknown view');
  if (options.asset && options.mode !== 'content') throw Error('--asset requires --mode content');
  return options;
}

function contextInput(input) {
  let path = resolve(input), context = null;
  if (statSync(path).isFile() && !['index.html', 'events.jsonl', 'data.js', 'manifest.json'].includes(path.split('/').at(-1))) {
    const text = readFileSync(path, 'utf8');
    const start = text.indexOf('{');
    context = JSON.parse(text.slice(start));
    if (typeof context.report !== 'string' || !isAbsolute(context.report)) throw Error('Context requires absolute report path');
    path = context.report;
  }
  return {root: realpathSync(statSync(path).isDirectory() ? path : dirname(path)), context};
}

function modelAPI() {
  const source = readFileSync(new URL('../../Sources/Rearview/RefreshTraceReport.swift', import.meta.url), 'utf8');
  const begin = source.indexOf('// MODEL BEGIN'), end = source.indexOf('// MODEL END');
  if (begin < 0 || end < begin) throw Error('Report model markers missing');
  const code = source.slice(source.indexOf('\n', begin)+1, end);
  return runInNewContext(code+';({summarizeTrace,resolveReference,buildReferenceIndex})', {}, {timeout: 1000});
}

// Every abbreviation is explicit and retrievable by dotted field projection.
function compact(value, path = '', depth = 0) {
  if (typeof value === 'string' && value.length > 240) return {abbreviated: true, path, length: value.length, preview: value.slice(0, 120)};
  if (Array.isArray(value)) return {arrayLength: value.length, path, sample: value.slice(0, 2).map((v, i) => compact(v, path+'.'+i, depth+1)), omitted: Math.max(0, value.length-2)};
  if (value && typeof value === 'object') {
    const entries = Object.entries(value);
    if (depth >= 4) return {objectKeys: entries.length, path, query: '--fields '+path};
    const kept = entries.slice(0, 20);
    return {...Object.fromEntries(kept.map(([k,v]) => [k, compact(v, path ? path+'.'+k : k, depth+1)])), ...(entries.length > kept.length ? {$omittedKeys: entries.length-kept.length, $query: '--fields '+path} : {})};
  }
  return value;
}
function project(value, fields, slice) {
  if (!fields) return compact(value);
  return Object.fromEntries(fields.split(',').map(path => {
    let v = value;
    for (const part of (path === '$' ? [] : path.split('.'))) {
      if (!v || !Object.hasOwn(v, part)) { v = undefined; break; }
      v = v[part];
    }
    const length = typeof v === 'string' || Array.isArray(v) ? v.length : (v && typeof v === 'object' ? Object.keys(v).length : undefined);
    if (slice && length !== undefined) v = typeof v === 'string' || Array.isArray(v) ? v.slice(...slice) : Object.fromEntries(Object.entries(v).slice(...slice));
    return [path, {value: v ?? null, missing: v === undefined, ...(length !== undefined ? {totalLength: length, slice: slice ?? null} : {})}];
  }));
}
function safeFile(root, name) {
  if (typeof name !== 'string' || !name || isAbsolute(name)) return null;
  const path = resolve(root, name), rel = relative(root, path);
  if (rel.startsWith('..') || isAbsolute(rel)) return null;
  try {
    const actual = realpathSync(path), actualRel = relative(root, actual);
    if (actualRel.startsWith('..') || isAbsolute(actualRel) || !statSync(actual).isFile()) return null;
    return {file: rel, path: actual, bytes: statSync(actual).size};
  } catch { return null; }
}

export function inspectTrace(options) {
  const {root, context} = contextInput(options.input);
  const key = options.capture ?? context?.captureKey ?? context?.selection?.captureKey;
  const task = options.task ?? context?.taskID ?? context?.selection?.taskID;
  const view = options.view ?? (typeof context?.view === 'string' ? context.view : context?.view?.id) ?? 'result';
  if (!views.includes(view)) throw Error('Unknown context view');
  const journal = resolve(root, 'events.jsonl'), raw = readFileSync(journal, 'utf8'), rows = [], badLines = [];
  raw.split('\n').forEach((line, i) => {
    if (!line.trim()) return;
    try {
      const r = JSON.parse(line);
      if (!r || typeof r.event !== 'string' || !Number.isFinite(r.time) || !r.fields || typeof r.fields !== 'object' || Array.isArray(r.fields)) throw Error('Invalid row');
      rows.push(r);
    } catch { badLines.push(i+1); }
  });
  const api = modelAPI(), model = api.summarizeTrace(rows);
  const selected = model.summaries.find(m => m.capture.capture === key);
  if (options.mode !== 'overview' && !(options.mode === 'events' && !key && (options.event || options.sequence !== undefined)) && !selected) throw Error('Specify an existing --capture KEY');
  if (task && !selected?.attempts.some(t => t.id === task)) throw Error('Task does not belong to selected capture');
  const selectedTask = task ? selected?.attempts.find(t => t.id === task) : selected?.selected;
  const es = selected ? [...new Set([...selected.events.filter(r => !task || !r.task || r.task === task), ...(selectedTask?.events ?? [])])].sort((a,b) => a.sequence-b.sequence) : rows;
  const histogram = es.reduce((a,r) => (a.set(r.event, (a.get(r.event)||0)+1), a), new Map());
  const assets = es.flatMap(r => Object.entries(r.fields).flatMap(([field, value]) => {
    const f = safeFile(root, value);
    if (f) return [{sequence:r.sequence, field, label:r.fields.label ?? null, ...f}];
    if (['image','file'].includes(field) && typeof value === 'string') return [{sequence:r.sequence,field,label:r.fields.label ?? null,file:value,missing:true}];
    return [];
  }));
  let items;
  if (options.mode === 'events') items = es.filter(r => (!options.event || r.event === options.event) && (options.sequence === undefined || r.sequence === Number(options.sequence)));
  else if (options.mode === 'assets') items = assets;
  else if (options.mode === 'content') {
    const file = safeFile(root, options.asset);
    if (!file || !assets.some(a => a.path === file.path)) throw Error('Asset must be an existing file linked to the selected capture/task');
    items = [JSON.parse(readFileSync(file.path, 'utf8'))];
  } else if (options.mode === 'overview') {
    const counts = new Map();
    for (const m of model.summaries) {
      const k = JSON.stringify([m.engine,m.method,m.status,m.reason,m.followupReason]);
      const entry = counts.get(k) ?? {engine:m.engine,method:m.method,status:m.status,reason:m.reason,followupReason:m.followupReason,count:0,firstCapture:m.capture.capture};
      entry.count++; counts.set(k,entry);
    }
    items = [...counts.values()];
  } else {
    const filtered = {...selected, events:es};
    const ref = api.resolveReference(filtered, view, new Map(model.captures.map(c => [c.capture,c])), api.buildReferenceIndex(model.captures), model.captures);
    const t = selectedTask;
    items = [{capture:key, frameID:selected.capture.fields.frameID, task:t?.id ?? null, engine:selected.engine,
      reason:selected.reason, followupReason:selected.followupReason, method:t?.method ?? selected.method, status:t?.status ?? selected.status,
      timing:{firstDrawMs:t?.firstDraw ? (t.firstDraw.time-selected.capture.time)*1000 : null, finalDrawMs:t?.finalDraw ? (t.finalDraw.time-selected.capture.time)*1000 : null, taskMs:t?.elapsed ?? null, waitMs:selected.wait, waitIncomplete:selected.waitIncomplete},
      reference:ref.capture?.capture ?? null, referenceMissing:ref.capture ? null : ref.missing,
      captureFields:selected.capture.fields},
      ...selected.attempts.map(t => ({kind:'attempt',task:t.id,status:t.status,method:t.method})),
      ...es.filter(r => /queued|replaced|skipped|task\.|failure|omission|display.drawn|^yomi$|^ax.actual$|^ocr.actual$/.test(r.event)).map(r => ({kind:'evidence',...r})),
      ...[...histogram].map(([event,count]) => ({kind:'eventCount',event,count}))];
  }
  const stat = statSync(journal), manifest = resolve(root, 'manifest.json');
  let manifestValue = null, manifestError = null;
  if (existsSync(manifest)) try { manifestValue = JSON.parse(readFileSync(manifest,'utf8')); } catch { manifestError = 'Malformed manifest'; }
  const coverage = rows.filter(r => /omission|recording\.(finished|recovered|failed)/.test(r.event));
  const out = {journal, identity:{bytes:stat.size,mtimeMs:stat.mtimeMs}, interpretation:'Current repository model; saved HTML may differ',
    coverage:{rows:rows.length,captures:model.captures.length,badRows:badLines.length,missingSequences:rows.filter(r => !Number.isSafeInteger(r.sequence)).length,badLineSamples:badLines.slice(0,3),manifest:compact(manifestValue),manifestError,incomplete:existsSync(resolve(root,'incomplete')),warnings:coverage.length,warningSamples:coverage.slice(0,3).map(r => compact({sequence:r.sequence,event:r.event,fields:r.fields}))},
    selection:{capture:key ?? null,task:selectedTask?.id ?? null,view},total:items.length,offset:options.offset,items:[],omitted:0,nextOffset:null};
  const budget = options.mode === 'summary' ? 8192 : 12288;
  for (const item of items.slice(options.offset, options.offset+options.limit)) {
    out.items.push(project(item, options.fields, options.slice));
    if (Buffer.byteLength(JSON.stringify(out)) > budget-500) { out.items.pop(); break; }
  }
  out.omitted = Math.max(0, items.length-options.offset-out.items.length);
  out.nextOffset = out.omitted ? options.offset+out.items.length : null;
  if (!out.items.length && out.omitted) out.notice = 'Item exceeds budget. Narrow --fields and/or --slice; nextOffset stays at this item.';
  // Envelope metadata can itself be oversized in damaged/untrusted recordings.
  if (Buffer.byteLength(JSON.stringify(out)) > budget-1) {
    out.coverage.manifest = {omitted:true,query:'Read manifest.json with selected fields'};
    out.coverage.warningSamples = {omitted:true,count:coverage.length};
  }
  return out;
}
if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  try {
    const options = parseArgs(process.argv.slice(2));
    console.log(options.help ? help : JSON.stringify(inspectTrace(options)));
  } catch (error) { console.error(error.message); process.exitCode = 1; }
}
