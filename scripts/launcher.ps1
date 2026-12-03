# The longroad launcher: pick a build, set the options, play. Start it with Launcher.cmd (in the repository's folder).
#
# Builds: this checkout and every git worktree of it (`git worktree add ..\longroad-pushed origin/main` gives a second
# one, e.g. the latest pushed code beside a working copy with changes). Each is labelled from git: "Pushed build" when
# it matches GitHub, "Dev build" when it has changes not committed or commits not pushed.
# Before a start the chosen build is brought up to date (cargo build, a few seconds when nothing changed), then
# scripts\play-longroad.ps1 of that build starts the game with the options below.
# Shared by every build: the config (longroad.toml in this checkout: your game folder, your saves) and NVIDIA's/AMD's
# files (nvidia-sdk, amd-sdk in this checkout, if the build has none of its own). Each build has its own cache
# (<cache_dir>\<folder>, or %LOCALAPPDATA%\longroad\cache\<folder>), and on a card other than NVIDIA's one of its own
# again (<folder>-amd): pipeline libraries are the driver's, and translations depend on the card.
# Choices are kept in %LOCALAPPDATA%\longroad\launcher.json. An icon of your own: %LOCALAPPDATA%\longroad\launcher.ico.
# -Snapshot <file.png>: the window drawn into a picture and not shown (for the README).
param([string]$Snapshot)
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$repo = Split-Path $PSScriptRoot -Parent
$lrHome = Join-Path $env:LOCALAPPDATA 'longroad'
New-Item -ItemType Directory -Force $lrHome | Out-Null
$prefsFile = Join-Path $lrHome 'launcher.json'
$gameProcess = 'longroad'

# ---- Colours and fonts ---------------------------------------------------------------------------------------
$C = @{
    Bg = [Drawing.Color]::FromArgb(17, 17, 22); Panel = [Drawing.Color]::FromArgb(30, 30, 38)
    Hover = [Drawing.Color]::FromArgb(40, 40, 52); Line = [Drawing.Color]::FromArgb(54, 54, 68)
    Text = [Drawing.Color]::FromArgb(236, 236, 242); Dim = [Drawing.Color]::FromArgb(150, 150, 166)
    Accent = [Drawing.Color]::FromArgb(238, 88, 128); Accent2 = [Drawing.Color]::FromArgb(150, 92, 236)
    Good = [Drawing.Color]::FromArgb(96, 200, 140); Warn = [Drawing.Color]::FromArgb(240, 180, 80)
}
function New-Font([float]$size, [string]$style = 'Regular', [string]$face = 'Segoe UI') { New-Object Drawing.Font($face, $size, [Drawing.FontStyle]$style) }
$F = @{ Title = New-Font 22 'Bold' 'Segoe UI'; Sub = New-Font 9.5; Caption = New-Font 8.5 'Bold'; Body = New-Font 9.5
        Card = New-Font 11 'Bold'; Small = New-Font 8.5; Play = New-Font 13 'Bold'; Mono = New-Font 9 'Regular' 'Consolas' }

# ---- Saved choices -----------------------------------------------------------------------------------------------
$prefs = [ordered]@{ build = ''; rt = $true; output = '1440'; dlss = 'Auto'; framegen = $false; fps = 30; warm = $false
                     diag = $false; lab = $false; quit = 0; showLog = $false }
if (Test-Path $prefsFile) {
    try { $saved = Get-Content $prefsFile -Raw | ConvertFrom-Json; foreach ($p in $saved.PSObject.Properties) { $prefs[$p.Name] = $p.Value } } catch {}
}
function Save-Prefs { try { $prefs | ConvertTo-Json | Set-Content $prefsFile -Encoding UTF8 } catch {} }

# ---- This PC -----------------------------------------------------------------------------------------------------
function Get-Card {
    $class = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    $running = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.Trim() })
    $best = $null
    foreach ($k in Get-ChildItem $class -ErrorAction SilentlyContinue) {
        $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if (-not $p -or -not $p.DriverDesc -or $p.DriverDesc -match 'Basic Display|Basic Render|Remote|Virtual|Meta|Parsec|Hyper-V') { continue }
        if ($running.Count -and $running -notcontains $p.DriverDesc.Trim()) { continue }
        $gb = 0.0; if ($p.'HardwareInformation.qwMemorySize') { $gb = [math]::Round([double]$p.'HardwareInformation.qwMemorySize' / 1GB) }
        $ven = "$($p.MatchingDeviceId)".ToLower()
        $vendor = if ($ven -match 'ven_10de' -or $p.DriverDesc -match 'NVIDIA') { 'nvidia' } elseif ($ven -match 'ven_1002' -or $p.DriverDesc -match 'AMD|Radeon') { 'amd' } elseif ($ven -match 'ven_8086' -or $p.DriverDesc -match 'Intel') { 'intel' } else { 'other' }
        if (-not $best -or $gb -gt $best.Gb) { $best = [pscustomobject]@{ Name = $p.DriverDesc.Trim(); Gb = $gb; Vendor = $vendor } }
    }
    if (-not $best) { $best = [pscustomobject]@{ Name = 'graphics card not found'; Gb = 0; Vendor = 'other' } }
    # Hardware ray tracing (DXR 1.1): NVIDIA RTX, AMD RX 6000 and newer (and their newer laptop parts), Intel Arc.
    $best | Add-Member Rt ($best.Name -match 'RTX|RX\s?[6-9]\d{3}|Radeon\s?[6-9]\d{2}M|890M|880M|780M|680M|Arc')
    $best
}
$gpu = Get-Card
$ramGb = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
$cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name -replace '\s+', ' ' -replace ' \d+-Core Processor', ''

