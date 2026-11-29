#!/bin/sh
# portal.sh — portable captive-portal login for Raspberry Pi OS, Ubuntu, Debian,
# Alpine, Arch, Fedora, macOS or any POSIX system. No URLs or passwords are
# embedded in this file. Everything comes from external config/credential files.
#
# Config search order (first readable wins):
#   $PORTAL_CONF, ./portal.conf, ~/.config/portal/portal.conf,
#   legacy ~/.config/captive-portal/portal.conf
# Credential search order:
#   $PORTAL_CRED, ./credentials, ~/.config/portal/credentials,
#   legacy ~/.config/captive-portal/credentials
#
# Config keys (all optional):
#   CHECK_URL, OK_CODE, LOGIN_URL, METHOD, USER_FIELD, PASS_FIELD, EXTRA,
#   PORTAL_URL, WAIT, MAX_TIME, BROWSER, COOKIE_JAR, LOG_FILE
# Credential keys: USER/PASS, USER2/PASS2, USER3/PASS3 ... plus
#   legacy FALLBACK_USER/FALLBACK_PASS.
#
# Usage:
#   portal.sh                 # detect, discover form, log in with first working account
#   portal.sh --verify        # exit 0 if online, 1 if captive
#   portal.sh --open          # just open the portal in a browser
#   portal.sh --init          # create template config + credentials next to this script
#   portal.sh --help
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

# ---- locate config ----------------------------------------------------------
CONF=""
for f in "${PORTAL_CONF:-}" "$SCRIPT_DIR/portal.conf" \
         "${HOME:-}/.config/portal/portal.conf" \
         "${HOME:-}/.config/captive-portal/portal.conf"; do
    if [ -n "$f" ] && [ -r "$f" ]; then CONF=$f; break; fi
done
[ -n "$CONF" ] && . "$CONF"

CHECK_URL=${PORTAL_CHECK_URL:-${CHECK_URL:-${CAPTIVE_CHECK_URL:-http://www.google.com/generate_204}}}
OK_CODE=${PORTAL_OK_CODE:-${OK_CODE:-${CAPTIVE_OK_CODE:-204}}}
LOGIN_URL=${PORTAL_LOGIN_URL:-${LOGIN_URL:-${CAPTIVE_LOGIN_URL:-}}}
METHOD=$(printf '%s' "${PORTAL_METHOD:-${METHOD:-${CAPTIVE_METHOD:-POST}}}" | tr '[:lower:]' '[:upper:]')
USER_FIELD=${PORTAL_USER_FIELD:-${USER_FIELD:-${CAPTIVE_USER_FIELD:-username}}}
PASS_FIELD=${PORTAL_PASS_FIELD:-${PASS_FIELD:-${CAPTIVE_PASS_FIELD:-password}}}
EXTRA=${PORTAL_EXTRA:-${EXTRA:-${CAPTIVE_EXTRA:-}}}
HIDDEN=
BACKEND=${PORTAL_BACKEND:-${BACKEND:-${CAPTIVE_BACKEND:-auto}}}
PRODUCT_TYPE=${PORTAL_PRODUCT_TYPE:-${PRODUCT_TYPE:-${CAPTIVE_PRODUCT_TYPE:-2}}}
ACK_URL=${PORTAL_ACK_URL:-${ACK_URL:-${CAPTIVE_ACK_URL:-}}}
LOGOUT_URL=${PORTAL_LOGOUT_URL:-${LOGOUT_URL:-${CAPTIVE_LOGOUT_URL:-}}}
PORTAL_URL=${PORTAL_PORTAL_URL:-${PORTAL_URL:-${CAPTIVE_PORTAL_URL:-}}}

# Cyberoam/Sophos portals expose login.xml instead of a normal HTML form.
if [ "$BACKEND" = auto ]; then
    case "$(printf '%s' "$LOGIN_URL" | tr '[:upper:]' '[:lower:]')" in
        *login.xml*|*cyberoam*) BACKEND=cyberoam ;;
    esac
fi
WAIT=${PORTAL_WAIT:-${WAIT:-18}}
MAX_TIME=${PORTAL_MAX_TIME:-${MAX_TIME:-8}}
BROWSER=${PORTAL_BROWSER:-${BROWSER:-}}
COOKIE_JAR=${PORTAL_COOKIE_JAR:-${COOKIE_JAR:-${HOME:-/tmp}/.cache/portal.cookies}}
LOG_FILE=${PORTAL_LOG_FILE:-${LOG_FILE:-${HOME:-/tmp}/.local/state/portal.log}}

# ---- locate credentials -----------------------------------------------------
CRED=""
for f in "${PORTAL_CRED:-}" "$SCRIPT_DIR/credentials" \
         "${HOME:-}/.config/portal/credentials" \
         "${HOME:-}/.config/captive-portal/credentials"; do
    if [ -n "$f" ] && [ -r "$f" ]; then CRED=$f; break; fi
done

getval() {
    [ -r "$2" ] || return 0
    sed -n "s/^$1=//p" "$2" 2>/dev/null | head -n 1 |
        sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'\$//"
}

log() {
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
    printf '%s  %s\n' "$(date '+%F %T')" "$*" >> "$LOG_FILE" 2>/dev/null
}

http_code() {
    # -k: campus portals commonly use a self-signed certificate.
    curl -k -sS -o /dev/null -w '%{http_code}' --max-time "$MAX_TIME" "$1" 2>/dev/null || echo 000
}

online() { [ "$(http_code "$CHECK_URL")" = "$OK_CODE" ]; }

epoch_ms() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import time; print(int(time.time()*1000))'
    else
        printf '%s000' "$(date +%s)"
    fi
}

# Cyberoam/Sophos AJAX API: mode=191 login, 192 keep-alive ack, 193 logout.
cyberoam_login() {
    u=$1
    p=$2
    [ -n "$u" ] && [ -n "$p" ] || return 1
    [ -n "$LOGIN_URL" ] || return 1
    log "cyberoam login attempt: $u"

    resp=$(curl -k -sS --max-time "$MAX_TIME" \
        --data-urlencode "mode=191" \
        --data-urlencode "username=$u" \
        --data-urlencode "password=$p" \
        --data-urlencode "a=$(epoch_ms)" \
        --data-urlencode "producttype=$PRODUCT_TYPE" \
        "$LOGIN_URL" 2>>"$LOG_FILE" || true)

    case "$resp" in
        *Invalid*|*invalid*|*max*limit*|*over*limit*)
            log "cyberoam rejected $(printf '%s' "$resp" | tr -d '\n' | cut -c1-120)"
            return 1 ;;
    esac

    if [ -n "$ACK_URL" ]; then
        curl -k -sS --max-time "$MAX_TIME" \
            --data-urlencode "mode=192" \
            --data-urlencode "username=$u" \
            "$ACK_URL" >/dev/null 2>>"$LOG_FILE" || true
    fi

    n=0
    while [ "$n" -lt "$WAIT" ]; do
        sleep 3
        if online; then
            log "success: $u"
            echo "Online — logged in as $u."
            return 0
        fi
        n=$((n + 3))
    done
    log "failed: $u"
    return 1
}

