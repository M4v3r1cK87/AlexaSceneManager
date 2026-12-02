#Requires -Version 7.4
#Requires -PSEdition Core
<#
.SYNOPSIS
List and selectively remove Alexa scenes from an Amazon.it account.
.DESCRIPTION
Sign in through the browser with your password and MFA. The script does not read
passwords or MFA codes, export cookies, or save the session for future sign-ins.
It checks authentication automatically every second without requiring ENTER:
it waits for a valid inventory, not just HTTP 200, then closes the login windows.
The session stays in memory for PowerShell scene management until the script exits.
During sign-in, close the browser windows or press Ctrl+C to cancel.
Requires Windows, PowerShell 7.4+, curl.exe, Internet access, and space for
Playwright and Chromium. Microsoft components are downloaded only after approval.
Node.js and the .NET SDK do not need to be installed separately.

The table uses NUMBER starting at 1, not the JavaScript console's zero-based index.
Enter comma-separated numbers, such as 1,2,3. Before confirmation, two lists show
the scenes to delete and the scenes to keep.
No scene is removed without the exact confirmation DELETE.
Numbers are reassigned on refresh: always use the latest table.
Per-scene progress distinguishes accepted requests from final verified removals.
Green ticks on requests mean accepted, pending verification; final Result markers
are shown after both server checks. Set NO_COLOR to disable progress colors.

