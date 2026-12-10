$Root = Split-Path $PSScriptRoot -Parent
. (Join-Path $Root "Private\Invoke-AzureCopyUtility.ps1")
. (Join-Path $Root "Private\Get-IntuneWin32AppContentFailure.ps1")
. (Join-Path $Root "Private\Wait-IntuneWin32AppFileProcessing.ps1")
. (Join-Path $Root "Private\Invoke-AzureStorageBlobUploadRenew.ps1")
. (Join-Path $Root "Private\Invoke-AzureStorageBlobUpload.ps1")
. (Join-Path $Root "Private\Invoke-AzureStorageBlobUploadChunk.ps1")
. (Join-Path $Root "Private\Invoke-AzureStorageBlobUploadFinalize.ps1")
. (Join-Path $Root "Private\Invoke-MSGraphOperation.ps1")
. (Join-Path $Root "Private\Test-AuthenticationState.ps1")
. (Join-Path $Root "Private\New-IntuneWin32AppBody.ps1")
. (Join-Path $Root "Private\Get-IntuneWin32AppDefaultReturnCode.ps1")
. (Join-Path $Root "Public\Get-IntuneWin32AppMetaData.ps1")
. (Join-Path $Root "Private\Expand-IntuneWin32AppCompressedFile.ps1")
. (Join-Path $Root "Public\Add-IntuneWin32App.ps1")
. (Join-Path $Root "Public\Update-IntuneWin32AppPackageFile.ps1")

