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

function Get-AzCopyFailureSignals {
    param([string[]]$Lines, [string]$StorageUri, [string]$FilePath)

    $Signals = [ordered]@{
        httpStatus = "None"; errorCode = "Unknown"; failedPhase = "Unknown"
        sasExpiryMinutesRemaining = "Unknown"; sasStartOffsetSeconds = "Unknown"
        authDetail = "Unknown"; destHostKind = "Unknown"
    }
    $Codes = @("AuthenticationFailed", "AuthorizationFailure", "AuthorizationPermissionMismatch",
        "AuthorizationSourceIPMismatch", "ServerBusy", "InternalError", "OperationTimedOut",
        "BlobAlreadyExists", "ContainerNotFound", "ContainerBeingDeleted", "ResourceNotFound",
        "ConditionNotMet", "RequestBodyTooLarge", "InvalidBlobOrBlock", "InvalidHeaderValue",
        "InvalidInput", "InvalidQueryParameterValue", "InvalidUri", "SasTokenExpired",
        "NetworkError", "DnsFailure", "TlsFailure", "Timeout")
    $ExplicitErrorCode = $false
    $InAuthenticationDetail = $false
    $TimeFrameDetail = $false
    foreach ($Line in $Lines) {
        if ($Line -match '(?i)AuthenticationErrorDetail') { $InAuthenticationDetail = $true }
        if ($InAuthenticationDetail -and $Signals.authDetail -eq "Unknown") {
            if ($Line -match '(?i)not valid in the specified time frame') { $TimeFrameDetail = $true }
            if ($Line -match '(?i)signature (?:did not|does not) match|signature mismatch|MAC signature.*not (?:the )?same') { $Signals.authDetail = "SignatureMismatch" }
            elseif ($Line -match '(?i)not yet valid|not valid yet|not valid before|start time.*(?:future|after.*current)') { $Signals.authDetail = "StartTimeInFuture" }
            elseif ($Line -match '(?i)\bexpired\b|(?:expiry|expiration).*before.*current') { $Signals.authDetail = "Expired" }
            elseif ($Line -match '(?i)no authentication information') { $Signals.authDetail = "NoAuthenticationInformation" }
        }
        if ($Line -match '(?i)</AuthenticationErrorDetail>' -or ($Line -match '(?i)AuthenticationErrorDetail' -and $Line -notmatch '(?i)<AuthenticationErrorDetail>')) { $InAuthenticationDetail = $false }
        if ($Line -match '(?i)\b(?:RESPONSE\s+Status|Status\s+Code)\s*[:=]\s*([1-5][0-9]{2})\b') {
            $Code = $Matches[1]
            if ($Signals.httpStatus -eq "None" -or ([int]$Signals.httpStatus -lt 400 -and [int]$Code -ge 400)) {
                $Signals.httpStatus = $Code
            }
        }
        if (-not $ExplicitErrorCode) {
            foreach ($Code in $Codes) {
                if ($Line -match ('(?i)\b(?:x-ms-error-code|error\s*code|code)\s*[:=]\s*[\["'']?' + [regex]::Escape($Code) + '\b|<Code>\s*' + [regex]::Escape($Code) + '\s*</Code>')) {
                    $Signals.errorCode = $Code
                    $ExplicitErrorCode = $true
                    break
                }
            }
            if ($Signals.errorCode -eq "Unknown" -and $Line -match '(?i)\b(?:error|failed|failure|ERR)\b') {
                if ($Line -match '(?i)\b(?:dns|no such host|name resolution)\b') { $Signals.errorCode = "DnsFailure" }
                elseif ($Line -match '(?i)\b(?:tls|ssl|certificate)\b') { $Signals.errorCode = "TlsFailure" }
                elseif ($Line -match '(?i)\b(?:timeout|timed out|deadline exceeded)\b') { $Signals.errorCode = "Timeout" }
                elseif ($Line -match '(?i)\b(?:connection refused|connection reset|network unreachable)\b') { $Signals.errorCode = "NetworkError" }
            }
        }
        if ($Signals.failedPhase -eq "Unknown" -and $Line -match '(?i)\b(?:error|failed|failure|ERR)\b') {
            if ($Line -match '(?i)\b(?:finaliz\w*|commit(?:ting)?)\b') { $Signals.failedPhase = "Finalize" }
            elseif ($Line -match '(?i)\b(?:upload\w*|transfer\w*)\b') { $Signals.failedPhase = "Upload" }
            elseif ($Line -match '(?i)\b(?:enumerat\w*)\b') { $Signals.failedPhase = "Enumerate" }
            elseif ($Line -match '(?i)\b(?:scan\w*)\b') { $Signals.failedPhase = "Scan" }
        }
    }
    try {
        $Uri = [uri]$StorageUri
        if ($Uri.IsAbsoluteUri -and $Uri.Host) {
            $Signals.destHostKind = if ($Uri.Host.EndsWith(".blob.core.windows.net", [StringComparison]::OrdinalIgnoreCase)) { "blob.core.windows.net" } else { "other" }
            $Parameters = @{ se = @(); st = @() }
            foreach ($Part in $Uri.Query.TrimStart('?').Split('&')) {
                $Separator = $Part.IndexOf('=')
                if ($Separator -lt 0) { continue }
                $Name = [uri]::UnescapeDataString($Part.Substring(0, $Separator)).ToLowerInvariant()
                if ($Parameters.ContainsKey($Name)) {
                    $Parameters[$Name] += $Part.Substring($Separator + 1)
                }
            }
            $Now = [DateTimeOffset]::UtcNow
            foreach ($Name in @("se", "st")) {
                if ($Parameters[$Name].Count -ne 1) { continue }
                $Value = [uri]::UnescapeDataString($Parameters[$Name][0])
                if ($Value -match '%[0-9A-Fa-f]{2}') { $Value = [uri]::UnescapeDataString($Value) }
                $Date = [DateTimeOffset]::MinValue
                if ([DateTimeOffset]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$Date)) {
                    $Difference = $Date.ToUniversalTime() - $Now
                    if ($Name -eq "se") { $Signals.sasExpiryMinutesRemaining = [string][long][Math]::Floor($Difference.TotalMinutes) }
                    else { $Signals.sasStartOffsetSeconds = [string][long][Math]::Floor($Difference.TotalSeconds) }
                }
            }
        }
    }
    catch { }
    if ($TimeFrameDetail -and $Signals.authDetail -eq "Unknown") {
        if ($Signals.sasStartOffsetSeconds -ne "Unknown" -and [long]$Signals.sasStartOffsetSeconds -gt 0) { $Signals.authDetail = "StartTimeInFuture" }
        elseif ($Signals.sasExpiryMinutesRemaining -ne "Unknown" -and [long]$Signals.sasExpiryMinutesRemaining -lt 0) { $Signals.authDetail = "Expired" }
    }
    try {
        $Item = Get-Item -LiteralPath $FilePath -ErrorAction Stop
        if (-not $Item.PSIsContainer -and $Item.Length -ge 0) { $Signals.fileSizeBytes = [string]$Item.Length }
    }
    catch { }
    return $Signals
}

