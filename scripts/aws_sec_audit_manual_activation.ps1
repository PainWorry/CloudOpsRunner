<#
.SYNOPSIS
  Run the monthly AWS security audit now (same as the day-1, 09:00 Bangkok schedule).
.DESCRIPTION
  Default: starts the aws-monthly-security-audit CodeBuild job in AWS and returns in seconds.
  The scan runs in AWS (about 15-20 minutes for 3 regions). You can close the window; the
  report is emailed to the confirmed subscribers of the audit topic. A failed job sends a
  "FAILED" email instead. The audit is read-only: it changes nothing in the audited account.

  WHAT THE WINDOW SHOWS
    "> ..."  cyan   progress: who you are signed in as, who gets the email, regions.
    "OK ..." green  the job started (or one is already running), with its progress link.
    "!! ..." yellow warning, e.g. email subscription not confirmed.
    "XX ..." red    failure; the script stops and says why.
  When started with right-click "Run with PowerShell", the window waits for Enter before closing.

  -Local: scan on this machine instead (about 15-25 minutes per region; keep the window open).
  It needs the full project folder (scripts/run-audit.ps1, lib.ps1, checks/), not a copy of this
  file alone. The CodeBuild job itself runs this script with -Local -Send (terraform/buildspec.yml).
  Local steps:
  1. run-audit.ps1     read-only scan  -> artifacts/<run-id>/findings.json
  2. build-report.ps1  Markdown report -> artifacts/<run-id>/REPORT.md
  3. send-report.ps1   email summary   -> printed (dry run) or S3 + SNS (-Send)

  REQUIREMENTS: AWS CLI, valid AWS credentials, codebuild:StartBuild on the project.
.EXAMPLE
  .\aws_sec_audit_manual_activation.ps1                                 # start the AWS job now (3 regions, emails the report)
  .\aws_sec_audit_manual_activation.ps1 -Regions ap-southeast-1         # AWS job, one region only
  .\aws_sec_audit_manual_activation.ps1 -Local                          # scan on this machine, dry run: prints the email
  .\aws_sec_audit_manual_activation.ps1 -Local -Regions ap-southeast-1  # faster local scan, one region
  .\aws_sec_audit_manual_activation.ps1 -Local -Send                    # local scan, report to the private bucket, email via SNS
.NOTES
  Cloud mode uses SEC_AUDIT_PROJECT (default aws-monthly-security-audit) and SEC_AUDIT_REGION (default ap-southeast-1).
  -Local -Send needs env vars SEC_AUDIT_BUCKET and SEC_AUDIT_TOPIC_ARN (from: terraform -chdir=..\terraform output).
#>
[CmdletBinding()]
param(
    [string[]]$Regions = @('ap-southeast-1', 'us-east-1', 'af-south-1'),
    [switch]$Local,
    [switch]$Send,
    [string]$Project = $(if ($env:SEC_AUDIT_PROJECT) { $env:SEC_AUDIT_PROJECT } else { 'aws-monthly-security-audit' }),
    [string]$Region = $(if ($env:SEC_AUDIT_REGION) { $env:SEC_AUDIT_REGION } else { 'ap-southeast-1' })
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
Write-Host '  AWS SECURITY AUDIT - MONTHLY (MANUAL RUN)' -ForegroundColor Cyan
Write-Host '================================================================' -ForegroundColor Cyan
Write-Host @'
  OBJECTIVE
    Starts the monthly AWS security audit now, instead of waiting for the day-1
    09:00 schedule. It scans the account for security risks (open ports, public
    buckets, IAM issues, and similar) and emails the report.

  WHAT HAPPENS
    - Starts the CodeBuild job "aws-monthly-security-audit" in ap-southeast-1.
    - The scan runs in AWS: about 15-20 minutes for 3 regions. You can close this
      window; the report is emailed when it finishes (a FAILED email if it fails).
    - If an audit is already running, it does not start another one.
    - Read-only: it changes nothing in the audited account.
    - -Local (scan on this PC) needs the full audit project folder; the copy in
      CloudOps Runner holds this file only, so use the default (AWS) mode here.

  NEEDS: AWS CLI, AWS credentials (aws configure), codebuild:StartBuild permission.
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
$CloudOpsReal = (-not $Local) -or $Send
$CloudOpsWhat = if (-not $Local) { 'REAL RUN - starts the CodeBuild security audit job; it emails the report (no dry run)' } elseif ($Send) { 'REAL RUN - local scan, then uploads the report and emails it via SNS' } else { 'LOCAL DRY RUN - scans from this machine and prints the email; sends nothing' }
$CloudOpsTarget = $(if (-not $Local) { "CodeBuild project $Project in $Region, " } else { '' }) + "scans regions $($Regions -join ', ')"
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
$env:AWS_PAGER = ''
# CodeBuild passes regions as one comma-separated string.
$Regions = @($Regions -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })

