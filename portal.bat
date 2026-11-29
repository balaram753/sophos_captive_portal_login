@echo off
setlocal EnableExtensions
set "BAT=%~f0"
set "PS=%TEMP%\portal_%RANDOM%.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$b=Get-Content -LiteralPath '%BAT%'; $m='BEGIN'+'_PS'; $i=($b | Select-String -SimpleMatch $m | Select-Object -First 1).LineNumber; if(-not $i){exit 1}; $b[$i..($b.Count-1)] | Set-Content -LiteralPath '%PS%' -Encoding UTF8"
powershell -NoProfile -ExecutionPolicy Bypass -File "%PS%" "%~dp0" %*
set "RC=%ERRORLEVEL%"
del "%PS%" >nul 2>&1
endlocal & exit /b %RC%
REM BEGIN_PS
# portal.bat — portable captive-portal login for Windows (7+ with PowerShell).
# Self-contained: the PowerShell code below is extracted from this .bat at runtime.
# No URLs or passwords are embedded. Credentials come from GLOBAL ENVIRONMENT
# VARIABLES first, then from external files next to this .bat.
#
# Global variables (set once with setx, then reopen CMD):
#   PORTAL_USER / PORTAL_PASS
#   aliases: PORTAL_USERNAME / PORTAL_PASSWORD, WIFI_USERNAME / WIFI_PASSWORD
#   extra accounts: PORTAL_USER2 / PORTAL_PASS2, PORTAL_USER3 / PORTAL_PASS3
#
# Usage: portal.bat            detect + log in
#        portal.bat --verify   exit 0 if online, 1 if captive
#        portal.bat --open     open portal in default browser
#        portal.bat --init     create template config + credentials here
#        portal.bat --help

$ErrorActionPreference = 'SilentlyContinue'
[System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }

$Base = $args[0]
$Opts = @()
if ($args.Count -gt 1) { $Opts = @($args[1..($args.Count - 1)]) }

$verifyOnly = $Opts -contains '--verify'
$openOnly   = $Opts -contains '--open'
$initOnly   = $Opts -contains '--init'
$helpOnly   = ($Opts -contains '--help') -or ($Opts -contains '-h')

function Load-KV([string[]]$paths) {
    $map = @{}
    foreach ($p in $paths) {
        if ([string]::IsNullOrEmpty($p)) { continue }
        if (Test-Path -LiteralPath $p) {
            foreach ($line in (Get-Content -LiteralPath $p)) {
                if ($line -match '^\s*([A-Za-z0-9_]+)\s*=\s*(.*)$' -and $line -notmatch '^\s*#') {
                    $val = $matches[2].Trim()
                    if ($val.Length -ge 2 -and (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'")))) {
                        $val = $val.Substring(1, $val.Length - 2)
                    }
                    $map[$matches[1]] = $val
                }
            }
            break
        }
    }
    return $map
}

$confPaths = @()
if ($env:PORTAL_CONF) { $confPaths += $env:PORTAL_CONF }
$confPaths += @(
    (Join-Path $Base 'portal.conf'),
    (Join-Path $env:USERPROFILE '.config\portal\portal.conf'),
    (Join-Path $env:USERPROFILE '.config\captive-portal\portal.conf')
)
$cfg = Load-KV $confPaths

$credPaths = @()
if ($env:PORTAL_CRED) { $credPaths += $env:PORTAL_CRED }
$credPaths += @(
    (Join-Path $Base 'credentials'),
    (Join-Path $env:USERPROFILE '.config\portal\credentials'),
    (Join-Path $env:USERPROFILE '.config\captive-portal\credentials')
)
$cred = Load-KV $credPaths

function EnvVal([string]$name) {
    if (Test-Path "env:$name") {
        $v = [string](Get-Item "env:$name").Value
        if (-not [string]::IsNullOrWhiteSpace($v)) { return $v }
    }
    return ''
}

function GetOpt([string]$key, [string]$default) {
    $v = EnvVal ('PORTAL_' + $key)
    if ($v) { return $v }
    if ($cfg.ContainsKey($key)) { return [string]$cfg[$key] }
    return $default
}

function GetCred([string]$key, [string[]]$envNames) {
    foreach ($n in $envNames) {
        $v = EnvVal $n
        if ($v) { return $v }
    }
    if ($cred.ContainsKey($key)) { return [string]$cred[$key] }
    return ''
}

$checkUrl  = GetOpt 'CHECK_URL'  'http://www.google.com/generate_204'
$okCode    = GetOpt 'OK_CODE'    '204'
$loginUrl  = GetOpt 'LOGIN_URL'  ''
$method    = (GetOpt 'METHOD' 'POST').ToUpper()
$userField = GetOpt 'USER_FIELD' 'username'
$passField = GetOpt 'PASS_FIELD' 'password'
$extra     = GetOpt 'EXTRA' ''
$portalUrl = GetOpt 'PORTAL_URL' ''
$wait      = [int](GetOpt 'WAIT' '18')
$backend   = (GetOpt 'BACKEND' 'auto').ToLower()
$productType = GetOpt 'PRODUCT_TYPE' '2'
$ackUrl    = GetOpt 'ACK_URL' ''
$logoutUrl = GetOpt 'LOGOUT_URL' ''

# Cyberoam/Sophos portals expose login.xml instead of a normal HTML form.
if ($backend -eq 'auto' -and $loginUrl -match 'login\.xml|cyberoam') { $backend = 'cyberoam' }

$curlCmd = Get-Command curl.exe -ErrorAction SilentlyContinue
$curl = $null
if ($curlCmd) { $curl = $curlCmd.Source }

function Get-Code([string]$url) {
    if ($curl) {
        # -k: campus portals commonly use a self-signed certificate.
        $v = & $curl -k -sS -o NUL -w '%{http_code}' --max-time 8 $url 2>$null
        return [string]$v
    }
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 8
        return [string][int]$r.StatusCode
    } catch {
        if ($_.Exception.Response) { return [string][int]$_.Exception.Response.StatusCode }
        return '000'
    }
}

