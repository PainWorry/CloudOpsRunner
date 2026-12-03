using System.IO;
using System.Text.Json;

namespace CloudOpsRunner.Models;

/// <summary>Parsed plugin.json.</summary>
public class PluginManifest
{
    public string Name { get; set; } = "";
    public string Description { get; set; } = "";
    public string Script { get; set; } = "";
    public List<PluginParameter>? Parameters { get; set; }
}

/// <summary>One entry of plugin.json "parameters".</summary>
public class PluginParameter
{
    public string Name { get; set; } = "";
    public string Label { get; set; } = "";
    public string Type { get; set; } = "text";
    public JsonElement Default { get; set; }
    public List<string>? Options { get; set; }

    public string DefaultText =>
        Default.ValueKind == JsonValueKind.String ? Default.GetString() ?? "" : "";

    /// <summary>
    /// Checkbox default. Accepts true, "true" or "1". A DryRun box with no default starts ticked (safe side).
    /// </summary>
    public bool DefaultBool => Default.ValueKind switch
    {
        JsonValueKind.True => true,
        JsonValueKind.String => Default.GetString()?.Trim() is { } s
                                && (s.Equals("true", StringComparison.OrdinalIgnoreCase) || s == "1"),
        JsonValueKind.Number => Default.TryGetInt32(out var n) && n == 1,
        JsonValueKind.Undefined or JsonValueKind.Null => IsDryRun,
        _ => false
    };

    public bool IsDryRun => (Name ?? "").Equals("DryRun", StringComparison.OrdinalIgnoreCase);

    /// <summary>Null when the default suits the parameter type, else the reason it does not.</summary>
    public string? ValidateDefault()
    {
        if (string.IsNullOrWhiteSpace(Name)) return "A parameter has no \"name\".";
        if (!(Type ?? "text").Equals("checkbox", StringComparison.OrdinalIgnoreCase)) return null;

        var ok = Default.ValueKind switch
        {
            JsonValueKind.True or JsonValueKind.False or JsonValueKind.Undefined or JsonValueKind.Null => true,
            JsonValueKind.String => Default.GetString()?.Trim().ToLowerInvariant() is "true" or "false" or "1" or "0",
            JsonValueKind.Number => Default.TryGetInt32(out var n) && n is 0 or 1,
            _ => false
        };
        return ok ? null : $"Checkbox \"{Name}\" has an invalid default: {Default.GetRawText()} (use true or false).";
    }
}

/// <summary>A plugin folder found on disk. Error is set when it could not be loaded.</summary>
public class LoadedPlugin
{
    public string FolderPath { get; set; } = "";
    public string ScriptPath { get; set; } = "";
    public string? Error { get; set; }
    public PluginManifest Manifest { get; set; } = new();

    public string DisplayName
    {
        get
        {
            var name = string.IsNullOrWhiteSpace(Manifest.Name) ? Path.GetFileName(FolderPath) : Manifest.Name;
            return Error is null ? name : name + "  [error]";
        }
    }
}