Describe "AzCopy transfer verification" {
    BeforeEach {
        $script:OldTemp = $env:TEMP
        $script:OldAzCopyEnvironment = @{}
        foreach ($Name in @("AZCOPY_AUTO_LOGIN_TYPE", "AZCOPY_JOB_PLAN_LOCATION", "AZCOPY_LOG_LOCATION")) {
            $script:OldAzCopyEnvironment[$Name] = [System.Environment]::GetEnvironmentVariable($Name, "Process")
        }
        $env:TEMP = $TestDrive
        $script:CachedAzCopyDirectory = Join-Path $TestDrive "AzCopy\azcopy_windows_amd64_test"
        New-Item -ItemType Directory -Force -Path $script:CachedAzCopyDirectory | Out-Null
        Set-Content -Path (Join-Path $script:CachedAzCopyDirectory "AzCopy.exe") -Value "mock"
        $script:ExitCode = 0
        $script:ErrorOutput = "https://example.invalid/?sig=secret"
        $script:Summary = '{"JobStatus":"Completed","TotalTransfers":"1","TransfersCompleted":"1","TransfersFailed":"0","TransfersSkipped":"0"}'
        Mock Start-Process {
            $Record = @{ MessageType = "EndOfJob"; MessageContent = $script:Summary } | ConvertTo-Json -Compress
            [System.IO.File]::WriteAllText($RedirectStandardOutput, $Record)
            [System.IO.File]::WriteAllText($RedirectStandardError, $script:ErrorOutput)
            $Result = [pscustomobject]@{ HasExited = $true; ExitCode = $script:ExitCode }
            $Result | Add-Member ScriptMethod WaitForExit { param($Timeout) return $true }
            $Result | Add-Member ScriptMethod Dispose {}
            return $Result
        }

    }
    AfterEach {
        $env:TEMP = $script:OldTemp
        foreach ($Name in $script:OldAzCopyEnvironment.Keys) {
            [System.Environment]::SetEnvironmentVariable($Name, $script:OldAzCopyEnvironment[$Name], "Process")
        }
    }

    It "accepts a complete successful transfer and emits only safe diagnostics" {
        $Output = @(Invoke-AzureCopyUtility -StorageUri "https://example.invalid/?sig=secret" -FilePath "test.bin" -Resource "resource" -WindowStyle Hidden -Verbose 4>&1)
        $Output.Count | Should Be 3
        $Output[1].Message | Should Match "^AzCopyDiagnostics; exitCode=0; status=Success; total=1; completed=1; failed=0; skipped=0; category=None; version=.*; exeExists=True; priorProcess=(True|False|Unknown); azcopyEnv=none; planFiles=\d+; logFiles=\d+$"
        ($Output | Out-String) | Should Not Match "secret"
        $Output[2].Message | Should Be "AzCopyAttempt; attempt=1; httpStatus=None; errorCode=Unknown; authDetail=Unknown; sasStartOffsetSeconds=Unknown"
    }

    It "rejects a nonzero exit without exposing output" {
        $script:ExitCode = 7
        $script:Summary = '{"JobStatus":"Failed","TotalTransfers":1,"TransfersCompleted":0,"TransfersFailed":1,"TransfersSkipped":0,"details":"sig=secret"}'
        $Message = try { Invoke-AzureCopyUtility -StorageUri "https://example.invalid/?sig=secret" -FilePath "test.bin" -Resource "resource" -WindowStyle NoNewWindow } catch { $_.Exception.Message }
        $Message | Should Match "^AzCopyDiagnostics; exitCode=7; status=Failed; total=1; completed=0; failed=1; skipped=0; category=ExitCode; version=.*; exeExists=True; priorProcess=(True|False|Unknown); azcopyEnv=(?:none|AZCOPY_[A-Z0-9_,]+); planFiles=\d+; logFiles=\d+; httpStatus=None; errorCode=Unknown; failedPhase=Unknown; sasExpiryMinutesRemaining=Unknown; sasStartOffsetSeconds=Unknown; authDetail=Unknown; destHostKind=other; sasParams=sig;"
        $Message | Should Not Match "secret"
    }

    It "extracts only allowlisted signals from the failed job log" {
        $script:ExitCode = 1
        $script:Summary = '{"JobID":"33333333-3333-3333-3333-333333333333","JobStatus":"Failed","TotalTransfers":"1","TransfersCompleted":"0","TransfersFailed":"0","TransfersSkipped":"0","FailedTransfers":[{"ErrorCode":"403"}]}'
        $script:ErrorOutput = "ERROR request failed https://storage.example/container/blob?sv=secret&sig=secret C:\Users\alice\content.bin ?opaque=opaque-secret token=abc123 SharedKey=shared-secret" + [char]0 + ("x" * 1000)
        $env:AZCOPY_AUTO_LOGIN_TYPE = "MSI"
        $env:AZCOPY_JOB_PLAN_LOCATION = Join-Path $TestDrive "plans"
        $env:AZCOPY_LOG_LOCATION = Join-Path $TestDrive "logs"
        New-Item -ItemType Directory -Force -Path $env:AZCOPY_JOB_PLAN_LOCATION, $env:AZCOPY_LOG_LOCATION | Out-Null
        Set-Content -Path (Join-Path $env:AZCOPY_JOB_PLAN_LOCATION "old.plan") -Value "stale"
        Set-Content -Path (Join-Path $env:AZCOPY_LOG_LOCATION "33333333-3333-3333-3333-333333333333.log") -Value "INFO: started`nRESPONSE Status: 201 Created`nRESPONSE Status: 403 Forbidden`nX-Ms-Error-Code: [AuthorizationPermissionMismatch]`n<AuthenticationErrorDetail>`nSignature did not match. String to sign is secret`n</AuthenticationErrorDetail>`nERR: upload failed https://storage.example/container/blob?sig=secret"
        $File = Join-Path $TestDrive "content.bin"
        [System.IO.File]::WriteAllBytes($File, [byte[]](1, 2, 3))
        $Expiry = [uri]::EscapeDataString([DateTimeOffset]::UtcNow.AddMinutes(90).ToString("o"))
        $Message = try { Invoke-AzureCopyUtility -StorageUri "https://privateaccount.blob.core.windows.net/c/blob?se=$Expiry&sig=secret" -FilePath $File -Resource "resource" -WindowStyle Hidden } catch { $_.Exception.Message }
        $Message | Should Match "AzCopyDiagnostics; exitCode=1; status=Failed; total=1; completed=0; failed=0; skipped=0; category=ExitCode; version=Unknown; exeExists=True; priorProcess=(True|False|Unknown); azcopyEnv=.*AZCOPY_AUTO_LOGIN_TYPE.*; planFiles=1; logFiles=1; httpStatus=403; errorCode=AuthorizationPermissionMismatch; failedPhase=Upload; sasExpiryMinutesRemaining=8[89]; sasStartOffsetSeconds=Unknown; authDetail=SignatureMismatch; destHostKind=blob.core.windows.net; fileSizeBytes=3; sasParams=se,sig;"
        $Message | Should Not Match "secret|abc123|C:\\Users|storage.example|opaque|shared-secret"
        $Message | Should Not Match "privateaccount|(?:^|; )detail=|server rejected"
        (Test-AzCopyDiagnosticRecord -Message $Message) | Should Be $true
        $Message | Should Not Match "MSI"
    }

    It "reuses a valid cached executable on repeat calls in one PowerShell process" {
        Mock Invoke-WebRequest { throw "Unexpected AzCopy download" }
        $First = Invoke-AzureCopyUtility -StorageUri "uri" -FilePath "test.bin" -Resource "resource" -WindowStyle Hidden -Verbose 4>&1
        $Second = Invoke-AzureCopyUtility -StorageUri "uri" -FilePath "test.bin" -Resource "resource" -WindowStyle Hidden -Verbose 4>&1
        $First[1].Message | Should Match "status=Success"
        $Second[1].Message | Should Match "status=Success"
        Assert-MockCalled Start-Process -Times 2 -Scope It
        Assert-MockCalled Invoke-WebRequest -Times 0 -Scope It
    }

    It "retries a real parsed 403 with a newly renewed same-file SAS" {
        $script:ProcessCalls = 0
        $script:ProcessArguments = @()
        Mock Start-Sleep {}
        Mock Invoke-AzureStorageBlobUploadRenew { 'https://account.blob.core.windows.net/c/blob?sig=fresh' }
        Mock Start-Process {
            $script:ProcessCalls++
            $script:ProcessArguments += $ArgumentList
            if ($script:ProcessCalls -eq 1) {
                $Summary = '{"JobStatus":"Failed","TotalTransfers":1,"TransfersCompleted":0,"TransfersFailed":1,"TransfersSkipped":0}'
                $ErrorText = "RESPONSE Status: 403`nX-Ms-Error-Code: [AuthenticationFailed]`nAuthenticationErrorDetail: Signature did not match. string to sign secret"
                $Code = 1
            }
            else {
                $Summary = '{"JobStatus":"Completed","TotalTransfers":1,"TransfersCompleted":1,"TransfersFailed":0,"TransfersSkipped":0}'
                $ErrorText = ''
                $Code = 0
            }
            [IO.File]::WriteAllText($RedirectStandardOutput, (@{ MessageType = 'EndOfJob'; MessageContent = $Summary } | ConvertTo-Json -Compress))
            [IO.File]::WriteAllText($RedirectStandardError, $ErrorText)
            $Result = [pscustomobject]@{ HasExited = $true; ExitCode = $Code }
            $Result | Add-Member ScriptMethod WaitForExit { param($Timeout) return $true }
            $Result | Add-Member ScriptMethod Dispose {}
            return $Result
        }
        $Output = @(Invoke-AzureCopyUtility -StorageUri 'https://account.blob.core.windows.net/c/blob?sig=original' -FilePath 'test.bin' -Resource 'same-resource' -WindowStyle Hidden -SasReceivedAt ([DateTimeOffset]::UtcNow.AddSeconds(-20)) -Verbose 4>&1)
        $script:ProcessCalls | Should Be 2
        $script:ProcessArguments[1] | Should Match 'sig=fresh'
        ($Output | Out-String) | Should Match 'AzCopyAttempt; attempt=1; httpStatus=403; errorCode=AuthenticationFailed; authDetail=SignatureMismatch'
        ($Output | Out-String) | Should Match 'sasUriAgeSeconds=2[0-9]'
        ($Output | Out-String) | Should Not Match 'secret|sig=|account\.blob'
        Assert-MockCalled Invoke-AzureStorageBlobUploadRenew -Times 1 -Exactly -Scope It -ParameterFilter { $Resource -eq 'same-resource' }
    }

    It "recovers from an incomplete cached AzCopy directory using isolated staging" {
        Remove-Item -LiteralPath (Join-Path $script:CachedAzCopyDirectory "AzCopy.exe") -Force
        Mock Invoke-WebRequest { Set-Content -Path $OutFile -Value "mock archive" }
        Mock Expand-Archive {
            $Extracted = Join-Path $DestinationPath "azcopy_windows_amd64_mock"
            New-Item -ItemType Directory -Force -Path $Extracted | Out-Null
            Set-Content -Path (Join-Path $Extracted "AzCopy.exe") -Value "mock"
        }
        $Output = Invoke-AzureCopyUtility -StorageUri "uri" -FilePath "test.bin" -Resource "resource" -WindowStyle Hidden -Verbose 4>&1
        $Output[1].Message | Should Match "status=Success"
        Assert-MockCalled Invoke-WebRequest -Times 1 -Scope It
        Assert-MockCalled Expand-Archive -Times 1 -Scope It
        @(Get-ChildItem -LiteralPath $env:TEMP -Directory -Filter "AzCopyDownload_*").Count | Should Be 0
    }

    It "rejects zero exit with skipped transfers" {
        $script:Summary = '{"JobStatus":"Completed","TotalTransfers":1,"TransfersCompleted":0,"TransfersFailed":0,"TransfersSkipped":1}'
        $Message = try { Invoke-AzureCopyUtility -StorageUri "uri" -FilePath "test.bin" -Resource "resource" -WindowStyle Hidden } catch { $_.Exception.Message }
        $Message | Should Match "category=Incomplete"
    }

    It "rejects missing or malformed summaries" {
        $script:Summary = "sig=secret"
        $Message = try { Invoke-AzureCopyUtility -StorageUri "uri" -FilePath "test.bin" -Resource "resource" -WindowStyle Hidden } catch { $_.Exception.Message }
        $Message | Should Match "^AzCopyDiagnostics; exitCode=0; status=Failed; category=Incomplete; version=.*; exeExists=True; priorProcess=(True|False|Unknown); azcopyEnv=(?:none|AZCOPY_[A-Z0-9_,]+); planFiles=\d+; logFiles=\d+; httpStatus=None; errorCode=Unknown; failedPhase=Unknown; sasExpiryMinutesRemaining=Unknown; sasStartOffsetSeconds=Unknown; authDetail=Unknown; destHostKind=Unknown$"
        $Message | Should Not Match "secret"
    }

    It "sanitizes process start errors" {
        Mock Start-Process { throw "sig=secret" }
        $Message = try { Invoke-AzureCopyUtility -StorageUri "uri" -FilePath "test.bin" -Resource "resource" -WindowStyle Hidden } catch { $_.Exception.Message }
        $Message | Should Match "^AzCopyDiagnostics; status=Unknown; category=StartFailed; version=.*; exeExists=True; priorProcess=(True|False|Unknown); azcopyEnv=(?:none|AZCOPY_[A-Z0-9_,]+); planFiles=\d+; logFiles=\d+; httpStatus=None; errorCode=Unknown; failedPhase=Unknown; sasExpiryMinutesRemaining=Unknown; sasStartOffsetSeconds=Unknown; authDetail=Unknown; destHostKind=Unknown$"
        $Message | Should Not Match 'secret|(?:^|; )detail='
    }

    It "rejects arbitrary diagnostic fields and handles invalid or expired SAS values" {
        Test-AzCopyDiagnosticRecord -Message 'AzCopyDiagnostics; status=Failed; category=ExitCode; detail=secret' | Should Be $false
        Test-AzCopyDiagnosticRecord -Message 'AzCopyDiagnostics; status=Failed; category=ExitCode; errorCode=secret' | Should Be $false
        $Signals = Get-AzCopyFailureSignals -Lines @("ERROR upload failed Status Code: 503 secret", "error code=ArbitrarySecret") -StorageUri 'https://account.blob.core.windows.net/c?se=invalid&sig=secret' -FilePath 'missing'
        $Signals.httpStatus | Should Be '503'
        $Signals.errorCode | Should Be 'Unknown'
        $Signals.failedPhase | Should Be 'Upload'
        $Signals.sasExpiryMinutesRemaining | Should Be 'Unknown'
        $Expired = [uri]::EscapeDataString([DateTimeOffset]::UtcNow.AddMinutes(-10).ToString("o"))
        $Signals = Get-AzCopyFailureSignals -Lines @('ERR DNS lookup failed') -StorageUri "https://account.blob.core.windows.net/c?se=$Expired&sig=secret" -FilePath 'missing'
        $Signals.errorCode | Should Be 'DnsFailure'
        [long]$Signals.sasExpiryMinutesRemaining | Should BeLessThan 0
        $Signals = Get-AzCopyFailureSignals -Lines @('ERR DNS lookup failed', 'X-Ms-Error-Code: [AuthenticationFailed]') -StorageUri 'invalid' -FilePath 'missing'
        $Signals.errorCode | Should Be 'AuthenticationFailed'
        $Signals = Get-AzCopyFailureSignals -Lines @() -StorageUri "https://account.blob.core.windows.net.evil.example/c?se=$Expired&se=$Expired" -FilePath 'missing'
        $Signals.destHostKind | Should Be 'other'
        $Signals.sasExpiryMinutesRemaining | Should Be 'Unknown'
    }

    It "parses encoded SAS timestamps and classifies only authentication detail" {
        $Expiry = [uri]::EscapeDataString([uri]::EscapeDataString([DateTimeOffset]::UtcNow.AddMinutes(30).ToString("o")))
        $Start = [uri]::EscapeDataString([DateTimeOffset]::UtcNow.AddSeconds(-120).ToString("o"))
        $Signals = Get-AzCopyFailureSignals -Lines @('<AuthenticationErrorDetail>', 'Signature did not match. String to sign was secret', '</AuthenticationErrorDetail>') -StorageUri "https://account.blob.core.windows.net/c?%73%65=$Expiry&st=$Start&sig=secret" -FilePath 'missing'
        [long]$Signals.sasExpiryMinutesRemaining | Should BeGreaterThan 28
        [long]$Signals.sasStartOffsetSeconds | Should BeLessThan -119
        $Signals.authDetail | Should Be 'SignatureMismatch'
        $Future = [uri]::EscapeDataString([DateTimeOffset]::UtcNow.AddSeconds(120).ToString("o"))
        $Signals = Get-AzCopyFailureSignals -Lines @('AuthenticationErrorDetail: Signature not valid in the specified time frame') -StorageUri "https://account.blob.core.windows.net/c?sig=secret&st=$Future&se=$Expiry" -FilePath 'missing'
        [long]$Signals.sasStartOffsetSeconds | Should BeGreaterThan 118
        $Signals.authDetail | Should Be 'StartTimeInFuture'
        $Signals = Get-AzCopyFailureSignals -Lines @('AuthenticationErrorDetail: Signature not valid in the specified time frame') -StorageUri "https://account.blob.core.windows.net/c?se=2020-01-01T00%3A00%3A00Z&st=$Start" -FilePath 'missing'
        $Signals.authDetail | Should Be 'Expired'
        foreach ($Case in @(
            @('AuthenticationErrorDetail: token not yet valid', 'StartTimeInFuture'),
            @('AuthenticationErrorDetail: token has expired', 'Expired'),
            @('AuthenticationErrorDetail: no authentication information provided', 'NoAuthenticationInformation'),
            @('ERR Signature did not match secret', 'Unknown')
        )) {
            (Get-AzCopyFailureSignals -Lines @($Case[0]) -StorageUri 'invalid' -FilePath 'missing').authDetail | Should Be $Case[1]
        }
        Test-AzCopyDiagnosticRecord -Message 'AzCopyDiagnostics; status=Failed; category=ExitCode; authDetail=secret' | Should Be $false
    }

    It "reports only allowlisted SAS shape and never query values or unknown names" {
        $Shape = Get-AzCopySasShape -StorageUri 'https://account.blob.core.windows.net/c/space%20name?sv=1&se=2020&sig=a%2Bb%3D&secret=private' -AgeSeconds '3' -SameAsPrevious 'False'
        $Shape.sasParams | Should Be 'se,sig,sv'
        $Shape.otherParams | Should Be '1'
        $Shape.sigPresent | Should Be 'True'
        $Shape.sigLength | Should Be '4'
        $Shape.uriHasQuery | Should Be 'True'
        $Shape.uriPathSegments | Should Be '2'
        $Shape.uriFileNameKind | Should Be 'HasSpaceOrReserved'
        $Shape.sasUriAgeSeconds | Should Be '3'
        ($Shape | Out-String) | Should Not Match 'private|secret|account|a\+b'
        $Shape = Get-AzCopySasShape -StorageUri 'https://account.blob.core.windows.net/c/%C3%A9?sig=one&sig=two' -AgeSeconds 'Unknown' -SameAsPrevious 'Unknown'
        $Shape.uriFileNameKind | Should Be 'NonAscii'
        $Shape.sigLength | Should Be 'Unknown'
        $Shape = Get-AzCopySasShape -StorageUri 'https://account.blob.core.windows.net/c/' -AgeSeconds 'Unknown' -SameAsPrevious 'Unknown'
        $Shape.sasParams | Should Be 'none'
        $Shape.sigPresent | Should Be 'False'
        $Shape.uriHasQuery | Should Be 'False'
        $Shape.uriFileNameKind | Should Be 'Unknown'
        Test-AzCopyDiagnosticRecord -Message 'AzCopyDiagnostics; status=Failed; category=ExitCode; sasParams=sig,secret' | Should Be $false
    }

}

