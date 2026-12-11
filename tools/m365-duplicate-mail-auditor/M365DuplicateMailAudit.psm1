<#
  Microsoft 365 Duplicate Mail Auditor - core module.

  READ-ONLY BY DESIGN
    * The only function that talks to Microsoft Graph is Invoke-AuditGraphGet, and the only
      transport it uses issues HTTP GET (Invoke-MgGraphRequest -Method GET).
    * Only message METADATA is requested ($select below). No bodies, no attachments.
    * Nothing in this module moves, deletes, flags, categorises or marks mail as read.
    * The only thing written is a local CSV file.
  Compatible with Windows PowerShell 5.1 and PowerShell 7+.
#>

Set-StrictMode -Version 2.0

# ----------------------------------------------------------------------------------------------
# Settings (the transport / sleep can be swapped by the test-suite so no network is needed)
# ----------------------------------------------------------------------------------------------
$script:GraphBase   = 'https://graph.microsoft.com/v1.0'
$script:SelectList  = 'id,internetMessageId,subject,from,sentDateTime,receivedDateTime,webLink'
$script:PageSize    = 100
$script:MaxAttempts = 5
$script:MaxPages    = 5000
$script:GraphGet    = { param([string]$Uri) Invoke-MgGraphRequest -Method GET -Uri $Uri }
$script:SleepAction = { param([double]$Seconds) Start-Sleep -Milliseconds ([int]($Seconds * 1000)) }

$script:CsvColumns = @(
    'Mailbox', 'Match group', 'Match label', 'Reason', 'Possible match group', 'Possible match reason',
    'Sender', 'Subject', 'Sent date (UTC)', 'Received date (UTC)', 'Internet Message-ID',
    'Outlook link', 'Cross-mailbox match'
)

function Set-AuditTransport {
    <# Test hook: replace the GET transport and/or the sleep function. Not used in normal runs. #>
    [CmdletBinding()]
    param([scriptblock]$Get, [scriptblock]$Sleep, [int]$MaxAttempts = 0)
    if ($Get)   { $script:GraphGet = $Get }
    if ($Sleep) { $script:SleepAction = $Sleep }
    if ($MaxAttempts -gt 0) { $script:MaxAttempts = $MaxAttempts }
}

# ----------------------------------------------------------------------------------------------
# Small helpers
# ----------------------------------------------------------------------------------------------
function Get-GraphValue {
    param($Object, [string[]]$Path)
    $cur = $Object
    foreach ($p in $Path) {
        if ($null -eq $cur) { return $null }
        if ($cur -is [System.Collections.IDictionary]) {
            if ($cur.Contains($p)) { $cur = $cur[$p] } else { return $null }
        } else {
            $prop = $cur.PSObject.Properties[$p]
            if ($null -eq $prop) { return $null }
            $cur = $prop.Value
        }
    }
    return ,$cur   # the comma keeps an empty array (e.g. "value": []) from collapsing into $null
}