function Get-AzCopySasShape {
    param([string]$StorageUri, [string]$AgeSeconds, [string]$SameAsPrevious)

    $Uri = $null
    if (-not [uri]::TryCreate($StorageUri, [UriKind]::Absolute, [ref]$Uri)) { return [ordered]@{} }
    $Allowed = @("sv", "ss", "srt", "sr", "sp", "st", "se", "sip", "spr", "sig", "skoid", "sktid", "skt", "ske", "sks", "skv", "rscc", "rscd", "rsce", "rscl", "rsct", "si", "sdd", "saoid", "suoid", "scid", "ses")
    $Names = @{}
    $Other = 0
    $Signatures = @()
    $HasQuery = -not [string]::IsNullOrEmpty($Uri.Query)
    if ($HasQuery) {
        foreach ($Part in $Uri.Query.TrimStart('?').Split('&')) {
            if ($Part -eq "") { continue }
            $Separator = $Part.IndexOf('=')
            $NameText = if ($Separator -ge 0) { $Part.Substring(0, $Separator) } else { $Part }
            $Name = [uri]::UnescapeDataString($NameText).ToLowerInvariant()
            if ($Name -in $Allowed) {
                $Names[$Name] = $true
                if ($Name -eq "sig") {
                    $Signatures += if ($Separator -ge 0) { [uri]::UnescapeDataString($Part.Substring($Separator + 1)) } else { "" }
                }
            }
            else { $Other++ }
        }
    }
    $Segments = @($Uri.AbsolutePath.Split('/') | Where-Object { $_ -ne "" })
    $FileNameKind = "Unknown"
    if ($Segments.Count -gt 0 -and -not $Uri.AbsolutePath.EndsWith('/')) {
        $FileName = [uri]::UnescapeDataString($Segments[-1])
        if ($FileName -match '[^\x00-\x7F]') { $FileNameKind = "NonAscii" }
        elseif ($FileName -match '[^A-Za-z0-9._~-]') { $FileNameKind = "HasSpaceOrReserved" }
        else { $FileNameKind = "ASCII" }
    }
    $ParameterNames = @($Names.Keys | Sort-Object)
    return [ordered]@{
        sasParams = if ($ParameterNames.Count) { $ParameterNames -join ',' } else { "none" }
        otherParams = [string]$Other
        sigPresent = [string]($Signatures.Count -gt 0)
        sigLength = if ($Signatures.Count -eq 1) { [string]$Signatures[0].Length } else { "Unknown" }
        uriHasQuery = [string]$HasQuery
        uriPathSegments = [string]$Segments.Count
        uriFileNameKind = $FileNameKind
        sasUriAgeSeconds = $AgeSeconds
        sasIsSameAsPreviousFileUri = $SameAsPrevious
    }
}