portal_from_redirect() {
    # Some portals redirect with JavaScript, not only a Location header.
    # No -L here: we need the redirect page body itself.
    body=$(curl -k -sS --max-time "$MAX_TIME" "$CHECK_URL" 2>/dev/null || true)
    for pat in 'window[.]location *= *"([^"]+)"' "window[.]location *= *'([^']+)'" \
               'window[.]location[.]href *= *"([^"]+)"' "window[.]location[.]href *= *'([^']+)'"; do
        u=$(printf '%s' "$body" | sed -E -n "s/.*$pat.*/\1/p" | head -n 1)
        if [ -n "$u" ]; then printf '%s\n' "$u"; return 0; fi
    done
    curl -k -sSI --max-time "$MAX_TIME" "$CHECK_URL" 2>/dev/null |
        tr -d '\r' | awk 'tolower($1)=="location:" {print $2}' | tail -n 1
}

open_browser() {
    if [ -z "$BROWSER" ]; then
        if command -v xdg-open >/dev/null 2>&1; then BROWSER=xdg-open
        elif command -v open >/dev/null 2>&1; then BROWSER=open
        fi
    fi
    [ -n "$BROWSER" ] || return 0
    nohup "$BROWSER" "$1" >/dev/null 2>&1 & disown 2>/dev/null || true
}