function ConvertTo-UtcInstant {
    <# Returns a UTC DateTimeOffset, or $null when the value is missing / unparseable / a Graph "unset" date. #>
    param($Value)
    if ($null -eq $Value) { return $null }
    $result = $null
    if ($Value -is [DateTimeOffset]) {
        $result = $Value.ToUniversalTime()
    } elseif ($Value -is [datetime]) {
        if ($Value.Kind -eq [DateTimeKind]::Local) {
            $result = ([DateTimeOffset]$Value).ToUniversalTime()
        } else {
            $result = New-Object DateTimeOffset ([datetime]::SpecifyKind($Value, [DateTimeKind]::Utc))
        }
    } else {
        $s = [string]$Value
        if ([string]::IsNullOrWhiteSpace($s)) { return $null }
        $parsed = [DateTimeOffset]::MinValue
        $ok = [DateTimeOffset]::TryParse($s, [Globalization.CultureInfo]::InvariantCulture,
                                         [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)
        if (-not $ok) { return $null }
        $result = $parsed.ToUniversalTime()
    }
    if ($result.Year -le 1) { return $null }   # Graph uses 0001-01-01 for "not set"
    return $result
}

function Format-UtcInstant {
    param($Instant)
    if ($null -eq $Instant) { return '' }
    return $Instant.UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
}

# ----------------------------------------------------------------------------------------------
# Mailbox selection
# ----------------------------------------------------------------------------------------------
function Resolve-MailboxSelection {
    <#
      Validates and de-duplicates the selected inboxes (case-insensitive). Returns an object with
      .Mailboxes (Label, Address, IsMe) and .Notes (human-readable messages about anything ignored).
    #>
    [CmdletBinding()]
    param([switch]$IncludeMyInbox, [string[]]$SharedMailbox, [string]$SignedInAccount)

    $list  = New-Object 'System.Collections.Generic.List[object]'
    $notes = New-Object 'System.Collections.Generic.List[string]'
    $seen  = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    if ($IncludeMyInbox) {
        $label = if ($SignedInAccount) { $SignedInAccount } else { 'My inbox' }
        [void]$seen.Add($label)
        $list.Add([pscustomobject]@{ Label = $label; Address = $SignedInAccount; IsMe = $true })
    }

    $addrPattern = '^[A-Za-z0-9._%+''\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$'
    foreach ($entry in @($SharedMailbox)) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        foreach ($raw in ($entry -split '[,;\s]+')) {
            $a = $raw.Trim()
            if ($a.Length -eq 0) { continue }
            if ($a -notmatch $addrPattern) { throw "'$a' is not a valid mailbox address (expected name@domain.com)." }
            if (-not $seen.Add($a)) {
                $notes.Add("Ignored duplicate selection: $a (each inbox is scanned once).")
                continue
            }
            $list.Add([pscustomobject]@{ Label = $a; Address = $a; IsMe = $false })
        }
    }
    return [pscustomobject]@{ Mailboxes = $list.ToArray(); Notes = $notes.ToArray() }
}

# ----------------------------------------------------------------------------------------------
# Graph access (GET only), throttling and transient-failure handling
# ----------------------------------------------------------------------------------------------
function Get-HttpFailureInfo {
    param([System.Management.Automation.ErrorRecord]$ErrorRecord)

    $ex = $ErrorRecord.Exception
    $text = [string]$ex.Message
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) { $text += ' ' + $ErrorRecord.ErrorDetails.Message }

    $status = $null
    $retryAfter = 0.0
    $resp = Get-GraphValue $ex @('Response')
    if ($resp) {
        try { $status = [int](Get-GraphValue $resp @('StatusCode')) } catch { $status = $null }
        try {
            $h = Get-GraphValue $resp @('Headers')
            if ($h) {
                if ($h -is [System.Net.WebHeaderCollection]) {
                    $v = $h['Retry-After']
                    $d = 0.0
                    if ($v -and [double]::TryParse($v, [ref]$d)) { $retryAfter = $d }
                } else {
                    $ra = Get-GraphValue $h @('RetryAfter')
                    if ($ra) {
                        $delta = Get-GraphValue $ra @('Delta')
                        $date  = Get-GraphValue $ra @('Date')
                        if ($delta) { $retryAfter = [double]([timespan]$delta).TotalSeconds }
                        elseif ($date) { $retryAfter = [math]::Max(0, ([DateTimeOffset]$date - [DateTimeOffset]::UtcNow).TotalSeconds) }
                    }
                }
            }
        } catch { $retryAfter = 0.0 }
    }

    if (-not $status) {
        if     ($text -match '\b429\b|TooManyRequests|Too Many Requests|throttl') { $status = 429 }
        elseif ($text -match '\b503\b|ServiceUnavailable|Service Unavailable')   { $status = 503 }
        elseif ($text -match '\b504\b|GatewayTimeout|Gateway Timeout')           { $status = 504 }
        elseif ($text -match '\b502\b|BadGateway|Bad Gateway')                   { $status = 502 }
        elseif ($text -match '\b500\b|InternalServerError')                      { $status = 500 }
        elseif ($text -match '\b401\b|Unauthorized|InvalidAuthenticationToken')  { $status = 401 }
        elseif ($text -match '\b403\b|Forbidden|ErrorAccessDenied|AccessDenied') { $status = 403 }
        elseif ($text -match '\b404\b|NotFound|Not Found|ErrorInvalidUser|MailboxNotEnabledForRESTAPI') { $status = 404 }
    }

    $code = $null
    if ($text -match '"code"\s*:\s*"([^"]+)"') { $code = $Matches[1] }

    $retryable = $false
    if ($status -in 408, 429, 500, 502, 503, 504) { $retryable = $true }
    elseif (-not $status -and $text -match 'timed out|timeout|connection|socket|temporar|reset|unreachable|canceled') { $retryable = $true }

    return [pscustomobject]@{
        StatusCode = $status; Code = $code; RetryAfterSeconds = $retryAfter; Retryable = $retryable
        Message    = ($text -replace '\s+', ' ').Trim()
    }
}

