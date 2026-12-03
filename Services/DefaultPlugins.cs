using System.IO;
using System.Reflection;

namespace CloudOpsRunner.Services;

/// <summary>A plugin shipped inside the exe: folder name, plugin.json text, and the embedded script file name.</summary>
public sealed record BuiltInPlugin(string Folder, string ScriptFile, string ManifestJson);

/// <summary>Plugins shipped with the app. The .ps1 files are embedded resources (scripts\*.ps1 in the project).</summary>
public static class DefaultPlugins
{
    /// <summary>Bump when the built-in set or the scripts change, so existing installs receive them once.</summary>
    public const int SeedVersion = 3;

    public static IReadOnlyList<BuiltInPlugin> All { get; } = new List<BuiltInPlugin>
    {
        new("aws-change-audit", "aws_change_audit_manual_activation.ps1", """
        {
          "name": "AWS Change Audit (weekly, manual run)",
          "description": "Runs the weekly AWS change-audit report now: who changed what in the last 7 days. Without 'Dry run' it sends the real report email and saves a CSV in S3. The script explains itself and waits for Enter before it starts.",
          "script": "aws_change_audit_manual_activation.ps1",
          "parameters": [
            { "name": "DryRun", "label": "Dry run (print report here, no email, no CSV)", "type": "checkbox", "default": true },
            { "name": "NoCsv", "label": "Real run without saving the CSV", "type": "checkbox", "default": false },
            { "name": "At", "label": "Run time in UTC, e.g. 2026-11-24T01:00:00Z (blank = now)", "type": "text", "default": "" },
            { "name": "FunctionName", "label": "Lambda function name", "type": "text", "default": "aws-change-audit-weekly" },
            { "name": "Region", "label": "Region", "type": "text", "default": "ap-southeast-1" },
            { "name": "ReportTopic", "label": "Report SNS topic", "type": "text", "default": "aws-change-audit-weekly" }
          ]
        }
        """),

        new("aws-cost-audit", "aws_cost_audit_manual_activation.ps1", """
        {
          "name": "AWS Cost Audit (monthly, manual run)",
          "description": "Runs the monthly AWS cost audit now: total cost, month-over-month change, and wasted resources. Without 'Dry run' it emails the summary and saves the report in S3. Read-only on AWS resources.",
          "script": "aws_cost_audit_manual_activation.ps1",
          "parameters": [
            { "name": "DryRun", "label": "Dry run (print email text here, nothing sent)", "type": "checkbox", "default": true },
            { "name": "Month", "label": "Month YYYY-MM (blank = last closed month)", "type": "text", "default": "" },
            { "name": "FunctionName", "label": "Lambda function name", "type": "text", "default": "aws-monthly-cost-audit" },
            { "name": "Region", "label": "Region", "type": "text", "default": "ap-southeast-1" },
            { "name": "ReportTopic", "label": "Report SNS topic", "type": "text", "default": "aws-monthly-cost-audit" }
          ]
        }
        """),

        new("aws-sec-audit", "aws_sec_audit_manual_activation.ps1", """
        {
          "name": "AWS Security Audit (monthly, manual run)",
          "description": "Starts the monthly AWS security audit CodeBuild job now. The scan runs in AWS (about 15-20 min) and the report is emailed. Read-only. There is no dry run: Run starts the real job.",
          "script": "aws_sec_audit_manual_activation.ps1",
          "parameters": [
            { "name": "Regions", "label": "Regions, comma-separated (blank = job default: 3 regions)", "type": "text", "default": "" },
            { "name": "Project", "label": "CodeBuild project", "type": "text", "default": "aws-monthly-security-audit" },
            { "name": "Region", "label": "Region of the CodeBuild project", "type": "text", "default": "ap-southeast-1" }
          ]
        }
        """),

        new("ec2-cost-check", "check-ec2-cost.ps1", """
        {
          "name": "EC2 + EBS Cost Check",
          "description": "Shows the real monthly cost of EC2 instance(s) and their EBS disks from Cost Explorer. Writes a CSV and a proof file. Blank fields are not passed, so the script asks for them.",
          "script": "check-ec2-cost.ps1",
          "parameters": [
            { "name": "InstanceId", "label": "Instance ID(s), comma-separated", "type": "text", "default": "" },
            { "name": "Month", "label": "Month(s), e.g. 8,9,10 or 2026-08", "type": "text", "default": "" },
            { "name": "Year", "label": "Year (blank = script asks)", "type": "text", "default": "" },
            { "name": "Region", "label": "Region (blank = script asks)", "type": "text", "default": "" },
            { "name": "OutCsv", "label": "Output CSV path (blank = script default)", "type": "text", "default": "" },
            { "name": "NoProof", "label": "Skip proof file", "type": "checkbox", "default": false },
            { "name": "NoPause", "label": "No pause at end", "type": "checkbox", "default": false }
          ]
        }
        """),

        new("ec2-disk-check", "check-ec2-disk.ps1", """
        {
          "name": "EC2 Disk Check",
          "description": "Shows disk usage of an EC2 instance (df -h, lsblk via SSM) and its EBS volumes. Read-only. Blank fields are not passed, so the script asks for them.",
          "script": "check-ec2-disk.ps1",
          "parameters": [
            { "name": "InstanceId", "label": "Instance ID (e.g. i-0123...)", "type": "text", "default": "" },
            { "name": "Region", "label": "Region (blank = script asks)", "type": "text", "default": "" },
            { "name": "NoProof", "label": "Skip proof file", "type": "checkbox", "default": false },
            { "name": "NoPause", "label": "No pause at end", "type": "checkbox", "default": false }
          ]
        }
        """)
    };

    /// <summary>Reads an embedded script (logical name scripts.&lt;file&gt;).</summary>
    public static byte[] ReadScript(string scriptFile)
    {
        using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("scripts." + scriptFile)
            ?? throw new FileNotFoundException("Embedded script missing: " + scriptFile);
        using var buffer = new MemoryStream();
        stream.CopyTo(buffer);
        return buffer.ToArray();
    }
}
