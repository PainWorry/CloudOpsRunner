<#
.SYNOPSIS
  Run the monthly AWS cost audit now (same as the day-4, 09:00 Bangkok schedule).

.DESCRIPTION
  Invokes the aws-monthly-cost-audit Lambda, prints the result, and tells you
  where to look: your inbox (real run) or the screen (dry run).

  Real run : sends the summary email + saves REPORT.md and findings.csv in S3
             (reports/<month>/; an earlier report for the same month is overwritten).
  Dry run  : no email, nothing saved; the email text is printed here.

  WHICH MONTH IS AUDITED
  Default = the last CLOSED month (e.g. run on 2026-12-15 -> 2026-11).
  The waste scan (unused / low-use resources) is always LIVE, as of right now,
  so a mid-month run gives a fresh waste list even for the closed month.
  -Month <current month> gives a partial month: the total is month-to-date,
  Cost Explorer lags 5-10 days, monthly fees (Savings Plans, Support) post on
  day 1, and the MoM % compares against a FULL prior month. Use it for a rough
  look only.

  WHAT THE POP-UP WINDOW IS
  Running this script opens a PowerShell console window. That window is the
  only "pop up": the script has no dialog boxes. It stays open while the
  audit runs (about 30-90 seconds) and shows, in order:
    1. Header "AWS COST AUDIT - MANUAL RUN".
    2. "> ..." cyan lines  = progress: who you are signed in as, who gets the
       email, run mode, month.
    3. "OK ..." green line = the Lambda finished, with total cost and finding count.
    4. Final box:
         green "CHECK YOUR EMAIL NOW" = real run; the email arrives in
           1-2 minutes (check Junk/Spam after 5 minutes).
         grey "REPORT PREVIEW"        = dry run; email text printed here, no email.
    5. Yellow "!!" = warning (e.g. partial month, or email subscription not
       confirmed). Red "XX" = failure; the script stops and says why.
  Nothing changes in AWS except what the Lambda does (email + S3 report on a
  real run). The audit is read-only: it never stops, deletes or resizes anything.
  Close the window when done. If it closes too fast, run the script from an
  open PowerShell window instead of double-clicking it.

  COST: a few Cost Explorer calls at USD 0.01 each per run.

  REQUIREMENTS: AWS CLI installed, valid AWS credentials (aws configure or
  sign-in), permission to invoke the Lambda in the chosen region.

.PARAMETER DryRun
  Do not send email or save the report; print the email text instead.

.PARAMETER Month
  Month to audit, YYYY-MM. Default: last closed month.

.EXAMPLE
  .\aws_cost_audit_manual_activation.ps1                    # real run: last closed month, email + S3
  .\aws_cost_audit_manual_activation.ps1 -DryRun            # preview on screen, no email
  .\aws_cost_audit_manual_activation.ps1 -Month 2026-10     # a past month
  .\aws_cost_audit_manual_activation.ps1 -Month 2026-12 -DryRun   # this month so far (partial)
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [string]$Month,
    [string]$FunctionName = 'aws-monthly-cost-audit',
    [string]$Region = 'ap-southeast-1',
    [string]$ReportTopic = 'aws-monthly-cost-audit'
)