function Invoke-AuditGraphGet {
    <# The ONLY place the module reads from Graph. GET only; retries throttling / transient errors. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Uri)

    $attempt = 0
    while ($true) {
        $attempt++
        try {
            return (& $script:GraphGet $Uri)
        } catch {
            $info = Get-HttpFailureInfo $_
            if ($info.Retryable -and $attempt -lt $script:MaxAttempts) {
                $delay = if ($info.RetryAfterSeconds -gt 0) { [math]::Min($info.RetryAfterSeconds, 120) }
                         else { [math]::Min([math]::Pow(2, $attempt), 60) }
                $why = if ($info.StatusCode) { "HTTP $($info.StatusCode)" } else { 'a transient error' }
                Write-Warning ("Graph returned {0}; waiting {1:N0}s before retry {2} of {3}." -f $why, $delay, $attempt, ($script:MaxAttempts - 1))
                & $script:SleepAction $delay
                continue
            }
            $err = New-Object System.InvalidOperationException ($info.Message)
            $err.Data['StatusCode'] = $info.StatusCode
            $err.Data['Code']       = $info.Code
            $err.Data['Attempts']   = $attempt
            throw $err
        }
    }
}

function Get-AccessHint {
    param([object]$StatusCode, [string]$Code, [bool]$IsMe, [int]$Attempts)
    $perm = if ($IsMe) { 'Mail.ReadBasic' } else { 'Mail.ReadBasic.Shared' }
    switch ([string]$StatusCode) {
        '401' { return 'Sign-in is missing or expired. Run the tool again and complete the Microsoft sign-in (including MFA).' }
        '403' {
            if ($IsMe) {
                return "Access denied. Consent for $perm is probably missing: re-run and accept the consent prompt, or ask a Global/Application admin to grant tenant-wide consent for the app."
            }
            return "Access denied. Either consent for $perm has not been granted (re-run and accept the prompt, or ask an admin to grant it), or your account has no rights on this mailbox: ask the mailbox owner / Exchange admin to give you Full Access, or at least Reviewer on its Inbox folder."
        }
        '404' { return 'Mailbox not found or not an Exchange Online mailbox. Check the address for typos, and confirm you have access to it.' }
        '429' { return "Microsoft Graph kept throttling the requests ($Attempts attempts). Wait a few minutes and run the audit again." }
        default {
            if ($StatusCode -and [int]$StatusCode -ge 500) { return "Microsoft Graph was unavailable ($Attempts attempts). Try again later." }
            return 'See the error text above.'
        }
    }
}

function Get-InboxFirstPageUri {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Mailbox)
    $path = if ($Mailbox.IsMe) { '/me' } else { '/users/' + $Mailbox.Address }
    return $script:GraphBase + $path + '/mailFolders/inbox/messages?$select=' + $script:SelectList + '&$top=' + $script:PageSize
}

function ConvertTo-AuditMessage {
    param($Message, [string]$MailboxLabel, [int]$Sequence)

    $gid = [string](Get-GraphValue $Message @('id'))
    if ([string]::IsNullOrEmpty($gid)) { $gid = "no-graph-id-$Sequence" }

    $mid = Get-GraphValue $Message @('internetMessageId')
    $mid = if ($null -eq $mid) { '' } else { ([string]$mid).Trim() }

    $addr = Get-GraphValue $Message @('from', 'emailAddress', 'address')
    $addr = if ($null -eq $addr) { '' } else { ([string]$addr).Trim() }
    $name = Get-GraphValue $Message @('from', 'emailAddress', 'name')
    $name = if ($null -eq $name) { '' } else { ([string]$name).Trim() }
    $display = if ($addr -and $name -and $name -ne $addr) { "$name <$addr>" } else { $addr }

    $subject = Get-GraphValue $Message @('subject')
    if ($null -ne $subject) { $subject = [string]$subject }

    $link = Get-GraphValue $Message @('webLink')

    return [pscustomobject]@{
        Mailbox       = $MailboxLabel
        CopyKey       = $MailboxLabel.ToLowerInvariant() + '|' + $gid
        GraphId       = $gid
        MessageId     = $mid
        SenderAddress = $addr
        SenderKey     = $addr.ToLowerInvariant()
        SenderDisplay = $display
        Subject       = $subject
        SentUtc       = (ConvertTo-UtcInstant (Get-GraphValue $Message @('sentDateTime')))
        ReceivedUtc   = (ConvertTo-UtcInstant (Get-GraphValue $Message @('receivedDateTime')))
        WebLink       = $(if ($null -eq $link) { '' } else { [string]$link })
    }
}

