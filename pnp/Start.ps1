<#
.SYNOPSIS
  Copilot Readiness: sets this PC up to scan your tenant the first time, then scans.

.DESCRIPTION
  The first run (as a Global Administrator):
    1. asks for your tenant name, unless you pass -Tenant or it's already in settings.json,
    2. installs the PnP.PowerShell module if you don't have it,
    3. creates an app registration, "Copilot Readiness Scanner (PnP)", with a certificate
       kept in your Windows certificate store. A browser window asks you to sign in and
       then to accept the app's permissions,
    4. saves all of that to settings.json next to this script.

  Every run after that goes straight to the control window: choose how deep to scan and
  which sites, then start. The scan then runs in the background, in a hidden PowerShell
  window, and a progress window shows how far along it is. Closing the progress window
  doesn't stop the scan; run this again to see it. Each site is saved as soon as it's
  done, so if a scan stops, run this again and choose "Continue".

  "Sign out" in the control window (or -ChooseTenant, or -Tenant) switches to
  another tenant. Each tenant gets its own app the first time; settings.json remembers
  them all, so switching back needs no new setup.

  The Remediation tab fixes what a scan finds, starting with removing sharing links: choose
  which links, how old and on which sites, Preview to see what would go (nothing changes),
  then Remove to remove exactly those. It signs in as the same app.

  The app gets these application permissions. The scan only reads with them and never
  changes anything in SharePoint; only the Remediation tab's Remove button does.

    SharePoint  Sites.FullControl.All                 Reading who a site, library or file is shared with
                                                       needs it; Sites.Read.All cannot see permissions.
    Graph       Sites.Read.All                         List every site in the tenant.
    Graph       GroupMember.Read.All                   Owners, guests and visibility of Microsoft 365 groups.
    Graph       InformationProtectionPolicy.Read.All   Names of sensitivity labels.

  settings.json can be edited by hand: put an existing app's clientId and thumbprint under
  "app" to use it instead of creating one, and change the default level, sites, stale-site
  limit or results folder under "scan".

.EXAMPLE
  ./Start.ps1

.EXAMPLE
  ./Start.ps1 -Tenant contoso

.EXAMPLE
  ./Start.ps1 -Level Standard -NoWindow

.EXAMPLE
  ./Start.ps1 -Level Deep -Sites https://contoso.sharepoint.com/sites/finance, https://contoso.sharepoint.com/sites/hr

.EXAMPLE
  ./Start.ps1 -Resume
#>
param(
    # Your tenant, e.g. contoso or contoso.onmicrosoft.com. Needed the first time, or to switch tenants.
    [string] $Tenant,
    # Ask which tenant to scan, as on the first run.
    [switch] $ChooseTenant,
    # Create a new app registration even though settings.json already names one (for example on a new PC).
    [switch] $Setup,
    # Scan without the window, at this level. Defaults to the level in settings.json.
    [ValidateSet('Quick', 'Standard', 'Deep')] [string] $Level,
    # Only these site addresses. Defaults to the sites in settings.json, or every site.
    [string[]] $Sites,
    # A text file of site addresses, one per line.
    [string] $SitesFile,
    # SharePoint sites, OneDrive, or Both. Defaults to what settings.json says (SharePoint unless changed).
    [ValidateSet('SharePoint', 'OneDrive', 'Both')] [string] $Include,
    # How hard to work the tenant: Gentle, Normal or Fast. Defaults to the pace in settings.json (Normal unless changed).
    [ValidateSet('Gentle', 'Normal', 'Fast')] [string] $Pace,
    # Continue the last unfinished scan.
    [switch] $Resume,
    # Don't open the window.
    [switch] $NoWindow,
    [switch] $DeviceLogin,
    [string] $SettingsPath = (Join-Path $PSScriptRoot 'settings.json'),
    # Used by the window to run a scan folder in the background; not needed by hand.
    [string] $RunScan,
    # Used by the Remediation tab to run a fix's Preview or Remove step in the background; not needed by hand.
    [string] $RunFix,
    [ValidateSet('Preview', 'Remove')] [string] $FixStep = 'Preview',
    [ValidateSet('Gentle', 'Normal', 'Fast')] [string] $FixPace = 'Normal'
)

$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSVersion.Major -lt 7) {
    throw "This needs PowerShell 7.5 or later (you have $($PSVersionTable.PSVersion)). Install it from https://aka.ms/powershell, then double-click Start.cmd."
}

# PnP's "newer version available" notice means nothing to the person running a scan.
$env:PNPPOWERSHELL_UPDATECHECK = 'Off'
# PnP sends its makers usage statistics unless told not to. Nothing from a scan goes anywhere but Microsoft 365.
# Set before PnP loads, and passed on to the scan and the fixes, which run as their own processes.
$env:PNPPOWERSHELL_DISABLETELEMETRY = 'true'
$env:PNP_DISABLETELEMETRY = 'true'

