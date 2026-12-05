# Starts your own copy of the title with the settings tested on an RTX 4070 SUPER (Series X profile,
# 2560x1440 output, DLSS Quality when NVIDIA Streamline is set up).
#
#   .\scripts\launch.ps1 -Exe 'D:\MyDump\game_scarlett_master.exe'
#   .\scripts\launch.ps1 -Exe ... -Dlss off            the title's own upscaling, no DLSS
#   .\scripts\launch.ps1 -Exe ... -Dlss balanced -FrameGen
#   .\scripts\launch.ps1 -Exe ... -SeriesS             Series S profile (1280x720 inside, faster, softer)
#   .\scripts\launch.ps1 -Exe ... -Build diag          diagnostics build (slower; captures, timelines)
#   .\scripts\launch.ps1 -Exe ... -More @{LONGROAD_AMBIENT_SPECULAR='0'}   add or override switches
#
# In the game, F1 opens a settings menu (arrow keys pick and change, Enter does it). What it saves goes to
# longroad-settings.txt in the repository's folder and is applied here at every start, over the options above;
# delete that file to go back to them.
#
# Build first (README). Run from a normal window, not as administrator. Each run writes a log to
# %LOCALAPPDATA%\longroad\logs. Every LONGROAD_... switch is described in a comment where the code reads it.
param(
    [Parameter(Mandatory)][string]$Exe,
    [ValidateSet('diag', 'release')][string]$Build = 'release',
    [switch]$SeriesS,
    # 1440: output and scene 2560x1440 (Series X, the image is patched); 1080to1440: scene 1920x1080 upscaled by
    # the title; 4k: the stock Series X output (3840x2160).
    [ValidateSet('1440', '1080to1440', '4k')][string]$Res = '1440',
    # DLSS Super Resolution in place of the title's upscaling; needs NVIDIA Streamline (README).
    [ValidateSet('off', 'dlaa', 'quality', 'balanced', 'performance')][string]$Dlss = 'quality',
    # DLSS Frame Generation (RTX 40 or later, hardware-accelerated GPU scheduling on); needs DLSS.
    [switch]$FrameGen,
    # Frames shown for each one rendered with -FrameGen: 2 to 6 (more than 2 needs an RTX 50; the layer asks the
    # driver how many this card does and gives no more).
    [ValidateRange(2, 6)][int]$FrameGenX = 2,
    # Frame generation is made ready at every start with Streamline, on or off, so that the F1 menu switches it
    # and changes its amount while playing. Only with -FrameGenReady now: ready but off, Streamline's swap chain
    # held this PC's frames at 14 a second (20 without), so frame generation off is off unless asked.
    [switch]$FrameGenReady,
    # (The default now; still taken.)
    [switch]$NoFrameGenReady,
    # Which frame generation: auto (DLSS Frame Generation where it runs, else AMD's FSR 3), dlss, or fsr (FSR 3
    # even on an RTX 40/50; 2X only). FSR 3 needs AMD's FidelityFX DLLs (LONGROAD_FIDELITYFX_DIR, else
    # amd-sdk\FidelityFX\bin here, where Get-AMD-FSR.cmd puts them) and, on Series X, DLSS for the upscaling (the title's own takes Series S sizes).
    [ValidateSet('auto', 'dlss', 'fsr')][string]$FgType = 'auto',
    # Frames begin every 1/Fps s whatever the title asks (it asks 1/30). 1000, the default: no cap, a frame
    # begins as soon as the last is done. 30: the title's own rate.
    [ValidateRange(1, 1000)][int]$Fps = 1000,
    # Every shader and the loading pipelines made first (`longroad preload`), then the game; the F1 menu's
    # PRELOAD SHADERS starts this again with it.
    [switch]$Preload,
    [hashtable]$More = @{}
)
$repo = Split-Path $PSScriptRoot -Parent
# The F1 menu's "PRELOAD SHADERS" restarts this with -Preload (and LONGROAD_PRELOAD=1, read here before the
# switches below are cleared).
$preload = $Preload -or $env:LONGROAD_PRELOAD -eq '1'
# LONGROAD_PRELOAD_CONSOLE=1: the warm-up's lines in this window, not in a window of its own (for scripts).
$preloadConsole = $env:LONGROAD_PRELOAD_CONSOLE -eq '1'
# What the F1 menu saved: its own choices (LONGROAD_MENU_...) stand in for this script's options, and its
# switches go over the settings below. An empty value unsets a switch.
$menuFile = Join-Path $repo 'longroad-settings.txt'
$menu = [ordered]@{}
if (Test-Path -LiteralPath $menuFile) {
    foreach ($line in Get-Content -LiteralPath $menuFile) {
        if ($line -match '^\s*(LONGROAD_[A-Z0-9_]+)\s*=(.*)$') { $menu[$Matches[1]] = $Matches[2].Trim() }
    }
}
$fpsWanted = $Fps
if ($menu.Contains('LONGROAD_MENU_CONSOLE')) { $SeriesS = $menu['LONGROAD_MENU_CONSOLE'] -eq 'series-s' }
if ($menu['LONGROAD_MENU_RES'] -in '1440', '1080to1440', '4k') { $Res = $menu['LONGROAD_MENU_RES'] }
if ($menu['LONGROAD_MENU_DLSS'] -in 'off', 'dlaa', 'quality', 'balanced', 'performance') { $Dlss = $menu['LONGROAD_MENU_DLSS'] }
$timesWanted = $FrameGenX
if ($menu.Contains('LONGROAD_MENU_FRAMEGEN')) {
    # 0: off; 2 to 6: that many frames shown for each one rendered (1, from an older file: 2).
    $FrameGen = $menu['LONGROAD_MENU_FRAMEGEN'] -match '^[1-6]$'
    if ($menu['LONGROAD_MENU_FRAMEGEN'] -match '^[2-6]$') { $timesWanted = [int]$menu['LONGROAD_MENU_FRAMEGEN'] }
}
if ($menu['LONGROAD_MENU_FG_TYPE'] -in 'auto', 'dlss', 'fsr') { $FgType = $menu['LONGROAD_MENU_FG_TYPE'] }
if ($menu['LONGROAD_MENU_FPS'] -match '^\d+$' -and [int]$menu['LONGROAD_MENU_FPS'] -ge 1 -and [int]$menu['LONGROAD_MENU_FPS'] -le 1000) { $fpsWanted = [int]$menu['LONGROAD_MENU_FPS'] }
$settings = @{
    # Submission and copy machinery
    LONGROAD_THIN = '1'; LONGROAD_JOIN_PARTS = '8'; LONGROAD_RELAY = '2'; LONGROAD_RELAY_COPY = '1'; LONGROAD_WIDE_BACK = '1'
    LONGROAD_CARD_REHASH_RUNS = '1'; LONGROAD_JOIN_COPIES = '1'; LONGROAD_CARD_STEPS = '2'; LONGROAD_CARD_AWAKE = '1'
    LONGROAD_CARD_BUFFERS_MIN_KB = '64'; LONGROAD_INDIRECT_WINDOW = '1'; LONGROAD_INDIRECT_BATCH = '2'
    LONGROAD_UPLOAD_AHEAD = '1'; LONGROAD_SHOW_AFTER = '1'; LONGROAD_MAP_THREADS = '1'
    # Shader writes into big write-combined copies stay on the card (-5 ms a frame)
    LONGROAD_WC_NO_BACK = '1'; LONGROAD_WC_NO_BACK_MIN_KB = '1024'
    # The title's page-mapping copies kept without Windows views (no cutscene freezes at scene cuts)
    LONGROAD_SOFT_VIEWS = 'copies'
    # Textures: pool with no blocks made ahead, 16 ms a pass, no catch-up, levels not on demand (sharp)
    LONGROAD_TEXTURE_POOL = '1'; LONGROAD_RIPE_BLOCKS = '0'; LONGROAD_TEXTURE_NO_WAIT = '1'; LONGROAD_TEXTURE_CATCHUP = '0'
    LONGROAD_TEXTURE_STAGE_MS = '16'; LONGROAD_LEVELS_ON_DEMAND = '0'
    LONGROAD_PRELUDE_UPLOADS = '1'; LONGROAD_SHOW_NEW_LATER = '1'; LONGROAD_POOL_SMALL = '0'; LONGROAD_TABLED_REREAD = '1'
    LONGROAD_QUEUE_HOST_TEXTURES = '0'
    # Descriptor heaps' records
    LONGROAD_HEAP_SYNC_FIRST = '1'; LONGROAD_SYNC_IN_PLACE = '1'; LONGROAD_SPANS_QUICK = '1'; LONGROAD_SYNC_FINE = '1'
    LONGROAD_HEAP_SYNC_AT_SUBMIT = '1'
    # Light without the title's ray tracing: an estimate of indirect light and of reflections
    LONGROAD_AMBIENT = '0.8'; LONGROAD_AMBIENT_AIR = '1.5'; LONGROAD_AMBIENT_SPECULAR = '1'
    # Pixel programs keep the console's early depth test
    LONGROAD_EARLY_DEPTH = '1'
    # The decal heap's defragmentation and the heat-haze pass are drawn (they were left out, LONGROAD_LEAVE_OUT =
    # '02384a60fda6f2d0,731a39171b568298', while they cost 5.6 ms of GPU a frame and showed smeared blocks): since the
    # exact fold of 2026-12-03 they cost no frame time (night-fid, 2026-12-04) and look right at exhausts (12-05).
    # M0-indexed waterfall loops run as the console runs them, not proven and run once for every lane (Darner de329bf,
    # on in the code; the same picture either way): on an RTX 5080 that cost 2.0 ms a frame at the save's railing view
    # and 3.8 at the yard (night-wf, 2026-12-04, A B B A), and the card is what limits a frame now.
    LONGROAD_MOVREL_WATERFALL = '0'
    # Pipelines the title makes are written down, so `longroad warm` can make them ahead
    LONGROAD_PIPELINE_BOOK = '1'
    # Memory stack (skornuta): unused texture slots given back, old allocators taken anew, small buffers packed
    LONGROAD_SLOT_EVICT = '1'
    LONGROAD_ALLOCATOR_TRIM = '1'
    LONGROAD_BUDGET_PACK = '1'
}
if (-not $SeriesS) {
    if ($Res -eq '1440') { $settings.LONGROAD_NATIVE_1440P = '1' }
    elseif ($Res -eq '1080to1440') { $settings.LONGROAD_RENDER_1080P = '1' }
}
if ($Dlss -ne 'off') {
    # NVIDIA's files: where LONGROAD_STREAMLINE_DIR says, else where Get-NVIDIA-DLSS.cmd puts them.
    $sl = if ($env:LONGROAD_STREAMLINE_DIR) { $env:LONGROAD_STREAMLINE_DIR } else { Join-Path $repo 'nvidia-sdk\Streamline\bin\x64' }
    if (Test-Path (Join-Path $sl 'sl.interposer.dll')) {
        $settings.LONGROAD_DLSS = '1'; $settings.LONGROAD_DLSS_MODE = $Dlss; $settings.LONGROAD_STREAMLINE_DIR = $sl
        if ($FrameGen) { $settings.LONGROAD_FRAMEGEN = '1'; $settings.LONGROAD_FRAMEGEN_X = [string]$timesWanted }
        elseif ($FrameGenReady -and -not $NoFrameGenReady) { $settings.LONGROAD_FRAMEGEN = '1'; $settings.LONGROAD_FRAMEGEN_X = '0' }   # ready, off
        # Frame generation takes 1.5 to 2 GB of the card's memory, which the layer otherwise fills with textures up
        # to nine tenths of its budget (on a 12 GB card it then ran out: no generated frames). On from the start, it
        # is left a fifth of the budget; ready but off, a little less is held back.
        if ($settings.LONGROAD_FRAMEGEN -eq '1') { $settings.LONGROAD_TEXTURE_ROOM_PERCENT = if ($FrameGen) { '80' } else { '86' } }
    } else {
        Write-Host "No NVIDIA files in ${sl}: running without DLSS and frame generation. Get-NVIDIA-DLSS.cmd in the"
        Write-Host "repository folder fetches them from NVIDIA once (about 70 MB); LONGROAD_STREAMLINE_DIR names another folder."
    }
}
# AMD FSR 3 frame generation: made ready as DLSS Frame Generation is (on, or ready and off for the F1 menu).
# auto: the layer uses it only where DLSS Frame Generation does not run; fsr: DLSS Frame Generation is not asked.
if ($FgType -ne 'dlss' -and ($FrameGen -or ($FrameGenReady -and -not $NoFrameGenReady))) {
    $fx = if ($env:LONGROAD_FIDELITYFX_DIR) { $env:LONGROAD_FIDELITYFX_DIR } else { Join-Path $repo 'amd-sdk\FidelityFX\bin' }
    # Asked whatever is here: the layer checks the files and the card, and the start's notice (on the picture for
    # its first 30 s, and in this window) says what runs and why not. On Series X without DLSS it stays off: the
    # title's own upscaling, which it needs, takes the Series S sizes only.
    $settings.LONGROAD_FSR_FRAMEGEN = '1'; $settings.LONGROAD_FIDELITYFX_DIR = $fx
    if (-not (Test-Path (Join-Path $fx 'amd_fidelityfx_framegeneration_dx12.dll'))) {
        Write-Host "No AMD FSR 3 files in ${fx}: Get-AMD-FSR.cmd in the repository's folder fetches them from AMD (about"
        Write-Host '30 MB, once). Needed only on cards without DLSS frame generation, or with FSR 3 chosen in F1.'
    }
    if ($FgType -eq 'fsr') { $settings.Remove('LONGROAD_FRAMEGEN') }
    if (-not $settings.LONGROAD_FRAMEGEN_X) { $settings.LONGROAD_FRAMEGEN_X = if ($FrameGen) { [string]$timesWanted } else { '0' } }
    if (-not $settings.LONGROAD_TEXTURE_ROOM_PERCENT) { $settings.LONGROAD_TEXTURE_ROOM_PERCENT = if ($FrameGen) { '80' } else { '86' } }
}
if ($fpsWanted -gt 0) { $settings.LONGROAD_FRAME_INTERVAL_US = [string][int][math]::Round(1000000 / $fpsWanted) }
foreach ($k in $menu.Keys) {
    if ($k -like 'LONGROAD_MENU_*') { continue }
    if ($menu[$k]) { $settings[$k] = $menu[$k] } else { $settings.Remove($k) }
}
foreach ($k in $More.Keys) { $settings[$k] = $More[$k] }
$console = if ($SeriesS) { 'series-s' } else { 'series-x' }
# For the menu: what it shows as the current choices, where it saves, and how it starts the game again
# (-More is not carried over a restart from the menu).
$settings.LONGROAD_MENU_CONSOLE = $console
$settings.LONGROAD_MENU_RES = $Res
$settings.LONGROAD_MENU_DLSS = if ($settings.LONGROAD_DLSS -eq '1') { $Dlss } else { 'off' }
$settings.LONGROAD_MENU_FRAMEGEN = if ($settings.LONGROAD_FRAMEGEN -eq '1' -or $settings.LONGROAD_FSR_FRAMEGEN -eq '1') { [string]$settings.LONGROAD_FRAMEGEN_X } else { '0' }
$settings.LONGROAD_MENU_FG_TYPE = $FgType
$settings.LONGROAD_MENU_FPS = [string]$fpsWanted
$settings.LONGROAD_MENU_FILE = $menuFile
# A launcher in front of this one (play-longroad.ps1) gives its own way back in -More, so a restart (the first
# start's warm-up, the F1 menu's SAVE AND RESTART) keeps the choices it made for the card.
if (-not $More.ContainsKey('LONGROAD_MENU_PLAY')) {
    $settings.LONGROAD_MENU_PLAY = $MyInvocation.MyCommand.Path
    $settings.LONGROAD_MENU_ARGS = "-Exe '$($Exe -replace "'", "''")' -Build $Build$(if ($FrameGenReady -and -not $NoFrameGenReady) { ' -FrameGenReady' })"
}