The Amazon APIs used here are undocumented and may change. Removals cannot be
undone through this tool and may break routines that reference the removed scenes.
Routines, groups, and unselected devices are not deleted.
.PARAMETER ListOnly
Sign in and list scenes without allowing removals.
.EXAMPLE
pwsh -File .\Manage-AlexaScenes.ps1 -ListOnly
.EXAMPLE
pwsh -File .\Manage-AlexaScenes.ps1
#>
[CmdletBinding()]
param(
    [switch]$ListOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:AlexaOrigin = 'https://alexa.amazon.it'
$script:PlaywrightVersion = '1.65.2'
$script:AlexaEndpointsQuery = @'
query SceneInventory {
  endpoints {
    items {
      id
      friendlyName
      legacyAppliance { manufacturerName applianceTypes }
    }
  }
}
'@

function Initialize-AlexaPlaywright {
    param([Parameter(Mandatory)][string]$CacheRoot)

    $packageRoot = Join-Path $CacheRoot "playwright-$script:PlaywrightVersion"
    $assemblyPath = Join-Path $packageRoot 'lib\netstandard2.0\Microsoft.Playwright.dll'
    if (-not (Test-Path -LiteralPath $assemblyPath -PathType Leaf)) {
        if (Test-Path -LiteralPath $packageRoot) {
            throw "Incomplete Playwright cache: $packageRoot. No existing files were overwritten."
        }
        $answer = Read-Host 'Download Microsoft.Playwright from official NuGet (about 240 MB)? [Y/N]'
        if ($answer.Trim() -ine 'Y') {
            throw 'Download not approved. No Amazon sign-in was attempted.'
        }
        $curl = Get-Command curl.exe -ErrorAction Stop
        [void][IO.Directory]::CreateDirectory($CacheRoot)
        $staging = [IO.Path]::GetFullPath((Join-Path $CacheRoot "download-$([guid]::NewGuid().ToString('N'))"))
        [void][IO.Directory]::CreateDirectory($staging)
        try {
            $archive = Join-Path $staging 'playwright.nupkg'
            $unpacked = Join-Path $staging 'package'
            $url = "https://www.nuget.org/api/v2/package/Microsoft.Playwright/$script:PlaywrightVersion"
            Write-Host 'Downloading the Microsoft component...'
            & $curl.Source --fail --location --silent --show-error --proto '=https' --proto-redir '=https' `
                --connect-timeout 30 --max-time 600 --output $archive $url
            if ($LASTEXITCODE -ne 0) {
                throw "NuGet download failed (curl exit code $LASTEXITCODE)."
            }
            [IO.Compression.ZipFile]::ExtractToDirectory($archive, $unpacked)
            [xml]$manifest = [IO.File]::ReadAllText((Join-Path $unpacked 'Microsoft.Playwright.nuspec'))
            if (
                $manifest.package.metadata.id -cne 'Microsoft.Playwright' -or
                $manifest.package.metadata.version -cne $script:PlaywrightVersion
            ) {
                throw 'The downloaded package does not match the required dependency.'
            }
            Move-Item -LiteralPath $unpacked -Destination $packageRoot
        }
        finally {
            Remove-Item -LiteralPath $staging -Recurse -Force
        }
    }
    Add-Type -Path $assemblyPath
    return $packageRoot
}

function Invoke-AlexaGraphQL {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Query,
        [hashtable]$Variables = @{}
    )

    $headers = [Collections.Generic.Dictionary[string, string]]::new()
    $headers.Add('Content-Type', 'application/json')
    $headers.Add('Accept', 'application/json')
    $headers.Add('Origin', $script:AlexaOrigin)
    $headers.Add('Referer', "$script:AlexaOrigin/")
    $headers.Add('x-amzn-caller-package', 'AlexaDCWebsiteAssets')
    $url = "$script:AlexaOrigin/nexus/v1/graphql"
    $cookies = $Context.CookiesAsync([string[]]@($url)).GetAwaiter().GetResult()
    $csrf = $cookies | Where-Object Name -CEQ 'csrf' | Select-Object -First 1
    if ($null -ne $csrf) {
        $headers.Add('csrf', [Uri]::UnescapeDataString($csrf.Value))
    }
    $options = [Microsoft.Playwright.APIRequestContextOptions]::new()
    $options.Headers = $headers
    $options.Data = ConvertTo-Json -InputObject @{ query = $Query; variables = $Variables } -Depth 20 -Compress
    $options.Timeout = 30000
    $options.MaxRedirects = 0
    $options.FailOnStatusCode = $false
    $response = $Context.APIRequest.PostAsync($url, $options).GetAwaiter().GetResult()
    try {
        if ($response.Status -in @(401, 403)) {
            throw [UnauthorizedAccessException]::new('The Alexa session is unauthorized or has expired.')
        }
        if (-not $response.Ok) {
            throw "Alexa request failed: HTTP $($response.Status). No automatic retry."
        }
        $text = $response.TextAsync().GetAwaiter().GetResult()
    }
    finally {
        [void]([IAsyncDisposable]$response).DisposeAsync().GetAwaiter().GetResult()
    }
    try {
        $result = ConvertFrom-Json -InputObject $text -AsHashtable -Depth 100
    }
    catch [ArgumentException] {
        throw 'Alexa returned invalid JSON. Check sign-in and service availability.'
    }
    if ($result -isnot [Collections.IDictionary]) {
        throw 'Unexpected GraphQL response format.'
    }
    if ($result.Contains('errors') -and @($result['errors']).Count -gt 0) {
        $messages = @($result['errors'] | ForEach-Object { $_['message'] })
        if ($messages -contains 'Unauthenticated call') {
            throw [UnauthorizedAccessException]::new('Amazon sign-in is incomplete or the session has expired.')
        }
        throw "Alexa GraphQL error: $($messages -join '; ')"
    }
    if (-not $result.Contains('data') -or $result['data'] -isnot [Collections.IDictionary]) {
        throw 'The GraphQL response does not contain the expected data.'
    }
    return $result['data']
}

function Get-AlexaEndpoints {
    param([Parameter(Mandatory)]$Context)

    $data = Invoke-AlexaGraphQL -Context $Context -Query $script:AlexaEndpointsQuery
    if (
        $data['endpoints'] -isnot [Collections.IDictionary] -or
        $data['endpoints']['items'] -isnot [Collections.IList]
    ) {
        throw 'Unexpected Alexa endpoint inventory format.'
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($item in $data['endpoints']['items']) {
        if (
            $item -isnot [Collections.IDictionary] -or
            $item['id'] -isnot [string] -or
            -not $item['id'].StartsWith('amzn1.alexa.endpoint.', [StringComparison]::Ordinal) -or
            -not $seen.Add($item['id'])
        ) {
            throw 'Missing, unexpected, or duplicate Alexa endpoint ID. No safe selection is available.'
        }
        Write-Output $item
    }
}

function Wait-AlexaLogin {
    param([Parameter(Mandatory)]$Context)

    while ($true) {
        if (-not $Context.Browser.IsConnected -or $Context.Pages.Count -eq 0) {
            throw [OperationCanceledException]::new('Sign-in canceled: the browser window was closed.')
        }
        try {
            $endpoints = @(Get-AlexaEndpoints -Context $Context)
            return $endpoints
        }
        catch [UnauthorizedAccessException] {
            Start-Sleep -Seconds 1
        }
    }
}

function ConvertTo-AlexaSceneTable {
    param([AllowEmptyCollection()][object[]]$Endpoints = @())

    $scenes = @(
        foreach ($endpoint in $Endpoints) {
            $legacy = $endpoint['legacyAppliance']
            if ($legacy -isnot [Collections.IDictionary]) {
                continue
            }
            $types = @($legacy['applianceTypes'])
            if ($types -notcontains 'SCENE_TRIGGER' -and $types -notcontains 'ACTIVITY_TRIGGER') {
                continue
            }
            if ([string]::IsNullOrWhiteSpace($endpoint['friendlyName'])) {
                throw 'An Alexa scene has no valid name. A safe selection cannot be presented.'
            }
            $origin = $legacy['manufacturerName']
            if ([string]::IsNullOrWhiteSpace($origin)) {
                $origin = '(source unavailable)'
            }
            [pscustomobject]@{
                Number = 0
                Name = $endpoint['friendlyName']
                Source = $origin
                Id = $endpoint['id']
            }
        }
    ) | Sort-Object Source, Name, Id
    $number = 0
    foreach ($scene in $scenes) {
        $scene.Number = ++$number
        Write-Output $scene
    }
}

function Show-AlexaScenes {
    param([AllowEmptyCollection()][object[]]$Scenes = @())

    if ($Scenes.Count -eq 0) {
        Write-Host 'No scenes in this list.'
        return
    }
    $Scenes | Format-Table Number, Name, Source, Id -AutoSize -Wrap | Out-Host
    Write-Host "Scenes listed: $($Scenes.Count). Use the Number column (starting at 1)."
}

function Write-AlexaRemovalMark {
    param(
        [Parameter(Mandatory)][bool]$Success,
        [Parameter(Mandatory)][string]$Message
    )

    $symbol = if ($Success) { [char]0x2714 } else { [char]0x2718 }
    if ([string]::IsNullOrEmpty($env:NO_COLOR)) {
        $color = if ($Success) { [ConsoleColor]::Green } else { [ConsoleColor]::Red }
        Write-Host "$symbol $Message" -ForegroundColor $color
    }
    else {
        Write-Host "$symbol $Message"
    }
}

function ConvertTo-AlexaSceneSelection {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Scenes
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        throw [ArgumentException]::new('Empty selection: enter comma-separated numbers or Q to quit.')
    }
    $seen = [Collections.Generic.HashSet[int]]::new()
    $selected = [Collections.Generic.List[object]]::new()
    foreach ($part in $Text.Split(',')) {
        $token = $part.Trim()
        $number = 0
        if ($token -cnotmatch '^[1-9][0-9]*$' -or -not [int]::TryParse($token, [ref]$number)) {
            throw [ArgumentException]::new("Invalid number: '$token'. Example: 1,2,3.")
        }
        if (-not $seen.Add($number)) {
            throw [ArgumentException]::new("Repeated number: $number. No removals were sent.")
        }
        $matches = @($Scenes | Where-Object Number -EQ $number)
        if ($matches.Count -ne 1) {
            throw [ArgumentException]::new("Number $number does not exist in the current table.")
        }
        $selected.Add($matches[0])
    }
    return $selected.ToArray()
}

function Remove-AlexaScenes {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Selected
    )

    if ($Selected.Count -eq 0) {
        throw [ArgumentException]::new('No scenes selected.')
    }
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($scene in $Selected) {
        if ([string]::IsNullOrWhiteSpace($scene.Id) -or -not $ids.Add($scene.Id)) {
            throw [ArgumentException]::new('The selection contains missing or duplicate IDs.')
        }
    }
    Write-Host "Checking $($Selected.Count) selected scene identities..."
    $before = @(Get-AlexaEndpoints -Context $Context)
    $currentScenes = @(ConvertTo-AlexaSceneTable -Endpoints $before)
    foreach ($scene in $Selected) {
        $current = @($currentScenes | Where-Object Id -CEQ $scene.Id)
        if (
            $current.Count -ne 1 -or
            $current[0].Name -cne $scene.Name -or
            $current[0].Source -cne $scene.Source
        ) {
            throw "Scene '$($scene.Name)' has changed or no longer exists. No removals were sent."
        }
    }

    $attempted = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $acknowledged = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $requestFailure = $null
    $position = 0
    foreach ($scene in $Selected) {
        $position++
        $sceneLabel = ([string]$scene.Name).Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t').Replace("`e", '\x1b')
        Write-Host "[$position/$($Selected.Count)] Removing scene '$sceneLabel'... " -NoNewline
        [void]$attempted.Add($scene.Id)
        try {
            $data = Invoke-AlexaGraphQL -Context $Context -Query @'
mutation Forget($input: ForgetEndpointInput!) {
  forgetEndpoint(forgetEndpointInput: $input) { endpointId }
}
'@ -Variables @{ input = @{ endpointId = $scene.Id } }
            if (
                $data['forgetEndpoint'] -isnot [Collections.IDictionary] -or
                $data['forgetEndpoint']['endpointId'] -cne $scene.Id
            ) {
                throw 'Unexpected removal response: the change may already have taken effect.'
            }
            [void]$acknowledged.Add($scene.Id)
        }
        catch {
            Write-AlexaRemovalMark -Success $false -Message 'Request failed or unconfirmed.'
            $requestFailure = "Request for '$($scene.Name)' was not confirmed: $($_.Exception.Message)"
            Write-Warning "$requestFailure Batch stopped; no automatic retry."
            break
        }
        Write-AlexaRemovalMark -Success $true -Message 'Request accepted; verification pending.'
        Start-Sleep -Milliseconds 300
    }

    Write-Host "Checking the $($attempted.Count) attempted requests; please wait about 30 seconds..."
    $confirmed = [Collections.Generic.HashSet[string]]::new($attempted, [StringComparer]::Ordinal)
    $after = @()
    $check = 0
    foreach ($delay in @(5, 25)) {
        $check++
        Write-Host "Waiting $delay seconds before verification check $check/2..."
        Start-Sleep -Seconds $delay
        Write-Host "Verifying removal results ($check/2)..."
        try {
            $after = @(Get-AlexaEndpoints -Context $Context)
        }
        catch {
            Write-AlexaRemovalMark -Success $false -Message "Verification check $check/2 failed; removals remain unconfirmed."
            throw
        }
        $remaining = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($item in $after) {
            [void]$remaining.Add($item['id'])
        }
        $absentCount = 0
        foreach ($id in $attempted) {
            if ($remaining.Contains($id)) {
                [void]$confirmed.Remove($id)
            }
            else {
                $absentCount++
            }
        }
        $missingOthers = @($before | Where-Object {
            -not $attempted.Contains($_['id']) -and -not $remaining.Contains($_['id'])
        })
        if ($missingOthers.Count -gt 0) {
            Write-AlexaRemovalMark -Success $false -Message 'Verification stopped: unselected endpoints are missing.'
            Show-AlexaScenes -Scenes @(ConvertTo-AlexaSceneTable -Endpoints $after)
            throw 'Other endpoints are no longer present in the response. Verification is incomplete; no further removals are allowed.'
        }
        Write-Host "Verification check $check/2 complete: $absentCount/$($attempted.Count) attempted scenes currently absent."
    }

    $outcomes = foreach ($scene in $Selected) {
        $status = if (-not $attempted.Contains($scene.Id)) {
            'Not attempted: batch stopped'
        }
        elseif ($confirmed.Contains($scene.Id) -and $acknowledged.Contains($scene.Id)) {
            'Removed: verified'
        }
        elseif ($confirmed.Contains($scene.Id)) {
            'Absent, but response unconfirmed'
        }
        else {
            'Removal NOT verified'
        }
        $result = if (-not $attempted.Contains($scene.Id)) {
            '-'
        }
        elseif ($confirmed.Contains($scene.Id) -and $acknowledged.Contains($scene.Id)) {
            [string][char]0x2714
        }
        else {
            [string][char]0x2718
        }
        [pscustomobject]@{ Result = $result; Number = $scene.Number; Name = $scene.Name; Status = $status }
    }
    $outcomes | Format-Table Result, Number, Name, Status -AutoSize -Wrap | Out-Host
    if ($null -ne $requestFailure -or $confirmed.Count -ne $Selected.Count) {
        Write-Host 'Current scene list:'
        Show-AlexaScenes -Scenes @(ConvertTo-AlexaSceneTable -Endpoints $after)
        throw 'The operation was not fully confirmed. Review the results and current list; do not automatically reuse old selection numbers.'
    }
    Write-Host "Verified removal of $($confirmed.Count) scenes. All other initially listed endpoints are still present."
    Write-Host 'Fully close the Alexa mobile app and check the Scenes picker in routine actions again.'
    return $after
}

function Invoke-AlexaSceneManager {
    param([switch]$ReadOnly)

    if (-not $IsWindows) {
        throw 'This script requires Windows and PowerShell 7.4 or newer.'
    }
    $cacheRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'AlexaSceneManager'
    $environmentNames = @('PLAYWRIGHT_BROWSERS_PATH', 'PLAYWRIGHT_DRIVER_SEARCH_PATH', 'PLAYWRIGHT_NODEJS_PATH')
    $savedEnvironment = @{}
    foreach ($name in $environmentNames) {
        $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    }
    $playwright = $null
    $browser = $null
    $context = $null
    try {
        $packageRoot = Initialize-AlexaPlaywright -CacheRoot $cacheRoot
        [Environment]::SetEnvironmentVariable('PLAYWRIGHT_DRIVER_SEARCH_PATH', $packageRoot, 'Process')
        [Environment]::SetEnvironmentVariable('PLAYWRIGHT_BROWSERS_PATH', (Join-Path $cacheRoot 'browsers'), 'Process')
        [Environment]::SetEnvironmentVariable('PLAYWRIGHT_NODEJS_PATH', $null, 'Process')
        $playwright = [Microsoft.Playwright.Playwright]::CreateAsync().GetAwaiter().GetResult()
        if (-not (Test-Path -LiteralPath $playwright.Chromium.ExecutablePath -PathType Leaf)) {
            $answer = Read-Host 'Download Chromium into the script cache (several hundred MB)? [Y/N]'
            if ($answer.Trim() -ine 'Y') {
                throw 'Browser download not approved. No Amazon sign-in was attempted.'
            }
            $installCode = [Microsoft.Playwright.Program]::Main([string[]]@('install', 'chromium', '--no-shell'))
            if ($installCode -ne 0) {
                throw "Chromium installation failed (exit code $installCode)."
            }
        }
        $launchOptions = [Microsoft.Playwright.BrowserTypeLaunchOptions]::new()
        $launchOptions.Headless = $false
        $launchOptions.Channel = 'chromium'
        $browser = $playwright.Chromium.LaunchAsync($launchOptions).GetAwaiter().GetResult()
        $contextOptions = [Microsoft.Playwright.BrowserNewContextOptions]::new()
        $contextOptions.AcceptDownloads = $false
        $contextOptions.Locale = 'it-IT'
        $context = $browser.NewContextAsync($contextOptions).GetAwaiter().GetResult()
        $page = $context.NewPageAsync().GetAwaiter().GetResult()
        $gotoOptions = [Microsoft.Playwright.PageGotoOptions]::new()
        $gotoOptions.WaitUntil = [Microsoft.Playwright.WaitUntilState]::DOMContentLoaded
        $gotoOptions.Timeout = 30000
        [void]$page.GotoAsync("$script:AlexaOrigin/", $gotoOptions).GetAwaiter().GetResult()
        Write-Host 'Complete Amazon.it sign-in and MFA in the browser. Do not enter passwords or codes in PowerShell.'
        Write-Host 'Checking automatically every second; no need to press ENTER.'
        Write-Host 'The windows will close once sign-in is verified. Close them or press Ctrl+C to cancel.'
        $endpoints = @(Wait-AlexaLogin -Context $context)
        foreach ($loginPage in @($context.Pages)) {
            [void]$loginPage.CloseAsync().GetAwaiter().GetResult()
        }
        Write-Host 'Sign-in verified. Browser windows closed; continue in PowerShell.'
        while ($true) {
            $scenes = @(ConvertTo-AlexaSceneTable -Endpoints $endpoints)
            Show-AlexaScenes -Scenes $scenes
            if ($ReadOnly -or $scenes.Count -eq 0) {
                return
            }
            $text = Read-Host 'Enter scene numbers to delete (example: 1,2,3), R to refresh, or Q to quit'
            if ($text.Trim() -ieq 'Q') {
                return
            }
            if ($text.Trim() -ieq 'R') {
                $endpoints = @(Get-AlexaEndpoints -Context $context)
                continue
            }
            try {
                $selected = @(ConvertTo-AlexaSceneSelection -Text $text -Scenes $scenes)
            }
            catch [ArgumentException] {
                Write-Warning $_.Exception.Message
                continue
            }
            $selectedIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($scene in $selected) {
                [void]$selectedIds.Add($scene.Id)
            }
            $retained = @($scenes | Where-Object { -not $selectedIds.Contains($_.Id) })
            Write-Host "`nSCENES TO DELETE ($($selected.Count)):"
            Show-AlexaScenes -Scenes $selected
            Write-Host "`nSCENES TO KEEP ($($retained.Count)):"
            Show-AlexaScenes -Scenes $retained
            $confirmation = Read-Host 'This cannot be undone. Type DELETE exactly to confirm'
            if ($confirmation.Trim() -cne 'DELETE') {
                Write-Host 'Canceled. No removals were sent.'
                continue
            }
            $endpoints = @(Remove-AlexaScenes -Context $context -Selected $selected)
            Write-Host "`nUpdated remaining scenes:"
        }
    }
    finally {
        try {
            if ($null -ne $context) {
                [void]$context.CloseAsync().GetAwaiter().GetResult()
            }
        }
        finally {
            try {
                if ($null -ne $browser) {
                    [void]$browser.CloseAsync().GetAwaiter().GetResult()
                }
            }
            finally {
                try {
                    if ($null -ne $playwright) {
                        $playwright.Dispose()
                    }
                }
                finally {
                    foreach ($name in $environmentNames) {
                        [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process')
                    }
                }
            }
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Invoke-AlexaSceneManager -ReadOnly:$ListOnly
    }
    catch {
        Write-Error -ErrorRecord $_
        exit 1
    }
}
