# Folder Notes - one always-on-top panel showing the note for the folder you are looking at.
#
# The panel does not own the notes. Each note is a plain markdown file (_NOTE.md)
# sitting inside the folder it describes, so the content is readable by VS Code, by
# git, by Obsidian and by any agent, with or without this tool installed. That is the
# whole point: the workspace stays agent-agnostic (see STATUS.md "Locked decisions").
#
# It follows focus rather than docking to each Explorer window. Reason: no hotkey to
# remember and no window-position syncing to break on multi-monitor or DPI changes.
#
# Scope is LOCKED to 4 behaviours (see STATUS.md):
#   1. Follow the focused Explorer folder and show its _NOTE.md
#   2. Edit in place, saved automatically
#   3. Jump to the section for the file selected in Explorer
#   4. Remember its own size and position
#
# Run:   powershell -Sta -File folder-notes.ps1        (or the .cmd / shortcut)
# Test:  powershell -File folder-notes.ps1 -SelfTest   (fast, no GUI)
# Probe: powershell -File folder-notes.ps1 -Probe      (prints what it can see, once)

param(
    [switch]$SelfTest,
    [switch]$Probe
)

$ErrorActionPreference = 'Stop'

$NoteName     = '_NOTE.md'
$SelfPath     = $MyInvocation.MyCommand.Path
$BASE         = Split-Path -Parent $SelfPath
$SettingsPath = Join-Path $BASE 'panel.json'

Add-Type -Namespace FolderNotes -Name Native -MemberDefinition @'
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hWnd, System.Text.StringBuilder text, int count);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int cmd);
'@

# SW_HIDE, and SW_SHOWNOACTIVATE so the panel reappearing never steals focus from
# the Explorer window you just clicked into.
$SW_HIDE           = 0
$SW_SHOWNOACTIVATE = 4

# --- Shell plumbing -----------------------------------------------------------
# Shell.Application is the only reliable way to ask "which folder is this Explorer
# window showing". The COM object is created once and rebuilt on failure, because
# it goes stale if explorer.exe restarts.

$script:Shell = $null

function Get-Shell {
    if ($null -eq $script:Shell) {
        $script:Shell = New-Object -ComObject Shell.Application
    }
    return $script:Shell
}

function Get-ExplorerWindows {
    # Returns @{ HWnd; Path; Selected } for every open Explorer window.
    # IE windows and windows on virtual locations (This PC, Recycle Bin) are skipped:
    # they have no filesystem path, so there is nowhere to keep a note.
    $out = @()
    try {
        $windows = (Get-Shell).Windows()
    } catch {
        $script:Shell = $null
        return $out
    }
    foreach ($w in $windows) {
        try {
            $path = $w.Document.Folder.Self.Path
            if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Container)) { continue }
            $sel = $null
            try {
                $items = $w.Document.SelectedItems()
                if ($items -and $items.Count -eq 1) { $sel = $items.Item(0).Name }
            } catch {}
            $out += [pscustomobject]@{
                HWnd     = [int64]$w.HWND
                Path     = $path
                Selected = $sel
            }
        } catch {
            # A window can close mid-enumeration. Skipping it is correct.
            continue
        }
    }
    return $out
}

function Get-WindowTitle {
    param([int64]$HWnd)
    $sb = New-Object System.Text.StringBuilder 512
    [void][FolderNotes.Native]::GetWindowTextW([intptr]$HWnd, $sb, $sb.Capacity)
    return $sb.ToString()
}

function Get-ActiveTabName {
    # Explorer's window title is "<active tab> and N more tabs - File Explorer", not
    # the bare folder name. Measured on this machine: "Inspirations and 1 more tab -
    # File Explorer" and "Downloads - File Explorer". Comparing against the bare name
    # matched nothing and silently fell back to the first tab, which was the wrong one.
    # Both suffixes are English; a localised Windows would need its own strings here.
    param([string]$Title)
    $t = $Title -replace ' - File Explorer$', ''
    $t = $t -replace ' and \d+ more tabs?$', ''
    return $t.Trim()
}