$longroad = Join-Path $repo "target\$Build\longroad.exe"
if (-not (Test-Path $longroad)) {
    # Not built yet: built here, once.
    if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) { Write-Host "No $longroad, and no cargo to build it with: install Rust (README), then start this again."; return }
    Write-Host 'Building the layer (a few minutes the first time) ...'
    Push-Location $repo
    try {
        if ($Build -eq 'diag') { cargo build --locked --profile diag -p longroad --features diagnostics }
        else { cargo build --release --locked -p longroad }
    } finally { Pop-Location }
    if (-not (Test-Path $longroad)) { Write-Host "The build did not make $longroad."; return }
}
if (-not (Test-Path -LiteralPath $Exe)) { Write-Host "No $Exe."; return }
# Switches left over in this window are cleared; path settings stay (longroad.toml gives them otherwise).
$paths = 'LONGROAD_CONFIG', 'LONGROAD_GAME_DIR', 'LONGROAD_CACHE_DIR', 'LONGROAD_DATA_DIR', 'LONGROAD_STREAMLINE_DIR', 'LONGROAD_FIDELITYFX_DIR'
Get-ChildItem Env:LONGROAD_* -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin $paths } | ForEach-Object { Remove-Item "Env:$($_.Name)" }
foreach ($k in $settings.Keys) { Set-Item "Env:$k" $settings[$k] }

