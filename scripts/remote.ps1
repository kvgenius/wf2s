# Remote control of the settings page, over Tailscale. Dot-sourced by settings.ps1 (used by ui.ps1).
#
# How it fits together:
#   - The settings page always listens on 127.0.0.1:<Port> for this PC, with no login (as before).
#   - When remote access is switched on, ui.ps1 opens a SECOND listener, also on 127.0.0.1 only, on <remote port> (default 30181).
#     Nothing ever listens on a network address, so no firewall rule is needed.
#   - Tailscale Serve (`tailscale serve`) forwards https://<this PC's Tailscale name> to that second listener. Serve adds the visitor's
#     Tailscale login as a `Tailscale-User-Login` header. Everything that arrives on the second listener is judged by Test-WfRemoteRequest
#     below: the login must be on your allowed list, the Host must be this PC's Tailscale name (stops DNS rebinding, which is what makes
#     the header trustworthy), and any Origin must be the page itself.
#   - There is no password and no sign-in page: Tailscale already knows who is asking.
#
# Everything personal lives in the instance folder (instances\<name>\, gitignored): remote.json (switch, allowed logins, machine name,
# ports) and activity-log.jsonl. Nothing here is ever committed or packaged.

# ---- configuration: instances\<name>\remote.json ----

# Tailscale's machine name for a computer name: lower case, every run of characters that are not a letter or digit becomes one hyphen
# ("kgerp_PC" -> "kgerp-pc"). A computer name is not always a valid DNS label, the machine name always is.
function ConvertTo-WfMachineName([string]$Name) {
    $n = ("$Name".ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    if ($n.Length -gt 63) { $n = $n.Substring(0, 63).TrimEnd('-') }
    $n
}
function Get-WfDefaultMachineName { ConvertTo-WfMachineName $env:COMPUTERNAME }

# The machine names the remote listener answers to. A full name (my-pc.example.ts.net) is cut back to its first label.
function ConvertTo-WfRemoteHosts($Hosts) {
    $out = New-Object 'Collections.Generic.List[string]'
    foreach ($h in @($Hosts)) {
        if ($h -isnot [string]) { continue }
        $first = $h.Trim().TrimEnd('.').Split('.')[0]
        if ($first -eq '') { continue }
        $n = ConvertTo-WfMachineName $first
        if ($n -eq '') { throw "'$h' is not a valid machine name." }
        if (-not $out.Contains($n)) { $out.Add($n) }
    }
    if ($out.Count -gt 10) { throw 'At most 10 machine names.' }
    $out.ToArray()   # callers wrap the result in @()
}

# Tailscale logins look like name@github or name@gmail.com. Kept lower case: they are compared without regard to case.
function ConvertTo-WfLogins($Logins) {
    $out = New-Object 'Collections.Generic.List[string]'
    foreach ($l in @($Logins)) {
        if ($l -isnot [string]) { continue }
        $n = $l.Trim().ToLowerInvariant()
        if ($n -eq '') { continue }
        if ($n -notmatch '^[a-z0-9._%+\-]+@[a-z0-9.\-]+$') { throw "'$($l.Trim())' is not a Tailscale login. Copy it exactly as Tailscale shows it, like name@github or name@gmail.com." }
        if (-not $out.Contains($n)) { $out.Add($n) }
    }
    if ($out.Count -gt 20) { throw 'At most 20 logins.' }
    $out.ToArray()   # callers wrap the result in @()
}

function Get-WfRemoteConfig([string]$InstanceDir) {
    $cfg = [ordered]@{ enabled = $false; port = 30181; servePort = 443; hosts = @(); allowedLogins = @() }
    $f = Join-Path $InstanceDir 'remote.json'
    if (Test-Path $f) {
        try {
            $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json
            if ($j.enabled -is [bool]) { $cfg.enabled = $j.enabled }
            if ($j.port -is [int] -and $j.port -ge 1024 -and $j.port -le 65535) { $cfg.port = $j.port }
            if ($j.servePort -is [int] -and $j.servePort -ge 1 -and $j.servePort -le 65535) { $cfg.servePort = $j.servePort }
            $cfg.hosts = @(ConvertTo-WfRemoteHosts $j.hosts)
            $cfg.allowedLogins = @(ConvertTo-WfLogins $j.allowedLogins)
        } catch { $cfg.enabled = $false; $cfg.allowedLogins = @() }   # a damaged file means "off", never "on with guessed values"
    }
    if (@($cfg.hosts).Count -eq 0) { $d = Get-WfDefaultMachineName; if ($d) { $cfg.hosts = @($d) } }   # default: this PC's own machine name
    [pscustomobject]$cfg
}

function Set-WfRemoteConfig([string]$InstanceDir, [bool]$Enabled, $Hosts, $Logins, [int]$Port, [int]$ServePort, [int]$UiPort = 0) {
    if ($Port -lt 1024 -or $Port -gt 65535) { throw 'The remote port must be between 1024 and 65535.' }
    if ($Port -eq $UiPort) { throw "The remote port can't be the same as the settings page's own port ($UiPort)." }
    if ($ServePort -lt 1 -or $ServePort -gt 65535) { throw 'The Tailscale port must be between 1 and 65535.' }
    $h = @(ConvertTo-WfRemoteHosts $Hosts)
    $l = @(ConvertTo-WfLogins $Logins)
    if ($Enabled -and $l.Count -eq 0) { throw 'Add at least one allowed Tailscale login before switching remote access on. An empty list means nobody.' }
    $json = ConvertTo-Json -InputObject ([ordered]@{ enabled = $Enabled; port = $Port; servePort = $ServePort; hosts = $h; allowedLogins = $l }) -Depth 3
    [IO.File]::WriteAllText((Join-Path $InstanceDir 'remote.json'), $json, (New-Object Text.UTF8Encoding $false))
    Get-WfRemoteConfig $InstanceDir
}

# ---- the guard: every request to the remote listener is judged here, and only here ----

# $LoginHeader is the raw Tailscale-User-Login header, $OriginHeader the raw Origin header ($null when the browser sent none).
# Returns ok + login, or ok = $false + an error that says which login or Host was refused.
function Test-WfRemoteRequest([string]$HostHeader, [string]$LoginHeader, $OriginHeader, $Config) {
    $no = { param($m) [pscustomobject]@{ ok = $false; login = ''; error = $m } }
    $raw = "$LoginHeader".Trim()
    if ($raw -eq '') {
        # No identity: a request that did not come through Tailscale Serve (or came through Funnel, which carries none). Never judged
        # by the loopback rules instead.
        return & $no 'No Tailscale login came with this request. Open the page through your Tailscale address (https://<this-pc>.<tailnet>.ts.net), not directly.'
    }
    try { $login = [Uri]::UnescapeDataString($raw) } catch { $login = $raw }
    $login = $login.Trim().ToLowerInvariant()
    $shown = ($login -replace '[^\x20-\x7e]', '?'); if ($shown.Length -gt 100) { $shown = $shown.Substring(0, 100) }

    if (-not $Config.enabled) { return & $no 'Remote access is switched off on this PC.' }
    if (@($Config.allowedLogins).Count -eq 0 -or -not (@($Config.allowedLogins) -contains $login)) {
        return & $no "The Tailscale login '$shown' is not on this PC's allowed list. Ask the owner to add it exactly as Tailscale shows it."
    }

    $h = "$HostHeader".Trim().ToLowerInvariant()
    if ($h -notmatch '^([^:\[\]/@\s]+)(:\d+)?$') { return & $no "The Host '$HostHeader' is not this PC's Tailscale name." }
    $name = $Matches[1]
    $label = $name.Split('.')[0]
    if (-not (@($Config.hosts) -contains $label) -or -not (($name -eq $label) -or $name.EndsWith('.ts.net'))) {
        return & $no "The Host '$HostHeader' is not this PC's Tailscale name. Allowed machine names: $((@($Config.hosts)) -join ', ')."
    }

    if ($null -ne $OriginHeader) {
        $o = "$OriginHeader".Trim().ToLowerInvariant()
        if ($o -notmatch '^https?://([^/]+)$' -or $Matches[1] -ne $h) {
            return & $no "The request came from another page (Origin '$OriginHeader'), not from this one."
        }
    }
    [pscustomobject]@{ ok = $true; login = $login; error = '' }
}

# ---- activity log: instances\<name>\activity-log.jsonl, one JSON object per line ----

$script:WfActivityMaxBytes = 512KB   # past this size the file is cut back to its newest lines
$script:WfActivityKeepLines = 1000
function Add-WfActivity([string]$InstanceDir, [string]$Who, [string]$Action, [string]$Via = '') {
    $f = Join-Path $InstanceDir 'activity-log.jsonl'
    $entry = [ordered]@{ at = [DateTime]::UtcNow.ToString('o'); who = $Who; action = $Action }
    if ($Via) { $entry.via = $Via }
    $enc = New-Object Text.UTF8Encoding $false
    [IO.File]::AppendAllText($f, ((ConvertTo-Json -InputObject $entry -Compress) + "`n"), $enc)
    if ((Get-Item $f).Length -gt $script:WfActivityMaxBytes) {
        $lines = @([IO.File]::ReadAllLines($f, $enc))
        [IO.File]::WriteAllText($f, ((@($lines | Select-Object -Last $script:WfActivityKeepLines)) -join "`n") + "`n", $enc)
    }
}
# Newest first.
function Read-WfActivity([string]$InstanceDir, [int]$Limit = 200) {
    $f = Join-Path $InstanceDir 'activity-log.jsonl'
    if (-not (Test-Path $f)) { return @() }
    $out = New-Object 'Collections.Generic.List[object]'
    foreach ($line in @([IO.File]::ReadAllLines($f, (New-Object Text.UTF8Encoding $false)) | Select-Object -Last $Limit)) {
        try { $e = $line | ConvertFrom-Json; $at = if ($e.at -is [DateTime]) { $e.at.ToUniversalTime().ToString('o') } else { [string]$e.at }; $out.Add([pscustomobject]@{ at = $at; who = [string]$e.who; action = [string]$e.action; via = [string]$e.via }) } catch { }
    }
    $out.Reverse()
    $out.ToArray()   # callers wrap the result in @()
}

# What a mutating request is called in the log. $null = not worth logging (also: nothing is logged about the content of a request,
# so a secret can never end up in the log).
function Get-WfActivityLabel([string]$Method, [string]$Path, [string]$Id = '', [bool]$Force = $false) {
    $safe = ($Id -replace '[^A-Za-z0-9_\-]', '')
    switch ("$Method $Path") {
        'PUT /api/overrides'        { 'Saved the Global defaults' }
        'PUT /api/loop'             { if ($safe -and $safe -ne 'main') { "Saved the events of cup '$safe'" } else { 'Saved the rotation' } }
        'PUT /api/cups'             { 'Saved the cups' }
        'POST /api/cup-loop'        { 'Created an event list for a cup' }
        'PUT /api/password'         { 'Changed the server password' }
        'POST /api/password/reveal' { 'Showed the server password' }
        'POST /api/server/start'    { 'Started the server' }
        'POST /api/server/stop'     { if ($Force) { 'Force-stopped the server' } else { 'Stopped the server' } }
        'POST /api/apply'           { 'Applied the saved settings to the running server' }
        'POST /api/server/update'   { 'Opened the server update window' }
        'POST /api/app/update'      { 'Updated the app' }
        'PUT /api/steam-user'       { 'Changed the Steam account name' }
        'PUT /api/remote'           { 'Changed the remote access settings' }
        'POST /api/remote/serve'    { 'Changed the Tailscale Serve setup' }
        default { $null }
    }
}

# ---- Tailscale ----

function Find-WfTailscale {
    foreach ($p in @((Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'), (Join-Path ${env:ProgramFiles(x86)} 'Tailscale\tailscale.exe'))) { if ($p -and (Test-Path $p)) { return $p } }
    $c = Get-Command tailscale.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $null
}

# Runs a program with fixed arguments and collects its output without letting a stderr line turn into a PowerShell error.
function Invoke-WfNative([string]$Exe, [string[]]$Arguments, [int]$TimeoutSeconds = 20) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe; $psi.Arguments = ($Arguments -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSeconds * 1000)) { try { $p.Kill() } catch { }; return [pscustomobject]@{ code = -1; out = ''; err = 'Timed out.' } }
    [pscustomobject]@{ code = $p.ExitCode; out = $o.Result.Trim(); err = $e.Result.Trim() }
}

# This PC's Tailscale name and addresses, from `tailscale status --json`. Nothing is stored.
function Get-WfTailscaleInfo {
    $r = [ordered]@{ installed = $false; running = $false; dnsName = ''; ips = @() }
    $exe = Find-WfTailscale
    if (-not $exe) { return [pscustomobject]$r }
    $r.installed = $true
    try {
        $res = Invoke-WfNative $exe @('status', '--json') 10
        if ($res.code -eq 0) {
            $j = $res.out | ConvertFrom-Json
            $r.running = ($j.BackendState -eq 'Running')
            $r.dnsName = ([string]$j.Self.DNSName).TrimEnd('.').ToLowerInvariant()
            $r.ips = @($j.Self.TailscaleIPs | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' })
        }
    } catch { }
    [pscustomobject]$r
}

# Is Tailscale Serve already forwarding to the remote listener?
function Test-WfServeOn($Config) {
    $exe = Find-WfTailscale
    if (-not $exe) { return $false }
    try { $res = Invoke-WfNative $exe @('serve', 'status') 10; ($res.code -eq 0) -and ($res.out -match "(127\.0\.0\.1|localhost):$($Config.port)\b") } catch { $false }
}

# If the Tailscale port already forwards to something else (another app's Serve), switching Serve on would silently replace it.
# Returns a sentence saying so, or '' when the port is free or already ours.
function Get-WfServeConflict($Config) {
    $exe = Find-WfTailscale
    if (-not $exe) { return '' }
    try {
        $res = Invoke-WfNative $exe @('serve', 'status', '--json') 10
        if ($res.code -ne 0 -or -not $res.out) { return '' }
        $web = ($res.out | ConvertFrom-Json).Web
        if (-not $web) { return '' }
        $ours = "http://127.0.0.1:$($Config.port)"
        foreach ($site in @($web.PSObject.Properties)) {
            if ($site.Name -notmatch ":$($Config.servePort)$") { continue }
            foreach ($handler in @($site.Value.Handlers.PSObject.Properties)) {
                $target = "$($handler.Value.Proxy)$($handler.Value.Path)$($handler.Value.Text)"
                if ($target.TrimEnd('/') -ne $ours) { return "Tailscale port $($Config.servePort) already forwards to $target (another app). Pick a different Tailscale port, or that would be replaced." }
            }
        }
    } catch { }
    ''
}

# Switch the Serve forwarding on or off. Only touches the one HTTPS port named in the config.
function Set-WfServe([bool]$On, $Config) {
    $exe = Find-WfTailscale
    if (-not $exe) { throw 'Tailscale is not installed on this PC.' }
    if ($On) { $c = Get-WfServeConflict $Config; if ($c) { throw $c } }
    $a = if ($On) { @('serve', '--bg', "--https=$($Config.servePort)", "http://127.0.0.1:$($Config.port)") } else { @('serve', "--https=$($Config.servePort)", 'off') }
    $res = Invoke-WfNative $exe $a 60
    if ($res.code -ne 0) { throw ("Tailscale said: " + (($res.err, $res.out | Where-Object { $_ }) -join ' ')) }
    $res.out
}