function Select-ActiveTab {
    # Windows 11 Explorer is tabbed, and EVERY tab reports the same window handle, so
    # the handle alone cannot say which folder is actually on screen. Measured on this
    # machine: one handle returned both "photos" and "photos\Inspirations".
    # The window title carries the ACTIVE tab's folder name, so that is what breaks
    # the tie. Falling back to the first entry keeps a wrong note better than no note.
    param($Candidates, [int64]$HWnd, [string]$Title)
    if ($Candidates.Count -le 1) { return $Candidates[0] }
    $raw    = if ($PSBoundParameters.ContainsKey('Title')) { $Title } else { Get-WindowTitle -HWnd $HWnd }
    $active = Get-ActiveTabName -Title $raw
    foreach ($c in $Candidates) {
        if ((Split-Path -Leaf $c.Path) -eq $active) { return $c }
    }
    return $Candidates[0]
}

function Get-FocusedFolder {
    # Only reports a folder when an Explorer window is actually in front. Returns
    # $null otherwise, and the caller decides whether to keep showing the last one.
    $fg = [int64][FolderNotes.Native]::GetForegroundWindow()
    $cands = @(Get-ExplorerWindows | Where-Object { $_.HWnd -eq $fg })
    if ($cands.Count -eq 0) { return $null }
    return (Select-ActiveTab -Candidates $cands -HWnd $fg)
}

# --- Note file ----------------------------------------------------------------

function Get-NotePath { param([string]$Folder) return (Join-Path $Folder $NoteName) }

function Read-Note {
    param([string]$Folder)
    $p = Get-NotePath $Folder
    if (Test-Path -LiteralPath $p -PathType Leaf) {
        return [IO.File]::ReadAllText($p)
    }
    return ''
}

function Write-Note {
    param([string]$Folder, [string]$Text)
    $p = Get-NotePath $Folder
    # An empty note deletes the file rather than leaving a stub behind. Clearing the
    # panel is how you say "this folder has no note".
    if ([string]::IsNullOrWhiteSpace($Text)) {
        if (Test-Path -LiteralPath $p -PathType Leaf) { Remove-Item -LiteralPath $p -Force }
        return
    }
    # Saved with LF endings so the file stays clean in git and in Obsidian. The panel
    # converts to CRLF on the way in, because a WinForms TextBox renders a lone LF as
    # nothing at all and silently runs every line together.
    $lf = $Text -replace "`r`n", "`n"
    [IO.File]::WriteAllText($p, $lf, (New-Object System.Text.UTF8Encoding($false)))
}

function Find-SectionIndex {
    # Locates the "## <filename>" heading for the file selected in Explorer, so the
    # panel can scroll to the note about that exact image instead of the folder blurb.
    param([string]$Text, [string]$FileName)
    # Explorer hands back the DISPLAY name, which drops the extension while "hide
    # extensions for known file types" is on (it is, on this machine). So a heading
    # written as "## shot.jpeg" still has to match a selection reported as "shot".
    # Exact wins over extension-stripped, so "a.jpeg" and "a.png" cannot swap places.
    if (-not $FileName -or -not $Text) { return -1 }
    $exact = -1
    $loose = -1
    $lines = $Text -split "`n"
    $pos = 0
    foreach ($line in $lines) {
        if ($line.TrimStart().StartsWith('##')) {
            $heading = $line.TrimStart('#', ' ').Trim()
            if ($heading -eq $FileName) {
                if ($exact -lt 0) { $exact = $pos }
            } elseif ([IO.Path]::GetFileNameWithoutExtension($heading) -eq $FileName) {
                if ($loose -lt 0) { $loose = $pos }
            }
        }
        $pos += $line.Length + 1
    }
    if ($exact -ge 0) { return $exact }
    return $loose
}

# --- Settings -----------------------------------------------------------------

function Get-PanelSettings {
    if (Test-Path -LiteralPath $SettingsPath) {
        try { return Get-Content -LiteralPath $SettingsPath -Raw | ConvertFrom-Json } catch {}
    }
    return $null
}

function Save-Settings {
    param($Form)
    try {
        $b = if ($Form.WindowState -eq 'Normal') { $Form.Bounds } else { $Form.RestoreBounds }
        [pscustomobject]@{ X = $b.X; Y = $b.Y; W = $b.Width; H = $b.Height } |
            ConvertTo-Json | Set-Content -LiteralPath $SettingsPath -Encoding UTF8
    } catch {}
}

# --- Probe --------------------------------------------------------------------

