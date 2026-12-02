import { createInterface } from 'node:readline/promises';
import { emitKeypressEvents } from 'node:readline';
import { setTimeout as pause } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { resolve } from 'node:path';

export const ORIGIN = 'https://alexa.amazon.it';
export const INVENTORY_QUERY = `query SceneInventory {
  endpoints { items {
    id friendlyName legacyAppliance { manufacturerName applianceTypes }
  } }
}`;
const FORGET_MUTATION = `mutation Forget($input: ForgetEndpointInput!) {
  forgetEndpoint(forgetEndpointInput: $input) { endpointId }
}`;

export class CliError extends Error {}
export class InputError extends CliError {}
export class AuthenticationRequired extends CliError {}
export class Canceled extends CliError {}
export class RemovalError extends CliError {
  constructor(message, endpoints, results) {
    super(message);
    this.endpoints = endpoints;
    this.results = results;
  }
}

export async function launchHeadlessBrowser(chromium) {
  try {
    return await chromium.launch({ headless: true, channel: 'chromium', chromiumSandbox: true });
  } catch (error) {
    const diagnostic = error instanceof Error ? error.message : String(error);
    throw new CliError(
      'Chromium could not start before sign-in.\n' +
      'For missing Linux runtime libraries, run: npx playwright-core install-deps chromium\n' +
      'Keep the sandbox enabled and run the application as a normal user.\n\n' +
      diagnostic
    );
  }
}

function isObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function display(value) {
  return String(value).replace(/[\u0000-\u001f\u007f]/gu, character =>
    `\\x${character.charCodeAt(0).toString(16).padStart(2, '0')}`);
}

function progressMark(success) {
  const symbol = success ? '\u2714' : '\u2718';
  return process.stdout.isTTY && !process.env.NO_COLOR
    ? `\u001b[1;${success ? 32 : 31}m${symbol}\u001b[0m` : symbol;
}

export function validateEndpoints(data) {
  const items = data?.endpoints?.items;
  if (!Array.isArray(items)) throw new CliError('Unexpected Alexa endpoint inventory format.');
  const ids = new Set();
  for (const item of items) {
    if (!isObject(item) || typeof item.id !== 'string' ||
        !item.id.startsWith('amzn1.alexa.endpoint.') || ids.has(item.id)) {
      throw new CliError('Missing, unexpected, or duplicate Alexa endpoint ID.');
    }
    ids.add(item.id);
  }
  return items;
}

export class AlexaApi {
  constructor(context) {
    this.context = context;
  }

  async graphql(query, variables = {}) {
    const url = `${ORIGIN}/nexus/v1/graphql`;
    const cookies = await this.context.cookies(url);
    const headers = {
      'Content-Type': 'application/json',
      Accept: 'application/json',
      Origin: ORIGIN,
      Referer: `${ORIGIN}/`,
      'x-amzn-caller-package': 'AlexaDCWebsiteAssets'
    };
    const csrf = cookies.find(cookie => cookie.name === 'csrf');
    if (csrf) headers.csrf = decodeURIComponent(csrf.value);
    let response;
    try {
      response = await this.context.request.post(url, {
        headers, data: { query, variables }, timeout: 30000,
        maxRedirects: 0, failOnStatusCode: false
      });
    } catch {
      throw new CliError('Alexa request failed before a response arrived. Check network access; no automatic retry.');
    }
    try {
      if ([401, 403].includes(response.status())) {
        throw new AuthenticationRequired('The Alexa session is unauthorized or has expired.');
      }
      if (!response.ok()) throw new CliError(`Alexa request failed: HTTP ${response.status()}.`);
      let result;
      try {
        result = await response.json();
      } catch {
        throw new CliError('Alexa returned invalid JSON.');
      }
      if (!isObject(result)) throw new CliError('Unexpected GraphQL response format.');
      if (result.errors != null && !Array.isArray(result.errors)) {
        throw new CliError('Unexpected GraphQL error payload.');
      }
      if (Array.isArray(result.errors) && result.errors.length) {
        if (result.errors.some(error => !isObject(error) || typeof error.message !== 'string')) {
          throw new CliError('Unexpected GraphQL error payload.');
        }
        const messages = result.errors.map(error => String(error.message));
        if (messages.some(message => message.toLowerCase() === 'unauthenticated call')) {
          throw new AuthenticationRequired('Amazon sign-in is incomplete or the session has expired.');
        }
        throw new CliError(`Alexa GraphQL error: ${messages.map(display).join('; ')}`);
      }
      if (!isObject(result.data)) throw new CliError('The GraphQL response does not contain the expected data.');
      return result.data;
    } finally {
      await response.dispose();
    }
  }