# ---- Config (longroad.toml of this checkout, shared by every build) ------------------------------------------------
$config = Join-Path $repo 'longroad.toml'
function Get-ConfigPath([string]$key) {
    if (-not (Test-Path $config)) { return $null }
    foreach ($line in Get-Content $config) { if ($line -match "^\s*$key\s*=\s*'([^']*)'") { return $Matches[1] } }
    $null
}

# ---- Builds -------------------------------------------------------------------------------------------------------
function Get-Builds {
    $paths = @()
    if (Get-Command git -ErrorAction SilentlyContinue) {
        $paths = @(git -C $repo worktree list --porcelain 2>$null | Where-Object { $_ -like 'worktree *' } | ForEach-Object { ($_ -replace '^worktree ', '') -replace '/', '\' })
    }
    if (-not $paths) { $paths = @($repo) }
    foreach ($p in $paths) {
        if (-not (Test-Path (Join-Path $p 'scripts\play-longroad.ps1'))) { continue }
        $b = [ordered]@{ Path = $p; Folder = Split-Path $p -Leaf; Sha = ''; Branch = ''; Changed = 0; Ahead = 0; Behind = 0; Up = '' }
        if (Get-Command git -ErrorAction SilentlyContinue) {
            $b.Sha = "$(git -C $p rev-parse --short HEAD 2>$null)".Trim()
            $b.Branch = "$(git -C $p symbolic-ref --short -q HEAD 2>$null)".Trim()
            $b.Changed = @(git -C $p status --porcelain 2>$null).Count
            $up = "$(git -C $p rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>$null)".Trim()
            if (-not $up -and (git -C $p rev-parse --verify -q origin/main 2>$null)) { $up = 'origin/main' }
            if ($up) {
                $b.Up = $up
                $b.Ahead = [int]"$(git -C $p rev-list --count "$up..HEAD" 2>$null)".Trim()
                $b.Behind = [int]"$(git -C $p rev-list --count "HEAD..$up" 2>$null)".Trim()
            }
        }
        $b.Dev = $b.Changed -gt 0 -or $b.Ahead -gt 0
        $b.Kind = if ($b.Dev) { 'Dev build' } else { 'Pushed build' }
        $state = @()
        if ($b.Changed) { $state += "$($b.Changed) file$(if ($b.Changed -ne 1) { 's' }) changed, not committed" }
        if ($b.Ahead) { $state += "$($b.Ahead) commit$(if ($b.Ahead -ne 1) { 's' }) not pushed" }
        if ($b.Behind) { $state += "$($b.Behind) behind $($b.Up) (Update)" }
        if (-not $state -and $b.Up) { $state += "same as $($b.Up)" }
        $exe = Join-Path $p 'target\release\longroad.exe'
        $built = if (Test-Path $exe) { 'built ' + (Get-Item $exe).LastWriteTime.ToString('d MMM HH:mm') } else { 'not built yet (builds on Play)' }
        $where = if ($b.Branch) { "$($b.Branch) @ $($b.Sha)" } else { "@ $($b.Sha)" }
        $b.Detail = (@("$($b.Folder)  ·  $where") + $state + $built) -join '  ·  '
        [pscustomobject]$b
    }
}

# ---- Window --------------------------------------------------------------------------------------------------------
$W = 600
$form = New-Object Windows.Forms.Form
$form.Text = 'longroad'
$form.StartPosition = 'CenterScreen'; $form.FormBorderStyle = 'FixedSingle'; $form.MaximizeBox = $false
$form.BackColor = $C.Bg; $form.ForeColor = $C.Text; $form.Font = $F.Body
# A dark title bar (Windows 10 2004 and newer; ignored elsewhere).
Add-Type -Namespace Longroad -Name Dwm -MemberDefinition '[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr h, int a, ref int v, int s);'
$form.Add_HandleCreated({ $dark = 1; [void][Longroad.Dwm]::DwmSetWindowAttribute($form.Handle, 20, [ref]$dark, 4) })
$iconFile = Join-Path $lrHome 'launcher.ico'
if (Test-Path $iconFile) { try { $form.Icon = New-Object Drawing.Icon($iconFile) } catch {} }
else {
    # A drawn icon: a road running into a sunset.
    $bmp = New-Object Drawing.Bitmap 64, 64
    $g = [Drawing.Graphics]::FromImage($bmp); $g.SmoothingMode = 'AntiAlias'
    $grad = New-Object Drawing.Drawing2D.LinearGradientBrush((New-Object Drawing.Rectangle 0, 0, 64, 64), $C.Accent, $C.Accent2, 90)
    $g.FillEllipse($grad, 2, 2, 60, 60)
    $road = [Drawing.PointF[]]@((New-Object Drawing.PointF 14, 62), (New-Object Drawing.PointF 29, 30), (New-Object Drawing.PointF 35, 30), (New-Object Drawing.PointF 50, 62))
    $g.FillPolygon((New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(30, 30, 40))), $road)
    $g.FillRectangle([Drawing.Brushes]::White, 31, 40, 2, 6); $g.FillRectangle([Drawing.Brushes]::White, 30.5, 52, 3, 8)
    $g.Dispose(); $form.Icon = [Drawing.Icon]::FromHandle($bmp.GetHicon())
}

function Add-Label([string]$text, [int]$x, [int]$y, $font = $F.Body, $color = $C.Text, [int]$width = 0) {
    $l = New-Object Windows.Forms.Label
    $l.Text = $text; $l.Font = $font; $l.ForeColor = $color; $l.BackColor = [Drawing.Color]::Transparent
    $l.Location = New-Object Drawing.Point($x, $y)
    if ($width) { $l.Size = New-Object Drawing.Size($width, ([int]($font.Height * 1.25) + 2)) } else { $l.AutoSize = $true }
    $form.Controls.Add($l); $l
}
function Add-Caption([string]$text, [int]$y) { [void](Add-Label $text.ToUpper() 24 $y $F.Caption $C.Dim) }

# Header: a gradient band with the name.
$header = New-Object Windows.Forms.Panel
$header.Location = New-Object Drawing.Point(0, 0); $header.Size = New-Object Drawing.Size($W, 92)
$header.Add_Paint({
    param($s, $e)
    $r = New-Object Drawing.Rectangle 0, 0, $s.Width, $s.Height
    $brush = New-Object Drawing.Drawing2D.LinearGradientBrush($r, [Drawing.Color]::FromArgb(70, 238, 88, 128), [Drawing.Color]::FromArgb(0, 17, 17, 22), 90)
    $e.Graphics.FillRectangle((New-Object Drawing.SolidBrush $C.Bg), $r); $e.Graphics.FillRectangle($brush, $r)
    $e.Graphics.TextRenderingHint = 'AntiAliasGridFit'
    $e.Graphics.DrawString('longroad', $F.Title, (New-Object Drawing.SolidBrush $C.Text), 20, 14)
    $e.Graphics.DrawString('Your own copy of GTA VI, on this PC', $F.Sub, (New-Object Drawing.SolidBrush $C.Dim), 24, 56)
})
$form.Controls.Add($header)

# ---- Build cards ---------------------------------------------------------------------------------------------------
$y = 104
Add-Caption 'Build' $y; $y += 22
$script:builds = @(Get-Builds)
$script:cards = @()
$script:selected = $null
function Select-Build($b) {
    $script:selected = $b
    foreach ($cd in $script:cards) { $cd.Invalidate() }
    if ($b) { $prefs.build = $b.Path }
    if ($script:f1Note) { Update-F1Note $b }
}
$cardTop = $y
foreach ($b in $script:builds) {
    $cardPanel = New-Object Windows.Forms.Panel
    $cardPanel.Location = New-Object Drawing.Point(20, $y); $cardPanel.Size = New-Object Drawing.Size(($W - 40), 62)
    $cardPanel.Cursor = 'Hand'; $cardPanel.Tag = $b
    $cardPanel.Add_Paint({
        param($s, $e)
        $bb = $s.Tag; $on = $script:selected -and $script:selected.Path -eq $bb.Path
        $gr = $e.Graphics; $gr.SmoothingMode = 'AntiAlias'; $gr.TextRenderingHint = 'AntiAliasGridFit'
        $gr.Clear($C.Bg)
        $rect = New-Object Drawing.Rectangle 0, 0, ($s.Width - 1), ($s.Height - 1)
        $gr.FillRectangle((New-Object Drawing.SolidBrush $(if ($on) { $C.Hover } else { $C.Panel })), $rect)
        $gr.DrawRectangle((New-Object Drawing.Pen $(if ($on) { $C.Accent } else { $C.Line }), $(if ($on) { 2 } else { 1 })), $rect)
        $dot = if ($bb.Dev) { $C.Warn } else { $C.Good }
        $gr.FillEllipse((New-Object Drawing.SolidBrush $dot), 14, 15, 10, 10)
        $gr.DrawString($bb.Kind, $F.Card, (New-Object Drawing.SolidBrush $C.Text), 30, 9)
        $gr.DrawString($bb.Detail, $F.Small, (New-Object Drawing.SolidBrush $C.Dim), (New-Object Drawing.RectangleF 30, 33, ($s.Width - 40), 24))
    })
    $cardPanel.Add_Click({ param($s, $e) Select-Build $s.Tag })
    $form.Controls.Add($cardPanel); $script:cards += $cardPanel
    $y += 70
}
if (-not $script:builds) { [void](Add-Label 'No build found: this launcher belongs in the scripts folder of a longroad checkout.' 24 $y $F.Body $C.Warn); $y += 30 }
$pick = $script:builds | Where-Object Path -eq $prefs.build | Select-Object -First 1
if (-not $pick) { $pick = $script:builds | Select-Object -First 1 }
if ($pick) { Select-Build $pick }

# ---- This PC -------------------------------------------------------------------------------------------------------
$y += 6
Add-Caption 'This PC' $y; $y += 20
$pc = "$($gpu.Name), $($gpu.Gb) GB   ·   $cpu   ·   $ramGb GB RAM"
[void](Add-Label $pc 24 $y $F.Body $C.Text ($W - 48)); $y += 24
$warnings = @()
if (-not $gpu.Rt) { $warnings += 'No hardware ray tracing on this card: ray tracing stays off.' }
if ($gpu.Gb -gt 0 -and $gpu.Gb -le 12) { $warnings += "$($gpu.Gb) GB of video memory: ray tracing off (and if it is still tight, the Series S profile) leave the game more room." }
if ($ramGb -lt 48) { $warnings += "$ramGb GB of RAM: the game itself takes up to ~30 GB; close other programs." }
foreach ($warnText in $warnings) { [void](Add-Label "!  $warnText" 24 $y $F.Small $C.Warn ($W - 48)); $y += 18 }

# ---- Options -------------------------------------------------------------------------------------------------------
$y += 10
Add-Caption 'Options' $y; $y += 22
function Add-Check([string]$text, [int]$x, [int]$yy, [bool]$value, [string]$tip) {
    $cb = New-Object Windows.Forms.CheckBox
    $cb.Text = $text; $cb.Checked = $value; $cb.ForeColor = $C.Text; $cb.BackColor = $C.Bg; $cb.FlatStyle = 'Flat'
    $cb.Location = New-Object Drawing.Point($x, $yy); $cb.AutoSize = $true
    if ($tip) { $tt.SetToolTip($cb, $tip) }
    $form.Controls.Add($cb); $cb
}
function Add-Combo([string[]]$items, [string]$value, [int]$x, [int]$yy, [int]$width) {
    $cmb = New-Object Windows.Forms.ComboBox
    $cmb.DropDownStyle = 'DropDownList'; $cmb.FlatStyle = 'Flat'; $cmb.BackColor = $C.Panel; $cmb.ForeColor = $C.Text
    # Drawn here: a themed drop-down list keeps the system's white face whatever its colours say.
    $cmb.DrawMode = 'OwnerDrawFixed'; $cmb.ItemHeight = 20
    $cmb.Add_DrawItem({
        param($s, $e)
        if ($e.Index -lt 0) { return }
        $hot = ($e.State -band [Windows.Forms.DrawItemState]::Selected) -and -not ($e.State -band [Windows.Forms.DrawItemState]::ComboBoxEdit)
        $e.Graphics.FillRectangle((New-Object Drawing.SolidBrush $(if ($hot) { $C.Accent } else { $C.Panel })), $e.Bounds)
        $e.Graphics.DrawString("$($s.Items[$e.Index])", $s.Font, (New-Object Drawing.SolidBrush $C.Text), ($e.Bounds.X + 4), ($e.Bounds.Y + 2))
    })
    [void]$cmb.Items.AddRange($items); $cmb.SelectedItem = $(if ($items -contains $value) { $value } else { $items[0] })
    $cmb.Location = New-Object Drawing.Point($x, $yy); $cmb.Width = $width
    $form.Controls.Add($cmb); $cmb
}
function Add-Number([int]$value, [int]$min, [int]$max, [int]$x, [int]$yy) {
    $n = New-Object Windows.Forms.NumericUpDown
    $n.Minimum = $min; $n.Maximum = $max; $n.Value = [math]::Max($min, [math]::Min($max, $value))
    $n.BackColor = $C.Panel; $n.ForeColor = $C.Text; $n.BorderStyle = 'FixedSingle'; $n.Width = 64
    $n.Location = New-Object Drawing.Point($x, $yy)
    $form.Controls.Add($n); $n
}
$tt = New-Object Windows.Forms.ToolTip
$col2 = 310
$optRt = Add-Check 'Ray tracing' 24 $y ([bool]$prefs.rt -and $gpu.Rt) 'The game''s own ray-traced light, on DXR 1.1 hardware. Off: its stand-in light, faster.'
$optRt.Enabled = $gpu.Rt
[void](Add-Label 'Resolution' $col2 ($y + 3) $F.Body $C.Dim)
$optOutput = Add-Combo @('1440', '4K') "$($prefs.output)" ($col2 + 110) $y 120
$tt.SetToolTip($optOutput, "The picture's final size (the game window), not the size the scene is drawn at.`nWith DLSS the scene is drawn smaller and upscaled to it: Quality = 2/3 (1440: from 1707x960; 4K: from 2560x1440).`nDLSS off: at 1440 the scene is drawn at 2560x1440 itself; at 4K the game's own upscaler makes it, as on the console.")
$y += 30
$optFg = Add-Check 'Frame generation' 24 $y ([bool]$prefs.framegen) 'DLSS frame generation (RTX 40 and 50). Elsewhere: AMD FSR 3 with the Series S profile.'
[void](Add-Label 'DLSS' $col2 ($y + 3) $F.Body $C.Dim)
$optDlss = Add-Combo @('Auto', 'Quality', 'Balanced', 'Performance', 'DLAA', 'Off') "$($prefs.dlss)" ($col2 + 110) $y 120
$tt.SetToolTip($optDlss, "NVIDIA's upscaler: the scene drawn at Quality 2/3, Balanced 0.58, Performance 1/2 of the resolution; DLAA at the full resolution.`nAuto: Quality on NVIDIA cards with DLSS files, the game's own upscaler elsewhere. Off: the game's own.")
$y += 30
$optWarm = Add-Check 'Warm up first' 24 $y ([bool]$prefs.warm) 'Every shader and the loading pipelines made before the game starts, in a window with its progress.'
[void](Add-Label 'Frame cap (fps)' $col2 ($y + 3) $F.Body $C.Dim)
$optFps = Add-Number ([int]$prefs.fps) 10 240 ($col2 + 110) $y
$y += 30
$optDiag = Add-Check 'Record performance' 24 $y ([bool]$prefs.diag) 'The diagnostics build: a little slower; its log records the frame pacing.'
[void](Add-Label 'Quit after (min)' $col2 ($y + 3) $F.Body $C.Dim)
$optQuit = Add-Number ([int]$prefs.quit) 0 600 ($col2 + 110) $y
$tt.SetToolTip($optQuit, '0: never. Otherwise a countdown in the corner, and the game closes at zero.')
$y += 30
$optLab = Add-Check 'PortWatch Lab rule' 24 $y ([bool]$prefs.lab) '3840x2160 output, a 2560x1440 scene, no frame generation: for Lab reports.'
$optLog = Add-Check 'Show the log window' $col2 $y ([bool]$prefs.showLog) 'The console with the game''s log, instead of minimized.'
$y += 32
# What the game's F1 menu saved for the chosen build (longroad-settings.txt in its folder): it wins over the choices
# above at every start, which is easy to forget.
$script:f1Note = Add-Label '' 24 $y $F.Small $C.Warn ($W - 48)
$script:f1Note.Height = 2 * $F.Small.Height + 6
$y += 2 * $F.Small.Height + 12
function Update-F1Note($b) {
    $file = if ($b) { Join-Path $b.Path 'longroad-settings.txt' } else { $null }
    $saved = @{}
    if ($file -and (Test-Path $file)) {
        foreach ($line in Get-Content $file) { if ($line -match '^\s*LONGROAD_MENU_([A-Z_]+)\s*=(.*)$' -and $Matches[2].Trim()) { $saved[$Matches[1]] = $Matches[2].Trim() } }
    }
    $parts = @()
    if ($saved.CONSOLE) { $parts += $(if ($saved.CONSOLE -eq 'series-s') { 'Series S' } else { 'Series X' }) }
    if ($saved.RES) { $parts += @{ '1440' = 'resolution 1440'; '4k' = 'resolution 4K'; '1080to1440' = '1080 drawn, 1440 shown' }[$saved.RES] }
    if ($saved.DLSS) { $parts += "DLSS $($saved.DLSS)" }
    if ($saved.FRAMEGEN) { $parts += $(if ($saved.FRAMEGEN -eq '0') { 'frame generation off' } else { "frame generation $($saved.FRAMEGEN)x" }) }
    if ($saved.FPS) { $parts += "cap $($saved.FPS) fps" }
    $script:f1Note.Text = if ($parts) { "!  Saved in the game's F1 menu, and used instead of the choices above: $($parts -join ', '). Change them with F1 in the game." } else { '' }
}
Update-F1Note $script:selected
$optLab.Add_CheckedChanged({ $optOutput.Enabled = -not $optLab.Checked; $optFg.Enabled = -not $optLab.Checked })
$optOutput.Enabled = -not $optLab.Checked; $optFg.Enabled = -not $optLab.Checked

# ---- Buttons -------------------------------------------------------------------------------------------------------
function Add-Button([string]$text, [int]$x, [int]$yy, [int]$w, [int]$h, [bool]$primary = $false) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $text; $b.Location = New-Object Drawing.Point($x, $yy); $b.Size = New-Object Drawing.Size($w, $h)
    $b.FlatStyle = 'Flat'; $b.Cursor = 'Hand'
    if ($primary) { $b.BackColor = $C.Accent; $b.ForeColor = [Drawing.Color]::White; $b.FlatAppearance.BorderSize = 0; $b.Font = $F.Play
                    $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(250, 110, 148) }
    else { $b.BackColor = $C.Panel; $b.ForeColor = $C.Text; $b.FlatAppearance.BorderColor = $C.Line; $b.FlatAppearance.MouseOverBackColor = $C.Hover }
    $form.Controls.Add($b); $b
}
$btnPlay = Add-Button 'Play' 20 $y ($W - 40) 50 $true
$y += 60
$bw = [int](($W - 40 - 4 * 8) / 5)
$btnCheck = Add-Button 'Check' 20 $y $bw 32
$btnUpdate = Add-Button 'Update' (20 + ($bw + 8)) $y $bw 32
$btnLogs = Add-Button 'Logs' (20 + 2 * ($bw + 8)) $y $bw 32
$btnSettings = Add-Button 'Settings' (20 + 3 * ($bw + 8)) $y $bw 32
$btnStop = Add-Button 'Stop game' (20 + 4 * ($bw + 8)) $y $bw 32
$btnStop.ForeColor = $C.Accent; $btnStop.FlatAppearance.BorderColor = $C.Accent
$tt.SetToolTip($btnCheck, 'What longroad finds on this PC and would do with these options (starts nothing).')
$tt.SetToolTip($btnUpdate, 'Bring the chosen build up to the latest on GitHub (only one without changes of its own).')
$tt.SetToolTip($btnSettings, 'longroad.toml: where your game and your saves are.')
$y += 44
$status = Add-Label '' 24 $y $F.Small $C.Dim ($W - 48)
$y += 30
$form.ClientSize = New-Object Drawing.Size($W, $y)

