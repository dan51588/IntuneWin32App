function Get-AzCopyRuntimeDiagnostics {
    param([string]$AzCopyPath)

    $Version = "Unknown"
    $ExecutableExists = $false
    if ($AzCopyPath -and (Test-Path -LiteralPath $AzCopyPath -PathType Leaf)) {
        $ExecutableExists = $true
        try {
            $VersionInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($AzCopyPath)
            $Version = $VersionInfo.ProductVersion
            if ([string]::IsNullOrWhiteSpace($Version)) { $Version = $VersionInfo.FileVersion }
            if ($Version -notmatch '^[A-Za-z0-9._+-]{1,40}$') { $Version = "Unknown" }
        }
        catch { $Version = "Unknown" }
    }

    $PriorProcess = "Unknown"
    try {
        $PriorProcess = [string](@(Get-Process -Name "AzCopy" -ErrorAction SilentlyContinue).Count -gt 0)
    }
    catch { }

    $EnvironmentNames = @()
    try {
        $EnvironmentNames = @([System.Environment]::GetEnvironmentVariables().Keys | Where-Object { [string]$_ -like "AZCOPY_*" } | ForEach-Object { ([string]$_).ToUpperInvariant() } | Sort-Object -Unique)
    }
    catch { }
    if ($EnvironmentNames.Count -eq 0) { $EnvironmentNames = @("none") }

    $DefaultDataDirectory = Join-Path $env:USERPROFILE ".azcopy"
    $PlanDirectory = if ([string]::IsNullOrWhiteSpace($env:AZCOPY_JOB_PLAN_LOCATION)) { $DefaultDataDirectory } else { $env:AZCOPY_JOB_PLAN_LOCATION }
    $LogDirectory = if ([string]::IsNullOrWhiteSpace($env:AZCOPY_LOG_LOCATION)) { $DefaultDataDirectory } else { $env:AZCOPY_LOG_LOCATION }
    $PlanCount = "Unknown"
    $LogCount = "Unknown"
    try {
        if (Test-Path -LiteralPath $PlanDirectory -PathType Container) {
            $PlanCount = [string]@(Get-ChildItem -LiteralPath $PlanDirectory -Filter "*.plan" -File -ErrorAction Stop).Count
        }
        else { $PlanCount = "0" }
    }
    catch { }
    try {
        if (Test-Path -LiteralPath $LogDirectory -PathType Container) {
            $LogCount = [string]@(Get-ChildItem -LiteralPath $LogDirectory -Filter "*.log" -File -ErrorAction Stop).Count
        }
        else { $LogCount = "0" }
    }
    catch { }

    return [ordered]@{
        version = $Version
        exeExists = [string]$ExecutableExists
        priorProcess = $PriorProcess
        azcopyEnv = ($EnvironmentNames -join ",")
        planFiles = $PlanCount
        logFiles = $LogCount
    }
}

function ConvertTo-AzCopySafeDetail {
    param([string[]]$Lines)

    $SelectedLines = @($Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 8 | ForEach-Object {
        $Line = [string]$_
        if ($Line.Length -gt 2000) { $Line.Substring(0, 2000) } else { $Line }
    })
    $Text = $SelectedLines -join " | "
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }

    $Text = [regex]::Replace($Text, '\x1B\[[0-?]*[ -/]*[@-~]', '')
    $Text = [regex]::Replace($Text, '[\x00-\x1F\x7F]+', '')
    $Text = [regex]::Replace($Text, '(?i)\bhttps?://[^\s"''<>]+', '[url]')
    $Text = [regex]::Replace($Text, '\?[^\s"''<>]+', '[query]')
    $Text = [regex]::Replace($Text, '(?i)\bBearer\s+[^\s,;]+', 'Bearer [redacted]')
    $Text = [regex]::Replace($Text, '(?i)\b(sig|token|access[_ -]?token|password|secret|credential|authorization|signature|shared[_ -]?key|encryption[_ -]?key|mac[_ -]?key|client[_ -]?secret)\s*[=:]\s*[^;\s,]+', '$1=[redacted]')
    $Text = [regex]::Replace($Text, '(["''])(?:[A-Z]:\\|\\\\)[^"''\r\n]*\1', '[path]')
    $Text = [regex]::Replace($Text, '(?i)(?:[A-Z]:\\|\\\\)[^"''<>|,;]*\.[A-Z0-9]{1,10}\b', '[path]')
    $Text = [regex]::Replace($Text, '(?<!\w)(?:[A-Z]:\\|\\\\)[^\s"''<>|,;]+', '[path]')
    $Text = [regex]::Replace($Text, '(?<![\w:])/(?:[^/\s]+/)*[^;\r\n"''<>|,]*\.[A-Z0-9]{1,10}\b', '[path]')
    $Text = [regex]::Replace($Text, '(?<![\w:])/(?:[^/\s"''<>|,;]+/)*[^/\s"''<>|,;]+', '[path]')
    $Text = [regex]::Replace($Text, '[;|]+', ',')
    $Text = [regex]::Replace($Text, '\s+', ' ').Trim()
    if ($Text.Length -gt 600) { $Text = $Text.Substring(0, 600) }
    return $Text
}