# ---- CloudOps Runner: objective, AWS credential check, confirm before start ----
# Shows what this script does, checks AWS credentials, states DRY / READ-ONLY / REAL,
# then asks before starting. A REAL run needs the word RUN typed; Enter alone cancels it.
# The question is skipped in CodeBuild, with -NonInteractive (-noni), or when
# CLOUDOPS_NO_CONFIRM=1, so scheduled runs never hang. CloudOps Runner never passes
# those on. Under CloudOps Runner (CLOUDOPS_RUNNER=1) the script's own end pause is
# skipped (the runner handles it) and console I/O is switched to UTF-8.
$env:AWS_PAGER = ''
$CloudOpsAuto = [bool]$env:CODEBUILD_BUILD_ID -or ($env:CLOUDOPS_NO_CONFIRM -eq '1') -or
    (@([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^[-/]noni' }).Count -gt 0)
$CloudOpsPause = (-not $CloudOpsAuto) -and (-not $env:CLOUDOPS_RUNNER)
if ($env:CLOUDOPS_RUNNER) {
    try {
        $CloudOpsUtf8 = New-Object System.Text.UTF8Encoding $false
        [Console]::OutputEncoding = $CloudOpsUtf8
        [Console]::InputEncoding = $CloudOpsUtf8
        $OutputEncoding = $CloudOpsUtf8
    } catch { }
}
Write-Host ''
Write-Host '================================================================' -ForegroundColor Cyan
Write-Host '  AWS COST AUDIT - MONTHLY REPORT (MANUAL RUN)' -ForegroundColor Cyan
Write-Host '================================================================' -ForegroundColor Cyan
Write-Host @'
  OBJECTIVE
    Runs the monthly AWS cost audit now, instead of waiting for the day-4
    09:00 schedule. It reports the month's total cost, month-over-month change,
    and unused or low-use resources that waste money.

  WHAT HAPPENS
    - Calls the Lambda "aws-monthly-cost-audit" in ap-southeast-1.
    - Default month = last closed month. -Month YYYY-MM picks another month.
    - REAL run (default): emails the summary and saves REPORT.md + findings.csv in S3.
    - DRY run (-DryRun / "Dry run" ticked): prints the email text here, nothing sent.
    - Takes about 30-90 seconds. Read-only: never stops, deletes or resizes anything.
    - Cost: a few Cost Explorer calls, USD 0.01 each.

  NEEDS: AWS CLI, AWS credentials (aws configure), permission to invoke the Lambda.
'@
Write-Host '================================================================' -ForegroundColor Cyan
if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
    Write-Host '  XX  AWS CLI not found. Install it with:  winget install -e --id Amazon.AWSCLI' -ForegroundColor Red
    if ($CloudOpsPause) { [void](Read-Host '  Press Enter to close') }
    exit 1
}
# stderr is not hidden: an MFA or SSO prompt, or the real error, must stay visible.
$CloudOpsWho = aws sts get-caller-identity --query Arn --output text --cli-connect-timeout 10
if ($LASTEXITCODE -ne 0 -or -not $CloudOpsWho) {
    Write-Host '  XX  AWS credentials are not set, or they have expired.' -ForegroundColor Red
    Write-Host '      Set them first. Open PowerShell and run:' -ForegroundColor Yellow
    Write-Host '          aws configure' -ForegroundColor Yellow
    Write-Host '      Enter your AWS Access Key ID, Secret Access Key,'
    Write-Host '      default region (ap-southeast-1) and output format (json).'
    Write-Host '      Using AWS SSO (IAM Identity Center)? Run instead:' -ForegroundColor Yellow
    Write-Host '          aws sso login --profile <your-profile>' -ForegroundColor Yellow
    Write-Host '      and set the AWS_PROFILE environment variable to that profile.'
    Write-Host '      Then run this script again.'
    if ($CloudOpsPause) { [void](Read-Host '  Press Enter to close') }
    exit 1
}
$CloudOpsWho = "$CloudOpsWho".Trim()
$CloudOpsAcct = ($CloudOpsWho -split ':')[4]
Write-Host ''
Write-Host "  AWS account : $CloudOpsAcct" -ForegroundColor White
Write-Host "  Signed in as: $CloudOpsWho" -ForegroundColor DarkGray
Write-Host '  Wrong account? Cancel now and switch profile (AWS_PROFILE) or run aws configure.' -ForegroundColor DarkGray
$CloudOpsReal = -not $DryRun
$CloudOpsWhat = if ($DryRun) { 'DRY RUN - email text printed here; nothing sent' } else { 'REAL RUN - emails the cost summary and saves REPORT.md + findings.csv in S3' }
$CloudOpsTarget = "Lambda $FunctionName in $Region" + $(if ($Month) { ", month $Month" } else { ', last closed month' })
Write-Host "  Target      : $CloudOpsTarget"
if ($CloudOpsReal) {
    Write-Host "  MODE        : $CloudOpsWhat" -ForegroundColor Red
} else {
    Write-Host "  MODE        : $CloudOpsWhat" -ForegroundColor Green
}
if (-not $CloudOpsAuto) {
    Write-Host ''
    if ($CloudOpsReal) {
        $CloudOpsAnswer = Read-Host '  This is a REAL run. Type RUN and press Enter to start (anything else cancels)'
        $CloudOpsGo = "$CloudOpsAnswer".Trim() -eq 'RUN'
    } else {
        $CloudOpsAnswer = Read-Host '  Press Enter to START, or type N and press Enter to cancel'
        $CloudOpsGo = "$CloudOpsAnswer".Trim() -notmatch '^(n|no|q|quit|cancel)$'
    }
    if (-not $CloudOpsGo) {
        Write-Host '  Cancelled. Nothing was run.' -ForegroundColor Yellow
        exit 0
    }
}
# ---- end CloudOps Runner block ----

# 'Continue', not 'Stop': in Windows PowerShell 5.1 any stderr line from a
# native exe (aws) becomes a terminating error under 'Stop'. Exit codes are
# checked explicitly instead.
$ErrorActionPreference = 'Continue'

function Write-Step($text) { Write-Host "  > $text" -ForegroundColor Cyan }
function Write-Ok($text)   { Write-Host "  OK  $text" -ForegroundColor Green }
function Write-Warn2($text){ Write-Host "  !!  $text" -ForegroundColor Yellow }
function Write-Bad($text)  { Write-Host "  XX  $text" -ForegroundColor Red }

Write-Host ''
Write-Host '  AWS COST AUDIT - MANUAL RUN' -ForegroundColor White
Write-Host '  ---------------------------'

# --- 1. Pre-flight -------------------------------------------------------------
if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
    Write-Bad 'AWS CLI not found. Install it with:'
    Write-Host '      winget install -e --id Amazon.AWSCLI'
    exit 1
}

$who = aws sts get-caller-identity --query Arn --output text 2>$null
if ($LASTEXITCODE -ne 0 -or -not $who) {
    Write-Bad 'AWS credentials not working (aws sts get-caller-identity failed).'
    Write-Host '      Run "aws configure" or sign in, then try again.'
    exit 1
}
Write-Step "Signed in as $who"

$thisMonth = (Get-Date).ToString('yyyy-MM')
$lastClosed = (Get-Date -Day 1).AddMonths(-1).ToString('yyyy-MM')
if ($Month) {
    if ($Month -notmatch '^\d{4}-(0[1-9]|1[0-2])$') {
        Write-Bad "-Month '$Month' is not valid. Use YYYY-MM, e.g. $lastClosed"
        exit 1
    }
    if ($Month -gt $thisMonth) {
        Write-Bad "-Month $Month is in the future. Latest allowed: $thisMonth (partial)."
        exit 1
    }
    if ($Month -eq $thisMonth) {
        Write-Warn2 "$Month is not closed yet: total is month-to-date and MoM % is vs a FULL prior month."
        Write-Host '      Cost Explorer also lags 5-10 days, and monthly fees (Savings Plans, Support)'
        Write-Host '      post on day 1, so early-month totals look high. Treat the numbers as a rough look only.'
    }
}
$auditMonth = if ($Month) { $Month } else { $lastClosed }

$sendEmail = -not $DryRun
$payload = [ordered]@{ send_email = $sendEmail }
if ($Month) { $payload.month = $Month }

if ($sendEmail) {
    # Warn early if nobody would receive the email.
    $topicArn = "arn:aws:sns:${Region}:" + ($who -split ':')[4] + ":$ReportTopic"
    $subs = aws sns list-subscriptions-by-topic --topic-arn $topicArn --region $Region `
        --query "Subscriptions[].[Endpoint,SubscriptionArn]" --output text 2>$null
    $confirmed = @($subs | Where-Object { $_ -and $_ -notmatch 'PendingConfirmation' })
    if ($confirmed.Count -eq 0) {
        Write-Warn2 'No CONFIRMED email subscription on the report topic: the email will not arrive.'
        Write-Host '      Confirm the subscription email first ("AWS Notification - Subscription Confirmation").'
    } else {
        $to = ($confirmed | ForEach-Object { ($_ -split "`t")[0] }) -join ', '
        Write-Step "Email will go to: $to"
    }
}

