<#
.SYNOPSIS
  Run the weekly AWS change-audit report now (same as the Monday 08:00 schedule).

.DESCRIPTION
  Invokes the aws-change-audit-weekly Lambda, prints the result, and tells you
  where to look: your inbox (real run) or the screen (dry run).

  Real run : sends the report email + saves the CSV in S3.
  Dry run  : no email, no CSV; the full report text is printed here.

  WHAT THE POP-UP WINDOW IS
  Running this script opens a PowerShell console window. That window is the
  only "pop up": the script has no dialog boxes. It stays open while the
  report runs (about 15-30 seconds) and shows, in order:
    1. Header "AWS CHANGE AUDIT - MANUAL REPORT RUN".
    2. "> ..." cyan lines  = progress: who you are signed in as, who gets the
       email, run mode, run time.
    3. "OK ..." green line = the Lambda finished, with counts (Needs attention,
       FYI, Total events) and the CSV location in S3.
    4. Final box:
         green "CHECK YOUR EMAIL NOW" = real run; the report email arrives in
           1-2 minutes (check Junk/Spam after 5 minutes).
         grey "REPORT PREVIEW"        = dry run; report printed here, no email.
    5. Yellow "!!" = warning (e.g. email subscription not confirmed, so the
       email will not arrive). Red "XX" = failure; the script stops and says why.
  Nothing changes in AWS except what the Lambda does (email + CSV on a real
  run). Close the window when done. If it closes too fast, run the script from
  an open PowerShell window instead of double-clicking it.

  REQUIREMENTS: AWS CLI installed, valid AWS credentials (aws configure or
  sign-in), permission to invoke the Lambda in the chosen region.

.PARAMETER DryRun
  Do not send email or write the CSV; print the report instead.

.PARAMETER At
  Run time in UTC, e.g. 2026-11-24T01:00:00Z. The report covers the 7 days
  ending 15 minutes before it. Default: now.

.PARAMETER NoCsv
  Real run without saving the CSV.

.EXAMPLE
  .\aws_change_audit_weekly_report_manual_activation.ps1                 # real run: email + CSV
  .\aws_change_audit_weekly_report_manual_activation.ps1 -DryRun         # preview on screen, no email
  .\aws_change_audit_weekly_report_manual_activation.ps1 -At 2026-11-24T01:00:00Z   # a past week
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [string]$At,
    [switch]$NoCsv,
    [string]$FunctionName = 'aws-change-audit-weekly',
    [string]$Region = 'ap-southeast-1',
    [string]$ReportTopic = 'aws-change-audit-weekly'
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
Write-Host '  AWS CHANGE AUDIT - WEEKLY REPORT (MANUAL RUN)' -ForegroundColor Cyan
Write-Host '================================================================' -ForegroundColor Cyan
Write-Host @'
  OBJECTIVE
    Runs the weekly AWS change-audit report now, instead of waiting for the
    Monday 08:00 schedule. It lists who changed what in the AWS account during
    the last 7 days (or the 7 days before -At).

  WHAT HAPPENS
    - Calls the Lambda "aws-change-audit-weekly" in ap-southeast-1.
    - REAL run (default): emails the report and saves a CSV in S3.
    - DRY run (-DryRun / "Dry run" ticked): prints the report here, no email, no CSV.
    - Takes about 15-30 seconds. It does not change any AWS resource.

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
$CloudOpsWhat = if ($DryRun) { 'DRY RUN - report printed here; no email, no CSV' } else { 'REAL RUN - emails the report to the topic subscribers and saves the CSV in S3' }
$CloudOpsTarget = "Lambda $FunctionName in $Region"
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
Write-Host '  AWS CHANGE AUDIT - MANUAL REPORT RUN' -ForegroundColor White
Write-Host '  ------------------------------------'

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

if ($At) {
    try {
        $null = [datetime]::Parse($At.Replace('Z', ''), [Globalization.CultureInfo]::InvariantCulture)
    } catch {
        Write-Bad "-At '$At' is not a valid time. Use UTC ISO format, e.g. 2026-11-24T01:00:00Z"
        exit 1
    }
    if (-not $At.EndsWith('Z')) { $At = "${At}Z" }
}

