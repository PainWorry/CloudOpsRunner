# ============================================================
# EC2 DISK USAGE CHECKER (FINAL - parameterized + crash-proof)
# Usage:
#   .\check-ec2-disk.ps1 -InstanceId i-0123456789abcdef0 -Region ap-southeast-1
#   .\check-ec2-disk.ps1 -InstanceId i-xxx -Region ap-southeast-1 -NoProof
#   .\check-ec2-disk.ps1                      (prompts for both)
#
# Behavior:
#   - Auto-discovers all EBS volumes attached to the instance
#   - Prints: instance details, volume specs, live df -h, lsblk
#   - Saves a timestamped proof file (PROOF_EC2_DISK_<timestamp>.txt)
#     in the script directory by default
#   - Use -NoProof to skip file saving (terminal only)
#   - Gracefully reports if SSM is unavailable on the instance
#
# Crash-proofing:
#   - --no-cli-pager on every aws call (kills less pager hang)
#   - Preflight aws CLI check
#   - SSM polling loop instead of fixed sleep (no race condition)
#   - GUID-named temp JSON param files, cleaned up after
# ============================================================

[CmdletBinding()]
param(
    [string]$InstanceId,
    [string]$Region,
    [switch]$NoProof,
    [switch]$NoPause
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
    $NoPause = [switch]$true
    try {
        $CloudOpsUtf8 = New-Object System.Text.UTF8Encoding $false
        [Console]::OutputEncoding = $CloudOpsUtf8
        [Console]::InputEncoding = $CloudOpsUtf8
        $OutputEncoding = $CloudOpsUtf8
    } catch { }
}
Write-Host ''
Write-Host '================================================================' -ForegroundColor Cyan
Write-Host '  EC2 DISK USAGE CHECKER' -ForegroundColor Cyan
Write-Host '================================================================' -ForegroundColor Cyan
Write-Host @'
  OBJECTIVE
    Shows how full the disks of one EC2 instance are, so you can spot a disk
    that is about to run out of space.

  WHAT HAPPENS
    - Asks for: Instance ID and region (blank fields only).
    - Prints instance details and the specs of every attached EBS volume.
    - Runs "df -h" and "lsblk" on the instance through SSM Run Command and
      prints the result. Those commands only read; nothing is changed.
    - Saves a timestamped proof file (PROOF_EC2_DISK_*.txt) next to the script.
      -NoProof skips it.

  NEEDS: AWS CLI, AWS credentials (aws configure), SSM agent online on the instance.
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
$CloudOpsReal = $false
$CloudOpsWhat = 'READ-ONLY check - instance details, EBS specs, df -h and lsblk through SSM; changes nothing'
$CloudOpsTarget = $(if ($InstanceId) { "instance $InstanceId" } else { 'instance asked for in the next step' }) + $(if ($Region) { " in $Region" } else { '' })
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

$ErrorActionPreference = "Continue"

# --- Output capture (for proof file) ---
# NOTE: helper functions are declared BEFORE first use. PowerShell does not
# hoist function definitions - calling Stop-Script earlier throws
# "The term 'Stop-Script' is not recognized" and exits with code 0.
$out = New-Object System.Collections.Generic.List[string]
function Emit([string]$line) {
    Write-Host $line
    $out.Add($line)
}

# --- Keep terminal open before exiting ---
function Stop-Script {
    param([int]$Code = 0)
    if (-not $NoPause) {
        Write-Host ""
        Read-Host "Press Enter to close..."
    }
    exit $Code
}

# --- Preflight: aws CLI must exist ---
if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
    Write-Host "ERROR: 'aws' CLI not found in PATH. Install AWS CLI v2 or fix PATH." -ForegroundColor Red
    Stop-Script -Code 1
}

# --- Interactive prompts if args missing ---
if (-not $InstanceId) {
    $InstanceId = Read-Host "Enter EC2 Instance ID (e.g. i-0123456789abcdef0)"
}
if (-not $Region) {
    $Region = Read-Host "Enter AWS Region (default: ap-southeast-1)"
    if (-not $Region) { $Region = "ap-southeast-1" }
}

if (-not $InstanceId -or -not $Region) {
    Write-Host "ERROR: InstanceId and Region are required." -ForegroundColor Red
    Stop-Script -Code 1
}