$mode = if ($DryRun) { 'DRY RUN (no email, nothing saved)' } else { 'REAL RUN (email + S3 report)' }
Write-Step "Mode: $mode"
Write-Step "Month: $auditMonth (waste scan is live, as of now)"

# --- 2. Invoke -----------------------------------------------------------------
$tmpIn  = Join-Path $env:TEMP ("cost-audit-payload-" + [guid]::NewGuid() + ".json")
$tmpOut = Join-Path $env:TEMP ("cost-audit-out-" + [guid]::NewGuid() + ".json")
try {
    # File payload: inline JSON is mangled by Windows PowerShell 5.1.
    [IO.File]::WriteAllText($tmpIn, ($payload | ConvertTo-Json -Compress), (New-Object Text.ASCIIEncoding))

    Write-Step 'Running the audit (usually 30-90 seconds)...'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $meta = aws lambda invoke --function-name $FunctionName --region $Region `
        --cli-binary-format raw-in-base64-out --cli-read-timeout 330 `
        --payload "file://$tmpIn" $tmpOut --output json
    $sw.Stop()
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $tmpOut)) {
        Write-Bad 'Could not invoke the Lambda (see the AWS CLI error above).'
        Write-Host '      "Could not connect to the endpoint URL" = network blip: run the script again.'
        exit 1
    }
    $metaObj = ($meta | Out-String) | ConvertFrom-Json
    $result  = Get-Content $tmpOut -Raw -Encoding UTF8 | ConvertFrom-Json

    if ($metaObj.FunctionError -or $result.errorMessage) {
        Write-Bad "The audit FAILED after $([int]$sw.Elapsed.TotalSeconds) s: $($result.errorType): $($result.errorMessage)"
        if ($sendEmail) { Write-Host '      A "FAILED" email was also sent with the details.' }
        Write-Host "      Logs: aws logs tail /aws/lambda/$FunctionName --region $Region --since 15m"
        exit 1
    }

    # --- 3. Result -------------------------------------------------------------
    Write-Ok "Finished in $([int]$sw.Elapsed.TotalSeconds) s"
    Write-Host ''
    Write-Host "  $($result.subject)" -ForegroundColor White
    Write-Host ("     Total cost      : USD {0:N2}" -f [double]$result.total)
    Write-Host "     Findings        : $($result.findings)"
    if ($sendEmail) {
        Write-Host "     Full report     : S3 <your-cost-audit-reports-bucket>, reports/$auditMonth/ (AWS login)"
    }
    Write-Host ''

    if ($DryRun) {
        Write-Host '  ---------------- REPORT PREVIEW (not emailed) ----------------' -ForegroundColor DarkGray
        Write-Host $result.body
        Write-Host '  --------------------------------------------------------------' -ForegroundColor DarkGray
        Write-Host ''
        Write-Ok 'Dry run only: no email was sent. Run without -DryRun to email it.'
    } else {
        Write-Host '  ==============================================================' -ForegroundColor Green
        Write-Host '   CHECK YOUR EMAIL NOW' -ForegroundColor Green
        Write-Host "   Subject: $($result.subject)" -ForegroundColor Green
        Write-Host '   It normally arrives within 1-2 minutes.' -ForegroundColor Green
        Write-Host '   Not there after 5 minutes? Check Junk/Spam, then confirm the' -ForegroundColor Green
        Write-Host '   subscription is not PendingConfirmation.' -ForegroundColor Green
        Write-Host '  ==============================================================' -ForegroundColor Green
    }
    Write-Host ''
    exit 0
}
finally {
    Remove-Item $tmpIn, $tmpOut -ErrorAction SilentlyContinue
}