function Test-Online { return ((Get-Code $checkUrl) -eq $okCode) }

function Get-Body([string]$url) {
    if ($curl) {
        return (& $curl -k -sSL --max-time 10 $url 2>$null | Out-String)
    }
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 10
        return [string]$r.Content
    } catch {
        return ''
    }
}

function Extract-Redirect([string]$html, [string]$baseUrl) {
    $patterns = @(
        'window\s*\.\s*location\s*=\s*["'']([^"'']+)["'']',
        'window\s*\.\s*location\s*\.\s*href\s*=\s*["'']([^"'']+)["'']',
        'window\s*\.\s*location\s*\.replace\s*\(\s*["'']([^"'']+)["'']',
        '<meta[^>]+http-equiv\s*=\s*["'']?refresh["'']?[^>]+content\s*=\s*["'']?[^"'']*url\s*=\s*([^"'';> ]+)'
    )
    foreach ($p in $patterns) {
        $m = [regex]::Match($html, $p, 'IgnoreCase')
        if ($m.Success) {
            $u = $m.Groups[1].Value.Trim()
            if ($u -and $u -notmatch '^https?://') {
                try { $u = (New-Object Uri((New-Object Uri($baseUrl)), $u)).AbsoluteUri } catch {}
            }
            if ($u) { return $u }
        }
    }
    return ''
}

function Discover-Portal {
    # Your campus portal redirects with JavaScript, not only a Location header.
    $body = Get-Body $checkUrl
    $u = Extract-Redirect $body $checkUrl
    if ($u) { return $u }

    if ($curl) {
        $h = & $curl -k -sSIL --max-time 8 $checkUrl 2>$null
        $loc = $h | Where-Object { $_ -match '^\s*Location:\s*(.+)$' } | Select-Object -Last 1
        if ($loc) {
            $v = $matches[1].Trim()
            if ($v -notmatch '^https?://') {
                try { $v = (New-Object Uri((New-Object Uri($checkUrl)), $v)).AbsoluteUri } catch {}
            }
            return $v
        }
    }
    return ''
}

