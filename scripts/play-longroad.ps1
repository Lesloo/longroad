<#
.SYNOPSIS
    Starts your own copy of the game with longroad: it looks at your PC (NVIDIA, AMD or Intel graphics), picks the
    settings that fit it, shows them, and starts the game. Double-click Play-Longroad.cmd, or run this script.

.DESCRIPTION
    What it picks from your hardware (every choice can be overridden with the switches below):
      - Graphics: the card with the most memory of its own (laptops have two). -Gpu picks another vendor's.
      - Ray tracing: on where the card has DXR 1.1 hardware: NVIDIA RTX, AMD Radeon RX 6000/7000/9000, Intel Arc.
        Off otherwise (the game's stand-in light).
      - Upscaler: DLSS Quality on NVIDIA when NVIDIA's files are there (Get-NVIDIA-DLSS.cmd fetches them once);
        the game's own upscaler on AMD and Intel (DLSS is NVIDIA's only).
      - Frame generation (with -FrameGen): DLSS 2x on RTX 40/50; AMD's FSR 3 on other cards with the Series S
        profile (Get-AMD-FSR.cmd fetches AMD's files once).
      - Console profile: Series X (2560x1440) on cards with 10 GB of video memory or more; Series S (lighter,
        softer) under 10 GB. The Series X profile does not fit an 8 GB card.
      - Memory: the texture settings longroad was measured with on cards over 12 GB; lighter handling on smaller ones.
      - Processor: on a CPU with two dies (Ryzen 9: two L3 caches) longroad's own threads go to the die the game
        uses least; on one-die CPUs that is left out.
      - Frames: capped at 30 (the game's world runs too fast above 30).
    In the game: F1 opens the settings menu, F3 the numbers panel. What F1 saves (longroad-settings.txt) is applied
    at every start, over these choices; delete that file to go back to them.

.PARAMETER Exe
    The game's game_scarlett_master.exe. Not needed if longroad.toml names your game folder (game_dir).
.PARAMETER Gpu
    Auto (default), Nvidia, Amd or Intel: which kind of card to set up for (and, with two cards, which to use).
.PARAMETER NoRt
    Ray tracing off: the game's stand-in light instead (a little faster; same settings otherwise).
.PARAMETER Console
    Auto (default), SeriesX or SeriesS.
.PARAMETER Dlss
    Auto (default: Quality on NVIDIA), Quality, Balanced, Performance, DLAA or Off (the game's own upscaler).
.PARAMETER Output
    1440 (default: 2560x1440) or 4K (3840x2160 output).
.PARAMETER Lab
    The PortWatch Lab's test rule in one switch: 4K output, a 2560x1440 scene (DLSS Quality on NVIDIA, the game's
    own upscaler elsewhere), no frame generation.
.PARAMETER FrameGen
    Frame generation, 2x (see above). Smoother picture; the game still reacts at the rendered rate.
.PARAMETER Fps
    The frame cap (default 30). Above 30 the game's world runs too fast.
.PARAMETER Preload
    The warm-up first, in a window that shows its progress: every shader and every pipeline this PC has seen are
    made before the game starts (minutes; later starts are smoother).
.PARAMETER Check
    Only shows what it found and what it would start with; starts nothing.
.PARAMETER Build
    release (default) or diag (the diagnostics build: slower, for bug reports).
.PARAMETER More
    Extra LONGROAD_ switches, e.g. -More @{ LONGROAD_WATER_LIGHT = '0' }.

.EXAMPLE
    .\scripts\play-longroad.ps1
    Picks everything from your PC and longroad.toml and starts the game.
.EXAMPLE
    .\scripts\play-longroad.ps1 -Check
    Shows what it found and what it would do.
.EXAMPLE
    .\scripts\play-longroad.ps1 -Preload
    Warms up first (with a progress window), then plays.
.EXAMPLE
    .\scripts\play-longroad.ps1 -Lab
    The PortWatch Lab's rule, for Lab reports.
#>
param(
    [string]$Exe,
    [ValidateSet('Auto', 'Nvidia', 'Amd', 'Intel')][string]$Gpu = 'Auto',
    [switch]$NoRt,
    [ValidateSet('Auto', 'SeriesX', 'SeriesS')][string]$Console = 'Auto',
    [ValidateSet('Auto', 'Quality', 'Balanced', 'Performance', 'DLAA', 'Off')][string]$Dlss = 'Auto',
    [ValidateSet('1440', '4K')][string]$Output = '1440',
    [switch]$Lab,
    [switch]$FrameGen,
    [ValidateRange(10, 1000)][int]$Fps = 30,
    [switch]$Preload,
    [switch]$Check,
    [ValidateSet('release', 'diag')][string]$Build = 'release',
    [switch]$SeriesS,
    [hashtable]$More = @{},
    # For trying the choices for another card on this PC: 'name,GB', e.g. 'AMD Radeon RX 9070 XT,16'.
    [string]$TestCard
)
$repo = Split-Path $PSScriptRoot -Parent

function Say([string]$label, [string]$text, [string]$color = 'Gray') {
    Write-Host ('  {0,-14}' -f $label) -NoNewline -ForegroundColor DarkGray
    Write-Host $text -ForegroundColor $color
}
function Stop-With([string[]]$lines) {
    Write-Host ''
    foreach ($l in $lines) { Write-Host "  $l" -ForegroundColor Yellow }
    Write-Host ''
    exit 1
}

# ---- What this PC has --------------------------------------------------------------------------------------
# Every display adapter's own record (its name, vendor and memory; Win32_VideoController's AdapterRAM stops at 4 GB).
$adapters = @()
$class = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
foreach ($k in Get-ChildItem $class -ErrorAction SilentlyContinue) {
    $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
    if (-not $p -or -not $p.DriverDesc -or $p.DriverDesc -match 'Basic Display|Basic Render|Remote|Virtual|Meta|Parsec|Hyper-V') { continue }
    $ven = "$($p.MatchingDeviceId)".ToLower()
    $vendor = if ($ven -match 'ven_10de' -or $p.DriverDesc -match 'NVIDIA') { 'Nvidia' }
              elseif ($ven -match 'ven_1002' -or $p.DriverDesc -match 'AMD|Radeon') { 'Amd' }
              elseif ($ven -match 'ven_8086' -or $p.DriverDesc -match 'Intel') { 'Intel' } else { 'Other' }
    $mem = 0.0; if ($p.'HardwareInformation.qwMemorySize') { $mem = [math]::Round([double]$p.'HardwareInformation.qwMemorySize' / 1GB, 1) }
    $adapters += [pscustomobject]@{ Name = $p.DriverDesc.Trim(); Vendor = $vendor; VramGb = $mem }
}
# Only adapters Windows has running (the class key keeps records of removed cards too).
$running = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.Trim() })
$present = @($adapters | Where-Object { $running -contains $_.Name })
if ($present.Count -gt 0) { $adapters = $present }
if ($TestCard) {
    $n, $gb = $TestCard -split ',', 2
    $v = if ($n -match 'NVIDIA|GeForce|RTX') { 'Nvidia' } elseif ($n -match 'AMD|Radeon') { 'Amd' } elseif ($n -match 'Intel|Arc') { 'Intel' } else { 'Other' }
    $adapters = @([pscustomobject]@{ Name = "$n (test)"; Vendor = $v; VramGb = [double]$gb })
}
$gpuWhy = 'detected'
$pick = if ($Gpu -ne 'Auto') { $gpuWhy = 'asked for'; $adapters | Where-Object Vendor -eq $Gpu | Sort-Object VramGb -Descending | Select-Object -First 1 }
        else { $adapters | Sort-Object VramGb -Descending | Select-Object -First 1 }
