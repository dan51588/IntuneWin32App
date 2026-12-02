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
    $Diagnostic = "AzCopyDiagnostics; status=Unknown; category=StartFailed"
    try {
        $AzCopyDirectory = Resolve-Path -Path (Join-Path $env:TEMP "AzCopy\azcopy_windows_amd64*") -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Path
        if (-not $AzCopyDirectory) {
            Invoke-WebRequest -Uri "https://aka.ms/downloadazcopy-v10-windows" -OutFile (Join-Path $env:TEMP "AzCopy.zip") -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
            Expand-Archive -Path (Join-Path $env:TEMP "AzCopy.zip") -DestinationPath (Join-Path $env:TEMP "AzCopy") -ErrorAction Stop
            $AzCopyDirectory = Resolve-Path -Path (Join-Path $env:TEMP "AzCopy\azcopy_windows_amd64*") -ErrorAction Stop | Select-Object -First 1 -ExpandProperty Path
        }
        $AzCopyPath = Join-Path $AzCopyDirectory "AzCopy.exe"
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
            }
            catch { continue }
        }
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
        $Diagnostic = "AzCopyDiagnostics; " + ($Fields -join "; ")
        Write-Verbose -Message $Diagnostic
        if (-not $Succeeded) { throw $Diagnostic }
    }
    catch {
        if ($_.Exception.Message -ne $Diagnostic) { Write-Verbose -Message $Diagnostic }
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
            $Timer.Stop()
            $RenewalTimer.Stop()
        }
    }
}
