#!/usr/bin/env node
//
// Tests the portal's offline behaviour without a browser.
//
//   node html/test-portal.mjs
//
// "The phone holds the request until the node confirms it" is a safety claim made
// in the README and in OPERATIONS.md, and it was previously untested. The failure
// modes here are all silent — a request quietly dropped, or a page that says
// "received" when nothing was stored — so they need pinning rather than
// eyeballing.
//
// Stubs the DOM, fetch, localStorage and timers, then runs the real script out of
// index.html. No dependencies, no jsdom: the point is that this runs anywhere the
// rest of the tooling does.

import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const html = readFileSync(join(HERE, 'index.html'), 'utf8');
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];

const results = [];
const check = (label, ok) => { results.push({ label, ok }); };

// ---------------------------------------------------------------- environment
function makeEnv({ fetchImpl, storage = {} }) {
  const listeners = {};
  const els = {};
  const mk = (id) => ({
    id, value: '', textContent: '', hidden: false, disabled: false,
    style: {}, _handlers: {},
    addEventListener(ev, fn) { this._handlers[ev] = fn; },
    querySelector: () => els.submit,
  });
  for (const id of ['sosForm', 'statusMessage', 'retryNow', 'name', 'location', 'message']) els[id] = mk(id);
  els.retryNow.hidden = true; // as in the markup
  els.submit = mk('submit');
  els.sosForm.querySelector = () => els.submit;
  els.sosForm.reset = function () { els.name.value = els.location.value = els.message.value = ''; };

  // Virtual clock, so a 20-minute give-up window is testable in milliseconds.
  let now = 0;
  const timers = [];
  const env = {
    now: () => now,
    els,
    document: {
      getElementById: (id) => els[id],
      addEventListener: (ev, fn) => { listeners[ev] = fn; },
      get visibilityState() { return env.visibility || 'visible'; },
    },
    localStorage: {
      getItem: (k) => (k in storage ? storage[k] : null),
      setItem: (k, v) => { storage[k] = String(v); },
      removeItem: (k) => { delete storage[k]; },
    },
    storage,
    fire: (ev) => listeners[ev] && listeners[ev](),
    setTimeout: (fn, ms) => { const t = { fn, at: now + (ms || 0), id: timers.length + 1 }; timers.push(t); return t.id; },
    clearTimeout: (id) => { const i = timers.findIndex((t) => t.id === id); if (i >= 0) timers.splice(i, 1); },
    // Advances the clock, running due timers in order. Awaits between each so
    // the async send() settles before the next one is scheduled.
    async advance(ms) {
      const target = now + ms;
      for (let guard = 0; guard < 500; guard++) {
        const due = timers.filter((t) => t.at <= target).sort((a, b) => a.at - b.at)[0];
        if (!due) break;
        timers.splice(timers.indexOf(due), 1);
        now = due.at;
        await due.fn();
        await new Promise((r) => setImmediate(r));
      }
      now = target;
    },
    fetch: fetchImpl,
  };
  return env;
}

async function run(env) {
  const fn = new Function(
    'document', 'localStorage', 'fetch', 'setTimeout', 'clearTimeout', 'Date',
    script
  );
  const FakeDate = class extends Date { static now() { return env.now(); } };
  fn(env.document, env.localStorage, env.fetch, env.setTimeout, env.clearTimeout, FakeDate);
  await new Promise((r) => setImmediate(r));
}

const ok = (body, status = 200) => async () => ({
  status, ok: status < 400, json: async () => body,
});
const netFail = () => async () => { throw new Error('network down'); };

function submit(env, msg = 'roof collapsed, person trapped') {
  env.els.name.value = 'Test Family';
  env.els.location.value = '4th and Main';
  env.els.message.value = msg;
  return env.els.sosForm._handlers.submit({ preventDefault() {} });
}

// What the phone is still holding, whichever shape it is stored in.
function heldMessages(env) {
  const raw = JSON.parse(env.storage['triage.pending'] || '[]');
  return (Array.isArray(raw) ? raw : [raw]).map((e) => e.payload.message);
}
const tick = () => new Promise((r) => setImmediate(r));
const reply = (body, status = 200) => ({ status, ok: status < 400, json: async () => body });
const heldFrom = (message) => ({
  'triage.pending': JSON.stringify({ payload: { name: 'A', location: 'B', message }, at: 0 }),
});

