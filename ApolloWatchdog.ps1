<#
  ApolloWatchdog.ps1  (watchdog tested Dec 26; web page untested)
  Ends the running Apollo app when no Moonlight client has been connected
  for GraceMinutes, so Apollo's virtual display goes away and the physical
  monitors come back.

  Signals (from Apollo's web API, checked against Apollo source, master May 2026 / v0.4.x):
    GET  /api/apps          -> "current_app" = UUID of running app ("" when none)
    GET  /api/clients/list  -> named_certs[].connected = true while a client has a live stream
    POST /api/apps/close    -> ends the running app
  Auth: POST /api/login {username,password} sets an "auth" cookie (web UI login).

  First run:  .\ApolloWatchdog.ps1 -SetupCredential   (saves your Apollo web UI login, encrypted to your Windows user)
  Test:       .\ApolloWatchdog.ps1 -DryRun            (logs what it would do, closes nothing)
  Normal:     .\ApolloWatchdog.ps1
  Web page:   http://localhost:8095/  (status, log, grace minutes, dry run, pause, close now)
  Settings changed on the page are saved to settings.json next to the log.
#>
param(
  [switch]$DryRun,
  [switch]$SetupCredential
)

# ---------------- Config ----------------
$ApolloUrl     = 'https://localhost:47990'   # Apollo web UI address (default port 47990)
$PollSeconds   = 15                          # how often to check
$WebPrefix     = 'http://localhost:8095/'    # watchdog web page; localhost only (see README for LAN)
$DataDir       = Join-Path $env:LOCALAPPDATA 'ApolloWatchdog'
$CredFile      = Join-Path $DataDir 'apollo-cred.xml'   # DPAPI-encrypted, readable only by this Windows user
$LogFile       = Join-Path $DataDir 'watchdog.log'
$SettingsFile  = Join-Path $DataDir 'settings.json'     # grace minutes, dry run, paused (edited from the web page)
$LogMaxBytes   = 1MB
# Defaults used until the web page saves settings.json:
$Settings      = @{ GraceMinutes = 3; DryRun = $false; Paused = $false }
# ----------------------------------------

New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

function Write-Log([string]$msg) {
  if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt $LogMaxBytes) {
    Move-Item $LogFile "$LogFile.old" -Force
  }
  $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
  Add-Content -Path $LogFile -Value $line
  Write-Host $line
}

if ($SetupCredential) {
  Get-Credential -Message 'Apollo web UI username and password' | Export-Clixml -Path $CredFile
  Write-Host "Saved to $CredFile"
  return
}
if (-not (Test-Path $CredFile)) { throw "No saved login. Run: .\ApolloWatchdog.ps1 -SetupCredential" }
$Cred = Import-Clixml -Path $CredFile

# Apollo uses a self-signed certificate. Accept it for loopback addresses only.
$IsPS7 = $PSVersionTable.PSVersion.Major -ge 6
if (-not $IsPS7) {
  if (-not ('ApolloLoopbackCert' -as [type])) {
    Add-Type @'
using System.Net;
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;
public static class ApolloLoopbackCert {
  public static bool Check(object sender, X509Certificate cert, X509Chain chain, SslPolicyErrors errors) {
    if (errors == SslPolicyErrors.None) return true;
    var req = sender as HttpWebRequest;
    return req != null && req.RequestUri.IsLoopback;
  }
  public static void Install() {
    ServicePointManager.ServerCertificateValidationCallback = Check;
  }
}
'@
  }
  [ApolloLoopbackCert]::Install()
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}

$script:Session = $null

function Invoke-Apollo([string]$Method, [string]$Path, $Body = $null) {
  $p = @{ Uri = "$ApolloUrl$Path"; Method = $Method; WebSession = $script:Session; UseBasicParsing = $true; TimeoutSec = 5 }
  if ($IsPS7) { $p.SkipCertificateCheck = $true }   # only ever pointed at localhost
  if ($null -ne $Body) { $p.ContentType = 'application/json'; $p.Body = ($Body | ConvertTo-Json -Compress) }
  Invoke-RestMethod @p
}

function Connect-Apollo {
  $script:Session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
  $body = @{ username = $Cred.UserName; password = $Cred.GetNetworkCredential().Password }
  Invoke-Apollo POST '/api/login' $body | Out-Null
}

function Get-ApolloState {
  # Returns @{ App = <uuid or ''>; AppName; Connected = <bool> }. Re-logs in once on 401.
  for ($try = 0; $try -lt 2; $try++) {
    try {
      if (-not $script:Session) { Connect-Apollo }
      $apps    = Invoke-Apollo GET '/api/apps'
      $clients = Invoke-Apollo GET '/api/clients/list'
      $connected = @($clients.named_certs | Where-Object { $_.connected -eq $true }).Count -gt 0
      $app = [string]$apps.current_app
      $name = ''
      if ($app) { $name = [string](@($apps.apps | Where-Object { $_.uuid -eq $app }) | Select-Object -First 1).name }
      return @{ App = $app; AppName = $name; Connected = $connected }
    } catch {
      $code = $null
      if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
      if ($code -eq 401 -and $try -eq 0) { $script:Session = $null; continue }
      throw
    }
  }
}