  async listEndpoints() {
    return validateEndpoints(await this.graphql(INVENTORY_QUERY));
  }

  async forgetEndpoint(id) {
    const data = await this.graphql(FORGET_MUTATION, { input: { endpointId: id } });
    if (data.forgetEndpoint?.endpointId !== id) {
      throw new CliError('Unexpected removal response: the change may already have taken effect.');
    }
  }
}

export function toSceneTable(endpoints) {
  const scenes = endpoints.filter(endpoint => {
    const types = endpoint.legacyAppliance?.applianceTypes;
    return Array.isArray(types) && types.some(type =>
      type === 'SCENE_TRIGGER' || type === 'ACTIVITY_TRIGGER');
  }).map(endpoint => {
    if (typeof endpoint.friendlyName !== 'string' || !endpoint.friendlyName.trim()) {
      throw new CliError('An Alexa scene has no valid name.');
    }
    const source = endpoint.legacyAppliance.manufacturerName;
    return {
      number: 0, name: endpoint.friendlyName,
      source: typeof source === 'string' && source.trim() ? source : '(source unavailable)',
      id: endpoint.id
    };
  });
  const compare = new Intl.Collator('en').compare;
  scenes.sort((a, b) => compare(a.source, b.source) || compare(a.name, b.name) || compare(a.id, b.id));
  return scenes.map((scene, index) => ({ ...scene, number: index + 1 }));
}

export function parseSelection(text, scenes) {
  if (!text.trim()) throw new InputError('Empty selection: enter comma-separated numbers or Q to quit.');
  const seen = new Set();
  return text.split(',').map(part => {
    const token = part.trim();
    if (!/^[1-9][0-9]*$/u.test(token) || !Number.isSafeInteger(Number(token))) {
      throw new InputError(`Invalid number: '${display(token)}'. Example: 1,2,3.`);
    }
    const number = Number(token);
    if (seen.has(number)) throw new InputError(`Repeated number: ${number}. No removals were sent.`);
    seen.add(number);
    const scene = scenes.find(item => item.number === number);
    if (!scene) throw new InputError(`Number ${number} does not exist in the current table.`);
    return scene;
  });
}

export function removalPreview(scenes, selected) {
  const ids = new Set(selected.map(scene => scene.id));
  return { selected, retained: scenes.filter(scene => !ids.has(scene.id)) };
}

export function printTable(rows, columns, write = text => process.stdout.write(text)) {
  if (!rows.length) {
    write('No scenes in this list.\n');
    return;
  }
  const cells = rows.map(row => columns.map(([key]) => display(row[key])));
  const widths = columns.map(([, title], index) =>
    Math.max(title.length, ...cells.map(row => row[index].length)));
  const line = row => row.map((value, index) => value.padEnd(widths[index])).join('  ').trimEnd();
  write(`${line(columns.map(([, title]) => title))}\n`);
  write(`${line(widths.map(width => '-'.repeat(width)))}\n`);
  for (const row of cells) write(`${line(row)}\n`);
}

export function printScenes(scenes, write) {
  printTable(scenes, [['number', 'Number'], ['name', 'Name'], ['source', 'Source'], ['id', 'Id']], write);
}

function printRemovalResults(results, write) {
  const rows = results.map(result => ({
  ...result,
  result: result.status === 'Removed: verified' ? '\u2714'
    : result.status.startsWith('Not attempted:') ? '-' : '\u2718'
  }));
  printTable(rows, [['result', 'Result'], ['number', 'Number'], ['name', 'Name'], ['status', 'Status']], write);
}