Import-Module (Join-Path $PSScriptRoot 'CopilotReadiness\CopilotReadiness.psm1') -Force
# Before settings are read, which needs this version. The check above is for versions too old to load the module.
if ([version]"$($PSVersionTable.PSVersion.Major).$($PSVersionTable.PSVersion.Minor)" -lt (Get-CrPowerShellMinimum)) {
    throw "This needs PowerShell $(Get-CrPowerShellMinimum) or later (you have $($PSVersionTable.PSVersion)). Install it from https://aka.ms/powershell, then double-click Start.cmd."
}
# A newer version in a new folder: use the app and certificate this PC already has, not a new setup.
# Only for this copy's own settings: a run with a settings file of its own neither takes nor changes what's remembered.
$ownSettings = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SettingsPath) -eq [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'settings.json'))
$restoreProblem = $null
$restored = if ($ownSettings -and -not $RunScan -and -not $RunFix) { try { Restore-CrRememberedSetup -SettingsPath $SettingsPath } catch { $restoreProblem = $_.Exception.Message } }
$settings = Read-CrSettings $SettingsPath
$headless = $NoWindow -or $Level -or $Resume -or -not $IsWindows
# Results carried over from an older copy's folder that can't be found: it may be deleted, or only unplugged,
# so ask rather than guess, and don't quietly make the folder again.
$resultsGone = $null
$resultsNotSaved = $null
if (-not $RunScan -and -not $RunFix) {
    # A share that isn't answering can take a while to say so.
    $carried = Get-CrCarriedResults -Settings $settings
    if ($carried) { Write-Host "Looking for your results in $carried..." }
    while ($missing = Get-CrMissingResults -Settings $settings) {
        if ($headless) { throw "Your results folder, $missing, can't be found. If it's on a network or USB drive, connect it and start again. Otherwise change scan.resultsFolder in settings.json." }
        $answer = Show-CrMissingResults -Folder $missing
        if ($answer -eq 'Stop') { Write-Host 'Stopped before starting.'; return }
        if ($answer -eq 'New') {
            Set-CrOwnResults -Settings $settings
            $resultsGone = $missing
            try { Save-CrSettings $SettingsPath $settings } catch { $resultsNotSaved = $_.Exception.Message }
        }
    }
}
$resultsFolder = $settings.scan.resultsFolder
if (-not [IO.Path]::IsPathRooted($resultsFolder)) { $resultsFolder = Join-Path $PSScriptRoot $resultsFolder }
# Choosing a new results folder is remembered now, not later: setup or signing in may yet stop this run. Not with
# no app yet, though, which to the remembered setup means the app was removed; it's remembered once setup is done.
if ($resultsGone -and $ownSettings -and $settings.app.clientId) { try { Save-CrRememberedSetup -Settings $settings -ResultsFolder $resultsFolder -TakeOver } catch { } }

# ── A scan in the background: the progress window starts this in a hidden window ──

if ($RunScan) {
    $ProgressPreference = 'SilentlyContinue'
    try {
        # The scan's own tenant, which may not be the one settings.json is on now.
        $scope = Get-Content -LiteralPath (Join-Path $RunScan 'scope.json') -Raw | ConvertFrom-Json
        Set-CrTenant $settings $scope.tenant
        Import-Module PnP.PowerShell -MinimumVersion (Get-CrPnPRequired)
        Write-Host "$(Get-Date -Format s) Signing in to $($settings.sharePointUrl)"
        # Stop works while it waits on a new certificate, as it does once the scan is going.
        Set-CrStopFile (Join-Path $RunScan 'stop.request')
        try { Connect-CrTenant $settings }
        catch [System.OperationCanceledException] {
            Set-CrProgressState $RunScan Cancelled
            return
        }
        Write-Host "$(Get-Date -Format s) Scanning $RunScan"
        Invoke-CrScan -Folder $RunScan -Settings $settings
        Write-Host "$(Get-Date -Format s) Finished"
    }
    catch {
        Write-Host "$(Get-Date -Format s) $($_.Exception.Message)"
        # The scan reports its own problems; this covers ones before it starts, such as signing in.
        if ((Read-CrProgress $RunScan).state -eq 'Starting') { Set-CrProgressState $RunScan Failed $_.Exception.Message }
        throw
    }
    return
}

# ── A fix in the background: the Remediation tab starts this in a hidden window ──

