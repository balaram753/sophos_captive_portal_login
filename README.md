# Captive Portal Login — portable scripts

Two standalone scripts. **No portal URL or password is hardcoded** — both read
credentials from global environment variables first, then external files, so the
same files work for every member and every device.

| File | Platform |
|---|---|
| `portal.sh` | Raspberry Pi OS, Ubuntu, Debian, Arch, Alpine, Fedora, macOS — any POSIX shell |
| `portal.bat` | Windows 7+ (self-contained; extracts embedded PowerShell at runtime) |

Requires only `curl` (`curl.exe` on Windows; PowerShell fallback if missing).
`portal.sh` optionally uses `python3` to auto-discover the login form; if absent,
set `LOGIN_URL` in the config manually.

---

## Quick start

### Linux / Pi
```sh
chmod +x portal.sh
./portal.sh --init          # creates template portal.conf + credentials beside the script
# edit portal.conf and credentials
./portal.sh                 # detect + log in
```

### Windows
Double-click `portal.bat`, or:
```bat
portal.bat --init
portal.bat
```

### Use global variables (recommended on Windows)

Set once in **Command Prompt**, then **close and reopen CMD** (or log out/in):

```bat
setx PORTAL_USER "your_roll_number"
setx PORTAL_PASS "your_password"
```

Optional extra accounts:

```bat
setx PORTAL_USER2 "second_id"
setx PORTAL_PASS2 "second_password"
setx PORTAL_USER3 "third_id"
setx PORTAL_PASS3 "third_password"
```

Aliases also accepted: `PORTAL_USERNAME`/`PORTAL_PASSWORD`,
`WIFI_USERNAME`/`WIFI_PASSWORD` (and `...2`, `...3`).

Global variables take priority over the `credentials` file, so you do not need
to keep a plaintext credentials file beside the script.

---

## Commands (both)

| Command | Meaning |
|---|---|
| *(no args)* | Detect portal, discover form, try each account until online |
| `--verify` | Exit `0` if online, `1` if captive (great for scripts/cron) |
| `--open` | Open the portal page in the default browser |
| `--init` | Create template `portal.conf` + `credentials` next to the script |
| `--help` | Show resolved config/credential paths |

---

## Config file (`portal.conf`)

```ini
CHECK_URL=http://www.google.com/generate_204
OK_CODE=204
# LOGIN_URL=http://10.0.0.1/login     # set if auto-discovery fails
# METHOD=POST                         # POST or GET
# USER_FIELD=username
# PASS_FIELD=password
# EXTRA=button%3DLogin                # must be URL-encoded
# PORTAL_URL=http://10.0.0.1/         # fallback page
# WAIT=18

# Cyberoam / Sophos portals (login.xml API):
# BACKEND=cyberoam
# LOGIN_URL=https://portal.example/login.xml
# ACK_URL=https://portal.example/live
# LOGOUT_URL=https://portal.example/logout.xml
# PRODUCT_TYPE=2
```

### Cyberoam / Sophos (no browser)

For portals that load `httpclient.html` and use `cyberoamAjax.js`, set
`BACKEND=cyberoam` and point `LOGIN_URL` at `login.xml`. The script then posts:

```
mode=191&username=<user>&password=<pass>&a=<epoch_ms>&producttype=2
```

followed by `mode=192` to `/live` (keep-alive). No HTML form discovery and no
browser are used. `BACKEND=auto` detects this automatically when `LOGIN_URL`
contains `login.xml`.

## Credentials file (`credentials`, keep chmod 600)

```ini
USER=student_id
PASS=your_password
USER2=backup_id
PASS2=backup_password
USER3=
PASS3=
```

Legacy names `FALLBACK_USER` / `FALLBACK_PASS` are also supported.

---

## Where config is searched (first readable wins)

**portal.sh**
1. `$PORTAL_CONF` / `$PORTAL_CRED`
2. Folder containing `portal.sh`
3. `~/.config/portal/`
4. `~/.config/captive-portal/` (your existing setup — picked up automatically)

**portal.bat**
1. `%PORTAL_CONF%` / `%PORTAL_CRED%`
2. Folder containing `portal.bat`
3. `%USERPROFILE%\.config\portal\`
4. `%USERPROFILE%\.config\captive-portal\`

Environment overrides (both): `PORTAL_CHECK_URL`, `PORTAL_OK_CODE`,
`PORTAL_LOGIN_URL`, `PORTAL_METHOD`, `PORTAL_USER_FIELD`, `PORTAL_PASS_FIELD`,
`PORTAL_EXTRA`, `PORTAL_PORTAL_URL`, `PORTAL_WAIT`, `PORTAL_BACKEND`,
`PORTAL_PRODUCT_TYPE`, `PORTAL_ACK_URL`, `PORTAL_LOGOUT_URL`.

Credential variables: `PORTAL_USER`/`PORTAL_PASS`, `PORTAL_USER2`/`PORTAL_PASS2`,
`PORTAL_USER3`/`PORTAL_PASS3`, `PORTAL_FALLBACK_USER`/`PORTAL_FALLBACK_PASS`
(aliases: `PORTAL_USERNAME`, `WIFI_USERNAME`, etc.).

---

## Auto-discovery behaviour

1. Ask `CHECK_URL`; HTTP `OK_CODE` (default 204) = already online.
2. Otherwise find the portal page from a `Location:` header **or** a JavaScript /
   meta-refresh redirect (`window.location="..."`) — many campus portals use JS.
3. Fetch that page and locate the `<form>` with a username + password field.
   - `portal.sh` uses Python stdlib; `portal.bat` uses .NET regex.
4. Submit the username, password **and every hidden field** (for example
   `magic`, `4Tredir`). Self-signed HTTPS portal certificates are tolerated.
5. Re-check until online.

If step 3 fails, the script opens the portal in a browser so you can log in
manually. With `BACKEND=cyberoam` it never opens a browser — it calls the
`login.xml` API directly. Set `LOGIN_URL` explicitly to skip discovery.

---

## Notes
- Nothing is injected into other scripts — these are fully standalone.
- Logs: `portal.sh` writes to `~/.local/state/portal.log`.
- Windows: cookies go to `%TEMP%\portal_cookies.txt`.
- Keep `credentials` out of git/shared folders; it is not encrypted.
