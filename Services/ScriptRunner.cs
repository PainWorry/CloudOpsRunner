using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace CloudOpsRunner.Services;

public enum RunMode
{
    /// <summary>Stdout/stderr streamed into the output box; stdin fed from the input box.</summary>
    Inline,
    /// <summary>Script runs in its own visible console window; output not captured.</summary>
    Console
}

/// <summary>Runs one PowerShell script at a time as a child process.</summary>
public sealed class ScriptRunner
{
    private static readonly Regex FlagToken = new("^-[A-Za-z_][A-Za-z0-9_]*$", RegexOptions.CultureInvariant);

    private Process? _process;
    private RunMode _mode;
    private volatile bool _stopRequested;

    /// <summary>Raw text chunks from stdout/stderr (may contain partial lines, e.g. prompts).</summary>
    public event Action<string>? OutputReceived;

    /// <summary>Exit code and whether the user pressed Stop. Raised on a worker thread.</summary>
    public event Action<int, bool>? Exited;

    public bool IsRunning
    {
        get
        {
            try { return _process is { HasExited: false }; }
            catch (InvalidOperationException) { return false; }
        }
    }

    /// <summary>pwsh.exe if on PATH, otherwise powershell.exe.</summary>
    public static string ResolveHost()
    {
        var path = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (var dir in path.Split(';', StringSplitOptions.RemoveEmptyEntries))
        {
            try
            {
                var candidate = Path.Combine(dir.Trim().Trim('"'), "pwsh.exe");
                if (File.Exists(candidate)) return candidate;
            }
            catch (ArgumentException) { }
        }
        return "powershell.exe";
    }

    public void Start(string scriptPath, IReadOnlyList<string> scriptArgs, RunMode mode)
    {
        if (IsRunning) throw new InvalidOperationException("A script is already running.");

        _mode = mode;
        _stopRequested = false;

        var psi = new ProcessStartInfo
        {
            FileName = ResolveHost(),
            UseShellExecute = false,
            WorkingDirectory = Path.GetDirectoryName(scriptPath) ?? Environment.CurrentDirectory
        };

        // Scripts see CLOUDOPS_RUNNER=1: they skip their own end pause and switch the console to UTF-8.
        // Variables that would bypass the start confirmation are never inherited from the user's environment.
        psi.Environment["CLOUDOPS_RUNNER"] = "1";
        psi.Environment.Remove("CLOUDOPS_NO_CONFIRM");
        psi.Environment.Remove("CODEBUILD_BUILD_ID");

        psi.ArgumentList.Add("-NoProfile");
        psi.ArgumentList.Add("-ExecutionPolicy");
        psi.ArgumentList.Add("Bypass");

        if (mode == RunMode.Console)
        {
            // Visible window. The wrapper keeps it open once, then exits with the script's real exit code.
            psi.CreateNoWindow = false;
            psi.ArgumentList.Add("-Command");
            psi.ArgumentList.Add(BuildConsoleCommand(scriptPath, scriptArgs));
        }
        else
        {
            var utf8 = new UTF8Encoding(false);
            psi.CreateNoWindow = true;
            psi.RedirectStandardInput = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.StandardInputEncoding = utf8;
            psi.StandardOutputEncoding = utf8;
            psi.StandardErrorEncoding = utf8;
            psi.ArgumentList.Add("-File");
            psi.ArgumentList.Add(scriptPath);
            foreach (var arg in scriptArgs) psi.ArgumentList.Add(arg);
        }

        var process = Process.Start(psi) ?? throw new InvalidOperationException("Process failed to start.");
        _process = process;

        var readers = new List<Task>();
        if (mode == RunMode.Inline)
        {
            readers.Add(PumpAsync(process.StandardOutput));
            readers.Add(PumpAsync(process.StandardError));
        }

        _ = Task.Run(async () =>
        {
            await process.WaitForExitAsync();
            // A grandchild that inherited stdout can keep the pipe open; do not wait for it forever.
            await Task.WhenAny(Task.WhenAll(readers), Task.Delay(2000));
            int code;
            try { code = process.ExitCode; } catch (InvalidOperationException) { code = -1; }
            Exited?.Invoke(code, _stopRequested);
            process.Dispose();
        });
    }

    /// <summary>
    /// -Command text for Console mode: run the script, pause once, exit with the script's exit code.
    /// Values are single-quoted ('' escaped); only plain -Name tokens pass unquoted.
    /// </summary>
    public static string BuildConsoleCommand(string scriptPath, IReadOnlyList<string> scriptArgs)
    {
        var sb = new StringBuilder();
        sb.Append("& ").Append(Quote(scriptPath));
        foreach (var arg in scriptArgs)
            sb.Append(' ').Append(FlagToken.IsMatch(arg) ? arg : Quote(arg));
        sb.Append("; $ok = $?; $c = $LASTEXITCODE; if ($null -eq $c) { $c = [int](-not $ok) }; ");
        sb.Append("Write-Host ''; [void](Read-Host ('Finished (exit code ' + $c + '). Press Enter to close')); exit $c");
        return sb.ToString();
    }

    private static string Quote(string value) => "'" + value.Replace("'", "''") + "'";

    // Read by character block, not by line, so prompts without a trailing newline show immediately.
    private async Task PumpAsync(StreamReader reader)
    {
        var buffer = new char[1024];
        int n;
        try
        {
            while ((n = await reader.ReadAsync(buffer, 0, buffer.Length)) > 0)
                OutputReceived?.Invoke(new string(buffer, 0, n));
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException)
        {
            // Pipe closed under us (process disposed after the drain timeout).
        }
    }

    /// <summary>Send one line to the script's stdin (inline mode only).</summary>
    public void SendLine(string text)
    {
        if (_mode != RunMode.Inline || !IsRunning) return;
        _process!.StandardInput.WriteLine(text);
        _process.StandardInput.Flush();
    }

    /// <summary>Kill the script and every child process it started. Never throws.</summary>
    public void Stop()
    {
        if (!IsRunning) return;
        _stopRequested = true;
        try
        {
            _process!.Kill(entireProcessTree: true);
        }
        catch (Exception ex) when (ex is InvalidOperationException or Win32Exception or AggregateException
                                       or NotSupportedException or ObjectDisposedException)
        {
            // Already exited, or a child could not be killed (access denied). Nothing more to do here.
        }
    }
}
