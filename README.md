# Alexa Scene Manager

**Review what stays. Choose what goes.**

Interactive Windows PowerShell and Linux CLI utilities for listing and
selectively removing Alexa scenes, including obsolete Home Assistant scripts
that remain in Alexa after they have been excluded from discovery.

On Windows, sign in through a visible browser. On Linux, enter your account,
hidden password, and optional OTP in the terminal while a local headless browser
handles Amazon's standard sign-in forms. Neither version requires an exported
session from another computer.

Review both the deletion and retention lists, then confirm only the scenes you
intend to remove.

> **Warning:** Scene removal is not reversible through this tool and may break
> routines that reference the removed scenes. This project uses undocumented
> Amazon APIs, which can change without notice. It is not affiliated with or
> endorsed by Amazon.

## Features

- Windows browser-based sign-in with manual MFA and account challenges.
- Independent Linux terminal sign-in with hidden password and optional OTP.
- Automatic authentication detection: no terminal confirmation after login.
- A one-second pause between unsuccessful authentication checks; polling stops
  immediately when a valid inventory is returned.
- Automatic closure of the authentication pages/windows while the session remains
  available in memory for terminal operations.
- A numbered scene inventory with names, sources, and unique Alexa endpoint IDs.
- Comma-separated multi-selection, such as `1,3,7`.
- Two previews before confirmation: **scenes to delete** and **scenes to keep**.
- An explicit `DELETE` confirmation before any removal.
- Per-scene progress with a counter and tick/cross acknowledgement markers.
- Server-side checks approximately 5 and 30 seconds after the removal requests,
  followed by an updated scene list.
- A read-only mode for checking your account without deleting anything.

## Platforms and requirements

| Platform | Implementation | Validation |
| --- | --- | --- |
| Windows with a desktop | PowerShell and visible Chromium | User-confirmed workflow |
| Linux ARM64 / `aarch64` | Bash, Node.js, and headless Chromium | User-confirmed workflow on Debian 13 ARM64 |
| Linux x86_64 / `amd64` | The same Linux implementation | Architecture supported; native live workflow not yet verified |

Playwright selects Chromium for the host architecture. Install dependencies and
download the browser on each target machine; do not copy an ARM64 browser cache
to an x86_64 host.

### Windows

- Windows with an interactive graphical desktop session.
- **PowerShell 7.4 or newer** (`pwsh`), not Windows PowerShell 5.1.
- `curl.exe`, normally included with current Windows installations.
- Internet access to Amazon, NuGet, and the Playwright browser download servers.
- Space for the Playwright package and Chromium. Initial downloads total several
  hundred megabytes, with additional space required after extraction.

Node.js and the .NET SDK do **not** need to be installed separately.

### Linux

- Linux ARM64 or x86_64, Bash, and an interactive terminal or SSH TTY.
- **Node.js 20 or newer**, with npm.
- Chromium and the Linux libraries required by Playwright.
- A normal, unprivileged user account with working Chromium sandbox support.
- HTTPS access to npm, browser downloads, and Amazon.

No Windows computer, graphical Linux desktop, `DISPLAY`, X11 forwarding, or VNC
is needed. Browser-library installation may require administrator approval;
the authenticated application must run as your normal user.

### Region and language

Both implementations target **Amazon.it**, using `https://alexa.amazon.it` for sign-in
and scene management. Other account regions are not currently configurable or
verified.

The terminal interface is in English. Amazon controls the sign-in page language;
scene names and source values are shown exactly as returned by Alexa.

## Windows quick start

Download [Manage-AlexaScenes.ps1](./Manage-AlexaScenes.ps1), open a terminal in its
directory, and start with read-only mode:

```powershell
pwsh -NoProfile -File .\Manage-AlexaScenes.ps1 -ListOnly
```

On the first run, approve the downloads of Microsoft Playwright and Chromium.
They are cached under:

```text
%LOCALAPPDATA%\AlexaSceneManager
```

The script opens a separate browser session:

1. Sign in to Amazon and complete MFA in the browser.
2. Do not enter your password or MFA code in the terminal.
3. Wait for automatic detection. You do not need to press Enter.
4. The login windows close once the authenticated inventory is available.
5. The script displays the scene table. Read-only mode then exits.

To enable interactive removal:

```powershell
pwsh -NoProfile -File .\Manage-AlexaScenes.ps1
```

## Linux quick start

Complete platform-specific details are in the
[Linux README](./linux/README.md).

### 1. Check Node.js and npm

```bash
uname -m
node --version
npm --version
```

Node.js must be version **20 or newer**. If it is already installed and meets
that requirement, keep the working installation.

On **Debian 13**, if Node.js or npm is missing, install the distribution packages:

