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
# No URLs or passwords are embedded. Config/credentials are external files next
# to this .bat (or in %USERPROFILE%\.config\portal\, plus legacy captive-portal dir).
#
# Usage: portal.bat            detect + log in
#        portal.bat --verify   exit 0 if online, 1 if captive
#        portal.bat --open     open portal in default browser
#        portal.bat --init     create template config + credentials here
#        portal.bat --help

$ErrorActionPreference = 'SilentlyContinue'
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

function GetOpt([string]$key, [string]$default) {
    $ek = 'PORTAL_' + $key
    if (Test-Path "env:$ek") { return [string](Get-Item "env:$ek").Value }
    if ($cfg.ContainsKey($key)) { return [string]$cfg[$key] }
    return $default
}
function GetCred([string]$key) {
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

$curlCmd = Get-Command curl.exe -ErrorAction SilentlyContinue
$curl = $null
if ($curlCmd) { $curl = $curlCmd.Source }

function Get-Code([string]$url) {
    if ($curl) {
        $v = & $curl -sS -o NUL -w '%{http_code}' --max-time 8 $url 2>$null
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

function Discover-Portal {
    if ($curl) {
        $h = & $curl -sSI --max-time 8 $checkUrl 2>$null
        $loc = $h | Where-Object { $_ -match '^\s*Location:\s*(.+)$' } | Select-Object -Last 1
        if ($loc) { return $matches[1].Trim() }
    }
    return ''
}

function Discover-Form([string]$url) {
    try {
        $html = (Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 8).Content
    } catch { return $null }

    foreach ($fm in [regex]::Matches($html, '<form\b[^>]*>', 'IgnoreCase')) {
        $tag = $fm.Value
        $am = [regex]::Match($tag, "action\s*=\s*[""']?([^""' >]+)", 'IgnoreCase')
        $mm = [regex]::Match($tag, "method\s*=\s*[""']?([A-Za-z]+)", 'IgnoreCase')
        $start = $fm.Index + $fm.Length
        $endIdx = $html.IndexOf('</form>', $start)
        if ($endIdx -lt 0) { $endIdx = $html.Length }
        $body = $html.Substring($start, $endIdx - $start)

        $uField = ''; $pField = ''
        foreach ($im in [regex]::Matches($body, '<input\b[^>]*>', 'IgnoreCase')) {
            $nm = [regex]::Match($im.Value, "name\s*=\s*[""']?([^""' >]+)", 'IgnoreCase')
            $tp = [regex]::Match($im.Value, "type\s*=\s*[""']?([A-Za-z]+)", 'IgnoreCase')
            if (-not $nm.Success) { continue }
            $n = $nm.Groups[1].Value
            $ty = if ($tp.Success) { $tp.Groups[1].Value.ToLower() } else { 'text' }
            if ($ty -eq 'password' -and -not $pField) { $pField = $n }
            elseif (($ty -in @('text','email','tel')) -and -not $uField) { $uField = $n }
        }
        if ($uField -and $pField) {
            $action = if ($am.Success) { $am.Groups[1].Value } else { $url }
            if ($action -notmatch '^https?://') {
                $baseUri = New-Object Uri($url)
                $action = (New-Object Uri($baseUri, $action)).AbsoluteUri
            }
            $meth = if ($mm.Success) { $mm.Groups[1].Value.ToUpper() } else { 'POST' }
            return @{ url = $action; method = $meth; user = $uField; pass = $pField }
        }
    }
    return $null
}

function Try-Login([string]$user, [string]$pass) {
    if ([string]::IsNullOrEmpty($user) -or [string]::IsNullOrEmpty($pass)) { return $false }
    $jar = Join-Path $env:TEMP 'portal_cookies.txt'
    try {
        if ($curl) {
            $a = @('-sS','-L','--max-time','15','-c',$jar,'-b',$jar)
            if ($method -eq 'GET') { $a += '-G' }
            $a += @('--data-urlencode', "$userField=$user", '--data-urlencode', "$passField=$pass")
            if ($extra) { $a += @('--data', $extra) }
            $a += $loginUrl
            & $curl @a | Out-Null
        } else {
            $body = @{ $userField = $user; $passField = $pass }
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

if ($helpOnly) {
    Write-Host "Usage: portal.bat [--verify|--open|--init|--help]"
    Write-Host "Config:  $($confPaths | Where-Object { Test-Path $_ } | Select-Object -First 1)"
    Write-Host "Creds:   $($credPaths | Where-Object { Test-Path $_ } | Select-Object -First 1)"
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
            '# PORTAL_URL=http://10.0.0.1/'
        ) | Set-Content -LiteralPath $cfgPath
    }
    if (-not (Test-Path -LiteralPath $crdPath)) {
        @(
            '# portal credentials — add USER2/PASS2, USER3/PASS3 for more accounts',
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

if (-not $loginUrl) {
    $form = Discover-Form $portalUrl
    if ($form) {
        $loginUrl  = $form.url
        $method    = $form.method
        $userField = $form.user
        $passField = $form.pass
        Write-Host "Discovered form: $loginUrl"
    }
}

if (-not $loginUrl) {
    Write-Host "Could not discover form. Opening $portalUrl in your browser."
    Start-Process $portalUrl
    exit 1
}

$pairs = @(
    @((GetCred 'USER'), (GetCred 'PASS')),
    @((GetCred 'USER2'), (GetCred 'PASS2')),
    @((GetCred 'USER3'), (GetCred 'PASS3')),
    @((GetCred 'FALLBACK_USER'), (GetCred 'FALLBACK_PASS'))
)
foreach ($pair in $pairs) {
    if (Try-Login $pair[0] $pair[1]) {
        Write-Host "Online - logged in as $($pair[0])."
        exit 0
    }
}
Write-Host "All portal accounts failed. Check LOGIN_URL, field names and credentials."
exit 1