function Get-InboxMessages {
    <#
      Reads the Inbox folder of one mailbox (metadata only), following @odata.nextLink until the end.
      Never throws for Graph problems: failures are recorded in the result so the report can be marked partial.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Mailbox, [scriptblock]$OnProgress)

    $result = [pscustomobject]@{
        Mailbox = $Mailbox.Label; Status = 'Complete'; Messages = $null; Pages = 0
        ItemsReceived = 0; RepeatedItems = 0; Error = $null; Hint = $null
    }
    $messages = New-Object 'System.Collections.Generic.List[object]'
    $seenIds   = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $seenLinks = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)

    $uri = Get-InboxFirstPageUri -Mailbox $Mailbox
    $allowedHost = ([uri]$uri).Host
    $seq = 0

    while ($uri) {
        if (-not $seenLinks.Add($uri)) {
            $result.Status = 'Incomplete'
            $result.Error  = 'Graph returned a nextLink that had already been requested (pagination loop); stopped to avoid inflated counts.'
            $result.Hint   = 'Run the audit again. If it repeats, the inbox changed during the scan or Graph is misbehaving.'
            break
        }
        if ($result.Pages -ge $script:MaxPages) {
            $result.Status = 'Incomplete'
            $result.Error  = "Stopped after $($script:MaxPages) pages (safety limit)."
            break
        }

        try {
            $page = Invoke-AuditGraphGet -Uri $uri
        } catch {
            $status = $_.Exception.Data['StatusCode']
            $result.Status = 'Incomplete'
            $result.Error  = $_.Exception.Message
            $result.Hint   = Get-AccessHint -StatusCode $status -Code $_.Exception.Data['Code'] -IsMe ([bool]$Mailbox.IsMe) -Attempts ([int]$_.Exception.Data['Attempts'])
            break
        }

        $items = Get-GraphValue $page @('value')
        $next  = Get-GraphValue $page @('@odata.nextLink')
        if ($null -eq $items -and -not $next) {
            $result.Status = 'Incomplete'
            $result.Error  = 'Unexpected response from Graph (no "value" list).'
            break
        }

        $result.Pages++
        foreach ($item in @($items)) {
            if ($null -eq $item) { continue }
            $seq++
            $result.ItemsReceived++
            $rec = ConvertTo-AuditMessage -Message $item -MailboxLabel $Mailbox.Label -Sequence $seq
            if (-not $seenIds.Add($rec.GraphId)) { $result.RepeatedItems++; continue }
            $messages.Add($rec)
        }
        if ($OnProgress) { & $OnProgress $Mailbox.Label $result.Pages $messages.Count 'scanning' }

        if ($next) {
            $nextUri = $null
            $ok = [uri]::TryCreate([string]$next, [UriKind]::Absolute, [ref]$nextUri)
            if (-not $ok -or $nextUri.Scheme -ne 'https' -or $nextUri.Host -ne $allowedHost) {
                $result.Status = 'Incomplete'
                $result.Error  = "Refused to follow a nextLink that does not point at $allowedHost over HTTPS."
                break
            }
            $uri = [string]$next
        } else {
            $uri = $null
        }
    }

    $result.Messages = $messages.ToArray()
    if ($OnProgress) { & $OnProgress $Mailbox.Label $result.Pages $messages.Count $result.Status }
    return $result
}