function Test-AzCopyDiagnosticRecord {
    param([string]$Message)

    if ($Message -notmatch '^AzCopyDiagnostics; ') { return $false }
    $Seen = @{}
    foreach ($Field in $Message.Substring("AzCopyDiagnostics; ".Length).Split(@("; "), [System.StringSplitOptions]::None)) {
        if ($Field -notmatch '^([a-zA-Z]+)=(.*)$') { return $false }
        $Name = $Matches[1]
        $Value = $Matches[2]
        if ($Seen.ContainsKey($Name)) { return $false }
        $Seen[$Name] = $true
        switch ($Name) {
            "exitCode" { if ($Value -notmatch '^-?\d+$') { return $false } }
            "status" { if ($Value -notin @("Success", "Failed", "Unknown")) { return $false } }
            { $_ -in @("total", "completed", "failed", "skipped", "planFiles", "logFiles") } {
                if ($Value -notmatch '^(?:\d+|Unknown)$') { return $false }
            }
            "category" { if ($Value -notin @("None", "ExitCode", "Incomplete", "StartFailed", "ProcessError", "Timeout", "RenewalFailed")) { return $false } }
            "version" { if ($Value -notmatch '^(?:Unknown|[A-Za-z0-9._+-]{1,40})$') { return $false } }
            "exeExists" { if ($Value -notin @("True", "False")) { return $false } }
            "priorProcess" { if ($Value -notin @("True", "False", "Unknown")) { return $false } }
            "azcopyEnv" { if ($Value -notmatch '^(?:none|AZCOPY_[A-Z0-9_]+(?:,AZCOPY_[A-Z0-9_]+)*)$') { return $false } }
            "detail" {
                if ($Value.Length -gt 600 -or $Value -match '[\x00-\x1F\x7F;|]') { return $false }
            }
            default { return $false }
        }
    }
    return $Seen.ContainsKey("status") -and $Seen.ContainsKey("category")
}

