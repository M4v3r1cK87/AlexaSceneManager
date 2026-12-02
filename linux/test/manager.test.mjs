import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import {
  AlexaApi, AuthenticationRequired, Canceled, CliError, InputError, RemovalError,
  ORIGIN, authenticate, launchHeadlessBrowser, parseSelection, readSecret, removalPreview, removeScenes,
  runMenu, toSceneTable, validateEndpoints
} from '../manage-alexa-scenes.mjs';

const endpoint = (id, name, source = 'Home Assistant', type = 'ACTIVITY_TRIGGER') => ({
  id: `amzn1.alexa.endpoint.${id}`, friendlyName: name,
  legacyAppliance: { manufacturerName: source, applianceTypes: [type] }
});
const baseline = () => [
  ...Array.from({ length: 6 }, (_, index) => endpoint(`keep-${index}`, `Keep ${index}`)),
  endpoint('old-a', 'Same name'), endpoint('old-b', 'Same name'),
  endpoint('light', 'A light', 'Home Assistant', 'LIGHT')
];

test('pre-login startup failures preserve the original diagnostic without weakening sandbox settings', async () => {
  let options;
  await assert.rejects(launchHeadlessBrowser({
    async launch(value) {
      options = value;
      throw new Error('error while loading shared libraries: libnspr4.so: cannot open shared object file');
    }
  }), error => error instanceof CliError &&
    error.message.includes('libnspr4.so') &&
    error.message.includes('npx playwright-core install-deps chromium'));
  assert.deepEqual(options, { headless: true, channel: 'chromium', chromiumSandbox: true });
});

function fakeApi(options = {}) {
  return {
    endpoints: baseline(), deleted: new Set(), mutations: [], reads: 0,
    async listEndpoints() {
      this.reads++;
      return this.endpoints.filter(item => {
        if (options.missingOther && this.reads > 1 && item.id.endsWith('keep-0')) return false;
        if (options.reappear && this.reads === 3) return true;
        return !this.deleted.has(item.id);
      });
    },
    async forgetEndpoint(id) {
      this.mutations.push(id);
      if (options.failAt === this.mutations.length) throw new CliError('Simulated HTTP 429');
      this.deleted.add(id);
      if (options.ambiguous) throw new CliError('Unexpected removal response');
    }
  };
}

test('scene inventory, exact-ID previews and one-based input preserve duplicate names', () => {
  const scenes = toSceneTable(validateEndpoints({ endpoints: { items: baseline() } }));
  assert.equal(scenes.length, 8);
  assert.deepEqual(scenes.map(scene => scene.number), [1, 2, 3, 4, 5, 6, 7, 8]);
  const selected = parseSelection('7', scenes);
  const preview = removalPreview(scenes, selected);
  assert.equal(preview.selected.length, 1);
  assert.equal(preview.retained.length, 7);
  assert(preview.retained.some(scene => scene.name === selected[0].name && scene.id !== selected[0].id));
  assert.equal(preview.retained.at(-1).number, 8);
  assert.equal(removalPreview(scenes, scenes).retained.length, 0);
  assert.deepEqual(toSceneTable([]), []);
  for (const invalid of ['', '0', '-1', '1,1', '1,,2', '1-3', '1.5', '999', '999999999999999999', '1; bad-command']) {
    assert.throws(() => parseSelection(invalid, scenes), InputError);
  }
  assert.throws(() => validateEndpoints({ endpoints: { items: 'invalid' } }), CliError);
  const duplicate = baseline();
  duplicate.push(duplicate[0]);
  assert.throws(() => validateEndpoints({ endpoints: { items: duplicate } }), /duplicate/u);
});

test('only selected endpoints are removed and checked at 5 and 30 seconds', async () => {
  const api = fakeApi();
  const selected = toSceneTable(api.endpoints).slice(-2);
  const delays = [];
  const result = await removeScenes(api, selected, { sleep: async delay => delays.push(delay) });
  assert.deepEqual(api.mutations, selected.map(scene => scene.id));
  assert.deepEqual(delays, [300, 300, 5000, 25000]);
  assert.equal(api.reads, 3);
  assert.equal(result.endpoints.length, 7);
  assert.equal(result.endpoints.filter(item => item.id.includes('keep-')).length, 6);
  assert(result.results.every(item => item.status === 'Removed: verified'));
});