# Discover the form action and field names using Python stdlib only (no jq/pip).
# Prints shell-quoted KEY=VALUE lines. Safe to eval because shlex.quote is used.
discover_form() {
    command -v python3 >/dev/null 2>&1 || return 1
    python3 - "$1" 2>>"$LOG_FILE" <<'PY'
import sys, urllib.request, urllib.parse, shlex, ssl
from html.parser import HTMLParser

url = sys.argv[1]

class FormParser(HTMLParser):
    def __init__(self):
        HTMLParser.__init__(self)
        self.forms = []
        self.cur = None

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag.lower() == 'form':
            self.cur = {'action': a.get('action', ''),
                        'method': (a.get('method') or 'POST').upper(),
                        'fields': {}}
        elif self.cur is not None and tag.lower() == 'input':
            name = a.get('name')
            if name:
                self.cur['fields'][name] = ((a.get('type') or 'text').lower(), a.get('value', ''))

    def handle_endtag(self, tag):
        if tag.lower() == 'form' and self.cur is not None:
            self.forms.append(self.cur)
            self.cur = None

try:
    req = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0'})
    ctx = ssl._create_unverified_context()
    html = urllib.request.urlopen(req, timeout=8, context=ctx).read().decode('utf-8', 'ignore')
except Exception as exc:
    sys.stderr.write('form fetch failed: %s\n' % exc)
    sys.exit(1)

p = FormParser()
p.feed(html)
best = None
for form in p.forms:
    users = [n for n, (t, v) in form['fields'].items()
             if t in ('text', 'email', 'tel') or
             any(k in n.lower() for k in ('user', 'email', 'login', 'id'))]
    passes = [n for n, (t, v) in form['fields'].items()
              if t == 'password' or 'pass' in n.lower()]
    if users and passes:
        best = (form, users[0], passes[0])
        break
if best is None:
    sys.exit(1)

form, user_field, pass_field = best
action = urllib.parse.urljoin(url, form['action'])
hidden = [(n, v) for n, (t, v) in form['fields'].items() if t == 'hidden']
print('LOGIN_URL=' + shlex.quote(action))
print('METHOD=' + shlex.quote(form['method']))
print('USER_FIELD=' + shlex.quote(user_field))
print('PASS_FIELD=' + shlex.quote(pass_field))
print('HIDDEN=' + shlex.quote(urllib.parse.urlencode(hidden)))
PY
}

try_account() {
    u=$1
    p=$2
    [ -n "$u" ] && [ -n "$p" ] || return 1
    log "login attempt: $u"

    mkdir -p "$(dirname "$COOKIE_JAR")" 2>/dev/null
    : > "$COOKIE_JAR" 2>/dev/null || true

    set -- -sS -L --max-time "$MAX_TIME" -c "$COOKIE_JAR" -b "$COOKIE_JAR"
    [ "$METHOD" = "GET" ] && set -- "$@" -G
    set -- "$@" --data-urlencode "$USER_FIELD=$u" --data-urlencode "$PASS_FIELD=$p"
    [ -n "$HIDDEN" ] && set -- "$@" --data "$HIDDEN"
    [ -n "$EXTRA" ] && set -- "$@" --data "$EXTRA"
    set -- "$@" "$LOGIN_URL"
    curl "$@" >/dev/null 2>>"$LOG_FILE" || true

    n=0
    while [ "$n" -lt "$WAIT" ]; do
        sleep 3
        if online; then
            log "success: $u"
            echo "Online — logged in as $u."
            return 0
        fi
        n=$((n + 3))
    done
    log "failed: $u"
    return 1
}

init_templates() {
    CFG="$SCRIPT_DIR/portal.conf"
    CRD="$SCRIPT_DIR/credentials"
    [ -e "$CFG" ] || cat > "$CFG" <<'EOF'
# portal.sh configuration — fill in what your network needs.
CHECK_URL=http://www.google.com/generate_204
OK_CODE=204
# LOGIN_URL=http://10.0.0.1/login     # set this if auto-discovery fails
# METHOD=POST                         # POST or GET
# USER_FIELD=username
# PASS_FIELD=password
# EXTRA=button%3DLogin                # must be URL-encoded
# PORTAL_URL=http://10.0.0.1/         # fallback portal page
# BACKEND=auto                        # auto | form | cyberoam
# For Cyberoam/Sophos (login.xml), set:
# BACKEND=cyberoam
# LOGIN_URL=https://portal.example/login.xml
# ACK_URL=https://portal.example/live
# LOGOUT_URL=https://portal.example/logout.xml
# PRODUCT_TYPE=2
EOF
    [ -e "$CRD" ] || cat > "$CRD" <<'EOF'
# portal.sh credentials — chmod 600 recommended. Add more accounts with USER2/PASS2 etc.
USER=your_username
PASS=your_password
USER2=
PASS2=
EOF
    chmod 600 "$CRD" 2>/dev/null || true
    echo "Created: $CFG"
    echo "Created: $CRD"
    echo "Edit them, then run: $0"
}