function Get-AzCopyIntuneFileState {
    param([string]$Resource, [string]$Phase, [int]$Attempt)

    $State = "Unknown"
    $Expiry = "Unknown"
    $QueryStatus = "Failed"
    try {
        $VerbosePreference = "SilentlyContinue"
        $WarningPreference = "SilentlyContinue"
        $File = $null
        # Graph helpers can use an unlabelled break when authentication is unavailable.
        do {
            $File = Invoke-MSGraphOperation -Get -APIVersion "Beta" -Resource $Resource -ErrorAction Stop
        } while ($false)
        if ($null -ne $File) {
            $QueryStatus = "Success"
            $AllowedStates = @("azureStorageUriRequestPending", "azureStorageUriRequestSuccess", "azureStorageUriRequestFailed", "azureStorageUriRequestTimedOut", "azureStorageUriRenewalPending", "azureStorageUriRenewalSuccess", "azureStorageUriRenewalFailed", "azureStorageUriRenewalTimedOut", "commitFilePending", "commitFileSuccess", "commitFileFailed", "commitFileTimedOut")
            if ($File.uploadState -cin $AllowedStates) { $State = $File.uploadState }
            $Date = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse([string]$File.azureStorageUriExpirationDateTime, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$Date)) {
                $Expiry = [string][long][Math]::Floor(($Date.ToUniversalTime() - [DateTimeOffset]::UtcNow).TotalMinutes)
            }
        }
    }
    catch { }
    return "IntuneFileState; phase=$Phase; attempt=$Attempt; queryStatus=$QueryStatus; uploadState=$State; expiryMinutesRemaining=$Expiry"
}

