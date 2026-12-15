[CmdletBinding()]
param(
    [string[]] $ManifestPath = @(),
    [switch] $SkipInstall,
    [switch] $Force
)

$ErrorActionPreference = "Stop"

function Get-OptionalProperty {
    param(
        [Parameter(Mandatory)] $Object,
        [Parameter(Mandatory)] [string] $Name
    )
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Get-BinEntries {
    param(
        [Parameter(Mandatory)] $Manifest
    )
    $entries = @()

    $sources = @()
    $topBin = Get-OptionalProperty -Object $Manifest -Name "bin"
    if ($null -ne $topBin) { $sources += ,$topBin }

    $arch = Get-OptionalProperty -Object $Manifest -Name "architecture"
    if ($null -ne $arch) {
        $arch64 = Get-OptionalProperty -Object $arch -Name "64bit"
        if ($null -ne $arch64) {
            $archBin = Get-OptionalProperty -Object $arch64 -Name "bin"
            if ($null -ne $archBin) { $sources += ,$archBin }
        }
    }

    foreach ($binDef in $sources) {
        if ($binDef -is [string]) {
            $entries += [PSCustomObject]@{
                Target = $binDef.TrimStart('\', '/')
                Alias  = [System.IO.Path]::GetFileNameWithoutExtension($binDef)
            }
        }
        elseif ($binDef -is [System.Collections.IEnumerable]) {
            foreach ($item in $binDef) {
                if ($item -is [string]) {
                    $entries += [PSCustomObject]@{
                        Target = $item.TrimStart('\', '/')
                        Alias  = [System.IO.Path]::GetFileNameWithoutExtension($item)
                    }
                }
                elseif ($item -is [System.Collections.IEnumerable]) {
                    $arr = @($item)
                    if ($arr.Count -gt 0) {
                        $target = [string]$arr[0]
                        $alias = if ($arr.Count -gt 1 -and -not [string]::IsNullOrWhiteSpace([string]$arr[1])) {
                            [string]$arr[1]
                        } else {
                            [System.IO.Path]::GetFileNameWithoutExtension($target)
                        }
                        $entries += [PSCustomObject]@{
                            Target = $target.TrimStart('\', '/')
                            Alias  = $alias
                        }
                    }
                }
            }
        }
    }

    return $entries
}

function Test-StaticManifest {
    param(
        [Parameter(Mandatory)] [string] $FullPath
    )

    if (-not (Test-Path -LiteralPath $FullPath)) {
        throw "Manifest file not found: $FullPath"
    }

    $raw = Get-Content -LiteralPath $FullPath -Raw -Encoding UTF8
    try {
        $manifest = $raw | ConvertFrom-Json
    }
    catch {
        throw "Invalid JSON in $FullPath : $_"
    }

    foreach ($field in @("version", "description", "homepage", "license")) {
        $val = Get-OptionalProperty -Object $manifest -Name $field
        if ([string]::IsNullOrWhiteSpace([string]$val)) {
            throw "Missing required field '$field' in $FullPath"
        }
    }

    $urls = @()
    $hashes = @()
    $extractDirs = @()

    $topUrl = Get-OptionalProperty -Object $manifest -Name "url"
    if ($null -ne $topUrl) { $urls += @($topUrl) }

    $topHash = Get-OptionalProperty -Object $manifest -Name "hash"
    if ($null -ne $topHash) { $hashes += @($topHash) }

    $topExtract = Get-OptionalProperty -Object $manifest -Name "extract_dir"
    if ($null -ne $topExtract) { $extractDirs += @($topExtract) }

    $arch = Get-OptionalProperty -Object $manifest -Name "architecture"
    if ($null -ne $arch) {
        foreach ($archName in @("64bit", "32bit", "arm64")) {
            $archObj = Get-OptionalProperty -Object $arch -Name $archName
            if ($null -ne $archObj) {
                $u = Get-OptionalProperty -Object $archObj -Name "url"
                $h = Get-OptionalProperty -Object $archObj -Name "hash"
                $e = Get-OptionalProperty -Object $archObj -Name "extract_dir"
                if ($null -ne $u) { $urls += @($u) }
                if ($null -ne $h) { $hashes += @($h) }
                if ($null -ne $e) { $extractDirs += @($e) }
            }
        }
    }

    if ($urls.Count -eq 0) {
        throw "No download URL found in $FullPath"
    }
    if ($hashes.Count -eq 0) {
        throw "No hash found in $FullPath"
    }
    if ($urls.Count -ne $hashes.Count) {
        throw "URL count ($($urls.Count)) does not match hash count ($($hashes.Count)) in $FullPath"
    }

    foreach ($u in $urls) {
        $uStr = [string]$u
        if ([string]::IsNullOrWhiteSpace($uStr)) {
            throw "Empty URL found in $FullPath"
        }
        if ($uStr -match '\$(version|match)') {
            throw "Unexpanded placeholder in URL '$uStr' in $FullPath"
        }
    }

    foreach ($e in $extractDirs) {
        $eStr = [string]$e
        if ($eStr -match '\$(version|match)') {
            throw "Unexpanded placeholder in extract_dir '$eStr' in $FullPath"
        }
    }

    foreach ($h in $hashes) {
        $hStr = [string]$h
        if ($hStr -notmatch '^([a-z0-9]+:)?[0-9a-fA-F]{32,128}$') {
            throw "Invalid hash format '$hStr' in $FullPath"
        }
    }

    return $manifest
}

function Invoke-ScoopCommand {
    param(
        [Parameter(Mandatory)] [string[]] $Arguments
    )
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $global:LASTEXITCODE = 0
        & scoop @Arguments | Out-Host
        return $(if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE })
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
}

function Test-InstallManifest {
    param(
        [Parameter(Mandatory)] [string] $FullPath,
        [Parameter(Mandatory)] $Manifest,
        [switch] $Force
    )

    if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
        throw "Scoop is not available on PATH."
    }

    $scoopRoot = if ($env:SCOOP) { $env:SCOOP } else { Join-Path $env:USERPROFILE "scoop" }
    $appName = [System.IO.Path]::GetFileNameWithoutExtension($FullPath)
    $appDir = Join-Path $scoopRoot "apps\$appName"
    $currentDir = Join-Path $appDir "current"
    $shimsDir = Join-Path $scoopRoot "shims"

    if (Test-Path -LiteralPath $appDir) {
        if (-not $Force) {
            throw "App '$appName' is already installed at '$appDir'. Use -Force or set `$env:SCOOP to an isolated directory."
        }
        Write-Host "  Removing existing installation of '$appName'..."
        $code = Invoke-ScoopCommand -Arguments @("uninstall", $appName)
        if ($code -ne 0) {
            throw "Failed to uninstall existing '$appName' (exit code: $code)"
        }
    }

    $installed = $false
    $installSucceeded = $false
    try {
        Write-Host "  Installing '$appName' from $FullPath..."
        $code = Invoke-ScoopCommand -Arguments @("install", $FullPath)
        $installed = Test-Path -LiteralPath $appDir
        if ($code -ne 0) {
            throw "'scoop install' failed for '$appName' (exit code: $code)"
        }

        if (-not (Test-Path -LiteralPath $currentDir)) {
            throw "Expected current app directory not found: $currentDir"
        }

        $binEntries = @(Get-BinEntries -Manifest $Manifest)
        foreach ($bin in $binEntries) {
            $binFile = Join-Path $currentDir $bin.Target
            if (-not (Test-Path -LiteralPath $binFile)) {
                throw "Expected binary not found after install: $binFile"
            }

            $shimCandidates = @(
                "$($bin.Alias).exe",
                "$($bin.Alias).ps1",
                "$($bin.Alias).cmd",
                "$($bin.Alias).shim"
            )
            $shimFound = $false
            foreach ($candidate in $shimCandidates) {
                if (Test-Path -LiteralPath (Join-Path $shimsDir $candidate)) {
                    $shimFound = $true
                    break
                }
            }
            if (-not $shimFound) {
                throw "Expected shim for '$($bin.Alias)' not found in $shimsDir"
            }
        }

        Write-Host "  Verified install and $($binEntries.Count) binary/shim entries for '$appName'."
        $installSucceeded = $true
    }
    finally {
        if ($installed -or (Test-Path -LiteralPath $appDir)) {
            Write-Host "  Uninstalling '$appName'..."
            $uninstallCode = Invoke-ScoopCommand -Arguments @("uninstall", $appName)
            if ($installSucceeded -and $uninstallCode -ne 0) {
                throw "'scoop uninstall' failed for '$appName' (exit code: $uninstallCode)"
            }
        }
    }
}

if ($ManifestPath.Count -eq 0) {
    $bucketDir = Join-Path $PSScriptRoot "bucket"
    $ManifestPath = @(Get-ChildItem -LiteralPath $bucketDir -Filter "*.json" | Sort-Object Name | ForEach-Object { $_.FullName })
}

if ($ManifestPath.Count -eq 0) {
    Write-Host "No manifests to verify."
    exit 0
}

$failed = @()
foreach ($path in $ManifestPath) {
    $resolved = (Resolve-Path -LiteralPath $path).Path
    $name = [System.IO.Path]::GetFileName($resolved)
    Write-Host "==> Verifying $name"
    try {
        $manifest = Test-StaticManifest -FullPath $resolved
        Write-Host "  [OK] Static manifest validation passed (version: $($manifest.version))."

        if (-not $SkipInstall) {
            Test-InstallManifest -FullPath $resolved -Manifest $manifest -Force:$Force
            Write-Host "  [OK] Install verification passed."
        }
    }
    catch {
        Write-Host "  [FAIL] $name : $_"
        $failed += $name
    }
}

if ($failed.Count -gt 0) {
    Write-Error "Verification failed for: $($failed -join ', ')"
    exit 1
}

Write-Host "All $($ManifestPath.Count) manifest(s) verified successfully."
exit 0

