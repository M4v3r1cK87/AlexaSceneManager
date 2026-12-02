#Requires -Version 7.4
[CmdletBinding()]
param([switch]$BrowserIntegration)

$ErrorActionPreference = 'Stop'
$path = Join-Path $PSScriptRoot 'Manage-AlexaScenes.ps1'
$tokens = $null
$parseErrors = $null
[void][Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    throw ($parseErrors.Message -join "`n")
}
. $path

$script:Passed = 0
$script:SleepCalls = [Collections.Generic.List[object]]::new()

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$MessagePattern = '*')
    try {
        & $Action | Out-Null
    }
    catch {
        Assert-True ($_.Exception.Message -like $MessagePattern) "Unexpected error: $($_.Exception.Message)"
        return
    }
    throw 'Expected an explicit failure.'
}

function Test-Case {
    param([string]$Name, [scriptblock]$Action)
    & $Action
    $script:Passed++
    Write-Host "PASS: $Name"
}

function New-TestEndpoint {
    param([string]$Id, [string]$Name, [string]$Origin = 'Home Assistant', [string]$Type = 'ACTIVITY_TRIGGER')
    return @{
        id = "amzn1.alexa.endpoint.$Id"
        friendlyName = $Name
        legacyAppliance = @{ manufacturerName = $Origin; applianceTypes = @($Type) }
    }
}

function New-TestContext {
    $script:SleepCalls.Clear()
    return [pscustomobject]@{
        Baseline = @(
            New-TestEndpoint 'keep-1' 'Keep 1'
            New-TestEndpoint 'keep-2' 'Keep 2'
            New-TestEndpoint 'keep-3' 'Keep 3'
            New-TestEndpoint 'keep-4' 'Keep 4'
            New-TestEndpoint 'keep-5' 'Keep 5'
            New-TestEndpoint 'keep-6' 'Keep 6'
            New-TestEndpoint 'old-a' 'Obsolete A'
            New-TestEndpoint 'old-b' 'Obsolete B'
            New-TestEndpoint 'foreign' 'Foreign scene' 'Another provider'
            New-TestEndpoint 'light' 'A light' 'Home Assistant' 'LIGHT'
        )
        Reads = 0
        Mutations = [Collections.Generic.List[string]]::new()
        Deleted = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        FailAt = 0
        WrongResult = $false
        ReappearAt = 0
        MissingOther = $false
        Malformed = $false
        UnauthenticatedReads = 0
        QueryError = $null
        FailReadAt = 0
        Browser = [pscustomobject]@{ IsConnected = $true }
        Pages = @('login-window')
    }
}

function Invoke-AlexaGraphQL {
    param($Context, [string]$Query, [hashtable]$Variables = @{})
    if ($Query.Contains('mutation Forget')) {
        $id = $Variables['input']['endpointId']
        $Context.Mutations.Add($id)
        if ($Context.FailAt -eq $Context.Mutations.Count) {
            throw 'Simulated HTTP 429'
        }
        [void]$Context.Deleted.Add($id)
        $returnedId = if ($Context.WrongResult) { 'amzn1.alexa.endpoint.unexpected' } else { $id }
        return @{ forgetEndpoint = @{ endpointId = $returnedId } }
    }
    $Context.Reads++
    if ($Context.Reads -eq $Context.FailReadAt) {
        throw 'Simulated verification API failure'
    }
    if ($Context.Reads -le $Context.UnauthenticatedReads) {
        throw [UnauthorizedAccessException]::new('Simulated pending login or MFA')
    }
    if ($null -ne $Context.QueryError -and $Context.Reads -eq 1) {
        throw [InvalidOperationException]::new($Context.QueryError)
    }
    if ($Context.Malformed -and $Context.Reads -eq 1) {
        return @{ endpoints = @{ items = 'not-an-array' } }
    }
    $items = @($Context.Baseline | Where-Object {
        (-not $Context.Deleted.Contains($_['id']) -or
            ($Context.ReappearAt -gt 0 -and $Context.Reads -ge $Context.ReappearAt)) -and
        (-not $Context.MissingOther -or $Context.Reads -eq 1 -or
            $_['id'] -ne 'amzn1.alexa.endpoint.keep-1')
    })
    return @{ endpoints = @{ items = $items } }
}

function Start-Sleep {
    param([int]$Seconds = 0, [int]$Milliseconds = 0)
    $script:SleepCalls.Add(@{ Seconds = $Seconds; Milliseconds = $Milliseconds })
}