# ----------------------------------------------------------------------------------------------
# Deterministic duplicate matching
# ----------------------------------------------------------------------------------------------
function Find-DuplicateGroups {
    <#
      Rule 1 "same Message-ID": >= 2 distinct copies share the same non-empty internetMessageId (exact, ordinal).
      Rule 2 "possible duplicate": >= 2 copies share sender address (case-insensitive), subject (exactly as written)
              and sent instant (UTC), AND the copies are not all the same non-empty Message-ID
              (at least one ID is missing, or the IDs differ). Skipped for copies lacking sender, subject or sent time.
      receivedDateTime is never used for matching.
    #>
    [CmdletBinding()]
    param([object[]]$Messages)

    $copies   = New-Object 'System.Collections.Generic.List[object]'
    $seenCopy = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($m in @($Messages)) { if ($null -ne $m -and $seenCopy.Add($m.CopyKey)) { $copies.Add($m) } }

    $listType = 'System.Collections.Generic.Dictionary[string,System.Collections.Generic.List[object]]'

    # ---- Rule 1
    $byId = New-Object $listType ([StringComparer]::Ordinal)
    foreach ($m in $copies) {
        if ([string]::IsNullOrEmpty($m.MessageId)) { continue }
        if (-not $byId.ContainsKey($m.MessageId)) { $byId[$m.MessageId] = New-Object 'System.Collections.Generic.List[object]' }
        $byId[$m.MessageId].Add($m)
    }
    $idKeys = [string[]]@($byId.Keys)
    [Array]::Sort($idKeys, [StringComparer]::Ordinal)
    $same = New-Object 'System.Collections.Generic.List[object]'
    $n = 0
    foreach ($k in $idKeys) {
        $members = $byId[$k]
        if ($members.Count -lt 2) { continue }
        $n++
        $boxes = @($members | ForEach-Object { $_.Mailbox } | Sort-Object -Unique)
        $same.Add([pscustomobject]@{
            Group = ('ID-{0:D4}' -f $n); MessageId = $k; Members = $members.ToArray()
            Mailboxes = $boxes; CrossMailbox = ($boxes.Count -gt 1)
        })
    }

    # ---- Rule 2
    $byKey = New-Object $listType ([StringComparer]::Ordinal)
    foreach ($m in $copies) {
        if ([string]::IsNullOrEmpty($m.SenderKey)) { continue }
        if ([string]::IsNullOrEmpty($m.Subject))   { continue }
        if ($null -eq $m.SentUtc)                  { continue }
        $key = $m.SenderKey + [char]0x1F + $m.Subject + [char]0x1F + $m.SentUtc.UtcTicks
        if (-not $byKey.ContainsKey($key)) { $byKey[$key] = New-Object 'System.Collections.Generic.List[object]' }
        $byKey[$key].Add($m)
    }
    $pKeys = [string[]]@($byKey.Keys)
    [Array]::Sort($pKeys, [StringComparer]::Ordinal)
    $possible = New-Object 'System.Collections.Generic.List[object]'
    $p = 0
    foreach ($k in $pKeys) {
        $members = $byKey[$k]
        if ($members.Count -lt 2) { continue }
        $ids      = @($members | Where-Object { -not [string]::IsNullOrEmpty($_.MessageId) } | ForEach-Object { $_.MessageId })
        $missing  = $members.Count - $ids.Count
        $distinct = @($ids | Sort-Object -Unique).Count
        if (-not ($missing -gt 0 -or $distinct -ge 2)) { continue }   # all share one ID: Rule 1 already covers it
        $p++
        $why = New-Object 'System.Collections.Generic.List[string]'
        if ($missing -gt 0)  { $why.Add("Message-ID missing on $missing of $($members.Count) copies") }
        if ($distinct -ge 2) { $why.Add("Message-IDs differ ($distinct distinct)") }
        $boxes = @($members | ForEach-Object { $_.Mailbox } | Sort-Object -Unique)
        $possible.Add([pscustomobject]@{
            Group = ('POSS-{0:D4}' -f $p); Members = $members.ToArray()
            Reason = ('Same sender, subject and sent time (UTC); ' + ($why -join '; '))
            Mailboxes = $boxes; CrossMailbox = ($boxes.Count -gt 1)
        })
    }

    return [pscustomobject]@{ Copies = $copies.ToArray(); SameGroups = $same.ToArray(); PossibleGroups = $possible.ToArray() }
}

# ----------------------------------------------------------------------------------------------
# CSV
# ----------------------------------------------------------------------------------------------
function Protect-CsvText {
    <# Neutralise spreadsheet formulas (= + - @ and leading tab/CR) by prefixing an apostrophe. #>
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    if ($Text -match '^[\s\p{Cc}]*[=+\-@]' -or $Text[0] -eq "`t" -or $Text[0] -eq "`r") { return "'" + $Text }
    return $Text
}

function ConvertTo-CsvField {
    param([AllowNull()][string]$Text)
    if ($null -eq $Text) { $Text = '' }
    return '"' + $Text.Replace('"', '""') + '"'
}