function Get-AzCopyRenewedUri {
    param([string]$Resource, [string]$StorageUri)

    try {
        $FreshUri = $null
        # Contain unlabelled breaks from the Graph helpers used by renewal.
        do {
            $FreshUri = Invoke-AzureStorageBlobUploadRenew -Resource $Resource -WarningAction SilentlyContinue -ErrorAction Stop
        } while ($false)
    }
    catch { throw "AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=RequestFailed" }
    if ([string]::IsNullOrWhiteSpace($FreshUri)) { throw "AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Missing" }
    if ($FreshUri -ceq $StorageUri) { throw "AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Unchanged" }
    try {
        $Previous = [uri]$StorageUri
        $Fresh = [uri]$FreshUri
        if (-not $Previous.IsAbsoluteUri -or -not $Fresh.IsAbsoluteUri) { throw "Invalid URI" }
        if ($Fresh.Scheme -ne "https" -or $Fresh.Host -ine $Previous.Host -or $Fresh.Port -ne $Previous.Port -or $Fresh.AbsolutePath -cne $Previous.AbsolutePath) {
            throw "AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=DifferentBlob"
        }
        $Signatures = @()
        foreach ($Uri in @($Previous, $Fresh)) {
            $Values = @()
            foreach ($Part in $Uri.Query.TrimStart('?').Split('&')) {
                $Separator = $Part.IndexOf('=')
                if ($Separator -ge 0 -and [uri]::UnescapeDataString($Part.Substring(0, $Separator)) -ieq "sig") {
                    $Values += [uri]::UnescapeDataString($Part.Substring($Separator + 1))
                }
            }
            $Signatures += ,$Values
        }
        if ($Signatures[1].Count -ne 1 -or [string]::IsNullOrWhiteSpace($Signatures[1][0])) {
            throw "AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Missing"
        }
        if ($Signatures[0].Count -eq 1 -and $Signatures[0][0] -ceq $Signatures[1][0]) {
            throw "AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Unchanged"
        }
    }
    catch {
        if ($_.Exception.Message -in @("AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=DifferentBlob", "AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Missing", "AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Unchanged")) { throw $_.Exception.Message }
        throw "AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Unknown"
    }
    return $FreshUri
}

function Invoke-AzCopyNativeFallback {
    param([string]$Resource, [string]$StorageUri, [string]$FilePath)

    try {
        $FreshUri = Get-AzCopyRenewedUri -Resource $Resource -StorageUri $StorageUri -ErrorAction Stop
        $Completed = $false
        do {
            $null = Invoke-AzureStorageBlobUpload -StorageUri $FreshUri -FilePath $FilePath -Resource $Resource -WarningAction SilentlyContinue -ErrorAction Stop
            $Completed = $true
        } while ($false)
        if (-not $Completed) { throw "Native upload did not complete" }
        Write-Verbose -Message "AzCopyFallback; attempted=True; outcome=Success"
    }
    catch {
        Write-Verbose -Message "AzCopyFallback; attempted=True; outcome=Failed"
        $Message = $_.Exception.Message
        if (Test-AzCopyDiagnosticRecord -Message $Message) { throw $Message }
        throw "AzCopyDiagnostics; status=Failed; category=NativeFallbackFailed"
    }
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
            { $_ -in @("total", "completed", "failed", "skipped", "planFiles", "logFiles", "otherParams", "uriPathSegments") } {
                if ($Value -notmatch '^(?:\d+|Unknown)$') { return $false }
            }
            "category" { if ($Value -notin @("None", "ExitCode", "Incomplete", "StartFailed", "ProcessError", "Timeout", "RenewalFailed", "NativeFallbackFailed")) { return $false } }
            "version" { if ($Value -notmatch '^(?:Unknown|[A-Za-z0-9._+-]{1,40})$') { return $false } }
            "exeExists" { if ($Value -notin @("True", "False")) { return $false } }
            "priorProcess" { if ($Value -notin @("True", "False", "Unknown")) { return $false } }
            "azcopyEnv" { if ($Value -notmatch '^(?:none|AZCOPY_[A-Z0-9_]+(?:,AZCOPY_[A-Z0-9_]+)*)$') { return $false } }
            "httpStatus" { if ($Value -notmatch '^(?:None|[1-5][0-9]{2})$') { return $false } }
            "errorCode" { if ($Value -cnotin @("AuthenticationFailed", "AuthorizationFailure", "AuthorizationPermissionMismatch", "AuthorizationSourceIPMismatch", "ServerBusy", "InternalError", "OperationTimedOut", "BlobAlreadyExists", "ContainerNotFound", "ContainerBeingDeleted", "ResourceNotFound", "ConditionNotMet", "RequestBodyTooLarge", "InvalidBlobOrBlock", "InvalidHeaderValue", "InvalidInput", "InvalidQueryParameterValue", "InvalidUri", "SasTokenExpired", "NetworkError", "DnsFailure", "TlsFailure", "Timeout", "Unknown")) { return $false } }
            "failedPhase" { if ($Value -cnotin @("Scan", "Enumerate", "Upload", "Finalize", "Unknown")) { return $false } }
            { $_ -in @("sasExpiryMinutesRemaining", "sasStartOffsetSeconds") } { if ($Value -notmatch '^(?:-?\d+|Unknown)$') { return $false } }
            "authDetail" { if ($Value -cnotin @("SignatureMismatch", "StartTimeInFuture", "Expired", "NoAuthenticationInformation", "Unknown")) { return $false } }
            "fileSizeBytes" { if ($Value -notmatch '^\d+$') { return $false } }
            "destHostKind" { if ($Value -cnotin @("blob.core.windows.net", "other", "Unknown")) { return $false } }
            "sasParams" {
                if ($Value -ne "none") {
                    $Allowed = @("sv", "ss", "srt", "sr", "sp", "st", "se", "sip", "spr", "sig", "skoid", "sktid", "skt", "ske", "sks", "skv", "rscc", "rscd", "rsce", "rscl", "rsct", "si", "sdd", "saoid", "suoid", "scid", "ses")
                    foreach ($Item in $Value.Split(',')) { if ($Item -cnotin $Allowed) { return $false } }
                }
            }
            { $_ -in @("sigPresent", "uriHasQuery") } { if ($Value -cnotin @("True", "False")) { return $false } }
            { $_ -in @("sigLength", "sasUriAgeSeconds") } { if ($Value -notmatch '^(?:\d+|Unknown)$') { return $false } }
            "uriFileNameKind" { if ($Value -cnotin @("ASCII", "NonAscii", "HasSpaceOrReserved", "Unknown")) { return $false } }
            "sasIsSameAsPreviousFileUri" { if ($Value -cnotin @("True", "False", "Unknown")) { return $false } }
            "renewalReason" { if ($Value -cnotin @("Unchanged", "DifferentBlob", "RequestFailed", "Missing", "Unknown")) { return $false } }
            default { return $false }
        }
    }
    return $Seen.ContainsKey("status") -and $Seen.ContainsKey("category")
}

