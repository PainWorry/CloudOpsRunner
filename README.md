# CloudOps Runner

A small Windows desktop app (WPF, .NET 8) that turns PowerShell `.ps1` scripts into point-and-click tools. Each script gets a form built from a `plugin.json` manifest. The app runs the script, streams its output, and lets you answer its prompts. Built for day-to-day AWS operations: audits, cost checks, and EC2 disk checks, run by people who do not want to type long command lines.

![CloudOps Runner running the EC2 Disk Check in Inline mode](docs/screenshot.png)

*The account ID and ARN in the screenshot are placeholders.*

## Features

- **Plugin manifests.** A `plugin.json` per script describes text boxes, dropdowns and checkboxes. The app builds the form and maps each field to a script parameter.
- **Two run modes.** *Inline* streams stdout/stderr into the output box and sends your answers to `Read-Host` prompts. *Console* runs the script in its own PowerShell window.
- **Safety gate.** Each built-in script explains what it will do, checks the AWS CLI and credentials (`aws sts get-caller-identity`), then shows the AWS account, the target and the MODE. A real run (one that sends email or starts a job) needs you to type `RUN`. Enter alone cancels.
- **No type-ahead.** The input box stays locked until the script prints something, so an early Enter cannot answer a prompt that has not appeared yet.
- **Stop.** Kills the script and all its child processes (`Process.Kill(entireProcessTree: true)`).
- **Add your own script** with the big **+** button.
- **Dark theme,** including a dark title bar on Windows 10 20H1+ and Windows 11.

## Built-in scripts

The exe embeds these scripts (`scripts\*.ps1`). On first start it writes each one, with its `plugin.json`, into `%LocalAppData%\CloudOpsRunner\plugins\`.

| Plugin | Script | What it does |
|---|---|---|
| AWS Change Audit | aws_change_audit_manual_activation.ps1 | Runs the weekly change-audit Lambda by hand. Dry run prints the report; real run emails it and saves a CSV in S3. |
| AWS Cost Audit | aws_cost_audit_manual_activation.ps1 | Runs the monthly cost-audit Lambda by hand. Dry run prints the email text; real run emails it and saves the report in S3. |
| AWS Security Audit | aws_sec_audit_manual_activation.ps1 | Starts the monthly security-audit CodeBuild job. No dry run: typing RUN starts the real job. |
| EC2 + EBS Cost Check | check-ec2-cost.ps1 | Shows EC2 and EBS cost per instance and month from Cost Explorer. Read-only. |
| EC2 Disk Check | check-ec2-disk.ps1 | Shows `df -h` and `lsblk` (via SSM Run Command) and the attached EBS volumes. Read-only. |

The audit scripts expect the matching Lambda functions, SNS topics and CodeBuild project to exist in your account. Change the names in each script's `param(...)` block to match your setup.

One more internal script, visible in the screenshot, is not part of this repository.

## plugin.json

```json
{
  "name": "My Plugin",
  "description": "What it does",
  "script": "my-script.ps1",
  "parameters": [
    { "name": "Who", "label": "Who", "type": "text", "default": "world" },
    { "name": "Color", "label": "Color", "type": "dropdown", "default": "green", "options": ["green", "red"] },
    { "name": "Loud", "label": "Shout", "type": "checkbox", "default": false }
  ]
}
```

- `name` is the PowerShell parameter name without `-`.
- `script` is relative to the plugin folder, or an absolute path.
- Text and dropdown values are passed as `-Name value` only when not blank.
- Checkboxes pass `-Name` only when ticked.
- Blank fields are not passed, so the script's own defaults or `Read-Host` prompts still run.
- Text values that start with `-` are refused, because PowerShell would read them as another parameter.

`samples\` has two test plugins: `hello-params` (all field types) and `ask-name` (a `Read-Host` prompt).

## How the safety gate works

Each built-in script has a start block right after `param(...)`:

1. Prints the objective and what the script will do.
2. Checks the AWS CLI and runs `aws sts get-caller-identity`. If credentials are missing or expired, it tells you to run `aws configure` (or `aws sso login --profile <name>`) and exits with code 1.
3. Prints the AWS account, the target and the MODE:
   - **DRY RUN / READ-ONLY:** press Enter to start, or type N to cancel.
   - **REAL RUN:** type `RUN` and press Enter. Anything else cancels.

The questions are skipped when `CODEBUILD_BUILD_ID` is set, when PowerShell runs with `-NonInteractive`, or when `CLOUDOPS_NO_CONFIRM=1`, so scheduled runs never hang. CloudOps Runner removes `CODEBUILD_BUILD_ID` and `CLOUDOPS_NO_CONFIRM` from the script's environment, so these skips never apply inside the app.

The app sets `CLOUDOPS_RUNNER=1` for every script. The built-in scripts then skip their own "Press Enter to close" pause and switch console I/O to UTF-8.

## Adding your own script

The **+** button creates `plugins\user-<name>\plugin.json` that points at the chosen `.ps1` (no copy). Edit that `plugin.json` to add fields.

- Network (UNC) paths are refused.
- A script downloaded from the internet or an email (it has a `Zone.Identifier` mark) needs a Yes first, because the app starts scripts with `-ExecutionPolicy Bypass`.
- Where Group Policy enforces `AllSigned`, unsigned scripts will not run.

## Build

Needs the .NET 8 SDK on Windows.

```powershell
dotnet build -c Release
```

Single-file exe (needs the .NET 8 Desktop Runtime on the target PC):

```powershell
dotnet publish -c Release -r win-x64 -p:PublishSingleFile=true --self-contained false --source https://api.nuget.org/v3/index.json
```

Output: `bin\Release\net8.0-windows\win-x64\publish\CloudOpsRunner.exe`.

## Notes and limits

- Host: `pwsh.exe` if on PATH, otherwise `powershell.exe`.
- **Stop** ends only the local script. AWS work it already started (a report email, a CodeBuild job, an SSM command) keeps running. Check it in the AWS console.
- The seed marker `plugins\.seeded-v3` stops re-seeding, so your edits stay. Delete it to restore the built-ins; changed files are kept as `.bak`.
- The EC2 checks write proof files next to the script, inside the plugin folder.
- No credentials are stored by the app. Scripts use your normal AWS CLI profile.