export function readSecret(label, {
  input = process.stdin, output = process.stdout, signal
} = {}) {
  if (!input.isTTY || typeof input.setRawMode !== 'function') {
    return Promise.reject(new CliError('Password and MFA input require an interactive terminal (TTY).'));
  }
  signal?.throwIfAborted();
  emitKeypressEvents(input);
  const wasRaw = Boolean(input.isRaw);
  const wasPaused = input.isPaused();
  return new Promise((resolveSecret, reject) => {
    const characters = [];
    let finished = false;
    const finish = (error, value) => {
      if (finished) return;
      finished = true;
      input.off('keypress', onKey);
      input.off('end', onEnd);
      input.off('error', onError);
      signal?.removeEventListener('abort', onAbort);
      try {
        input.setRawMode(wasRaw);
        if (wasPaused) input.pause();
      } catch {
        error = new CliError('Unable to restore the terminal after secret input.');
      }
      output.write('\n');
      if (error) reject(error);
      else resolveSecret(value);
    };
    const onKey = (text, key = {}) => {
      if (key.ctrl && ['c', 'd'].includes(key.name)) return finish(new Canceled('Canceled.'));
      if (['return', 'enter'].includes(key.name)) return finish(null, characters.join(''));
      if (key.name === 'backspace') {
        characters.pop();
        return;
      }
      if (!key.ctrl && !key.meta && text && !/[\u0000-\u001f\u007f]/u.test(text)) {
        characters.push(...text);
      }
    };
    const onEnd = () => finish(new Canceled('Secret input ended before confirmation.'));
    const onError = () => finish(new CliError('Unable to read secret input.'));
    const onAbort = () => finish(new Canceled('Canceled.'));
    input.on('keypress', onKey);
    input.on('end', onEnd);
    input.on('error', onError);
    signal?.addEventListener('abort', onAbort, { once: true });
    try {
      input.setRawMode(true);
      output.write(label);
      input.resume();
    } catch {
      finish(new CliError('Unable to initialize hidden terminal input.'));
    }
  });
}

export class TerminalPrompts {
  constructor(signal) {
    this.signal = signal;
  }

  async text(label) {
    const terminal = createInterface({ input: process.stdin, output: process.stdout });
    const controller = new AbortController();
    const onInterrupt = () => controller.abort(new Canceled('Input canceled or closed.'));
    terminal.once('SIGINT', onInterrupt);
    terminal.once('close', onInterrupt);
    this.signal?.addEventListener('abort', onInterrupt, { once: true });
    try {
      this.signal?.throwIfAborted();
      return await terminal.question(label, { signal: controller.signal });
    } catch {
      throw new Canceled('Input canceled or closed.');
    } finally {
      this.signal?.removeEventListener('abort', onInterrupt);
      terminal.close();
    }
  }

  secret(label) {
    return readSecret(label, { signal: this.signal });
  }
}

async function firstVisible(page, selectors) {
  for (const selector of selectors) {
    const matches = page.locator(selector);
    for (let index = 0; index < await matches.count(); index++) {
      const locator = matches.nth(index);
      if (await locator.isVisible()) return locator;
    }
  }
  return null;
}

function requireAmazonOrigin(page) {
  const origin = new URL(page.url()).origin;
  if (!['https://amazon.it', 'https://www.amazon.it', ORIGIN].includes(origin)) {
    throw new CliError('Amazon redirected sign-in to an unsupported host. No credentials were submitted there.');
  }
}

async function submitField(field, value, description) {
  requireAmazonOrigin(field.page());
  try {
    await field.fill(value, { timeout: 10000 });
    const form = field.locator('xpath=ancestor::form[1]');
    if (await form.count()) {
      const button = await firstVisible(form, [
        '#signInSubmit', '#continue', '#auth-signin-button', '#cvf-submit-otp-button',
        'input[type="submit"]', 'button[type="submit"]'
      ]);
      if (button) {
        await button.click({ timeout: 10000 });
        return;
      }
    }
    await field.press('Enter', { timeout: 10000 });
  } catch {
    // Playwright interaction errors can include the value passed to fill().
    throw new CliError(`Unable to submit the ${description} form. Amazon may require an unsupported sign-in step.`);
  }
}