function Get-TestSelection {
    param($Context, [string[]]$Ids)
    return @(ConvertTo-AlexaSceneTable -Endpoints $Context.Baseline) |
        Where-Object { $Ids -contains $_.Id }
}

Test-Case 'Login polls every second until a valid inventory arrives without console input' {
    function Read-Host { throw 'Login must not request console input.' }
    $context = New-TestContext
    $context.UnauthenticatedReads = 2
    $endpoints = @(Wait-AlexaLogin -Context $context)
    Assert-True ($context.Reads -eq 3) 'Login polling did not wait for authentication.'
    Assert-True (($script:SleepCalls.Seconds -join ',') -ceq '1,1') 'Polling interval was not one second.'
    Assert-True ($endpoints.Count -eq $context.Baseline.Count) 'Authenticated inventory was not returned.'
    Assert-True ($context.Mutations.Count -eq 0) 'Authentication polling modified the account.'
}

Test-Case 'A valid empty inventory completes authentication without retrying' {
    $context = New-TestContext
    $context.Baseline = @()
    $endpoints = @(Wait-AlexaLogin -Context $context)
    Assert-True ($endpoints.Count -eq 0 -and $context.Reads -eq 1) 'Empty authenticated inventory was rejected.'
    Assert-True ($script:SleepCalls.Count -eq 0) 'A successful authentication was retried.'
}

Test-Case 'Malformed inventories and unexpected API errors are not mistaken for pending login' {
    $context = New-TestContext
    $context.Malformed = $true
    Assert-Throws { Wait-AlexaLogin -Context $context } '*inventory format*'
    Assert-True ($context.Reads -eq 1 -and $script:SleepCalls.Count -eq 0) 'Malformed data was retried.'
    $context = New-TestContext
    $context.QueryError = 'Simulated HTTP 500'
    Assert-Throws { Wait-AlexaLogin -Context $context } '*HTTP 500*'
    Assert-True ($context.Reads -eq 1 -and $script:SleepCalls.Count -eq 0) 'Unexpected API failure was retried.'
}

Test-Case 'Closing the login window or disconnecting the browser cancels before another request' {
    foreach ($disconnected in @($false, $true)) {
        $context = New-TestContext
        if ($disconnected) {
            $context.Browser.IsConnected = $false
        }
        else {
            $context.Pages = @()
        }
        Assert-Throws { Wait-AlexaLogin -Context $context } '*Sign-in canceled*'
        Assert-True ($context.Reads -eq 0 -and $script:SleepCalls.Count -eq 0) 'Cancelled authentication was polled.'
    }
}

Test-Case 'Table lists scenes only, with one-based unique numbers and origins' {
    $context = New-TestContext
    $table = @(ConvertTo-AlexaSceneTable -Endpoints $context.Baseline)
    Assert-True ($table.Count -eq 9) 'Non-scene endpoint was included or a scene was lost.'
    Assert-True (($table.Number -join ',') -ceq '1,2,3,4,5,6,7,8,9') 'Wrong numbering.'
    Assert-True (@($table | Where-Object Source -CEQ 'Another provider').Count -eq 1) 'Source was lost.'
    Assert-True (@(ConvertTo-AlexaSceneTable -Endpoints @()).Count -eq 0) 'Empty scene list failed.'
    Assert-True (@(ConvertTo-AlexaSceneTable -Endpoints @($context.Baseline[0])).Count -eq 1) 'Single-scene list failed.'
}

Test-Case 'Comma-separated selection maps to displayed numbers, not zero-based indices' {
    $table = @(ConvertTo-AlexaSceneTable -Endpoints (New-TestContext).Baseline)
    $selected = @(ConvertTo-AlexaSceneSelection -Text '1, 3' -Scenes $table)
    Assert-True ($selected.Count -eq 2) 'Wrong selection count.'
    Assert-True ($selected[0].Id -ceq $table[0].Id -and $selected[1].Id -ceq $table[2].Id) 'Selection shifted.'
    foreach ($invalid in @('', '0', '-1', '1,1', '1,,2', '1-3', '1.5', '999', '99999999999999999999', '1; bad-command')) {
        Assert-Throws { ConvertTo-AlexaSceneSelection -Text $invalid -Scenes $table }
    }
}

