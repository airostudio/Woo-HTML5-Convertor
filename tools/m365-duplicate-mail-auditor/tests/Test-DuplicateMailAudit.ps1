<#
  Offline test-suite (no Microsoft 365 sign-in, no network). Graph is replaced by a mock GET transport.
  Run:  pwsh -File .\tests\Test-DuplicateMailAudit.ps1      (or powershell.exe -File ...)
  Exit code 0 = all passed.
#>
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'M365DuplicateMailAudit.psm1') -Force

# ---------------------------------------------------------------- tiny test framework
$script:Pass = 0; $script:Fail = 0
function Assert-Equal($Actual, $Expected, [string]$Name) {
    if ($Actual -ceq $Expected) { $script:Pass++; Write-Host "  PASS  $Name" -ForegroundColor Green }
    else { $script:Fail++; Write-Host "  FAIL  $Name`n        expected: [$Expected]`n        actual:   [$Actual]" -ForegroundColor Red }
}
function Assert-True($Cond, [string]$Name) { Assert-Equal ([bool]$Cond) $true $Name }
function Section([string]$Title) { Write-Host "`n$Title" -ForegroundColor Cyan }

# ---------------------------------------------------------------- mock Graph
class FakeHttpEx : System.Exception {
    [object]$Response
    FakeHttpEx([string]$msg, [int]$status, [double]$retryAfter) : base($msg) {
        $h = $null
        if ($retryAfter -gt 0) { $h = [pscustomobject]@{ RetryAfter = [pscustomobject]@{ Delta = [timespan]::FromSeconds($retryAfter); Date = $null } } }
        $this.Response = [pscustomobject]@{ StatusCode = $status; Headers = $h }
    }
}

$script:Routes = @{}      # uri -> list of behaviours (hashtable page, or exception); last one repeats
$script:Cursor = @{}
$script:Calls  = New-Object System.Collections.Generic.List[string]
$script:Sleeps = New-Object System.Collections.Generic.List[double]