# ---- What a start needs ------------------------------------------------------------------------------------------
function Read-Options {
    $prefs.rt = $optRt.Checked; $prefs.output = "$($optOutput.SelectedItem)"; $prefs.dlss = "$($optDlss.SelectedItem)"
    $prefs.framegen = $optFg.Checked; $prefs.fps = [int]$optFps.Value; $prefs.warm = $optWarm.Checked
    $prefs.diag = $optDiag.Checked; $prefs.lab = $optLab.Checked; $prefs.quit = [int]$optQuit.Value; $prefs.showLog = $optLog.Checked
    Save-Prefs
}
# play-longroad.ps1's switches for the options (-Check added by the caller where wanted).
function Get-PlayArgs {
    $a = @()
    if (-not $optRt.Checked) { $a += '-NoRt' }
    if ($optLab.Checked) { $a += '-Lab' } else {
        $a += @('-Output', "$($optOutput.SelectedItem)")
        if ($optFg.Checked) { $a += '-FrameGen' }
    }
    if ("$($optDlss.SelectedItem)" -ne 'Auto') { $a += @('-Dlss', "$($optDlss.SelectedItem)") }
    $a += @('-Fps', "$([int]$optFps.Value)")
    if ($optDiag.Checked) { $a += @('-Build', 'diag') }
    $a
}
# The environment a start of build $b gets: the shared config, a cache of its own, NVIDIA's/AMD's files.
function Set-StartEnvironment($b) {
    Get-ChildItem env: | Where-Object Name -like 'LONGROAD_*' | ForEach-Object { Remove-Item "env:$($_.Name)" }
    if (Test-Path $config) { $env:LONGROAD_CONFIG = $config }
    $base = Get-ConfigPath 'cache_dir'
    if (-not $base) { $base = Join-Path $lrHome 'cache' }
    $env:LONGROAD_CACHE_DIR = Join-Path $base ($b.Folder + $(if ($gpu.Vendor -ne 'nvidia') { "-$($gpu.Vendor)" }))
    foreach ($sdk in @(@('nvidia-sdk\Streamline\bin\x64', 'sl.interposer.dll', 'LONGROAD_STREAMLINE_DIR'), @('amd-sdk\FidelityFX\bin', 'amd_fidelityfx_framegeneration_dx12.dll', 'LONGROAD_FIDELITYFX_DIR'))) {
        $own = Join-Path $b.Path $sdk[0]
        $shared = Join-Path $repo $sdk[0]
        if (-not (Test-Path (Join-Path $own $sdk[1])) -and (Test-Path (Join-Path $shared $sdk[1]))) { Set-Item "env:$($sdk[2])" $shared }
    }
}
# A build's first start has an empty cache: no list of the pipelines the game makes (it is written as the game
# loads), so a warm-up there translates the shaders and builds no pipelines ("0 pipelines known"). The list is the
# title's own (the same for every build), so a new cache gets a copy of the fullest one beside it. The pipelines
# themselves (host-pipelines.bin) and the warm-up's own records are the build's and are not copied.
function Copy-PipelineBook {
    $to = Join-Path $env:LONGROAD_CACHE_DIR 'pipelines'
    if (Test-Path (Join-Path $to 'known-pipelines.bin')) { return $null }
    $from = Get-ChildItem (Split-Path $env:LONGROAD_CACHE_DIR -Parent) -Directory -ErrorAction SilentlyContinue |
        Where-Object FullName -ne $env:LONGROAD_CACHE_DIR |
        ForEach-Object { Get-Item (Join-Path $_.FullName 'pipelines\known-pipelines.bin') -ErrorAction SilentlyContinue } |
        Sort-Object Length, LastWriteTime -Descending | Select-Object -First 1
    if (-not $from) { return $null }
    New-Item -ItemType Directory -Force $to | Out-Null
    foreach ($file in 'known-pipelines.bin', 'known-shaders.bin', 'static-samplers.txt', 'early-pipelines.txt', 'slow-pipelines.txt') {
        $src = Join-Path $from.DirectoryName $file
        if (Test-Path $src) { Copy-Item $src $to -Force }
    }
    Split-Path (Split-Path $from.DirectoryName -Parent) -Leaf
}
function ConvertTo-Arg([string]$s) { if ($s -match '^[\w\-.:\\]+$') { $s } else { "'" + ($s -replace "'", "''") + "'" } }