$sendEmail = -not $DryRun
$payload = [ordered]@{ send_email = $sendEmail }
if ($At)    { $payload.at = $At }
if ($NoCsv) { $payload.write_csv = $false }

if ($sendEmail) {
    # Warn early if nobody would receive the email.
    $topicArn = "arn:aws:sns:${Region}:" + ($who -split ':')[4] + ":$ReportTopic"
    $subs = aws sns list-subscriptions-by-topic --topic-arn $topicArn --region $Region `
        --query "Subscriptions[].[Endpoint,SubscriptionArn]" --output text 2>$null
    $confirmed = @($subs | Where-Object { $_ -and $_ -notmatch 'PendingConfirmation' })
    if ($confirmed.Count -eq 0) {
        Write-Warn2 'No CONFIRMED email subscription on the report topic: the email will not arrive.'
        Write-Host '      Confirm the subscription email first (runbook section 3).'
    } else {
        $to = ($confirmed | ForEach-Object { ($_ -split "`t")[0] }) -join ', '
        Write-Step "Email will go to: $to"
    }
}

$mode = if ($DryRun) { 'DRY RUN (no email, no CSV)' } else { 'REAL RUN (email + CSV)' }
Write-Step "Mode: $mode"
if ($At) { Write-Step "Run time: $At (report covers the 7 days before it)" }
else     { Write-Step 'Run time: now (report covers the last 7 days)' }

# --- 2. Invoke -----------------------------------------------------------------
$tmpIn  = Join-Path $env:TEMP ("weekly-payload-" + [guid]::NewGuid() + ".json")
$tmpOut = Join-Path $env:TEMP ("weekly-out-" + [guid]::NewGuid() + ".json")
try {
    # File payload: inline JSON is mangled by Windows PowerShell 5.1.
    [IO.File]::WriteAllText($tmpIn, ($payload | ConvertTo-Json -Compress), (New-Object Text.ASCIIEncoding))

    Write-Step 'Running the report (usually 15-30 seconds)...'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $meta = aws lambda invoke --function-name $FunctionName --region $Region `
        --cli-binary-format raw-in-base64-out --cli-read-timeout 330 `
        --payload "file://$tmpIn" $tmpOut --output json
    $sw.Stop()
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $tmpOut)) {
        Write-Bad 'Could not invoke the Lambda (see the AWS CLI error above).'
        exit 1
    }
    $metaObj = ($meta | Out-String) | ConvertFrom-Json
    $result  = Get-Content $tmpOut -Raw | ConvertFrom-Json

    if ($metaObj.FunctionError -or $result.errorMessage) {
        Write-Bad "The report FAILED after $([int]$sw.Elapsed.TotalSeconds) s: $($result.errorType): $($result.errorMessage)"
        if ($sendEmail) { Write-Host '      A "FAILED" email was also sent with the details.' }
        Write-Host "      Logs: aws logs tail /aws/lambda/$FunctionName --region $Region --since 15m"
        exit 1
    }

    # --- 3. Result -------------------------------------------------------------
    Write-Ok "Finished in $([int]$sw.Elapsed.TotalSeconds) s"
    Write-Host ''
    Write-Host "  $($result.subject)" -ForegroundColor White
    Write-Host "     Needs attention : $($result.need_attention)"
    Write-Host "     FYI             : $($result.fyi)"
    Write-Host "     Total events    : $($result.rows)"
    if ($result.csv) { Write-Host "     CSV (AWS login) : $($result.csv)" }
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
        Write-Host '   subscription is not PendingConfirmation (runbook section 3).' -ForegroundColor Green
        Write-Host '  ==============================================================' -ForegroundColor Green
    }
    Write-Host ''
    exit 0
}
finally {
    Remove-Item $tmpIn, $tmpOut -ErrorAction SilentlyContinue
}
