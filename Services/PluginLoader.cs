using System.IO;
using System.Text.Json;
using CloudOpsRunner.Models;

namespace CloudOpsRunner.Services;

/// <summary>Scans %LocalAppData%\CloudOpsRunner\plugins for plugin folders.</summary>
public static class PluginLoader
{
    public static string PluginsRoot { get; } = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "CloudOpsRunner", "plugins");

    /// <summary>Set when seeding the built-ins failed on the last Scan; null when it worked.</summary>
    public static string? SeedError { get; private set; }

    /// <summary>
    /// Writes the built-in plugins (plugin.json + embedded .ps1) once per DefaultPlugins.SeedVersion.
    /// A built-in file that already exists with different content is kept as &lt;file&gt;.bak first.
    /// The marker file .seeded-v{N} stops re-seeding, so user edits after that are kept.
    /// </summary>
    public static void SeedIfFirstRun()
    {
        Directory.CreateDirectory(PluginsRoot);
        var marker = Path.Combine(PluginsRoot, $".seeded-v{DefaultPlugins.SeedVersion}");
        if (File.Exists(marker)) return;

        foreach (var plugin in DefaultPlugins.All)
        {
            var dir = Path.Combine(PluginsRoot, plugin.Folder);
            Directory.CreateDirectory(dir);

            WriteWithBackup(Path.Combine(dir, "plugin.json"), System.Text.Encoding.UTF8.GetBytes(plugin.ManifestJson));
            WriteWithBackup(Path.Combine(dir, plugin.ScriptFile), DefaultPlugins.ReadScript(plugin.ScriptFile));
        }

        File.WriteAllText(marker,
            "Built-in plugins seeded. Delete this file to restore the built-in scripts and plugin.json files.\r\n");
    }

    private static void WriteWithBackup(string path, byte[] content)
    {
        if (File.Exists(path))
        {
            var current = File.ReadAllBytes(path);
            if (current.AsSpan().SequenceEqual(content)) return;
            File.Copy(path, path + ".bak", overwrite: true);
        }
        File.WriteAllBytes(path, content);
    }

    /// <summary>Why a script path is refused, or null when it may be used.</summary>
    public static string? RejectReason(string scriptPath)
    {
        if (scriptPath.StartsWith(@"\\", StringComparison.Ordinal) || scriptPath.StartsWith("//", StringComparison.Ordinal))
            return "Network (UNC) script paths are not allowed. Copy the script to a local folder first.";
        return null;
    }

    /// <summary>True when the file carries a Mark-of-the-Web (downloaded from the internet or an email).</summary>
    public static bool HasMarkOfTheWeb(string scriptPath)
    {
        try { return File.Exists(scriptPath + ":Zone.Identifier"); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or NotSupportedException) { return false; }
    }

    /// <summary>
    /// Creates a plugin folder "user-&lt;name&gt;" that points at an existing .ps1 (no copy). Returns the new folder.
    /// The prefix keeps user folders apart from built-in folder names.
    /// </summary>
    public static string AddScript(string scriptPath)
    {
        var reject = RejectReason(scriptPath);
        if (reject is not null) throw new InvalidOperationException(reject);

        Directory.CreateDirectory(PluginsRoot);
        var baseName = Path.GetFileNameWithoutExtension(scriptPath);
        var folder = baseName;
        foreach (var c in Path.GetInvalidFileNameChars()) folder = folder.Replace(c, '_');
        if (string.IsNullOrWhiteSpace(folder)) folder = "script";
        folder = "user-" + folder;

        var dir = Path.Combine(PluginsRoot, folder);
        for (var n = 2; Directory.Exists(dir); n++)
            dir = Path.Combine(PluginsRoot, $"{folder}-{n}");
        Directory.CreateDirectory(dir);

        var manifest = new PluginManifest
        {
            Name = baseName,
            Description = "User-added script. Edit plugin.json to add parameters.",
            Script = scriptPath,
            Parameters = new List<PluginParameter>()
        };
        File.WriteAllText(Path.Combine(dir, "plugin.json"),
            JsonSerializer.Serialize(manifest, new JsonSerializerOptions { WriteIndented = true }));
        return dir;
    }

    public static List<LoadedPlugin> Scan()
    {
        // A seeding failure (locked file, read-only folder) must not stop the app from starting.
        try
        {
            SeedIfFirstRun();
            SeedError = null;
        }
        catch (Exception ex)
        {
            SeedError = "Built-in scripts could not be written: " + ex.Message;
        }

        var result = new List<LoadedPlugin>();
        if (!Directory.Exists(PluginsRoot)) return result;

        foreach (var dir in Directory.GetDirectories(PluginsRoot).OrderBy(d => d, StringComparer.OrdinalIgnoreCase))
        {
            var plugin = new LoadedPlugin
            {
                FolderPath = dir,
                Manifest = new PluginManifest { Name = Path.GetFileName(dir) }
            };

            try
            {
                var json = File.ReadAllText(Path.Combine(dir, "plugin.json"));
                var options = new JsonSerializerOptions
                {
                    PropertyNameCaseInsensitive = true,
                    ReadCommentHandling = JsonCommentHandling.Skip,
                    AllowTrailingCommas = true
                };
                var manifest = JsonSerializer.Deserialize<PluginManifest>(json, options)
                    ?? throw new InvalidDataException("plugin.json is empty.");
                manifest.Parameters ??= new List<PluginParameter>();
                plugin.Manifest = manifest;

                if (string.IsNullOrWhiteSpace(manifest.Script))
                    throw new InvalidDataException("plugin.json has no \"script\".");

                foreach (var p in manifest.Parameters)
                {
                    var problem = p.ValidateDefault();
                    if (problem is not null) throw new InvalidDataException(problem);
                }

                // Relative to the plugin folder, or an absolute path if rooted.
                plugin.ScriptPath = Path.IsPathRooted(manifest.Script)
                    ? manifest.Script
                    : Path.GetFullPath(Path.Combine(dir, manifest.Script));

                plugin.Error = RejectReason(plugin.ScriptPath)
                    ?? (File.Exists(plugin.ScriptPath) ? null : "Script not found: " + plugin.ScriptPath);
            }
            catch (Exception ex)
            {
                plugin.Error = ex.Message;
            }

            result.Add(plugin);
        }

        return result;
    }
}
