param(
    [String] $repo = $(Split-Path -Parent $MyInvocation.MyCommand.Definition).ToString(),
    [String] $SCOOP_HOME = "~/scoop/apps/scoop/current",
    [switch] $AutoMerge
)

$ErrorActionPreference = "Stop"
$pattern = "(?<name>.*?): (?<new_ver>[0-9a-zA-Z.-]*) \(scoop version is (?<old_ver>[0-9a-zA-Z.-]*)\) autoupdate available"

function Test-BranchOrPrExists {
    param(
        [Parameter(Mandatory)] [string] $Branch
    )

    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"

        git show-ref --verify --quiet "refs/heads/$Branch"
        if ($LASTEXITCODE -eq 0) {
            Write-Host "Skipping '$Branch': local branch already exists."
            return $true
        }

        git ls-remote --exit-code --heads origin $Branch *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "Skipping '$Branch': remote branch already exists."
            return $true
        }

        $openPrs = gh pr list --state open --head $Branch --json number --jq "length" 2>$null
        if ($LASTEXITCODE -eq 0 -and [int]$openPrs -gt 0) {
            Write-Host "Skipping '$Branch': open PR already exists."
            return $true
        }
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    return $false
}

function Invoke-ManifestVerification {
    param(
        [Parameter(Mandatory)] [string] $RepoPath,
        [Parameter(Mandatory)] [string] $AppName,
        [Parameter(Mandatory)] [string] $ExpectedVersion
    )

    $manifestPath = Join-Path $RepoPath "scoop\$AppName.json"
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        return [PSCustomObject]@{
            Available = $true
            Passed    = $false
            Reason    = "Manifest file not found: $manifestPath"
        }
    }

    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$manifest.version -ne $ExpectedVersion) {
            return [PSCustomObject]@{
                Available = $true
                Passed    = $false
                Reason    = "Manifest version '$($manifest.version)' does not match expected '$ExpectedVersion'."
            }
        }
    }
    catch {
        return [PSCustomObject]@{
            Available = $true
            Passed    = $false
            Reason    = "Invalid JSON in ${manifestPath}: $_"
        }
    }

    $verifyScript = Join-Path $RepoPath "verify_scoop.ps1"
    if (-not (Test-Path -LiteralPath $verifyScript)) {
        Write-Host "verify_scoop.ps1 not found; skipping install verification and auto-merge."
        return [PSCustomObject]@{
            Available = $false
            Passed    = $false
            Reason    = "verify_scoop.ps1 is not available in this repository yet."
        }
    }

    $shellExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { "pwsh" } else { "powershell" }
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $global:LASTEXITCODE = 0
        & $shellExe -NoProfile -File $verifyScript -ManifestPath $manifestPath | Out-Host
        $exitCode = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    if ($exitCode -ne 0) {
        return [PSCustomObject]@{
            Available = $true
            Passed    = $false
            Reason    = "verify_scoop.ps1 failed for '$AppName' (exit code: $exitCode)."
        }
    }

    return [PSCustomObject]@{
        Available = $true
        Passed    = $true
        Reason    = ""
    }
}

function Invoke-SquashMergeWithRetry {
    param(
        [Parameter(Mandatory)] [string] $PrUrl,
        [int] $MaxAttempts = 3,
        [int] $DelaySeconds = 5
    )

    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
            $global:LASTEXITCODE = 0
            gh pr merge $PrUrl --squash | Out-Host
            if ($LASTEXITCODE -eq 0) {
                return $true
            }
            if ($attempt -lt $MaxAttempts) {
                Write-Host "Merge attempt $attempt failed for $PrUrl; retrying in ${DelaySeconds}s..."
                Start-Sleep -Seconds $DelaySeconds
            }
        }
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    return $false
}

function Reset-ToMain {
    param(
        [switch] $FetchOrigin
    )

    if ($FetchOrigin) {
        git fetch origin main
        git checkout -B main origin/main
    }
    else {
        git checkout main
    }
    git reset --hard
    git clean -fd
}