function Discover-Form([string]$url) {
    $html = Get-Body $url
    if (-not $html) { return $null }

    foreach ($fm in [regex]::Matches($html, '<form\b[^>]*>', 'IgnoreCase')) {
        $tag = $fm.Value
        $am = [regex]::Match($tag, "action\s*=\s*[""']?([^""' >]+)", 'IgnoreCase')
        $mm = [regex]::Match($tag, "method\s*=\s*[""']?([A-Za-z]+)", 'IgnoreCase')
        $start = $fm.Index + $fm.Length
        $endIdx = $html.IndexOf('</form>', $start)
        if ($endIdx -lt 0) { $endIdx = $html.Length }
        $body = $html.Substring($start, $endIdx - $start)

        $uField = ''; $pField = ''
        $hidden = @{}
        foreach ($im in [regex]::Matches($body, '<input\b[^>]*>', 'IgnoreCase')) {
            $nm = [regex]::Match($im.Value, "name\s*=\s*[""']?([^""' >]+)", 'IgnoreCase')
            $tp = [regex]::Match($im.Value, "type\s*=\s*[""']?([A-Za-z]+)", 'IgnoreCase')
            $vm = [regex]::Match($im.Value, "value\s*=\s*[""']?([^""']*)", 'IgnoreCase')
            if (-not $nm.Success) { continue }
            $n = $nm.Groups[1].Value
            $ty = if ($tp.Success) { $tp.Groups[1].Value.ToLower() } else { 'text' }

            # Hidden fields are essential: VITAP needs magic + 4Tredir.
            if ($ty -eq 'hidden') {
                $hidden[$n] = if ($vm.Success) { $vm.Groups[1].Value } else { '' }
                continue
            }
            if ($ty -eq 'password' -and -not $pField) { $pField = $n }
            elseif (($ty -in @('text','email','tel')) -and -not $uField) { $uField = $n }
        }

        if ($uField -and $pField) {
            $action = if ($am.Success) { $am.Groups[1].Value } else { $url }
            if ($action -notmatch '^https?://') {
                try { $action = (New-Object Uri((New-Object Uri($url)), $action)).AbsoluteUri } catch {}
            }
            $meth = if ($mm.Success) { $mm.Groups[1].Value.ToUpper() } else { 'POST' }
            return @{ url = $action; method = $meth; user = $uField; pass = $pField; hidden = $hidden }
        }
    }
    return $null
}

function Try-Login([string]$user, [string]$pass, [hashtable]$hidden) {
    if ([string]::IsNullOrWhiteSpace($user) -or [string]::IsNullOrWhiteSpace($pass)) { return $false }
    if ([string]::IsNullOrWhiteSpace($loginUrl)) { return $false }

    $jar = Join-Path $env:TEMP 'portal_cookies.txt'
    try {
        if ($curl) {
            $a = @('-k','-sS','-L','--max-time','15','-c',$jar,'-b',$jar)
            if ($method -eq 'GET') { $a += '-G' }
            $a += @('--data-urlencode', "$userField=$user", '--data-urlencode', "$passField=$pass")
            if ($hidden -and $hidden.Count -gt 0) {
                foreach ($k in $hidden.Keys) {
                    $a += @('--data-urlencode', "$k=$($hidden[$k])")
                }
            }
            if ($extra) { $a += @('--data', $extra) }
            $a += $loginUrl
            & $curl @a | Out-Null
        } else {
            $body = @{ $userField = $user; $passField = $pass }
            if ($hidden -and $hidden.Count -gt 0) {
                foreach ($k in $hidden.Keys) { $body[$k] = $hidden[$k] }
            }
            if ($method -eq 'GET') {
                Invoke-WebRequest -UseBasicParsing -Uri $loginUrl -Method GET -Body $body -TimeoutSec 15 | Out-Null
            } else {
                Invoke-WebRequest -UseBasicParsing -Uri $loginUrl -Method POST -Body $body -TimeoutSec 15 | Out-Null
            }
        }
    } catch { return $false }

    $n = 0
    while ($n -lt $wait) {
        Start-Sleep -Seconds 3
        if (Test-Online) { return $true }
        $n += 3
    }
    return $false
}