if ($RunFix) {
    $ProgressPreference = 'SilentlyContinue'
    try {
        # This step's own 'Starting', with this process, so the window can tell it's alive; then the
        # 'launching' note the window left is no longer needed.
        Write-CrFixProgress -Folder $RunFix -Step $FixStep -State Starting
        Remove-Item -LiteralPath (Join-Path $RunFix 'launching') -Force -ErrorAction SilentlyContinue
        $fix = Get-Content -LiteralPath (Join-Path $RunFix 'fix.json') -Raw | ConvertFrom-Json
        Set-CrTenant $settings $fix.tenant
        Import-Module PnP.PowerShell -MinimumVersion (Get-CrPnPRequired)
        Write-Host "$(Get-Date -Format s) Signing in to $($settings.sharePointUrl)"
        Set-CrStopFile (Join-Path $RunFix 'stop.request')
        try { Connect-CrTenant $settings }
        catch [System.OperationCanceledException] {
            Write-CrFixProgress -Folder $RunFix -Step $FixStep -State Cancelled
            return
        }
        # The same limits as a scan at this pace: no more requests a minute than it allows, one site at a time.
        Set-CrThrottlePace -Throttle (Get-CrThrottle) -Pace (Get-CrPace $FixPace) -Paced -Sites 1
        Write-Host "$(Get-Date -Format s) $FixStep $RunFix at the $FixPace pace"
        Invoke-CrFix -Folder $RunFix -Step $FixStep
        Write-Host "$(Get-Date -Format s) Finished"
    }
    catch {
        Write-Host "$(Get-Date -Format s) $($_.Exception.Message)"
        # A Remove that stops records its own ending, with how many it removed; this covers the rest,
        # such as signing in, without writing over that record.
        $p = Read-CrProgress $RunFix
        if (-not $p -or $p.state -in 'Starting', 'Running') { Write-CrFixProgress -Folder $RunFix -Step $FixStep -State Failed -ErrorText $_.Exception.Message }
        throw
    }
    return
}

$startScript = $PSCommandPath
$launch = { param($folder) Start-CrBackgroundScan -Folder $folder -StartScript $startScript -SettingsPath $SettingsPath }.GetNewClosure()
$showProgress = {
    param($folder)
    $view = Show-CrProgressWindow -Folder $folder -Launch $launch
    Write-Host ''
    if ($view.Running) { Write-Host 'The scan keeps running in the background. Double-click Start.cmd again to see how it is going.' -ForegroundColor Cyan }
    else {
        Write-Host "$($view.Heading). $($view.Status)" -ForegroundColor $(if ($view.State -eq 'Completed') { 'Green' } else { 'Yellow' })
        if ($view.Report) { Write-Host "Report: $($view.Report)" }
    }
    if ($view.Back) { Write-Host 'Going back to the main window.' }
    $view
}.GetNewClosure()

# ── System check ────────────────────────────────────────────────────────────

$getChecks = { param($typedTenant) Get-CrSystemCheck -Settings $settings -ResultsFolder $resultsFolder -Tenant $(if ($typedTenant) { $typedTenant } else { $Tenant }) }.GetNewClosure()

# The check always runs. Its window only appears on a first run, when asked to choose a
# tenant, or when something needs fixing; otherwise warnings (such as a certificate
# expiring soon) are just printed.
$checks = & $getChecks $null
$askTenant = (-not $Tenant -and -not $settings.tenant) -or ($ChooseTenant -and -not $Tenant)
$blocked = @($checks | Where-Object State -In 'Problem', 'Fixable').Count

if (-not $headless -and ($askTenant -or $blocked)) {
    $ready = Show-CrCheckWindow -GetChecks $getChecks -AskTenant:$askTenant -Tenants (Get-CrTenantNames $settings)
    if ($ready.Action -ne 'Continue') { Write-Host 'Stopped before starting.'; return }
    if ($ready.Tenant) { $Tenant = $ready.Tenant }
}
elseif (-not $headless) {
    Write-CrSystemCheck @($checks | Where-Object State -EQ 'Warning')
}
else {
    Write-Host 'Checking this PC...'
    $fixes = @($checks | Where-Object State -EQ 'Fixable' | ForEach-Object Fix | Select-Object -Unique)
    if ($fixes.Count) {
        foreach ($f in $fixes) { Write-Host "  Fixing: $f..."; Invoke-CrSystemFix $f }
        $checks = & $getChecks $null
    }
    Write-CrSystemCheck $checks
    if (@($checks | Where-Object State -In 'Problem', 'Fixable').Count) { throw 'Fix the items marked FAIL above, then start again.' }
}

# ── What the script is doing, in a window ───────────────────────────────────
#
# Until the next window is ready (setting up, signing in, finding sites), a window shows
# everything printed here. It reads this run's transcript, kept in the logs folder. If
# anything goes wrong, the window says what and waits to be closed.

$script:activity = $null
if (-not $headless) {
    $logFolder = Join-Path $PSScriptRoot 'logs'
    New-Item -ItemType Directory -Path $logFolder -Force | Out-Null
    Get-ChildItem -LiteralPath $logFolder -Filter '*.log' | Where-Object LastWriteTime -LT (Get-Date).AddDays(-30) | Remove-Item -Force -ErrorAction SilentlyContinue
    $log = Join-Path $logFolder "start-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"
    $null = Start-Transcript -LiteralPath $log -Append
    $script:activity = Start-CrActivityWindow -LogPath $log -Title $(if ($Tenant) { "Getting $(ConvertTo-CrTenantName $Tenant) ready" } else { 'Getting things ready' })
}
$closeActivity = { Stop-CrActivityWindow $script:activity; $script:activity = $null }
trap {
    if ($script:activity) { Stop-CrActivityWindow $script:activity -Problem $_.Exception.Message; $script:activity = $null }
    break
}

