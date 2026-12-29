[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("Install", "Uninstall", "Check")]
    [string]$Action = "Install",

    [string]$GameRoot,

    [string]$StateDirectory,

    [switch]$SkipProcessCheck
)

# Compatibility is decided by structural features (index anchors, required asar
# entries, hotkey-binding signatures, mod markers), never by whole-file hashes,
# so Chinese-patch or game updates do not invalidate the installer.

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$Script:ScriptPath = [IO.Path]::GetFullPath($MyInvocation.MyCommand.Path)
$Script:ModDirectory = Split-Path -Parent $Script:ScriptPath
$Script:ManifestPath = Join-Path $Script:ModDirectory "mod-manifest.json"
if ($StateDirectory) {
    $Script:StateBaseDirectory = [IO.Path]::GetFullPath($StateDirectory)
}
else {
    if (-not $env:LOCALAPPDATA) { throw "LOCALAPPDATA is unavailable; pass -StateDirectory explicitly." }
    $Script:StateBaseDirectory = Join-Path $env:LOCALAPPDATA "AntimatterDimensionsHoldKeysMod"
}
$Script:ProcessName = "Antimatter Dimensions"
$Script:Utf8 = New-Object Text.UTF8Encoding($false, $true)
$Script:ModEntryPaths = @("AppFiles/js/hold-keys-main.js", "AppFiles/js/hold-keys.js", "AppFiles/stylesheets/hold-keys.css")

function Write-Step {
    param([string]$Message)
    Write-Host "[AD HoldKeys] $Message"
}

function Write-Warning-Step {
    param([string]$Message)
    Write-Host "[AD HoldKeys] WARNING: $Message" -ForegroundColor Yellow
}

function Write-Failure {
    param([string]$Message)
    Write-Host "[AD HoldKeys] ERROR: $Message" -ForegroundColor Red
}

function Get-Sha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($algorithm.ComputeHash($stream))).Replace("-", "")
    }
    finally {
        $algorithm.Dispose()
        $stream.Dispose()
    }
}

function Get-BytesSha256 {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($algorithm.ComputeHash($Bytes))).Replace("-", "")
    }
    finally {
        $algorithm.Dispose()
    }
}

function Read-JsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    $encoding = New-Object Text.UTF8Encoding($false, $true)
    return ([IO.File]::ReadAllText($Path, $encoding) | ConvertFrom-Json)
}

function Remove-TemporaryFile {
    param([string]$Path)
    try { [IO.File]::Delete($Path) }
    catch { Write-Warning-Step "Could not remove temporary file: $Path" }
}

function Get-NormalizedFullPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    return ([IO.Path]::GetFullPath($Path)).TrimEnd([char[]]@('\', '/'))
}

function Resolve-GameRoot {
    param([string]$RequestedRoot)

    if (-not $RequestedRoot) {
        $RequestedRoot = Split-Path -Parent $Script:ModDirectory
    }

    $resolved = Get-NormalizedFullPath -Path $RequestedRoot
    if (Test-Path -LiteralPath $resolved -PathType Leaf) {
        if ((Split-Path -Leaf $resolved) -ieq "Antimatter Dimensions.exe") {
            $resolved = Split-Path -Parent $resolved
        }
        elseif ((Split-Path -Leaf $resolved) -ieq "app.asar") {
            $resolved = Split-Path -Parent (Split-Path -Parent $resolved)
        }
        else {
            throw "The selected file is not the game executable or resources/app.asar: $resolved"
        }
    }
    elseif (Test-Path -LiteralPath $resolved -PathType Container) {
        if ((Split-Path -Leaf $resolved) -ieq "resources") {
            $resolved = Split-Path -Parent $resolved
        }
    }
    else {
        throw "Game path does not exist: $resolved"
    }

    $exePath = Join-Path $resolved "Antimatter Dimensions.exe"
    $asarPath = Join-Path $resolved "resources\app.asar"
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $asarPath -PathType Leaf)) {
        throw "The selected directory is not a supported Antimatter Dimensions installation: $resolved"
    }
    return $resolved
}

function Assert-Records {
    param([object[]]$Records, [string[]]$Paths, [switch]$Local)
    if ($Records.Count -ne $Paths.Count) { throw 'Manifest payload count mismatch.' }
    $seen = @{}
    foreach ($item in $Records) {
        $path = [string]$item.archivePath
        if ($Paths -cnotcontains $path -or $seen.ContainsKey($path) -or
            ($item.size -isnot [int] -and $item.size -isnot [long]) -or $item.size -le 0 -or
            $item.sha256 -isnot [string] -or $item.sha256 -notmatch '\A[0-9a-f]{64}\z') {
            throw "Invalid or duplicate manifest entry: $path"
        }
        $seen[$path] = $true
        if ($Local -and ([string]$item.source -replace '\\', '/') -notmatch '\Apayload/[\w.-]+\.(js|css)\z') {
            throw "Invalid payload source for $path."
        }
    }
}

function Initialize-Manifest {
    $m = $Script:Manifest
    if ($m.schemaVersion -ne 2 -or $m.modVersion -cnotmatch '\A\d+\.\d+\.\d+\z' -or
        $m.indexMarker -cne ('AD-HOLDKEYS-MOD:' + $m.modVersion)) { throw 'Unsupported HoldKeys manifest.' }
    Assert-Records -Records $m.payload -Paths $Script:ModEntryPaths -Local
    Assert-Records -Records $m.originalFiles -Paths @('main.js') -Local
    $Script:PayloadByMarker = @{}
    $Script:PayloadByMarker[$m.indexMarker] = $m.payload
    $known = @($m.upgrade.knownMarkers)
    foreach ($v in $m.upgrade.versions) {
        $marker = [string]$v.marker
        if ($marker -cnotmatch '\AAD-HOLDKEYS-MOD:\d+\.\d+\.\d+\z' -or $known -cnotcontains $marker -or
            $Script:PayloadByMarker.ContainsKey($marker)) { throw "Invalid or duplicate upgrade marker: $marker" }
        Assert-Records -Records $v.payload -Paths $Script:ModEntryPaths
        $Script:PayloadByMarker[$marker] = $v.payload
    }
    if ($known.Count -ne ($Script:PayloadByMarker.Count - 1)) { throw 'Inconsistent upgrade.knownMarkers and upgrade.versions.' }
    foreach ($value in @($m.compat.scriptAnchor, $m.compat.styleAnchor, $m.compat.modScriptTag, $m.compat.modStyleTag)) {
        if ([string]::IsNullOrWhiteSpace($value)) { throw 'Empty index anchor or tag in manifest.' }
    }
    if (-not $m.compat.hotkeySignatures -or -not $m.compat.requiredEntries) { throw 'Missing game compatibility checks.' }
}

