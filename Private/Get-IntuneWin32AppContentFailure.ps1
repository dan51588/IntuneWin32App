function Get-IntuneWin32AppContentFailure {
    param(
        [string]$Resource,
        [string]$State,
        [string]$Reason
    )
    $Fields = @()
    if ($Resource -match '(?i)(?:^|/)mobileApps/([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})/microsoft\.graph\.win32LobApp/contentVersions/([0-9]+)/files/([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})(?:/|$)') {
        $Fields += "appId=$($Matches[1])", "contentVersionId=$($Matches[2])", "fileId=$($Matches[3])"
    }
    if ($State -in @("azureStorageUriRequestFailed", "azureStorageUriRequestTimedOut", "azureStorageUriRequestPending", "commitFileFailed", "commitFileTimedOut", "commitFilePending")) {
        $Fields += "uploadState=$State"
    }
    $Fields += "reason=$Reason"
    return "IntuneContentFailure; " + ($Fields -join "; ")
}