Describe "AzCopy authentication retries" {
    BeforeEach {
        $script:AttemptCount = 0
        $script:RenewCount = 0
        $script:SeenUris = @()
        $script:Waits = @()
        $script:Failure = 'AzCopyDiagnostics; status=Failed; category=ExitCode; httpStatus=403; errorCode=AuthenticationFailed; authDetail=SignatureMismatch; sasStartOffsetSeconds=-20'
        Mock Invoke-AzureCopyUtilityAttempt {
            $script:AttemptCount++
            $script:SeenUris += $StorageUri
            throw $script:Failure
        }
        Mock Invoke-AzureStorageBlobUploadRenew {
            $script:RenewCount++
            return "https://account.blob.core.windows.net/c/blob?sig=fresh$script:RenewCount"
        }
        Mock Invoke-AzureStorageBlobUpload {}
        Mock Start-Sleep { $script:Waits += $Seconds }
        $script:Arguments = @{ StorageUri = 'https://account.blob.core.windows.net/c/blob?sig=initial'; FilePath = 'missing'; Resource = 'specific-file-resource'; WindowStyle = 'Hidden' }
    }
    It "renews the same file for each bounded retry and stops on success" {
        Mock Invoke-AzureCopyUtilityAttempt {
            $script:AttemptCount++
            $script:SeenUris += $StorageUri
            if ($script:AttemptCount -lt 3) { throw $script:Failure }
        }
        $Output = @(Invoke-AzureCopyUtility @script:Arguments -Verbose 4>&1)
        $script:AttemptCount | Should Be 3
        $script:RenewCount | Should Be 2
        ($script:Waits -join ',') | Should Be '5,15'
        ($script:SeenUris -join ',') | Should Be 'https://account.blob.core.windows.net/c/blob?sig=initial,https://account.blob.core.windows.net/c/blob?sig=fresh1,https://account.blob.core.windows.net/c/blob?sig=fresh2'
        Assert-MockCalled Invoke-AzureStorageBlobUploadRenew -Times 2 -Exactly -Scope It -ParameterFilter { $Resource -eq 'specific-file-resource' }
        $Attempts = @($Output | Where-Object { $_.Message -like 'AzCopyAttempt;*' })
        $Attempts.Count | Should Be 3
        $Attempts[0].Message | Should Be 'AzCopyAttempt; attempt=1; httpStatus=403; errorCode=AuthenticationFailed; authDetail=SignatureMismatch; sasStartOffsetSeconds=-20'
        $Attempts[2].Message | Should Be 'AzCopyAttempt; attempt=3; httpStatus=None; errorCode=Unknown; authDetail=Unknown; sasStartOffsetSeconds=Unknown'
        ($Output | Out-String) | Should Not Match 'sig=|fresh|initial'
    }
    It "uses a fresh SAS for one native fallback after four retries" {
        $Output = @(Invoke-AzureCopyUtility @script:Arguments -Verbose 4>&1)
        $script:AttemptCount | Should Be 5
        $script:RenewCount | Should Be 5
        ($script:Waits -join ',') | Should Be '5,15,30,60'
        Assert-MockCalled Invoke-AzureStorageBlobUpload -Times 1 -Exactly -Scope It -ParameterFilter { $StorageUri -eq 'https://account.blob.core.windows.net/c/blob?sig=fresh5' -and $Resource -eq 'specific-file-resource' }
        ($Output | Out-String) | Should Match 'AzCopyFallback; attempted=True; outcome=Success'
    }
    It "does not retry unrelated failures" {
        $script:Failure = 'AzCopyDiagnostics; status=Failed; category=ExitCode; httpStatus=403; errorCode=AuthorizationFailure'
        $Message = try { Invoke-AzureCopyUtility @script:Arguments } catch { $_.Exception.Message }
        $Message | Should Be $script:Failure
        $script:AttemptCount | Should Be 1
        $script:RenewCount | Should Be 0
    }
    It "fails closed if renewal returns a stale or different-blob SAS" {
        Mock Invoke-AzureStorageBlobUploadRenew { return 'https://account.blob.core.windows.net/c/other?sig=secret' }
        $Message = try { Invoke-AzureCopyUtility @script:Arguments } catch { $_.Exception.Message }
        $Message | Should Be 'AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=DifferentBlob'
        $script:AttemptCount | Should Be 1
        Mock Invoke-AzureStorageBlobUploadRenew { return 'https://account.blob.core.windows.net/c/blob?sig=initial' }
        $Message = try { Invoke-AzureCopyUtility @script:Arguments } catch { $_.Exception.Message }
        $Message | Should Be 'AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Unchanged'
        Mock Invoke-AzureStorageBlobUploadRenew { return 'https://account.blob.core.windows.net/c/blob?other=value&sig=initial' }
        $Message = try { Invoke-AzureCopyUtility @script:Arguments } catch { $_.Exception.Message }
        $Message | Should Be 'AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Unchanged'
        Mock Invoke-AzureStorageBlobUploadRenew { return 'https://account.blob.core.windows.net/c/blob?notasig=secret' }
        $Message = try { Invoke-AzureCopyUtility @script:Arguments } catch { $_.Exception.Message }
        $Message | Should Be 'AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Missing'
    }
    It "sanitizes renewal errors without launching another attempt" {
        Mock Invoke-AzureStorageBlobUploadRenew { throw 'sig=secret' }
        $Message = try { Invoke-AzureCopyUtility @script:Arguments } catch { $_.Exception.Message }
        $Message | Should Be 'AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=RequestFailed'
        $script:AttemptCount | Should Be 1
    }
    It "falls back after an initial renewal error using a subsequent fresh SAS" {
        Mock Invoke-AzureStorageBlobUploadRenew {
            $script:RenewCount++
            if ($script:RenewCount -eq 1) { throw 'secret renewal error' }
            return 'https://account.blob.core.windows.net/c/blob?sig=fallback'
        }
        $Output = @(Invoke-AzureCopyUtility @script:Arguments -Verbose 4>&1)
        $script:AttemptCount | Should Be 1
        $script:RenewCount | Should Be 2
        ($Output | Out-String) | Should Match 'renewalReason=RequestFailed'
        ($Output | Out-String) | Should Match 'AzCopyFallback; attempted=True; outcome=Success'
        ($Output | Out-String) | Should Not Match 'secret|sig='
        Assert-MockCalled Invoke-AzureStorageBlobUpload -Times 1 -Exactly -Scope It -ParameterFilter { $StorageUri -eq 'https://account.blob.core.windows.net/c/blob?sig=fallback' }
    }
    It "throws a sanitized error when the native fallback fails" {
        Mock Invoke-AzureStorageBlobUpload { throw 'sig=secret' }
        $Messages = @(try { Invoke-AzureCopyUtility @script:Arguments -Verbose 4>&1 } catch { $_.Exception.Message })
        ($Messages | Out-String) | Should Match 'AzCopyFallback; attempted=True; outcome=Failed'
        ($Messages | Out-String) | Should Match 'category=NativeFallbackFailed'
        ($Messages | Out-String) | Should Not Match 'sig=secret'
        Assert-MockCalled Invoke-AzureStorageBlobUpload -Times 1 -Exactly -Scope It
    }
    It "compares the prior file SAS without retaining it in diagnostics" {
        $script:AzCopyPreviousFileUriHash = $null
        $script:AzCopyPreviousFileResource = $null
        $script:Comparisons = @()
        Mock Invoke-AzureCopyUtilityAttempt { $script:Comparisons += $SameAsPrevious }
        $null = Invoke-AzureCopyUtility @script:Arguments
        $script:Arguments.Resource = 'second-file'
        $null = Invoke-AzureCopyUtility @script:Arguments
        $script:Arguments.Resource = 'third-file'
        $script:Arguments.StorageUri = 'https://account.blob.core.windows.net/c/blob?sig=different'
        $null = Invoke-AzureCopyUtility @script:Arguments
        ($script:Comparisons -join ',') | Should Be 'Unknown,True,False'
        $script:AzCopyPreviousFileUriHash | Should Not Match 'sig=|different'
    }
}

