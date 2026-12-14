$ErrorActionPreference = 'Continue'

if (-not ('UpdateNative.Fs' -as [type])) {
    Add-Type -Namespace UpdateNative -Name Fs -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint mode, uint flags, IntPtr template);
[DllImport("kernel32.dll", SetLastError = true)]
static extern bool GetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle file, out Info info);
[StructLayout(LayoutKind.Sequential, Pack = 4)]
struct Info { public uint Attributes; public long Created, Accessed, Written; public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow; }
public static string Id(string path) {
    using (var h = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
        Info i;
        if (h.IsInvalid || !GetFileInformationByHandle(h, out i)) return null;
        return i.Volume + ":" + i.IndexHigh + ":" + i.IndexLow;
    }
}
public static bool IsLocked(string path) {
    using (var h = CreateFileW(path, 0x80000000u, 0u, IntPtr.Zero, 3u, 0u, IntPtr.Zero)) {
        if (h.IsInvalid) {
            int err = System.Runtime.InteropServices.Marshal.GetLastWin32Error();
            if (err == 32 || err == 33) return true;
        }
    }
    if (path.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) || path.EndsWith(".dll", StringComparison.OrdinalIgnoreCase)) {
        using (var hw = CreateFileW(path, 0x40000000u, 7u, IntPtr.Zero, 3u, 0u, IntPtr.Zero)) {
            if (hw.IsInvalid) {
                int err = System.Runtime.InteropServices.Marshal.GetLastWin32Error();
                if (err == 32 || err == 33) return true;
            }
        }
    }
    return false;
}
'@
}

function Test-FileLocked {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $false
    }
    if (-not [UpdateNative.Fs]::IsLocked($Path)) {
        return $false
    }
    Start-Sleep -Milliseconds 60
    return [UpdateNative.Fs]::IsLocked($Path)
}

function Get-GameLockCandidates {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir
    )

    $candidates = @()
    if (-not (Test-Path -LiteralPath $GameDir -PathType Container)) {
        return $candidates
    }

    $candidates += (Join-Path $GameDir 'logs\latest.log')
    $clientModsDir = Join-Path $GameDir 'mods'
    if (Test-Path -LiteralPath $clientModsDir -PathType Container) {
        $sampleClientJar = Get-ChildItem -LiteralPath $clientModsDir -Filter '*.jar' -File -Force -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($sampleClientJar) {
            $candidates += $sampleClientJar.FullName
        }
    }

    $savesDir = Join-Path $GameDir 'saves'
    if (Test-Path -LiteralPath $savesDir -PathType Container) {
        foreach ($worldDir in @(Get-ChildItem -LiteralPath $savesDir -Directory -Force -ErrorAction SilentlyContinue)) {
            $candidates += (Join-Path $worldDir.FullName 'session.lock')
        }
    }

    foreach ($srvName in @('_server', '.server')) {
        $srvDir = Join-Path $GameDir $srvName
        if (Test-Path -LiteralPath $srvDir -PathType Container) {
            $candidates += (Join-Path $srvDir 'logs\latest.log')
            $srvModsDir = Join-Path $srvDir 'mods'
            if (Test-Path -LiteralPath $srvModsDir -PathType Container) {
                $sampleSrvJar = Get-ChildItem -LiteralPath $srvModsDir -Filter '*.jar' -File -Force -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($sampleSrvJar) {
                    $candidates += $sampleSrvJar.FullName
                }
            }
            foreach ($subDir in @(Get-ChildItem -LiteralPath $srvDir -Directory -Force -ErrorAction SilentlyContinue)) {
                $candidates += (Join-Path $subDir.FullName 'session.lock')
            }
        }
    }

    return $candidates
}

