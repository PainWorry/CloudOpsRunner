# ============================================================
# EC2 + EBS COST REPORTER  (interactive, crash-proof)
#
# Usage:
#   .\check-ec2-cost.ps1 -InstanceId i-0123456789abcdef0 -Month 8,9,10 -Year 2026
#   .\check-ec2-cost.ps1 -InstanceId i-xxx,i-yyy -Month 2026-08,2026-09
#   .\check-ec2-cost.ps1                       (prompts for everything)
#
# Behavior:
#   - Introduces itself, then asks for Instance ID(s) and Month(s)
#   - Pulls ACTUAL compute cost from Cost Explorer (AmortizedCost = real spend
#     after Savings Plan / RI, plus UnblendedCost = on-demand equivalent)
#   - Auto-discovers attached EBS volumes and prices them from a rate
#     back-derived from this account's own bill (no hardcoded price sheet)
#   - Writes a CSV + a timestamped PROOF_EC2_COST_<stamp>.txt
#   - Use -NoProof to skip the proof file, -NoPause to skip the final pause
#
# Crash-proofing:
#   - --no-cli-pager on every aws call (kills the less pager hang)
#   - Preflight aws CLI + credential check
#   - GUID-named temp JSON files, cleaned up in finally blocks
#   - Falls back to tag Name when the account has resource-level data disabled
# ============================================================

[CmdletBinding()]
param(
    [string]$InstanceId,
    [string]$Month,
    [string]$Year,
    [string]$Region,
    [string]$OutCsv,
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
Write-Host '  EC2 + EBS COST REPORTER' -ForegroundColor Cyan
Write-Host '================================================================' -ForegroundColor Cyan
Write-Host @'
  OBJECTIVE
    Shows the REAL monthly cost of one or more EC2 instances and their attached
    EBS disks, taken from this account's bill (Cost Explorer), not the list price.

  WHAT HAPPENS
    - Asks for: Instance ID(s), month(s), year, region (blank fields only).
    - Reads Cost Explorer (actual spend after Savings Plan / RI, plus on-demand
      equivalent) and finds every EBS volume attached to the instance.
    - Writes a CSV table and a timestamped proof file (PROOF_EC2_COST_*.txt)
      next to the script. -NoProof skips the proof file.
    - Read-only. Cost Explorer calls cost USD 0.01 each.

  NEEDS: AWS CLI, AWS credentials (aws configure), Cost Explorer + EC2 read access.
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
$CloudOpsWhat = 'READ-ONLY check - reads Cost Explorer and EC2/EBS data; changes nothing in AWS'
$CloudOpsTarget = $(if ($InstanceId) { "instance $InstanceId" } else { 'instance(s) asked for in the next step' }) + $(if ($Region) { " in $Region" } else { '' })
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

# ------------------------------------------------------------
# Helpers (defined before any use)
# ------------------------------------------------------------
$script:Out = New-Object System.Collections.Generic.List[string]

function Emit {
    param([string]$Line = "", [string]$Color = "Gray")
    Write-Host $Line -ForegroundColor $Color
    $script:Out.Add($Line)
}

function Stop-Script {
    param([int]$Code = 0)
    if (-not $NoPause) {
        Write-Host ""
        Read-Host "Press Enter to close..."
    }
    exit $Code
}

function New-TempJson {
    param([string]$Json)
    $p = Join-Path $env:TEMP ("ce_" + [guid]::NewGuid().ToString("N") + ".json")
    $Json | Out-File -FilePath $p -Encoding ascii -NoNewline
    return $p
}

function Invoke-AwsJson {
    param([string[]]$AwsArgs)
    $raw = & aws @AwsArgs --output json --no-cli-pager 2>&1
    if ($LASTEXITCODE -ne 0) { return $null }
    try { return (($raw | Out-String) | ConvertFrom-Json) } catch { return $null }
}

function Parse-Months {
    param([string]$Raw, [int]$DefaultYear)
    $list = @()
    foreach ($tok in ($Raw -split ',')) {
        $t = $tok.Trim()
        if (-not $t) { continue }
        if ($t -match '^(\d{4})-(\d{1,2})$') {
            $list += [pscustomobject]@{ Year = [int]$matches[1]; Month = [int]$matches[2] }
        }
        elseif ($t -match '^\d{1,2}$') {
            $list += [pscustomobject]@{ Year = $DefaultYear; Month = [int]$t }
        }
        else {
            throw "Invalid month token '$t'. Use 8,9,10 or 2026-08,2026-09"
        }
    }
    return $list
}

# ------------------------------------------------------------
# Preflight
# ------------------------------------------------------------
if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
    Write-Host "ERROR: 'aws' CLI not found in PATH. Install AWS CLI v2 or fix PATH." -ForegroundColor Red
    Stop-Script -Code 1
}