Describe "Intune content processing" {
    $script:Resource = "deviceAppManagement/mobileApps/11111111-1111-1111-1111-111111111111/microsoft.graph.win32LobApp/contentVersions/12/files/22222222-2222-2222-2222-222222222222"
    It "returns only on the requested success state" {
        Mock Invoke-MSGraphOperation { [pscustomobject]@{ uploadState = "commitFileSuccess" } }
        (Wait-IntuneWin32AppFileProcessing -Stage CommitFile -Resource $script:Resource).uploadState | Should Be "commitFileSuccess"
    }
    It "returns safe IDs and state for commit failure" {
        Mock Invoke-MSGraphOperation { [pscustomobject]@{ uploadState = "commitFileFailed"; azureStorageUri = "sig=secret" } }
        $Message = try { Wait-IntuneWin32AppFileProcessing -Stage CommitFile -Resource $script:Resource } catch { $_.Exception.Message }
        $Message | Should Be "IntuneContentFailure; appId=11111111-1111-1111-1111-111111111111; contentVersionId=12; fileId=22222222-2222-2222-2222-222222222222; uploadState=commitFileFailed; reason=ServiceFailed"
    }
    It "rejects unknown states instead of polling forever" {
        Mock Invoke-MSGraphOperation { [pscustomobject]@{ uploadState = "sig=secret" } }
        $Message = try { Wait-IntuneWin32AppFileProcessing -Stage CommitFile -Resource $script:Resource } catch { $_.Exception.Message }
        $Message | Should Match "reason=UnexpectedState"
        $Message | Should Not Match "secret"
    }
    It "normalizes the renewal resource once" {
        Mock Invoke-MSGraphOperation {
            if ($Get) { [pscustomobject]@{ uploadState = "azureStorageUriRenewalSuccess"; azureStorageUri = "renewed" } }
        }
        Invoke-AzureStorageBlobUploadRenew -Resource $script:Resource | Should Be "renewed"
        Assert-MockCalled Invoke-MSGraphOperation -Times 1 -ParameterFilter { $Post -and $Resource -eq "$($script:Resource)/renewUpload" }
        Assert-MockCalled Invoke-MSGraphOperation -Times 1 -ParameterFilter { $Get -and $Resource -eq $script:Resource }
    }
    It "reports safe file state and expiration without returning Graph fields" {
        Mock Invoke-MSGraphOperation { [pscustomobject]@{ uploadState = 'azureStorageUriRequestSuccess'; azureStorageUriExpirationDateTime = [DateTimeOffset]::UtcNow.AddMinutes(30).ToString('o'); azureStorageUri = 'sig=secret' } }
        $Record = Get-AzCopyIntuneFileState -Resource $script:Resource -Phase 'Before' -Attempt 1
        $Record | Should Match '^IntuneFileState; phase=Before; attempt=1; queryStatus=Success; uploadState=azureStorageUriRequestSuccess; expiryMinutesRemaining=2[89]$'
        $Record | Should Not Match 'secret'
        Mock Invoke-MSGraphOperation { throw 'sig=secret' }
        $Record = Get-AzCopyIntuneFileState -Resource $script:Resource -Phase 'AfterFailure' -Attempt 1
        $Record | Should Be 'IntuneFileState; phase=AfterFailure; attempt=1; queryStatus=Failed; uploadState=Unknown; expiryMinutesRemaining=Unknown'
    }
}