# ---- Actions -------------------------------------------------------------------------------------------------------
$btnPlay.Add_Click({
    $b = $script:selected
    if (-not $b) { return }
    if (Get-Process $gameProcess -ErrorAction SilentlyContinue) { $status.Text = 'The game is running already.'; return }
    Read-Options
    Set-StartEnvironment $b
    $seeded = Copy-PipelineBook
    $play = Join-Path $b.Path 'scripts\play-longroad.ps1'
    $args2 = (Get-PlayArgs | ForEach-Object { ConvertTo-Arg $_ }) -join ' '
    if ($optWarm.Checked) { $args2 += ' -Preload' }
    # Brought up to date first (incremental: seconds when nothing changed), where cargo is installed.
    $cargoArgs = if ($optDiag.Checked) { "--profile diag -p longroad --features 'diagnostics,mimalloc'" } else { '--release -p longroad --features mimalloc' }
    $build = if (Get-Command cargo -ErrorAction SilentlyContinue) {
        "Write-Host 'Bringing $($b.Kind.ToLower()) ($($b.Folder)) up to date ...' -ForegroundColor Cyan; Push-Location '$($b.Path -replace "'", "''")'; cargo build --locked $cargoArgs; `$ok = `$LASTEXITCODE -eq 0; Pop-Location; if (-not `$ok) { Read-Host 'The build failed (see above). Enter closes this window'; exit 1 }; "
    } else { '' }
    $command = "$build& '$($play -replace "'", "''")' $args2; if (`$LASTEXITCODE) { Read-Host 'The start failed (see above). Enter closes this window' }"
    $style = if ($optLog.Checked) { 'Normal' } else { 'Minimized' }
    Start-Process powershell.exe -WindowStyle $style -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $command)
    $presence = Join-Path $PSScriptRoot 'discord-presence.ps1'
    if (Test-Path $presence) { Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$presence`"", '-Mode', "`"$($b.Kind)`"") }
    $status.ForeColor = $C.Dim
    $status.Text = "Starting the $($b.Kind.ToLower()). The first minute is loading$(if ($optWarm.Checked) { ', after the warm-up' })."
    if ($seeded) { $status.Text += " Its new cache got the pipeline list of $seeded." }
    if ($optQuit.Value -gt 0) {
        $timer = Join-Path $PSScriptRoot 'quit-timer.ps1'
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', "`"$timer`"", '-Minutes', "$($optQuit.Value)", '-Process', $gameProcess)
        $status.Text += " It closes itself after $($optQuit.Value) minutes."
    }
})

$btnCheck.Add_Click({
    $b = $script:selected
    if (-not $b) { return }
    Read-Options
    Set-StartEnvironment $b
    $status.Text = 'Checking ...'; $form.Refresh()
    $play = Join-Path $b.Path 'scripts\play-longroad.ps1'
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $play @(Get-PlayArgs) -Check 2>&1 | ForEach-Object { "$_" -replace "$([char]27)\[[0-9;]*m", '' }
    $status.Text = ''
    $dlg = New-Object Windows.Forms.Form
    $dlg.Text = "Check: $($b.Kind) ($($b.Folder))"; $dlg.Size = New-Object Drawing.Size(760, 560); $dlg.StartPosition = 'CenterParent'
    $dlg.BackColor = $C.Bg; $dlg.Icon = $form.Icon
    $box = New-Object Windows.Forms.TextBox
    $box.Multiline = $true; $box.ReadOnly = $true; $box.ScrollBars = 'Vertical'; $box.Dock = 'Fill'; $box.BorderStyle = 'None'
    $box.BackColor = $C.Bg; $box.ForeColor = $C.Text; $box.Font = $F.Mono
    $box.Text = ($out -join "`r`n") + "`r`n`r`n  Cache: $env:LONGROAD_CACHE_DIR`r`n  Config: $(if ($env:LONGROAD_CONFIG) { $env:LONGROAD_CONFIG } else { 'longroad.toml of the build' })"
    $dlg.Controls.Add($box); [void]$dlg.ShowDialog($form)
})

$btnUpdate.Add_Click({
    $b = $script:selected
    if (-not $b) { return }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { $status.Text = 'Update needs git.'; return }
    if ($b.Changed -gt 0) { $status.ForeColor = $C.Warn; $status.Text = "Not updated: $($b.Folder) has changes not committed (yours to keep)."; return }
    $status.ForeColor = $C.Dim; $status.Text = 'Looking for updates ...'; $form.Refresh()
    $out = @(git -C $b.Path fetch --quiet 2>&1)
    if ($b.Branch) { $out += @(git -C $b.Path pull --ff-only --quiet 2>&1) }
    elseif ($b.Up) { $out += @(git -C $b.Path checkout --quiet --detach $b.Up 2>&1) }
    $sha = "$(git -C $b.Path rev-parse --short HEAD 2>$null)".Trim()
    $status.Text = if ($LASTEXITCODE) { "Update failed: $(($out | Select-Object -Last 1))" } elseif ($sha -eq $b.Sha) { "Already the latest ($sha)." } else { "Updated to ${sha}: it is built at the next Play." }
    $old = $b.Path
    $script:builds = @(Get-Builds)
    foreach ($cd in $script:cards) { $cd.Tag = $script:builds | Where-Object Path -eq $cd.Tag.Path | Select-Object -First 1 }
    Select-Build ($script:builds | Where-Object Path -eq $old | Select-Object -First 1)
})

$btnLogs.Add_Click({ $logs = Join-Path $lrHome 'logs'; New-Item -ItemType Directory -Force $logs | Out-Null; Start-Process explorer.exe $logs })
$btnSettings.Add_Click({
    if (-not (Test-Path $config)) {
        $example = Join-Path $repo 'longroad.example.toml'
        if (Test-Path $example) { Copy-Item $example $config }
    }
    if (Test-Path $config) { Start-Process notepad.exe "`"$config`"" } else { $status.Text = "No $config." }
})
$btnStop.Add_Click({
    $running = Get-Process $gameProcess -ErrorAction SilentlyContinue
    if (-not $running) { $status.Text = 'The game is not running.'; return }
    $answer = [Windows.Forms.MessageBox]::Show('Stop the game now? Anything not saved is lost.', 'Stop the game', 'YesNo', 'Warning')
    if ($answer -eq 'Yes') { $running | Stop-Process -Force; $status.Text = 'Stopped.' }
})

# While the game runs: Play is off, and the status says so.
$tick = New-Object Windows.Forms.Timer
$tick.Interval = 1000
$tick.Add_Tick({
    $running = Get-Process $gameProcess -ErrorAction SilentlyContinue | Select-Object -First 1
    $btnPlay.Enabled = -not $running
    $btnPlay.Text = if ($running) { 'Playing  ·  ' + ((Get-Date) - $running.StartTime).ToString('h\:mm\:ss') } else { 'Play' }
    $btnPlay.BackColor = if ($running) { $C.Hover } else { $C.Accent }
})
$tick.Start()
if ($Snapshot) {
    $form.StartPosition = 'Manual'; $form.Location = New-Object Drawing.Point(-10000, -10000); $form.ShowInTaskbar = $false
    $form.Show(); [Windows.Forms.Application]::DoEvents()
    $shot = New-Object Drawing.Bitmap($form.Width, $form.Height)
    $form.DrawToBitmap($shot, (New-Object Drawing.Rectangle 0, 0, $form.Width, $form.Height))
    $shot.Save($Snapshot); $form.Close(); return
}
$form.Add_FormClosing({ Read-Options })
[void]$form.ShowDialog()