# "Run with PowerShell" starts a new window whose command line holds this script's path, and closes
# it when the script ends. Only then wait for Enter. Never in CodeBuild, with redirected input, or
# with -NonInteractive (Task Scheduler), where a pause would hang the run.
$cmdLine = [Environment]::GetCommandLineArgs()
# The .cmd launcher sets SEC_AUDIT_LAUNCHER and pauses itself.
$script:PauseAtEnd = (-not $env:CODEBUILD_BUILD_ID) -and (-not $env:SEC_AUDIT_LAUNCHER) -and (-not $env:CLOUDOPS_RUNNER) -and [Environment]::UserInteractive -and
    -not [Console]::IsInputRedirected -and -not ($cmdLine -contains '-NonInteractive') -and
    (($cmdLine -join ' ') -like "*$([IO.Path]::GetFileName($PSCommandPath))*")

function Write-Step([string]$Text) { Write-Host "  > $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "  OK  $Text" -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host "  !!  $Text" -ForegroundColor Yellow }
function Write-Bad([string]$Text) { Write-Host "  XX  $Text" -ForegroundColor Red }
function Exit-Script([int]$Code) {
    if ($script:PauseAtEnd) {
        Write-Host ''
        try { [void](Read-Host '  Press Enter to close this window') } catch { }
    }
    exit $Code
}

# Any unexpected terminating error (e.g. a $PROFILE that sets 'Stop' or StrictMode): show it and
# pause instead of closing the window with no message.
trap {
    Write-Bad "Unexpected error: $_"
    Exit-Script 1
}

# A region typo would otherwise reach the job and that region would report clean.
$badRegions = @($Regions | Where-Object { $_ -notmatch '^[a-z]{2}(-[a-z]+)+-\d$' })
if ($badRegions.Count -gt 0) {
    Write-Bad "Not a valid AWS region name: $($badRegions -join ', ') (example: ap-southeast-1)"
    Exit-Script 1
}
if ($env:CODEBUILD_BUILD_ID) {
    # Guard against a buildspec without -Local: the job would see its own build as "already running"
    # and succeed without a report. Guard against empty AUDIT_REGIONS: it would scan every region.
    if (-not $Local) { Write-Bad 'Refusing to start a build from inside CodeBuild: the buildspec must pass -Local.'; exit 1 }
    if ($Regions.Count -eq 0) { Write-Bad 'AUDIT_REGIONS is empty.'; exit 1 }
}

# Windows PowerShell 5.1 turns any stderr line of a native exe into a terminating error under 'Stop'.
# Call aws with 'Continue' and check the exit code instead.
function Invoke-Aws {
    $ErrorActionPreference = 'Continue'
    $out = & aws @args 2>&1
    $script:AwsExit = $LASTEXITCODE
    $script:AwsErr = @($out | Where-Object { $_ -is [Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join ' '
    @($out | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] })
}

if (-not $Local) {
    Write-Host ''
    Write-Host '  AWS SECURITY AUDIT - MANUAL RUN (in AWS)' -ForegroundColor White
    Write-Host '  ----------------------------------------'
    if ($Send) { Write-Step '-Send applies to -Local only. The AWS job always uploads and emails the report.' }

    if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
        Write-Bad 'AWS CLI not found. Install it with:'
        Write-Host '      winget install -e --id Amazon.AWSCLI'
        Exit-Script 1
    }
    $ident = Invoke-Aws sts get-caller-identity --query '[Arn,Account]' --output text
    if ($script:AwsExit -ne 0 -or -not $ident) {
        Write-Bad "AWS credentials not working: $($script:AwsErr)"
        Write-Host '      Run "aws configure" or "aws sso login", then try again.'
        Exit-Script 1
    }
    $who, $account = "$($ident | Select-Object -First 1)".Trim() -split "`t"
    $partition = ($who -split ':')[1]
    Write-Step "Signed in as $who"

    # The job allows one build at a time; report a running one instead of failing on start.
    $ids = Invoke-Aws codebuild list-builds-for-project --project-name $Project --region $Region --sort-order DESCENDING --max-items 1 --query 'ids[0]' --output text
    if ($script:AwsExit -ne 0) {
        Write-Bad "Cannot read CodeBuild project $Project in ${Region}: $($script:AwsErr)"
        Exit-Script 1
    }
    $lastId = "$($ids | Select-Object -First 1)".Trim()
    if ($lastId -and $lastId -ne 'None') {
        $last = Invoke-Aws codebuild batch-get-builds --ids $lastId --region $Region --query 'builds[0].[buildStatus,startTime]' --output text
        $status, $since = "$($last | Select-Object -First 1)" -split "`t"
        if ($script:AwsExit -ne 0) { Write-Warn2 "Could not check for a running audit: $($script:AwsErr)" }
        if ($status -eq 'IN_PROGRESS') {
            Write-Ok "An audit is already running (started $since). Not starting another."
            Write-Host '      Its report will be emailed when it finishes.'
            Write-Host "      Progress: https://$Region.console.aws.amazon.com/codesuite/codebuild/projects/$Project/history?region=$Region"
            Exit-Script 0
        }
    }

    # Warn early if nobody would receive the email. Topic name = project name (terraform/main.tf).
    $topicArn = "arn:${partition}:sns:${Region}:${account}:$Project"
    $subs = Invoke-Aws sns list-subscriptions-by-topic --topic-arn $topicArn --region $Region --query "Subscriptions[?Protocol=='email'].[Endpoint,SubscriptionArn]" --output text
    $confirmed = @($subs | Where-Object { $_ -and "$_" -ne 'None' -and "$_" -notmatch 'PendingConfirmation' } | ForEach-Object { ("$_" -split "`t")[0] })
    if ($script:AwsExit -ne 0) { Write-Warn2 "Could not list email subscribers: $($script:AwsErr)" }
    elseif ($confirmed.Count -eq 0) { Write-Warn2 'No CONFIRMED email subscription on the audit topic: the report email will not arrive.' }
    else { Write-Step "Email will go to: $($confirmed -join ', ')" }
    if ($PSBoundParameters.ContainsKey('Regions')) { Write-Step "Regions: $($Regions -join ', ')" }
    else { Write-Step 'Regions: the job default (Terraform audit_regions)' }

    $startArgs = @('codebuild', 'start-build', '--project-name', $Project, '--region', $Region, '--query', 'build.id', '--output', 'text')
    $override = $null
    if ($PSBoundParameters.ContainsKey('Regions')) {
        # JSON via file:// because PowerShell drops the quotes of inline JSON, and the value holds commas.
        $override = Join-Path ([IO.Path]::GetTempPath()) "sec-audit-override-$([IO.Path]::GetRandomFileName()).json"
        $json = ConvertTo-Json -Compress -InputObject @(@{ name = 'AUDIT_REGIONS'; value = ($Regions -join ','); type = 'PLAINTEXT' })
        [IO.File]::WriteAllText($override, $json, (New-Object System.Text.UTF8Encoding $false))
        $startArgs += '--environment-variables-override', "file://$override"
    }
    try { $id = "$(Invoke-Aws @startArgs | Select-Object -First 1)".Trim() }
    finally { if ($override) { Remove-Item $override -ErrorAction SilentlyContinue } }
    if ($script:AwsExit -ne 0 -and $script:AwsErr -match 'AccountLimitExceeded|concurrent') {
        # Lost a race with the schedule or another person: one build is already running.
        Write-Ok 'An audit is already running. Not starting another.'
        Write-Host '      Its report will be emailed when it finishes.'
        Write-Host "      Progress: https://$Region.console.aws.amazon.com/codesuite/codebuild/projects/$Project/history?region=$Region"
        Exit-Script 0
    }
    if ($script:AwsExit -ne 0 -or -not $id) {
        Write-Bad "Could not start the audit job: $($script:AwsErr)"
        Exit-Script 1
    }

    Write-Ok "Started $id"
    Write-Host ''
    Write-Host '  ==============================================================' -ForegroundColor Green
    Write-Host '   THE AUDIT IS RUNNING IN AWS' -ForegroundColor Green
    Write-Host '   It takes about 15-20 minutes. You can close this window now.' -ForegroundColor Green
    Write-Host '   The report is emailed when it finishes; a "FAILED" email is' -ForegroundColor Green
    Write-Host '   sent instead if the job fails. Not there after 30 minutes?' -ForegroundColor Green
    Write-Host '   Check Junk/Spam, then the progress link below.' -ForegroundColor Green
    Write-Host '  ==============================================================' -ForegroundColor Green
    Write-Host "  Progress: https://$Region.console.aws.amazon.com/codesuite/codebuild/projects/$Project/history?region=$Region"
    Exit-Script 0
}

# ---- Local mode -------------------------------------------------------------------------------
$ErrorActionPreference = 'Stop'
$needed = 'run-audit.ps1', 'build-report.ps1', 'send-report.ps1', 'lib.ps1'
$missing = @($needed | Where-Object { -not (Test-Path (Join-Path $PSScriptRoot $_)) })
if ($missing.Count -gt 0) {
    Write-Bad "-Local needs the full project scripts folder. Missing next to this file: $($missing -join ', ')"
    Write-Host '      Run without -Local to scan in AWS instead.'
    Exit-Script 1
}

# Fail before a long scan, not after it.
if ($Send -and (-not $env:SEC_AUDIT_BUCKET -or -not $env:SEC_AUDIT_TOPIC_ARN)) {
    Write-Bad 'Set SEC_AUDIT_BUCKET and SEC_AUDIT_TOPIC_ARN first (terraform -chdir=..\terraform output).'
    Exit-Script 1
}

# CodeBuild sets CODEBUILD_BUILD_ID; the warning is for people at a terminal.
if (-not $env:CODEBUILD_BUILD_ID) {
    $estimate = "$(15 * $Regions.Count)-$(25 * $Regions.Count)"
    Write-Warn2 "Local scan of $($Regions.Count) region(s) takes about $estimate minutes. Keep this window open: closing it stops the scan."
    Write-Warn2 'To run it in AWS instead (window can be closed), run this script without -Local.'
}

$artifacts = Join-Path (Split-Path $PSScriptRoot -Parent) 'artifacts'
$started = Get-Date
try {
    & (Join-Path $PSScriptRoot 'run-audit.ps1') -Regions $Regions

    $runDir = Get-ChildItem $artifacts -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d{8}_\d{6}$' -and $_.CreationTime -ge $started.AddSeconds(-5) } |
        Sort-Object Name | Select-Object -Last 1 -ExpandProperty FullName
    if (-not $runDir) { throw "run-audit.ps1 produced no run folder under $artifacts." }

    & (Join-Path $PSScriptRoot 'build-report.ps1') -RunDir $runDir -OutFile (Join-Path $runDir 'REPORT.md')
    & (Join-Path $PSScriptRoot 'send-report.ps1') -RunDir $runDir -Send:$Send
}
catch {
    Write-Bad "Local audit failed: $_"
    # CodeBuild must see a non-zero exit so post_build sends the FAILED email.
    Exit-Script 1
}
Write-Ok ("Finished in {0:N0} min." -f ((Get-Date) - $started).TotalMinutes)
Exit-Script 0