if ($Probe) {
    $fg = [int64][FolderNotes.Native]::GetForegroundWindow()
    Write-Host "foreground hwnd: $fg"
    $all = Get-ExplorerWindows
    if ($all.Count -eq 0) {
        Write-Host 'no Explorer windows with a filesystem path are open'
    }
    foreach ($w in $all) {
        $mark = if ($w.HWnd -eq $fg) { '  <-- FOCUSED' } else { '' }
        $active = Get-ActiveTabName -Title (Get-WindowTitle -HWnd $w.HWnd)
        $tab = if ((Split-Path -Leaf $w.Path) -eq $active) { 'ACTIVE TAB' } else { 'bg tab   ' }
        Write-Host ("hwnd {0}  {1}  {2}" -f $w.HWnd, $tab, $w.Path) -NoNewline
        if ($w.Selected) { Write-Host ("  [selected: {0}]" -f $w.Selected) -NoNewline }
        Write-Host $mark
        $np = Get-NotePath $w.Path
        if (Test-Path -LiteralPath $np) {
            Write-Host ("      note: {0} bytes" -f (Get-Item -LiteralPath $np).Length)
        } else {
            Write-Host '      note: none'
        }
    }
    exit 0
}

# --- Self test ----------------------------------------------------------------

if ($SelfTest) {
    $fail = 0
    function Check { param([string]$Name, [scriptblock]$Test)
        try {
            $r = & $Test
            if ($r) { Write-Host "PASS  $Name" } else { Write-Host "FAIL  $Name"; $script:fail++ }
        } catch { Write-Host "FAIL  $Name  ($($_.Exception.Message))"; $script:fail++ }
    }

    Check 'Shell.Application COM is creatable' { $null -ne (Get-Shell) }
    Check 'Explorer windows enumerate without throwing' { (Get-ExplorerWindows) -ne $null }

    $tmp = Join-Path $env:TEMP ("foldernotes-selftest-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    Check 'note write then read returns the same text' {
        Write-Note -Folder $tmp -Text "# t`nhello"
        (Read-Note -Folder $tmp) -eq "# t`nhello"
    }
    Check 'notes are stored with LF, not the CRLF the textbox hands back' {
        Write-Note -Folder $tmp -Text "a`r`nb`r`nc"
        $raw = [IO.File]::ReadAllText((Get-NotePath $tmp))
        ($raw -eq "a`nb`nc") -and ($raw -notmatch "`r")
    }
    Check 'clearing a note deletes the file' {
        Write-Note -Folder $tmp -Text '   '
        -not (Test-Path -LiteralPath (Get-NotePath $tmp))
    }
    Check 'missing note reads as empty, does not create a file' {
        ((Read-Note -Folder $tmp) -eq '') -and -not (Test-Path -LiteralPath (Get-NotePath $tmp))
    }
    Check 'section lookup finds the heading for a selected file' {
        $t = "# F`n`nblurb`n`n## a.jpeg`n`nnote a`n`n## b.jpeg`n`nnote b`n"
        $i = Find-SectionIndex -Text $t -FileName 'b.jpeg'
        ($i -gt 0) -and ($t.Substring($i)).StartsWith('## b.jpeg')
    }
    Check 'section lookup returns -1 for a file with no section' {
        (Find-SectionIndex -Text "## a.jpeg`nx" -FileName 'zzz.jpeg') -eq -1
    }
    Check 'section lookup matches when Explorer hides the extension' {
        $t = "# F`n`n## a.jpeg`n`nnote a`n"
        $i = Find-SectionIndex -Text $t -FileName 'a'
        ($i -ge 0) -and ($t.Substring($i)).StartsWith('## a.jpeg')
    }
    Check 'an exact heading beats an extension-stripped one' {
        $t = "## a`n`nplain`n`n## a.jpeg`n`nimage`n"
        $i = Find-SectionIndex -Text $t -FileName 'a'
        ($t.Substring($i)).StartsWith("## a`n")
    }
    Check 'tabs sharing a handle are split by the window title' {
        $c = @(
            [pscustomobject]@{ Path = 'D:\x\photos';             HWnd = 7; Selected = $null },
            [pscustomobject]@{ Path = 'D:\x\photos\Inspirations'; HWnd = 7; Selected = $null }
        )
        # Titles below are copied verbatim from a -Probe run, not invented. The first
        # version of this test used the bare name "Inspirations" and passed while the
        # real code matched nothing.
        (Select-ActiveTab -Candidates $c -HWnd 7 -Title 'Inspirations and 1 more tab - File Explorer').Path -eq 'D:\x\photos\Inspirations'
    }
    Check 'active tab parsed out of every real title format seen' {
        ((Get-ActiveTabName -Title 'Inspirations and 1 more tab - File Explorer') -eq 'Inspirations') -and
        ((Get-ActiveTabName -Title 'AI & Prompting and 1 more tab - File Explorer') -eq 'AI & Prompting') -and
        ((Get-ActiveTabName -Title 'Downloads - File Explorer') -eq 'Downloads') -and
        ((Get-ActiveTabName -Title 'Project 2027 - File Explorer') -eq 'Project 2027') -and
        ((Get-ActiveTabName -Title 'Docs and 12 more tabs - File Explorer') -eq 'Docs')
    }
    Check 'an unmatched title falls back to a folder, never to nothing' {
        $c = @(
            [pscustomobject]@{ Path = 'D:\x\one'; HWnd = 7; Selected = $null },
            [pscustomobject]@{ Path = 'D:\x\two'; HWnd = 7; Selected = $null }
        )
        $null -ne (Select-ActiveTab -Candidates $c -HWnd 7 -Title 'nothing matches this')
    }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue

    Check 'script is pure ASCII (PS 5.1 parses a BOM-less ps1 as ANSI)' {
        $self = [IO.File]::ReadAllText($SelfPath)
        [regex]::Matches($self, '[^\x00-\x7F]').Count -eq 0
    }

    if ($fail -eq 0) { Write-Host ''; Write-Host 'ALL PASS'; exit 0 }
    Write-Host ''; Write-Host "$fail FAILED"; exit 1
}