function Assert-PayloadIntegrity {
    foreach ($item in @($Script:Manifest.payload) + @($Script:Manifest.originalFiles)) {
        $source = Join-Path $Script:ModDirectory $item.source
        if ((Get-Item -LiteralPath $source).Length -ne $item.size -or (Get-Sha256 -Path $source) -ne $item.sha256) {
            throw "Mod payload failed size or SHA-256 verification: $source"
        }
    }
}

function Read-AsarHeader {
    param([Parameter(Mandatory = $true)][string]$Path)
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    $reader = New-Object IO.BinaryReader($stream, (New-Object Text.UTF8Encoding($false)), $true)
    try {
        if ($stream.Length -lt 16) { throw "ASAR is too small to contain a valid header." }
        $pickleLength = $reader.ReadUInt32()
        $headerPayloadLength = $reader.ReadUInt32()
        $stringPayloadLength = $reader.ReadUInt32()
        $jsonLength = $reader.ReadUInt32()
        if ($pickleLength -ne 4 -or $jsonLength -lt 2 -or $jsonLength -gt 104857600) {
            throw "ASAR header fields are invalid."
        }
        $paddedJsonLength = [int](($jsonLength + 3) -band -4)
        $dataOffset = 16L + $paddedJsonLength
        if ($headerPayloadLength -ne (8 + $paddedJsonLength) -or
            $stringPayloadLength -ne (4 + $paddedJsonLength) -or
            $dataOffset -gt $stream.Length) {
            throw "ASAR pickle lengths are inconsistent."
        }
        $jsonBytes = $reader.ReadBytes([int]$jsonLength)
        if ($jsonBytes.Length -ne $jsonLength) { throw "ASAR header is truncated." }
        $json = $Script:Utf8.GetString($jsonBytes)
        return [pscustomobject]@{
            Tree = $json | ConvertFrom-Json
            DataOffset = $dataOffset
            JsonLength = [int]$jsonLength
            ArchiveLength = $stream.Length
        }
    }
    finally {
        $reader.Dispose()
        $stream.Dispose()
    }
}

function Get-AsarEntry {
    param(
        [Parameter(Mandatory = $true)][object]$Tree,
        [Parameter(Mandatory = $true)][string]$ArchivePath
    )
    $parts = @(@($ArchivePath -split '[\\/]') | Where-Object { $_ })
    $files = $Tree.files
    for ($index = 0; $index -lt $parts.Count; $index += 1) {
        $property = $files.PSObject.Properties[$parts[$index]]
        if (-not $property) { return $null }
        if ($property.Name -cne $parts[$index] -or $null -eq $property.Value) { throw "Invalid or case-conflicting entry: $ArchivePath" }
        $entry = $property.Value
        if ($index -eq $parts.Count - 1) { return $entry }
        $childFiles = $entry.PSObject.Properties["files"]
        if (-not $childFiles) { throw "ASAR path collision: $ArchivePath" }
        $files = $childFiles.Value
    }
    return $null
}

function Set-AsarEntry {
    param(
        [Parameter(Mandatory = $true)][object]$Tree,
        [Parameter(Mandatory = $true)][string]$ArchivePath,
        [Parameter(Mandatory = $true)][object]$Entry
    )
    $parts = @(@($ArchivePath -split '[\\/]') | Where-Object { $_ })
    $files = $Tree.files
    for ($index = 0; $index -lt $parts.Count - 1; $index += 1) {
        $property = $files.PSObject.Properties[$parts[$index]]
        if (-not $property) {
            $directoryEntry = [pscustomobject]@{ files = [pscustomobject]@{} }
            $files | Add-Member -MemberType NoteProperty -Name $parts[$index] -Value $directoryEntry
            $property = $files.PSObject.Properties[$parts[$index]]
        }
        $childFiles = $property.Value.PSObject.Properties["files"]
        if (-not $childFiles) {
            throw "ASAR path collides with a file while adding $ArchivePath"
        }
        $files = $childFiles.Value
    }
    $leaf = $parts[$parts.Count - 1]
    $existing = $files.PSObject.Properties[$leaf]
    if ($existing) {
        $existing.Value = $Entry
    }
    else {
        $files | Add-Member -MemberType NoteProperty -Name $leaf -Value $Entry
    }
}

function Remove-AsarEntry {
    param(
        [Parameter(Mandatory = $true)][object]$Tree,
        [Parameter(Mandatory = $true)][string]$ArchivePath
    )
    $parts = @(@($ArchivePath -split '[\\/]') | Where-Object { $_ })
    $files = $Tree.files
    for ($index = 0; $index -lt $parts.Count - 1; $index += 1) {
        $property = $files.PSObject.Properties[$parts[$index]]
        if (-not $property) { return }
        $childFiles = $property.Value.PSObject.Properties["files"]
        if (-not $childFiles) { return }
        $files = $childFiles.Value
    }
    $leaf = $parts[$parts.Count - 1]
    $files.PSObject.Properties.Remove($leaf) | Out-Null
}

function Assert-PackedEntry {
    param($Header, $Entry, [string]$InternalPath)
    if (-not $Entry -or $Entry.PSObject.Properties['link'] -or $Entry.PSObject.Properties['files'] -or
        ($Entry.PSObject.Properties['unpacked'] -and $Entry.unpacked) -or
        ($Entry.size -isnot [int] -and $Entry.size -isnot [long]) -or $Entry.size -lt 0 -or
        [string]$Entry.offset -notmatch '\A[0-9]+\z' -or
        [long]$Entry.offset -gt ($Header.ArchiveLength - $Header.DataOffset - [long]$Entry.size)) {
        throw "Missing, unpacked or invalid ASAR entry: $InternalPath"
    }
}

