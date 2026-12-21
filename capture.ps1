<#
.SYNOPSIS
    Records a user's profile settings before a profile move (domain -> Entra, ForensiT), so
    they can be put back afterward: browser bookmarks (every Chromium browser and profile,
    plus Firefox), browser sign-in, saved-password presence, default apps, wallpaper, fonts
    and display scaling, Store apps, printers, mapped drives, synced folders (OneDrive KFM),
    Outlook signatures and PST paths, taskbar pins, Credential Manager target names.

.DESCRIPTION
    Run AS THE USER, in a normal (not elevated) PowerShell window, while they are still
    signed in with the OLD account. Read-only: it changes nothing on the PC; it only writes
    its own record folder.

    Output: C:\PC-Move\Capture\<user>-<COMPUTER>-<yyyyMMdd-HHmmss>\ - a LOCAL folder on purpose
    (the Desktop may be redirected into the old OneDrive and must not hold the record).
    Results.csv + Log.csv (timestamped), Summary.txt, and per-section files.

    Saved passwords are NOT read. Chromium browsers (Chrome, Edge, Brave, Opera, Vivaldi)
    encrypt them to the old account; they will not open after the move. The script reports
    which browser profiles have a password store and, if asked, opens each one's export
    page: the user clicks Export, confirms with their Windows password, saves the CSV to
    Downloads, and it is imported after the move and then deleted.

.EXAMPLE
    irm https://go.diligenttech.net/capture.ps1 | iex
    (once published) - paste into a normal PowerShell window as the user.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Save-ProfileCapture.ps1 -NoPrompt

.NOTES
    Windows PowerShell 5.1 compatible, ASCII only (customer machines). Generic: no customer
    names. Written 2026-12-09 (Bench) for domain-to-Entra profile moves; restore half to follow.
    No .WhatIf: the script writes nothing but its own record folder.
