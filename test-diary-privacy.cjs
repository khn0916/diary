const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const source = name => fs.readFileSync(require.resolve('./' + name), 'utf8');
const submit = target => ({ target, preventDefault() {} });

function element() {
  const events = {};
  return {
    events, value: '', open: false,
    addEventListener(name, handler) { events[name] = handler; },
    focus() {},
    reset() {},
    showModal() { this.open = true; },
    close() { this.open = false; }
  };
}

async function checkSecondFactor() {
  const ids = Object.fromEntries([
    'diaryWorkspace', 'loginDialog', 'loginForm', 'loginSecondFactor', 'loginStatus',
    'loginTitle', 'loginDescription', 'openDiary', 'signupSwitch'
  ].map(id => [id, element()]));
  const form = ids.loginForm, credentials = element();
  form.querySelector = () => credentials;
  form.elements = Object.fromEntries(['email', 'password', 'passwordConfirm', 'otp'].map(k => [k, element()]));
  ids.loginDialog.querySelector = () => element();
  ids.diaryWorkspace.hidden = true;
  let opened = false, reads = 0;
  const auth = {
    onAuthStateChange() {},
    async getUser() { return { data: { user: { id: 'fixture-user' } } }; },
    mfa: {
      async getAuthenticatorAssuranceLevel() { return { data: { currentLevel: 'aal1', nextLevel: 'aal2' } }; },
      async listFactors() { return { data: { totp: [{ id: 'fixture-factor' }] } }; },
      async challengeAndVerify({ factorId, code }) {
        assert.equal(factorId, 'fixture-factor');
        return { error: code === '123456' ? null : new Error('Incorrect code') };
      }
    }
  };
  const window = { supabase: { createClient: () => ({ auth }) }, DiaryCloud: {
    async read() { reads++; return { content: {} }; }
  } };
  const document = { currentScript: { src: 'https://example.test/diary-auth.js' },
    getElementById: id => ids[id], createElement: element, head: { append(script) { script.onload(); } } };
  vm.runInNewContext(source('diary-auth.js'), { window, document, URL, URLSearchParams,
    location: { search: '', hash: '' } });
  await window.DiaryAuth.enter(() => { opened = true; });
  assert.equal(credentials.disabled, true);
  assert.equal(ids.loginSecondFactor.hidden, false);
  assert.equal(reads, 0);
  form.elements.otp.value = '000000';
  await form.events.submit(submit(form));
  assert.equal(reads, 0);
  assert.equal(opened, false);
  form.elements.otp.value = '123456';
  await form.events.submit(submit(form));
  assert.equal(reads, 1);
  assert.equal(opened, true);
}

async function checkSubmissionExport() {
  const panel = element();
  panel.querySelector = () => element();
  const record = {
    scope: 'account_executions', unit: 'potentially private unit', rule: 'private rule',
    plan_title: 'private plan', days: [
      { date: '2026-11-27', value: 1, evidence: 'private evidence', sources: [{ id: 10, title: 'private title', minutes: 1 }] },
      { date: '2026-11-30', value: 14, owner_id: 'private owner' },
      { date: '2026-12-01', value: null, text: 'private diary body' }
    ]
  };
  let downloaded;
  const window = { DiaryCloud: {
    async read(kind) { assert.equal(kind, 'study'); return { content: record }; },
    async list() { assert.fail('Submission export must not fetch the full account'); }
  } };
  const document = { getElementById: () => panel, addEventListener() {},
    querySelector: () => null, createElement: () => ({ click() {} }) };
  vm.runInNewContext(source('diary-account.js'), {
    window, document, Blob, setTimeout() {}, PDSModel: { today: () => '2026-11-30' },
    FormData: class { *[Symbol.iterator]() {} },
    URL: { createObjectURL(file) { downloaded = file; return 'blob:fixture'; } }
  });
  const form = { dataset: { diaryAction: 'export-study' }, querySelector: () => element() };
  await panel.events.submit(submit(form));
  const json = await downloaded.text();
  assert.equal(json.includes('private'), false);
  assert.deepEqual(JSON.parse(json), {
    format: 'yeobaek-study-summary-v1', unit: '분', days: [
      { day: 1, date: '2026-11-27', value: 1 },
      { day: 2, date: '2026-11-30', value: 14 },
      { day: 3, date: '2026-12-01', value: null }
    ],
    overall: { count: 2, total: 15, average: 7.5 },
    before: { count: 2, total: 15, average: 7.5 },
    after: { count: 0, total: 0, average: null }
  });
}

Promise.all([checkSecondFactor(), checkSubmissionExport()])
  .then(() => console.log('PASS: protected login and minimal submission export.'))
  .catch(error => { console.error(error); process.exitCode = 1; });