function Read-AsarFileBytes {
    param(
        [Parameter(Mandatory = $true)][string]$ArchivePath,
        [Parameter(Mandatory = $true)][object]$Header,
        [Parameter(Mandatory = $true)][string]$InternalPath
    )
    $entry = Get-AsarEntry -Tree $Header.Tree -ArchivePath $InternalPath
    Assert-PackedEntry $Header $entry $InternalPath
    $size = [long]$entry.size
    if ($size -gt [int]::MaxValue) { throw "ASAR entry is too large to read: $InternalPath" }

    $stream = [IO.File]::Open($ArchivePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        $stream.Position = [int64]$Header.DataOffset + [int64]$entry.offset
        $bytes = New-Object byte[] ([int]$size)
        $read = 0
        while ($read -lt $bytes.Length) {
            $count = $stream.Read($bytes, $read, $bytes.Length - $read)
            if ($count -le 0) { throw "ASAR entry is truncated: $InternalPath" }
            $read += $count
        }
        return ,$bytes
    }
    finally {
        $stream.Dispose()
    }
}

function Read-AsarText {
    param(
        [Parameter(Mandatory = $true)][string]$AsarPath,
        [Parameter(Mandatory = $true)][object]$Header,
        [Parameter(Mandatory = $true)][string]$InternalPath
    )
    $bytes = Read-AsarFileBytes -ArchivePath $AsarPath -Header $Header -InternalPath $InternalPath
    return $Script:Utf8.GetString($bytes)
}

function Copy-StreamRange {
    param(
        [Parameter(Mandatory = $true)][IO.Stream]$SourceStream,
        [Parameter(Mandatory = $true)][IO.Stream]$DestinationStream,
        [Parameter(Mandatory = $true)][int64]$Count
    )
    $buffer = New-Object byte[] 1048576
    $remaining = $Count
    while ($remaining -gt 0) {
        $wanted = [int][Math]::Min($buffer.Length, $remaining)
        $read = $SourceStream.Read($buffer, 0, $wanted)
        if ($read -le 0) { throw "Unexpected end of ASAR data while copying." }
        $DestinationStream.Write($buffer, 0, $read)
        $remaining -= $read
    }
}

function Copy-FileBytes {
    param([string]$Source, [string]$Destination)
    [IO.File]::Copy($Source, $Destination, $false)
}

function Assert-GameNotRunning {
    if ($SkipProcessCheck) { return }
    $running = @(Get-Process -Name $Script:ProcessName -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) {
        throw "Antimatter Dimensions is running. Fully exit the game and run this action again."
    }
}

function Get-VerifiedPayloadBytes {
    param([Parameter(Mandatory = $true)][string]$ArchivePath)
    foreach ($payload in @($Script:Manifest.payload)) {
        if ([string]$payload.archivePath -ne $ArchivePath) { continue }
        $source = Join-Path $Script:ModDirectory ([string]$payload.source)
        $bytes = [IO.File]::ReadAllBytes($source)
        if ($bytes.LongLength -ne [int64]$payload.size) {
            throw "Payload size failed verification: $($payload.source)"
        }
        if ((Get-BytesSha256 -Bytes $bytes) -ne ([string]$payload.sha256).ToUpperInvariant()) {
            throw "Payload failed SHA-256 verification: $($payload.source)"
        }
        return ,$bytes
    }
    throw "Manifest payload entry was not found: $ArchivePath"
}

function Find-UniqueMatch {
    param([string]$Text, [string]$Pattern, [string]$Description)
    $found = [regex]::Matches($Text, $Pattern)
    if ($found.Count -ne 1) { throw "Expected exactly one $Description; found $($found.Count)." }
    return $found[0]
}

function Get-MainAnchors {
    param([string]$Text)
    $path = Find-UniqueMatch $Text '(?m)^\uFEFF?const[ \t]+path[ \t]*=[ \t]*require\((["''])path\1\);?[ \t]*\r?\n' 'path require in main.js'
    $create = Find-UniqueMatch $Text '(?m)^[ \t]*function[ \t]+createWindow[ \t]*\(' 'createWindow declaration'
    $window = Find-UniqueMatch $Text '(?m)^[ \t]*(?:(?:const|let|var)[ \t]+)?mainWindow[ \t]*=[ \t]*new[ \t]+BrowserWindow[ \t]*\(' 'mainWindow construction'
    $load = Find-UniqueMatch $Text '(?m)^[ \t]*mainWindow\.loadFile\((["''])AppFiles/index\.html\1\)' 'game loadFile call'
    $comment = [regex]::Matches($Text, '(?m)^  // and load the index\.html of the app\.[ \t]*\r?$')
    if ($comment.Count -gt 1) { throw 'Ambiguous main.js load anchor.' }
    $attach = $load.Index
    if ($comment.Count -eq 1) { $attach = $comment[0].Index }
    if ($path.Index -ge $create.Index -or $create.Index -ge $window.Index -or $window.Index -ge $attach -or $attach -gt $load.Index) {
        throw 'Unexpected main.js anchor order.'
    }
    return [pscustomobject]@{ PathEnd = $path.Index + $path.Length; Window = $window.Index; Attach = $attach; Load = $load.Index; Create = $create.Index }
}

function Get-MainHooks {
    param([string]$NewLine)
    $lines = @(
        "const holdKeysMain = require('./AppFiles/js/hold-keys-main')"
        ''
        "app.commandLine.appendSwitch('disable-background-timer-throttling')"
        "app.commandLine.appendSwitch('disable-renderer-backgrounding')"
        "app.commandLine.appendSwitch('disable-backgrounding-occluded-windows')"
        'holdKeysMain.install()'
        ''
    )
    return [pscustomobject]@{ Install = $lines -join $NewLine; Attach = '  holdKeysMain.attachWindow(mainWindow)' + $NewLine + $NewLine }
}

function ConvertTo-ModdedMainJsText {
    param([Parameter(Mandatory = $true)][string]$Text)
    if ($Text -match 'hold-keys|holdKeysMain|AD-HOLDKEYS-MOD') { throw 'Unexpected HoldKeys code in main.js.' }
    $anchors = Get-MainAnchors $Text
    $nl = "`n"
    if ($Text.Contains("`r`n")) { $nl = "`r`n" }
    $hooks = Get-MainHooks $nl
    return $Text.Insert($anchors.Attach, $hooks.Attach).Insert($anchors.PathEnd, $hooks.Install)
}