function create_pr {
    param (
        [string]$app_name,
        [string]$old_version,
        [string]$new_version,
        [switch]$draft = $false
    )

    $pr_title = "${app_name}: update to ${new_version}"
    $pr_body = "${app_name}: update to ${new_version}"
    $branch = "update/$app_name/v$new_version"

    if (Test-BranchOrPrExists -Branch $branch) {
        return
    }

    Reset-ToMain
    git checkout -b $branch

    $checkverScript = (Resolve-Path (Join-Path $SCOOP_HOME "bin/checkver.ps1")).Path
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        powershell -NoProfile -File $checkverScript -Dir $repo -App $app_name -u
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    if ($app_name -eq "verible") {
        $target_file = Convert-Path "$PSScriptRoot/scoop/verible.json"
        $old_pat = '"extract_dir": "verible-v(.*)-win64",'
        $new_pat = '\"version\": \"(.*)\",'

        $new_version = Select-String -Path "$target_file" -Pattern $new_pat | ForEach-Object { $_.Matches.Groups[1].Value }
        $old_version = Select-String -Path "$target_file" -Pattern $old_pat | ForEach-Object { $_.Matches.Groups[1].Value }

        $new_content = (Get-Content $target_file) -replace "$old_version", "$new_version"
        $new_content | Set-Content $target_file
    }

    $changedFiles = @(git status --porcelain)
    if ($changedFiles.Count -eq 0) {
        Write-Host "No changes produced by checkver for '$app_name' ($new_version); skipping."
        Reset-ToMain
        git branch -D $branch
        return
    }

    $verifyResult = Invoke-ManifestVerification -RepoPath $repo -AppName $app_name -ExpectedVersion $new_version

    $createAsDraft = $draft.IsPresent
    if ($verifyResult.Available -and -not $verifyResult.Passed) {
        $createAsDraft = $true
        $pr_body = "${pr_body}`n`n> [!WARNING]`n> Automated verification failed: $($verifyResult.Reason)`n> Left open as a draft PR for manual inspection."
    }

    git commit -a -m "$pr_title"
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "git commit failed for '$app_name'; skipping."
        Reset-ToMain
        return
    }

    git push --set-upstream origin $branch
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "git push failed for '$branch'; skipping."
        Reset-ToMain
        return
    }

    if ($createAsDraft) {
        $pr_output = gh pr create -d -t $pr_title -b $pr_body
    }
    else {
        $pr_output = gh pr create -t $pr_title -b $pr_body
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "gh pr create failed for '$branch'."
        Reset-ToMain
        return
    }

    $pr_url = ([string]($pr_output | Select-Object -Last 1)).Trim()
    Write-Host "Created PR: $pr_url"

    if ($AutoMerge -and -not $createAsDraft -and $verifyResult.Available -and $verifyResult.Passed) {
        Write-Host "Verification passed; auto-merging $pr_url..."
        $merged = Invoke-SquashMergeWithRetry -PrUrl $pr_url
        if ($merged) {
            Write-Host "Successfully squash-merged $pr_url."
            Reset-ToMain -FetchOrigin
            git branch -D $branch 2>$null
            return
        }
        Write-Warning "Auto-merge failed for $pr_url; leaving PR open."
    }

    Reset-ToMain
}

$checkverPath = (Resolve-Path (Join-Path $SCOOP_HOME "bin/checkver.ps1")).Path
$prevEap = $ErrorActionPreference
try {
    $ErrorActionPreference = "Continue"
    $output = powershell -NoProfile -File $checkverPath -Dir $repo
}
finally {
    $ErrorActionPreference = $prevEap
}
Write-Output $output

Set-Location $repo

foreach ($line in $output) {
    $tmp = Select-String -InputObject $line -Pattern $pattern -AllMatches

    if ($tmp.Matches.Length -gt 0) {
        $match = $tmp.Matches[0]

        create_pr `
            -app_name $match.Groups["name"].Value `
            -old_version $match.Groups["old_ver"].Value `
            -new_version $match.Groups["new_ver"].Value
    }
}