Describe "Graph authentication control flow" {
    It "fails renewal safely if authentication is absent" {
        $OldHeader = $Global:AuthenticationHeader
        $Global:AuthenticationHeader = $null
        try {
            $Message = try { Invoke-AzureStorageBlobUploadRenew -Resource 'deviceAppManagement/mobileApps/test/files/test' -WarningAction SilentlyContinue } catch { $_.Exception.Message }
            $Message | Should Be 'SAS URI renewal request did not complete'
        }
        finally { $Global:AuthenticationHeader = $OldHeader }
    }
}

Describe "AzCopy native fallback integration" {
    It "returns success only after native chunks and finalization succeed" {
        $OldAccessToken = $Global:AccessToken
        $Global:AccessToken = @{ ExpiresOn = [DateTimeOffset]::UtcNow.AddHours(1) }
        try {
            $script:RenewCount = 0
            $File = Join-Path $TestDrive 'content.bin'
            [IO.File]::WriteAllBytes($File, [byte[]](1, 2, 3))
            Mock Invoke-AzureCopyUtilityAttempt { throw 'AzCopyDiagnostics; status=Failed; category=ExitCode; httpStatus=403; errorCode=AuthenticationFailed' }
            Mock Invoke-AzureStorageBlobUploadRenew {
                $script:RenewCount++
                if ($script:RenewCount -eq 1) { throw 'renewal failed' }
                'https://account.blob.core.windows.net/c/blob?sig=fresh'
            }
            Mock Invoke-AzureStorageBlobUploadChunk {}
            Mock Invoke-AzureStorageBlobUploadFinalize {}
            Mock Start-Sleep {}
            $Output = @(Invoke-AzureCopyUtility -StorageUri 'https://account.blob.core.windows.net/c/blob?sig=initial' -FilePath $File -Resource 'file-resource' -WindowStyle Hidden -Verbose 4>&1)
            ($Output | Out-String) | Should Match 'AzCopyFallback; attempted=True; outcome=Success'
            Assert-MockCalled Invoke-AzureStorageBlobUploadChunk -Times 1 -Exactly -Scope It -ParameterFilter { $StorageUri -eq 'https://account.blob.core.windows.net/c/blob?sig=fresh' }
            Assert-MockCalled Invoke-AzureStorageBlobUploadFinalize -Times 1 -Exactly -Scope It -ParameterFilter { $StorageUri -eq 'https://account.blob.core.windows.net/c/blob?sig=fresh' }
        }
        finally { $Global:AccessToken = $OldAccessToken }
    }
}