Test-Case 'Only selected IDs are mutated and verified twice; six valid scenes survive' {
    $context = New-TestContext
    $selected = @(Get-TestSelection $context @('amzn1.alexa.endpoint.old-a', 'amzn1.alexa.endpoint.old-b'))
    $after = @(Remove-AlexaScenes -Context $context -Selected $selected)
    Assert-True (($context.Mutations -join ',') -ceq ($selected.Id -join ',')) 'Mutation scope changed.'
    Assert-True ($context.Reads -eq 3) 'Expected preflight and two verification reads.'
    Assert-True ((@($script:SleepCalls | Where-Object Seconds -GT 0).Seconds -join ',') -ceq '5,25') 'Wrong verification intervals.'
    Assert-True (@($after | Where-Object { $_['id'] -like '*.keep-*' }).Count -eq 6) 'Valid scenes were lost.'
    Assert-True (@($after | Where-Object { $_['id'] -like '*.light' }).Count -eq 1) 'Unrelated device was lost.'
}

Test-Case 'Progress identifies each scene and separates accepted requests from final verification' {
    $context = New-TestContext
    $selected = @(Get-TestSelection $context @('amzn1.alexa.endpoint.old-a', 'amzn1.alexa.endpoint.old-b'))
    $information = @()
    [void](Remove-AlexaScenes -Context $context -Selected $selected -InformationVariable information)
    $text = (@($information) | ForEach-Object { $_.MessageData.ToString() }) -join "`n"
    Assert-True ($text.Contains("[1/2] Removing scene 'Obsolete A'")) 'First scene progress was missing.'
    Assert-True ($text.Contains("[2/2] Removing scene 'Obsolete B'")) 'Second scene progress was missing.'
    Assert-True ($text.Contains("$([char]0x2714) Request accepted; verification pending.")) 'Accepted request was not marked as pending verification.'
    Assert-True ($text.IndexOf('verification pending') -lt $text.IndexOf('Waiting 5 seconds')) 'Acknowledgement did not precede verification.'
    Assert-True ($text.Contains('Waiting 25 seconds before verification check 2/2')) 'Final verification wait was not explained.'
    Assert-True ($text.IndexOf('Verified removal of 2 scenes') -gt $text.IndexOf('Verification check 2/2 complete')) 'Removal was confirmed too early.'
    Assert-True ($context.Reads -eq 3 -and $context.Mutations.Count -eq 2) 'Progress added backend calls.'
    Assert-True ((@($script:SleepCalls | Where-Object Seconds -GT 0).Seconds -join ',') -ceq '5,25') 'Progress changed verification delays.'
}

Test-Case 'Failed requests show a cross and never an accepted-request tick' {
    $context = New-TestContext
    $selected = @(Get-TestSelection $context @('amzn1.alexa.endpoint.old-a'))
    $context.FailAt = 1
    $information = @()
    $failure = $null
    try {
        [void](Remove-AlexaScenes -Context $context -Selected $selected -InformationVariable information)
    }
    catch {
        $failure = $_
    }
    $text = (@($information) | ForEach-Object { $_.MessageData.ToString() }) -join "`n"
    Assert-True ($null -ne $failure) 'Failed request was reported as success.'
    Assert-True ($text.Contains("$([char]0x2718) Request failed or unconfirmed.")) 'Failure marker was missing.'
    Assert-True (-not $text.Contains('Request accepted')) 'A failed request received a success marker.'
    Assert-True ($context.Mutations.Count -eq 1 -and $context.Reads -eq 3) 'Progress retried or skipped verification.'
}

Test-Case 'Verification API errors show unconfirmed status and stop without a retry' {
    $context = New-TestContext
    $selected = @(Get-TestSelection $context @('amzn1.alexa.endpoint.old-a'))
    $context.FailReadAt = 2
    $information = @()
    $failure = $null
    try {
        [void](Remove-AlexaScenes -Context $context -Selected $selected -InformationVariable information)
    }
    catch {
        $failure = $_
    }
    $text = (@($information) | ForEach-Object { $_.MessageData.ToString() }) -join "`n"
    Assert-True ($null -ne $failure) 'Verification error was swallowed.'
    Assert-True ($text.Contains("$([char]0x2718) Verification check 1/2 failed; removals remain unconfirmed.")) 'Verification failure was not visible.'
    Assert-True (-not $text.Contains('Verified removal of')) 'Unverified removal was reported as complete.'
    Assert-True ($context.Reads -eq 2 -and $context.Mutations.Count -eq 1) 'Verification error triggered extra requests.'
}

