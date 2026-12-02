# Alexa Scene Manager - Linux CLI

A standalone, terminal-only Linux companion to the Windows PowerShell utility.
It does **not** depend on a Windows machine, an exported cookie file, a graphical
Linux desktop, or a transferred browser session.

The Bash entry point starts a Node.js program using local **headless Chromium**.
You enter your Amazon email/phone, hidden password, and, when requested, a hidden
one-time verification code directly in the Linux terminal.

> **Validation:** A working live workflow has been reported on Debian 13 ARM64
> after installing Chromium's OS dependencies. Automated development tests use
> Bash and Node/Chromium fixtures on Windows, without real credentials.
> Linux x86_64 uses the same implementation but has not yet had a native live
> verification. Amazon may reject headless automation or require an unsupported
> challenge; sign-in cannot be guaranteed for every account.

## Architectures

| Architecture | Support and validation |
| --- | --- |
| ARM64 / `aarch64` | User-confirmed workflow on Debian 13 ARM64 |
| x86_64 / `amd64` | Supported by the same code and browser selection; native live verification pending |

Playwright downloads Chromium for the target machine automatically. Install
dependencies and download the browser separately on each architecture; do not
copy an ARM64 Chromium cache to an x86_64 server.

## What is supported

- Amazon.it sign-in through ordinary browser form submission.
- Separate or combined email/password forms.
- Standard MFA/one-time-code input when Amazon displays a supported code field.
- Hidden password and code input in an interactive terminal or SSH TTY.
- No password or MFA arguments, environment variables, or session files.
- A one-second pause between authentication checks, ending immediately after a
  valid inventory is returned. No periodic polling while you use the scene menu.
- Scene listing, one-based comma-separated multi-selection, and separate
  **SCENES TO DELETE** / **SCENES TO KEEP** previews.
- Exact `DELETE` confirmation, stopped-on-error sequential removal, verification
  after approximately 5 and 30 seconds, and refreshed scene lists.
- Read-only mode, manual refresh, and safe cancellation.

Scene identities use unique Alexa IDs, not names. Duplicate scene names do not
cause an unselected scene to be removed.

## Important limitations

This is not a CAPTCHA solver and does not bypass Amazon security controls.
It stops on detected CAPTCHA or rejected credentials/codes. Passkey-only,
approval-only, MFA-method-selection, and other unsupported flows may require an
interactive browser and cannot be completed by this terminal-only implementation.

The program stops after 30 consecutive checks without a supported sign-in
transition. Time spent entering your credentials or code does not count toward
that limit. Passwords and codes are not automatically resubmitted.

The Amazon API is undocumented and may change. Scene removal is not reversible
through this utility and may break Alexa routines referencing a removed scene.
Home Assistant entities and exposure settings are not modified.

## Requirements

- Linux, Bash, and an interactive terminal.
- Node.js **20 or newer**, with npm.
- Internet access to npm, Playwright downloads, and Amazon.
- Local Chromium and its OS libraries.
- A normal, unprivileged user account with working Chromium sandbox support.

Chromium is headless, so no `DISPLAY`, X11 forwarding, VNC, or desktop session is
required. Headless mode still needs Chromium's Linux system libraries.

Do not run the authenticated application as root or disable Chromium's sandbox.

## Complete setup and launch commands

### 1. Check or install Node.js

```bash
uname -m
node --version
npm --version
```

Keep an existing working Node.js 20+ installation. On **Debian 13**, only if
Node.js or npm is missing:

```bash
sudo apt-get update
sudo apt-get install nodejs npm
node --version
npm --version
```

Verify Node.js is version 20 or newer. Other distributions need an appropriate
trusted Node.js 20+ package source; do not assume their default version is recent
enough.

### 2. Extract the complete Linux release

From the directory containing the downloaded archive:

```bash
tar -xzf AlexaSceneManager-Linux-CLI-v0.1.3.tar.gz
cd alexa-scene-manager-linux
```

If using a repository checkout with a `linux` subdirectory, use `cd linux`
instead.

### 3. Install dependencies

On Debian/Ubuntu, install Chromium's OS libraries as well as the browser:

```bash
npm install --ignore-scripts --no-audit --no-fund
npx playwright-core install-deps chromium
npx playwright-core install chromium --no-shell
chmod +x manage-alexa-scenes.sh
```

The separate `install-deps` setup command installs system packages and may request
`sudo`. Review and authorize it with your administrator. The authenticated
application itself does not install system packages or elevate privileges.

### 4. Run without deleting anything

```bash
./manage-alexa-scenes.sh --list-only
```

### 5. Run with removal enabled

```bash
./manage-alexa-scenes.sh
```

### 6. Display help

```bash
./manage-alexa-scenes.sh --help
```

### SSH access

Replace `user@server` with your own SSH destination. To transfer the source
archive from another computer and open an interactive server session:

```bash
scp AlexaSceneManager-Linux-CLI-v0.1.3.tar.gz user@server:~
ssh -t user@server
```