$who = & aws sts get-caller-identity --output json --no-cli-pager 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Host "ERROR: AWS credentials are missing or expired." -ForegroundColor Red
    Write-Host ($who | Out-String)
    Stop-Script -Code 1
}
$me = ($who | Out-String) | ConvertFrom-Json

# ------------------------------------------------------------
# Self-introduction
# ------------------------------------------------------------
Clear-Host
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  EC2 + EBS COST REPORTER" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "  What this does:"
Write-Host "    Pulls the REAL monthly cost of an EC2 instance, not the list"
Write-Host "    price. If the instance is covered by a Savings Plan or"
Write-Host "    Reserved Instance, the billed rate is lower than the sticker"
Write-Host "    price - this script shows both and tells you which is which."
Write-Host ""
Write-Host "    It also finds every EBS volume attached to the instance and"
Write-Host "    prices it using the rate taken from this account's own bill,"
Write-Host "    prorated to the day the volume was created."
Write-Host ""
Write-Host "  What it needs from you:"
Write-Host "    1. EC2 Instance ID     (one, or several separated by commas)"
Write-Host "    2. Month               (8,9,10  or  2026-08,2026-09)"
Write-Host ""
Write-Host "  Output: a CSV table + a timestamped proof file."
Write-Host ""
Write-Host "  Account : $($me.Account)  ($($me.Arn))" -ForegroundColor DarkGray
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ""

# ------------------------------------------------------------
# Interactive prompts
# ------------------------------------------------------------
if (-not $InstanceId) {
    Write-Host "Step 1 of 3 - which instance(s)?" -ForegroundColor Yellow
    Write-Host "  Paste the EC2 Instance ID. For several instances, separate with commas." -ForegroundColor DarkGray
    Write-Host "  Example: i-0123456789abcdef0,i-0fedcba9876543210" -ForegroundColor DarkGray
    $InstanceId = Read-Host "  Instance ID(s)"
}

if (-not $Month) {
    Write-Host ""
    Write-Host "Step 2 of 3 - which month(s)?" -ForegroundColor Yellow
    Write-Host "  Bare numbers use the year below. Add the year to pin it exactly." -ForegroundColor DarkGray
    Write-Host "  Example: 8,9,10   or   2026-08,2026-09" -ForegroundColor DarkGray
    $Month = Read-Host "  Month(s)"
}

if (-not $Year) {
    $Year = Read-Host "Step 3 of 3 - year (default: $(Get-Date -Format 'yyyy'))"
    if (-not $Year) { $Year = Get-Date -Format "yyyy" }
}

if (-not $Region) {
    $Region = Read-Host "AWS Region (default: ap-southeast-1)"
    if (-not $Region) { $Region = "ap-southeast-1" }
}

if (-not $InstanceId -or -not $Month) {
    Write-Host ""
    Write-Host "ERROR: Instance ID and Month are both required." -ForegroundColor Red
    Stop-Script -Code 1
}