function ConvertTo-OriginalMainJsText {
    param([Parameter(Mandatory = $true)][string]$Text)
    # Remove only complete blocks, never restore an old main.js over another patch.
    $hooks = Get-MainHooks "`n"
    $installPattern = '(?m)^' + [regex]::Escape($hooks.Install).Replace('\n', '\r?\n')
    $attachPattern = '(?m)^' + [regex]::Escape($hooks.Attach).Replace('\n', '\r?\n')
    $install = Find-UniqueMatch $Text $installPattern 'HoldKeys install block'
    $attach = Find-UniqueMatch $Text $attachPattern 'HoldKeys attach block'
    if ($install.Index -ge $attach.Index) { throw 'Invalid HoldKeys hook order.' }
    $clean = $Text.Remove($attach.Index, $attach.Length).Remove($install.Index, $install.Length)
    if ($clean -match 'hold-keys|holdKeysMain|AD-HOLDKEYS-MOD' -or $clean -cnotmatch 'function\s+createWindow\s*\(') {
        throw 'Unrecognized or incomplete HoldKeys hooks in main.js.'
    }
    return $clean
}

function Get-IndexAnchors {
    param([string]$Html)
    $compat = $Script:Manifest.compat
    $js = Find-UniqueMatch $Html ([regex]::Escape($compat.scriptAnchor)) 'game script anchor in index.html'
    $style = Find-UniqueMatch $Html ([regex]::Escape($compat.styleAnchor)) 'style anchor in index.html'
    return [pscustomobject]@{ ScriptEnd = $js.Index + $js.Length; Style = $style.Index }
}

function ConvertTo-PatchedIndexText {
    param([Parameter(Mandatory = $true)][string]$Html)
    if ($Html -match 'AD-HOLDKEYS-MOD|hold-keys') { throw 'Unexpected HoldKeys references in index.html.' }
    $anchors = Get-IndexAnchors $Html
    $nl = "`n"
    if ($Html.Contains("`r`n")) { $nl = "`r`n" }
    $scriptBlock = $nl + '  <!-- ' + $Script:Manifest.indexMarker + ' -->' + $nl + '  ' + $Script:Manifest.compat.modScriptTag
    $styleBlock = '  ' + $Script:Manifest.compat.modStyleTag + $nl
    if ($anchors.Style -lt $anchors.ScriptEnd) { return $Html.Insert($anchors.ScriptEnd, $scriptBlock).Insert($anchors.Style, $styleBlock) }
    return $Html.Insert($anchors.Style, $styleBlock).Insert($anchors.ScriptEnd, $scriptBlock)
}

function Get-IndexMarker {
    param([string]$Html)
    if ($Html -notmatch 'AD-HOLDKEYS-MOD') { return $null }
    $match = Find-UniqueMatch $Html '<!-- (AD-HOLDKEYS-MOD:[0-9]+\.[0-9]+\.[0-9]+) -->' 'HoldKeys marker comment'
    $marker = $match.Groups[1].Value
    if (-not $Script:PayloadByMarker.ContainsKey($marker)) { throw "Unknown HoldKeys version: $marker" }
    return $marker
}

