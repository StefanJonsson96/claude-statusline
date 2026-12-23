# Claude Code status line (PowerShell 7). Reads session JSON on stdin, prints session info plus a Spotify line.
[Console]::InputEncoding  = [Text.Encoding]::UTF8
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$data = [Console]::In.ReadToEnd() | ConvertFrom-Json

$segments = [System.Collections.Generic.List[string]]::new()

# "23% (2h13m)" for a rate-limit window, "88% (3d11h)" once a day or more is left
function Format-Limit($window) {
    $text = "$([math]::Round($window.used_percentage))%"
    if ($window.resets_at) {
        $left = [DateTimeOffset]::FromUnixTimeSeconds([long]$window.resets_at) - [DateTimeOffset]::UtcNow
        if ($left -lt [TimeSpan]::Zero) { $left = [TimeSpan]::Zero }
        $text += if ($left.TotalHours -ge 24) { " ({0}d{1}h)" -f $left.Days, $left.Hours }
                 else { " ({0}h{1:00}m)" -f $left.Hours, $left.Minutes }
    }
    $text
}

# Starts <name>.cs from this folder with `dotnet run` in a hidden window, at most once a minute across all Claude Code
# sessions. A start takes seconds before the helper is up (longer on a busy PC or when it needs a rebuild), and the
# status line runs every 2 seconds, so the limit keeps a slow start from turning into a pile of `dotnet run` processes.
function Start-Helper($name) {
    $started = Join-Path $env:TEMP "claude-$name.started"
    # A missing file reads as 1601, so the first run starts the helper straight away
    if (([DateTime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($started)).TotalSeconds -lt 60) { return }
    try { [IO.File]::WriteAllBytes($started, [byte[]]@()) } catch { }
    Start-Process dotnet -WindowStyle Hidden -ArgumentList 'run', "`"$(Join-Path $PSScriptRoot "$name.cs")`""
}

# Width of the primary screen in logical pixels (after Windows scaling, which also scales the terminal font). Loading
# Windows Forms costs ~100 ms, so the width is cached for 5 minutes.
function Get-ScreenWidth {
    $cache = Join-Path $env:TEMP 'claude-screen-width.txt'
    if (([DateTime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($cache)).TotalMinutes -lt 5) {
        try { return [int][IO.File]::ReadAllText($cache) } catch { }
    }
    Add-Type -AssemblyName System.Windows.Forms
    $width = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width
    try { [IO.File]::WriteAllText($cache, "$width") } catch { }
    $width
}

# Current folder
$cwd = if ($data.workspace.current_dir) { $data.workspace.current_dir } else { $data.cwd }
if ($cwd) { $segments.Add("`u{1F4C1} $(Split-Path $cwd -Leaf)") }

# Git branch + ahead/behind/in sync + working tree
if ($cwd -and (Test-Path $cwd)) {
    $status = git -C $cwd --no-optional-locks status --porcelain=v2 --branch 2>$null
    if ($LASTEXITCODE -eq 0 -and $status) {
        $head = ($status | Where-Object { $_ -like '# branch.head *' }) -replace '^# branch.head ', ''
        if ($head -eq '(detached)') { $head = (git -C $cwd rev-parse --short HEAD 2>$null) }
        $git = "`u{E0A0} $head"

        $ab = $status | Where-Object { $_ -like '# branch.ab *' }
        if ($ab -match '\+(\d+) -(\d+)') {
            $ahead, $behind = [int]$Matches[1], [int]$Matches[2]
            $git += ' ' + $(if ($ahead -eq 0 -and $behind -eq 0) { "`u{2261}" } else {
                (@(
                    if ($ahead)  { "`u{2191}$ahead" }
                    if ($behind) { "`u{2193}$behind" }
                ) -join ' ')
            })
        }

        $modified = $added = $deleted = $untracked = $conflicted = 0
        foreach ($line in $status) {
            if     ($line -match '^\? ') { $untracked++ }
            elseif ($line -match '^u ')  { $conflicted++ }
            elseif ($line -match '^[12] (.)(.) ') {
                $x, $y = $Matches[1], $Matches[2]
                if     ($x -eq 'A' -or $y -eq 'A') { $added++ }
                elseif ($x -eq 'D' -or $y -eq 'D') { $deleted++ }
                else                               { $modified++ }
            }
        }
        $tree = (@(
            if ($modified)   { "~$modified" }
            if ($added)      { "+$added" }
            if ($deleted)    { "-$deleted" }
            if ($untracked)  { "?$untracked" }
            if ($conflicted) { "!$conflicted" }
        ) -join ' ')
        if ($tree) { $git += " $tree" }

        $segments.Add($git)
    }
}

# Azure subscription (read from the az CLI profile, no az call)
$azProfile = Join-Path $HOME '.azure/azureProfile.json'
if (Test-Path $azProfile) {
    $sub = (Get-Content $azProfile -Raw | ConvertFrom-Json).subscriptions | Where-Object isDefault | Select-Object -First 1
    if ($sub) { $segments.Add("`u{2601}`u{FE0F} $($sub.name)") }
}

# Timestamp of last assistant output (from the transcript tail)
$last = $null
if ($data.transcript_path -and (Test-Path $data.transcript_path)) {
    # Read only the last 256 KB; Get-Content -Tail is slow enough to matter at a 1-2 second refresh
    $stream = [IO.File]::Open($data.transcript_path, 'Open', 'Read', 'ReadWrite, Delete')
    try {
        $count = [int][math]::Min($stream.Length, 256KB)
        [void]$stream.Seek(-$count, 'End')
        $buffer = [byte[]]::new($count)
        $read = 0
        while ($read -lt $count) { $read += $stream.Read($buffer, $read, $count - $read) }
    } finally { $stream.Dispose() }
    $tail = [Text.Encoding]::UTF8.GetString($buffer) -split "`n"
    for ($i = $tail.Count - 1; $i -ge 0; $i--) {
        if ($tail[$i] -match '"type":"assistant"' -and $tail[$i] -match '"timestamp":"([^"]+)"') {
            $last = ([datetime]::Parse($Matches[1], $null, 'RoundtripKind')).ToLocalTime()
            break
        }
    }
}
if (-not $last) { $last = Get-Date }
$segments.Add("`u{1F550} $($last.ToString('HH:mm:ss'))")

# Context window %
$ctx = $data.context_window.used_percentage
if ($null -ne $ctx) { $segments.Add("`u{1F9E0} ctx: $([math]::Round($ctx))%") }

# 5-hour and 7-day usage % with time until reset
$five = $data.rate_limits.five_hour
if ($null -ne $five.used_percentage) { $segments.Add("`u{1F50B} 5h: $(Format-Limit $five)") }
$week = $data.rate_limits.seven_day
if ($null -ne $week.used_percentage) { $segments.Add("`u{1F4CA} 7d: $(Format-Limit $week)") }

# Headset and mouse battery (battery.cs reads them over USB and exits, so it's started again each minute)
$batteryPath = Join-Path $env:TEMP 'claude-battery.txt'
Start-Helper battery
# Skip readings older than 5 minutes (the reader stopped running)
if (([DateTime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($batteryPath)).TotalMinutes -lt 5) {
    $batteryIcons = @{ headset = "`u{1F3A7}"; mouse = "`u{1F5B1}`u{FE0F}" }
    $batteryLines = try { [IO.File]::ReadAllLines($batteryPath) } catch { @() }
    foreach ($line in $batteryLines) {
        $kind, $percent, $charging = $line -split ' '
        if (-not $batteryIcons[$kind]) { continue }
        $text = if ([int]$percent -le 20) { "`e[31m$percent%`e[0m" } else { "$percent%" }
        if ($charging -eq '1') { $text += "`u{26A1}" }
        $segments.Add("$($batteryIcons[$kind]) $text")
    }
}

# Resume command
if ($data.session_id) { $segments.Add("`u{1F504} cc -r $($data.session_id)") }

# Spotify now playing (state comes from spotify-watch.cs, started here when it isn't running)
$watcher = $null
$spotify = $null
$nowPlaying = $null
# Heartbeat: the watcher exits once this file stops being touched (Claude Code closed)
try { [IO.File]::WriteAllBytes((Join-Path $env:TEMP 'claude-spotify.alive'), [byte[]]@()) } catch { }
if ([Threading.Mutex]::TryOpenExisting('Local\claude-spotify-watch', [ref]$watcher)) {
    $watcher.Dispose()
    try { $spotify = [IO.File]::ReadAllText((Join-Path $env:TEMP 'claude-spotify.txt')) -split "`n" } catch { }
}
else {
    # No watcher means the cache is left over from an earlier run; skip it until the new watcher writes
    Start-Helper spotify-watch
}
if ($spotify.Count -ge 6) {
    $status, $artist, $title = $spotify[0..2]
    $position, $length, $updated = [long]$spotify[3], [long]$spotify[4], [long]$spotify[5]
    if ($status -eq 'Playing') { $position += [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $updated }
    $position = [math]::Min($position, $length)
    $clock = { param($ms) $t = [TimeSpan]::FromMilliseconds($ms); '{0}:{1:00}' -f [math]::Floor($t.TotalMinutes), $t.Seconds }
    # U+E100 is the Spotify logo from fonts/StatuslineIcons.ttf (Nerd Font U+F1BC nudged to line up with the folder emoji)
    $nowPlaying = "`e[38;2;30;215;96m`u{E100}`e[0m  $artist - $title $(& $clock $position)/$(& $clock $length)$(if ($status -eq 'Paused') { " `u{F04C}" })"
    # Remote device that plays it; the watcher leaves this empty while this PC plays
    if ($spotify.Count -ge 7 -and $spotify[6]) { $nowPlaying += "  `u{F028}  $($spotify[6])" }
}

# Screens wider than 1920 fit Spotify at the end of line 1; on narrower ones it gets line 2 so long titles have room
if ($nowPlaying -and (Get-ScreenWidth) -gt 1920) {
    $segments.Add($nowPlaying)
    $nowPlaying = $null
}
Write-Output ($segments -join '  ')
if ($nowPlaying) { Write-Output $nowPlaying }