# --- Helper: run SSM command and wait for completion ---
function Invoke-SsmCommand {
    param([string]$CommandsJson, [string]$Label)
    $paramsFile = Join-Path $env:TEMP ("ssm_" + [guid]::NewGuid().ToString("N") + ".json")
    $CommandsJson | Out-File -FilePath $paramsFile -Encoding ascii -NoNewline
    try {
        $cmdId = aws ssm send-command --region $Region --instance-ids $InstanceId `
            --document-name "AWS-RunShellScript" `
            --parameters "file://$paramsFile" `
            --query "Command.CommandId" --output text --no-cli-pager 2>&1
        if ($LASTEXITCODE -ne 0 -or -not $cmdId -or $cmdId -match "error|Error") {
            Emit "WARNING: [$Label] SSM unavailable (is the SSM agent installed and registered?)."
            Emit ($cmdId | Out-String)
            return
        }
        Emit "SSM CommandId: $cmdId"
        # Poll until status is Success/Failed/Cancelled (max ~60s)
        $status = "Pending"
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Seconds 2
            $status = aws ssm get-command-invocation --region $Region --command-id $cmdId `
                --instance-id $InstanceId --query "Status" --output text --no-cli-pager 2>&1
            if ($status -in @("Success", "Failed", "Cancelled", "TimedOut")) { break }
        }
        if ($status -ne "Success") {
            Emit "WARNING: [$Label] SSM status = $status" -ForegroundColor Yellow
        }
        $stdOut = aws ssm get-command-invocation --region $Region --command-id $cmdId `
            --instance-id $InstanceId --query "StandardOutputContent" --output text --no-cli-pager 2>&1
        $stdOut | ForEach-Object { Emit $_ }
    }
    finally {
        Remove-Item -Path $paramsFile -Force -ErrorAction SilentlyContinue
    }
}

$Stamp = Get-Date -Format "yyyyMMdd_HHmmss"
$ProofFile = Join-Path $PSScriptRoot "PROOF_EC2_DISK_$Stamp.txt"

Emit ""
Emit "================================================================"
Emit "EC2 DISK USAGE CHECKER"
Emit "Instance : $InstanceId"
Emit "Region   : $Region"
Emit "Time     : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Emit "================================================================"
Emit ""

# --- 1. Instance details + auto-discover attached volumes ---
Emit "----- [1] EC2 INSTANCE DETAILS -----"
$inst = aws ec2 describe-instances --region $Region --instance-ids $InstanceId `
    --query "Reservations[*].Instances[*].{InstanceId:InstanceId,State:State.Name,Type:InstanceType,LaunchTime:LaunchTime,BlockDeviceMappings:BlockDeviceMappings[*].{DeviceName:DeviceName,VolumeId:Ebs.VolumeId}}" `
    --output json --no-cli-pager 2>&1

if ($LASTEXITCODE -ne 0 -or $inst -match "NotFound|error") {
    Emit "ERROR: Could not find instance $InstanceId in region $Region."
    Emit ($inst | Out-String)
    if (-not $NoProof) { $out | Out-File -FilePath $ProofFile -Encoding utf8 }
    Stop-Script -Code 1
}

$instObj = $inst | ConvertFrom-Json
$instObj | ForEach-Object {
    $_ | ForEach-Object {
        Emit ("InstanceId : {0}" -f $_.InstanceId)
        Emit ("State      : {0}" -f $_.State)
        Emit ("Type       : {0}" -f $_.Type)
        Emit ("LaunchTime : {0}" -f $_.LaunchTime)
        Emit "Attached Volumes:"
        $_.BlockDeviceMappings | ForEach-Object {
            Emit ("  {0}  ->  {1}" -f $_.DeviceName, $_.VolumeId)
        }
    }
}

# Collect volume IDs for the next step
$volumeIds = @()
$instObj | ForEach-Object { $_ | ForEach-Object { $_.BlockDeviceMappings | ForEach-Object { $volumeIds += $_.VolumeId } } }
$volumeIds = $volumeIds | Select-Object -Unique
Emit ""

# --- 2. Volume specs ---
Emit "----- [2] EBS VOLUME SPECIFICATIONS -----"
if ($volumeIds.Count -gt 0) {
    $volTable = aws ec2 describe-volumes --region $Region --volume-ids $volumeIds `
        --query "Volumes[*].{VolumeId:VolumeId,Size:Size,VolumeType:VolumeType,State:State,Device:Attachments[0].Device}" `
        --output table --no-cli-pager 2>&1
    $volTable | ForEach-Object { Emit $_ }
}
else {
    Emit "No EBS volumes found."
}
Emit ""

# --- 3. Live disk usage (df -h) via SSM ---
Emit "----- [3] LIVE DISK USAGE (df -h) VIA SSM -----"
Invoke-SsmCommand -CommandsJson '{"commands":["df -h"]}' -Label "df -h"
Emit ""

# --- 4. Block device mapping (lsblk) via SSM ---
Emit "----- [4] BLOCK DEVICE MAPPING (lsblk) VIA SSM -----"
Invoke-SsmCommand -CommandsJson '{"commands":["lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,FSTYPE"]}' -Label "lsblk"
Emit ""
Emit "================================================================"
Emit "END OF REPORT"
Emit "================================================================"

# --- Save proof file ---
if (-not $NoProof) {
    $out | Out-File -FilePath $ProofFile -Encoding utf8
    Emit ""
    Emit "Proof saved to: $ProofFile"
}

# --- Keep terminal open on normal completion ---
if (-not $NoPause) {
    Write-Host ""
    Read-Host "Press Enter to close..."
}