function Invoke-AzureCopyUtility {
    [CmdletBinding()]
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
        [string]$WindowStyle,

        [Nullable[DateTimeOffset]]$SasReceivedAt
    )

    $SameAsPrevious = "Unknown"
    $Hasher = [Security.Cryptography.SHA256]::Create()
    try { $CurrentHash = [Convert]::ToBase64String($Hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($StorageUri))) }
    finally { $Hasher.Dispose() }
    if ($script:AzCopyPreviousFileUriHash -and $script:AzCopyPreviousFileResource -ne $Resource) {
        $SameAsPrevious = [string]($CurrentHash -ceq $script:AzCopyPreviousFileUriHash)
    }
    $script:AzCopyPreviousFileUriHash = $CurrentHash
    $script:AzCopyPreviousFileResource = $Resource
    $BackoffSeconds = @(5, 15, 30, 60)
    for ($Attempt = 1; $Attempt -le 5; $Attempt++) {
        Write-Verbose -Message (Get-AzCopyIntuneFileState -Resource $Resource -Phase "Before" -Attempt $Attempt)
        try {
            Invoke-AzureCopyUtilityAttempt -StorageUri $StorageUri -FilePath $FilePath -Resource $Resource -WindowStyle $WindowStyle -SasReceivedAt $SasReceivedAt -SameAsPrevious $SameAsPrevious -ErrorAction Stop
            $Signals = Get-AzCopyFailureSignals -Lines @() -StorageUri $StorageUri -FilePath $FilePath
            Write-Verbose -Message "AzCopyAttempt; attempt=$Attempt; httpStatus=None; errorCode=Unknown; authDetail=Unknown; sasStartOffsetSeconds=$($Signals.sasStartOffsetSeconds)"
            return
        }
        catch {
            $Message = $_.Exception.Message
            if (-not (Test-AzCopyDiagnosticRecord -Message $Message)) {
                $Message = "AzCopyDiagnostics; status=Unknown; category=ProcessError"
            }
            Write-Verbose -Message (Get-AzCopyIntuneFileState -Resource $Resource -Phase "AfterFailure" -Attempt $Attempt)
            $Values = @{ httpStatus = "None"; errorCode = "Unknown"; authDetail = "Unknown"; sasStartOffsetSeconds = "Unknown" }
            foreach ($Field in $Message.Substring("AzCopyDiagnostics; ".Length).Split(@("; "), [System.StringSplitOptions]::None)) {
                if ($Field -match '^([a-zA-Z]+)=(.*)$' -and $Values.ContainsKey($Matches[1])) { $Values[$Matches[1]] = $Matches[2] }
            }
            Write-Verbose -Message "AzCopyAttempt; attempt=$Attempt; httpStatus=$($Values.httpStatus); errorCode=$($Values.errorCode); authDetail=$($Values.authDetail); sasStartOffsetSeconds=$($Values.sasStartOffsetSeconds)"
            if ($Values.httpStatus -ne "403" -or $Values.errorCode -cne "AuthenticationFailed") { throw $Message }
            if ($Attempt -eq 5) {
                Invoke-AzCopyNativeFallback -Resource $Resource -StorageUri $StorageUri -FilePath $FilePath -ErrorAction Stop
                return
            }
            Start-Sleep -Seconds $BackoffSeconds[$Attempt - 1]
            try {
                $StorageUri = Get-AzCopyRenewedUri -Resource $Resource -StorageUri $StorageUri -ErrorAction Stop
                $SasReceivedAt = [DateTimeOffset]::UtcNow
            }
            catch {
                $RenewalMessage = $_.Exception.Message
                if (-not (Test-AzCopyDiagnosticRecord -Message $RenewalMessage)) {
                    $RenewalMessage = "AzCopyDiagnostics; status=Failed; category=RenewalFailed; renewalReason=Unknown"
                }
                Write-Verbose -Message $RenewalMessage
                Invoke-AzCopyNativeFallback -Resource $Resource -StorageUri $StorageUri -FilePath $FilePath -ErrorAction Stop
                return
            }
        }
    }
}