function New-AuditRows {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Groups)

    $sameBy = @{}; foreach ($g in $Groups.SameGroups)     { foreach ($m in $g.Members) { $sameBy[$m.CopyKey] = $g } }
    $possBy = @{}; foreach ($g in $Groups.PossibleGroups) { foreach ($m in $g.Members) { $possBy[$m.CopyKey] = $g } }

    $rows = New-Object 'System.Collections.Generic.List[object]'
    foreach ($m in $Groups.Copies) {
        $sg = if ($sameBy.ContainsKey($m.CopyKey)) { $sameBy[$m.CopyKey] } else { $null }
        $pg = if ($possBy.ContainsKey($m.CopyKey)) { $possBy[$m.CopyKey] } else { $null }
        if ($null -eq $sg -and $null -eq $pg) { continue }

        $label = if ($sg -and $pg) { 'Same Message-ID + Possible duplicate' } elseif ($sg) { 'Same Message-ID' } else { 'Possible duplicate' }
        $reason = ''
        if ($sg) { $reason = "Same Message-ID shared by $($sg.Members.Count) copies in $($sg.Mailboxes.Count) mailbox(es)" }

        $cross = ''
        if ($sg -and $pg) {
            $a = if ($sg.CrossMailbox) { 'Yes' } else { 'No' }
            $b = if ($pg.CrossMailbox) { 'Yes' } else { 'No' }
            $cross = if ($a -eq $b) { $a } else { "Same Message-ID: $a; Possible: $b" }
        } elseif ($sg) { $cross = if ($sg.CrossMailbox) { 'Yes' } else { 'No' } }
        else            { $cross = if ($pg.CrossMailbox) { 'Yes' } else { 'No' } }

        $sortKey = if ($sg) { 'A' + $sg.Group } else { 'B' + $pg.Group }
        $row = [ordered]@{}
        $row['Mailbox']               = Protect-CsvText $m.Mailbox
        $row['Match group']           = if ($sg) { $sg.Group } else { '' }
        $row['Match label']           = $label
        $row['Reason']                = $reason
        $row['Possible match group']  = if ($pg) { $pg.Group } else { '' }
        $row['Possible match reason'] = if ($pg) { $pg.Reason } else { '' }
        $row['Sender']                = Protect-CsvText $m.SenderDisplay
        $row['Subject']               = Protect-CsvText $m.Subject
        $row['Sent date (UTC)']       = Format-UtcInstant $m.SentUtc
        $row['Received date (UTC)']   = Format-UtcInstant $m.ReceivedUtc
        $row['Internet Message-ID']   = Protect-CsvText $m.MessageId
        $row['Outlook link']          = Protect-CsvText $m.WebLink
        $row['Cross-mailbox match']   = $cross
        $obj = [pscustomobject]$row
        $obj | Add-Member -NotePropertyName _SortKey -NotePropertyValue $sortKey
        $obj | Add-Member -NotePropertyName _Recv    -NotePropertyValue $row['Received date (UTC)']
        $rows.Add($obj)
    }
    return @($rows | Sort-Object -Property @{Expression = '_SortKey'}, @{Expression = 'Mailbox'}, @{Expression = '_Recv'})
}

function Export-AuditCsv {
    <# Excel-friendly: UTF-8 with BOM, CRLF, every field quoted. Header row is always written. #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Rows, [Parameter(Mandatory)][string]$Path)

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append((($script:CsvColumns | ForEach-Object { ConvertTo-CsvField $_ }) -join ',')).Append("`r`n")
    foreach ($r in @($Rows)) {
        $cells = foreach ($c in $script:CsvColumns) { ConvertTo-CsvField ([string]$r.$c) }
        [void]$sb.Append(($cells -join ',')).Append("`r`n")
    }
    [System.IO.File]::WriteAllText($Path, $sb.ToString(), (New-Object System.Text.UTF8Encoding($true)))
}