Test-Case 'Changed or missing selected scenes abort the whole batch before mutation' {
    foreach ($missing in @($false, $true)) {
        $context = New-TestContext
        $selected = @(Get-TestSelection $context @('amzn1.alexa.endpoint.old-a', 'amzn1.alexa.endpoint.old-b'))
        if ($missing) {
            $context.Baseline = @($context.Baseline | Where-Object { $_['id'] -ne $selected[0].Id })
        }
        else {
            ($context.Baseline | Where-Object { $_['id'] -eq $selected[0].Id })['friendlyName'] = 'Changed name'
        }
        Assert-Throws { Remove-AlexaScenes -Context $context -Selected $selected } '*No removals were sent*'
        Assert-True ($context.Mutations.Count -eq 0) 'Stale selection triggered deletion.'
    }
}

Test-Case 'Partial API failure stops without retrying or attempting later selections' {
    $context = New-TestContext
    $selected = @(Get-TestSelection $context @('amzn1.alexa.endpoint.old-a', 'amzn1.alexa.endpoint.old-b', 'amzn1.alexa.endpoint.foreign'))
    $context.FailAt = 2
    Assert-Throws { Remove-AlexaScenes -Context $context -Selected $selected } '*not fully confirmed*'
    Assert-True ($context.Mutations.Count -eq 2) 'Mutation was retried or batch continued.'
    Assert-True (-not $context.Deleted.Contains($selected[2].Id)) 'Later selection was modified.'
    Assert-True ($context.Reads -eq 3) 'Partial result was not verified.'
}

Test-Case 'A scene that returns during the second check is not reported as removed' {
    $context = New-TestContext
    $selected = @(Get-TestSelection $context @('amzn1.alexa.endpoint.old-a'))
    $context.ReappearAt = 3
    Assert-Throws { Remove-AlexaScenes -Context $context -Selected $selected } '*not fully confirmed*'
    Assert-True ($context.Mutations.Count -eq 1) 'Deletion was retried.'
}

Test-Case 'Missing unselected endpoints prevent a success result' {
    $context = New-TestContext
    $selected = @(Get-TestSelection $context @('amzn1.alexa.endpoint.old-a'))
    $context.MissingOther = $true
    Assert-Throws { Remove-AlexaScenes -Context $context -Selected $selected } '*Other endpoints*'
}

Test-Case 'An unexpected mutation acknowledgement is verified but never silently accepted' {
    $context = New-TestContext
    $selected = @(Get-TestSelection $context @('amzn1.alexa.endpoint.old-a'))
    $context.WrongResult = $true
    Assert-Throws { Remove-AlexaScenes -Context $context -Selected $selected } '*not fully confirmed*'
    Assert-True ($context.Mutations.Count -eq 1 -and $context.Reads -eq 3) 'Ambiguous request was retried or not verified.'
}

Test-Case 'Malformed or duplicate endpoint inventories fail explicitly' {
    $context = New-TestContext
    $context.Malformed = $true
    Assert-Throws { Get-AlexaEndpoints -Context $context } '*inventory format*'
    $context = New-TestContext
    $context.Baseline += $context.Baseline[0]
    Assert-Throws { Get-AlexaEndpoints -Context $context } '*duplicate*'
}

Test-Case 'Empty or duplicate ID selections are rejected before any API read or mutation' {
    $context = New-TestContext
    Assert-Throws { Remove-AlexaScenes -Context $context -Selected @() } '*No scenes*'
    $selected = @(Get-TestSelection $context @('amzn1.alexa.endpoint.old-a'))
    Assert-Throws { Remove-AlexaScenes -Context $context -Selected @($selected[0], $selected[0]) } '*duplicate IDs*'
    Assert-True ($context.Reads -eq 0 -and $context.Mutations.Count -eq 0) 'Invalid selection reached API.'
}