function Try-Cyberoam([string]$user, [string]$pass) {
    if ([string]::IsNullOrWhiteSpace($user) -or [string]::IsNullOrWhiteSpace($pass)) { return $false }
    if ([string]::IsNullOrWhiteSpace($loginUrl)) { return $false }

    $epoch = [int64]([datetime]::UtcNow - [datetime]'1970-01-01').TotalMilliseconds
    $resp = ''
    try {
        if ($curl) {
            $a = @('-k','-sS','--max-time','15',
                   '--data-urlencode','mode=191',
                   '--data-urlencode',"username=$user",
                   '--data-urlencode',"password=$pass",
                   '--data-urlencode',"a=$epoch",
                   '--data-urlencode',"producttype=$productType",
                   $loginUrl)
            $resp = (& $curl @a 2>$null | Out-String)
        } else {
            $body = @{ mode = '191'; username = $user; password = $pass; a = $epoch; producttype = $productType }
            $r = Invoke-WebRequest -UseBasicParsing -Uri $loginUrl -Method POST -Body $body -TimeoutSec 15
            $resp = [string]$r.Content
        }
    } catch { return $false }

    if ($resp -match 'Invalid|max\s*limit|over\s*limit') { return $false }

    # mode=192 keeps the Cyberoam session alive after login.
    if (-not [string]::IsNullOrWhiteSpace($ackUrl)) {
        try {
            if ($curl) {
                & $curl -k -sS --max-time 15 --data-urlencode 'mode=192' --data-urlencode "username=$user" $ackUrl | Out-Null
            } else {
                Invoke-WebRequest -UseBasicParsing -Uri $ackUrl -Method POST -Body @{ mode = '192'; username = $user } -TimeoutSec 15 | Out-Null
            }
        } catch {}
    }

    $n = 0
    while ($n -lt $wait) {
        Start-Sleep -Seconds 3
        if (Test-Online) { return $true }
        $n += 3
    }
    return $false
}

if ($helpOnly) {
    Write-Host "Usage: portal.bat [--verify|--open|--init|--help]"
    Write-Host "Config:  $($confPaths | Where-Object { Test-Path $_ } | Select-Object -First 1)"
    Write-Host "Creds:   $($credPaths | Where-Object { Test-Path $_ } | Select-Object -First 1)"
    Write-Host "Global variables (override files): PORTAL_USER / PORTAL_PASS"
    Write-Host "Aliases: PORTAL_USERNAME / PORTAL_PASSWORD, WIFI_USERNAME / WIFI_PASSWORD"
    Write-Host "More:    PORTAL_USER2 / PORTAL_PASS2, PORTAL_USER3 / PORTAL_PASS3"
    Write-Host "Backend: PORTAL_BACKEND=auto|form|cyberoam, PORTAL_LOGIN_URL, PORTAL_ACK_URL"
    Write-Host "Set once: setx PORTAL_USER ""your_id""  then  setx PORTAL_PASS ""your_pass"""
    exit 0
}

if ($initOnly) {
    $cfgPath = Join-Path $Base 'portal.conf'
    $crdPath = Join-Path $Base 'credentials'
    if (-not (Test-Path -LiteralPath $cfgPath)) {
        @(
            '# portal.bat configuration',
            'CHECK_URL=http://www.google.com/generate_204',
            'OK_CODE=204',
            '# LOGIN_URL=http://10.0.0.1/login',
            '# METHOD=POST',
            '# USER_FIELD=username',
            '# PASS_FIELD=password',
            '# EXTRA=button%3DLogin',
            '# PORTAL_URL=http://10.0.0.1/',
            '# BACKEND=auto',
            '# For Cyberoam/Sophos (login.xml):',
            '# BACKEND=cyberoam',
            '# LOGIN_URL=https://portal.example/login.xml',
            '# ACK_URL=https://portal.example/live',
            '# LOGOUT_URL=https://portal.example/logout.xml',
            '# PRODUCT_TYPE=2'
        ) | Set-Content -LiteralPath $cfgPath
    }
    if (-not (Test-Path -LiteralPath $crdPath)) {
        @(
            '# Global variables override this file: PORTAL_USER / PORTAL_PASS',
            '# Add USER2/PASS2, USER3/PASS3 for more accounts',
            'USER=your_username',
            'PASS=your_password'
        ) | Set-Content -LiteralPath $crdPath
        try {
            $acl = Get-Acl -LiteralPath $crdPath
            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule("$env:USERNAME", 'FullControl', 'Allow')
            $acl.SetAccessRule($rule); Set-Acl -LiteralPath $crdPath -AclObject $acl
        } catch {}
    }
    Write-Host "Created: $cfgPath"
    Write-Host "Created: $crdPath"
    Write-Host "Preferred: setx PORTAL_USER ""your_id""  /  setx PORTAL_PASS ""your_pass"""
    exit 0
}