function ConvertTo-StrippedIndexText {
    param([Parameter(Mandatory = $true)][string]$Html)
    $marker = Get-IndexMarker $Html
    $compat = $Script:Manifest.compat
    # Reverse the inserted whitespace, even if one of the tags was removed.
    $parts = @($compat.modScriptTag, $compat.modStyleTag)
    if ($marker) { $parts += "<!-- $marker -->" }
    foreach ($part in $parts) {
        if (-not $Html.Contains($part)) { continue }
        $tag = Find-UniqueMatch $Html ([regex]::Escape($part)) 'HoldKeys HTML fragment'
        $start = $tag.Index
        $length = $tag.Length
        $before = $Html.Substring(0, $start)
        $after = $Html.Substring($start + $length)
        if ($before.LastIndexOf('<!--') -gt $before.LastIndexOf('-->') -or
            $before.LastIndexOf('<') -gt $before.LastIndexOf('>') -or
            $before.LastIndexOf('<script', [StringComparison]::OrdinalIgnoreCase) -gt $before.LastIndexOf('</script>', [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Nested HoldKeys HTML fragment.'
        }
        if ($part -ceq $compat.modStyleTag) {
            $suffix = [regex]::Match($after, '\A\r?\n')
            if ($before.EndsWith('  ') -and $suffix.Success) { $start -= 2; $length += 2 + $suffix.Length }
        }
        else {
            $prefix = [regex]::Match($before, '\r?\n  \z')
            if ($prefix.Success) { $start -= $prefix.Length; $length += $prefix.Length }
        }
        $Html = $Html.Remove($start, $length)
    }
    if ($Html -match 'AD-HOLDKEYS-MOD|hold-keys') { throw 'Unknown HoldKeys remnants in index.html.' }
    return $Html
}

function Assert-KnownAssets {
    param([string]$AsarPath, $Header, [string]$Marker, [string[]]$Entries)
    $candidates = @($Script:PayloadByMarker.Keys)
    if ($Marker) { $candidates = @($Marker) }
    foreach ($path in $Entries) {
        $entry = Get-AsarEntry $Header.Tree $path
        Assert-PackedEntry $Header $entry $path
        $sha = $null
        $valid = @()
        foreach ($candidate in $candidates) {
            foreach ($item in $Script:PayloadByMarker[$candidate]) {
                if ($item.archivePath -cne $path -or $entry.size -ne $item.size) { continue }
                if (-not $sha) { $sha = Get-BytesSha256 (Read-AsarFileBytes $AsarPath $Header $path) }
                if ($sha -eq $item.sha256) { $valid += $candidate }
            }
        }
        if ($valid.Count -eq 0) { throw "Unknown, modified or mixed-version HoldKeys asset: $path" }
        $candidates = $valid
    }
}

function Get-ModFingerprint {
    param([string]$AsarPath, [switch]$ForRemoval)
    $header = Read-AsarHeader $AsarPath
    $compat = $Script:Manifest.compat
    foreach ($required in $compat.requiredEntries) {
        $entry = Get-AsarEntry $header.Tree $required
        Assert-PackedEntry $header $entry $required
        if ($entry.size -eq 0) { throw "Empty required ASAR file: $required" }
    }
    $html = Read-AsarText $AsarPath $header 'AppFiles/index.html'
    $main = Read-AsarText $AsarPath $header 'main.js'
    $marker = Get-IndexMarker $html
    $cleanHtml = ConvertTo-StrippedIndexText $html
    $hooked = $main -match 'hold-keys|holdKeysMain|AD-HOLDKEYS-MOD'
    $cleanMain = $main
    if ($hooked) { $cleanMain = ConvertTo-OriginalMainJsText $main }
    $entries = @()
    foreach ($path in $Script:ModEntryPaths) {
        if (Get-AsarEntry $header.Tree $path) { $entries += $path }
    }
    Assert-KnownAssets $AsarPath $header $marker $entries
    $present = $hooked -or $entries.Count -gt 0 -or $html.Length -ne $cleanHtml.Length
    $version = (Read-AsarText $AsarPath $header $Script:Manifest.game.versionFile).Trim().TrimStart([char]0xFEFF)
    if (-not $ForRemoval) {
        if ($version.StartsWith('{')) { $version = [string]($version | ConvertFrom-Json).version }
        if ([string]::IsNullOrWhiteSpace($version)) { throw 'Missing game version.' }
        $app = Read-AsarText $AsarPath $header 'AppFiles/js/app.js'
        foreach ($signature in $compat.hotkeySignatures) {
            if (-not $signature -or -not $app.Contains($signature)) { throw "Missing game hotkey signature: $signature" }
        }
        $null = Get-MainAnchors $cleanMain
        $null = Get-IndexAnchors $cleanHtml
        if ($present) {
            if (-not $marker -or -not $hooked -or $entries.Count -ne 3 -or
                -not $html.Contains($compat.modScriptTag) -or -not $html.Contains($compat.modStyleTag)) {
                throw 'Incomplete HoldKeys installation. Run Uninstall to remove verified remnants first.'
            }
            $a = Get-MainAnchors $main
            $b = Get-IndexAnchors $html
            $installAt = $main.IndexOf('const holdKeysMain', [StringComparison]::Ordinal)
            $attachAt = $main.IndexOf('  holdKeysMain.attachWindow', [StringComparison]::Ordinal)
            $markerAt = $html.IndexOf($marker, [StringComparison]::Ordinal)
            if ($installAt -lt $a.PathEnd -or $installAt -ge $a.Create -or $attachAt -le $a.Window -or $attachAt -ge $a.Load -or
                $markerAt -lt $b.ScriptEnd -or $html.IndexOf($compat.modScriptTag, [StringComparison]::Ordinal) -le $markerAt -or
                $html.IndexOf($compat.modStyleTag, [StringComparison]::Ordinal) -ge $b.Style) { throw 'Misplaced HoldKeys hooks or tags.' }
        }
    }
    return [pscustomobject]@{
        Marker = $marker; Present = $present; Entries = $entries; Main = $main; Html = $html
        CleanMain = $cleanMain; CleanHtml = $cleanHtml; GameVersion = $version; ZhPatchPresent = $html.Contains('AD-ZH-CN-PATCH:')
    }
}

function Get-PackedEntries {
    param([object]$Files)
    foreach ($property in $Files.PSObject.Properties) {
        $entry = $property.Value
        if ($entry.PSObject.Properties['files']) {
            Get-PackedEntries -Files $entry.files
        }
        elseif (-not $entry.PSObject.Properties['link'] -and
                -not ($entry.PSObject.Properties['unpacked'] -and $entry.unpacked)) {
            $entry
        }
    }
}

function Build-AsarVariant {
    param(
        [Parameter(Mandatory = $true)][string]$SourceAsar,
        [Parameter(Mandatory = $true)][string]$OutputPath,
        [Parameter(Mandatory = $true)][byte[]]$IndexBytes,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$EntryUpdates
    )
    $header = Read-AsarHeader -Path $SourceAsar
    $dataLength = $header.ArchiveLength - $header.DataOffset
    $index = [pscustomobject]@{ ArchivePath = 'AppFiles/index.html'; Bytes = $IndexBytes; Remove = $false }
    $updates = @($index) + $EntryUpdates
    foreach ($update in $updates) {
        $old = Get-AsarEntry -Tree $header.Tree -ArchivePath $update.ArchivePath
        if ($old -and (-not $old.PSObject.Properties['offset'] -or $old.PSObject.Properties['integrity'])) {
            throw "Unsupported ASAR entry for replacement: $($update.ArchivePath)"
        }
        Remove-AsarEntry -Tree $header.Tree -ArchivePath $update.ArchivePath
    }

    # Copy only referenced data. Coalesce adjacent files into one sequential read.
    $ranges = New-Object Collections.ArrayList
    $range = $null
    $next = 0L
    foreach ($entry in (Get-PackedEntries $header.Tree.files | Sort-Object { [long]$_.offset })) {
        if ([string]$entry.offset -notmatch '^\d+$' -or [string]$entry.size -notmatch '^\d+$') {
            throw 'Invalid packed ASAR entry.'
        }
        $offset = [long]$entry.offset
        $size = [long]$entry.size
        if ($size -gt $dataLength - $offset) { throw 'ASAR entry exceeds source data.' }
        $entry.offset = $next.ToString([Globalization.CultureInfo]::InvariantCulture)
        if ($size -eq 0) { continue }
        if ($range -and $range.Offset + $range.Size -gt $offset) { throw 'Overlapping packed ASAR entries.' }
        if (-not $range -or $range.Offset + $range.Size -ne $offset) {
            $range = [pscustomobject]@{ Offset = $offset; Size = 0L }
            [void]$ranges.Add($range)
        }
        $range.Size += $size
        $next += $size
    }
    foreach ($update in $updates) {
        if ($update.Remove) { continue }
        $entry = [pscustomobject]@{
            size = $update.Bytes.LongLength
            offset = $next.ToString([Globalization.CultureInfo]::InvariantCulture)
        }
        Set-AsarEntry -Tree $header.Tree -ArchivePath $update.ArchivePath -Entry $entry
        $next += $entry.size
    }

    $json = $header.Tree | ConvertTo-Json -Depth 100 -Compress
    $bytes = $Script:Utf8.GetBytes($json)
    $padded = ($bytes.Length + 3) -band -4
    $source = [IO.File]::OpenRead($SourceAsar)
    $output = $null
    $writer = $null
    try {
        $output = [IO.File]::Open($OutputPath, 'CreateNew', 'Write', 'None')
        $writer = New-Object IO.BinaryWriter($output, $Script:Utf8, $true)
        $writer.Write([uint32]4)
        $writer.Write([uint32](8 + $padded))
        $writer.Write([uint32](4 + $padded))
        $writer.Write([uint32]$bytes.Length)
        $writer.Write($bytes)
        if ($padded -gt $bytes.Length) { $writer.Write((New-Object byte[] ($padded - $bytes.Length))) }
        $writer.Flush()
        foreach ($range in $ranges) {
            $source.Position = $header.DataOffset + $range.Offset
            Copy-StreamRange -SourceStream $source -DestinationStream $output -Count $range.Size
        }
        foreach ($update in $updates) {
            if (-not $update.Remove) { $output.Write($update.Bytes, 0, $update.Bytes.Length) }
        }
        $output.Flush($true)
        if ($output.Length -ne (16L + $padded + $next)) { throw 'Incomplete ASAR write.' }
    }
    finally {
        if ($writer) { $writer.Dispose() }
        if ($output) { $output.Dispose() }
        $source.Dispose()
    }
}


function Initialize-StatePaths {
    param([string]$Root)
    $Script:Root = Get-NormalizedFullPath $Root
    $Script:AsarPath = Join-Path $Script:Root 'resources\app.asar'
    $Script:RootKey = Get-BytesSha256 $Script:Utf8.GetBytes($Script:Root.ToUpperInvariant())
    $Script:StateDirectory = Join-Path $Script:StateBaseDirectory $Script:RootKey
    $Script:StatePath = Join-Path $Script:StateDirectory 'state.json'
    $Script:BackupPath = Join-Path $Script:StateDirectory 'pre-install-app.asar.bak'
    $Script:BackupDigestPath = $Script:BackupPath + '.sha256'
}

function Get-FileDigest {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -ErrorAction Stop)) { return $null }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected a regular file: $Path"
    }
    return Get-Sha256 $Path
}