$logs = Join-Path $env:LOCALAPPDATA 'longroad\logs'; New-Item -ItemType Directory -Force $logs | Out-Null
$log = Join-Path $logs ('longroad-nvidia-{0:yyyyMMdd-HHmmss}.log' -f (Get-Date))
$writer = [IO.StreamWriter]::new($log, $false, [Text.UTF8Encoding]::new($false)); $writer.AutoFlush = $true
$writer.WriteLine("# console=$console build=$Build preload=$preload switches: " + (($settings.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ' '))
Write-Host "Log: $log"
Push-Location $repo   # longroad.toml is read from here
try {
    if ($preload -and -not $preloadConsole) {
        # The warm-up in a window of its own (scripts\preload-window.ps1): its stages, progress, time so far and
        # time left. It inherits this start's switches (the translations depend on them) and writes its lines
        # to a log of its own beside this one. Closed without "Start the game", the game is not started.
        $began = Get-Date
        $preloadLog = $log -replace '\.log$', '-preload.log'
        Write-Host "Warming up in its own window (log: $preloadLog)."
        $w = Start-Process powershell.exe -Wait -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA',
            '-File', "`"$(Join-Path $PSScriptRoot 'preload-window.ps1')`"", '-Exe', "`"$longroad`"",
            '-GameDir', "`"$([IO.Path]::GetDirectoryName($Exe))`"", '-Log', "`"$preloadLog`"")
        $said = 'Warm-up window closed after {0:N1} min ({1}).' -f ((Get-Date) - $began).TotalMinutes, $(if ($w.ExitCode -eq 0) { 'starting the game' } else { 'game not started' })
        $writer.WriteLine("# $said (lines: $preloadLog)"); Write-Host $said
        if ($w.ExitCode -ne 0) { $writer.Dispose(); return }
    } elseif ($preload) {
        # LONGROAD_PRELOAD_CONSOLE=1: the warm-up's lines here instead, for scripts. Its lines go to the log too.
        Write-Host 'Preloading shaders before the game starts. This takes a while (see the lines below).'
        $began = Get-Date
        # (Split-Path -LiteralPath with -Parent: no such parameter set in Windows PowerShell 5.1.)
        & $longroad preload ([IO.Path]::GetDirectoryName($Exe)) 2>&1 | ForEach-Object { $line = "$_"; $writer.WriteLine("# preload: $line"); $line }
        $how = if ($LASTEXITCODE -eq 0) { 'done' } else { "ended with code $LASTEXITCODE" }
        $said = 'Preload {0} after {1:N1} min. Starting the game.' -f $how, ((Get-Date) - $began).TotalMinutes
        $writer.WriteLine("# $said"); Write-Host $said
    }
}
finally { Pop-Location }
Push-Location $repo
try { & $longroad run $Exe --console $console --execute 2>&1 | ForEach-Object { $line = "$_"; $writer.WriteLine($line); $line } }
finally { Pop-Location; $writer.Dispose() }