```bash
sudo apt-get update
sudo apt-get install nodejs npm
node --version
npm --version
```

On other distributions, install Node.js 20+ and npm from an appropriate trusted
source, then verify the versions before continuing.

### 2. Open the Linux project directory

Choose **one** starting point.

From a repository checkout containing the `linux` directory:

```bash
cd linux
```

Or, from the directory containing the standalone Linux archive:

```bash
tar -xzf AlexaSceneManager-Linux-CLI-v0.1.3.tar.gz
cd alexa-scene-manager-linux
```

### 3. Install application, OS, and browser dependencies

Run these commands from the Linux project directory:

```bash
npm install --ignore-scripts --no-audit --no-fund
npx playwright-core install-deps chromium
npx playwright-core install chromium --no-shell
chmod +x manage-alexa-scenes.sh
```

`install-deps chromium` installs Linux system libraries and may request `sudo`.
Review and authorize that setup separately. Downloading Chromium alone does
**not** install libraries such as `libnspr4.so`.

Do not run the authenticated application as root or disable Chromium's sandbox.

### 4. Start in read-only mode

```bash
./manage-alexa-scenes.sh --list-only
```

Enter your Amazon email/phone, then your password in the hidden prompt. Enter
the hidden OTP only if Amazon requests a supported one-time-code step.
Once the authenticated inventory is available, polling stops automatically
and the scene list appears. Read-only mode then exits.

### 5. Enable interactive removal

```bash
./manage-alexa-scenes.sh
```

Select numbers, review both previews, and type exactly `DELETE` to confirm.
Use `R` to refresh or `Q` to exit.

To display command-line help:

```bash
./manage-alexa-scenes.sh --help
```

### SSH and terminal-only servers

If transferring the archive from another computer, replace `user@server` with
your SSH destination:

```bash
scp AlexaSceneManager-Linux-CLI-v0.1.3.tar.gz user@server:~
ssh -t user@server
```

Then run the extraction, setup, and launch commands above on the server.
Amazon credentials are entered on Linux itself; they are not transferred from
Windows.

Use an interactive TTY. Do not pipe passwords or codes into the program or put
them in command-line arguments, environment variables, cron, or unattended jobs.

### Updating an existing Linux installation

Exit the application first. From the parent of the existing
`alexa-scene-manager-linux` directory:

```bash
tar -xzf AlexaSceneManager-Linux-CLI-v0.1.3.tar.gz
cd alexa-scene-manager-linux
npm install --ignore-scripts --no-audit --no-fund
./manage-alexa-scenes.sh --list-only
```

If the browser revision changes in a future release, run the browser installation
command again. If shared libraries are missing, rerun `install-deps chromium`.

## Selecting scenes

The inventory contains these columns:

| Column | Meaning |
| --- | --- |
| `Number` | One-based selection number in the current table |
| `Name` | Scene name reported by Alexa |
| `Source` | Manufacturer/source label reported by Alexa |
| `Id` | Unique Alexa endpoint ID |

Use the **Number** column, not a zero-based array index.

| Input | Action |
| --- | --- |
| `1,3,7` | Select those scene numbers for removal |
| `R` | Refresh the inventory |
| `Q` | Exit |

Selections are validated before any removal. Empty selections, repeated
numbers, invalid values, and numbers outside the current table are rejected.

After selection, the script displays:

```text
SCENES TO DELETE (2):
...

SCENES TO KEEP (6):
...
```

Review **both** lists. Scene identity is based on its unique ID, not its name,
so two scenes with the same name remain distinct.

Type exactly `DELETE` to proceed. Any other confirmation cancels the operation.
If you selected every scene, the retention preview explicitly shows an empty
list.

> Numbers are reassigned whenever the inventory is refreshed or rebuilt after
> a removal. Always use the latest table, not a previous set of numbers.

## Authentication and privacy

- Windows: passwords, MFA codes, passkeys, and approvals are entered directly
  in Amazon's visible browser interface.
- Linux: account details are entered in the terminal; passwords and OTPs are
  hidden and submitted through local headless Chromium. They are not written
  to a file or passed as command-line arguments.
- The tool creates a separate, nonpersistent browser context; it does not attach
  to your usual browser profile.
- The script does not export cookies or write an authentication-state file.
  Session cookies are used locally in memory for requests to Amazon.
- Closing the authentication pages/windows does not end the in-memory API session.
  The context and browser are closed when the script exits.
- Only expected unauthenticated responses are retried during sign-in. An HTTP
  `200` response by itself is not sufficient: the inventory must also be valid.
- Once sign-in succeeds, there is no background authentication polling.
  Subsequent inventory requests are used for explicit refreshes and the
  removal/preflight verification workflow.