function Reset-Mock {
    $script:Routes = @{}; $script:Cursor = @{}; $script:Calls.Clear(); $script:Sleeps.Clear()
    $get = {
        param([string]$Uri)
        $script:Calls.Add($Uri)
        if (-not $script:Routes.ContainsKey($Uri)) { throw [FakeHttpEx]::new('Response status code does not indicate success: 404 (Not Found).', 404, 0) }
        $list = $script:Routes[$Uri]
        $i = 0; if ($script:Cursor.ContainsKey($Uri)) { $i = $script:Cursor[$Uri] }
        $item = $list[[math]::Min($i, $list.Count - 1)]
        $script:Cursor[$Uri] = $i + 1
        if ($item -is [System.Exception]) { throw $item }
        return $item
    }
    $sleep = { param([double]$Seconds) $script:Sleeps.Add($Seconds) }
    Set-AuditTransport -Get $get -Sleep $sleep -MaxAttempts 4
}
function Mbx([string]$Address, [bool]$Me = $false) { [pscustomobject]@{ Label = $Address; Address = $Address; IsMe = $Me } }
function Route([object]$Mailbox, [object[]]$Pages) {
    # Pages: array of arrays of messages. Builds nextLinks between them. Returns first-page URI.
    $first = Get-InboxFirstPageUri -Mailbox $Mailbox
    for ($i = 0; $i -lt $Pages.Count; $i++) {
        $uri = if ($i -eq 0) { $first } else { $first + '&$skiptoken=P' + ($i + 1) }
        $page = @{ value = @($Pages[$i]) }
        if ($i -lt $Pages.Count - 1) { $page['@odata.nextLink'] = $first + '&$skiptoken=P' + ($i + 2) }
        $script:Routes[$uri] = @($page)
    }
    return $first
}
function Msg([string]$Id, [string]$Mid, [string]$From, [string]$Subject, [string]$Sent, [string]$Received = '2025-02-01T00:00:00Z') {
    $m = @{ id = $Id; subject = $Subject; receivedDateTime = $Received; webLink = "https://outlook.office.com/owa/?ItemID=$Id" }
    if ($Mid)  { $m['internetMessageId'] = $Mid }
    if ($From) { $m['from'] = @{ emailAddress = @{ name = 'N'; address = $From } } }
    if ($Sent) { $m['sentDateTime'] = $Sent }
    return $m
}
function New-TempDir { $d = Join-Path ([IO.Path]::GetTempPath()) ('m365audit-' + [guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory $d); return $d }
function Read-Rows($Path) { @(Import-Csv -LiteralPath $Path -Encoding UTF8) }
$expectedHeaders = 'Mailbox,Match group,Match label,Reason,Possible match group,Possible match reason,Sender,Subject,Sent date (UTC),Received date (UTC),Internet Message-ID,Outlook link,Cross-mailbox match'

# ================================================================================ 1
Section '1. Multiple inboxes, multiple pages, same-ID groups (within and across inboxes)'
Reset-Mock
$me = Mbx 'me@contoso.com' $true; $sup = Mbx 'support@contoso.com'
[void](Route $me  @(@((Msg 'a1' '<id1@x>' 'bob@x.com' 'Hello' '2025-01-01T10:00:00Z'), (Msg 'a2' '<id1@x>' 'bob@x.com' 'Hello' '2025-01-01T10:00:00Z')),
                    @((Msg 'a3' '<solo@x>' 'z@x.com' 'Unique' '2025-01-02T10:00:00Z'))))
[void](Route $sup @(,@((Msg 'b1' '<id1@x>' 'bob@x.com' 'Hello' '2025-01-01T10:00:00Z'), (Msg 'b2' '<other@x>' 'q@x.com' 'Other' '2025-01-03T10:00:00Z'))))
$out = New-TempDir
$r = Invoke-MailAudit -Mailbox @($me, $sup) -OutputFolder $out -RunTime ([datetime]'2025-03-04T05:06:07')
Assert-Equal $r.Status 'Completed' 'run completes'
Assert-Equal $r.TotalScanned 5 'all pages of all inboxes scanned (3 + 2)'
Assert-Equal $r.SameIdGroups 1 'one same-ID group'
Assert-Equal $r.UniqueCopiesInCsv 3 'three copies listed'
Assert-Equal ($r.PerInbox | Where-Object Mailbox -eq 'me@contoso.com').Scanned 3 'per-inbox count: me'
Assert-Equal ($r.PerInbox | Where-Object Mailbox -eq 'support@contoso.com').Scanned 2 'per-inbox count: support'
$rows = Read-Rows $r.CsvPath
Assert-Equal $rows.Count 3 'CSV has 3 rows'
Assert-Equal @($rows | ForEach-Object 'Cross-mailbox match' | Sort-Object -Unique)[0] 'Yes' 'group labelled cross-mailbox'
Assert-Equal (@($rows | Where-Object Mailbox -eq 'me@contoso.com').Count) 2 'shows which mailbox holds each copy (2 in me)'
Assert-Equal (@($rows | Where-Object Mailbox -eq 'support@contoso.com').Count) 1 'shows which mailbox holds each copy (1 in support)'
Assert-True ($r.CsvPath -match 'M365-DuplicateMailAudit_20250304-050607\.csv$') 'timestamped file name'
Assert-True ($script:Calls -contains ((Get-InboxFirstPageUri $me) + '&$skiptoken=P2')) 'followed the @odata.nextLink'
Assert-True ((Get-InboxFirstPageUri $me) -like 'https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages?*') 'own inbox uses /me .../inbox'
Assert-True ((Get-InboxFirstPageUri $sup) -like 'https://graph.microsoft.com/v1.0/users/support@contoso.com/mailFolders/inbox/messages?*') 'shared inbox uses /users/{addr} .../inbox'

# Same-ID within one inbox only -> not cross-mailbox
Reset-Mock
[void](Route $me @(,@((Msg 'a1' '<d@x>' 'a@x.com' 'S' '2025-01-01T00:00:00Z'), (Msg 'a2' '<d@x>' 'a@x.com' 'S' '2025-01-01T00:00:00Z'))))
$r = Invoke-MailAudit -Mailbox @($me) -OutputFolder $out
Assert-Equal (Read-Rows $r.CsvPath)[0].'Cross-mailbox match' 'No' 'within-inbox group labelled not cross-mailbox'

# ================================================================================ 2
Section '2. Received date is ignored; possible duplicates (missing / differing IDs)'
Reset-Mock
[void](Route $me @(,@(
    (Msg 'p1' '<same@x>' 'a@x.com' 'Report' '2025-01-01T08:00:00Z' '2025-01-01T08:00:05Z'),
    (Msg 'p2' '<same@x>' 'b@x.com' 'Other'  '2025-05-05T08:00:00Z' '2026-09-09T09:09:09Z'),     # same ID, very different received dates
    (Msg 'q1' ''         'Al@X.com' 'Invoice' '2025-02-02T09:00:00Z' '2025-02-02T09:00:10Z'),   # missing ID
    (Msg 'q2' '<q2@x>'   'al@x.COM' 'Invoice' '2025-02-02T11:00:00+02:00' '2030-01-01T00:00:00Z'), # case-insens sender; same instant via +02:00; differing/missing IDs
    (Msg 'r1' '<r1@x>'   'c@x.com' 'Quote' '2025-03-03T09:00:00Z'),
    (Msg 'r2' '<r2@x>'   'c@x.com' 'Quote' '2025-03-03T09:00:00Z'),                              # differing IDs
    (Msg 'n1' ''         'd@x.com' 'Case'  '2025-04-04T09:00:00Z'),
    (Msg 'n2' ''         'd@x.com' 'case'  '2025-04-04T09:00:00Z'),                              # subject differs by case -> no match
    (Msg 'n3' ''         'e@x.com' 'NoSent' ''),
    (Msg 'n4' ''         'e@x.com' 'NoSent' ''),                                                   # missing sent time -> skip even if received equal
    (Msg 'n5' ''         ''        'NoFrom' '2025-06-06T06:06:06Z'),
    (Msg 'n6' ''         ''        'NoFrom' '2025-06-06T06:06:06Z'),                               # missing sender -> skip
    (Msg 'n7' ''         'f@x.com' ''        '2025-07-07T07:07:07Z'),
    (Msg 'n8' ''         'f@x.com' ''        '2025-07-07T07:07:07Z'),                              # missing subject -> skip
    (Msg 'n9' '<same9@x>' 'g@x.com' 'Same' '2025-08-08T08:08:08Z'),
    (Msg 'n10' '<same9@x>' 'g@x.com' 'Same' '2025-08-08T08:08:08Z')                              # same ID + same triple -> Rule 1 only, not "possible"
)))
$r = Invoke-MailAudit -Mailbox @($me) -OutputFolder $out
Assert-Equal $r.SameIdGroups 2 'same-ID groups: <same@x> (diff received/sender) and <same9@x>'
Assert-Equal $r.PossibleGroups 2 'possible groups: Invoice (missing id) and Quote (differing ids)'
Assert-Equal $r.MissingMessageId 9 'messages missing a Message-ID counted'
$rows = Read-Rows $r.CsvPath
$inv = @($rows | Where-Object Subject -eq 'Invoice')
Assert-Equal $inv.Count 2 'Invoice pair listed (sender compared case-insensitively, +02:00 = same UTC instant)'
Assert-Equal $inv[0].'Match label' 'Possible duplicate' 'Invoice labelled possible'
Assert-True ($inv[0].'Possible match reason' -like '*Message-ID missing on 1 of 2*') 'possible reason explains missing ID'
$quote = @($rows | Where-Object Subject -eq 'Quote')
Assert-True ($quote[0].'Possible match reason' -like '*Message-IDs differ*') 'possible reason explains differing IDs'
Assert-Equal @($rows | Where-Object Subject -in 'Case', 'case', 'NoSent', 'NoFrom').Count 0 'case-different subject / missing sent / missing sender are not matched'
Assert-Equal @($rows | Where-Object { $_.Subject -eq 'Same' -and $_.'Possible match group' -ne '' }).Count 0 'copies sharing one ID are not also flagged possible'
$rep = @($rows | Where-Object 'Internet Message-ID' -eq '<same@x>')
Assert-Equal $rep.Count 2 'same-ID group ignores received date'
Assert-True ($rep[0].'Received date (UTC)' -ne $rep[1].'Received date (UTC)') 'received dates kept in CSV and differ'

# ================================================================================ 3
Section '3. Overlapping groups: one row, both findings'
Reset-Mock
[void](Route $me @(,@(
    (Msg 'o1' '<o@x>' 'a@x.com' 'Overlap' '2025-01-01T00:00:00Z'),
    (Msg 'o2' '<o@x>' 'a@x.com' 'Overlap' '2025-01-01T00:00:00Z'),   # same ID as o1 and same triple
    (Msg 'o3' ''      'a@x.com' 'Overlap' '2025-01-01T00:00:00Z')    # missing ID, same triple
)))
$r = Invoke-MailAudit -Mailbox @($me) -OutputFolder $out
$rows = Read-Rows $r.CsvPath
Assert-Equal $rows.Count 3 'each copy written once'
Assert-Equal $r.UniqueCopiesInCsv 3 'unique copies = 3'
$both = @($rows | Where-Object 'Match label' -eq 'Same Message-ID + Possible duplicate')
Assert-Equal $both.Count 2 'o1/o2 carry both findings'
Assert-True ($both[0].'Match group' -ne '' -and $both[0].'Possible match group' -ne '') 'both findings in separate columns'
Assert-Equal @($rows | Where-Object 'Match label' -eq 'Possible duplicate').Count 1 'o3 only possible'
Assert-Equal @($rows | Where-Object { $_.'Match group' -eq '' }).Count 1 'o3 has empty Match group'

# ================================================================================ 4
Section '4. Repeated items, repeated pages and duplicate mailbox selection do not inflate counts'
Reset-Mock
$dup = Msg 'x1' '<x@x>' 'a@x.com' 'Dup' '2025-01-01T00:00:00Z'
[void](Route $me @(@($dup, (Msg 'x2' '<y@x>' 'b@x.com' 'Two' '2025-01-02T00:00:00Z')), @($dup)))   # x1 returned again on page 2
$r = Invoke-MailAudit -Mailbox @($me, $me) -OutputFolder $out
Assert-Equal $r.TotalScanned 2 'repeated Graph item counted once'
Assert-Equal $r.PerInbox[0].RepeatedIgnored 1 'repeat reported'
Assert-Equal $r.PerInbox.Count 1 'same inbox passed twice is scanned once'
Assert-Equal $r.SameIdGroups 0 'a repeated item is not a duplicate of itself'
Assert-Equal $script:Calls.Count 2 'no extra requests for the duplicate selection'

$sel = Resolve-MailboxSelection -IncludeMyInbox -SharedMailbox @('Support@Contoso.com, support@contoso.com', 'me@contoso.com') -SignedInAccount 'me@contoso.com'
Assert-Equal $sel.Mailboxes.Count 2 'case-insensitive de-duplication incl. own address'
Assert-Equal $sel.Notes.Count 2 'ignored duplicates are reported'
$threw = $false; try { [void](Resolve-MailboxSelection -SharedMailbox 'not-an-address') } catch { $threw = $true }
Assert-True $threw 'invalid address rejected'
Assert-Equal (Resolve-MailboxSelection -SharedMailbox @('a@x.com;b@x.com')).Mailboxes.Count 2 'semicolon separated list accepted'

# pagination loop (nextLink repeats)
Reset-Mock
$first = Get-InboxFirstPageUri $me
$script:Routes[$first] = @(@{ value = @((Msg 'l1' '<l@x>' 'a@x.com' 'L' '2025-01-01T00:00:00Z')); '@odata.nextLink' = $first + '&$skiptoken=A' })
$script:Routes[$first + '&$skiptoken=A'] = @(@{ value = @((Msg 'l2' '<l2@x>' 'a@x.com' 'L2' '2025-01-01T00:00:00Z')); '@odata.nextLink' = $first })
$r = Invoke-MailAudit -Mailbox @($me) -OutputFolder $out
Assert-Equal $r.Status 'Partial' 'nextLink loop -> partial'
Assert-Equal $r.TotalScanned 2 'loop did not inflate message count'

# foreign nextLink refused (token must not be sent elsewhere)
Reset-Mock
$script:Routes[$first] = @(@{ value = @((Msg 'f1' '<f@x>' 'a@x.com' 'F' '2025-01-01T00:00:00Z')); '@odata.nextLink' = 'https://evil.example.com/steal' })
$r = Invoke-MailAudit -Mailbox @($me) -OutputFolder $out
Assert-Equal $r.Status 'Partial' 'foreign nextLink -> partial'
Assert-Equal $script:Calls.Count 1 'foreign nextLink never requested'

# ================================================================================ 5
Section '5. Inaccessible inbox => partial report, other inbox still audited'
Reset-Mock
$bad = Mbx 'locked@contoso.com'
[void](Route $me @(,@((Msg 'k1' '<k@x>' 'a@x.com' 'K' '2025-01-01T00:00:00Z'), (Msg 'k2' '<k@x>' 'a@x.com' 'K' '2025-01-01T00:00:00Z'))))
$script:Routes[(Get-InboxFirstPageUri $bad)] = @([FakeHttpEx]::new('Response status code does not indicate success: 403 (Forbidden). {"error":{"code":"ErrorAccessDenied","message":"Access is denied."}}', 403, 0))
$r = Invoke-MailAudit -Mailbox @($me, $bad) -OutputFolder $out
Assert-Equal $r.Status 'Partial' 'overall status partial'
Assert-True ($r.CsvPath -match '_PARTIAL\.csv$') 'file name flags PARTIAL'
$bi = $r.PerInbox | Where-Object Mailbox -eq 'locked@contoso.com'
Assert-Equal $bi.Status 'Incomplete' 'failed inbox identified'
Assert-True ($bi.Hint -like '*Mail.ReadBasic.Shared*Full Access*') 'hint explains consent / mailbox access'
Assert-Equal $script:Calls.Count 2 '403 is not retried'
Assert-Equal $r.SameIdGroups 1 'accessible inbox still audited'
Assert-True ((Format-AuditSummary $r) -match 'PARTIAL') 'summary says PARTIAL'
Assert-True ((Format-AuditSummary $r) -match [regex]::Escape($r.CsvPath)) 'summary shows CSV path'

# failure on page 2 keeps page 1 data but marks partial
Reset-Mock
$script:Routes[$first] = @(@{ value = @((Msg 'm1' '<m@x>' 'a@x.com' 'M' '2025-01-01T00:00:00Z')); '@odata.nextLink' = $first + '&$skiptoken=B' })
$script:Routes[$first + '&$skiptoken=B'] = @([FakeHttpEx]::new('503 Service Unavailable', 503, 0))
$r = Invoke-MailAudit -Mailbox @($me) -OutputFolder $out
Assert-Equal $r.Status 'Partial' 'mid-scan failure -> partial'
Assert-Equal $r.PerInbox[0].Scanned 1 'messages read before failure are kept'
Assert-Equal $script:Calls.Count 5 'transient 503 retried up to the attempt limit (1 + 4)'

# ================================================================================ 6
Section '6. Throttling honours Retry-After; transient errors recover'
Reset-Mock
$ok = @{ value = @((Msg 't1' '<t@x>' 'a@x.com' 'T' '2025-01-01T00:00:00Z')) }
$script:Routes[$first] = @([FakeHttpEx]::new('429 Too Many Requests', 429, 7), [FakeHttpEx]::new('502 Bad Gateway', 502, 0), $ok)
$r = Invoke-MailAudit -Mailbox @($me) -OutputFolder $out 3>$null
Assert-Equal $r.Status 'Completed' 'recovers after 429 + 502'
Assert-Equal $script:Sleeps[0] 7 'waited the Retry-After value'
Assert-Equal $script:Sleeps[1] 4 'exponential back-off without Retry-After (2^2)'
Assert-Equal $r.TotalScanned 1 'message retrieved after retries'

Reset-Mock
$script:Routes[$first] = @([FakeHttpEx]::new('429 Too Many Requests', 429, 1))
$r = Invoke-MailAudit -Mailbox @($me) -OutputFolder $out 3>$null
Assert-Equal $r.Status 'Partial' 'permanent throttling -> partial, not a crash'

# ================================================================================ 7
Section '7. Zero results still writes headers; Excel-compatible encoding'
Reset-Mock
[void](Route $me @(,@()))
$r = Invoke-MailAudit -Mailbox @($me) -OutputFolder $out
Assert-Equal $r.Status 'Completed' 'empty inbox completes'
Assert-Equal $r.UniqueCopiesInCsv 0 'no rows'
$bytes = [IO.File]::ReadAllBytes($r.CsvPath)
Assert-True ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) 'UTF-8 BOM present for Excel'
$text = [Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
$headerLine = ($text -split "`r`n")[0] -replace '"', ''
Assert-Equal $headerLine $expectedHeaders 'header row exactly as specified'
Assert-Equal @(Read-Rows $r.CsvPath).Count 0 'no data rows'

# Unicode + commas + quotes survive; formulas neutralised
Reset-Mock
[void](Route $me @(,@(
    (Msg 'c1' '<c@x>' 'a@x.com' '=HYPERLINK("http://evil","click"), café ✓' '2025-01-01T00:00:00Z'),
    (Msg 'c2' '<c@x>' '+cmd@x.com' '@SUM(1+1)' '2025-01-01T00:00:00Z'),
    (Msg 'c3' '<-c3@x>' 'a@x.com' "-2+3`nline2" '2025-01-01T00:00:00Z')
)))
$script:Routes[$first][0].value[1].webLink = '=1+1'
$script:Routes[$first][0].value[1].from.emailAddress.name = '+evil'
$script:Routes[$first][0].value[0]['internetMessageId'] = '<c@x>'; $script:Routes[$first][0].value[2]['internetMessageId'] = '<c@x>'
$r = Invoke-MailAudit -Mailbox @($me) -OutputFolder $out
$rows = Read-Rows $r.CsvPath
Assert-Equal $rows.Count 3 'rows with special characters written'
$s1 = @($rows | Where-Object { $_.Subject -like "*café*" })[0].Subject
Assert-Equal $s1 "'=HYPERLINK(""http://evil"",""click""), café ✓" 'formula prefixed with apostrophe; quotes, commas, unicode intact'
Assert-True (@($rows | Where-Object { $_.Subject -eq "'@SUM(1+1)" }).Count -eq 1) '@ formula neutralised'
Assert-True (@($rows | Where-Object { $_.Sender -like "'+evil*" }).Count -eq 1) '+ in sender name neutralised'
Assert-True (@($rows | Where-Object { $_.'Outlook link' -eq "'=1+1" }).Count -eq 1) 'formula in link neutralised'
Assert-True (@($rows | Where-Object { $_.Subject -like "'-2+3*" }).Count -eq 1) '- formula (multi-line subject) neutralised'
Assert-Equal (Protect-CsvText 'plain') 'plain' 'ordinary text untouched'
Assert-Equal (Protect-CsvText "`t=x") "'`t=x" 'leading tab neutralised'
Assert-Equal (Protect-CsvText '  =x') "'  =x" 'leading spaces then = neutralised'
Assert-Equal (Protect-CsvText '<=id@x>') '<=id@x>' 'Message-ID style text untouched'

# Outlook link comes straight from Graph
Assert-Equal @($rows | Where-Object { $_.Subject -like '*café*' })[0].'Outlook link' 'https://outlook.office.com/owa/?ItemID=c1' 'webLink from Graph used'

# ================================================================================ 8
Section '8. Read-only guarantees'
$srcFiles = Get-ChildItem -Path $root -Include *.ps1, *.psm1 -Recurse | Where-Object { $_.FullName -notmatch '[\\/]tests[\\/]' }
$src = ($srcFiles | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
$src = [regex]::Replace($src, '(?s)<#.*?#>', '')            # ignore block comments ...
$src = [regex]::Replace($src, '(?m)^\s*#.*$', '')           # ... and comment lines, so only real code is checked
Assert-True ($src -notmatch '-Method\s+(POST|PATCH|PUT|DELETE)') 'no write HTTP verbs in shipped code'
Assert-True ($src -notmatch '\b(Remove|Move|Update|Set|New)-Mg(User)?Message') 'no Graph message-mutating cmdlets'
Assert-True ($src -notmatch 'Invoke-RestMethod|Invoke-WebRequest') 'no direct web calls besides the Graph GET transport'
Assert-Equal ([regex]::Matches($src, 'Invoke-MgGraphRequest').Count) 1 'exactly one Graph call site'
Assert-True ($src -match "Invoke-MgGraphRequest -Method GET") 'that call site is GET'
Assert-True ($src -match "Mail\.ReadBasic'" -and $src -match "Mail\.ReadBasic\.Shared'" -and $src -notmatch "Mail\.Read'|Mail\.ReadWrite|Mail\.Send") 'only ReadBasic scopes requested'
Assert-True ($src -notmatch 'Read-Host\s+-AsSecureString|Get-Credential|\bpassword\b' ) 'tool never asks for a password'
Assert-True ($src -notmatch '\$select=[^'']*body') 'no body requested'
$fields = (Get-InboxFirstPageUri $me) -replace '^.*\$select=([^&]*).*$', '$1'
Assert-Equal $fields 'id,internetMessageId,subject,from,sentDateTime,receivedDateTime,webLink' 'metadata-only $select list'

# ================================================================================ result
Write-Host ''
Write-Host ("Passed: {0}   Failed: {1}" -f $script:Pass, $script:Fail) -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue
if ($script:Fail) { exit 1 } else { exit 0 }