#>
function Save-ProfileCapture {
    [CmdletBinding()]
    param(
        [string]$OutRoot = 'C:\PC-Move\Capture',   # 2026-12-15: neutral folder name - customers' admins walk through it
        [switch]$NoPrompt
    )

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $user  = $env:USERNAME
    $out   = Join-Path $OutRoot ("{0}-{1}-{2}" -f $user, $env:COMPUTERNAME, $stamp)
    New-Item -ItemType Directory -Path $out -Force | Out-Null
    $results = New-Object System.Collections.Generic.List[object]
    $log     = New-Object System.Collections.Generic.List[object]
    $todo    = New-Object System.Collections.Generic.List[string]
    $pwPages = New-Object System.Collections.Generic.List[object]

    function Add-R([string]$Section, [string]$Item, [string]$Value, [string]$Status = 'OK') {
        $results.Add([pscustomobject]@{ Section = $Section; Item = $Item; Value = $Value; Status = $Status })
    }
    function Add-L([string]$Section, [string]$Message, [string]$Level = 'INFO') {
        $log.Add([pscustomobject]@{ Time = (Get-Date -Format 's'); Section = $Section; Level = $Level; Message = $Message })
    }
    function Get-RegValue([string]$Path, [string]$Name) {
        try { (Get-ItemProperty -Path $Path -Name $Name -ErrorAction Stop).$Name } catch { $null }
    }
    function Export-RegKey([string]$Key, [string]$File) {
        $null = & reg.exe export $Key $File /y 2>&1
        return (Test-Path $File)
    }

    Write-Host "Profile capture -> $out" -ForegroundColor Cyan

    # ---- 1. Identity -------------------------------------------------------------
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $isAdmin = (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        Add-R 'Identity' 'Account' $id.Name
        Add-R 'Identity' 'SID' $id.User.Value
        Add-R 'Identity' 'Computer' $env:COMPUTERNAME
        Add-R 'Identity' 'Profile' $env:USERPROFILE
        $os = Get-CimInstance Win32_OperatingSystem
        Add-R 'Identity' 'OS' ("{0} build {1}" -f $os.Caption, $os.BuildNumber)
        if ($isAdmin) {
            Add-R 'Identity' 'Elevated' 'YES - mapped drives may be missing; run again in a normal window if the drive list is empty' 'WARN'
        } else { Add-R 'Identity' 'Elevated' 'no' }
    } catch { Add-L 'Identity' $_.Exception.Message 'ERROR' }

    # ---- 2. Known folders / OneDrive ---------------------------------------------
    try {
        $usf = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
        $map = [ordered]@{ Desktop = 'Desktop'; Documents = 'Personal'; Pictures = 'My Pictures'; Downloads = '{374DE290-123F-4565-9164-39C4925E467B}'; Music = 'My Music'; Videos = 'My Video' }
        $kf = foreach ($k in $map.Keys) {
            $raw = Get-RegValue $usf $map[$k]
            $path = if ($raw) { [Environment]::ExpandEnvironmentVariables($raw) } else { '' }
            $inOd = $path -match '\\OneDrive'
            Add-R 'KnownFolders' $k $path $(if ($inOd) { 'IN-ONEDRIVE' } else { 'OK' })
            [pscustomobject]@{ Folder = $k; Path = $path; InOneDrive = $inOd }
        }
        $kf | Export-Csv (Join-Path $out 'KnownFolders.csv') -NoTypeInformation
        if (@($kf | Where-Object { $_.InOneDrive }).Count) { $todo.Add('Known folders are in OneDrive (see KnownFolders.csv): their files live in that OneDrive account, not the profile - include it in the OneDrive copy and re-point after the move.') }
        $acc = Get-ChildItem 'HKCU:\Software\Microsoft\OneDrive\Accounts' -ErrorAction SilentlyContinue
        $od = foreach ($a in $acc) {
            $p = Get-ItemProperty $a.PSPath
            if ($p.UserEmail -or $p.UserFolder) {
                Add-R 'OneDrive' $a.PSChildName ("{0} -> {1}" -f $p.UserEmail, $p.UserFolder)
                [pscustomobject]@{ Account = $a.PSChildName; Email = $p.UserEmail; Folder = $p.UserFolder; Name = $p.DisplayName }
            }
        }
        @($od) | Export-Csv (Join-Path $out 'OneDriveAccounts.csv') -NoTypeInformation
    } catch { Add-L 'KnownFolders' $_.Exception.Message 'ERROR' }

    # ---- 3. Mapped drives --------------------------------------------------------
    try {
        $drv = @()
        $drv += @(Get-SmbMapping -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ Source = 'SmbMapping'; Letter = $_.LocalPath; Path = $_.RemotePath; Status = $_.Status } })
        $drv += @(Get-ChildItem 'HKCU:\Network' -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ Source = 'Persistent'; Letter = ($_.PSChildName + ':'); Path = (Get-ItemProperty $_.PSPath).RemotePath; Status = '' } })
        $drv | Export-Csv (Join-Path $out 'MappedDrives.csv') -NoTypeInformation
        & net.exe use > (Join-Path $out 'netuse.txt') 2>&1
        $u = $drv | Sort-Object Letter -Unique
        foreach ($d in $u) { Add-R 'Drives' $d.Letter $d.Path }
        if (-not $u) { Add-R 'Drives' '(none)' '' 'INFO' }
    } catch { Add-L 'Drives' $_.Exception.Message 'ERROR' }

    # ---- 4. Chromium browsers ----------------------------------------------------
    function Get-BmCount($node) {
        $n = 0
        if ($null -eq $node) { return 0 }
        if ($node.type -eq 'url') { return 1 }
        foreach ($c in @($node.children)) { if ($c) { $n += Get-BmCount $c } }
        return $n
    }
    function Write-BmNode($node, $sb, [int]$depth) {
        $pad = ' ' * (4 * $depth)
        $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
        if ($node.type -eq 'url') {
            [void]$sb.AppendLine(('{0}<DT><A HREF="{1}">{2}</A>' -f $pad, (& $enc $node.url), (& $enc $node.name)))
        } elseif ($node.type -eq 'folder') {
            [void]$sb.AppendLine(('{0}<DT><H3>{1}</H3>' -f $pad, (& $enc $node.name)))
            [void]$sb.AppendLine(('{0}<DL><p>' -f $pad))
            foreach ($c in @($node.children)) { if ($c) { Write-BmNode $c $sb ($depth + 1) } }
            [void]$sb.AppendLine(('{0}</DL><p>' -f $pad))
        }
    }
    function ConvertTo-BmHtml($json, [string]$file) {
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('<!DOCTYPE NETSCAPE-Bookmark-file-1>')
        [void]$sb.AppendLine('<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">')
        [void]$sb.AppendLine('<TITLE>Bookmarks</TITLE><H1>Bookmarks</H1>')
        [void]$sb.AppendLine('<DL><p>')
        foreach ($r in 'bookmark_bar', 'other', 'synced') {
            $root = $json.roots.$r
            if ($root -and @($root.children).Count) {
                $attr = if ($r -eq 'bookmark_bar') { ' PERSONAL_TOOLBAR_FOLDER="true"' } else { '' }
                [void]$sb.AppendLine(('    <DT><H3{0}>{1}</H3>' -f $attr, [System.Net.WebUtility]::HtmlEncode([string]$root.name)))
                [void]$sb.AppendLine('    <DL><p>')
                foreach ($c in @($root.children)) { if ($c) { Write-BmNode $c $sb 2 } }
                [void]$sb.AppendLine('    </DL><p>')
            }
        }
        [void]$sb.AppendLine('</DL><p>')
        [IO.File]::WriteAllText($file, $sb.ToString(), (New-Object System.Text.UTF8Encoding $false))
    }

    $browsers = @(
        @{ Name = 'Chrome';  Root = "$env:LOCALAPPDATA\Google\Chrome\User Data";             Page = 'chrome://password-manager/settings'; Exe = @("$env:ProgramFiles\Google\Chrome\Application\chrome.exe", "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe", "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe") }
        @{ Name = 'Edge';    Root = "$env:LOCALAPPDATA\Microsoft\Edge\User Data";            Page = 'edge://settings/passwords';           Exe = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") }
        @{ Name = 'Brave';   Root = "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data"; Page = 'brave://password-manager/settings'; Exe = @("$env:ProgramFiles\BraveSoftware\Brave-Browser\Application\brave.exe", "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\Application\brave.exe") }
        @{ Name = 'Vivaldi'; Root = "$env:LOCALAPPDATA\Vivaldi\User Data";                   Page = 'vivaldi://settings/passwords';       Exe = @("$env:LOCALAPPDATA\Vivaldi\Application\vivaldi.exe", "$env:ProgramFiles\Vivaldi\Application\vivaldi.exe") }
        @{ Name = 'Opera';   Root = "$env:APPDATA\Opera Software\Opera Stable";              Page = 'opera://settings/passwords';          Exe = @("$env:LOCALAPPDATA\Programs\Opera\opera.exe") }
    )
    $bdir = Join-Path $out 'Browsers'
    $profRows = New-Object System.Collections.Generic.List[object]
    foreach ($b in $browsers) {
        try {
            if (-not (Test-Path $b.Root)) { continue }
            $running = [bool](Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension(@($b.Exe)[0])) -ErrorAction SilentlyContinue)
            $info = @{}
            $ls = Join-Path $b.Root 'Local State'
            if (Test-Path $ls) {
                try {
                    $lsj = Get-Content $ls -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($lsj.profile.info_cache) { foreach ($p in $lsj.profile.info_cache.PSObject.Properties) { $info[$p.Name] = $p.Value } }
                    if ($lsj.profile.last_used) { Add-R "Browser:$($b.Name)" 'LastUsedProfile' $lsj.profile.last_used }
                } catch { Add-L $b.Name "Local State unreadable: $($_.Exception.Message)" 'WARN' }
            }
            $dirs = @()
            if (Test-Path (Join-Path $b.Root 'Bookmarks')) { $dirs += $b.Root }      # Opera: one profile in the root
            $dirs += @(Get-ChildItem $b.Root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' } | ForEach-Object { $_.FullName })
            foreach ($pd in $dirs) {
                $pn = Split-Path $pd -Leaf
                $meta = $info[$pn]
                $dest = Join-Path $bdir ("{0}\{1}" -f $b.Name, $pn)
                New-Item -ItemType Directory -Path $dest -Force | Out-Null
                $count = 0; $html = ''
                foreach ($f in 'Bookmarks', 'Bookmarks.bak', 'AccountBookmarks', 'AccountBookmarks.bak', 'Preferences') {
                    $src = Join-Path $pd $f
                    if (Test-Path $src) { Copy-Item $src $dest -Force -ErrorAction SilentlyContinue }
                }
                foreach ($f in 'Bookmarks', 'AccountBookmarks') {
                    $src = Join-Path $pd $f
                    if (Test-Path $src) {
                        try {
                            $j = Get-Content $src -Raw -Encoding UTF8 | ConvertFrom-Json
                            $c = 0; foreach ($r in 'bookmark_bar', 'other', 'synced') { $c += Get-BmCount $j.roots.$r }
                            $count += $c
                            if ($c) {
                                $html = Join-Path $dest ("{0}-{1}-{2}.html" -f $b.Name, ($pn -replace ' ', ''), $f)
                                ConvertTo-BmHtml $j $html
                            }
                        } catch { Add-L $b.Name "$pn ${f}: $($_.Exception.Message)" 'WARN' }
                    }
                }
                $login = Join-Path $pd 'Login Data'
                $loginAcct = Join-Path $pd 'Login Data For Account'
                $pwSize = 0
                foreach ($lf in $login, $loginAcct) { if (Test-Path $lf) { $pwSize += (Get-Item $lf).Length } }
                $row = [pscustomobject]@{
                    Browser = $b.Name; ProfileDir = $pn
                    ProfileName = if ($meta) { $meta.name } else { '' }
                    SignedInAs = if ($meta) { $meta.user_name } else { '' }
                    Bookmarks = $count; BookmarkHtml = $html
                    PasswordStoreKB = [math]::Round($pwSize / 1KB)
                    LastUsed = (Get-Item $pd).LastWriteTime.ToString('s')
                    BrowserWasRunning = $running
                }
                $profRows.Add($row)
                Add-R "Browser:$($b.Name)" $pn ("name '{0}', signed in '{1}', {2} bookmarks, password store {3} KB" -f $row.ProfileName, $row.SignedInAs, $count, $row.PasswordStoreKB)
                if ($pwSize -gt 0) { $pwPages.Add([pscustomobject]@{ Browser = $b.Name; ProfileDir = $pn; Page = $b.Page; Exe = $b.Exe }) }
            }
            if ($running) { Add-L $b.Name 'Browser was running: bookmark files copied as of the last save; close it and run again for a final copy if needed' 'WARN' }
        } catch { Add-L $b.Name $_.Exception.Message 'ERROR' }
    }

    # ---- 5. Firefox (bookmark backups only; the profile itself survives the move) --
    try {
        $ffRoot = "$env:APPDATA\Mozilla\Firefox"
        $ini = Join-Path $ffRoot 'profiles.ini'
        if (Test-Path $ini) {
            $paths = @(Get-Content $ini | Where-Object { $_ -match '^Path=' } | ForEach-Object { $_.Substring(5) })
            foreach ($p in $paths) {
                $full = if ($p -match '^[A-Za-z]:') { $p } else { Join-Path $ffRoot ($p -replace '/', '\') }
                if (-not (Test-Path $full)) { continue }
                $leaf = Split-Path $full -Leaf
                $dest = Join-Path $bdir "Firefox\$leaf"
                New-Item -ItemType Directory -Path $dest -Force | Out-Null
                $bb = Join-Path $full 'bookmarkbackups'
                $n = 0
                if (Test-Path $bb) { Copy-Item "$bb\*" $dest -Force -ErrorAction SilentlyContinue; $n = @(Get-ChildItem $bb -File).Count }
                $hasPw = Test-Path (Join-Path $full 'logins.json')
                $profRows.Add([pscustomobject]@{ Browser = 'Firefox'; ProfileDir = $leaf; ProfileName = ''; SignedInAs = ''; Bookmarks = "$n backup file(s)"; BookmarkHtml = ''; PasswordStoreKB = $(if ($hasPw) { [math]::Round((Get-Item (Join-Path $full 'logins.json')).Length / 1KB) } else { 0 }); LastUsed = (Get-Item $full).LastWriteTime.ToString('s'); BrowserWasRunning = [bool](Get-Process firefox -ErrorAction SilentlyContinue) })
                Add-R 'Browser:Firefox' $leaf ("{0} bookmark backup file(s); saved passwords file: {1} (not DPAPI - stays with the profile)" -f $n, $(if ($hasPw) { 'yes' } else { 'no' }))
            }
        }
    } catch { Add-L 'Firefox' $_.Exception.Message 'ERROR' }

    # ---- 6. Store-only browsers (export by hand) ---------------------------------
    try {
        foreach ($pk in @(Get-AppxPackage -Name '*DuckDuckGo*' -ErrorAction SilentlyContinue)) {
            Add-R 'Browser:DuckDuckGo' $pk.Name $pk.Version 'MANUAL'
            $todo.Add('DuckDuckGo is installed: in DuckDuckGo open Settings > Bookmarks > Export, and Settings > Passwords > Export (if any), save to Downloads.')
        }
    } catch { Add-L 'DuckDuckGo' $_.Exception.Message 'ERROR' }
    $profRows | Export-Csv (Join-Path $out 'BrowserProfiles.csv') -NoTypeInformation

    # ---- 7. Default apps -----------------------------------------------------------
    try {
        $assoc = New-Object System.Collections.Generic.List[object]
        $ua = 'HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations'
        foreach ($k in @(Get-ChildItem $ua -ErrorAction SilentlyContinue)) {
            $pid2 = Get-RegValue (Join-Path $k.PSPath 'UserChoice') 'ProgId'
            if ($pid2) { $assoc.Add([pscustomobject]@{ Identifier = $k.PSChildName; ProgId = $pid2 }) }
        }
        $fe = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts'
        foreach ($k in @(Get-ChildItem $fe -ErrorAction SilentlyContinue)) {
            $pid2 = Get-RegValue (Join-Path $k.PSPath 'UserChoice') 'ProgId'
            if ($pid2) { $assoc.Add([pscustomobject]@{ Identifier = $k.PSChildName; ProgId = $pid2 }) }
        }
        foreach ($a in $assoc) {
            $app = Get-RegValue "Registry::HKEY_CLASSES_ROOT\$($a.ProgId)\Application" 'ApplicationName'
            if (-not $app) { $app = Get-RegValue "Registry::HKEY_CLASSES_ROOT\$($a.ProgId)" '(default)' }
            if (-not $app -or $app -like '@*') { $app = $a.ProgId }
            $a | Add-Member -NotePropertyName ApplicationName -NotePropertyValue ([string]$app)
        }
        $assoc | Export-Csv (Join-Path $out 'DefaultApps.csv') -NoTypeInformation
        $x = New-Object System.Text.StringBuilder
        [void]$x.AppendLine('<?xml version="1.0" encoding="UTF-8"?>')
        [void]$x.AppendLine('<DefaultAssociations>')
        foreach ($a in $assoc) {
            [void]$x.AppendLine(('  <Association Identifier="{0}" ProgId="{1}" ApplicationName="{2}" />' -f [Security.SecurityElement]::Escape($a.Identifier), [Security.SecurityElement]::Escape($a.ProgId), [Security.SecurityElement]::Escape($a.ApplicationName)))
        }
        [void]$x.AppendLine('</DefaultAssociations>')
        [IO.File]::WriteAllText((Join-Path $out 'DefaultAssociations.xml'), $x.ToString(), (New-Object System.Text.UTF8Encoding $false))
        foreach ($i in 'http', 'https', 'mailto', '.pdf', '.htm', '.html') {
            $hit = $assoc | Where-Object { $_.Identifier -eq $i } | Select-Object -First 1
            Add-R 'DefaultApps' $i $(if ($hit) { "$($hit.ProgId) ($($hit.ApplicationName))" } else { '(Windows default)' })
        }
        Add-R 'DefaultApps' 'Total user choices' $assoc.Count
    } catch { Add-L 'DefaultApps' $_.Exception.Message 'ERROR' }

    # ---- 8. Outlook / Office --------------------------------------------------------
    try {
        $od2 = Join-Path $out 'Outlook'
        New-Item -ItemType Directory -Path $od2 -Force | Out-Null
        $sig = "$env:APPDATA\Microsoft\Signatures"
        if (Test-Path $sig) { Copy-Item $sig (Join-Path $od2 'Signatures') -Recurse -Force -ErrorAction SilentlyContinue; Add-R 'Outlook' 'Signatures' (@(Get-ChildItem $sig -Filter *.htm).Count) }
        else { Add-R 'Outlook' 'Signatures' '0' }
        $links = 'HKCU\Software\Microsoft\Office\16.0\Common\Links'
        if (Export-RegKey $links (Join-Path $od2 'Office-Links.reg')) { Add-R 'Outlook' 'Link-open setting (Office Links key)' 'exported' } else { Add-R 'Outlook' 'Link-open setting (Office Links key)' 'not set (default)' 'INFO' }
        $pst = @()
        foreach ($d in "$env:USERPROFILE\Documents\Outlook Files", "$env:LOCALAPPDATA\Microsoft\Outlook", "$env:USERPROFILE\Documents") {
            if (Test-Path $d) { $pst += @(Get-ChildItem $d -Filter *.pst -File -ErrorAction SilentlyContinue) }
        }
        $pst = $pst | Sort-Object FullName -Unique
        if (@($pst).Count) { $pst | Select-Object FullName, @{ n = 'MB'; e = { [math]::Round($_.Length / 1MB) } }, LastWriteTime | Export-Csv (Join-Path $od2 'PST-files.csv') -NoTypeInformation }
        else { Set-Content (Join-Path $od2 'PST-files.csv') '"FullName","MB","LastWriteTime"' -Encoding ASCII }
        Add-R 'Outlook' 'PST files' (@($pst).Count)
        # Outlook profiles and the mail accounts in each (classic Outlook; names only)
        $olRoot = 'HKCU:\Software\Microsoft\Office\16.0\Outlook'
        $defProf = Get-RegValue $olRoot 'DefaultProfile'
        $olRows = New-Object System.Collections.Generic.List[object]
        foreach ($prof in @(Get-ChildItem (Join-Path $olRoot 'Profiles') -ErrorAction SilentlyContinue)) {
            $acctKey = Join-Path $prof.PSPath '9375CFF0413111d3B88A00104B2A6676'
            foreach ($ak in @(Get-ChildItem $acctKey -ErrorAction SilentlyContinue)) {
                $raw = (Get-ItemProperty $ak.PSPath -ErrorAction SilentlyContinue).'Account Name'
                if ($raw) {
                    $name = if ($raw -is [byte[]]) { [Text.Encoding]::Unicode.GetString($raw).TrimEnd([char]0) } else { ([string]$raw).TrimEnd([char]0) }
                    $olRows.Add([pscustomobject]@{ Profile = $prof.PSChildName; Default = ($prof.PSChildName -eq $defProf); Account = $name })
                    Add-R 'Outlook' ("Profile '{0}'{1}" -f $prof.PSChildName, $(if ($prof.PSChildName -eq $defProf) { ' (default)' } else { '' })) $name
                }
            }
        }
        $olRows | Export-Csv (Join-Path $od2 'OutlookAccounts.csv') -NoTypeInformation
        if (-not $olRows.Count) { Add-R 'Outlook' 'Classic Outlook accounts' '(none found)' 'INFO' }
    } catch { Add-L 'Outlook' $_.Exception.Message 'ERROR' }

    # ---- 9. Wallpaper -------------------------------------------------------------
    try {
        $wd = Join-Path $out 'Wallpaper'
        New-Item -ItemType Directory -Path $wd -Force | Out-Null
        $wp = Get-RegValue 'HKCU:\Control Panel\Desktop' 'WallPaper'
        $style = Get-RegValue 'HKCU:\Control Panel\Desktop' 'WallpaperStyle'
        $tile = Get-RegValue 'HKCU:\Control Panel\Desktop' 'TileWallpaper'
        $btype = Get-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Wallpapers' 'BackgroundType'
        [pscustomobject]@{ WallPaper = $wp; WallpaperStyle = $style; TileWallpaper = $tile; BackgroundType = $btype } | Export-Csv (Join-Path $wd 'Wallpaper.csv') -NoTypeInformation
        if ($wp -and (Test-Path $wp)) { Copy-Item $wp $wd -Force }
        $tw = "$env:APPDATA\Microsoft\Windows\Themes\TranscodedWallpaper"
        if (Test-Path $tw) { Copy-Item $tw (Join-Path $wd 'TranscodedWallpaper.jpg') -Force }
        $kind = switch ($btype) { 0 { 'picture' } 1 { 'solid color' } 2 { 'slideshow' } 3 { 'Spotlight' } default { 'picture' } }
        # Slideshow: the source folder lives in slideshow.ini (ImagesRootPath); interval/shuffle in the registry
        $ssIni = "$env:APPDATA\Microsoft\Windows\Themes\slideshow.ini"
        if (Test-Path $ssIni) {
            Copy-Item $ssIni $wd -Force
            $ssPath = @(Get-Content $ssIni -ErrorAction SilentlyContinue | Where-Object { $_ -match '^ImagesRootPath=' } | ForEach-Object { $_.Substring(15) }) | Select-Object -First 1
            if ($ssPath) { Add-R 'Wallpaper' 'Slideshow folder' $ssPath $(if ($ssPath -match '\\OneDrive') { 'IN-ONEDRIVE' } else { 'OK' }) }
        }
        $null = Export-RegKey 'HKCU\Control Panel\Personalization\Desktop Slideshow' (Join-Path $wd 'DesktopSlideshow.reg')
        $null = Export-RegKey 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Wallpapers' (Join-Path $wd 'Wallpapers.reg')
        Add-R 'Wallpaper' 'Current' ("{0} ({1}){2}" -f $wp, $kind, $(if ($wp -match '\\OneDrive') { ' - in OneDrive' } else { '' })) $(if ($wp -match '\\OneDrive') { 'IN-ONEDRIVE' } else { 'OK' })
    } catch { Add-L 'Wallpaper' $_.Exception.Message 'ERROR' }

    # ---- 10. Fonts and display ----------------------------------------------------
    try {
        $fd = Join-Path $out 'Display'
        New-Item -ItemType Directory -Path $fd -Force | Out-Null
        $null = Export-RegKey 'HKCU\Control Panel\Desktop' (Join-Path $fd 'ControlPanel-Desktop.reg')
        $null = Export-RegKey 'HKCU\Software\Microsoft\Accessibility' (Join-Path $fd 'Accessibility.reg')
        $null = Export-RegKey 'HKCU\Software\Microsoft\Windows NT\CurrentVersion\Fonts' (Join-Path $fd 'UserFonts.reg')
        $null = Export-RegKey 'HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' (Join-Path $fd 'Personalize.reg')
        $uf = "$env:LOCALAPPDATA\Microsoft\Windows\Fonts"
        $nf = if (Test-Path $uf) { @(Get-ChildItem $uf -File).Count } else { 0 }
        Add-R 'Display' 'Per-user fonts' $nf
        Add-R 'Display' 'Text size (TextScaleFactor)' ([string](Get-RegValue 'HKCU:\Software\Microsoft\Accessibility' 'TextScaleFactor'))
        Add-R 'Display' 'LogPixels (DPI override)' ([string](Get-RegValue 'HKCU:\Control Panel\Desktop' 'LogPixels'))
        Add-R 'Display' 'ClearType (FontSmoothingType)' ([string](Get-RegValue 'HKCU:\Control Panel\Desktop' 'FontSmoothingType'))
        Add-R 'Display' 'Dark mode (AppsUseLightTheme)' ([string](Get-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'AppsUseLightTheme'))
    } catch { Add-L 'Display' $_.Exception.Message 'ERROR' }

    # ---- 11. Store apps -------------------------------------------------------------
    try {
        $apps = @(Get-AppxPackage -ErrorAction Stop | Select-Object Name, Version, PackageFamilyName, SignatureKind, NonRemovable, InstallLocation)
        $apps | Export-Csv (Join-Path $out 'StoreApps.csv') -NoTypeInformation
        Add-R 'StoreApps' 'Registered for this user' $apps.Count
    } catch { Add-L 'StoreApps' $_.Exception.Message 'ERROR' }

    # ---- 12. Printers ---------------------------------------------------------------
    try {
        $def = Get-CimInstance Win32_Printer -Filter 'Default=TRUE' -ErrorAction SilentlyContinue | Select-Object -First 1
        $prn = @(Get-Printer -ErrorAction Stop | Select-Object Name, Type, PortName, DriverName, ComputerName, ShareName, @{ n = 'Default'; e = { $def -and $_.Name -eq $def.Name } })
        $prn | Export-Csv (Join-Path $out 'Printers.csv') -NoTypeInformation
        foreach ($p in $prn) {
            $kind = if ($p.Type -eq 'Connection' -or $p.Name -like '\\*') { 'SERVER SHARE (per user - reconnect after move)' } else { "local/direct, port $($p.PortName) (whole PC - survives)" }
            Add-R 'Printers' $p.Name ("{0}{1}" -f $kind, $(if ($p.Default) { ' [DEFAULT]' } else { '' }))
        }
    } catch { Add-L 'Printers' $_.Exception.Message 'ERROR' }

    # ---- 13. Taskbar pins, Credential Manager, Wi-Fi -------------------------------
    try {
        $tb = "$env:APPDATA\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar"
        if (Test-Path $tb) { Copy-Item $tb (Join-Path $out 'TaskbarPins') -Recurse -Force -ErrorAction SilentlyContinue; Add-R 'Taskbar' 'Pinned shortcuts' (@(Get-ChildItem $tb -File).Count) }
        $null = Export-RegKey 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband' (Join-Path $out 'TaskbarPins\Taskband.reg')
    } catch { Add-L 'Taskbar' $_.Exception.Message 'ERROR' }
    try {
        $ck = & cmdkey.exe /list 2>&1
        $targets = @($ck | Where-Object { $_ -match 'Target:' } | ForEach-Object { ($_ -split 'Target:', 2)[1].Trim() })
        $targets | Set-Content (Join-Path $out 'CredentialManager-Targets.txt') -Encoding ASCII
        Add-R 'Credentials' 'Saved Windows credentials (names only; must be re-entered after the move)' $targets.Count
        if ($targets.Count) { $todo.Add("Windows Credential Manager has $($targets.Count) saved sign-in(s) (CredentialManager-Targets.txt): they do not survive the move; re-enter after.") }
    } catch { Add-L 'Credentials' $_.Exception.Message 'ERROR' }
    try {
        $wl = & netsh.exe wlan show profiles 2>&1
        $ssid = @($wl | Where-Object { $_ -match 'All User Profile\s*:' } | ForEach-Object { ($_ -split ':', 2)[1].Trim() })
        $ssid | Set-Content (Join-Path $out 'WiFi-Profiles.txt') -Encoding ASCII
        Add-R 'WiFi' 'Saved networks (whole PC - survive)' $ssid.Count
    } catch { Add-L 'WiFi' $_.Exception.Message 'ERROR' }

    # ---- Accounts that point at the OLD organization --------------------------------
    $personal = '(?i)@(gmail|googlemail|outlook|hotmail|live|msn|icloud|me|yahoo|aol|proton(mail)?)\.'
    foreach ($r in $profRows) {
        if ($r.SignedInAs -and $r.SignedInAs -notmatch $personal) {
            $todo.Add(("{0} profile '{1}' is signed in to the work account {2}: after the move, sign it in to the new account (bookmarks come back from the HTML export)." -f $r.Browser, $r.ProfileDir, $r.SignedInAs))
        }
    }
    foreach ($o in @($od)) {
        if ($o -and $o.Account -like 'Business*' -and $o.Email) {
            $todo.Add(("OneDrive is linked to the work account {0} ({1}): after the move, unlink it and sign OneDrive in with the new account; rename (do not delete) the old folder until the user confirms." -f $o.Email, $o.Folder))
        }
    }

    # ---- Password export list -----------------------------------------------------
    foreach ($p in $pwPages) {
        $todo.Add(("Export saved passwords: {0} profile '{1}' -> {2} -> Export, confirm with Windows password, save to Downloads as {0}-{3}-passwords.csv" -f $p.Browser, $p.ProfileDir, $p.Page, ($p.ProfileDir -replace ' ', '')))
    }

    # ---- Write record --------------------------------------------------------------
    $results | Export-Csv (Join-Path $out "Results-$stamp.csv") -NoTypeInformation
    $log | Export-Csv (Join-Path $out "Log-$stamp.csv") -NoTypeInformation
    $sum = New-Object System.Text.StringBuilder
    [void]$sum.AppendLine("Profile capture  $env:COMPUTERNAME  $env:USERDOMAIN\$user  $(Get-Date -Format 'yyyy-MM-dd HH:mm')")
    [void]$sum.AppendLine("Folder: $out")
    [void]$sum.AppendLine('')
    foreach ($g in ($results | Group-Object Section)) {
        [void]$sum.AppendLine("[$($g.Name)]")
        foreach ($r in $g.Group) { [void]$sum.AppendLine(("  {0,-34} {1}{2}" -f $r.Item, $r.Value, $(if ($r.Status -ne 'OK') { "  <$($r.Status)>" } else { '' }))) }
    }
    [void]$sum.AppendLine('')
    [void]$sum.AppendLine('BY HAND BEFORE THE MOVE:')
    if ($todo.Count) { $i = 1; foreach ($t in $todo) { [void]$sum.AppendLine("  $i. $t"); $i++ } } else { [void]$sum.AppendLine('  nothing') }
    $errs = @($log | Where-Object { $_.Level -ne 'INFO' })
    if ($errs.Count) { [void]$sum.AppendLine(''); [void]$sum.AppendLine("WARNINGS/ERRORS: $($errs.Count) (see Log-$stamp.csv)"); foreach ($e in $errs) { [void]$sum.AppendLine("  $($e.Level) $($e.Section): $($e.Message)") } }
    $sumText = $sum.ToString()
    [IO.File]::WriteAllText((Join-Path $out 'Summary.txt'), $sumText, (New-Object System.Text.UTF8Encoding $false))
    Write-Host $sumText

    # ---- Offer to open the password export pages -----------------------------------
    if ($pwPages.Count -and -not $NoPrompt) {
        $ans = Read-Host "Open the $($pwPages.Count) password export page(s) now? (Y/N)"
        if ($ans -match '^[Yy]') {
            foreach ($p in $pwPages) {
                $exe = @($p.Exe | Where-Object { Test-Path $_ }) | Select-Object -First 1
                if ($exe) {
                    $argList = @("--profile-directory=`"$($p.ProfileDir)`"", $p.Page)
                    if ($p.Browser -eq 'Opera') { $argList = @($p.Page) }
                    Start-Process -FilePath $exe -ArgumentList $argList
                    Write-Host "Opened $($p.Browser) $($p.ProfileDir): click Export passwords, save to Downloads." -ForegroundColor Yellow
                } else { Write-Host "$($p.Browser): browser program not found - open $($p.Page) by hand." -ForegroundColor Yellow }
            }
        }
    }
    Write-Host "Done. Record: $out" -ForegroundColor Green
}

Save-ProfileCapture @args