function Invoke-AzureCopyUtilityAttempt {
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
        [string]$WindowStyle,

        [Nullable[DateTimeOffset]]$SasReceivedAt,

        [string]$SameAsPrevious = "Unknown"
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
    $SasAgeSeconds = "Unknown"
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
        if ($null -ne $SasReceivedAt) {
            $SasAgeSeconds = [string][long][Math]::Max(0, [Math]::Floor(([DateTimeOffset]::UtcNow - $SasReceivedAt).TotalSeconds))
        }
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
        $Fields += "version=$($RuntimeDetails.version)"
        $Fields += "exeExists=$($RuntimeDetails.exeExists)"
        $Fields += "priorProcess=$($RuntimeDetails.priorProcess)"
        $Fields += "azcopyEnv=$($RuntimeDetails.azcopyEnv)"
        $Fields += "planFiles=$($RuntimeDetails.planFiles)"
        $Fields += "logFiles=$($RuntimeDetails.logFiles)"
        $Diagnostic = "AzCopyDiagnostics; " + ($Fields -join "; ")
        if (-not $Succeeded) { throw $Diagnostic }
        Write-Verbose -Message $Diagnostic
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
        $SignalLines = New-Object 'System.Collections.Generic.List[string]'
        if ($OriginalMessage -notlike "AzCopyDiagnostics;*") { $SignalLines.Add($OriginalMessage.Substring(0, [Math]::Min(8192, $OriginalMessage.Length))) }
        $JobId = $null
        foreach ($CapturePath in @($ErrorPath, $OutputPath)) {
            if ($CapturePath -and (Test-Path -LiteralPath $CapturePath -PathType Leaf)) {
                try {
                    $DetailPending = 0
                    foreach ($Line in [System.IO.File]::ReadLines($CapturePath)) {
                        if ([string]::IsNullOrWhiteSpace($Line)) { continue }
                        $Candidate = $Line.Substring(0, [Math]::Min(8192, $Line.Length))
                        try {
                            $Record = ConvertFrom-Json -InputObject $Line -ErrorAction Stop
                            if ($Record.MessageType -eq "EndOfJob" -and $Record.MessageContent) {
                                $FailedSummary = ConvertFrom-Json -InputObject $Record.MessageContent -ErrorAction Stop
                                if ($FailedSummary.JobID -match '^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') { $JobId = $FailedSummary.JobID }
                                $Candidate = [string]$FailedSummary.ErrorMsg
                                foreach ($Transfer in $FailedSummary.FailedTransfers) {
                                    if ($Transfer.ErrorCode -and $SignalLines.Count -lt 128) {
                                        $SignalLines.Add(("error code=" + [string]$Transfer.ErrorCode).Substring(0, [Math]::Min(8192, ("error code=" + [string]$Transfer.ErrorCode).Length)))
                                    }
                                }
                            }
                            elseif ($Record.MessageContent) {
                                $Candidate = [string]$Record.MessageContent
                                if ($Record.MessageType -eq "Init") {
                                    if ($Candidate -match '(?i)\bJob\s+([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\b') { $JobId = $Matches[1] }
                                    else {
                                        try {
                                            $Init = ConvertFrom-Json -InputObject $Candidate -ErrorAction Stop
                                            if ($Init.JobID -match '^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') { $JobId = $Init.JobID }
                                        }
                                        catch { }
                                    }
                                }
                            }
                        }
                        catch { }
                        if ($Candidate -match '(?i)<AuthenticationErrorDetail>' -and $Candidate -notmatch '(?i)</AuthenticationErrorDetail>') { $DetailPending = 3 }
                        if ($SignalLines.Count -lt 128 -and $Candidate -and ($DetailPending -gt 0 -or $Candidate -match '(?i)status|code|error|fail|ERR|timeout|timed out|dns|tls')) {
                            $SignalLines.Add($Candidate.Substring(0, [Math]::Min(8192, $Candidate.Length)))
                        }
                        if ($DetailPending -gt 0) { $DetailPending-- }
                    }
                }
                catch { }
            }
        }
        if ($JobId) {
            $LogDirectory = if ([string]::IsNullOrWhiteSpace($env:AZCOPY_LOG_LOCATION)) { Join-Path $env:USERPROFILE ".azcopy" } else { $env:AZCOPY_LOG_LOCATION }
            $JobLogPath = Join-Path $LogDirectory ($JobId + ".log")
            try {
                if (Test-Path -LiteralPath $JobLogPath -PathType Leaf) {
                    $DetailPending = 0
                    foreach ($Line in [System.IO.File]::ReadLines($JobLogPath)) {
                        if ($SignalLines.Count -ge 256) { break }
                        if ($Line -match '(?i)<AuthenticationErrorDetail>' -and $Line -notmatch '(?i)</AuthenticationErrorDetail>') { $DetailPending = 3 }
                        if ($DetailPending -gt 0 -or $Line -match '(?i)status|code|error|fail|ERR|timeout|timed out|dns|tls') {
                            $SignalLines.Add($Line.Substring(0, [Math]::Min(8192, $Line.Length)))
                        }
                        if ($DetailPending -gt 0) { $DetailPending-- }
                    }
                }
            }
            catch { }
        }
        foreach ($Name in @("version", "exeExists", "priorProcess", "azcopyEnv", "planFiles", "logFiles")) {
            if (-not ($ExistingNames -contains $Name)) { $FailureFields += "$Name=$($RuntimeDetails[$Name])" }
        }
        $Signals = Get-AzCopyFailureSignals -Lines @($SignalLines) -StorageUri $StorageUri -FilePath $FilePath
        foreach ($Name in $Signals.Keys) { $FailureFields += "$Name=$($Signals[$Name])" }
        $Shape = Get-AzCopySasShape -StorageUri $StorageUri -AgeSeconds $SasAgeSeconds -SameAsPrevious $SameAsPrevious
        foreach ($Name in $Shape.Keys) { $FailureFields += "$Name=$($Shape[$Name])" }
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