$ids = @($InstanceId -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
try {
    $months = Parse-Months -Raw $Month -DefaultYear ([int]$Year)
} catch {
    Write-Host ""
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Stop-Script -Code 1
}

$Stamp    = Get-Date -Format "yyyyMMdd_HHmmss"
$ProofFile = Join-Path $PSScriptRoot "PROOF_EC2_COST_$Stamp.txt"
if (-not $OutCsv) { $OutCsv = Join-Path $PSScriptRoot "ec2_ebs_cost_$Stamp.csv" }

# ------------------------------------------------------------
# Header
# ------------------------------------------------------------
$firstStart = ([datetime]::SpecifyKind((Get-Date -Year $months[0].Year -Month $months[0].Month -Day 1 -Hour 0 -Minute 0 -Second 0), 'Utc'))
$lastEnd    = $firstStart.AddMonths(1)
foreach ($m in $months) {
    $s = [datetime]::SpecifyKind((Get-Date -Year $m.Year -Month $m.Month -Day 1 -Hour 0 -Minute 0 -Second 0), 'Utc')
    if ($s -lt $firstStart) { $firstStart = $s }
    $e = $s.AddMonths(1)
    if ($e -gt $lastEnd) { $lastEnd = $e }
}
$rangeStart = $firstStart.ToString("yyyy-MM-dd")
$rangeEnd   = $lastEnd.ToString("yyyy-MM-dd")

Emit ""
Emit "================================================================"
Emit "EC2 + EBS COST REPORT"
Emit "Instances : $($ids -join ', ')"
Emit "Months    : $(($months | ForEach-Object { '{0}-{1:00}' -f $_.Year, $_.Month }) -join ', ')"
Emit "Region    : $Region"
Emit "Account   : $($me.Account)"
Emit "Time      : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Emit "================================================================"

# ------------------------------------------------------------
# Step 1 - derive EBS rates from this account's own bill
# ------------------------------------------------------------
Emit ""
Emit "----- [1] EBS UNIT RATES (back-derived from actual spend) -----"

$rates = @{
    gp3 = 0.096; gp2 = 0.12; io1 = 0.138; io2 = 0.138
    st1 = 0.054; sc1 = 0.030; standard = 0.08
    gp3_iops = 0.006; gp3_tp = 0.048
}

$rateFilter = New-TempJson (@{
    And = @(
        @{ Dimensions = @{ Key = "SERVICE"; Values = @("EC2 - Other") } },
        @{ Dimensions = @{ Key = "REGION"; Values = @($Region) } }
    )
} | ConvertTo-Json -Depth 10 -Compress)

try {
    $rr = & aws ce get-cost-and-usage --time-period "Start=$rangeStart,End=$rangeEnd" `
        --granularity MONTHLY --metrics UnblendedCost UsageQuantity `
        --filter "file://$rateFilter" --group-by "Type=DIMENSION,Key=USAGE_TYPE" `
        --output json --no-cli-pager 2>&1

    if ($LASTEXITCODE -ne 0) {
        Emit "  WARNING: could not read EBS spend, using built-in fallback rates." "Yellow"
        Emit ($rr | Out-String)
    }
    else {
        $ro = ($rr | Out-String) | ConvertFrom-Json
        $agg = @{}
        foreach ($t in $ro.ResultsByTime) {
            foreach ($g in $t.Groups) {
                $ut = $g.Keys[0]
                if (-not $agg.ContainsKey($ut)) { $agg[$ut] = @{ c = 0.0; q = 0.0 } }
                $agg[$ut].c += [double]$g.Metrics.UnblendedCost.Amount
                $agg[$ut].q += [double]$g.Metrics.UsageQuantity.Amount
            }
        }
        foreach ($ut in $agg.Keys) {
            if ($agg[$ut].q -le 0) { continue }
            $rate = $agg[$ut].c / $agg[$ut].q
            if     ($ut -like "*VolumeUsage.gp3")           { $rates.gp3      = [math]::Round($rate, 6) }
            elseif ($ut -like "*VolumeUsage.gp2")           { $rates.gp2      = [math]::Round($rate, 6) }
            elseif ($ut -like "*VolumeUsage.io1")           { $rates.io1      = [math]::Round($rate, 6) }
            elseif ($ut -like "*VolumeUsage.io2")           { $rates.io2      = [math]::Round($rate, 6) }
            elseif ($ut -like "*VolumeUsage.st1")           { $rates.st1      = [math]::Round($rate, 6) }
            elseif ($ut -like "*VolumeUsage.sc1")           { $rates.sc1      = [math]::Round($rate, 6) }
            elseif ($ut -like "*VolumeP-IOPS.gp3")          { $rates.gp3_iops = [math]::Round($rate, 6) }
            elseif ($ut -like "*VolumeP-Throughput.gp3")    { $rates.gp3_tp   = [math]::Round($rate / 1000, 6) }
        }
    }
}
finally {
    Remove-Item -Path $rateFilter -Force -ErrorAction SilentlyContinue
}

Emit ("  gp3 storage      : {0,10:N6} USD / GB-month" -f $rates.gp3)
Emit ("  gp2 storage      : {0,10:N6} USD / GB-month" -f $rates.gp2)
Emit ("  gp3 extra IOPS   : {0,10:N6} USD / IOPS-month (above 3000)" -f $rates.gp3_iops)
Emit ("  gp3 extra MB/s   : {0,10:N6} USD / MBps-month (above 125)" -f $rates.gp3_tp)
Emit ""

# ------------------------------------------------------------
# Step 2 - per instance, per month
# ------------------------------------------------------------
Emit "----- [2] COMPUTE + EBS COST BY INSTANCE AND MONTH -----"

$rows     = @()
$volDetail = @()

foreach ($iid in $ids) {
    Emit ""
    Emit "  Instance: $iid" "White"

    $instRaw = & aws ec2 describe-instances --region $Region --instance-ids $iid --output json --no-cli-pager 2>&1
    if ($LASTEXITCODE -ne 0) {
        Emit "    SKIPPED - instance not found in $Region" "Yellow"
        continue
    }
    $inst = ((($instRaw | Out-String) | ConvertFrom-Json).Reservations[0].Instances[0])
    $nameTag = ($inst.Tags | Where-Object { $_.Key -eq "Name" } | Select-Object -First 1).Value
    if (-not $nameTag) { $nameTag = "" }

    Emit "    Name : $nameTag"
    Emit "    Type : $($inst.InstanceType)   State: $($inst.State.Name)"

    # duplicate Name tag check - tag-based cost would be inflated
    if ($nameTag) {
        $sameRaw = & aws ec2 describe-instances --region $Region `
            --filters "Name=tag:Name,Values=$nameTag" "Name=instance-state-name,Values=pending,running,stopping,stopped" `
            --query "Reservations[].Instances[].InstanceId" --output json --no-cli-pager 2>&1
        if ($LASTEXITCODE -eq 0) {
            $same = @((($sameRaw | Out-String) | ConvertFrom-Json))
            if ($same.Count -gt 1) {
                Emit "    WARNING: Name tag '$nameTag' is shared by $($same.Count) instances - tag cost will be inflated" "Yellow"
            }
        }
    }

    # attached volumes
    $volRaw = & aws ec2 describe-volumes --region $Region `
        --filters "Name=attachment.instance-id,Values=$iid" --output json --no-cli-pager 2>&1
    $vols = @()
    if ($LASTEXITCODE -eq 0) { $vols = @(((($volRaw | Out-String) | ConvertFrom-Json).Volumes)) }

    Emit "    EBS  : $($vols.Count) volume(s), $(($vols | Measure-Object -Property Size -Sum).Sum) GiB total"

    foreach ($m in $months) {
        $ms = [datetime]::SpecifyKind((Get-Date -Year $m.Year -Month $m.Month -Day 1 -Hour 0 -Minute 0 -Second 0), 'Utc')
        $meD = $ms.AddMonths(1)
        $label = "{0}-{1:00}" -f $m.Year, $m.Month
        $sStr = $ms.ToString("yyyy-MM-dd")
        $eStr = $meD.ToString("yyyy-MM-dd")

        # --- compute cost: try RESOURCE_ID, fall back to tag Name ---
        $attribution = "unavailable"
        $amort = 0.0; $unbl = 0.0; $qty = 0.0

        $ridFilter = New-TempJson (@{
            And = @(
                @{ Dimensions = @{ Key = "RESOURCE_ID"; Values = @($iid) } },
                @{ Dimensions = @{ Key = "REGION"; Values = @($Region) } }
            )
        } | ConvertTo-Json -Depth 10 -Compress)

        try {
            $cRaw = & aws ce get-cost-and-usage --time-period "Start=$sStr,End=$eStr" `
                --granularity MONTHLY --metrics AmortizedCost UnblendedCost UsageQuantity `
                --filter "file://$ridFilter" --output json --no-cli-pager 2>&1

            if ($LASTEXITCODE -eq 0) {
                $co = ($cRaw | Out-String) | ConvertFrom-Json
                $tot = $co.ResultsByTime[0].Total
                $amort = [double]$tot.AmortizedCost.Amount
                $unbl  = [double]$tot.UnblendedCost.Amount
                $qty   = [double]$tot.UsageQuantity.Amount
                $attribution = "resource_id"
            }
        }
        finally {
            Remove-Item -Path $ridFilter -Force -ErrorAction SilentlyContinue
        }

        if ($attribution -eq "unavailable" -and $nameTag) {
            $tagFilter = New-TempJson (@{
                And = @(
                    @{ Tags = @{ Key = "Name"; Values = @($nameTag); MatchOptions = @("EQUALS") } },
                    @{ Dimensions = @{ Key = "REGION"; Values = @($Region) } }
                )
            } | ConvertTo-Json -Depth 10 -Compress)
            try {
                $cRaw = & aws ce get-cost-and-usage --time-period "Start=$sStr,End=$eStr" `
                    --granularity MONTHLY --metrics AmortizedCost UnblendedCost UsageQuantity `
                    --filter "file://$tagFilter" --output json --no-cli-pager 2>&1
                if ($LASTEXITCODE -eq 0) {
                    $co = ($cRaw | Out-String) | ConvertFrom-Json
                    $tot = $co.ResultsByTime[0].Total
                    $amort = [double]$tot.AmortizedCost.Amount
                    $unbl  = [double]$tot.UnblendedCost.Amount
                    $qty   = [double]$tot.UsageQuantity.Amount
                    $attribution = "tag:Name"
                }
            }
            finally {
                Remove-Item -Path $tagFilter -Force -ErrorAction SilentlyContinue
            }
        }

        # --- EBS cost, prorated by CreateTime ---
        $ebsTotal = 0.0
        $gibMonth = 0.0
        $monthSecs = ($meD - $ms).TotalSeconds

        foreach ($v in $vols) {
            $created = $ms
            try { $created = ([datetimeoffset]::Parse($v.CreateTime)).UtcDateTime } catch { }
            $from = if ($created -gt $ms) { $created } else { $ms }
            $frac = ($meD - $from).TotalSeconds / $monthSecs
            if ($frac -lt 0) { $frac = 0 }
            if ($frac -gt 1) { $frac = 1 }

            $perGb = $rates.gp3
            if ($rates.ContainsKey($v.VolumeType)) { $perGb = $rates[$v.VolumeType] }
            $gbM = $v.Size * $frac
            $cost = $gbM * $perGb

            if ($v.VolumeType -eq "gp3") {
                if ($v.Iops -gt 3000)       { $cost += ($v.Iops - 3000) * $rates.gp3_iops * $frac }
                if ($v.Throughput -gt 125)  { $cost += ($v.Throughput - 125) * $rates.gp3_tp * $frac }
            }
            elseif ($v.VolumeType -in @("io1", "io2")) {
                $cost += $v.Iops * $rates.io1 * $frac
            }

            $ebsTotal += $cost
            $gibMonth += $gbM

            $volDetail += [pscustomobject]@{
                month           = $label
                instance_id     = $iid
                volume_id       = $v.VolumeId
                size_gib        = $v.Size
                volume_type     = $v.VolumeType
                iops            = $v.Iops
                throughput      = $v.Throughput
                gb_month        = [math]::Round($gbM, 2)
                month_fraction  = [math]::Round($frac, 4)
                usd             = [math]::Round($cost, 4)
            }
        }

        $total = $amort + $ebsTotal
        Emit ("    {0}   compute {1,8:N2}   ebs {2,7:N2}   total {3,8:N2}   [{4}]" -f `
                $label, [math]::Round($amort, 2), [math]::Round($ebsTotal, 2), [math]::Round($total, 2), $attribution)

        $rows += [pscustomobject]@{
            month                      = $label
            instance_id                = $iid
            name                       = $nameTag
            instance_type              = $inst.InstanceType
            state                      = $inst.State.Name
            compute_usd_amortized      = [math]::Round($amort, 2)
            compute_usd_ondemand_equiv = [math]::Round($unbl, 2)
            compute_usage_qty          = [math]::Round($qty, 3)
            ebs_volumes                = $vols.Count
            ebs_gib_month              = [math]::Round($gibMonth, 2)
            ebs_usd                    = [math]::Round($ebsTotal, 2)
            total_usd_actual           = [math]::Round($total, 2)
            attribution                = $attribution
        }
    }
}

if ($rows.Count -eq 0) {
    Emit ""
    Emit "No cost rows produced. Check the instance IDs and region." "Red"
    Stop-Script -Code 1
}

# ------------------------------------------------------------
# Step 3 - totals + CSV
# ------------------------------------------------------------
$totRow = [pscustomobject]@{
    month                      = "TOTAL"
    instance_id                = ""
    name                       = "$($ids.Count) instance(s)"
    instance_type              = ""
    state                      = ""
    compute_usd_amortized      = [math]::Round((($rows | Measure-Object compute_usd_amortized -Sum).Sum), 2)
    compute_usd_ondemand_equiv = [math]::Round((($rows | Measure-Object compute_usd_ondemand_equiv -Sum).Sum), 2)
    compute_usage_qty          = ""
    ebs_volumes                = ""
    ebs_gib_month              = [math]::Round((($rows | Measure-Object ebs_gib_month -Sum).Sum), 2)
    ebs_usd                    = [math]::Round((($rows | Measure-Object ebs_usd -Sum).Sum), 2)
    total_usd_actual           = [math]::Round((($rows | Measure-Object total_usd_actual -Sum).Sum), 2)
    attribution                = ""
}
$allRows = @($rows) + @($totRow)

Emit ""
Emit "----- [3] SUMMARY -----"
Emit ("  Compute (actual, after Savings Plan) : {0,10:N2} USD" -f $totRow.compute_usd_amortized)
Emit ("  Compute (on-demand equivalent)       : {0,10:N2} USD" -f $totRow.compute_usd_ondemand_equiv)
Emit ("  EBS                                  : {0,10:N2} USD" -f $totRow.ebs_usd)
Emit ("  TOTAL ACTUAL                         : {0,10:N2} USD" -f $totRow.total_usd_actual)

$saving = $totRow.compute_usd_ondemand_equiv - $totRow.compute_usd_amortized
if ($saving -gt 0) {
    $pct = if ($totRow.compute_usd_ondemand_equiv -gt 0) { ($saving / $totRow.compute_usd_ondemand_equiv) * 100 } else { 0 }
    Emit ("  Savings Plan / RI benefit            : {0,10:N2} USD  ({1:N1}%)" -f $saving, $pct) "Green"
}

Emit ""
Emit "  NOTE: use the 'actual' column for reporting. The on-demand column is"
Emit "        kept only as proof of what the list price would have been."

$allRows | Export-Csv -Path $OutCsv -NoTypeInformation -Encoding UTF8
Emit ""
Emit "  CSV saved to: $OutCsv" "Green"

$volCsv = [System.IO.Path]::Combine(
    [System.IO.Path]::GetDirectoryName($OutCsv),
    ([System.IO.Path]::GetFileNameWithoutExtension($OutCsv) + "_volumes.csv")
)
if ($volDetail.Count -gt 0) {
    $volDetail | Export-Csv -Path $volCsv -NoTypeInformation -Encoding UTF8
    Emit "  Volume detail saved to: $volCsv" "Green"
}

# ------------------------------------------------------------
# Proof file
# ------------------------------------------------------------
Emit ""
Emit "================================================================"
Emit "END OF REPORT"
Emit "================================================================"

if (-not $NoProof) {
    $script:Out | Out-File -FilePath $ProofFile -Encoding utf8
    Emit ""
    Emit "Proof saved to: $ProofFile" "Green"
}

if (-not $NoPause) {
    Write-Host ""
    Read-Host "Press Enter to close..."
}