# ---------------- Settings ----------------
if (Test-Path $SettingsFile) {
  try {
    $saved = Get-Content $SettingsFile -Raw | ConvertFrom-Json
    foreach ($k in @('GraceMinutes','DryRun','Paused')) { if ($null -ne $saved.$k) { $Settings[$k] = $saved.$k } }
  } catch { Write-Log "settings.json unreadable, using defaults: $($_.Exception.Message)" }
}
if ($DryRun) { $Settings.DryRun = $true }   # -DryRun switch forces dry run for this run
function Save-Settings { $Settings | ConvertTo-Json | Set-Content -Path $SettingsFile -Encoding UTF8 }

# ---------------- Watchdog check ----------------
$State = @{ Reachable = $false; Error = 'Not checked yet'; App = ''; AppName = ''; Connected = $false; NoClientSince = $null; LastCheck = $null }
$lastErr = ''

function Invoke-Check {
  try {
    $s = Get-ApolloState
    $script:lastErr = ''
    $State.Reachable = $true; $State.Error = ''; $State.App = $s.App; $State.AppName = $s.AppName; $State.Connected = $s.Connected
    if ($Settings.Paused -or -not $s.App -or $s.Connected) {
      if ($State.NoClientSince -and -not $Settings.Paused) { Write-Log 'Client back (or app ended). Timer reset.' }
      $State.NoClientSince = $null
    } elseif (-not $State.NoClientSince) {
      $State.NoClientSince = Get-Date
      Write-Log "App $($s.AppName) ($($s.App)) running with no client connected. Starting $($Settings.GraceMinutes) min grace."
    } elseif (((Get-Date) - $State.NoClientSince).TotalMinutes -ge $Settings.GraceMinutes) {
      if ($Settings.DryRun) {
        Write-Log "DRY RUN: would close app $($s.AppName) now."
      } else {
        Write-Log "No client for $($Settings.GraceMinutes) min. Closing app $($s.AppName)."
        Invoke-Apollo POST '/api/apps/close' @{} | Out-Null
        Write-Log 'Close sent.'
      }
      $State.NoClientSince = $null
    }
  } catch {
    $msg = $_.Exception.Message
    if ($msg -ne $script:lastErr) { Write-Log "Can't reach Apollo: $msg" }   # log each new error once
    $script:lastErr = $msg
    $script:Session = $null
    $State.Reachable = $false; $State.Error = $msg; $State.App = ''; $State.AppName = ''; $State.Connected = $false
    $State.NoClientSince = $null
  }
  $State.LastCheck = Get-Date
}

# ---------------- Web page ----------------
function HtmlEnc([string]$t) { [System.Net.WebUtility]::HtmlEncode($t) }

function Get-PageHtml {
  $yn = { param($b) if ($b) { 'yes' } else { 'no' } }
  if (-not $State.Reachable) { $apollo = 'NOT reachable: ' + (HtmlEnc $State.Error) } else { $apollo = 'reachable' }
  if ($State.App) { $app = HtmlEnc ("$($State.AppName) ($($State.App))") } else { $app = 'none' }
  if ($Settings.Paused) { $countdown = 'paused' }
  elseif ($State.NoClientSince) {
    $left = [math]::Max(0, [int]($Settings.GraceMinutes * 60 - ((Get-Date) - $State.NoClientSince).TotalSeconds))
    $countdown = "closing in $left s" + $(if ($Settings.DryRun) { ' (dry run: will only log)' } else { '' })
  } else { $countdown = 'not running' }
  $checked = if ($Settings.DryRun) { 'checked' } else { '' }
  $pauseLabel = if ($Settings.Paused) { 'Resume watchdog' } else { 'Pause watchdog' }
  $log = ''
  if (Test-Path $LogFile) { $log = HtmlEnc ((Get-Content $LogFile -Tail 30) -join "`n") }
  $last = if ($State.LastCheck) { $State.LastCheck.ToString('HH:mm:ss') } else { 'never' }
@"
<!DOCTYPE html>
<html><head><meta charset="utf-8"><meta http-equiv="refresh" content="15"><title>Apollo Watchdog</title></head>
<body>
<h1>Apollo Watchdog</h1>
<p>Page refreshes every 15 s. Last check: $last</p>
<table border="1" cellpadding="4">
<tr><td>Apollo</td><td>$apollo</td></tr>
<tr><td>Running app</td><td>$app</td></tr>
<tr><td>Client connected</td><td>$(& $yn $State.Connected)</td></tr>
<tr><td>Grace timer</td><td>$countdown</td></tr>
<tr><td>Watchdog</td><td>$(if ($Settings.Paused) { 'PAUSED' } else { 'active' })</td></tr>
</table>

<h2>Settings</h2>
<form method="post" action="/settings">
Close after <input type="number" name="grace" min="1" max="240" value="$($Settings.GraceMinutes)"> minutes with no client<br>
<label><input type="checkbox" name="dryrun" value="1" $checked> Dry run (only log, never close)</label><br>
<button type="submit">Save</button>
</form>

<h2>Actions</h2>
<form method="post" action="/pause" style="display:inline"><button type="submit">$pauseLabel</button></form>
<form method="post" action="/close" style="display:inline"><button type="submit">Close running app now</button></form>

<h2>Recent log</h2>
<pre>$log</pre>
</body></html>
"@
}