if ($restoreProblem) { Write-Host "Couldn't use the setup this computer remembers from an earlier version ($restoreProblem), so this starts as a new setup." -ForegroundColor Yellow }
if ($restored -and $restored.Ready -and -not $Setup -and (-not $Tenant -or (ConvertTo-CrTenantName $Tenant) -eq $restored.Tenant)) { Write-Host "Using the app and certificate already set up on this computer for $($restored.Tenant), so there's nothing to set up again." -ForegroundColor Cyan }
if ($resultsNotSaved) { Write-Host "This choice couldn't be saved in settings.json ($resultsNotSaved), so it asks again next time. Close anything that has the file open, such as OneDrive syncing." -ForegroundColor Yellow }
if ($resultsGone) { Write-Host "New results go in $resultsFolder. Past scans in $resultsGone won't show." -ForegroundColor Yellow }
elseif ($restored) { Write-Host "Your results stay in $resultsFolder. Keep that folder." -ForegroundColor Cyan }

Import-Module PnP.PowerShell -MinimumVersion (Get-CrPnPRequired)

# ── Setup: the tenant ───────────────────────────────────────────────────────

if (-not $Tenant -and -not $settings.tenant) {
    $Tenant = Read-Host 'Your Microsoft 365 tenant name (for example contoso, or contoso.onmicrosoft.com)'
    if (-not $Tenant) { throw 'No tenant name given.' }
}
if ($Tenant) {
    Set-CrTenant $settings $Tenant
    Save-CrSettings $SettingsPath $settings
}

# A scan of this tenant already running in the background: show how it's going.
$running = Get-CrRunningScan $resultsFolder -Tenant $settings.tenant
if ($running) {
    if ($headless) { Write-Warning "A scan of $($settings.tenant) is already running in the background ($running)." }
    else {
        Write-Host "A scan of $($settings.tenant) is already running; showing how it is going."
        & $closeActivity
        $view = & $showProgress $running
        if (-not $view.Back) { return }
        # Main window was pressed: carry on to sign in and show it.
    }
}

# ── Setup: the app that signs in ────────────────────────────────────────────

$app = $settings.app
$newApp = $Setup -or -not $app.clientId -or -not $app.thumbprint
# What setup did, for the sign-in below: added a new certificate, used one again, or still needs the permissions accepted.
$addingComputer = $false
$reused = $null
$acceptAt = $null

if (-not $newApp -and -not (Test-Path -LiteralPath "Cert:\CurrentUser\My\$($app.thumbprint)")) {
    throw ("The certificate for '$($app.name)' isn't on this PC. Either copy it here (export it from the PC where setup ran, " +
        "with its private key, and import it into your personal certificates), or run ./Start.ps1 -Setup to add this PC to the app.")
}