function Get-BackupDigest {
    # A backup has its own durable digest; never validate it against the
    # current (possibly patched/updated) game or bless arbitrary existing bytes.
    $actual = Get-FileDigest $Script:BackupPath
    $sidecar = Get-FileDigest $Script:BackupDigestPath
    if (-not $actual -and -not $sidecar) { return $null }
    if (-not $actual -or -not $sidecar -or
        [IO.File]::ReadAllText($Script:BackupDigestPath, $Script:Utf8).Trim() -ne $actual) {
        throw "Missing or corrupt safety backup or digest: $Script:BackupPath"
    }
    return $actual
}

function Publish-ImmutableFile {
    param([string]$Path, [string]$Digest, [byte[]]$Bytes, [string]$Source)
    $existing = Get-FileDigest $Path
    if ($existing) {
        if ($existing -ne $Digest) { throw "Refusing to overwrite damaged state object: $Path" }
        return
    }
    $temp = Join-Path $Script:StateDirectory ('.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        if ($Source) { Copy-FileBytes -Source $Source -Destination $temp }
        else { [IO.File]::WriteAllBytes($temp, $Bytes) }
        if ((Get-Sha256 $temp) -ne $Digest) { throw "Failed to verify staged file: $Path" }
        [IO.File]::Move($temp, $Path)
    }
    finally { Remove-TemporaryFile $temp }
}

function New-SafetyBackup {
    param([string]$SourceHash)
    $existing = Get-BackupDigest
    if ($existing) { return $existing }
    Publish-ImmutableFile -Path $Script:BackupPath -Digest $SourceHash -Source $Script:AsarPath
    try {
        $bytes = $Script:Utf8.GetBytes($SourceHash)
        Publish-ImmutableFile -Path $Script:BackupDigestPath -Digest (Get-BytesSha256 $bytes) -Bytes $bytes
    }
    catch {
        Remove-TemporaryFile $Script:BackupPath
        throw
    }
    return Get-BackupDigest
}

function Test-StateOwner {
    param($State)
    return ($State.gameRoot -is [string] -and $State.asarPath -is [string] -and
        [IO.Path]::IsPathRooted($State.gameRoot) -and [IO.Path]::IsPathRooted($State.asarPath) -and
        [string]::Equals((Get-NormalizedFullPath $State.gameRoot), $Script:Root, [StringComparison]::OrdinalIgnoreCase) -and
        [string]::Equals((Get-NormalizedFullPath $State.asarPath), $Script:AsarPath, [StringComparison]::OrdinalIgnoreCase))
}

function Get-ExistingState {
    param([string]$CleanMainHash)
    $backup = Get-BackupDigest
    $stateHash = Get-FileDigest $Script:StatePath
    $record = [pscustomobject]@{ StateHash = $stateHash; Backup = $backup; Previous = $null; Legacy = $false }
    if ($stateHash) {
        $state = Read-JsonFile $Script:StatePath
        if (-not $state -or $state.schemaVersion -ne 2 -or -not (Test-StateOwner $state) -or
            $state.status -cnotin @('installed','uninstalled') -or $state.indexMarker -cne ('AD-HOLDKEYS-MOD:' + $state.modVersion) -or
            -not $Script:PayloadByMarker.ContainsKey($state.indexMarker) -or -not $state.installedAt -or -not $state.updatedAt -or
            $state.indexStyle -cnotin @('anchor','upgraded','stripped') -or -not $backup -or $state.backupSha256 -ne $backup -or
            $state.originalMainSha256 -notmatch '\A[0-9A-Fa-f]{64}\z' -or $state.mainSha256 -notmatch '\A[0-9A-Fa-f]{64}\z' -or
            $state.originalMainObject -cne ('original-main-' + $state.originalMainSha256 + '.js')) {
            throw "Invalid, foreign or incomplete state: $Script:StatePath"
        }
        $objectPath = Join-Path $Script:StateDirectory $state.originalMainObject
        if ((Get-FileDigest $objectPath) -ne $state.originalMainSha256) { throw "Corrupt state original: $objectPath" }
        $record.Previous = $state
    }
    else {
        # The shared, unscoped state is read-only. Neither it nor its old
        # undigested full backup can authorize replacing any game bytes.
        $legacyPath = Join-Path $Script:StateBaseDirectory 'state.json'
        if (Test-Path -LiteralPath $legacyPath) {
            try {
                $legacy = Read-JsonFile $legacyPath
                if ((Test-StateOwner $legacy) -and $legacy.schemaVersion -eq 2 -and $legacy.status -ceq 'installed' -and
                    $legacy.indexMarker -ceq ('AD-HOLDKEYS-MOD:' + $legacy.modVersion) -and $Script:PayloadByMarker.ContainsKey($legacy.indexMarker) -and
                    $legacy.installedAt -and $legacy.originalMainSha256 -eq $CleanMainHash -and
                    (Get-FileDigest (Join-Path $Script:StateBaseDirectory 'original-main.js')) -eq $CleanMainHash) {
                    $record.Previous = $legacy
                    $record.Legacy = $true
                }
            }
            catch { Write-Warning-Step 'Ignoring unreadable legacy state; it will not be overwritten.' }
        }
    }
    return $record
}

