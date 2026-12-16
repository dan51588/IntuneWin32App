function Wait-IntuneWin32AppFileProcessing {
    <#
    .SYNOPSIS
        Wait for contentVersions/files resource processing.

    .DESCRIPTION
        Wait for contentVersions/files resource processing.

    .NOTES
        Author:      Nickolaj Andersen
        Contact:     @NickolajA
        Created:     2020-01-04
        Updated:     2020-01-04

        Version history:
        1.0.0 - (2020-01-04) Function created
    #>    
    param(
        [parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Stage,

        [parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Resource
    )
    
    # Initialize poll counter for progressive backoff
    $PollCount = 0
    $Timer = [System.Diagnostics.Stopwatch]::StartNew()
    
    do {
        try {
            $GraphRequest = Invoke-MSGraphOperation -Get -APIVersion "Beta" -Resource $Resource -WarningAction SilentlyContinue -ErrorAction Stop
        }
        catch {
            throw (Get-IntuneWin32AppContentFailure -Resource $Resource -Reason "StatusRequestFailed")
        }
        switch ($GraphRequest.uploadState) {
            "$($Stage)Pending" {
                if ($Timer.Elapsed.TotalMinutes -ge 15) {
                    throw (Get-IntuneWin32AppContentFailure -Resource $Resource -State $GraphRequest.uploadState -Reason "PollingTimeout")
                }
                $PollCount++
                
                # Progressive backoff: 1s for first 5 polls, 3s for next 10 polls, 5s thereafter
                if ($PollCount -le 5) {
                    $WaitSeconds = 1
                }
                elseif ($PollCount -le 15) {
                    $WaitSeconds = 3
                }
                else {
                    $WaitSeconds = 5
                }
                
                Write-Verbose -Message "Intune service request for operation '$($Stage)' is in pending state (attempt $($PollCount)), waiting $($WaitSeconds) second(s)"
                Start-Sleep -Seconds $WaitSeconds
            }
            "$($Stage)Failed" {
                throw (Get-IntuneWin32AppContentFailure -Resource $Resource -State $GraphRequest.uploadState -Reason "ServiceFailed")
            }
            "$($Stage)TimedOut" {
                throw (Get-IntuneWin32AppContentFailure -Resource $Resource -State $GraphRequest.uploadState -Reason "ServiceTimedOut")
            }
            "$($Stage)Success" {
                break
            }
            default {
                throw (Get-IntuneWin32AppContentFailure -Resource $Resource -Reason "UnexpectedState")
            }
        }
    }
    until ($GraphRequest.uploadState -like "$($Stage)Success")
    Write-Verbose -Message "Intune service request for operation '$($Stage)' was successful with uploadState: $($GraphRequest.uploadState)"

    return $GraphRequest
}