if ($newApp) {
    Write-Host ''
    Write-Host "Setting up Copilot Readiness for $($settings.tenant) ($($settings.sharePointUrl))" -ForegroundColor Cyan
    Write-Host 'Setting up the app registration. A browser window will ask you to sign in as a Global Administrator. The first time in a tenant, it also asks you to accept the permissions.'
    $certFolder = Join-Path $PSScriptRoot 'certificate'
    New-Item -ItemType Directory -Path $certFolder -Force | Out-Null

    $register = @{
        ApplicationName                  = $app.name
        Tenant                           = $settings.tenant
        Store                            = 'CurrentUser'
        OutPath                          = $certFolder
        SharePointApplicationPermissions = 'Sites.FullControl.All'
        GraphApplicationPermissions      = 'Sites.Read.All', 'GroupMember.Read.All', 'InformationProtectionPolicy.Read.All'
    }
    # How it signs you in has changed between PnP versions; use whichever this one offers.
    $accepts = (Get-Command Register-PnPEntraIDApp).Parameters
    if ($DeviceLogin -and $accepts.ContainsKey('DeviceLogin')) { $register.DeviceLogin = $true }
    elseif ($accepts.ContainsKey('Interactive')) { $register.Interactive = $true }

    $certificatesBefore = @(Get-CrAppCertificates $app.name | ForEach-Object Thumbprint)
    $keep = $null
    # Running setup again on a PC gives it a new certificate, so the old one is finished with.
    $previous = if ($app.thumbprint -and (Test-Path -LiteralPath "Cert:\CurrentUser\My\$($app.thumbprint)")) { "$($app.thumbprint)" }
    $joined = $null
    $graph = $null
    $certificate = $null
    try {
        $alreadyThere = $false
        $created = $null
        try { $created = Register-PnPEntraIDApp @register }
        catch {
            if ($_.Exception.Message -notmatch 'already exists') { throw }
            $alreadyThere = $true
        }

        if ($alreadyThere) {
            # Set up before: this PC joins that app, with a certificate it already has on the app if it can,
            # or the one PnP has just made here. An unused new one goes when setup tidies up.
            Write-Host "Copilot Readiness is already registered in this tenant. Checking this computer's certificate for it." -ForegroundColor Cyan
            Write-Host 'A browser window will ask you to sign in as a Global Administrator once more.'
            $certificate = @(Get-CrAppCertificates $app.name | Where-Object { $certificatesBefore -notcontains $_.Thumbprint } | Sort-Object NotBefore -Descending) | Select-Object -First 1
            $graph = New-CrAdminGraph -Settings $settings -DeviceLogin:$DeviceLogin
            # Running setup again on purpose ($previous) still gives this PC a new certificate.
            if (-not $previous) {
                $reused = Get-CrReusableCertificate -Graph $graph -AppName $app.name -Certificates @(Get-CrAppCertificates $app.name | Where-Object { $certificatesBefore -contains $_.Thumbprint })
            }
            if ($reused) { $certificate = $reused }
            if (-not $certificate) { throw "The certificate for this PC wasn't made, so it can't be added to '$($app.name)'. Start again." }
            $joined = Add-CrCertificateToApp -Graph $graph -AppName $app.name -Certificate $certificate -Replace $previous -KeepOnFailure:([bool]$reused)
            Write-Host "$(if ($reused) { 'Using the certificate this computer already has.' } else { 'Certificate added.' }) This computer now uses the app with ID $($joined.AppId)."
            if (-not $reused) { $addingComputer = $true }
            $app.clientId = $joined.AppId
            $app.thumbprint = $certificate.Thumbprint
            if ($joined.Accepted -eq $false) {
                # The first setup stopped before its permissions were accepted.
                $acceptAt = "https://login.microsoftonline.com/$($settings.tenant)/adminconsent?client_id=$($joined.AppId)"
                Write-Host "The app's permissions haven't been accepted yet. A browser window asks a Global Administrator to accept them. If you don't see it, open: $acceptAt"
                Start-Process $acceptAt
            }
        }
        else {
            # The output's property names differ a little between PnP versions.
            $props = $created.PSObject.Properties
            $app.clientId = "$(($props | Where-Object Name -Match 'ClientId|AppId' | Select-Object -First 1).Value)"
            $app.thumbprint = "$(($props | Where-Object Name -Match 'Thumbprint' | Select-Object -First 1).Value)"
            if (-not $app.clientId -or -not $app.thumbprint) { throw "The app was created but its id or certificate thumbprint couldn't be read from: $($created | Out-String)" }
        }
        $keep = $app.thumbprint
        # A certificate used again isn't new, so signing in with it isn't given the time a new one gets,
        # unless the app's permissions have only just been accepted.
        if (-not $reused -or $acceptAt) { $app.createdAt = [DateTimeOffset]::UtcNow.ToString('o') }
        Save-CrSettings $SettingsPath $settings
        if ($previous -and $joined -and $previous -ne $keep) { Remove-Item -LiteralPath "Cert:\CurrentUser\My\$previous" -DeleteKey -Force -ErrorAction SilentlyContinue }
    }
    catch {
        # This PC's copy of the certificate is about to go, so don't leave its entry on the app.
        $wasKept = $keep
        $keep = $null
        if ($joined -and $graph -and $certificate -and -not $reused) {
            try { Remove-CrCertificateFromApp -Graph $graph -ObjectId $joined.ObjectId -Thumbprint $certificate.Thumbprint } catch { }
        }
        if ($wasKept) { $app.thumbprint = $previous }
        throw
    }
    finally {
        # The certificate's private key now lives in your certificate store; don't leave a copy lying around.
        Remove-CrSetupLeftovers -CertificateFolder $certFolder -AppName $app.name -CertificatesBefore $certificatesBefore -Keep $keep
    }
}

# So a newer version, unzipped to a new folder, can carry on from here. Failing to save this stops nothing.
try { if ($ownSettings) { Save-CrRememberedSetup -Settings $settings -ResultsFolder $resultsFolder -TakeOver:([bool]$resultsGone) } }
catch { Write-Host "Couldn't remember this setup for the next version: $($_.Exception.Message)" }

# ── Sign in. A new app's permissions can take a few minutes to reach SharePoint. ──