// ============================================================ tests
{
  // A successful send reports the id and keeps nothing on the phone.
  const env = makeEnv({ fetchImpl: ok({ status: 'received', id: '7' }) });
  await run(env);
  await submit(env);
  await new Promise((r) => setImmediate(r));
  check('a stored request reports its id', /#7/.test(env.els.statusMessage.textContent));
  check('nothing is left pending after success', !env.storage['triage.pending']);
}

{
  // The bug that mattered most: an errored n8n execution answers 200 with an
  // empty body, and the portal must not read that as success.
  const env = makeEnv({ fetchImpl: ok({}) });
  await run(env);
  await submit(env);
  await new Promise((r) => setImmediate(r));
  check('HTTP 200 with an empty body is NOT reported as sent',
    /NOT SENT/.test(env.els.statusMessage.textContent));
}

{
  // Network loss: the request must be held, and never described as sent.
  const env = makeEnv({ fetchImpl: netFail() });
  await run(env);
  await submit(env);
  await new Promise((r) => setImmediate(r));
  check('a dropped network holds the request on the phone', !!env.storage['triage.pending']);
  check('and says NOT SENT YET rather than sent',
    /NOT SENT YET/.test(env.els.statusMessage.textContent));
  check('the held payload is what the person typed',
    heldMessages(env).join() === 'roof collapsed, person trapped');
}

{
  // Comes back into range: the retry must deliver it without the person acting.
  let calls = 0;
  const env = makeEnv({
    fetchImpl: async () => {
      calls++;
      if (calls <= 2) throw new Error('still out of range');
      return { status: 200, ok: true, json: async () => ({ status: 'received', id: '12' }) };
    },
  });
  await run(env);
  await submit(env);
  await env.advance(60000);
  check('an automatic retry delivers it once back in range', /#12/.test(env.els.statusMessage.textContent));
  check('and clears it from the phone', !env.storage['triage.pending']);
}

{
  // Backoff: attempts must thin out rather than hammer at a fixed interval.
  let calls = 0;
  const env = makeEnv({ fetchImpl: async () => { calls++; throw new Error('down'); } });
  await run(env);
  await submit(env);
  await env.advance(20 * 60 * 1000);
  check('backoff keeps 20 minutes of retries under 30 attempts', calls > 5 && calls < 30);
  check('a request that never sends is still on the phone', !!env.storage['triage.pending']);
  check('and the person is told it was not sent, not that it failed silently',
    /STILL NOT SENT|NOT SENT/.test(env.els.statusMessage.textContent));
  check('the manual retry button stays hidden while still retrying', env.els.retryNow.hidden === true);
  await env.advance(2 * 60 * 1000);
  const stopped = calls;
  await env.advance(60 * 60 * 1000);
  check('retrying stops after the give-up window', calls === stopped);
  check('and the page says so', /STILL NOT SENT/.test(env.els.statusMessage.textContent));
  check('the manual retry button is offered once retrying stops', env.els.retryNow.hidden === false);
}

{
  // A 400 is a refusal on content. Resending identical content would only be
  // refused again, so it must not be retried or held.
  const env = makeEnv({ fetchImpl: ok({ status: 'rejected', message: 'Please describe what you need.' }, 400) });
  await run(env);
  await submit(env, '');
  await new Promise((r) => setImmediate(r));
  check('a 400 is not retried', !env.storage['triage.pending']);
  check('and the server reason is shown to the person',
    /Please describe what you need/.test(env.els.statusMessage.textContent));
}

{
  // A rate-limit shed is retryable, and must read as "wait", not "broken".
  const env = makeEnv({ fetchImpl: ok({ status: 'rejected', message: 'Too many requests from this device.' }, 429) });
  await run(env);
  await submit(env);
  await new Promise((r) => setImmediate(r));
  check('a 429 is held and retried', !!env.storage['triage.pending']);
}

{
  // An identical resubmission inside ten minutes is recorded against the request
  // already queued. Saying "we already have this" beats implying a second one.
  const env = makeEnv({ fetchImpl: ok({ status: 'received', id: '3', already_logged: true }) });
  await run(env);
  await submit(env);
  await new Promise((r) => setImmediate(r));
  check('a duplicate says the request is already in the queue',
    /already have this request/i.test(env.els.statusMessage.textContent));
}

{
  // A payload left by an earlier visit must be picked up on load.
  const env = makeEnv({
    fetchImpl: ok({ status: 'received', id: '99' }),
    storage: { 'triage.pending': JSON.stringify({ payload: { name: 'A', location: 'B', message: 'C' }, at: 0 }) },
  });
  await run(env);
  await env.advance(30000);
  check('a request held across a reload is resumed and sent', /#99/.test(env.els.statusMessage.textContent));
}

{
  // Refused on a RETRY, not on the first send. The page stops trying at that
  // point, so it must stop claiming that it is still trying.
  let calls = 0;
  const env = makeEnv({
    fetchImpl: async () => {
      if (++calls === 1) throw new Error('down');
      return reply({ status: 'rejected', message: 'Please describe what you need.' }, 400);
    },
  });
  await run(env);
  await submit(env);
  await env.advance(60000);
  const text = env.els.statusMessage.textContent;
  check('a retry refused with a 400 stops retrying', calls === 2);
  check('and no longer claims to be saved or still trying',
    /NOT SENT/.test(text) && !/NOT SENT YET|still trying|saved on this phone/i.test(text));
  check('and gives the server reason', /Please describe what you need/.test(text));
}

{
  // Same refusal after a reload, when the form is empty and the held copy is the
  // only one. Dropping it would lose what the person typed.
  const env = makeEnv({
    fetchImpl: async () => reply({ status: 'rejected', message: 'Refused.' }, 400),
    storage: heldFrom('typed before the reload'),
  });
  await run(env);
  await env.advance(60000);
  check('a refusal after a reload is reported', /NOT SENT\. Refused/.test(env.els.statusMessage.textContent));
  check('and hands the words back to be edited', env.els.message.value === 'typed before the reload');
}

{
  // Two unsent requests on one phone: neither may displace the other.
  let up = false;
  const sent = [];
  const env = makeEnv({
    fetchImpl: async (url, opts) => {
      if (!up) throw new Error('down');
      sent.push(JSON.parse(opts.body).message);
      return reply({ status: 'received', id: String(sent.length) });
    },
    storage: heldFrom('first'),
  });
  await run(env);
  await submit(env, 'second');
  check('a second request does not overwrite an unsent one', heldMessages(env).join() === 'first,second');
  await submit(env, 'second');
  check('tapping submit again does not hold a second copy', heldMessages(env).join() === 'first,second');
  up = true;
  await env.advance(60000);
  check('both are delivered once back in range', sent.join() === 'first,second');
  check('and neither is left on the phone', !env.storage['triage.pending']);
}

{
  // The new request gets through while an older one is still held. "Received" on
  // its own would tell the person everything had been sent.
  const env = makeEnv({
    fetchImpl: async (url, opts) => (JSON.parse(opts.body).message === 'first'
      ? reply({}, 503) : reply({ status: 'received', id: '8' })),
    storage: heldFrom('first'),
  });
  await run(env);
  await submit(env, 'second');
  const text = env.els.statusMessage.textContent;
  check('success for one request does not hide another still unsent', /#8/.test(text) && /NOT SENT/.test(text));
  check('and the unsent one is still held', heldMessages(env).join() === 'first');
}

{
  // One request the node keeps failing on must not block those behind it.
  const env = makeEnv({
    fetchImpl: async (url, opts) => (JSON.parse(opts.body).message === 'first'
      ? reply({}, 500) : reply({ status: 'received', id: '9' })),
    storage: { 'triage.pending': JSON.stringify([
      { id: 'a', at: 0, payload: { name: 'A', location: 'B', message: 'first' } },
      { id: 'b', at: 0, payload: { name: 'A', location: 'B', message: 'second' } },
    ]) },
  });
  await run(env);
  await env.advance(20000);
  check('a request the node cannot store does not block the next', heldMessages(env).join() === 'first');
}

{
  // Someone typing a new request when an old one finally gets through.
  const env = makeEnv({ fetchImpl: ok({ status: 'received', id: '5' }), storage: heldFrom('first') });
  await run(env);
  env.els.message.value = 'half-typed second request';
  await env.advance(20000);
  check('a background delivery does not wipe what is being typed',
    env.els.message.value === 'half-typed second request');
}

{
  // The first send is slow (the model takes 14-57s) and an old retry timer fires
  // meanwhile. The new request must not be posted twice.
  const seen = [];
  const releases = [];
  const env = makeEnv({
    fetchImpl: async (url, opts) => {
      const m = JSON.parse(opts.body).message;
      seen.push(m);
      if (m === 'second') await new Promise((r) => { releases.push(r); });
      return reply({ status: 'received', id: m === 'first' ? '1' : '2' });
    },
    storage: heldFrom('first'),
  });
  await run(env);
  const pending = submit(env, 'second');
  // Not awaited: the unfixed page re-posts "second" here and would hang on it.
  env.advance(20000);
  await tick(); await tick();
  check('a retry does not re-post a request already being sent', seen.filter((m) => m === 'second').length === 1);
  check('and an older delivery does not read as success for the new one',
    !/received/i.test(env.els.statusMessage.textContent));
  releases.forEach((r) => r());
  await pending;
  check('and both are accounted for at the end',
    /#2/.test(env.els.statusMessage.textContent) && /#1/.test(env.els.statusMessage.textContent));
}

{
  // Private browsing can refuse localStorage. The page says it will keep trying,
  // so it has to.
  let calls = 0;
  const env = makeEnv({
    fetchImpl: async () => {
      if (++calls === 1) throw new Error('down');
      return reply({ status: 'received', id: '21' });
    },
  });
  env.localStorage.setItem = () => { throw new Error('QuotaExceededError'); };
  await run(env);
  await submit(env);
  await env.advance(20000);
  check('retrying works when the phone refuses storage', /#21/.test(env.els.statusMessage.textContent));
}

// ============================================================ report
console.log('');
for (const r of results) console.log(`  ${r.ok ? 'PASS' : 'FAIL'}  ${r.label}`);
const failed = results.filter((r) => !r.ok).length;
console.log(`\n  ${results.length - failed} passed, ${failed} failed\n`);
process.exit(failed ? 1 : 0);