async function requiredInput(prompts, method, label, { trim = false, otp = false } = {}) {
  while (true) {
    let value = await prompts[method](label);
    if (trim) value = value.trim();
    if (value.length && (!otp || /^[0-9]{6,8}$/u.test(value))) return value;
    prompts.notify?.(otp ? 'Enter a 6-8 digit one-time code.' : 'The value cannot be empty.');
  }
}

export async function authenticate({
  page, api, prompts, sleep = milliseconds => pause(milliseconds), signal,
  notify = message => process.stdout.write(`${message}\n`)
}) {
  let emailSubmitted = false;
  let passwordSubmitted = false;
  let otpSubmitted = false;
  let idlePolls = 0;
  while (true) {
    signal?.throwIfAborted();
    try {
      const endpoints = await api.listEndpoints();
      signal?.throwIfAborted();
      return endpoints;
    } catch (error) {
      signal?.throwIfAborted();
      if (!(error instanceof AuthenticationRequired)) throw error;
    }
    if (page.isClosed()) throw new Canceled('The sign-in page was closed.');
    requireAmazonOrigin(page);
    const captcha = await firstVisible(page, [
      '#auth-captcha-image', '#auth-captcha-guess', 'input[name="guess"]',
      'iframe[src*="captcha"]', 'form[action*="validateCaptcha"]'
    ]);
    if (captcha) {
      throw new CliError('Amazon requires a CAPTCHA. This terminal-only flow cannot complete it; no bypass will be attempted.');
    }
    const errorBox = await firstVisible(page, ['#auth-error-message-box', '.a-alert-error']);
    if (errorBox) {
      throw new CliError('Amazon rejected sign-in or the one-time code. Check your credentials and account challenges; no automatic credential retry.');
    }
    const email = await firstVisible(page, [
      '#ap_email_login', '#ap_email', 'input[name="email"]', 'input[autocomplete="username"]'
    ]);
    const password = await firstVisible(page, ['#ap_password', '#ap_password_login', 'input[type="password"]']);
    const otp = await firstVisible(page, [
      '#auth-mfa-otpcode', 'input[name="otpCode"]', 'input[autocomplete="one-time-code"]',
      '#cvf-input-code', 'input[name="code"]'
    ]);
    if (email && !emailSubmitted) {
      const username = await requiredInput(prompts, 'text', 'Amazon email or phone: ', { trim: true });
      if (password) {
        requireAmazonOrigin(page);
        try {
          await email.fill(username, { timeout: 10000 });
        } catch {
          throw new CliError('Unable to enter the Amazon account identifier.');
        }
      } else {
        await submitField(email, username, 'account identifier');
      }
      emailSubmitted = true;
      idlePolls = 0;
    } else if (password && !passwordSubmitted) {
      if (!emailSubmitted) throw new CliError('Amazon requested a password before an account was selected. Unsupported sign-in flow.');
      const value = await requiredInput(prompts, 'secret', 'Amazon password (hidden): ');
      await submitField(password, value, 'password');
      passwordSubmitted = true;
      idlePolls = 0;
    } else if (otp && !otpSubmitted) {
      notify('Amazon is requesting a one-time verification code.');
      const value = await requiredInput(prompts, 'secret', 'MFA / one-time code (hidden): ', { trim: true, otp: true });
      await submitField(otp, value, 'one-time code');
      otpSubmitted = true;
      idlePolls = 0;
    } else {
      idlePolls++;
      if (idlePolls >= 30) {
        throw new CliError('Amazon sign-in did not advance to a supported step. A passkey, app approval, method selection, or automation restriction may require an interactive browser.');
      }
    }
    await sleep(1000);
  }
}