test('per-scene progress marks acknowledgements as pending without adding requests or delays', async () => {
  const api = fakeApi();
  const selected = toSceneTable(api.endpoints).slice(-2);
  const events = [];
  const delays = [];
  const result = await removeScenes(api, selected, {
    notify: (message, newline = true) => events.push({ message, newline }),
    sleep: async delay => delays.push(delay)
  });
  const plain = events.map(event => event.message).join('\n').replace(/\u001b\[[0-9;]*m/gu, '');
  assert(plain.includes("[1/2] Removing scene 'Same name'"));
  assert(plain.includes("[2/2] Removing scene 'Same name'"));
  assert(plain.includes('\u2714 Request accepted; verification pending.'));
  assert(events.some(event => event.message.includes('Removing scene') && !event.newline));
  assert(plain.indexOf('verification pending') < plain.indexOf('Waiting 5 seconds'));
  assert(plain.includes('Waiting 25 seconds before verification check 2/2'));
  assert(plain.includes('Verification check 2/2 complete'));
  assert.equal(api.reads, 3);
  assert.deepEqual(api.mutations, selected.map(scene => scene.id));
  assert.deepEqual(delays, [300, 300, 5000, 25000]);
  assert(result.results.every(item => item.status === 'Removed: verified'));
});

test('failed or recurring removals show crosses rather than a verified-success result', async () => {
  for (const options of [{ failAt: 1 }, { reappear: true }]) {
    const api = fakeApi(options);
    const answers = ['7', 'DELETE'];
    let output = '';
    await assert.rejects(runMenu(api, api.endpoints, { text: async () => answers.shift() }, {
      sleep: async () => {}, write: text => { output += text; }
    }), RemovalError);
    const plain = output.replace(/\u001b\[[0-9;]*m/gu, '');
    assert(plain.includes('\u2718'));
    assert(plain.includes('Removal NOT verified'));
    assert(!plain.includes('Removed: verified'));
    if (options.failAt) {
      assert(!plain.includes('Request accepted'));
      assert(plain.includes('Request failed or unconfirmed'));
    } else {
      assert(plain.includes('Request accepted; verification pending.'));
    }
    assert.equal(api.mutations.length, 1);
    assert.equal(api.reads, 3);
  }
});

test('verification read failures are visible and never produce final success', async () => {
  const api = fakeApi();
  const originalList = api.listEndpoints.bind(api);
  api.listEndpoints = async () => {
    const endpoints = await originalList();
    if (api.reads === 2) throw new CliError('Simulated verification API failure');
    return endpoints;
  };
  const selected = toSceneTable(api.endpoints).slice(-1);
  const messages = [];
  await assert.rejects(removeScenes(api, selected, {
    notify: message => messages.push(message), sleep: async () => {}
  }), /Simulated verification API failure/u);
  assert(messages.some(message => message.includes('\u2718') && message.includes('removals remain unconfirmed')));
  assert.equal(api.reads, 2);
  assert.equal(api.mutations.length, 1);
});

test('changed metadata and invalid selections fail before sending mutations', async () => {
  const api = fakeApi();
  const selected = toSceneTable(api.endpoints).slice(-2);
  api.endpoints.find(item => item.id === selected[0].id).friendlyName = 'Changed name';
  await assert.rejects(removeScenes(api, selected), /No removals were sent/u);
  assert.equal(api.mutations.length, 0);
  await assert.rejects(removeScenes(api, []), InputError);
  await assert.rejects(removeScenes(api, [selected[0], selected[0]]), /duplicate/u);
});

test('partial, ambiguous, recurring and unrelated-loss results never become verified success', async () => {
  for (const options of [{ failAt: 2 }, { ambiguous: true }, { reappear: true }, { missingOther: true }]) {
    const api = fakeApi(options);
    const selected = toSceneTable(api.endpoints).slice(-2);
    await assert.rejects(removeScenes(api, selected, { sleep: async () => {} }), error => {
      assert(error instanceof RemovalError);
      if (options.missingOther) {
        assert(error.results.every(result => result.status === 'Verification incomplete'));
      }
      return true;
    });
    assert.equal(api.mutations.length, options.ambiguous ? 1 : 2);
    assert(api.mutations.every(id => selected.some(scene => scene.id === id)));
  }
});

test('read-only and canceled previews send no additional account requests', async () => {
  const api = fakeApi();
  const initial = api.endpoints;
  await runMenu(api, initial, { text: async () => assert.fail('Read-only mode requested input') }, {
    listOnly: true, write: () => {}
  });
  assert.equal(api.reads, 0);
  const answers = ['7', 'NO', 'Q'];
  let output = '';
  await runMenu(api, initial, { text: async () => answers.shift() }, {
    write: text => { output += text; }
  });
  assert(output.includes('SCENES TO DELETE (1)'));
  assert(output.includes('SCENES TO KEEP (7)'));
  assert.equal(api.reads, 0);
  assert.equal(api.mutations.length, 0);
});

test('confirmed multi-selection matches both previews and refreshes the remaining list', async () => {
  const api = fakeApi();
  const answers = ['7,8', 'DELETE', 'Q'];
  let output = '';
  await runMenu(api, api.endpoints, { text: async () => answers.shift() }, {
    write: text => { output += text; }, sleep: async () => {}
  });
  assert.equal(answers.length, 0);
  assert.deepEqual(api.mutations, ['amzn1.alexa.endpoint.old-a', 'amzn1.alexa.endpoint.old-b']);
  assert(output.includes('SCENES TO DELETE (2)'));
  assert(output.includes('SCENES TO KEEP (6)'));
  assert(output.includes('Updated remaining scenes:'));
});

test('protocol checks authentication payloads, never HTTP 200 alone, and disposes responses', async () => {
  const cases = [
    { status: 200, body: { errors: [{ message: 'Unauthenticated call' }], data: null }, error: AuthenticationRequired },
    { status: 401, body: {}, error: AuthenticationRequired },
    { status: 403, body: {}, error: AuthenticationRequired },
    { status: 429, body: {}, error: CliError },
    { status: 200, body: { data: {} }, error: CliError },
    { status: 200, body: { errors: {} }, error: CliError },
    { status: 200, body: { data: { endpoints: { items: [] } } } }
  ];
  for (const item of cases) {
    let disposed = false;
    let calls = 0;
    const context = {
      cookies: async url => {
        assert.equal(url, `${ORIGIN}/nexus/v1/graphql`);
        return [{ name: 'csrf', value: 'fixture%2Dtoken' }];
      },
      request: {
        post: async (url, options) => {
          calls++;
          assert.equal(url, `${ORIGIN}/nexus/v1/graphql`);
          assert.equal(options.headers.csrf, 'fixture-token');
          assert.equal(options.maxRedirects, 0);
          return {
            status: () => item.status, ok: () => item.status === 200,
            json: async () => item.body, dispose: async () => { disposed = true; }
          };
        }
      }
    };
    const api = new AlexaApi(context);
    if (item.error) await assert.rejects(api.listEndpoints(), item.error);
    else assert.deepEqual(await api.listEndpoints(), []);
    assert(disposed);
    assert.equal(calls, 1);
  }
});

test('transport errors never expose cookie/header diagnostics', async () => {
  const api = new AlexaApi({
    cookies: async () => [],
    request: { post: async () => { throw new Error('Simulated cookie=private-fixture diagnostic'); } }
  });
  await assert.rejects(api.listEndpoints(), error =>
    error instanceof CliError && !error.message.includes('private-fixture'));
});

class FakeTty extends EventEmitter {
  isTTY = true;
  isRaw = false;
  paused = true;
  setRawMode(value) { this.isRaw = value; return this; }
  isPaused() { return this.paused; }
  pause() { this.paused = true; return this; }
  resume() { this.paused = false; return this; }
}

test('secret input never echoes characters and restores raw mode and listeners', async () => {
  const input = new FakeTty();
  let output = '';
  const result = readSecret('Password: ', { input, output: { write: text => { output += text; } } });
  input.emit('keypress', 'x', { name: 'x' });
  input.emit('keypress', '\u00e9', {});
  input.emit('keypress', '', { name: 'backspace' });
  input.emit('keypress', ' ', {});
  input.emit('keypress', 's', { name: 's' });
  input.emit('keypress', '\r', { name: 'return' });
  assert.equal(await result, 'x s');
  assert.equal(output, 'Password: \n');
  assert.equal(input.isRaw, false);
  assert.equal(input.isPaused(), true);
  assert.equal(input.listenerCount('keypress'), 0);
});

test('secret input cancellation and non-TTY use fail without leaking input', async () => {
  const input = new FakeTty();
  const result = readSecret('Code: ', { input, output: { write: () => {} } });
  input.emit('keypress', 'secret-fixture', {});
  input.emit('keypress', '\u0003', { ctrl: true, name: 'c' });
  await assert.rejects(result, Canceled);
  assert.equal(input.isRaw, false);
  assert.equal(input.listenerCount('keypress'), 0);
  await assert.rejects(readSecret('Password: ', { input: { isTTY: false } }), /TTY/u);
});

test('authentication returns the first valid inventory without any further prompt or polling', async () => {
  let calls = 0;
  const endpoints = [];
  const result = await authenticate({
    page: {}, api: { listEndpoints: async () => { calls++; return endpoints; } },
    prompts: { text: () => assert.fail('Unexpected prompt'), secret: () => assert.fail('Unexpected secret input') },
    sleep: () => assert.fail('Unexpected polling delay')
  });
  assert.equal(result, endpoints);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(calls, 1);
});

test('cancellation during an authentication request cannot become a successful login', async () => {
  const controller = new AbortController();
  await assert.rejects(authenticate({
    page: {}, prompts: {}, signal: controller.signal,
    api: {
      async listEndpoints() {
        controller.abort(new Canceled('Canceled.'));
        return [];
      }
    }
  }), Canceled);
});

test('cancellation during removal preflight sends no destructive request', async () => {
  const controller = new AbortController();
  const api = fakeApi();
  const selected = toSceneTable(api.endpoints).slice(-1);
  api.listEndpoints = async () => {
    controller.abort(new Canceled('Canceled.'));
    return api.endpoints;
  };
  await assert.rejects(removeScenes(api, selected, { signal: controller.signal }), Canceled);
  assert.equal(api.mutations.length, 0);
});

function fixtureHtml({ mfa = true, combined = false, reject = false, readonly = false, captcha = false } = {}) {
  if (captcha) return '<form><input id="auth-captcha-guess"></form>';
  return `<!doctype html><main id="app"></main><script>
    const options = ${JSON.stringify({ mfa, combined, reject, readonly })};
    let stage = options.combined ? 'combined' : 'email';
    window.submissions = [];
    function render() {
      if (stage === 'done') { document.querySelector('#app').innerHTML = '<div id="signed-in">Ready</div>'; return; }
      if (stage === 'error') { document.querySelector('#app').innerHTML = '<div class="a-alert-error">Rejected</div>'; return; }
      let fields = '';
      if (stage === 'email' || stage === 'combined') fields += '<input id="ap_email_login" name="email">';
      if (stage === 'password' || stage === 'combined') fields +=
        '<input type="password" hidden id="autofill-hint"><input type="password" name="password"' +
        (options.readonly ? ' readonly' : '') + '>';
      if (stage === 'otp') fields += '<input id="auth-mfa-otpcode" name="otpCode" autocomplete="one-time-code">';
      document.querySelector('#app').innerHTML = '<form>' + fields + '<input type="submit" value="Continue"></form>';
      document.querySelector('form').addEventListener('submit', event => {
        event.preventDefault();
        const form = event.target;
        window.submissions.push(stage);
        if (stage === 'email') stage = 'password';
        else if (stage === 'password' || stage === 'combined') {
          if (form.elements.password.value !== 'fixture-password' || options.reject) stage = 'error';
          else stage = options.mfa ? 'otp' : 'done';
        } else if (stage === 'otp') stage = form.elements.otpCode.value === '123456' ? 'done' : 'error';
        render();
      });
    }
    render();
  </script>`;
}

test('headless sign-in uses local intercepted fixtures only', {
  skip: process.env.ALEXA_BROWSER_TESTS !== '1'
}, async t => {
  const { chromium } = await import('playwright-core');
  const browser = await launchHeadlessBrowser(chromium);
  try {
    async function fixture(options, action, host = ORIGIN) {
      const context = await browser.newContext();
      try {
        const page = await context.newPage();
        await page.route('**/*', route => route.fulfill({ contentType: 'text/html', body: fixtureHtml(options) }));
        await page.goto(`${host}/fixture`);
        const state = { apiCalls: 0, textCalls: 0, secretCalls: [], delays: [] };
        const api = {
          async listEndpoints() {
            state.apiCalls++;
            if (await page.locator('#signed-in').count()) return baseline();
            throw new AuthenticationRequired('Simulated pending sign-in');
          }
        };
        const prompts = {
          async text() { state.textCalls++; return 'fixture@example.invalid'; },
          async secret(label) {
            state.secretCalls.push(label);
            return label.includes('MFA') ? '123456' : 'fixture-password';
          }
        };
        const run = () => authenticate({
          page, api, prompts, sleep: async delay => state.delays.push(delay), notify: () => {}
        });
        await action({ state, page, run, prompts });
      } finally {
        await context.close();
      }
    }

    await t.test('separate password and MFA fields prompt locally and stop after authentication', async () => {
      await fixture({ mfa: true }, async ({ state, page, run }) => {
        assert.equal((await run()).length, baseline().length);
        assert.equal(state.textCalls, 1);
        assert.equal(state.secretCalls.length, 2);
        assert.deepEqual(state.delays, [1000, 1000, 1000]);
        assert.equal(state.apiCalls, 4);
        assert.deepEqual(await page.evaluate(() => window.submissions), ['email', 'password', 'otp']);
        await new Promise(resolve => setImmediate(resolve));
        assert.equal(state.apiCalls, 4);
      });
    });

    await t.test('combined email/password form does not request MFA when it is absent', async () => {
      await fixture({ combined: true, mfa: false }, async ({ state, run }) => {
        await run();
        assert.equal(state.textCalls, 1);
        assert.equal(state.secretCalls.length, 1);
      });
    });

    await t.test('CAPTCHA stops before credentials and is never bypassed', async () => {
      await fixture({ captcha: true }, async ({ state, run }) => {
        await assert.rejects(run(), /CAPTCHA/u);
        assert.equal(state.textCalls, 0);
        assert.equal(state.secretCalls.length, 0);
        assert.equal(state.apiCalls, 1);
      });
    });

    await t.test('rejected credentials stop without replaying password or requesting MFA', async () => {
      await fixture({ reject: true }, async ({ state, run }) => {
        await assert.rejects(run(), /rejected sign-in/u);
        assert.equal(state.secretCalls.length, 1);
        assert.equal(state.apiCalls, 3);
      });
    });

    await t.test('untrusted redirect hosts receive no credential input', async () => {
      await fixture({}, async ({ state, run }) => {
        await assert.rejects(run(), /unsupported host/u);
        assert.equal(state.textCalls, 0);
        assert.equal(state.secretCalls.length, 0);
      }, 'https://not-amazon.invalid');
    });

    await t.test('redirects while waiting for terminal input cannot receive the password', async () => {
      await fixture({}, async ({ state, page, run, prompts }) => {
        prompts.secret = async () => {
          state.secretCalls.push('password');
          await page.goto('https://not-amazon.invalid/fixture');
          return 'fixture-password';
        };
        await assert.rejects(run(), /unsupported host/u);
        assert.deepEqual(await page.evaluate(() => window.submissions), []);
        assert.equal(state.secretCalls.length, 1);
      });
    });

    await t.test('password interaction errors do not reveal the value passed to fill', { timeout: 20000 }, async () => {
      await fixture({ readonly: true }, async ({ state, run }) => {
        await assert.rejects(run(), error =>
          error instanceof CliError && error.message.includes('password form') &&
          !error.message.includes('fixture-password'));
        assert.equal(state.secretCalls.length, 1);
      });
    });
  } finally {
    await browser.close();
  }
});