function Invoke-AzureCopyUtility {
    <#
    .SYNOPSIS
        Upload an encrypted content file using AzCopy.
    #>
    param(
        [parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$StorageUri,

        [parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$FilePath,

        [parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Resource,

        [parameter(Mandatory = $true)]
        [ValidateSet("Hidden", "NoNewWindow")]
        [string]$WindowStyle
    )

    $Timer = [System.Diagnostics.Stopwatch]::StartNew()
    $RenewalTimer = [System.Diagnostics.Stopwatch]::StartNew()
    $Process = $null
    $OutputPath = $null
    $ErrorPath = $null
    $StagingDirectory = $null
    $ArchivePath = $null
    $AzCopyDirectory = $null
    $AzCopyPath = $null
    $Summary = $null
    $RuntimeDetails = Get-AzCopyRuntimeDiagnostics
    $Diagnostic = "AzCopyDiagnostics; status=Unknown; category=StartFailed"
    try {
        $CacheDirectory = Join-Path $env:TEMP "AzCopy"
        $AzCopyDirectory = Get-ChildItem -LiteralPath $CacheDirectory -Directory -Filter "azcopy_windows_amd64*" -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName "AzCopy.exe") -PathType Leaf } |
            Select-Object -First 1 -ExpandProperty FullName
        if (-not $AzCopyDirectory) {
            $null = New-Item -Path $CacheDirectory -ItemType Directory -Force -ErrorAction Stop
            $StagingDirectory = Join-Path $env:TEMP ("AzCopyDownload_" + [guid]::NewGuid().ToString("N"))
            $null = New-Item -Path $StagingDirectory -ItemType Directory -ErrorAction Stop
            $ArchivePath = Join-Path $StagingDirectory "AzCopy.zip"
            $ExtractionPath = Join-Path $StagingDirectory "Extracted"
            Invoke-WebRequest -Uri "https://aka.ms/downloadazcopy-v10-windows" -OutFile $ArchivePath -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
            Expand-Archive -Path $ArchivePath -DestinationPath $ExtractionPath -ErrorAction Stop
            $ExtractedDirectory = Get-ChildItem -LiteralPath $ExtractionPath -Directory -Filter "azcopy_windows_amd64*" -ErrorAction Stop |
                Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName "AzCopy.exe") -PathType Leaf } |
                Select-Object -First 1 -ExpandProperty FullName
            if (-not $ExtractedDirectory) { throw "AzCopy executable was not found in the downloaded archive." }
            $CacheName = "azcopy_windows_amd64_cache_" + [guid]::NewGuid().ToString("N")
            $AzCopyDirectory = Join-Path $CacheDirectory $CacheName
            Move-Item -LiteralPath $ExtractedDirectory -Destination $AzCopyDirectory -ErrorAction Stop
        }
        $AzCopyPath = Join-Path $AzCopyDirectory "AzCopy.exe"
        $RuntimeDetails = Get-AzCopyRuntimeDiagnostics -AzCopyPath $AzCopyPath
        $DetailLines = New-Object 'System.Collections.Generic.List[string]'
        $OutputPath = [System.IO.Path]::GetTempFileName()
        $ErrorPath = [System.IO.Path]::GetTempFileName()
        $StartArgs = @{
            FilePath = $AzCopyPath
            ArgumentList = "cp `"$FilePath`" `"$StorageUri`" --output-type json --output-level essential"
            PassThru = $true
            RedirectStandardOutput = $OutputPath
            RedirectStandardError = $ErrorPath
            ErrorAction = "Stop"
        }
        if ($WindowStyle -eq "Hidden") { $StartArgs.WindowStyle = "Hidden" }
        else { $StartArgs.NoNewWindow = $true }
        $Process = Start-Process @StartArgs
        $Diagnostic = "AzCopyDiagnostics; status=Unknown; category=ProcessError"
        $null = $Process.Handle
        while (-not $Process.HasExited) {
            if ($Timer.Elapsed.TotalHours -ge 24) {
                $Diagnostic = "AzCopyDiagnostics; status=Failed; category=Timeout"
                throw $Diagnostic
            }
            if ($RenewalTimer.ElapsedMilliseconds -ge 450000) {
                $Diagnostic = "AzCopyDiagnostics; status=Failed; category=RenewalFailed"
                $null = Invoke-AzureStorageBlobUploadRenew -Resource $Resource -ErrorAction Stop
                $RenewalTimer.Restart()
                $Diagnostic = "AzCopyDiagnostics; status=Unknown; category=ProcessError"
            }
            Start-Sleep -Seconds 2
            $Process.Refresh()
        }
        if (-not $Process.WaitForExit(10000)) { throw $Diagnostic }
        $ExitCode = $Process.ExitCode
        if ($null -eq $ExitCode) { throw $Diagnostic }
        $Summary = $null
        foreach ($Line in [System.IO.File]::ReadLines($OutputPath)) {
            try {
                $Record = ConvertFrom-Json -InputObject $Line -ErrorAction Stop
                if ($Record.MessageType -eq "EndOfJob") {
                    $Summary = ConvertFrom-Json -InputObject $Record.MessageContent -ErrorAction Stop
                }
                elseif ($Record.MessageType -in @("Error", "Warning") -and $Record.MessageContent) {
                    if ($DetailLines.Count -eq 8) { $DetailLines.RemoveAt(0) }
                    $DetailLines.Add([string]$Record.MessageContent)
                }
            }
            catch { continue }
        }
        foreach ($Candidate in @($Summary.ErrorMsg) + @($Summary.FailedTransfers | ForEach-Object { if ($_.ErrorCode) { "transfer error code $($_.ErrorCode)" } })) {
            if (-not [string]::IsNullOrWhiteSpace([string]$Candidate)) {
                if ($DetailLines.Count -eq 8) { $DetailLines.RemoveAt(0) }
                $DetailLines.Add([string]$Candidate)
            }
        }
        foreach ($Line in [System.IO.File]::ReadLines($ErrorPath)) {
            if (-not [string]::IsNullOrWhiteSpace($Line)) {
                if ($DetailLines.Count -eq 8) { $DetailLines.RemoveAt(0) }
                $DetailLines.Add($Line)
            }
        }
        if ($Summary.JobID -match '^[0-9a-fA-F-]{36}$') {
            $LogDirectory = if ([string]::IsNullOrWhiteSpace($env:AZCOPY_LOG_LOCATION)) { Join-Path $env:USERPROFILE ".azcopy" } else { $env:AZCOPY_LOG_LOCATION }
            $JobLogPath = Join-Path $LogDirectory ($Summary.JobID + ".log")
            if (Test-Path -LiteralPath $JobLogPath -PathType Leaf) {
                foreach ($Line in [System.IO.File]::ReadLines($JobLogPath)) {
                    if ($Line -match '(?i)\b(ERR|FAIL|ERROR)\b') {
                        if ($DetailLines.Count -eq 8) { $DetailLines.RemoveAt(0) }
                        $DetailLines.Add($Line)
                        if ($DetailLines.Count -ge 5) { break }
                    }
                }
            }
        }
        $SafeDetail = ConvertTo-AzCopySafeDetail -Lines @($DetailLines)
        $Fields = @("exitCode=$ExitCode")
        $Counts = @{}
        foreach ($Pair in @(@("total", "TotalTransfers"), @("completed", "TransfersCompleted"), @("failed", "TransfersFailed"), @("skipped", "TransfersSkipped"))) {
            $Value = [long]0
            if ($null -ne $Summary -and [long]::TryParse([string]$Summary.($Pair[1]), [ref]$Value) -and $Value -ge 0) {
                $Counts[$Pair[0]] = $Value
            }
        }
        $Succeeded = $ExitCode -eq 0 -and $Summary.JobStatus -eq "Completed" -and
            $Counts.Count -eq 4 -and $Counts.total -gt 0 -and
            $Counts.completed -eq $Counts.total -and $Counts.failed -eq 0 -and $Counts.skipped -eq 0
        $Status = if ($Succeeded) { "Success" } else { "Failed" }
        $Category = if ($Succeeded) { "None" } elseif ($ExitCode -ne 0) { "ExitCode" } else { "Incomplete" }
        $Fields += "status=$Status"
        foreach ($Name in @("total", "completed", "failed", "skipped")) {
            if ($Counts.ContainsKey($Name)) { $Fields += "$Name=$($Counts[$Name])" }
        }
        $Fields += "category=$Category"
        $Fields += "version=$($RuntimeDetails.version)"
        $Fields += "exeExists=$($RuntimeDetails.exeExists)"
        $Fields += "priorProcess=$($RuntimeDetails.priorProcess)"
        $Fields += "azcopyEnv=$($RuntimeDetails.azcopyEnv)"
        $Fields += "planFiles=$($RuntimeDetails.planFiles)"
        $Fields += "logFiles=$($RuntimeDetails.logFiles)"
        if ($SafeDetail) { $Fields += "detail=$SafeDetail" }
        $Diagnostic = "AzCopyDiagnostics; " + ($Fields -join "; ")
        Write-Verbose -Message $Diagnostic
        if (-not $Succeeded) { throw $Diagnostic }
    }
    catch {
        $OriginalMessage = $_.Exception.Message
        $FailureFields = @()
        if ($OriginalMessage -like "AzCopyDiagnostics;*") {
            $FailureFields = @($OriginalMessage.Substring("AzCopyDiagnostics; ".Length).Split(@("; "), [System.StringSplitOptions]::None))
        }
        else {
            $FailureFields = @("status=Unknown", "category=StartFailed")
        }
        $ExistingNames = @($FailureFields | ForEach-Object { if ($_ -match '^([A-Za-z]+)=') { $Matches[1] } })
        $DetailCandidates = New-Object 'System.Collections.Generic.List[string]'
        if ($OriginalMessage -notlike "AzCopyDiagnostics;*") { $DetailCandidates.Add($OriginalMessage) }
        foreach ($CapturePath in @($ErrorPath, $OutputPath)) {
            if ($CapturePath -and (Test-Path -LiteralPath $CapturePath -PathType Leaf)) {
                try {
                    foreach ($Line in [System.IO.File]::ReadLines($CapturePath)) {
                        if ([string]::IsNullOrWhiteSpace($Line)) { continue }
                        try {
                            $Record = ConvertFrom-Json -InputObject $Line -ErrorAction Stop
                            if ($Record.MessageType -eq "EndOfJob" -and $Record.MessageContent) {
                                $FailedSummary = ConvertFrom-Json -InputObject $Record.MessageContent -ErrorAction Stop
                                foreach ($Candidate in @($FailedSummary.ErrorMsg) + @($FailedSummary.FailedTransfers | ForEach-Object { if ($_.ErrorCode) { "transfer error code $($_.ErrorCode)" } })) {
                                    if (-not [string]::IsNullOrWhiteSpace([string]$Candidate)) {
                                        if ($DetailCandidates.Count -eq 8) { $DetailCandidates.RemoveAt(0) }
                                        $DetailCandidates.Add([string]$Candidate)
                                    }
                                }
                            }
                            elseif ($Record.MessageType -in @("Error", "Warning") -and $Record.MessageContent) {
                                if ($DetailCandidates.Count -eq 8) { $DetailCandidates.RemoveAt(0) }
                                $DetailCandidates.Add(([string]$Record.MessageContent).Substring(0, [Math]::Min(2000, ([string]$Record.MessageContent).Length)))
                            }
                            elseif ($Record.MessageType -notin @("Progress", "Init", "EndOfJob")) {
                                if ($DetailCandidates.Count -eq 8) { $DetailCandidates.RemoveAt(0) }
                                $DetailCandidates.Add($Line.Substring(0, [Math]::Min(2000, $Line.Length)))
                            }
                        }
                        catch {
                            if ($DetailCandidates.Count -eq 8) { $DetailCandidates.RemoveAt(0) }
                            $DetailCandidates.Add($Line.Substring(0, [Math]::Min(2000, $Line.Length)))
                        }
                    }
                }
                catch { }
            }
        }
        $SafeDetail = ConvertTo-AzCopySafeDetail -Lines @($DetailCandidates)
        if ($SafeDetail -and -not ($ExistingNames -contains "detail")) { $FailureFields += "detail=$SafeDetail" }
        foreach ($Name in @("version", "exeExists", "priorProcess", "azcopyEnv", "planFiles", "logFiles")) {
            if (-not ($ExistingNames -contains $Name)) { $FailureFields += "$Name=$($RuntimeDetails[$Name])" }
        }
        $Diagnostic = "AzCopyDiagnostics; " + ($FailureFields -join "; ")
        Write-Verbose -Message $Diagnostic
        throw $Diagnostic
    }
    finally {
        try {
            if ($null -ne $Process) {
                if (-not $Process.HasExited) {
                    $Process.Kill()
                    if (-not $Process.WaitForExit(10000)) { throw "Process did not exit" }
                }
                $Process.Dispose()
            }
            foreach ($Path in @($OutputPath, $ErrorPath)) {
                if ($Path -and (Test-Path -LiteralPath $Path)) { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }
            }
        }
        catch {
            throw "AzCopyDiagnostics; status=Unknown; category=ProcessError"
        }
        finally {
            if ($StagingDirectory -and (Test-Path -LiteralPath $StagingDirectory)) {
                Remove-Item -LiteralPath $StagingDirectory -Recurse -Force -ErrorAction SilentlyContinue
            }
            $Timer.Stop()
            $RenewalTimer.Stop()
        }
    }
}