function New-ModState {
    param($Record, [string]$Style, [string]$CleanMain, [string]$FinalMain, [string]$SourceHash)
    [void][IO.Directory]::CreateDirectory($Script:StateDirectory)
    $original = $Script:Utf8.GetBytes($CleanMain)
    $sha = Get-BytesSha256 $original
    $name = "original-main-$sha.js"
    Publish-ImmutableFile -Path (Join-Path $Script:StateDirectory $name) -Digest $sha -Bytes $original
    $backup = New-SafetyBackup $SourceHash
    if ($Record.Backup -and $Record.Backup -ne $backup) { throw 'Safety backup changed during preparation.' }
    $now = [DateTime]::UtcNow.ToString('o')
    $installed = $now
    if ($Record.Previous -and $Record.Previous.status -ceq 'installed') {
        $installed = $Record.Previous.installedAt
        if ($installed -is [DateTime]) { $installed = $installed.ToUniversalTime().ToString('o') }
    }
    return [pscustomobject]@{
        schemaVersion = 2
        modVersion = $Script:Manifest.modVersion
        gameRoot = $Script:Root
        asarPath = $Script:AsarPath
        indexMarker = $Script:Manifest.indexMarker
        indexStyle = $Style
        originalMainSha256 = $sha
        originalMainObject = $name
        mainSha256 = Get-BytesSha256 $Script:Utf8.GetBytes($FinalMain)
        backupSha256 = $backup
        status = $(if ($Style -ceq 'stripped') { 'uninstalled' } else { 'installed' })
        installedAt = $installed
        updatedAt = $now
    }
}

function Restore-TransactionFile {
    param([string]$Path, [string]$Rollback, [string]$Previous, [string]$Expected, [bool]$Published)
    $current = Get-FileDigest $Path
    if ($Previous) {
        if ($current -eq $Previous) { return }
        if ((Get-FileDigest $Rollback) -ne $Previous) { throw "Rollback copy missing or changed: $Rollback" }
        if ($current) {
            $rejected = $Rollback + '.rejected'
            [IO.File]::Replace($Rollback, $Path, $rejected, $true)
            if ((Get-FileDigest $Path) -ne $Previous) { throw "Restored file failed verification: $Path" }
            Remove-TemporaryFile $rejected
        }
        else {
            [IO.File]::Move($Rollback, $Path)
            if ((Get-FileDigest $Path) -ne $Previous) { throw "Restored file failed verification: $Path" }
        }
    }
    elseif ($Published -and $current) {
        if ($current -ne $Expected) { throw "Cannot safely remove changed state: $Path" }
        [IO.File]::Delete($Path)
    }
}

function Invoke-AsarTransaction {
    param([string]$Temporary, [string]$SourceHash, [string]$FinalHash, $Record, $State)
    $id = [Guid]::NewGuid().ToString('N')
    $stage = Join-Path $Script:StateDirectory ".$id.tmp"
    $oldState = Join-Path $Script:StateDirectory ".$id.rollback"
    $oldAsar = Join-Path (Split-Path -Parent $Script:AsarPath) ".ad-holdkeys-$id.rollback"
    $archiveAttempted = $false
    $stateAttempted = $false
    $statePublished = $false
    $cleanup = $false
    try {
        $bytes = $Script:Utf8.GetBytes(($State | ConvertTo-Json -Depth 10))
        $stateHash = Get-BytesSha256 $bytes
        [IO.File]::WriteAllBytes($stage, $bytes)
        if ((Get-FileDigest $stage) -ne $stateHash) { throw 'Staged state failed verification.' }
        Assert-GameNotRunning
        if ((Get-FileDigest $Script:AsarPath) -ne $SourceHash -or (Get-FileDigest $Script:StatePath) -ne $Record.StateHash) {
            throw 'Archive or state changed during preparation. Retry with the game closed.'
        }
        # Keep both old files until the live hashes and state references pass.
        # No intermediate status and no non-atomic copy fallback.
        if ($Temporary) {
            $archiveAttempted = $true
            [IO.File]::Replace($Temporary, $Script:AsarPath, $oldAsar, $true)
            if ((Get-FileDigest $oldAsar) -ne $SourceHash -or (Get-FileDigest $Script:AsarPath) -ne $FinalHash) {
                throw 'Replaced archive or rollback copy failed verification.'
            }
        }
        $stateAttempted = $true
        if ($Record.StateHash) {
            [IO.File]::Replace($stage, $Script:StatePath, $oldState, $true)
            if ((Get-FileDigest $oldState) -ne $Record.StateHash) { throw 'State changed during replacement.' }
        }
        else { [IO.File]::Move($stage, $Script:StatePath) }
        $statePublished = $true
        $check = Get-ExistingState $State.originalMainSha256
        if ($check.StateHash -ne $stateHash) { throw 'Published state failed verification.' }
        $cleanup = $true
    }
    catch {
        $reason = $_.Exception.Message
        $errors = @()
        if ($stateAttempted) {
            try { Restore-TransactionFile $Script:StatePath $oldState $Record.StateHash $stateHash $statePublished }
            catch { $errors += $_.Exception.Message }
        }
        if ($archiveAttempted) {
            try { Restore-TransactionFile $Script:AsarPath $oldAsar $SourceHash $FinalHash $true }
            catch { $errors += $_.Exception.Message }
        }
        if ($errors.Count) {
            throw "$reason Rollback incomplete: $($errors -join '; '). Preserve recovery files: $oldAsar ; $oldState"
        }
        $cleanup = $true
        throw "Transaction aborted; original archive and state retained. $reason"
    }
    finally {
        Remove-TemporaryFile $stage
        if ($cleanup) {
            Remove-TemporaryFile $oldAsar
            Remove-TemporaryFile $oldState
        }
    }
}