Describe "Public content commit gates" {
    BeforeEach {
        $script:AppId = "11111111-1111-1111-1111-111111111111"
        $script:FileId = "22222222-2222-2222-2222-222222222222"
        $script:Package = Join-Path $TestDrive "package.intunewin"
        Set-Content -Path $script:Package -Value "package"
        $script:Expanded = Join-Path $TestDrive "expanded\content.bin"
        New-Item -ItemType Directory -Force -Path (Split-Path $script:Expanded) | Out-Null
        Set-Content -Path $script:Expanded -Value "content"
        Mock Test-AuthenticationState { $true }
        Mock Get-IntuneWin32AppMetaData {
            [pscustomobject]@{ ApplicationInfo = [pscustomobject]@{
                FileName = "content.bin"; SetupFile = "setup.exe"; UnencryptedContentSize = 104857600
                EncryptionInfo = [pscustomobject]@{}
            } }
        }

        Mock Expand-IntuneWin32AppCompressedFile { $script:Expanded }
        Mock New-IntuneWin32AppBody { [ordered]@{} }
        Mock Get-IntuneWin32AppDefaultReturnCode { @() }
        Mock Invoke-MSGraphOperation {
            if ($Resource -eq "deviceAppManagement/mobileApps" -and $Post) { return [pscustomobject]@{ id = $script:AppId; '@odata.type' = '#microsoft.graph.win32LobApp' } }
            if ($Resource -match '/contentVersions$') { return [pscustomobject]@{ id = '12' } }
            if ($Resource -match '/files$') { return [pscustomobject]@{ id = $script:FileId } }
            if ($Resource -eq "deviceAppManagement/mobileApps/$($script:AppId)" -and $Get) { return [pscustomobject]@{ id = $script:AppId } }
        }
        Mock Wait-IntuneWin32AppFileProcessing {
            if ($Stage -eq 'AzureStorageUriRequest') { return [pscustomobject]@{ uploadState = 'azureStorageUriRequestSuccess'; azureStorageUri = 'uri' } }
            return [pscustomobject]@{ uploadState = 'commitFileSuccess' }
        }
        Mock Invoke-AzureStorageBlobUpload {}
        Mock Invoke-AzureCopyUtility {}
    }

    It "does not fall back or commit when AzCopy fails" {
        Mock Invoke-AzureCopyUtility { throw 'AzCopyDiagnostics; exitCode=7; status=Failed; category=ExitCode' }
        $args = @{ FilePath = $script:Package; DisplayName = 'app'; Description = 'app'; Publisher = 'app'; InstallCommandLine = 'install'; UninstallCommandLine = 'uninstall'; InstallExperience = 'system'; RestartBehavior = 'suppress'; DetectionRule = @([ordered]@{ test = 'value' }); UseAzCopy = $true }
        $Message = try { Add-IntuneWin32App @args } catch { $_.Exception.Message }
        $Message | Should Match 'reason=TransferFailed; AzCopyDiagnostics; exitCode=7; status=Failed'
        Assert-MockCalled Invoke-AzureStorageBlobUpload -Times 0 -Scope It
        Assert-MockCalled Invoke-MSGraphOperation -Times 0 -Scope It -ParameterFilter { $Post -and $Resource -match '/commit$' }
        Test-Path $script:Expanded | Should Be $false
    }

    It "commits after a successful verified native fallback" {
        Mock Invoke-AzureCopyUtility { Invoke-AzCopyNativeFallback -Resource $Resource -StorageUri $StorageUri -FilePath $FilePath }
        Mock Get-AzCopyRenewedUri { 'fresh-uri' }
        $Parameters = @{ FilePath = $script:Package; DisplayName = 'app'; Description = 'app'; Publisher = 'app'; InstallCommandLine = 'install'; UninstallCommandLine = 'uninstall'; InstallExperience = 'system'; RestartBehavior = 'suppress'; DetectionRule = @([ordered]@{ test = 'value' }); UseAzCopy = $true }
        $App = Add-IntuneWin32App @Parameters
        $App.id | Should Be $script:AppId
        Assert-MockCalled Invoke-AzureStorageBlobUpload -Times 1 -Exactly -Scope It -ParameterFilter { $StorageUri -eq 'fresh-uri' }
        Assert-MockCalled Invoke-MSGraphOperation -Times 1 -Exactly -Scope It -ParameterFilter { $Post -and $Resource -match '/commit$' }
    }

    It "never commits when the native fallback fails" {
        Mock Invoke-AzureCopyUtility { Invoke-AzCopyNativeFallback -Resource $Resource -StorageUri $StorageUri -FilePath $FilePath }
        Mock Get-AzCopyRenewedUri { 'fresh-uri' }
        Mock Invoke-AzureStorageBlobUpload { throw 'secret' }
        $Parameters = @{ FilePath = $script:Package; DisplayName = 'app'; Description = 'app'; Publisher = 'app'; InstallCommandLine = 'install'; UninstallCommandLine = 'uninstall'; InstallExperience = 'system'; RestartBehavior = 'suppress'; DetectionRule = @([ordered]@{ test = 'value' }); UseAzCopy = $true }
        $Message = try { Add-IntuneWin32App @Parameters } catch { $_.Exception.Message }
        $Message | Should Match 'category=NativeFallbackFailed'
        $Message | Should Not Match 'secret'
        Assert-MockCalled Invoke-MSGraphOperation -Times 0 -Exactly -Scope It -ParameterFilter { $Post -and $Resource -match '/commit$' }
    }

    It "does not patch the content version after commit processing fails" {
        Mock Wait-IntuneWin32AppFileProcessing {
            if ($Stage -eq 'AzureStorageUriRequest') { return [pscustomobject]@{ azureStorageUri = 'uri' } }
            throw (Get-IntuneWin32AppContentFailure -Resource $Resource -State 'commitFileFailed' -Reason 'ServiceFailed')
        }
        $Message = try { Update-IntuneWin32AppPackageFile -ID $script:AppId -FilePath $script:Package } catch { $_.Exception.Message }
        $Message | Should Match 'uploadState=commitFileFailed'
        Assert-MockCalled Invoke-MSGraphOperation -Times 0 -Scope It -ParameterFilter { $Patch }
        Test-Path $script:Expanded | Should Be $false
    }

    It "does not commit when the native upload fails" {
        Mock Invoke-AzureStorageBlobUpload { throw 'sig=secret' }
        $Message = try { Update-IntuneWin32AppPackageFile -ID $script:AppId -FilePath $script:Package } catch { $_.Exception.Message }
        $Message | Should Match 'reason=TransferFailed'
        $Message | Should Not Match 'secret'
        Assert-MockCalled Invoke-MSGraphOperation -Times 0 -Scope It -ParameterFilter { $Post -and $Resource -match '/commit$' }
    }

    It "sanitizes a failed commit request and does not patch" {
        Mock Invoke-MSGraphOperation {
            if ($Resource -match '/commit$') { throw 'sig=secret encryptionKey=secret' }
            if ($Resource -match '/contentVersions$') { return [pscustomobject]@{ id = '12' } }
            if ($Resource -match '/files$') { return [pscustomobject]@{ id = $script:FileId } }
            if ($Resource -eq "deviceAppManagement/mobileApps/$($script:AppId)" -and $Get) { return [pscustomobject]@{ id = $script:AppId } }
        }
        $Message = try { Update-IntuneWin32AppPackageFile -ID $script:AppId -FilePath $script:Package } catch { $_.Exception.Message }
        $Message | Should Match 'reason=CommitRequestFailed'
        $Message | Should Not Match 'secret'
        Assert-MockCalled Invoke-MSGraphOperation -Times 0 -Scope It -ParameterFilter { $Patch }
    }

    It "returns the app after an explicitly successful commit" {
        $App = Update-IntuneWin32AppPackageFile -ID $script:AppId -FilePath $script:Package
        $App.id | Should Be $script:AppId
        Assert-MockCalled Invoke-MSGraphOperation -Times 1 -Scope It -ParameterFilter { $Post -and $Resource -match '/commit$' }
        Assert-MockCalled Invoke-MSGraphOperation -Times 1 -Scope It -ParameterFilter { $Patch }
    }

    It "returns the app after AzCopy and commit succeed" {
        $Parameters = @{ FilePath = $script:Package; DisplayName = 'app'; Description = 'app'; Publisher = 'app'; InstallCommandLine = 'install'; UninstallCommandLine = 'uninstall'; InstallExperience = 'system'; RestartBehavior = 'suppress'; DetectionRule = @([ordered]@{ test = 'value' }); UseAzCopy = $true }
        $App = Add-IntuneWin32App @Parameters
        $App.id | Should Be $script:AppId
        Assert-MockCalled Invoke-AzureCopyUtility -Times 1 -Scope It
        Assert-MockCalled Invoke-MSGraphOperation -Times 1 -Scope It -ParameterFilter { $Post -and $Resource -match '/commit$' }
        Assert-MockCalled Invoke-MSGraphOperation -Times 1 -Scope It -ParameterFilter { $Patch }
    }

    It "keeps consecutive apps' file resources, SAS, size and encryption metadata separate" {
        $script:Sequence = 0
        $script:Uploads = @()
        $script:FileBodies = @()
        $script:Commits = @()
        Mock Get-IntuneWin32AppMetaData {
            [pscustomobject]@{ ApplicationInfo = [pscustomobject]@{
                FileName = "content.bin"; SetupFile = "setup.exe"; UnencryptedContentSize = 104857600
                EncryptionInfo = [pscustomobject]@{ EncryptionKey = "key$($script:Sequence + 1)" }
            } }
        }
        Mock Expand-IntuneWin32AppCompressedFile {
            $Directory = Join-Path $TestDrive "expanded$script:Sequence"
            New-Item -ItemType Directory -Force -Path $Directory | Out-Null
            $Path = Join-Path $Directory "content.bin"
            [IO.File]::WriteAllBytes($Path, [byte[]](1..$script:Sequence))
            return $Path
        }
        Mock Invoke-MSGraphOperation {
            if ($Resource -eq "deviceAppManagement/mobileApps" -and $Post) {
                $script:Sequence++
                return [pscustomobject]@{ id = "app$script:Sequence"; '@odata.type' = '#microsoft.graph.win32LobApp' }
            }
            if ($Resource -match '/contentVersions$') { return [pscustomobject]@{ id = "$script:Sequence" } }
            if ($Resource -match '/files$') {
                $script:FileBodies += [pscustomobject]@{ Resource = $Resource; Data = ($Body | ConvertFrom-Json) }
                return [pscustomobject]@{ id = "file$script:Sequence" }
            }
            if ($Resource -match '/commit$') { $script:Commits += [pscustomobject]@{ Resource = $Resource; Data = ($Body | ConvertFrom-Json) } }
            if ($Get) { return [pscustomobject]@{ id = "app$script:Sequence" } }
        }
        Mock Wait-IntuneWin32AppFileProcessing {
            if ($Stage -eq 'AzureStorageUriRequest') { return [pscustomobject]@{ azureStorageUri = "sas-for-$Resource" } }
            return [pscustomobject]@{ uploadState = 'commitFileSuccess' }
        }
        Mock Invoke-AzureCopyUtility {
            $script:Uploads += [pscustomobject]@{ Resource = $Resource; Uri = $StorageUri; Size = (Get-Item -LiteralPath $FilePath).Length }
        }
        $Parameters = @{ FilePath = $script:Package; DisplayName = 'app'; Description = 'app'; Publisher = 'app'; InstallCommandLine = 'install'; UninstallCommandLine = 'uninstall'; InstallExperience = 'system'; RestartBehavior = 'suppress'; DetectionRule = @([ordered]@{ test = 'value' }); UseAzCopy = $true }
        $null = Add-IntuneWin32App @Parameters
        $null = Add-IntuneWin32App @Parameters
        $script:Uploads.Count | Should Be 2
        foreach ($Index in 0..1) {
            $Number = $Index + 1
            $Expected = "deviceAppManagement/mobileApps/app$Number/microsoft.graph.win32LobApp/contentVersions/$Number/files/file$Number"
            $script:Uploads[$Index].Resource | Should Be $Expected
            $script:Uploads[$Index].Uri | Should Be "sas-for-$Expected"
            $script:Uploads[$Index].Size | Should Be $Number
            $script:FileBodies[$Index].Data.sizeEncrypted | Should Be $Number
            $script:Commits[$Index].Resource | Should Be "$Expected/commit"
            $script:Commits[$Index].Data.fileEncryptionInfo.encryptionKey | Should Be "key$Number"
        }
    }
}