case "${1:-}" in
    --init)
        init_templates
        exit 0
        ;;
    --verify)
        if online; then echo "Online (HTTP $(http_code "$CHECK_URL"))."; exit 0; fi
        echo "Captive portal detected (HTTP $(http_code "$CHECK_URL"))." >&2
        exit 1
        ;;
    --open)
        [ -n "$PORTAL_URL" ] || PORTAL_URL=$(portal_from_redirect || true)
        [ -n "$PORTAL_URL" ] || PORTAL_URL=http://neverssl.com/
        echo "Opening $PORTAL_URL"
        open_browser "$PORTAL_URL"
        exit 0
        ;;
    -h|--help)
        echo "Usage: $0 [--verify|--open|--init|--help]"
        echo "Config: ${CONF:-none found}   Credentials: ${CRED:-none found}"
        echo "Backend: $BACKEND   Login URL: ${LOGIN_URL:-auto-discover}"
        exit 0
        ;;
    "")
        ;;
    *)
        echo "Unknown option: $1 (try --help)" >&2
        exit 2
        ;;
esac

code=$(http_code "$CHECK_URL")
if [ "$code" = "$OK_CODE" ]; then
    echo "Already online (HTTP $code)."
    log "already online"
    exit 0
fi

echo "Captive portal detected (HTTP $code)."

[ -n "$PORTAL_URL" ] || PORTAL_URL=$(portal_from_redirect || true)
[ -n "$PORTAL_URL" ] || PORTAL_URL=http://neverssl.com/

if [ "$BACKEND" = cyberoam ]; then
    if [ -z "$LOGIN_URL" ]; then
        echo "BACKEND=cyberoam needs LOGIN_URL (e.g. .../login.xml) in config." >&2
        exit 2
    fi
    echo "Using Cyberoam/Sophos login API: $LOGIN_URL"
elif [ -z "$LOGIN_URL" ]; then
    cfg=$(discover_form "$PORTAL_URL") || cfg=""
    if [ -n "$cfg" ]; then
        eval "$cfg"
        log "discovered form: $LOGIN_URL ($USER_FIELD/$PASS_FIELD)"
    fi
fi

if [ "$BACKEND" != cyberoam ] && [ -z "$LOGIN_URL" ]; then
    echo "Could not discover a login form. Opening $PORTAL_URL in a browser."
    log "form discovery failed; opened browser"
    open_browser "$PORTAL_URL"
    exit 1
fi

# Global variables win; credentials file is only a fallback.
u1=${PORTAL_USER:-${PORTAL_USERNAME:-${WIFI_USERNAME:-$(getval USER "${CRED:-}")}}}
p1=${PORTAL_PASS:-${PORTAL_PASSWORD:-${WIFI_PASSWORD:-$(getval PASS "${CRED:-}")}}}
u2=${PORTAL_USER2:-${PORTAL_USERNAME2:-${WIFI_USERNAME2:-$(getval USER2 "${CRED:-}")}}}
p2=${PORTAL_PASS2:-${PORTAL_PASSWORD2:-${WIFI_PASSWORD2:-$(getval PASS2 "${CRED:-}")}}}
u3=${PORTAL_USER3:-${PORTAL_USERNAME3:-${WIFI_USERNAME3:-$(getval USER3 "${CRED:-}")}}}
p3=${PORTAL_PASS3:-${PORTAL_PASSWORD3:-${WIFI_PASSWORD3:-$(getval PASS3 "${CRED:-}")}}}
uf=${PORTAL_FALLBACK_USER:-$(getval FALLBACK_USER "${CRED:-}")}
pf=${PORTAL_FALLBACK_PASS:-$(getval FALLBACK_PASS "${CRED:-}")}

if [ -z "$u1$p1$u2$p2$u3$p3$uf$pf" ]; then
    echo "No credentials found. Set global variables, e.g.:" >&2
    echo "  export PORTAL_USER='your_id' PORTAL_PASS='your_pass'" >&2
    echo "or run: $0 --init" >&2
    exit 2
fi

if [ "$BACKEND" = cyberoam ]; then
    TRY_FN=cyberoam_login
else
    TRY_FN=try_account
fi

if "$TRY_FN" "$u1" "$p1"; then exit 0; fi
if "$TRY_FN" "$u2" "$p2"; then exit 0; fi
if "$TRY_FN" "$u3" "$p3"; then exit 0; fi
if "$TRY_FN" "$uf" "$pf"; then exit 0; fi

msg="All portal accounts failed. Check LOGIN_URL, field names and credentials."
echo "$msg" >&2
log "$msg"
exit 1