# ----------------------------------------------------------------------------------------------
# Orchestration
# ----------------------------------------------------------------------------------------------
function Invoke-MailAudit {
    <#
      Scans the supplied mailboxes (already resolved/validated), finds duplicates, writes the CSV and
      returns a report object. Performs no sign-in; the caller must already be connected.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Mailbox,
        [Parameter(Mandatory)][string]$OutputFolder,
        [scriptblock]$OnProgress,
        [datetime]$RunTime = (Get-Date)
    )

    if (-not (Test-Path -LiteralPath $OutputFolder)) { [void](New-Item -ItemType Directory -Path $OutputFolder -Force) }

    $scans = New-Object 'System.Collections.Generic.List[object]'
    $seenBox = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($mb in $Mailbox) {
        if (-not $seenBox.Add([string]$mb.Label)) { continue }   # never scan the same inbox twice
        $scans.Add((Get-InboxMessages -Mailbox $mb -OnProgress $OnProgress))
    }

    $all = New-Object 'System.Collections.Generic.List[object]'
    foreach ($s in $scans) { foreach ($m in $s.Messages) { $all.Add($m) } }

    $groups = Find-DuplicateGroups -Messages $all.ToArray()
    $rows   = @(New-AuditRows -Groups $groups)

    $partial = (@($scans | Where-Object { $_.Status -ne 'Complete' }).Count -gt 0)
    $stamp = $RunTime.ToString('yyyyMMdd-HHmmss')
    $name  = 'M365-DuplicateMailAudit_' + $stamp + $(if ($partial) { '_PARTIAL' } else { '' }) + '.csv'
    $path  = Join-Path (Resolve-Path -LiteralPath $OutputFolder).ProviderPath $name
    Export-AuditCsv -Rows $rows -Path $path

    $perInbox = foreach ($s in $scans) {
        $inCsv = @($rows | Where-Object { $_.Mailbox -eq (Protect-CsvText $s.Mailbox) }).Count
        [pscustomobject]@{
            Mailbox = $s.Mailbox; Status = $s.Status; Scanned = $s.Messages.Count; InCsv = $inCsv
            Pages = $s.Pages; RepeatedIgnored = $s.RepeatedItems; Error = $s.Error; Hint = $s.Hint
        }
    }

    return [pscustomobject]@{
        Status              = $(if ($partial) { 'Partial' } else { 'Completed' })
        CsvPath             = $path
        TotalScanned        = $all.Count
        MissingMessageId    = @($all | Where-Object { [string]::IsNullOrEmpty($_.MessageId) }).Count
        SameIdGroups        = $groups.SameGroups.Count
        PossibleGroups      = $groups.PossibleGroups.Count
        UniqueCopiesInCsv   = $rows.Count
        PerInbox            = @($perInbox)
        Rows                = $rows
    }
}

function Format-AuditSummary {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Report)

    $L = New-Object 'System.Collections.Generic.List[string]'
    $L.Add('')
    $L.Add('==================== Duplicate Mail Audit summary ====================')
    $state = if ($Report.Status -eq 'Completed') { 'COMPLETED - every selected inbox was fully scanned' }
             else { 'PARTIAL - at least one inbox could NOT be fully scanned (see below); duplicates may be missing' }
    $L.Add("Result                           : $state")
    $L.Add("Total messages scanned           : $($Report.TotalScanned)")
    $L.Add("Messages missing a Message-ID    : $($Report.MissingMessageId)")
    $L.Add("Same Message-ID groups           : $($Report.SameIdGroups)")
    $L.Add("Possible-duplicate groups        : $($Report.PossibleGroups)")
    $L.Add("Unique copies listed in the CSV  : $($Report.UniqueCopiesInCsv)")
    $L.Add('')
    $L.Add('Per inbox:')
    foreach ($i in $Report.PerInbox) {
        $L.Add(("  {0}  [{1}]  scanned: {2}  in CSV: {3}  pages: {4}  repeated items ignored: {5}" -f $i.Mailbox, $i.Status, $i.Scanned, $i.InCsv, $i.Pages, $i.RepeatedIgnored))
        if ($i.Error) { $L.Add("      Problem: $($i.Error)") }
        if ($i.Hint)  { $L.Add("      How to fix: $($i.Hint)") }
    }
    $L.Add('')
    $L.Add("CSV report: $($Report.CsvPath)")
    $L.Add('No mailbox data was changed. The report stays on this computer.')
    return $L.ToArray()
}

Export-ModuleMember -Function Resolve-MailboxSelection, Get-InboxFirstPageUri, Get-InboxMessages,
    Find-DuplicateGroups, New-AuditRows, Export-AuditCsv, Protect-CsvText, Invoke-MailAudit,
    Format-AuditSummary, Set-AuditTransport, Get-HttpFailureInfo, ConvertTo-UtcInstant