function Read-Form($req) {
  $sr = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
  $body = $sr.ReadToEnd(); $sr.Close()
  $f = @{}
  foreach ($pair in ($body -split '&')) {
    if (-not $pair) { continue }
    $kv = $pair -split '=', 2
    $f[[uri]::UnescapeDataString($kv[0].Replace('+',' '))] = if ($kv.Count -gt 1) { [uri]::UnescapeDataString($kv[1].Replace('+',' ')) } else { '' }
  }
  $f
}

function Send-Response($ctx, [int]$code, [string]$html = '', [string]$location = '') {
  $res = $ctx.Response
  $res.StatusCode = $code
  if ($location) { $res.RedirectLocation = $location }
  $bytes = [Text.Encoding]::UTF8.GetBytes($html)
  $res.ContentType = 'text/html; charset=utf-8'
  $res.ContentLength64 = $bytes.Length
  if ($bytes.Length) { $res.OutputStream.Write($bytes, 0, $bytes.Length) }
  $res.Close()
}

function Invoke-Request($ctx) {
  $req = $ctx.Request
  $port = ([uri]$WebPrefix).Port
  # Block other websites from driving this page through your browser (DNS rebinding / cross-site posts).
  $hostOk = $req.Headers['Host'] -in @("localhost:$port", "127.0.0.1:$port")
  $origin = $req.Headers['Origin']
  $originOk = (-not $origin) -or ($origin -in @("http://localhost:$port", "http://127.0.0.1:$port"))
  if (-not $hostOk -or ($req.HttpMethod -eq 'POST' -and -not $originOk)) { Send-Response $ctx 403 'Forbidden'; return }

  $path = $req.Url.AbsolutePath
  if ($req.HttpMethod -eq 'GET' -and $path -eq '/') { Send-Response $ctx 200 (Get-PageHtml); return }
  if ($req.HttpMethod -ne 'POST') { Send-Response $ctx 404 'Not found'; return }

  switch ($path) {
    '/settings' {
      $f = Read-Form $req
      $g = 0
      if ([int]::TryParse($f['grace'], [ref]$g) -and $g -ge 1 -and $g -le 240) { $Settings.GraceMinutes = $g }
      $Settings.DryRun = ($f['dryrun'] -eq '1')
      Save-Settings
      Write-Log "Settings changed on web page: grace $($Settings.GraceMinutes) min, dry run $($Settings.DryRun)."
    }
    '/pause' {
      $Settings.Paused = -not $Settings.Paused
      Save-Settings
      $State.NoClientSince = $null
      Write-Log $(if ($Settings.Paused) { 'Watchdog paused from web page.' } else { 'Watchdog resumed from web page.' })
    }
    '/close' {
      try {
        if (-not $script:Session) { Connect-Apollo }
        Invoke-Apollo POST '/api/apps/close' @{} | Out-Null
        Write-Log 'Close sent from web page.'
      } catch { Write-Log "Close from web page failed: $($_.Exception.Message)"; $script:Session = $null }
      $State.NoClientSince = $null
    }
    default { Send-Response $ctx 404 'Not found'; return }
  }
  Send-Response $ctx 303 '' '/'
}

# ---------------- Main loop ----------------
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($WebPrefix)
try { $listener.Start() } catch {
  Write-Log "Can't open web page at $WebPrefix ($($_.Exception.Message)). Another copy may already be running. Exiting."
  exit 1
}

Write-Log ("Watchdog started. Grace {0} min, poll {1} s, dry run {2}, paused {3}. Web page {4}" -f $Settings.GraceMinutes, $PollSeconds, $Settings.DryRun, $Settings.Paused, $WebPrefix)
$nextCheck = Get-Date
$ctxTask = $listener.GetContextAsync()

while ($true) {
  if ((Get-Date) -ge $nextCheck) {
    Invoke-Check
    $nextCheck = (Get-Date).AddSeconds($PollSeconds)
  }
  try {
    if ($ctxTask.Wait(500)) {
      $ctx = $ctxTask.Result
      $ctxTask = $listener.GetContextAsync()
      try { Invoke-Request $ctx } catch { Write-Log "Web page error: $($_.Exception.Message)"; try { $ctx.Response.Abort() } catch {} }
    }
  } catch {
    Write-Log "Web listener error: $($_.Exception.Message)"
    $ctxTask = $listener.GetContextAsync()
  }
}