export async function removeScenes(api, selected, {
  sleep = milliseconds => pause(milliseconds), notify = () => {}, signal
} = {}) {
  signal?.throwIfAborted();
  if (!selected.length) throw new InputError('No scenes selected.');
  const ids = new Set(selected.map(scene => scene.id));
  if (ids.size !== selected.length || selected.some(scene => !scene.id)) {
    throw new InputError('The selection contains missing or duplicate IDs.');
  }
  notify(`Checking ${selected.length} selected scene identities...`);
  const before = await api.listEndpoints();
  signal?.throwIfAborted();
  const current = toSceneTable(before);
  for (const scene of selected) {
    const live = current.find(item => item.id === scene.id);
    if (!live || live.name !== scene.name || live.source !== scene.source) {
      throw new CliError(`Scene '${display(scene.name)}' changed or no longer exists. No removals were sent.`);
    }
  }
  const attempted = new Set();
  const acknowledged = new Set();
  let requestFailure = false;
  let position = 0;
  for (const scene of selected) {
    signal?.throwIfAborted();
    position++;
    notify(`[${position}/${selected.length}] Removing scene '${display(scene.name)}'... `, false);
    attempted.add(scene.id);
    try {
      await api.forgetEndpoint(scene.id);
      acknowledged.add(scene.id);
    } catch (error) {
      requestFailure = true;
      notify(`${progressMark(false)} Request failed or unconfirmed.`);
      notify(`Request for '${display(scene.name)}' was not confirmed. Batch stopped; no automatic retry.`);
      if (error instanceof CliError) notify(error.message);
      break;
    }
    notify(`${progressMark(true)} Request accepted; verification pending.`);
    await sleep(300);
  }
  notify(`Checking ${attempted.size} attempted requests; please wait about 30 seconds...`);
  const confirmed = new Set(attempted);
  let after;
  let completedChecks = 0;
  const results = () => selected.map(scene => ({
    number: scene.number, name: scene.name,
    status: !attempted.has(scene.id) ? 'Not attempted: batch stopped'
      : completedChecks < 2 ? 'Verification incomplete'
      : !confirmed.has(scene.id) ? 'Removal NOT verified'
      : acknowledged.has(scene.id) ? 'Removed: verified' : 'Absent, but response unconfirmed'
  }));
  for (const delay of [5000, 25000]) {
    const check = completedChecks + 1;
    notify(`Waiting ${delay / 1000} seconds before verification check ${check}/2...`);
    await sleep(delay);
    notify(`Verifying removal results (${check}/2)...`);
    try {
      after = await api.listEndpoints();
    } catch (error) {
      notify(`${progressMark(false)} Verification check ${check}/2 failed; removals remain unconfirmed.`);
      throw error;
    }
    const remaining = new Set(after.map(item => item.id));
    let absentCount = 0;
    for (const id of attempted) {
      if (remaining.has(id)) confirmed.delete(id);
      else absentCount++;
    }
    if (before.some(item => !attempted.has(item.id) && !remaining.has(item.id))) {
      notify(`${progressMark(false)} Verification stopped: unselected endpoints are missing.`);
      throw new RemovalError('Other endpoints disappeared. Verification is incomplete; stop before further removals.', after, results());
    }
    completedChecks++;
    notify(`Verification check ${check}/2 complete: ${absentCount}/${attempted.size} attempted scenes currently absent.`);
  }
  if (requestFailure || confirmed.size !== selected.length) {
    throw new RemovalError('The operation was not fully confirmed. Review the current list; do not replay old selection numbers.', after, results());
  }
  return { endpoints: after, results: results() };
}

export async function runMenu(api, initial, prompts, {
  listOnly = false, write = text => process.stdout.write(text), sleep, signal
} = {}) {
  let endpoints = initial;
  while (true) {
    signal?.throwIfAborted();
    const scenes = toSceneTable(endpoints);
    printScenes(scenes, write);
    write(`Scenes listed: ${scenes.length}. Use Number, starting at 1.\n`);
    if (listOnly || !scenes.length) return;
    const input = (await prompts.text('Scene numbers to delete (1,2,3), R to refresh, Q to quit: ')).trim();
    if (input.toUpperCase() === 'Q') return;
    if (input.toUpperCase() === 'R') {
      endpoints = await api.listEndpoints();
      continue;
    }
    let selected;
    try {
      selected = parseSelection(input, scenes);
    } catch (error) {
      if (!(error instanceof InputError)) throw error;
      write(`${error.message}\n`);
      continue;
    }
    const preview = removalPreview(scenes, selected);
    write(`\nSCENES TO DELETE (${selected.length}):\n`);
    printScenes(preview.selected, write);
    write(`\nSCENES TO KEEP (${preview.retained.length}):\n`);
    printScenes(preview.retained, write);
    if ((await prompts.text('This cannot be undone. Type DELETE exactly to confirm: ')).trim() !== 'DELETE') {
      write('Canceled. No removals were sent.\n');
      continue;
    }
    let outcome;
    try {
      outcome = await removeScenes(api, selected, {
        sleep, signal,
        notify: (message, newline = true) => write(`${message}${newline ? '\n' : ''}`)
      });
    } catch (error) {
      if (error instanceof RemovalError) {
        printRemovalResults(error.results, write);
        write('\nCurrent remaining scenes:\n');
        printScenes(toSceneTable(error.endpoints), write);
      }
      throw error;
    }
    printRemovalResults(outcome.results, write);
    write('Removal verified. Fully close and reopen the Alexa mobile app if its list is stale.\n');
    endpoints = outcome.endpoints;
    write('\nUpdated remaining scenes:\n');
  }
}