if (-not $pick) {
    if ($Gpu -ne 'Auto') { $pick = [pscustomobject]@{ Name = "no $Gpu card found (set up as one anyway)"; Vendor = $Gpu; VramGb = 0.0 } }
    else { $pick = [pscustomobject]@{ Name = 'unknown'; Vendor = 'Other'; VramGb = 0.0 } }
}
$cardName = $pick.Name; $vendor = $pick.Vendor; $vramGb = $pick.VramGb
$vendorName = @{ Nvidia = 'NVIDIA'; Amd = 'AMD'; Intel = 'Intel'; Other = 'unknown' }[$vendor]
if ($vendor -eq 'Nvidia' -and -not $TestCard -and (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) {
    $mb = "$(& nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>$null | Select-Object -First 1)".Trim()
    if ($mb -match '^\d+$') { $vramGb = [math]::Round([double]$mb / 1024, 1) }
}
# DXR 1.1 hardware (what the game's ray tracing needs here), and the NVIDIA generation for frame generation.
$generation = 0
if ($cardName -match 'RTX\s*(\d)0\d0') { $generation = [int]$Matches[1] }
$rtCard = switch ($vendor) {
    'Nvidia' { $cardName -match 'RTX' }
    'Amd' { $cardName -match 'RX\s*(6|7|9)\d{3}|Radeon\s*(680M|780M|880M|890M)' }
    'Intel' { $cardName -match 'Arc' }
    default { $false }
}

# The processor: name, cores, and how many L3 caches (one per die on a Ryzen with two CCDs).
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$cpuName = $cpu.Name.Trim()
$cores = (Get-CimInstance Win32_Processor | Measure-Object -Property NumberOfCores -Sum).Sum
if (-not ('LongroadCpu' -as [type])) { Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class LongroadCpu {
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetLogicalProcessorInformationEx(int relationship, IntPtr buffer, ref uint length);
    // Level-3 caches (RelationCache = 2; CACHE_RELATIONSHIP.Level is the byte after Relationship and Size).
    public static int L3Caches() {
        uint length = 0;
        GetLogicalProcessorInformationEx(2, IntPtr.Zero, ref length);
        if (length == 0) return 0;
        IntPtr buffer = Marshal.AllocHGlobal((int)length);
        try {
            if (!GetLogicalProcessorInformationEx(2, buffer, ref length)) return 0;
            int count = 0; long at = 0;
            while (at < length) {
                IntPtr p = new IntPtr(buffer.ToInt64() + at);
                int relationship = Marshal.ReadInt32(p), size = Marshal.ReadInt32(p, 4);
                if (size <= 0) break;
                if (relationship == 2 && Marshal.ReadByte(p, 8) == 3) count++;
                at += size;
            }
            return count;
        } finally { Marshal.FreeHGlobal(buffer); }
    }
}
'@ }
$dies = [LongroadCpu]::L3Caches()
$ramGb = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)

# ---- The game, the build, NVIDIA's and AMD's files ---------------------------------------------------------
$toml = if ($env:LONGROAD_CONFIG) { $env:LONGROAD_CONFIG } else { Join-Path $repo 'longroad.toml' }
if (-not $Exe) {
    if (-not (Test-Path $toml)) {
        Stop-With @('No longroad.toml yet. In this folder:', '  copy longroad.example.toml longroad.toml',
                    "then open it and set game_dir to your game's folder (outside this repository).")
    }
    $line = Select-String -Path $toml -Pattern "^\s*game_dir\s*=\s*['`"]([^'`"]+)['`"]" | Select-Object -First 1
    if (-not $line) { Stop-With @('longroad.toml has no game_dir line: set it to your game''s folder.') }
    $Exe = Join-Path $line.Matches[0].Groups[1].Value 'game_scarlett_master.exe'
}
if (-not (Test-Path -LiteralPath $Exe)) {
    Stop-With @("The game is not at: $Exe", 'Check game_dir in longroad.toml (the folder holding game_scarlett_master.exe), or pass -Exe.')
}
$longroad = Join-Path $repo "target\$Build\longroad.exe"
$streamline = if ($env:LONGROAD_STREAMLINE_DIR) { $env:LONGROAD_STREAMLINE_DIR } else { Join-Path $repo 'nvidia-sdk\Streamline\bin\x64' }
$dlssFiles = Test-Path (Join-Path $streamline 'sl.interposer.dll')
$fidelityfx = if ($env:LONGROAD_FIDELITYFX_DIR) { $env:LONGROAD_FIDELITYFX_DIR } else { Join-Path $repo 'amd-sdk\FidelityFX\bin' }
$fsrFiles = [bool](Get-ChildItem $fidelityfx -Filter '*.dll' -ErrorAction SilentlyContinue | Select-Object -First 1)

# ---- The choices -----------------------------------------------------------------------------------------------
$notes = New-Object System.Collections.Generic.List[string]
$rt = $rtCard -and -not $NoRt
if (-not $rtCard -and -not $NoRt) { $notes.Add("Ray tracing needs DXR 1.1 hardware (NVIDIA RTX, AMD RX 6000 or newer, Intel Arc): off on $cardName.") }
if ($rt -and $vendor -ne 'Nvidia') { $notes.Add("Ray tracing on $vendorName cards is new in longroad: if it is slow or looks wrong, -NoRt, and please report it.") }
if ($vendor -eq 'Other') { $notes.Add('Graphics card not recognised: set up without DLSS and ray tracing (-Gpu picks a vendor).') }

if ($SeriesS) { $Console = 'SeriesS' }
if ($Lab) {
    $Console = 'SeriesX'; $Output = '4K'; $consoleLab = $true
    $Dlss = if ($vendor -eq 'Nvidia') { 'Quality' } else { 'Off' }
    if ($FrameGen) { $notes.Add('-Lab: frame generation stays off (the Lab''s rule).'); $FrameGen = $false }
}
$consoleWhy = ''
if ($Console -eq 'Auto') {
    if ($vramGb -gt 0 -and $vramGb -lt 10) {
        $Console = 'SeriesS'; $consoleWhy = "under 10 GB of video memory ($vramGb GB)"
    } else {
        $Console = 'SeriesX'; $consoleWhy = if ($vramGb -gt 0) { "$vramGb GB of video memory" } else { 'video memory unknown' }
    }
} elseif ($consoleLab) { $consoleWhy = 'the Lab''s rule' } else { $consoleWhy = 'asked for' }
if ($Console -eq 'SeriesX' -and $vramGb -gt 0 -and $vramGb -lt 10) {
    $notes.Add("Series X on $vramGb GB: it needs about 9.5 GB at 4K output; expect stutter and missing textures.")
}
if ($Console -eq 'SeriesS' -and $Output -eq '4K') { $notes.Add('Series S makes its own output size: -Output 4K is for Series X.') }

$dlssWhy = ''
if ($vendor -ne 'Nvidia') {
    if ($Dlss -notin 'Auto', 'Off') { $notes.Add('DLSS is NVIDIA''s only: the game''s own upscaler instead.') }
    $Dlss = 'Off'; $dlssWhy = "DLSS is NVIDIA's; on $vendorName the game's own"
} elseif (-not $dlssFiles) {
    if ($Dlss -ne 'Off') { $notes.Add('No DLSS files yet: run Get-NVIDIA-DLSS.cmd in this folder once (NVIDIA''s own files, about 70 MB).') }
    $Dlss = 'Off'; $dlssWhy = 'no DLSS files'
} elseif ($Dlss -eq 'Auto') { $Dlss = 'Quality'; $dlssWhy = 'default' } else { $dlssWhy = 'asked for' }
if ($Lab -and $vendor -ne 'Nvidia') { $dlssWhy = 'the Lab''s rule: the game''s own upscaler at 4K output' }

$fgType = 'auto'; $fgWhat = 'off'
if ($FrameGen) {
    if ($vendor -eq 'Nvidia' -and $generation -ge 4 -and $Dlss -ne 'Off') { $fgType = 'dlss'; $fgWhat = 'DLSS 2x' }
    elseif ($Console -eq 'SeriesS') {
        if ($fsrFiles) { $fgType = 'fsr'; $fgWhat = 'AMD FSR 3, 2x' }
        else { $notes.Add('FSR 3 frame generation needs AMD''s files: run Get-AMD-FSR.cmd in this folder once. Left off.'); $FrameGen = $false }
    } else {
        $notes.Add($(if ($vendor -eq 'Nvidia') { 'DLSS frame generation needs an RTX 40 or 50 card and DLSS on; FSR 3 frame generation here needs -Console SeriesS. Left off.' }
                     else { 'FSR 3 frame generation works here with the Series S profile only (-Console SeriesS). Left off.' }))
        $FrameGen = $false
    }
}

# longroad's settings (measured on an RTX 5080, Ryzen 9 5950X, 48 GB; the same on every card unless said).
$set = @{
    # Guarded textures nothing wrote are hashed every 64th frame, not every 8th.
    LONGROAD_TEXTURE_HASH_EVERY = '64'
    # Prepare the next submission while the last is sent.
    LONGROAD_SUBMIT_SPLIT = '1'; LONGROAD_OFF_LINE = '1'
    # The game's write faults handled beside the guards (if white screens appear, remove these three).
    LONGROAD_FAULT_UNLOCKED = '1'; LONGROAD_STORE_BESIDE = '1'; LONGROAD_COPY_BESIDE = '1'
    # Pipelines: wait at most 30 ms for one, 12 makers at normal priority; the card not kept awake.
    LONGROAD_PIPELINE_WAIT_MS = '30'; LONGROAD_PIPELINE_LOWEST = '0'; LONGROAD_PIPELINE_WORKERS = '12'; LONGROAD_PIPELINE_SLOW = '0'
    LONGROAD_CARD_AWAKE = '0'; LONGROAD_PASSES_HOT = '1'; LONGROAD_HELPER_PRIORITY = '1'
    # Water tiles with local lights (a car's own lights) lit as plain water tiles, as foxhound does: with it off
    # the shallows and banks beside water near the car went black.
    LONGROAD_WATER_LOCAL_PLAIN = '1'
}
$memoryWhy = ''
# Slot eviction on every card, as `longroad play` has it: textures left unused are given back when the card is full
# (it weighs the card's use less the texture blocks' free bytes). It cannot take textures that shaders pick by index,
# nearly all of this title's (batch 3: 27,121 of 27,135 idle textures), so on its own it does not end black textures
# on a full card; it was off on big cards over a stall that was never reproduced (fps the same on and off).
$set.LONGROAD_SLOT_EVICT = '1'
# Windows outside buffers in card memory the CPU maps (while a fifth of the budget is free), and back lists of thin
# recordings take a host list only when a recording begins, with at most 192 kept idle: 2.3-2.8 GB less of the PC's
# memory, the same speed, and on a full card no more of its memory (batches 4-6, 2026-12-02).
$set.LONGROAD_WINDOWS_BAR_MB = '4096'; $set.LONGROAD_LAZY_BACKS = '1'; $set.LONGROAD_LIST_POOL_MOST = '192'
# Texture park with moves (ported from TrustNo1/Darner): on a full card a texture that would wait (gray, black before)
# is made whole in the PC's memory, idle copies move there and used ones come back. It acts only when the card is
# full. Park batch 1 (2026-12-03, a 16 GB card with 2.5 GB held): 0 textures held back instead of ~42,000 per 5 s,
# average fps -6 %, 1% lows the same, VRAM -0.7 GB, 1.5-2 GB more of the PC's memory. `auto`: only on cards with at most
# 12 GB of their own (the game decides from the card), where the card runs out; on bigger ones it would mostly cost
# the PC's memory, the Lab's weakest figure for longroad (35+ GB against Darner's 21, 2026-12-03).
$set.LONGROAD_TEX_PARK = 'auto'
# Windows in the PC's memory held tile by tile (ported from TrustNo1/Darner, whose page buffers are on by default):
# only the 64 KiB tiles whose bytes are not all zeros take memory. Page-window batches 1-2 (2026-12-03): 0.2-1.1 GB
# less private memory and up to 1 GB less shared, fps the same or better; a card under tiled resources tier 2 keeps
# windows whole.
$set.LONGROAD_PAGE_WINDOWS = '1'
if ($vramGb -gt 12.5) {
    # Texture streaming for cards over 12 GB.
    $set.LONGROAD_TEXSPK_PASS_MS = '16'; $set.LONGROAD_TEXTURE_CATCHUP = '1'; $set.LONGROAD_TEXTURE_STAGE_MS = '24'
    $set.LONGROAD_TEXTURE_ROOM_PERCENT = '90'
    $memoryWhy = 'textures kept on the card (over 12 GB)'
    if ($vendor -eq 'Nvidia') {
        # The title's graphics heap as watched private memory with a write-only twin on the card (174 MB of it):
        # with list hold and 8 list threads, 34-35 ms a frame at the save's railing view against main's 46-49,
        # level over 35 minutes standing (night-soak, 2026-12-05, RTX 5080 16 GB). Measured on NVIDIA over 12 GB.
        $set.LONGROAD_HEAP_TWIN = '1'
        $memoryWhy += ', the graphics heap twinned on the card'
    }
} else {
    $memoryWhy = 'lighter memory handling (12 GB or less)'
}
if ($vendor -eq 'Nvidia') {
    # A list holds what its tables' views show, not each slot (night-hold, 2026-12-04: -1.2 ms at the railing,
    # -2.0 at the yard, picture the same). Measured on NVIDIA.
    $set.LONGROAD_LIST_KEEPS = '1'
    # The console's float max/min, legacy product and med3 written as the card's own instructions where the card gives
    # the same bits (from HUAXIANs/VIctory-RTX): A B B A standing with RT on, 4K DLSS Quality (night-float, 2026-12-05):
    # 26.2 fps against 23.5, 1% low 10.3 against 8.7, GPU 34.1 ms a frame against 37.1, the same picture; the bit test
    # on the RTX 5080 gave 0 of 2,925 cases different. A new shader cache key: the shaders are made again once.
    $set.LONGROAD_HOST_FLOAT = '1'
}
$cpuWhy = ''
if ($dies -ge 2) {
    # Our threads and the driver's on the die the game uses least (after KyleS98/VIctory-Neo's own-CPUs switch;
    # measured on a Ryzen 9 5950X), with 8 list translators: they beat 6 at every view (night-thin, 2026-12-04:
    # yard 21.1-21.5 fps against 18.8-18.9).
    $set.LONGROAD_OTHER_LLC = '1'; $set.LONGROAD_THIN_THREADS = '8'
    $cpuWhy = "$dies dies: longroad's threads on the second"
} else {
    $cpuWhy = if ($dies -eq 1) { 'one die: threads left as they are' } else { 'layout unknown: threads left as they are' }
}
if ($rt) {
    # Hardware ray tracing (DXR 1.1): the game's own ray-traced light, no stand-in ambient light.
    $set.LONGROAD_HW_RT = '1'; $set.LONGROAD_AMBIENT = '0'
}
# What longroad-settings.txt holds (what the F1 menu saved, and any switch added there by hand) goes over this
# script's own choices above, as `longroad play` does it (play.rs settings: its defaults, then the file, then --set).
# launch.ps1 applies the file first and -More (all of $set) after it, so until 2026-12-05 every switch set here won
# over the file: a tester's LONGROAD_TEX_PARK=0, the way around the park's start failure on 12 GB cards, was undone
# at every start, as was the F1 menu's LIGHT ESTIMATE with ray tracing on. An empty value unsets the switch. -More
# given to this script still goes over the file.
$savedFile = Join-Path $repo 'longroad-settings.txt'
$savedOver = [System.Collections.Generic.List[string]]::new()
if (Test-Path -LiteralPath $savedFile) {
    foreach ($line in Get-Content -LiteralPath $savedFile) {
        if ($line -notmatch '^\s*(LONGROAD_[A-Z0-9_]+)\s*=(.*)$' -or $Matches[1] -like 'LONGROAD_MENU_*') { continue }
        $k = $Matches[1]; $v = $Matches[2].Trim()
        if ($set.ContainsKey($k) -and "$($set[$k])" -ne $v) { $savedOver.Add("$k=$(if ($v) { $v } else { '(unset)' })") }
        if ($v) { $set[$k] = $v } else { $set.Remove($k) }
    }
}
foreach ($k in $More.Keys) { $set[$k] = $More[$k] }
if ($ramGb -lt 24) { $notes.Add("$ramGb GB of RAM: the game itself uses 25-30 GB here; expect paging. Close other programs.") }
elseif ($ramGb -lt 32) { $notes.Add("$ramGb GB of RAM: close other programs first (the game uses 25-30 GB).") }

# ---- What it found and what it will do -------------------------------------------------------------------------
$res = if ($Output -eq '4K') { '4k' } else { '1440' }
$scene = if ($Console -eq 'SeriesS') { 'Series S' } elseif ($Output -eq '4K') { '3840x2160 output' } else { '2560x1440' }
Write-Host ''
Write-Host '  longroad' -ForegroundColor Cyan
Write-Host ''
Say 'Graphics card' ("$cardName" + $(if ($vramGb -gt 0) { ", $vramGb GB" } else { '' }) + " ($vendorName, $gpuWhy)")
Say 'Processor' "$cpuName ($cores cores, $cpuWhy)"
Say 'Memory' "$ramGb GB"
Say 'Game' $Exe
Write-Host ''
Say 'Ray tracing' $(if ($rt) { 'ON (DXR 1.1 hardware)' } else { 'off (stand-in light)' }) $(if ($rt) { 'Green' } else { 'Gray' })
Say 'Console' "$Console, $scene ($consoleWhy)"
Say 'Upscaler' $(if ($Dlss -eq 'Off') { "the game's own ($dlssWhy)" } else { "DLSS $Dlss ($dlssWhy)" })
Say 'Frame gen' $fgWhat
Say 'Frame cap' "$Fps fps"
Say 'Textures' $memoryWhy
if ($Lab) { Say 'Lab rule' '3840x2160 output, 2560x1440 scene, no frame generation' 'Green' }
if ($Preload) { Say 'Warm-up' 'first, in a window with its progress' }
# How the game starts again: the first start of a new longroad.exe restarts by itself after its warm-up, and the
# F1 menu's SAVE AND RESTART starts it again. That restart went through launch.ps1 alone, which clears every
# switch and knows nothing of the choices made here: a tester's RTX 5070 Ti came back from it without ray tracing
# (2026-12-02). So it comes back through this script with the same switches. Left out: -Preload (the F1 menu's
# PRELOAD SHADERS asks for it with LONGROAD_PRELOAD=1, which launch.ps1 reads) and -Check.
$again = [System.Collections.Generic.List[string]]::new()
$again.Add("-Exe '$($Exe -replace "'", "''")'")
foreach ($k in $PSBoundParameters.Keys) {
    if ($k -in 'Exe', 'Preload', 'Check') { continue }
    $v = $PSBoundParameters[$k]
    if ($v -is [System.Management.Automation.SwitchParameter]) { if ($v.IsPresent) { $again.Add("-$k") } }
    elseif ($v -is [hashtable]) {
        $pairs = $v.GetEnumerator() | ForEach-Object { "$($_.Key) = '$("$($_.Value)" -replace "'", "''")'" }
        $again.Add("-$k @{ $($pairs -join '; ') }")
    }
    else { $again.Add("-$k '$("$v" -replace "'", "''")'") }
}
$set.LONGROAD_MENU_PLAY = $MyInvocation.MyCommand.Path
$set.LONGROAD_MENU_ARGS = $again -join ' '
Say 'Restarts' 'through this script, with the same choices (warm-up restart, F1 SAVE AND RESTART)'
if (Test-Path (Join-Path $repo 'longroad-settings.txt')) {
    Say 'F1 menu' 'your saved F1 choices apply on top (longroad-settings.txt)'
    if ($savedOver.Count) { Say 'Saved over' ($savedOver -join ', ') }
}
foreach ($n in $notes) { Write-Host "  ! $n" -ForegroundColor Yellow }
Write-Host ''
if ($Check) { Write-Host '  (-Check: nothing started)'; Write-Host ''; exit 0 }

# ---- Build if needed, then start --------------------------------------------------------------------------------
if (-not (Test-Path $longroad)) {
    if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
        Stop-With @('No build yet, and no Rust found. Install Rust (https://rustup.rs), then start this again.')
    }
    Write-Host '  Building longroad (several minutes the first time) ...' -ForegroundColor Cyan
    Push-Location $repo
    try {
        if ($Build -eq 'diag') { cargo build --locked --profile diag -p longroad --features 'diagnostics,mimalloc' }
        else { cargo build --release --locked -p longroad --features mimalloc }
    } finally { Pop-Location }
    if (-not (Test-Path $longroad)) { Stop-With @('The build failed: see the messages above.') }
}
if (-not $Preload) {
    Write-Host '  The first start after a build or a driver update is slow for a few minutes while the driver' -ForegroundColor DarkGray
    Write-Host '  compiles the game''s shaders. -Preload warms up first, in a window that shows how far it is.' -ForegroundColor DarkGray
    Write-Host ''
}
$fgArgs = if ($FrameGen) { @{ FrameGen = $true; FrameGenX = 2; FgType = $fgType } } else { @{ NoFrameGenReady = $true } }
& (Join-Path $PSScriptRoot 'launch.ps1') -Exe $Exe -Build $Build -Fps $Fps -More $set -Preload:$Preload `
    -SeriesS:($Console -eq 'SeriesS') -Res $res -Dlss $Dlss.ToLower() @fgArgs
