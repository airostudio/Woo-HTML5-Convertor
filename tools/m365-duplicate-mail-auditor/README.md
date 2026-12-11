# Microsoft 365 Duplicate Mail Auditor

A local, **read-only** Windows tool (PowerShell + Microsoft Graph) that scans the **Inbox** folder of the
mailboxes you choose and writes an Excel-friendly CSV listing duplicate emails, so you can review and
clean up by hand in Outlook.

- Interactive Microsoft sign-in (browser, MFA works). The tool never asks for or stores a password.
- Reads **metadata only** (`id, internetMessageId, subject, from, sentDateTime, receivedDateTime, webLink`) – no bodies, no attachments.
- **GET requests only.** It never moves, deletes, archives, flags or marks mail as read, and never touches mailbox settings.
- Matching is deterministic code. No AI service is called and no email data leaves your PC (apart from the Graph calls to Microsoft itself).

## Requirements

- Windows PowerShell 5.1 or PowerShell 7+
- The Graph sign-in module (one-off, no admin rights needed):

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
```

## Run

```powershell
cd tools\m365-duplicate-mail-auditor

# Fully interactive: asks which inboxes (mine / shared / both) and where to save the CSV
.\Start-DuplicateMailAudit.ps1

# My inbox + two shared/delegated mailboxes
.\Start-DuplicateMailAudit.ps1 -IncludeMyInbox -SharedMailbox support@contoso.com,sales@contoso.com -OutputFolder C:\Audits

# Only shared mailboxes, no confirmation prompt
.\Start-DuplicateMailAudit.ps1 -SharedMailbox shared@contoso.com -OutputFolder D:\Reports -Yes
```

Before scanning, the tool prints the final list of inboxes and asks you to confirm (skip with `-Yes`).
Each inbox shows progress while paging; every `@odata.nextLink` is followed until the inbox is complete.
The Graph session is closed when the run ends (add `-KeepSignedIn` to keep it).

Optional parameters: `-ClientId` / `-TenantId` (use your own Entra app registration or restrict the tenant).
Exit code: `0` completed, `2` partial, `1` error.

## Permissions (delegated, least privilege)

| Scenario | Scope requested |
|---|---|
| Your own inbox | `Mail.ReadBasic` |
| Shared / delegated inbox(es) | `Mail.ReadBasic.Shared` |

Only the scopes needed for your selection are requested. Neither scope allows changing mail.

### Consent and access problems

| Symptom | Fix |
|---|---|
| Sign-in page says *Need admin approval* | Ask a Global Administrator or Application Administrator to grant tenant-wide consent for the app (default: "Microsoft Graph Command Line Tools"), or register your own app and pass `-ClientId`/`-TenantId`. |
| "permissions were not granted" after sign-in | Re-run and tick/accept the consent prompt. |
| HTTP 403 on a **shared** inbox | Consent for `Mail.ReadBasic.Shared` is missing (above), **or** your account has no rights on that mailbox. Ask the mailbox owner / Exchange admin to give you *Full Access* (or at least *Reviewer* on the Inbox folder). Rights can take a while to propagate. |
| HTTP 404 | Typo, or the address is not an Exchange Online mailbox. |
| HTTP 429 / 5xx | Throttling or an outage. The tool retries (honouring `Retry-After`, exponential back-off); if it still fails the inbox is reported as incomplete. |

If any inbox cannot be fully scanned, the run is reported as **PARTIAL**, the failing inbox is named with a
"how to fix" hint, and the CSV file name ends in `_PARTIAL`. Messages read before the failure are still used.

## What counts as a duplicate

`receivedDateTime` is **never** used for matching (it is only shown in the CSV).

1. **Same Message-ID** – two or more distinct messages share the same non-empty `internetMessageId` (the
   internet header ID, not the Graph item ID; compared exactly). Works within and across inboxes.
2. **Possible duplicate** – two or more messages have the same sender address (case-insensitive), the same
   subject (exactly as written) and the same sent time (same UTC instant), **and** the copies are not all the
   same non-empty Message-ID (i.e. at least one is missing, or the IDs differ). Skipped for any message with no
   sender, no subject (empty counts as missing) or no sent time. The sender is the Graph `from` address.

A copy matching both rules appears **once**, with both findings in separate columns. The same Graph item
returned twice (e.g. repeated across pages), repeated `nextLink`s and duplicate inbox selections are ignored so
counts are not inflated. A match across inboxes may be legitimate (e.g. you are a member of a shared mailbox's
distribution list), so each group is labelled in `Cross-mailbox match`.

## Output

`M365-DuplicateMailAudit_yyyyMMdd-HHmmss[_PARTIAL].csv` – UTF-8 with BOM (opens correctly in Excel), one row per
matching copy, columns:

`Mailbox, Match group, Match label, Reason, Possible match group, Possible match reason, Sender, Subject, Sent date (UTC), Received date (UTC), Internet Message-ID, Outlook link, Cross-mailbox match`

- Outlook link = the `webLink` Graph returned.
- Text that starts with `=`, `+`, `-` or `@` (or a tab/CR) gets a leading `'` so spreadsheets cannot run it as a formula.
- Zero matches still produces a CSV containing the header row.

The console summary shows total messages scanned, messages missing a Message-ID, distinct same-ID groups,
distinct possible-duplicate groups, unique copies in the CSV, per-inbox counts, the CSV path and
**Completed / Partial**.

## Tests (no Microsoft 365 account needed)

```powershell
pwsh -File .\tests\Test-DuplicateMailAudit.ps1        # or: powershell.exe -File ...
```

Graph is replaced by a mock GET transport. The suite covers multiple inboxes and pages, changed received dates,
missing/differing IDs, overlapping groups, repeated items and `nextLink` loops, a foreign `nextLink`, duplicate
selections, an inaccessible inbox, mid-scan failure, throttling/retry, zero results, CSV encoding and formula
protection, and static checks that the shipped code contains only one Graph call (GET) and only `Mail.ReadBasic*`
scopes.

## What was and was not verified

- **Verified:** the 86 offline checks above pass on PowerShell 7.4 (Linux). The launcher script parses cleanly.
- **Not verified:** a live Microsoft 365 sign-in, consent flow, real Graph responses, real shared-mailbox access, and
  Windows PowerShell 5.1 were **not** tested (no tenant or Windows machine was available). The code avoids
  PowerShell-7-only syntax, but please run the tests on your machine first and try a small shared mailbox before
  relying on the results.
- Note on credentials: the tool never sees your password. The Microsoft Graph PowerShell SDK may keep its own
  token cache on disk; the tool calls `Disconnect-MgGraph` on exit to clear the session.