function Invoke-HoldKeys {
    $removing = $Action -eq 'Uninstall'
    $checking = $Action -eq 'Check'
    if (-not $checking) { Assert-GameNotRunning }
    if (-not $checking -and -not $removing) { Assert-PayloadIntegrity }
    $sourceHash = Get-FileDigest $Script:AsarPath
    $fp = Get-ModFingerprint -AsarPath $Script:AsarPath -ForRemoval:$removing
    $originalHash = Get-BytesSha256 $Script:Utf8.GetBytes($fp.CleanMain)
    $record = Get-ExistingState $originalHash
    Write-Step "Game root: $Script:Root"
    Write-Step "Game version: $($fp.GameVersion); Chinese patch detected: $($fp.ZhPatchPresent)"
    Write-Step "State: $Script:StatePath"
    if ($record.Legacy) { Write-Step 'Verified matching legacy main.js and installation paths.' }
    if ($record.Backup) { Write-Step "Verified backup: $Script:BackupPath" }
    if ($fp.GameVersion -ne $Script:Manifest.game.expectedVersion -and -not $removing) {
        Write-Warning-Step "Game version differs from tested version $($Script:Manifest.game.expectedVersion); structural checks passed."
    }
    $current = $fp.Marker -ceq $Script:Manifest.indexMarker
    $style = 'anchor'
    if ($removing) {
        if (-not $fp.Present) { Write-Step 'HoldKeys is not installed; nothing to remove.'; return }
        $style = 'stripped'
        $html = $fp.CleanHtml
        $main = $fp.CleanMain
    }
    elseif ($fp.Present) {
        $style = 'upgraded'
        $html = $fp.Html.Replace("<!-- $($fp.Marker) -->", "<!-- $($Script:Manifest.indexMarker) -->")
        $main = $fp.Main
    }
    else {
        $html = ConvertTo-PatchedIndexText $fp.Html
        $main = ConvertTo-ModdedMainJsText $fp.Main
        if (-not [string]::Equals((ConvertTo-StrippedIndexText $html), $fp.Html, [StringComparison]::Ordinal) -or
            -not [string]::Equals((ConvertTo-OriginalMainJsText $main), $fp.Main, [StringComparison]::Ordinal)) {
            throw 'Hook injection is not byte-reversible on this game build.'
        }
    }
    if ($checking) {
        if ((Get-FileDigest $Script:AsarPath) -ne $sourceHash) { throw 'Game archive changed during Check.' }
        if ($current) { Write-Step "Result: HoldKeys $($Script:Manifest.modVersion) is installed and intact." }
        elseif ($fp.Present) { Write-Step "Result: $($fp.Marker) verified. Run Install to upgrade." }
        else { Write-Step 'Result: HoldKeys is NOT installed; game is compatible.' }
        return
    }
    if ($current -and -not $removing -and $record.StateHash -and $record.Previous.status -ceq 'installed' -and
        $record.Previous.indexMarker -ceq $fp.Marker -and $record.Previous.originalMainSha256 -eq $originalHash -and
        $record.Previous.mainSha256 -eq (Get-BytesSha256 $Script:Utf8.GetBytes($main))) {
        Write-Step 'HoldKeys is already installed and intact.'
        return
    }
    $temporary = $null
    $finalHash = $sourceHash
    try {
        if ($removing -or -not $current) {
            $updates = @()
            if (-not [string]::Equals($main, $fp.Main, [StringComparison]::Ordinal)) {
                $updates += [pscustomobject]@{ ArchivePath = 'main.js'; Bytes = $Script:Utf8.GetBytes($main); Remove = $false }
            }
            foreach ($path in $Script:ModEntryPaths) {
                if ($removing -and $fp.Entries -cnotcontains $path) { continue }
                $bytes = $null
                if (-not $removing) { $bytes = Get-VerifiedPayloadBytes $path }
                $updates += [pscustomobject]@{ ArchivePath = $path; Bytes = $bytes; Remove = $removing }
            }
            $temporary = Join-Path (Split-Path -Parent $Script:AsarPath) ('.app.asar.holdkeys.' + [Guid]::NewGuid().ToString('N') + '.tmp')
            Write-Step "Building and verifying app.asar ($style)..."
            Build-AsarVariant -SourceAsar $Script:AsarPath -OutputPath $temporary -IndexBytes $Script:Utf8.GetBytes($html) -EntryUpdates $updates
            $result = Get-ModFingerprint -AsarPath $temporary -ForRemoval:$removing
            if (($removing -and $result.Present) -or (-not $removing -and $result.Marker -cne $Script:Manifest.indexMarker) -or
                -not [string]::Equals($result.Html, $html, [StringComparison]::Ordinal) -or
                -not [string]::Equals($result.Main, $main, [StringComparison]::Ordinal)) {
                throw 'Generated ASAR failed final content checks.'
            }
            $finalHash = Get-Sha256 $temporary
        }
        $state = New-ModState $record $style $fp.CleanMain $main $sourceHash
        Invoke-AsarTransaction $temporary $sourceHash $finalHash $record $state
        Write-Step "HoldKeys $($state.status)."
    }
    finally { if ($temporary) { Remove-TemporaryFile $temporary } }
}

try {
    $Script:Manifest = Read-JsonFile -Path $Script:ManifestPath
    Initialize-Manifest
    Initialize-StatePaths (Resolve-GameRoot -RequestedRoot $GameRoot)
    $mutex = New-Object Threading.Mutex($false, ('Local\AD-HoldKeys-' + $Script:RootKey))
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw 'Another HoldKeys operation is in progress for this game directory.' }
        Invoke-HoldKeys
    }
    finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
    exit 0
}
catch {
    Write-Failure -Message $_.Exception.Message
    if ($env:AD_HOLDKEYS_DEBUG -eq '1') { Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray }
    exit 1
}