During sign-in, press `Ctrl+C` to cancel; on Windows, closing the login windows
also cancels. Once the scene menu is available, use `Q` to exit.

The Linux version supports standard password and OTP forms, not CAPTCHA,
passkey-only, approval-only, or arbitrary MFA-selection flows. Unsupported
challenges are reported rather than bypassed.

Never commit credentials, session cookies, browser profiles, exported
authentication state, or personal account inventories to a repository.

## Removal safeguards

### Progress and marker meaning

Each selected scene is announced before its request is sent, with its position
in the batch. A green tick means **the request was accepted; verification is
pending**. A red cross means the request failed or its response was not confirmed;
an uncertain response does not prove that the scene remained unchanged.

The program reports both verification waits/checks without sending extra
requests. The final `Result` column uses a tick only for a removal confirmed by
the acknowledgement and both inventory checks, a cross for failure/uncertainty,
and `-` for a scene that was not attempted after a stopped batch.

Progress does not add backend requests or change the verification schedule.
Colors can be disabled with a nonempty `NO_COLOR` environment variable; Linux
also omits ANSI colors when output is not a TTY. Marker characters remain visible.

### Server-side verification

Before removing anything, the script rechecks the selected scene IDs, names, and
sources. If the selection has changed or a selected scene no longer exists, it
stops before sending removal requests.

Removals are sequential. A failed or ambiguous response stops the batch without
automatically retrying the destructive request. The script checks the resulting
inventory and reports which removals were verified, uncertain, or not attempted.

The verification also checks that previously listed, unselected endpoints are
still present. An unexpected disappearance prevents a successful result.

After a successful operation, the updated scene list is displayed. Fully close
and reopen the Alexa mobile app if its routine scene picker still shows stale
entries.

### Home Assistant users

This tool removes Alexa-side scene entries. It does **not** delete Home
Assistant entities or change your exposure filters.

Fix those filters before cleanup. If a skill still exposes a removed scene,
Alexa may discover it again.

## Tests

### Windows

The focused logic tests use simulated inventories and do not sign in to an
Amazon account:

```powershell
pwsh -NoProfile -File .\Test-Manage-AlexaScenes.ps1
```

After the runtime has been prepared by a normal run, optional browser checks
can also be enabled:

```powershell
pwsh -NoProfile -File .\Test-Manage-AlexaScenes.ps1 -BrowserIntegration
```

Browser checks open real Chromium windows, exercise simulated login/selection
flows, and make an anonymous Alexa API request. They do not authenticate an
Amazon account or send live scene-removal requests.

### Linux

From the Linux project directory, after dependency setup:

```bash
npm test
npm run test:browser
```

The Linux tests use fabricated inventories, hidden-input fixtures, and intercepted
browser pages. They do not authenticate an Amazon account or send live removal
requests. Linux ARM64 has additionally been reported working by a user on
Debian 13; Linux x86_64 still needs a native live verification.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| `pwsh` is not found | Install PowerShell 7.4 or newer and reopen the terminal. |
| Node.js is missing or too old | Install Node.js 20+ and npm; verify both before running Linux setup. |
| Chromium reports `libnspr4.so` or another missing library | From the Linux project directory, run `npx playwright-core install-deps chromium`, then retry `--list-only`. |
| Chromium cannot start after library setup | Read the original startup diagnostic; use a normal user and verify host sandbox support. Do not blindly disable protections. |
| A TTY is required | Use an interactive terminal or connect with `ssh -t`; do not pipe credentials. |
| Windows login is not detected | Finish all Amazon challenges. Close the login windows to cancel if needed. |
| Linux reports an unsupported sign-in challenge | The headless password/OTP flow cannot complete every Amazon security challenge; no bypass is attempted. |
| A download fails | Check HTTPS access to NuGet and the Playwright download servers; TLS validation is not disabled. |
| An API or rate-limit error appears | Read the reported result and stop. Do not automatically replay an old list of selection numbers. |
| Deleted scenes return | Check whether a connected skill still exposes them. |
| The Alexa app still shows old entries | Fully close and reopen the app, then check the scene picker again. |

## Repository layout

```text
README.md
Manage-AlexaScenes.ps1
Test-Manage-AlexaScenes.ps1
linux/
  README.md
  manage-alexa-scenes.sh
  manage-alexa-scenes.mjs
  package.json
  test/
    manager.test.mjs
```

The standalone Linux archive contains the contents of `linux/` under an
`alexa-scene-manager-linux` directory, with executable Bash permissions and LF
line endings. It includes the source, documentation, tests, and pinned dependency
manifest, not preinstalled `node_modules` or architecture-specific browser binaries.