if (Test-Online) { Write-Host "Already online."; exit 0 }

if ($verifyOnly) { Write-Host "Captive portal detected."; exit 1 }

if (-not $portalUrl) { $portalUrl = Discover-Portal }
if (-not $portalUrl) { $portalUrl = 'http://neverssl.com/' }

if ($openOnly) {
    Write-Host "Opening $portalUrl"
    Start-Process $portalUrl
    exit 0
}

$hiddenFields = @{}
if ($backend -eq 'cyberoam') {
    if ([string]::IsNullOrWhiteSpace($loginUrl)) {
        Write-Host "BACKEND=cyberoam needs LOGIN_URL (e.g. .../login.xml) in config."
        exit 2
    }
    Write-Host "Using Cyberoam/Sophos login API: $loginUrl"
} elseif (-not $loginUrl) {
    $form = Discover-Form $portalUrl
    if ($form) {
        $loginUrl  = $form.url
        $method    = $form.method
        $userField = $form.user
        $passField = $form.pass
        $hiddenFields = $form.hidden
        Write-Host "Discovered form: $loginUrl"
        if ($hiddenFields -and $hiddenFields.Count -gt 0) {
            Write-Host "Submitting hidden fields: $($hiddenFields.Keys -join ', ')"
        }
    }
}

if ($backend -ne 'cyberoam' -and [string]::IsNullOrWhiteSpace($loginUrl)) {
    Write-Host "Could not discover form. Opening $portalUrl in your browser."
    Start-Process $portalUrl
    exit 1
}

$accounts = @()
$accounts += ,@((GetCred 'USER'  @('PORTAL_USER','PORTAL_USERNAME','WIFI_USERNAME')), (GetCred 'PASS'  @('PORTAL_PASS','PORTAL_PASSWORD','WIFI_PASSWORD')))
$accounts += ,@((GetCred 'USER2' @('PORTAL_USER2','PORTAL_USERNAME2','WIFI_USERNAME2')), (GetCred 'PASS2' @('PORTAL_PASS2','PORTAL_PASSWORD2','WIFI_PASSWORD2')))
$accounts += ,@((GetCred 'USER3' @('PORTAL_USER3','PORTAL_USERNAME3','WIFI_USERNAME3')), (GetCred 'PASS3' @('PORTAL_PASS3','PORTAL_PASSWORD3','WIFI_PASSWORD3')))
$accounts += ,@((GetCred 'FALLBACK_USER' @('PORTAL_FALLBACK_USER')), (GetCred 'FALLBACK_PASS' @('PORTAL_FALLBACK_PASS')))

if ($backend -eq 'cyberoam') { $loginFn = 'Try-Cyberoam' } else { $loginFn = 'Try-Login' }

$usedAny = $false
foreach ($acct in $accounts) {
    $user = [string]$acct[0]
    $pass = [string]$acct[1]
    if ([string]::IsNullOrWhiteSpace($user) -or [string]::IsNullOrWhiteSpace($pass)) { continue }
    $usedAny = $true
    if (& $loginFn $user $pass $hiddenFields) {
        Write-Host "Online - logged in as $user."
        exit 0
    }
}

if (-not $usedAny) {
    Write-Host "No credentials found. Set them globally, then reopen CMD:"
    Write-Host "  setx PORTAL_USER ""your_id"""
    Write-Host "  setx PORTAL_PASS ""your_pass"""
    exit 2
}
Write-Host "All portal accounts failed. Check LOGIN_URL, field names and credentials."
exit 1