function Assert-RepoNotInUse {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$SubmodulePath = ''
    )

    $fullRoot = [IO.Path]::GetFullPath($RepoRoot).TrimEnd('\')
    $repoPrefix = "$fullRoot\"
    $activeProcesses = @()

    try {
        $filter = "Name = 'prismlauncher.exe' OR Name = 'java.exe' OR Name = 'javaw.exe' OR Name = 'cmd.exe' OR Name = 'powershell.exe' OR Name = 'pwsh.exe'"
        $procs = @(Get-CimInstance -ClassName Win32_Process -Filter $filter -ErrorAction Stop)
        foreach ($proc in $procs) {
            if ($proc.ProcessId -eq $PID) { continue }
            $exe = if ($proc.ExecutablePath) { ($proc.ExecutablePath -replace '/', '\') } else { '' }
            $cmd = if ($proc.CommandLine) { ($proc.CommandLine -replace '/', '\') } else { '' }

            if ($proc.Name -in @('prismlauncher.exe', 'java.exe', 'javaw.exe')) {
                if ($exe.StartsWith($repoPrefix, [StringComparison]::OrdinalIgnoreCase) -or
                    $cmd.IndexOf($repoPrefix, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    $activeProcesses += "$($proc.Name) (PID $($proc.ProcessId))"
                }
            } elseif ($cmd.IndexOf($repoPrefix, [StringComparison]::OrdinalIgnoreCase) -ge 0 -and
                      $cmd -match '\\(_server|\.server)(\\|"|\s|$)') {
                $activeProcesses += "$($proc.Name) [server script] (PID $($proc.ProcessId))"
            }
        }
    } catch {
        foreach ($proc in @(Get-Process -Name prismlauncher, java, javaw -ErrorAction SilentlyContinue)) {
            $exe = if ($proc.Path) { ($proc.Path -replace '/', '\') } else { '' }
            if ($exe.StartsWith($repoPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                $activeProcesses += "$($proc.ProcessName).exe (PID $($proc.Id))"
            }
        }
    }

    if ($activeProcesses.Count -gt 0) {
        $list = ($activeProcesses | Select-Object -Unique) -join ', '
        throw "Close PrismLauncher, Minecraft, and any local server before updating. Running: $list"
    }

    $lockCandidates = @(
        (Join-Path $fullRoot 'prismlauncher.exe'),
        (Join-Path $fullRoot 'logs\PrismLauncher-0.log')
    )

    if (-not [string]::IsNullOrWhiteSpace($SubmodulePath)) {
        $targetFull = [IO.Path]::GetFullPath((Join-Path $fullRoot ($SubmodulePath -replace '/', '\')))
        $lockCandidates += Get-GameLockCandidates -GameDir $targetFull
        foreach ($mcFolder in @('minecraft', '.minecraft')) {
            $lockCandidates += Get-GameLockCandidates -GameDir (Join-Path $targetFull $mcFolder)
        }
    } else {
        $instancesDir = Join-Path $fullRoot 'instances'
        if (Test-Path -LiteralPath $instancesDir -PathType Container) {
            foreach ($inst in @(Get-ChildItem -LiteralPath $instancesDir -Directory -Force -ErrorAction SilentlyContinue)) {
                foreach ($mcFolder in @('minecraft', '.minecraft')) {
                    $lockCandidates += Get-GameLockCandidates -GameDir (Join-Path $inst.FullName $mcFolder)
                }
            }
        }
    }

    $lockedRelPaths = @()
    foreach ($candidate in @($lockCandidates | Select-Object -Unique)) {
        if (Test-FileLocked -Path $candidate) {
            $rel = if ($candidate.StartsWith($repoPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                $candidate.Substring($repoPrefix.Length)
            } else {
                $candidate
            }
            $lockedRelPaths += $rel
        }
    }

    if ($lockedRelPaths.Count -gt 0) {
        throw "Close PrismLauncher, Minecraft, and any local server before updating. Locked file(s): $($lockedRelPaths -join ', ')"
    }
}

function Get-SubmodulePaths {
    $paths = @()

    if (Test-Path -LiteralPath '.gitmodules') {
        $cfgLines = @(git config --file .gitmodules --get-regexp '^submodule\..*\.path$')
        if ($LASTEXITCODE -eq 0) {
            foreach ($line in $cfgLines) {
                $parts = $line -split '\s+', 2
                if ($parts.Count -eq 2 -and -not [string]::IsNullOrWhiteSpace($parts[1])) {
                    $paths += $parts[1].Trim()
                }
            }
        }
    }

    $stageLines = @(git -c core.quotepath=false ls-files --stage)
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in $stageLines) {
            if ($line -match '^160000\s+[0-9a-f]{40}\s+\d+\t(.+)$') {
                $paths += $matches[1].Trim()
            }
        }
    }

    return @($paths | Select-Object -Unique)
}

function Get-SubmoduleUrlMap {
    $map = @{}
    if (-not (Test-Path -LiteralPath '.gitmodules')) {
        return $map
    }

    $pathByName = @{}
    $urlByName = @{}

    foreach ($line in @(git config --file .gitmodules --get-regexp '^submodule\..*\.(path|url)$' 2>$null)) {
        if ($line -match '^submodule\.(.+)\.(path|url)\s+(.+)$') {
            $name = $matches[1]
            $key  = $matches[2]
            $val  = $matches[3].Trim()
            if ($key -eq 'path') { $pathByName[$name] = $val }
            elseif ($key -eq 'url') { $urlByName[$name] = $val }
        }
    }

    foreach ($name in $pathByName.Keys) {
        if ($urlByName.ContainsKey($name)) {
            $map[$pathByName[$name]] = $urlByName[$name]
        }
    }

    return $map
}

function Get-RemoteTags {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [hashtable]$Cache = $null
    )

    if ($null -ne $Cache -and $Cache.ContainsKey($Url)) {
        return $Cache[$Url]
    }

    $tags = @()
    $lines = @(git ls-remote --tags --refs --sort=-v:refname $Url 2>$null)
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in $lines) {
            if ($line -match '^[0-9a-f]{40}\s+refs/tags/(.+)$') {
                $tags += $matches[1].Trim()
            }
        }
    }

    $result = $tags -join ', '
    if ($null -ne $Cache) {
        $Cache[$Url] = $result
    }
    return $result
}

function Get-SubmoduleList {
    param(
        [hashtable]$TagCache = $null
    )

    $urlMap = Get-SubmoduleUrlMap
    $lines = @(git submodule status)
    $submodules = @()

    foreach ($rawLine in $lines) {
        if ([string]::IsNullOrWhiteSpace($rawLine)) { continue }
        $line = $rawLine.TrimEnd("`r", "`n")
        $pattern = '^(?<prefix>[\s\-\+U])(?<sha>[0-9a-f]{40})\s+(?<path>\S+)(?:\s+\((?<branch>.*)\))?$'
        if ($line -match $pattern) {
            $subPath = $matches['path']
            $prefix  = $matches['prefix'].Trim()
            $sha     = $matches['sha']
            $branch  = if ($matches['branch']) { $matches['branch'] } else { '' }

            $displayName = if ($subPath -match '^instances/([^/]+)(?:/minecraft)?$') {
                $matches[1]
            } else {
                $subPath
            }

            $tagsStr = ''
            if ($urlMap.ContainsKey($subPath)) {
                $tagsStr = Get-RemoteTags -Url $urlMap[$subPath] -Cache $TagCache
            }

            $submodules += [PSCustomObject]@{
                Id     = $submodules.Count + 1
                Name   = $displayName
                Path   = $subPath
                Branch = $branch
                Tags   = $tagsStr
                SHA    = "$prefix$sha"
            }
        }
    }

    return ,$submodules
}

function Get-DefaultBranch {
    param(
        [switch]$Shallow
    )

    $symrefLines = @(git ls-remote --symref origin HEAD 2>$null)
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in $symrefLines) {
            if ($line -match '^ref:\s+refs/heads/(\S+)\s+HEAD$') {
                return $matches[1]
            }
        }
    }

    $sym = git symbolic-ref -q --short refs/remotes/origin/HEAD
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($sym)) {
        return (($sym | Select-Object -First 1).Trim() -replace '^origin/', '')
    }

    cmd /c "git remote set-head origin --auto >nul 2>&1"
    $sym = git symbolic-ref -q --short refs/remotes/origin/HEAD
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($sym)) {
        return (($sym | Select-Object -First 1).Trim() -replace '^origin/', '')
    }

    foreach ($candidate in @('main', 'master')) {
        git show-ref --verify --quiet "refs/remotes/origin/$candidate"
        if ($LASTEXITCODE -eq 0) {
            return $candidate
        }
    }

    if ($Shallow) {
        foreach ($candidate in @('main', 'master')) {
            git fetch --depth 1 --no-tags origin "+refs/heads/${candidate}:refs/remotes/origin/${candidate}" 2>$null
            if ($LASTEXITCODE -eq 0) {
                return $candidate
            }
        }
    } else {
        # Handle shallow single-commit clones lacking remote branch tracking refs
        git remote set-branches origin '*'
        git fetch --all --prune
        foreach ($candidate in @('main', 'master')) {
            git show-ref --verify --quiet "refs/remotes/origin/$candidate"
            if ($LASTEXITCODE -eq 0) {
                return $candidate
            }
        }
    }

    throw 'Could not determine default remote branch (origin/HEAD, origin/main, or origin/master).'
}

function Remove-DirectoryJunctions {
    param(
        [Parameter(Mandatory = $true)][string]$RootPath,
        [string[]]$ExcludeRelativePaths = @()
    )

    $fullRoot = [IO.Path]::GetFullPath($RootPath).TrimEnd('\')
    $excludeFull = @($ExcludeRelativePaths | ForEach-Object {
        [IO.Path]::GetFullPath((Join-Path $fullRoot ($_ -replace '/', '\'))).TrimEnd('\')
    })

    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($fullRoot)

    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        foreach ($dir in @(Get-ChildItem -LiteralPath $current -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($dir.Name -eq '.git') { continue }
            $dirFull = $dir.FullName.TrimEnd('\')
            if ($excludeFull -contains $dirFull) { continue }

            if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                Write-Host "Unlinking directory junction: $($dir.FullName)"
                cmd /c rmdir "$($dir.FullName)"
                if ($LASTEXITCODE -ne 0) {
                    throw "Failed to unlink directory junction: $($dir.FullName)"
                }
            } else {
                $stack.Push($dirFull)
            }
        }
    }
}

function Remove-ServerHardLinks {
    param(
        [Parameter(Mandatory = $true)][string]$ModpackPath
    )

    $baseFull = [IO.Path]::GetFullPath($ModpackPath).TrimEnd('\')
    $gameDirs = @(
        $baseFull,
        (Join-Path $baseFull 'minecraft'),
        (Join-Path $baseFull '.minecraft')
    )

    foreach ($clientFull in $gameDirs) {
        if (-not (Test-Path -LiteralPath $clientFull -PathType Container)) {
            continue
        }

        foreach ($serverFolderName in @('_server', '.server')) {
            $serverFull = Join-Path $clientFull $serverFolderName
            if (-not (Test-Path -LiteralPath $serverFull -PathType Container)) {
                continue
            }

            $unlinked = 0
            foreach ($file in @(Get-ChildItem -LiteralPath $serverFull -Recurse -File -Force -ErrorAction SilentlyContinue)) {
                $rel = $file.FullName.Substring($serverFull.Length + 1)
                $clientCandidate = Join-Path $clientFull $rel
                if (-not (Test-Path -LiteralPath $clientCandidate -PathType Leaf)) {
                    continue
                }

                $serverId = [UpdateNative.Fs]::Id($file.FullName)
                $clientId = [UpdateNative.Fs]::Id($clientCandidate)
                if ($null -ne $serverId -and $serverId -eq $clientId) {
                    [IO.File]::Delete($file.FullName)
                    $unlinked++
                }
            }

            if ($unlinked -gt 0) {
                $dirs = @(Get-ChildItem -LiteralPath $serverFull -Recurse -Directory -Force -ErrorAction SilentlyContinue |
                    Sort-Object { $_.FullName.Length } -Descending)
                foreach ($d in $dirs) {
                    if (@(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                        [IO.Directory]::Delete($d.FullName, $false)
                    }
                }
                Write-Host "Unlinked $unlinked hard-linked client files from $serverFolderName."
            }
        }
    }
}

function Resolve-UnmergedFavoringRemote {
    $conflicts = @(git -c core.quotepath=false diff --name-only --diff-filter=U | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($conflicts.Count -eq 0) {
        return @()
    }

    foreach ($file in $conflicts) {
        $inHead = git -c core.quotepath=false ls-tree --name-only HEAD -- $file
        if (-not [string]::IsNullOrWhiteSpace(($inHead -join ''))) {
            git checkout --ours -- $file
            git add -- $file
        } else {
            git rm -f -q -- $file
        }
    }

    return $conflicts
}

function Restore-StashFavoringRemote {
    param(
        [Parameter(Mandatory = $true)][string]$ExpectedStashSha
    )

    git stash pop
    if ($LASTEXITCODE -eq 0) {
        return
    }

    # Case 1: Tracked merge conflicts occurred (untracked/ignored files were already restored by git stash pop)
    $resolved = @(Resolve-UnmergedFavoringRemote)
    if ($resolved.Count -gt 0) {
        git reset -q
        $currentTop = git rev-parse -q --verify refs/stash
        if ($LASTEXITCODE -eq 0 -and ($currentTop | Select-Object -First 1).Trim() -eq $ExpectedStashSha) {
            git stash drop -q 'stash@{0}'
        }
        Write-Host "Resolved conflicts using latest remote version: $($resolved -join ', ')"
        return
    }

    # Case 2: git stash pop aborted early (e.g. an untracked/ignored file in stash^3 now exists in remote HEAD)
    $currentTop = git rev-parse -q --verify refs/stash
    if ($LASTEXITCODE -eq 0 -and ($currentTop | Select-Object -First 1).Trim() -eq $ExpectedStashSha) {
        Write-Host 'Stash pop collided with newly tracked remote files; restoring non-colliding local files...'

        $untrackedCommit = git rev-parse -q --verify "$ExpectedStashSha^3"
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace(($untrackedCommit -join ''))) {
            $uFiles = @(git -c core.quotepath=false ls-tree -r --name-only "$ExpectedStashSha^3" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $toRestore = @()
            $collided = @()
            foreach ($relPath in $uFiles) {
                if (-not (Test-Path -LiteralPath $relPath)) {
                    $toRestore += $relPath
                } else {
                    $collided += $relPath
                }
            }

            if ($toRestore.Count -gt 0) {
                $tmpPaths = [IO.Path]::GetTempFileName()
                try {
                    [IO.File]::WriteAllText($tmpPaths, ($toRestore -join "`n"), (New-Object Text.UTF8Encoding($false)))
                    git -c core.quotepath=false checkout "$ExpectedStashSha^3" --pathspec-from-file="$tmpPaths"
                    git reset -q
                } finally {
                    Remove-Item -LiteralPath $tmpPaths -Force -ErrorAction SilentlyContinue
                }
            }

            if ($collided.Count -gt 0) {
                Write-Host "Kept latest remote version for newly tracked files: $($collided -join ', ')"
            }
        }

        $tmpPatch = [IO.Path]::GetTempFileName()
        try {
            git diff --binary --output="$tmpPatch" "$ExpectedStashSha^1" "$ExpectedStashSha"
            if ((Get-Item -LiteralPath $tmpPatch).Length -gt 0) {
                git apply --3way "$tmpPatch"
                $applyResolved = @(Resolve-UnmergedFavoringRemote)
                if ($applyResolved.Count -gt 0) {
                    Write-Host "Resolved conflicts using latest remote version: $($applyResolved -join ', ')"
                }
                git reset -q
            }
        } finally {
            Remove-Item -LiteralPath $tmpPatch -Force -ErrorAction SilentlyContinue
        }

        git stash drop -q 'stash@{0}'
    }
}

function Invoke-RepoUpdate {
    param(
        [string[]]$ExcludePaths = @(),
        [switch]$Shallow,
        [string]$TargetRef = ''
    )

    $refKind = 'branch'
    $branch = ''
    $checkoutTarget = ''
    $keepTagRef = ''

    if (-not [string]::IsNullOrWhiteSpace($TargetRef)) {
        $TargetRef = $TargetRef.Trim()
        $remoteMatches = @(git ls-remote origin "refs/tags/$TargetRef" "refs/heads/$TargetRef" 2>$null)
        if ($LASTEXITCODE -ne 0) {
            throw 'git ls-remote failed. Check your network connection and remote repository URL.'
        }

        $isTag = $false
        $isBranch = $false
        foreach ($line in $remoteMatches) {
            if ($line -match "^[0-9a-f]{40}\s+refs/tags/$([regex]::Escape($TargetRef))$") { $isTag = $true }
            if ($line -match "^[0-9a-f]{40}\s+refs/heads/$([regex]::Escape($TargetRef))$") { $isBranch = $true }
        }

        if ($isTag) {
            $refKind = 'tag'
            $keepTagRef = "refs/tags/$TargetRef"
            $checkoutTarget = $keepTagRef
            if ($Shallow) {
                git fetch --depth 1 --no-tags origin "+refs/tags/${TargetRef}:refs/tags/${TargetRef}"
            } else {
                git fetch --no-tags origin "+refs/tags/${TargetRef}:refs/tags/${TargetRef}"
            }
            if ($LASTEXITCODE -ne 0) {
                throw "Failed to fetch tag '$TargetRef'."
            }
        } elseif ($isBranch) {
            $refKind = 'branch'
            $branch = $TargetRef
            $checkoutTarget = "origin/$branch"
            if ($Shallow) {
                git remote set-branches origin $branch
                git fetch --depth 1 --no-tags --prune origin "+refs/heads/${branch}:refs/remotes/origin/${branch}"
            } else {
                git fetch --all --prune
            }
            if ($LASTEXITCODE -ne 0) {
                throw "Failed to fetch branch '$branch'."
            }
        } elseif ($TargetRef -match '^[0-9a-fA-F]{40}$') {
            $refKind = 'sha'
            $checkoutTarget = 'FETCH_HEAD'
            if ($Shallow) {
                git fetch --depth 1 --no-tags origin $TargetRef
            } else {
                git fetch --no-tags origin $TargetRef
            }
            if ($LASTEXITCODE -ne 0) {
                throw "Failed to fetch commit '$TargetRef'."
            }
        } elseif ($TargetRef -match '^[0-9a-fA-F]{4,39}$') {
            throw "Short commit hash '$TargetRef' cannot be shallow-fetched. Use a tag from the Tags column, a branch name, or the full 40-character SHA."
        } else {
            throw "Ref '$TargetRef' was not found on remote origin (checked tags and branches)."
        }
    } elseif ($Shallow) {
        $branch = Get-DefaultBranch -Shallow
        $checkoutTarget = "origin/$branch"
        git remote set-branches origin $branch
        git fetch --depth 1 --no-tags --prune origin "+refs/heads/${branch}:refs/remotes/origin/${branch}"
        if ($LASTEXITCODE -ne 0) {
            throw 'git fetch failed. Check your network connection and remote repository URL.'
        }
    } else {
        git fetch --all --prune
        if ($LASTEXITCODE -ne 0) {
            throw 'git fetch failed. Check your network connection and remote repository URL.'
        }
        $branch = Get-DefaultBranch
        $checkoutTarget = "origin/$branch"
    }

    # Clear any leftover unmerged index state before stashing
    $preConflicts = @(Resolve-UnmergedFavoringRemote)
    if ($preConflicts.Count -gt 0) {
        git reset -q
    }

    # Unlink directory junctions (e.g. _server\libraries) and _server client hard links before stashing/cleaning
    Remove-DirectoryJunctions -RootPath (Get-Location).Path -ExcludeRelativePaths $ExcludePaths
    if ($ExcludePaths.Count -eq 0) {
        Remove-ServerHardLinks -ModpackPath (Get-Location).Path
    }

    $hasHead = $false
    git rev-parse -q --verify HEAD 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        $hasHead = $true
    }

    $stashBefore = ''
    $rawBefore = git rev-parse -q --verify refs/stash 2>$null
    if ($LASTEXITCODE -eq 0 -and $rawBefore) {
        $stashBefore = ($rawBefore | Select-Object -First 1).Trim()
    }

    $didStash = $false
    $stashAfter = ''
    if ($hasHead) {
        $stashArgs = @('stash', 'push', '--all', '-m', 'update.ps1 auto-stash')
        if ($ExcludePaths.Count -gt 0) {
            $stashArgs += '--'
            $stashArgs += '.'
            foreach ($ex in $ExcludePaths) {
                $stashArgs += ":^$ex"
            }
        }

        git @stashArgs
        if ($LASTEXITCODE -ne 0) {
            throw 'git stash failed (make sure PrismLauncher and Minecraft are closed). Aborting update to protect local files.'
        }

        $rawAfter = git rev-parse -q --verify refs/stash 2>$null
        if ($LASTEXITCODE -eq 0 -and $rawAfter) {
            $stashAfter = ($rawAfter | Select-Object -First 1).Trim()
        }

        $didStash = (-not [string]::IsNullOrEmpty($stashAfter)) -and ($stashAfter -ne $stashBefore)
    }

    try {
        $checkoutArgs = @()
        if ($ExcludePaths.Count -gt 0) {
            $checkoutArgs += @('-c', 'submodule.recurse=false')
        }
        if ($refKind -eq 'branch') {
            $checkoutArgs += @('checkout', '-f', '-B', $branch, $checkoutTarget)
        } else {
            $checkoutArgs += @('checkout', '--detach', '-f', $checkoutTarget)
        }
        git @checkoutArgs
        if ($LASTEXITCODE -ne 0) {
            throw "git checkout of $checkoutTarget failed."
        }

        git clean -fdx
        if ($LASTEXITCODE -ne 0) {
            throw 'git clean -fdx failed.'
        }

        if ($ExcludePaths.Count -gt 0) {
            git -c submodule.recurse=false reset --hard $checkoutTarget
        } else {
            git reset --hard $checkoutTarget
        }
        if ($LASTEXITCODE -ne 0) {
            throw "git reset --hard $checkoutTarget failed."
        }
    } finally {
        if ($didStash) {
            Restore-StashFavoringRemote -ExpectedStashSha $stashAfter
        }
    }

    if ($Shallow) {
        # Prune old commit history after stash pop so refs/stash is never touched
        foreach ($localBranch in @(git for-each-ref --format='%(refname:short)' refs/heads)) {
            if (-not [string]::IsNullOrWhiteSpace($localBranch) -and ($refKind -ne 'branch' -or $localBranch.Trim() -ne $branch)) {
                git branch -D $localBranch.Trim() 2>$null | Out-Null
            }
        }
        foreach ($remoteRef in @(git for-each-ref --format='%(refname)' refs/remotes/origin)) {
            if (-not [string]::IsNullOrWhiteSpace($remoteRef) -and
                $remoteRef.Trim() -ne 'refs/remotes/origin/HEAD' -and
                ($refKind -ne 'branch' -or $remoteRef.Trim() -ne "refs/remotes/origin/$branch")) {
                git update-ref -d $remoteRef.Trim() 2>$null | Out-Null
            }
        }
        foreach ($tagRef in @(git for-each-ref --format='%(refname)' refs/tags)) {
            if (-not [string]::IsNullOrWhiteSpace($tagRef) -and $tagRef.Trim() -ne $keepTagRef) {
                git update-ref -d $tagRef.Trim() 2>$null | Out-Null
            }
        }
        git reflog expire --expire=now --all
        git gc --prune=now
    }
}

function Update-Launcher {
    param(
        [string]$TargetRef = ''
    )

    Assert-RepoNotInUse -RepoRoot (Get-Location).Path
    if ([string]::IsNullOrWhiteSpace($TargetRef)) {
        Write-Host 'Updating PrismLauncher...'
    } else {
        Write-Host "Updating PrismLauncher to '$TargetRef'..."
    }
    $subPaths = Get-SubmodulePaths
    Invoke-RepoUpdate -ExcludePaths $subPaths -TargetRef $TargetRef
    git submodule sync --recursive
    Write-Host 'PrismLauncher update completed.'
}

function Initialize-SubmoduleEmpty {
    param(
        [Parameter(Mandatory = $true)][string]$SubmodulePath
    )

    $urlMap = Get-SubmoduleUrlMap
    if (-not $urlMap.ContainsKey($SubmodulePath)) {
        throw "Could not find remote URL for submodule '$SubmodulePath' in .gitmodules."
    }
    $url = $urlMap[$SubmodulePath]

    git submodule init -- $SubmodulePath
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to register submodule config: $SubmodulePath"
    }

    $rootFull = (Get-Location).Path
    $subFull = [IO.Path]::GetFullPath((Join-Path $rootFull ($SubmodulePath -replace '/', '\')))
    $modGitDir = [IO.Path]::GetFullPath((Join-Path $rootFull ('.git\modules\' + ($SubmodulePath -replace '/', '\'))))

    New-Item -ItemType Directory -Path $subFull -Force | Out-Null
    New-Item -ItemType Directory -Path (Split-Path $modGitDir -Parent) -Force | Out-Null

    git init --separate-git-dir="$modGitDir" "$subFull" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to initialize empty submodule repo: $SubmodulePath"
    }
    git -C $subFull remote add origin $url
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to set remote origin for submodule: $SubmodulePath"
    }
}

function Update-Submodule {
    param(
        [Parameter(Mandatory = $true)][string]$SubmodulePath,
        [string]$TargetRef = ''
    )

    Assert-RepoNotInUse -RepoRoot (Get-Location).Path -SubmodulePath $SubmodulePath

    $subGitPath = Join-Path $SubmodulePath '.git'
    if (-not (Test-Path -LiteralPath $subGitPath)) {
        if ([string]::IsNullOrWhiteSpace($TargetRef)) {
            git submodule update --init --remote --depth 1 --recursive -- $SubmodulePath
            if ($LASTEXITCODE -ne 0) {
                throw "Failed to initialize submodule: $SubmodulePath"
            }
        } else {
            Initialize-SubmoduleEmpty -SubmodulePath $SubmodulePath
        }
    } else {
        git submodule sync --recursive -- $SubmodulePath
    }

    Push-Location -LiteralPath $SubmodulePath
    try {
        Invoke-RepoUpdate -Shallow -TargetRef $TargetRef
        if (Test-Path -LiteralPath '.gitmodules') {
            git submodule update --init --remote --depth 1 --recursive
        }
    } finally {
        Pop-Location
    }
}

$prevOutputEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$tagCache = @{}
Push-Location -LiteralPath $PSScriptRoot
try {
    do {
        $selectionRead = $false
        try {
            $submodules = Get-SubmoduleList -TagCache $tagCache
            if ($submodules.Count -gt 0) {
                $submodules | Select-Object Id, Name, Branch, Tags, SHA | Format-Table -AutoSize | Out-Host
            } else {
                Write-Host ''
                Write-Host 'No modpack submodules registered.'
                Write-Host ''
            }

            $selection = Read-Host 'Input (Id [ref], U [ref] to update PrismLauncher, Q to quit)'
            $selectionRead = $true

            if ($null -eq $selection) {
                Write-Host ' '
                Write-Host 'Exiting...'
                break
            }

            $trimmed = $selection.Trim()
            if ([string]::IsNullOrEmpty($trimmed)) {
                continue
            }

            $tokens = $trimmed -split '\s+', 2
            $cmd = $tokens[0]
            $targetRef = if ($tokens.Count -gt 1) { $tokens[1].Trim() } else { '' }

            if ($cmd -eq 'Q' -or $cmd -eq 'q') {
                Write-Host ' '
                Write-Host 'Exiting...'
                break
            }

            if ($cmd -eq 'U' -or $cmd -eq 'u') {
                Write-Host ' '
                Update-Launcher -TargetRef $targetRef
                $tagCache.Clear()
                continue
            }

            $parsedIndex = 0
            if (-not [int]::TryParse($cmd, [ref]$parsedIndex)) {
                Write-Host 'ERROR: Please enter a valid Id (optionally followed by a tag, branch, or 40-char SHA)'
                continue
            }

            if ($parsedIndex -lt 1 -or $parsedIndex -gt $submodules.Count) {
                Write-Host 'ERROR: Please enter a valid id'
                continue
            }

            Write-Host ' '
            $selectedSubmodule = $submodules[$parsedIndex - 1]
            if ([string]::IsNullOrWhiteSpace($targetRef)) {
                Write-Host "Updating submodule $($selectedSubmodule.Name) ($($selectedSubmodule.Path))"
            } else {
                Write-Host "Updating submodule $($selectedSubmodule.Name) ($($selectedSubmodule.Path)) to '$targetRef'"
            }
            Update-Submodule -SubmodulePath $selectedSubmodule.Path -TargetRef $targetRef
            Write-Host 'Update completed.'
        } catch {
            Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
            if (-not $selectionRead) { break }
        }
    } while ($true)
} finally {
    Pop-Location
    [Console]::OutputEncoding = $prevOutputEncoding
}