# --- Panel --------------------------------------------------------------------

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# Colours live here on purpose so they can be changed without reading the logic.
$ColBack   = [System.Drawing.Color]::FromArgb(30, 30, 30)
$ColText   = [System.Drawing.Color]::FromArgb(222, 222, 222)
$ColHeader = [System.Drawing.Color]::FromArgb(150, 150, 150)
$ColMuted  = [System.Drawing.Color]::FromArgb(110, 110, 110)

$form                 = New-Object System.Windows.Forms.Form
$form.Text            = 'Folder Notes'
$form.FormBorderStyle = 'SizableToolWindow'   # thin frame, resizable, no taskbar button
$form.TopMost         = $true
$form.ShowInTaskbar   = $false
$form.BackColor       = $ColBack
$form.MinimumSize     = New-Object System.Drawing.Size(220, 140)
$form.StartPosition   = 'Manual'

$s = Get-PanelSettings
if ($s) {
    $form.Location = New-Object System.Drawing.Point([int]$s.X, [int]$s.Y)
    $form.Size     = New-Object System.Drawing.Size([int]$s.W, [int]$s.H)
} else {
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $form.Size     = New-Object System.Drawing.Size(320, 380)
    $form.Location = New-Object System.Drawing.Point(($wa.Right - 340), ($wa.Bottom - 420))
}

$header           = New-Object System.Windows.Forms.Label
$header.Dock      = 'Top'
$header.Height    = 34
$header.ForeColor = $ColHeader
$header.BackColor = $ColBack
$header.Padding   = New-Object System.Windows.Forms.Padding(8, 8, 8, 4)
$header.Font      = New-Object System.Drawing.Font('Segoe UI', 8.5)
$header.Text      = 'waiting for a folder'
$header.AutoEllipsis = $true

$box                = New-Object System.Windows.Forms.TextBox
$box.Multiline      = $true
$box.Dock           = 'Fill'
$box.ScrollBars     = 'Vertical'
$box.BorderStyle    = 'None'
$box.BackColor      = $ColBack
$box.ForeColor      = $ColText
$box.Font           = New-Object System.Drawing.Font('Consolas', 9.5)
$box.AcceptsTab     = $true
$box.WordWrap       = $true
$box.Enabled        = $false

$status           = New-Object System.Windows.Forms.Label
$status.Dock      = 'Bottom'
$status.Height    = 20
$status.ForeColor = $ColMuted
$status.BackColor = $ColBack
$status.Padding   = New-Object System.Windows.Forms.Padding(8, 2, 8, 2)
$status.Font      = New-Object System.Drawing.Font('Segoe UI', 8)
$status.Text      = ''

$form.Controls.Add($box)
$form.Controls.Add($header)
$form.Controls.Add($status)