const HELP = `Alexa Scene Manager - Linux CLI

Usage: ./manage-alexa-scenes.sh [--list-only]

  --list-only  Sign in and list scenes without allowing removals.
  --help       Show this help.

Requires Node.js 20+, npm dependencies, local Chromium, and an interactive TTY.
Sign-in is performed locally with a headless browser. Password and MFA input
are hidden. CAPTCHA, passkey-only, approval-only and unsupported challenges
cannot be completed by this flow. No Windows machine or exported session is used.
`;

export async function main(args = process.argv.slice(2)) {
  if (args.includes('--help') || args.includes('-h')) {
    process.stdout.write(HELP);
    return;
  }
  if (args.some(arg => arg !== '--list-only')) throw new InputError('Unknown option. Use --help.');
  if (!process.stdin.isTTY || !process.stdout.isTTY) {
    throw new CliError('Run in an interactive terminal or SSH session with a TTY. Credentials cannot be piped.');
  }
  if (process.env.DEBUG || (process.env.PWDEBUG && process.env.PWDEBUG !== '0')) {
    throw new CliError('Disable DEBUG and PWDEBUG before entering credentials, or use the Bash launcher.');
  }
  let chromium;
  try {
    ({ chromium } = await import('playwright-core'));
  } catch {
    throw new CliError('Playwright is not installed. Run npm install in this script directory.');
  }
  const controller = new AbortController();
  const onInterrupt = () => controller.abort(new Canceled('Canceled.'));
  process.on('SIGINT', onInterrupt);
  let browser;
  let context;
  try {
    browser = await launchHeadlessBrowser(chromium);
    context = await browser.newContext({ acceptDownloads: false, locale: 'it-IT' });
    const page = await context.newPage();
    await page.goto(`${ORIGIN}/`, { waitUntil: 'domcontentloaded', timeout: 30000 });
    const prompts = new TerminalPrompts(controller.signal);
    prompts.notify = message => process.stdout.write(`${message}\n`);
    const api = new AlexaApi(context);
    process.stdout.write('Sign in locally to Amazon.it. Password and one-time codes are hidden; Ctrl+C cancels.\n');
    const endpoints = await authenticate({
      page, api, prompts, signal: controller.signal,
      sleep: milliseconds => pause(milliseconds, undefined, { signal: controller.signal })
    });
    for (const loginPage of context.pages()) await loginPage.close();
    process.stdout.write('Sign-in verified. Authentication polling stopped. Session remains in memory only.\n');
    await runMenu(api, endpoints, prompts, {
      listOnly: args.includes('--list-only'),
      signal: controller.signal,
      sleep: milliseconds => pause(milliseconds, undefined, { signal: controller.signal })
    });
  } catch (error) {
    if (controller.signal.aborted) throw new Canceled('Canceled.');
    throw error;
  } finally {
    try {
      if (context) await context.close();
    } finally {
      try {
        if (browser) await browser.close();
      } finally {
        process.off('SIGINT', onInterrupt);
      }
    }
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch(error => {
    const canceled = error instanceof Canceled || error.name === 'AbortError';
    process.stderr.write(`${canceled ? 'Canceled.' : `Error: ${error instanceof CliError ? error.message : 'Unexpected failure. No credentials or diagnostic state were saved.'}`}\n`);
    process.exitCode = canceled ? 130 : 1;
  });
}