# A young app (made in the last two hours) keeps trying for up to 20 minutes; Microsoft
# can take that long to switch its permissions on everywhere.
Write-Host "Signing in to $($settings.sharePointUrl)..."
$created = [DateTimeOffset]::MinValue
$young = $newApp -or ([DateTimeOffset]::TryParse("$($app.createdAt)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$created) -and
    $created -gt [DateTimeOffset]::UtcNow.AddHours(-2))
# A certificate Microsoft already accepts has nothing to wait for, unless the app's permissions have only just been accepted.
$reusing = [bool]$reused -and -not $acceptAt
# Microsoft's servers don't all accept something new at the same moment, so one good sign-in
# doesn't mean it's ready. After a new setup, several in a row have to work.
$needed = if ($newApp -and -not $reusing) { 3 } else { 1 }
$good = 0
$waitSince = $null
$told = $false
$patience = if ($reusing) { 3 } elseif ($young) { 20 } else { 0 }
$giveUpAt = [DateTime]::UtcNow.AddMinutes($patience)
# This screen does its own waiting and counting down. Each pass below is one quick try.
Set-CrCertificateWait $false
while ($true) {
    try {
        Connect-CrTenant $settings
        $null = Invoke-CrGraph 'sites/getAllSites?$select=id&$top=1'
        $null = Invoke-CrGet "$($settings.sharePointUrl)/_api/web/RoleAssignments?`$top=1"
        $good++
        if ($good -ge $needed) { break }
        $pause = 10
    }
    catch {
        $good = 0
        $pause = 30
        if ([DateTime]::UtcNow -ge $giveUpAt) {
            if ($young) {
                throw ("The app is set up and saved, but after $patience minutes Microsoft still won't let it read your sites. Check the permissions were accepted " +
                    "(Entra admin center > App registrations > '$($app.name)' > API permissions: each should say 'Granted'), then start again. " +
                    "The last error was: $($_.Exception.Message)")
            }
            throw
        }
        Write-Verbose $_.Exception.Message
    }
    # Normal for a new app or certificate: say so in plain words. The technical error stays in the log.
    if (-not $waitSince) { $waitSince = [DateTime]::UtcNow }
    $mustAccept = $acceptAt -and -not $good
    $headline = if ($mustAccept) { 'Please press Accept in your browser.' }
    elseif ($reusing) { "Checking this computer's certificate." }
    elseif ($addingComputer) { if ($good) { 'Almost done. Checking the new certificate works.' } else { "Adding this computer's new certificate." } }
    elseif ($good) { "Almost done. Microsoft is finishing switching on the app's permissions." }
    else { "Nothing is wrong. Microsoft is switching on the app's permissions." }
    $why = if ($mustAccept) { "A Global Administrator needs to accept this app's permissions. If you don't see the page, check your other browser windows; its address is in the box below. This keeps checking by itself, for up to 20 minutes." }
    elseif ($reusing) { "Copilot Readiness is already registered in this tenant, and this computer already has its certificate. This usually only takes a moment. You don't need to do anything, and this keeps trying by itself." }
    elseif ($addingComputer) { "Copilot Readiness is already registered in this tenant, but this computer didn't have a certificate for it, so one was created. Microsoft takes a few minutes to start accepting it, and sometimes up to 20. You don't need to do anything." }
    else { "This is normal. It usually takes a few minutes and can take up to 20. You don't need to do anything, and this keeps trying by itself." }
    if ($script:activity) {
        if (-not $told) { Write-Host 'Waiting for Microsoft.'; $told = $true }
        Set-CrActivityWait $script:activity -Title $headline -Why $why -Since $waitSince -Until ([DateTime]::UtcNow.AddSeconds($pause))
    }
    else {
        Write-Host ("  {0:h:mm:ss tt}  $headline This is normal, and can take up to 20 minutes. Trying again in $pause seconds." -f (Get-Date))
    }
    Start-Sleep -Seconds $pause
}
Set-CrCertificateWait $true
Set-CrActivityWait $script:activity
if ($newApp) { Write-Host 'Setup done. This PC is ready to scan.' -ForegroundColor Green }

# ── Scan ────────────────────────────────────────────────────────────────────

$choice = $null
if ($Resume) {
    $unfinished = Get-CrUnfinishedScan $resultsFolder -Tenant $settings.tenant
    $otherRules = @(Get-CrPastScans $resultsFolder -Tenant $settings.tenant | Where-Object State -In 'OlderRules', 'NewerRules')
    if (-not $unfinished) {
        # One that can't be continued here says why, not that there's none.
        if ($otherRules) { throw $otherRules[0].RulesNote }
        throw "There is no unfinished scan of $($settings.tenant) in $resultsFolder to continue."
    }
    # A later one that can't be continued is skipped, so say which this is.
    $skipped = @($otherRules | Where-Object Folder -GT $unfinished.Folder) | Select-Object -First 1
    if ($skipped) { Write-Warning "Continuing the scan $(Split-Path $unfinished.Folder -Leaf), not a later one, $(Split-Path $skipped.Folder -Leaf): $($skipped.RulesNote)" }
    $folder = $unfinished.Folder
}
else {
    Write-Host 'Finding your sites...'
    $include = if ($Include) { $Include } else { $settings.scan.include }
    $all = @(Get-CrSites -Include $(if ($headless) { $include } else { 'Both' }))
    $spFound = @($all | Where-Object kind -NE 'OneDrive').Count
    $odFound = @($all | Where-Object kind -EQ 'OneDrive').Count
    Write-Host ("Found {0:N0} SharePoint {1} and {2:N0} {3}." -f $spFound, $(if ($spFound -eq 1) { 'site' } else { 'sites' }), $odFound, $(if ($odFound -eq 1) { 'OneDrive' } else { 'OneDrives' }))

    $wanted = @($Sites) + @(if ($SitesFile) { Get-Content -LiteralPath $SitesFile })
    $wanted = @($wanted | Where-Object { "$_".Trim() } | ForEach-Object { "$_".Trim().TrimEnd('/') })
    if (-not $wanted.Count) { $wanted = @($settings.scan.sites | ForEach-Object { "$_".Trim().TrimEnd('/') }) }

    if ($headless) {
        $chosen = $all
        if ($wanted.Count) {
            $chosen = @($all | Where-Object { $wanted -contains $_.url })
            foreach ($w in $wanted | Where-Object { $all.url -notcontains $_ }) { Write-Warning "Not found among your sites, skipped: $w" }
        }
        $choice = [pscustomobject]@{ Action = 'New'; Level = $(if ($Level) { $Level } else { $settings.scan.level }); Include = $include; Sites = $chosen; Pace = $(if ($Pace) { $Pace } else { $settings.scan.pace }) }
    }
    else {
        # The Tenant tab's settings; if they can't be read the tab says why and the scan goes ahead.
        # Read from the tenant the first time, then kept; the Tenant tab's Refresh button reads them again.
        if (-not (Test-Path -LiteralPath (Get-CrTenantSettingsPath $resultsFolder $settings.tenant))) { Write-Host 'Reading the tenant''s sharing settings...' }
        $tenantRead = Get-CrSavedTenantSettings -Settings $settings -ResultsRoot $resultsFolder
        # Which sites belong to a Team or a channel, for the Remediation tab's filters; kept for a week, and
        # read again with the Tenant tab's Refresh. Without it they show as SharePoint sites.
        $teamsKnown = try { Add-CrTeamsKinds $all (Get-CrTeamsMarks -Settings $settings -ResultsRoot $resultsFolder); $true }
        catch { Write-Host "Couldn't tell which sites belong to Teams: $($_.Exception.Message)"; $false }
        & $closeActivity
    }
}

# With the window this is a loop: the progress window's Main window button comes back to the main
# window, with the past scans read again. Without the window the scan runs once.
$startTab = $null
$startGroup = $null
:window while ($true) {
    if (-not $headless) {
        # A scan running in the background is listed under Past scans, where it can be watched; only a stopped one is offered to continue.
        $unfinished = Get-CrUnfinishedScan $resultsFolder -Tenant $settings.tenant
        if ($unfinished -and (Test-CrScanRunning $unfinished.Folder)) { $unfinished = $null }
        $remediation = @{
            ResultsRoot = $resultsFolder
            Tenant      = $settings.tenant
            TeamsKnown  = [bool]$teamsKnown
            DefaultPace = $(if ($Pace) { $Pace } else { $settings.scan.pace })
            Start       = { param($folder, $step, $pace) Start-CrBackgroundFix -Folder $folder -Step $step -StartScript $startScript -SettingsPath $SettingsPath -Pace $pace }.GetNewClosure()
        }
        $choice = Show-CrControlWindow -Sites $all -TenantName $settings.tenant -SharePointUrl $settings.sharePointUrl -Unfinished $unfinished `
            -PastScans @(Get-CrPastScans $resultsFolder -Tenant $settings.tenant) -DefaultLevel $settings.scan.level -DefaultInclude $include -DefaultSites $wanted -DefaultPace $(if ($Pace) { $Pace } else { $settings.scan.pace }) -About (Get-CrAbout $settings $resultsFolder) -TenantSettings $tenantRead.View `
            -TenantSettingsRead $tenantRead -Remediation $remediation -StartTab $startTab -StartGroup $startGroup
        $startTab = $null
        $startGroup = $null
    }

    switch ($choice.Action) {
        'Cancel' { Write-Host 'No scan started.'; return }
        'RefreshTenant' {
            Write-Host 'Reading the tenant''s sharing settings again...'
            $tenantRead = Get-CrSavedTenantSettings -Settings $settings -ResultsRoot $resultsFolder -Refresh
            $teamsKnown = try { Add-CrTeamsKinds $all (Get-CrTeamsMarks -Settings $settings -ResultsRoot $resultsFolder -Refresh); $true }
            catch { Write-Host "Couldn't tell which sites belong to Teams: $($_.Exception.Message)"; $false }
            $startTab = 'Tenant'
            $startGroup = $choice.Group
            continue window
        }
        'Uninstall' {
            # Confirmed in the window already. An admin signs in; if that's cancelled or fails, nothing has changed.
            # Once the app is gone from the tenant, the messages say so, whatever happens on this computer after.
            Add-Type -AssemblyName System.Windows.Forms
            $tenantName = $settings.tenant
            # Not while something is working in the background: it would be cut off halfway, a Remove included.
            $busy = @(
                $(if (Get-CrRunningScan $resultsFolder -Tenant $tenantName) { 'a scan' })
                $(if ((Get-CrLatestFix -ResultsRoot $resultsFolder -Tenant $tenantName).Running) { 'a preview or removal of sharing links' })
            ) | Where-Object { $_ }
            if ($busy) {
                [void][System.Windows.Forms.MessageBox]::Show("Copilot Readiness is still running $($busy -join ' and ') in the background. Let it finish, or stop it, then remove Copilot Readiness. Nothing has been changed.", 'Copilot Readiness', 'OK', 'Information')
                $startTab = 'Settings'
                continue window
            }
            $thumbprint = "$($settings.app.thumbprint)"
            $removal = $null
            try {
                Write-Host "Removing Copilot Readiness from $tenantName. A browser window asks a Global Administrator to sign in."
                $removal = Uninstall-CrApp -Settings $settings -DeviceLogin:$DeviceLogin
                $left = @()
                if ($removal.CertificateProblem) { $left += "This computer's certificate for it couldn't be deleted ($($removal.CertificateProblem)). Delete it by hand: certificate thumbprint $thumbprint in your personal certificates (certmgr.msc)." }
                try { Save-CrSettings $SettingsPath $settings }
                catch { $left += "settings.json couldn't be saved ($($_.Exception.Message)), so it still names the deleted app. Close anything that has it open, such as OneDrive syncing, then run setup again; or clear the app's clientId and thumbprint in settings.json by hand." }
                try { if ($ownSettings) { Save-CrRememberedSetup -Settings $settings -ResultsFolder $resultsFolder } }
                catch { $left += "The setup this computer remembers for newer versions couldn't be updated ($($_.Exception.Message)), so a newer version may still list $tenantName. Delete $(Get-CrRememberedSetupPath) by hand." }
                try { Disconnect-PnPOnline } catch { }
                $done = if ($removal.Deleted) { "Copilot Readiness has been removed from $tenantName." } else { "The app was already gone from $tenantName." }
                $done += if ($left.Count) { "`n`nBut this computer couldn't finish tidying up:`n  - $($left -join "`n  - ")" } else { " This computer's certificate for it is deleted." }
                Write-Host $done -ForegroundColor $(if ($left.Count) { 'Yellow' } else { 'Green' })
                [void][System.Windows.Forms.MessageBox]::Show("$done`n`nAn admin can bring the app back from Entra admin center > App registrations > Deleted applications within 30 days. To use Copilot Readiness again, run it and set it up.", 'Copilot Readiness removed', 'OK', $(if ($left.Count) { 'Warning' } else { 'Information' }))
            }
            catch {
                # Only reached when the tenant step itself failed (signing in, or deleting the app), so nothing has changed.
                Write-Host "Couldn't remove it: $($_.Exception.Message)" -ForegroundColor Red
                [void][System.Windows.Forms.MessageBox]::Show("Couldn't remove Copilot Readiness from $($tenantName). Nothing was changed, in the tenant or on this computer.`n`n$($_.Exception.Message)", 'Copilot Readiness', 'OK', 'Warning')
            }
            return
        }
        'SwitchTenant' {
            # Start again, asking which tenant; this tenant's app stays saved for switching back.
            try { Disconnect-PnPOnline } catch { }
            & $PSCommandPath -ChooseTenant -SettingsPath $SettingsPath -DeviceLogin:$DeviceLogin
            return
        }
        'Resume' { $folder = if ($choice.Folder) { $choice.Folder } else { $unfinished.Folder } }
        'New' {
            if (-not @($choice.Sites).Count) { throw 'No sites chosen.' }
            $folder = New-CrScan -ResultsRoot $resultsFolder -Level $choice.Level -Sites $choice.Sites -Tenant $settings.tenant -StaleDays $settings.scan.staleDays -Pace (Get-CrPace $choice.Pace).Id
        }
    }

    $scope = Get-Content -LiteralPath (Join-Path $folder 'scope.json') -Raw | ConvertFrom-Json
    Write-Host ''
    $odScope = @($scope.sites | Where-Object kind -EQ 'OneDrive').Count
    $spScope = @($scope.sites).Count - $odScope
    Write-Host ("Scanning {0}. Results: $folder" -f ((@($(if ($spScope) { "$spScope SharePoint $(if ($spScope -eq 1) { 'site' } else { 'sites' }) ($($scope.level))" }), $(if ($odScope) { "$odScope $(if ($odScope -eq 1) { 'OneDrive' } else { 'OneDrives' })" })) | Where-Object { $_ }) -join ' and ')) -ForegroundColor Cyan

    # With the window, the scan runs in the background and the progress window follows it.
    if (-not $headless) {
        if (Test-CrScanRunning $folder) { Write-Host 'This scan is already running in the background; the progress window shows how far along it is.' }
        else {
            $null = & $launch $folder
            Write-Host 'The scan is running in the background; the progress window shows how far along it is.'
        }
        $view = & $showProgress $folder
        if (-not $view.Back) { return }
        continue
    }

    Write-Host 'Press Ctrl+C to stop; run this script again to continue from where it stopped.'
    Write-Host ''

    Invoke-CrScan -Folder $folder -Settings $settings

    $scan = Get-Content -LiteralPath (Join-Path $folder 'scan.json') -Raw | ConvertFrom-Json
    Write-Host ''
    Write-Host "Finished. $(if ($null -ne $scan.score) { "Score $($scan.score) out of 100, " })$($scan.findingsTotal) findings across $($scan.sitesDone) sites and OneDrives." -ForegroundColor Green
    $report = Join-Path $folder 'report.html'
    Write-Host "Report: $report"
    return
}