if ($BrowserIntegration) {
    . $path
    Test-Case 'Closing the last browser window preserves in-memory cookies and API access' {
        $cacheRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'AlexaSceneManager'
        $packageRoot = Initialize-AlexaPlaywright -CacheRoot $cacheRoot
        $names = @('PLAYWRIGHT_BROWSERS_PATH', 'PLAYWRIGHT_DRIVER_SEARCH_PATH', 'PLAYWRIGHT_NODEJS_PATH')
        $saved = @{}
        foreach ($name in $names) {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        }
        $playwright = $null
        $browser = $null
        $context = $null
        try {
            [Environment]::SetEnvironmentVariable('PLAYWRIGHT_BROWSERS_PATH', (Join-Path $cacheRoot 'browsers'), 'Process')
            [Environment]::SetEnvironmentVariable('PLAYWRIGHT_DRIVER_SEARCH_PATH', $packageRoot, 'Process')
            [Environment]::SetEnvironmentVariable('PLAYWRIGHT_NODEJS_PATH', $null, 'Process')
            $playwright = [Microsoft.Playwright.Playwright]::CreateAsync().GetAwaiter().GetResult()
            $options = [Microsoft.Playwright.BrowserTypeLaunchOptions]::new()
            $options.Headless = $false
            $options.Channel = 'chromium'
            $browser = $playwright.Chromium.LaunchAsync($options).GetAwaiter().GetResult()
            $context = $browser.NewContextAsync().GetAwaiter().GetResult()
            $page = $context.NewPageAsync().GetAwaiter().GetResult()
            [void]$page.SetContentAsync('<title>Local window closure test</title>').GetAwaiter().GetResult()
            $popup = $context.NewPageAsync().GetAwaiter().GetResult()
            [void]$popup.SetContentAsync('<title>Local login popup fixture</title>').GetAwaiter().GetResult()
            $cookie = [Microsoft.Playwright.Cookie]::new()
            $cookie.Name = 'scene-test'
            $cookie.Value = 'in-memory-fixture'
            $cookie.Url = 'https://session-fixture.invalid'
            [void]$context.AddCookiesAsync([Microsoft.Playwright.Cookie[]]@($cookie)).GetAwaiter().GetResult()
            foreach ($loginPage in @($context.Pages)) {
                [void]$loginPage.CloseAsync().GetAwaiter().GetResult()
            }
            Assert-True ($context.Pages.Count -eq 0) 'A browser page is still open.'
            Assert-True $browser.IsConnected 'Closing the window destroyed the API session.'
            $cookies = $context.CookiesAsync([string[]]@($cookie.Url)).GetAwaiter().GetResult()
            Assert-True (@($cookies | Where-Object Name -CEQ 'scene-test').Count -eq 1) 'In-memory session state was lost.'
            $authenticationRequired = $false
            try {
                [void](Get-AlexaEndpoints -Context $context)
            }
            catch [UnauthorizedAccessException] {
                $authenticationRequired = $true
            }
            Assert-True $authenticationRequired 'The anonymous API request did not complete as expected.'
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
                        foreach ($name in $names) {
                            [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process')
                        }
                    }
                }
            }
        }
    }
    Test-Case 'Automatic login closes windows and both previews partition the displayed scene IDs' {
        $script:AlexaOrigin = 'data:text/html,<title>Local authentication fixture</title>#'
        function Read-Host {
            param([string]$Prompt)
            Assert-True $script:Flow.Authenticated 'Console input was requested before automatic login.'
            Assert-True ($script:Flow.Context.Pages.Count -eq 0) 'A login window is still visible.'
            if ($Prompt -clike '*DELETE*') {
                Assert-True ($script:Flow.Tables.Count -eq 3) 'Both previews must precede confirmation.'
            }
            Assert-True ($script:Flow.Inputs.Count -gt 0) "Unexpected prompt: $Prompt"
            return $script:Flow.Inputs.Dequeue()
        }
        function Get-AlexaEndpoints {
            param($Context)
            $script:Flow.Context = $Context
            $script:Flow.Browser = $Context.Browser
            if (-not $script:Flow.Authenticated) {
                Assert-True ($Context.Pages.Count -gt 0) 'Window closed before authentication.'
                $script:Flow.LoginReads++
                if ($script:Flow.LoginReads -le 2) {
                    throw [UnauthorizedAccessException]::new('Simulated pending MFA')
                }
                $popup = $Context.NewPageAsync().GetAwaiter().GetResult()
                [void]$popup.SetContentAsync('<title>Local login popup</title>').GetAwaiter().GetResult()
                $script:Flow.Authenticated = $true
            }
            else {
                Assert-True ($Context.Pages.Count -eq 0) 'Login windows remain during scene management.'
            }
            foreach ($item in $script:Flow.Baseline) {
                if (-not $script:Flow.Deleted.Contains($item['id'])) {
                    Write-Output $item
                }
            }
        }
        function Show-AlexaScenes {
            param([AllowEmptyCollection()][object[]]$Scenes = @())
            Assert-True ($script:Flow.Context.Pages.Count -eq 0) 'Scene lists appeared before window closure.'
            $script:Flow.Tables.Add([object]$Scenes)
        }
        function Invoke-AlexaGraphQL {
            param($Context, [string]$Query, [hashtable]$Variables = @{})
            Assert-True ($Context.Pages.Count -eq 0) 'A window remains open during deletion.'
            Assert-True ($Query.Contains('mutation Forget')) 'Unexpected fixture request.'
            $id = $Variables['input']['endpointId']
            $script:Flow.Mutations.Add($id)
            [void]$script:Flow.Deleted.Add($id)
            return @{ forgetEndpoint = @{ endpointId = $id } }
        }
        $cases = @(
            @{ ReadOnly = $true; Inputs = @(); Deleted = 0 },
            @{ ReadOnly = $false; Inputs = @('1,3', 'NO', 'Q'); Deleted = 0 },
            @{ ReadOnly = $false; Inputs = @('1,2,3', 'DELETE'); Deleted = 3 }
        )
        foreach ($case in $cases) {
            $script:SleepCalls.Clear()
            $inputs = [Collections.Generic.Queue[string]]::new()
            foreach ($value in $case.Inputs) {
                $inputs.Enqueue($value)
            }
            $script:Flow = [pscustomobject]@{
                Authenticated = $false
                LoginReads = 0
                Context = $null
                Browser = $null
                Inputs = $inputs
                Baseline = @(
                    New-TestEndpoint 'duplicate-a' 'Same name'
                    New-TestEndpoint 'duplicate-b' 'Same name'
                    New-TestEndpoint 'other' 'Z other scene'
                )
                Tables = [Collections.Generic.List[object]]::new()
                Mutations = [Collections.Generic.List[string]]::new()
                Deleted = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            }
            Invoke-AlexaSceneManager -ReadOnly:$case.ReadOnly
            Assert-True ($script:Flow.LoginReads -eq 3) 'Automatic MFA polling did not finish.'
            Assert-True ($script:Flow.Inputs.Count -eq 0) 'Unexpected console interaction.'
            Assert-True (-not $script:Flow.Browser.IsConnected) 'Browser process remained after script exit.'
            Assert-True ($script:Flow.Mutations.Count -eq $case.Deleted) 'Wrong deletion count.'
            $loginSleeps = @($script:SleepCalls | Where-Object Seconds -EQ 1)
            Assert-True ($loginSleeps.Count -eq 2) 'Automatic login did not use one-second polling.'
            if ($case.ReadOnly) {
                Assert-True ($script:Flow.Tables.Count -eq 1) 'Read-only mode requested destructive confirmation.'
                continue
            }
            $initial = @($script:Flow.Tables[0])
            $removed = @($script:Flow.Tables[1])
            $retained = @($script:Flow.Tables[2])
            $removedIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($scene in $removed) {
                [void]$removedIds.Add($scene.Id)
            }
            Assert-True (($removed.Count + $retained.Count) -eq $initial.Count) 'Preview lists are incomplete.'
            foreach ($scene in $retained) {
                Assert-True (-not $removedIds.Contains($scene.Id)) 'A retained scene also appears in the deletion list.'
                Assert-True ($initial[$scene.Number - 1].Id -ceq $scene.Id) 'Preview numbering changed.'
            }
            if ($case.Deleted -eq 0) {
                Assert-True ($removed.Count -eq 2 -and $retained.Count -eq 1) 'Incorrect partial-selection preview.'
                Assert-True ($retained[0].Id -ceq 'amzn1.alexa.endpoint.duplicate-b') 'Same-name scene was incorrectly excluded.'
                Assert-True ($retained[0].Number -eq 2) 'Retained preview was renumbered.'
            }
            else {
                Assert-True ($retained.Count -eq 0) 'Select-all preview must explicitly contain no retained scenes.'
                Assert-True (($script:Flow.Mutations -join ',') -ceq ($removed.Id -join ',')) 'Deletion differed from its preview.'
            }
        }
    }
}

Write-Host "`nPASS: $script:Passed focused scenarios. No authenticated Amazon account or live mutations used."