On the server, run the extraction, dependency, and launch commands above.
Do not pipe credentials into the session or application.
Password and OTP characters are not echoed or placed in shell command history.

### Updating an existing installation

Exit the application. From the parent directory of the existing
`alexa-scene-manager-linux` folder:

```bash
tar -xzf AlexaSceneManager-Linux-CLI-v0.1.3.tar.gz
cd alexa-scene-manager-linux
npm install --ignore-scripts --no-audit --no-fund
./manage-alexa-scenes.sh --list-only
```

This complete archive includes the original startup diagnostics correction.
Reinstall OS libraries or the browser only when missing or required by an updated
browser revision; neither needs to be copied from another architecture.

## Sign-in

1. The program opens Chromium locally in headless mode.
2. Enter your Amazon email address or phone number when prompted.
3. Enter the password in the hidden prompt.
4. If Amazon requests a supported one-time code, enter it in the hidden MFA
   prompt. Use the code from your usual authenticator/SMS/email channel.
5. Authentication is verified by requesting the scene inventory, not merely by
   checking for HTTP `200`.
6. The authentication pages close and the menu uses the in-memory session.

No separate browser or second computer is involved. If Amazon requires a
CAPTCHA, passkey, or another unsupported step, the program reports the limitation
instead of claiming that authentication succeeded.

## Managing scenes

```bash
./manage-alexa-scenes.sh
```

The table columns are `Number`, `Name`, `Source`, and `Id`.

- Enter numbers such as `1,3,7` to select scenes.
- Enter `R` to refresh.
- Enter `Q` to exit.
- Review both the deletion and retention lists.
- Type exactly `DELETE` to proceed; any other confirmation cancels.

Use the latest table: numbers are reassigned after refresh or removal.
Scene names and sources are returned by Alexa and are not translated.

### Progress and verification

For each scene, the terminal prints its name and batch counter before sending
the request, then appends a green tick for **request accepted; verification
pending**, or a red cross for a failed/unconfirmed request.

The two verification waits and checks are announced separately. The final
`Result` column shows a tick only when removal is verified by both inventory
checks and the request acknowledgement. A cross means failed or uncertain;
`-` means the scene was not attempted after an interrupted batch.

An accepted response is not a guarantee of lasting removal. Progress adds no
backend calls and does not change the existing 5/30-second verification schedule.
Set a nonempty `NO_COLOR` to omit ANSI colors; redirected output also uses plain
markers without color escape sequences.

A failed or ambiguous removal stops the batch without retrying the destructive
request. Read the verification results before taking another action. Never
automatically replay a previous list of selection numbers.

`Ctrl+C` stops the workflow, but cannot undo removal requests already accepted by
Amazon. Check the current inventory before resuming after an interrupted batch.

Fully close and reopen the Alexa mobile app if its routine scene picker still
shows cached entries after a verified removal.

## Privacy

Credentials are submitted only to the supported Amazon sign-in host through
normal browser forms. Passwords, codes, cookies, and authentication state are
not written to a file by the application.

The nonpersistent browser context is closed on exit. Closing the authentication
pages after sign-in preserves the in-memory API session only until the program
ends.

The Bash launcher disables Playwright debug output in its child process.
Do not enable request tracing, screenshots, debug logging, or screen recording
while entering real credentials.

Never put passwords, codes, cookies, or personal account inventories in GitHub
issues or chat messages. Share only redacted error messages.

## Tests

Logic, API-response, terminal-secret-input, and removal tests:

```bash
npm test
```

Headless browser fixtures, including optional MFA and unsupported challenges:

```bash
npm run test:browser
```

Fixtures use made-up credentials and intercepted local test pages. They do not
authenticate a real Amazon account or send live removal requests.

## Chromium cannot start

Downloading Chromium does not install its Linux shared libraries. For example:

```text
error while loading shared libraries: libnspr4.so:
cannot open shared object file: No such file or directory
```

On Debian/Ubuntu, run the dependency setup from the project directory:

```bash
npx playwright-core install-deps chromium
./manage-alexa-scenes.sh --list-only
```

If you cannot authorize system-package installation, ask an administrator.
Installing Node packages or downloading Chromium again does not supply missing
OS libraries.

Startup errors include Chromium's original launch diagnostic. This is emitted
before any account credentials are requested; later password/form interaction
errors remain sanitized. Do not disable the sandbox or change kernel settings
to work around a missing shared library.

## Files

| File | Purpose |
| --- | --- |
| [manage-alexa-scenes.sh](./manage-alexa-scenes.sh) | Bash entry point |
| [manage-alexa-scenes.mjs](./manage-alexa-scenes.mjs) | Authentication and scene-management implementation |
| [package.json](./package.json) | Pinned Playwright dependency and test commands |
| [test/manager.test.mjs](./test/manager.test.mjs) | Automated tests and headless browser fixtures |

This implementation intentionally keeps the Windows PowerShell script separate.