$script:CurrentFolder = $null
$script:LastSelected  = $null
$script:Dirty         = $false
$script:Suppress      = $false   # set while loading text, so TextChanged does not mark dirty

function Save-Current {
    if (-not $script:Dirty -or -not $script:CurrentFolder) { return }
    try {
        Write-Note -Folder $script:CurrentFolder -Text $box.Text
        $script:Dirty = $false
        $status.Text = 'saved ' + (Get-Date -Format 'HH:mm:ss')
    } catch {
        # A save failure must be visible. Silently losing a note is the one
        # unacceptable outcome for a tool whose job is to be your memory.
        $status.Text = 'SAVE FAILED: ' + $_.Exception.Message
    }
}

function Show-Folder {
    param([string]$Folder)
    Save-Current
    $script:CurrentFolder = $Folder
    $script:Suppress = $true
    # A WinForms TextBox only honours CRLF. Feed it a file written with LF and every
    # line runs into the next one, which is exactly how this shipped the first time.
    $box.Text = ((Read-Note -Folder $Folder) -replace "`r`n", "`n") -replace "`n", "`r`n"
    $script:Suppress = $false
    $script:Dirty = $false
    $box.Enabled = $true
    $header.Text = Split-Path -Leaf $Folder
    $status.Text = if ($box.Text.Length -gt 0) { '' } else { 'no note yet - type to create one' }
    $box.SelectionStart = 0
    $box.ScrollToCaret()
}

$saveTimer          = New-Object System.Windows.Forms.Timer
$saveTimer.Interval = 1200
$saveTimer.Add_Tick({ $saveTimer.Stop(); Save-Current })

$box.Add_TextChanged({
    if ($script:Suppress) { return }
    $script:Dirty = $true
    $status.Text  = 'editing'
    $saveTimer.Stop(); $saveTimer.Start()
})

$box.Add_KeyDown({
    if ($_.Control -and $_.KeyCode -eq 'S') {
        $saveTimer.Stop(); Save-Current
        $_.SuppressKeyPress = $true
    }
})

# The note belongs to the folder, so it comes and goes with the folder. Leaving it
# floating over VS Code showing a folder you are no longer in makes it clutter rather
# than a sticky note (design call, 2026-08-08).
$script:PanelShown = $true

function Show-Panel {
    if ($script:PanelShown) { return }
    [void][FolderNotes.Native]::ShowWindow($form.Handle, $SW_SHOWNOACTIVATE)
    $script:PanelShown = $true
}

function Hide-Panel {
    if (-not $script:PanelShown) { return }
    # Save first. Hiding must never be able to lose what was just typed.
    $saveTimer.Stop()
    Save-Current
    [void][FolderNotes.Native]::ShowWindow($form.Handle, $SW_HIDE)
    $script:PanelShown = $false
}

$watchTimer          = New-Object System.Windows.Forms.Timer
$watchTimer.Interval = 400
$watchTimer.Add_Tick({
    $fg = [int64][FolderNotes.Native]::GetForegroundWindow()

    # While the panel itself has focus the folder must not change, otherwise
    # clicking in to type would immediately switch away from what you are editing.
    if ($fg -eq [int64]$form.Handle) { return }

    $w = Get-FocusedFolder
    if (-not $w) {
        # Not looking at a folder, so there is no note to be showing.
        Hide-Panel
        return
    }
    Show-Panel

    if ($w.Path -ne $script:CurrentFolder) {
        Show-Folder -Folder $w.Path
        $script:LastSelected = $null
    }

    # Jump to the selected file's section, but never while typing: moving the caret
    # under someone's hands is worse than not jumping at all.
    if ($w.Selected -ne $script:LastSelected) {
        $script:LastSelected = $w.Selected
        if ($w.Selected -and -not $box.Focused) {
            $i = Find-SectionIndex -Text $box.Text -FileName $w.Selected
            if ($i -ge 0) {
                $box.SelectionStart  = $i
                $box.SelectionLength = 0
                $box.ScrollToCaret()
                $status.Text = 'showing: ' + $w.Selected
            } else {
                $status.Text = 'no section for: ' + $w.Selected
            }
        }
    }
})

$form.Add_FormClosing({
    $saveTimer.Stop()
    Save-Current
    Save-Settings -Form $form
})

$form.Add_Shown({ $watchTimer.Start() })

[void][System.Windows.Forms.Application]::Run($form)