Describe "Native process exit handling" {
    It "captures a short-lived process exit code in Windows PowerShell" {
        $OldTemp = $env:TEMP
        $env:TEMP = $TestDrive
        try {
            $Directory = Join-Path $TestDrive "AzCopy\azcopy_windows_amd64_real"
            New-Item -ItemType Directory -Force -Path $Directory | Out-Null
            Add-Type -TypeDefinition 'public class Program { public static int Main(string[] args) { return 7; } }' -OutputAssembly (Join-Path $Directory "AzCopy.exe") -OutputType ConsoleApplication
            $Message = try { Invoke-AzureCopyUtility -StorageUri "uri" -FilePath "test.bin" -Resource "resource" -WindowStyle Hidden } catch { $_.Exception.Message }
            $Message | Should Match "exitCode=7; status=Failed"
        }
        finally { $env:TEMP = $OldTemp }
    }
}

Describe "Native blob upload failures" {
    BeforeEach {
        $script:OldAccessToken = $Global:AccessToken
        $Global:AccessToken = @{ ExpiresOn = [DateTimeOffset]::UtcNow.AddHours(1) }
        $script:NativeFile = Join-Path $TestDrive "content.bin"
        Set-Content -Path $script:NativeFile -Value "content"
        Mock Start-Sleep {}
        Mock Invoke-AzureStorageBlobUploadChunk { throw "sig=secret" }
        Mock Invoke-AzureStorageBlobUploadFinalize {}
    }
    AfterEach { $Global:AccessToken = $script:OldAccessToken }

    It "throws after exhausted retries and does not finalize or expose the error" {
        $Messages = @(try { Invoke-AzureStorageBlobUpload -StorageUri "uri" -FilePath $script:NativeFile -Resource "resource" 3>&1 } catch { $_.Exception.Message })
        ($Messages | Out-String) | Should Match "Failed to upload chunk after"
        ($Messages | Out-String) | Should Not Match "secret"
        Assert-MockCalled Invoke-AzureStorageBlobUploadFinalize -Times 0 -Scope It
        $Stream = [IO.File]::Open($script:NativeFile, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $Stream.Dispose()
    }

    It "throws if block list finalization exhausts its retries" {
        Mock Invoke-AzureStorageBlobUploadChunk {}
        Mock Invoke-AzureStorageBlobUploadFinalize { throw 'sig=secret' }
        $Messages = @(try { Invoke-AzureStorageBlobUpload -StorageUri "uri" -FilePath $script:NativeFile -Resource "resource" 3>&1 } catch { $_.Exception.Message })
        ($Messages | Out-String) | Should Match "Failed to finalize upload after"
        ($Messages | Out-String) | Should Not Match "secret"
        Assert-MockCalled Invoke-AzureStorageBlobUploadFinalize -Times 8 -Exactly -Scope It
    }
}
