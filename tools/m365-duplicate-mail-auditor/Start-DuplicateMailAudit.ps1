<#
.SYNOPSIS
  Microsoft 365 Duplicate Mail Auditor - READ-ONLY audit of duplicate emails across inboxes.

.DESCRIPTION
  Signs in interactively (browser, MFA supported), scans only the Inbox folder of the mailboxes you
  select (metadata only, GET requests only), finds duplicates and writes a local CSV for manual review.
  It never changes, moves, deletes, flags or marks any email, and never touches mailbox settings.

.EXAMPLE
  .\Start-DuplicateMailAudit.ps1
  Interactive: asks which inboxes to scan and where to save the CSV.

.EXAMPLE
  .\Start-DuplicateMailAudit.ps1 -IncludeMyInbox -SharedMailbox support@contoso.com,sales@contoso.com -OutputFolder C:\Audits
#>
[CmdletBinding()]
param(
    [switch]$IncludeMyInbox,
    [string[]]$SharedMailbox,
    [string]$OutputFolder,
    [string]$ClientId,          # optional: your own Entra app registration (public client)
    [string]$TenantId,          # optional: restrict sign-in to one tenant
    [switch]$Yes,               # skip the "continue?" confirmation (still prints the inbox list)
    [switch]$KeepSignedIn       # by default the Graph session is closed when the audit ends
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'M365DuplicateMailAudit.psm1') -Force

try {
    if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
        throw "The 'Microsoft.Graph.Authentication' module is not installed.`nInstall it once with:  Install-Module Microsoft.Graph.Authentication -Scope CurrentUser"
    }
    Import-Module Microsoft.Graph.Authentication

    Write-Host ''
    Write-Host 'Microsoft 365 Duplicate Mail Auditor  (read-only)' -ForegroundColor Cyan
    Write-Host 'Only the Inbox folder is read, metadata only. Nothing in any mailbox is changed.' -ForegroundColor DarkGray
    Write-Host ''

    # ---- 1. Which inboxes? ------------------------------------------------------------------
    if (-not $IncludeMyInbox -and -not $SharedMailbox) {
        Write-Host 'Which inboxes do you want to scan?'
        Write-Host '  1) My own inbox'
        Write-Host '  2) Shared / delegated mailbox(es)'
        Write-Host '  3) Both'
        do { $choice = (Read-Host 'Enter 1, 2 or 3').Trim() } until ($choice -in '1', '2', '3')
        if ($choice -in '1', '3') { $IncludeMyInbox = $true }
        if ($choice -in '2', '3') {
            do {
                $typed = Read-Host 'Shared/delegated mailbox address(es), separated by commas'
                $SharedMailbox = @($typed)
                $ok = $true
                try { [void](Resolve-MailboxSelection -SharedMailbox $SharedMailbox); if ([string]::IsNullOrWhiteSpace($typed)) { $ok = $false } }
                catch { Write-Warning $_.Exception.Message; $ok = $false }
            } until ($ok)
        }
    }
    [void](Resolve-MailboxSelection -IncludeMyInbox:$IncludeMyInbox -SharedMailbox $SharedMailbox)  # validate early

    # ---- 2. Sign in (interactive; MFA handled by Microsoft's sign-in page) ---------------------
    $needShared = [bool]($SharedMailbox | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $scopes = New-Object 'System.Collections.Generic.List[string]'
    if ($IncludeMyInbox) { $scopes.Add('Mail.ReadBasic') }
    if ($needShared)     { $scopes.Add('Mail.ReadBasic.Shared') }

    $connect = @{ Scopes = $scopes.ToArray(); NoWelcome = $true; ContextScope = 'Process' }
    if ($ClientId) { $connect.ClientId = $ClientId }
    if ($TenantId) { $connect.TenantId = $TenantId }
    Write-Host ("Opening the Microsoft sign-in page (permissions: {0})..." -f ($scopes -join ', ')) -ForegroundColor Cyan
    Connect-MgGraph @connect | Out-Null

    $ctx = Get-MgContext
    $missing = @($scopes | Where-Object { $ctx.Scopes -notcontains $_ })
    if ($missing.Count -gt 0) {
        throw ("Sign-in succeeded but these permissions were not granted: {0}.`n" -f ($missing -join ', ') +
               "Run again and accept the consent prompt, or ask a Global Administrator / Application Administrator to grant consent (see README: 'Consent and access problems').")
    }
    Write-Host "Signed in as $($ctx.Account)" -ForegroundColor Green

    # ---- 3. Show the final selection ---------------------------------------------------------
    $sel = Resolve-MailboxSelection -IncludeMyInbox:$IncludeMyInbox -SharedMailbox $SharedMailbox -SignedInAccount $ctx.Account
    foreach ($n in $sel.Notes) { Write-Warning $n }
    if ($sel.Mailboxes.Count -eq 0) { throw 'No inboxes selected.' }
    Write-Host ''
    Write-Host 'Inboxes that will be scanned (Inbox folder only):' -ForegroundColor Cyan
    foreach ($m in $sel.Mailboxes) {
        $kind = if ($m.IsMe) { 'my inbox' } else { 'shared/delegated' }
        Write-Host ("  - {0}  ({1})" -f $m.Label, $kind)
    }
    if (-not $Yes) {
        $go = Read-Host 'Start the scan? (Y/n)'
        if ($go -and $go.Trim().ToLowerInvariant() -notin 'y', 'yes') { Write-Host 'Cancelled. Nothing was scanned.'; return }
    }

    # ---- 4. Where to save the CSV --------------------------------------------------------------
    if (-not $OutputFolder) {
        $default = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'M365DuplicateMailAudit'
        $typed = Read-Host "Folder for the CSV report [$default]"
        $OutputFolder = if ([string]::IsNullOrWhiteSpace($typed)) { $default } else { $typed.Trim('"') }
    }

    # ---- 5. Scan + match + write CSV -----------------------------------------------------------
    $progress = {
        param($Mailbox, $Pages, $Count, $State)
        if ($State -eq 'scanning') {
            Write-Progress -Activity 'Scanning inbox' -Status ("{0}: page {1}, {2} messages" -f $Mailbox, $Pages, $Count)
        } else {
            Write-Progress -Activity 'Scanning inbox' -Completed
            $colour = if ($State -eq 'Complete') { 'Green' } else { 'Yellow' }
            Write-Host ("  {0}: {1} - {2} messages over {3} page(s)" -f $Mailbox, $State, $Count, $Pages) -ForegroundColor $colour
        }
    }
    Write-Host ''
    $report = Invoke-MailAudit -Mailbox $sel.Mailboxes -OutputFolder $OutputFolder -OnProgress $progress

    Format-AuditSummary -Report $report | ForEach-Object {
        $colour = if ($_ -like 'Result*PARTIAL*') { 'Yellow' } elseif ($_ -like 'Result*COMPLETED*') { 'Green' } else { $null }
        if ($colour) { Write-Host $_ -ForegroundColor $colour } else { Write-Host $_ }
    }
    if ($report.Status -ne 'Completed') { $global:LASTEXITCODE = 2 } else { $global:LASTEXITCODE = 0 }
}
catch {
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    $global:LASTEXITCODE = 1
}
finally {
    if (-not $KeepSignedIn -and (Get-Command Disconnect-MgGraph -ErrorAction SilentlyContinue)) {
        try { [void](Disconnect-MgGraph) } catch { }
    }
}
