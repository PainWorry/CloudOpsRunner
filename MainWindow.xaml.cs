using System.ComponentModel;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using CloudOpsRunner.Models;
using CloudOpsRunner.Services;

namespace CloudOpsRunner;

public partial class MainWindow : Window
{
    private readonly ScriptRunner _runner = new();
    private readonly List<ParamControl> _controls = new();
    private LoadedPlugin? _selected;
    private RunMode _activeMode = RunMode.Inline;

    // True from Run or Send until the script writes again. Blocks type-ahead: a line can only be
    // sent after the script has printed something (normally the prompt it waits on).
    private bool _awaitingOutput;
    private bool _refocusInput;

    public MainWindow()
    {
        InitializeComponent();

        _runner.OutputReceived += text => Dispatcher.BeginInvoke(new Action(() => OnRunnerOutput(text)));
        _runner.Exited += (code, stopped) => Dispatcher.BeginInvoke(new Action(() => OnExited(code, stopped)));

        LoadPlugins();
    }

    [System.Runtime.InteropServices.DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

    /// <summary>Dark title bar (Windows 10 20H1+ / Windows 11). Older Windows ignores it.</summary>
    protected override void OnSourceInitialized(EventArgs e)
    {
        base.OnSourceInitialized(e);
        var hwnd = new System.Windows.Interop.WindowInteropHelper(this).Handle;
        var on = 1;
        const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
        DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref on, sizeof(int));
    }

    private RunMode SelectedMode =>ModeCombo.SelectedIndex == 1 ? RunMode.Console : RunMode.Inline;

    private void LoadPlugins(string? selectFolderName = null)
    {
        var plugins = PluginLoader.Scan();
        PluginList.ItemsSource = plugins;
        var index = selectFolderName is null
            ? -1
            : plugins.FindIndex(p => Path.GetFileName(p.FolderPath) == selectFolderName);
        PluginList.SelectedIndex = index >= 0 ? index : (plugins.Count > 0 ? 0 : -1);
        ShowPlugin(PluginList.SelectedItem as LoadedPlugin);
        StatusText.Text = PluginLoader.SeedError ?? $"{plugins.Count} plugin(s) in {PluginLoader.PluginsRoot}";
        if (PluginLoader.SeedError is not null) AppendOutput("[" + PluginLoader.SeedError + "]\r\n");
    }

    private void ShowPlugin(LoadedPlugin? plugin)
    {
        _selected = plugin;
        ParamPanel.Children.Clear();
        _controls.Clear();

        if (plugin is null)
        {
            PluginNameText.Text = "No plugin selected";
            PluginDescText.Text = "Click + to add a .ps1 script.";
        }
        else
        {
            PluginNameText.Text = plugin.DisplayName;
            PluginDescText.Text = plugin.Error is null ? plugin.Manifest.Description : "ERROR: " + plugin.Error;

            foreach (var p in plugin.Manifest.Parameters ?? new List<PluginParameter>())
            {
                var control = new ParamControl(p);
                _controls.Add(control);
                ParamPanel.Children.Add(control.Element);
            }
        }

        UpdateButtons();
    }

    private void UpdateButtons()
    {
        var running = _runner.IsRunning;
        RunButton.IsEnabled = !running && _selected is { Error: null };
        StopButton.IsEnabled = running;
        ModeCombo.IsEnabled = !running;
        InputBox.IsEnabled = running && _activeMode == RunMode.Inline && !_awaitingOutput;
        SendButton.IsEnabled = InputBox.IsEnabled;
        if (InputBox.IsEnabled && _refocusInput)
        {
            _refocusInput = false;
            InputBox.Focus();
        }
    }

    private void AppendOutput(string text)
    {
        OutputBox.AppendText(text);
        OutputBox.ScrollToEnd();
    }

    private void OnRunnerOutput(string text)
    {
        AppendOutput(text);
        if (!_awaitingOutput) return;
        _awaitingOutput = false;
        UpdateButtons();
    }

    private void OnExited(int code, bool stopped)
    {
        _awaitingOutput = false;
        _refocusInput = false;
        if (stopped)
        {
            AppendOutput($"[stopped by user, exit code {code}]\r\n");
            AppendOutput("[Only the local script was killed. AWS actions it already started (report email, CodeBuild job, " +
                         "SSM data pull) keep running in AWS. Check them in the AWS console.]\r\n");
        }
        else
        {
            AppendOutput($"[exit code {code}]\r\n");
        }
        StatusText.Text = stopped ? $"Stopped (code {code})" : $"Exited, code {code}";
        UpdateButtons();
    }

    private void PluginList_SelectionChanged(object sender, SelectionChangedEventArgs e)
        => ShowPlugin(PluginList.SelectedItem as LoadedPlugin);

    private void ReloadButton_Click(object sender, RoutedEventArgs e) => LoadPlugins();

    private void RunButton_Click(object sender, RoutedEventArgs e)
    {
        if (_selected is null || _runner.IsRunning) return;

        List<string> args;
        try
        {
            args = _controls.SelectMany(c => c.ToArgs()).ToList();
        }
        catch (ArgumentException ex)
        {
            MessageBox.Show(this, ex.Message, "Check the inputs", MessageBoxButton.OK, MessageBoxImage.Warning);
            return;
        }
        _activeMode = SelectedMode;

        AppendOutput($"\r\n=== {DateTime.Now:HH:mm:ss}  {_selected.DisplayName}  [{_activeMode}] ===\r\n");
        AppendOutput("> -File " + _selected.ScriptPath + " " + string.Join(" ", args) + "\r\n");

        try
        {
            _awaitingOutput = true;
            _refocusInput = _activeMode == RunMode.Inline;
            _runner.Start(_selected.ScriptPath, args, _activeMode);
            StatusText.Text = _activeMode == RunMode.Inline ? "Running (inline)" : "Running (console window)";
        }
        catch (Exception ex)
        {
            _awaitingOutput = false;
            _refocusInput = false;
            AppendOutput("ERROR starting script: " + ex.Message + "\r\n");
            StatusText.Text = "Failed to start";
        }

        UpdateButtons();
    }

    private void StopButton_Click(object sender, RoutedEventArgs e)
    {
        _runner.Stop();
        StatusText.Text = "Stopping...";
    }

    private void SendButton_Click(object sender, RoutedEventArgs e) => SendInput();

    private void InputBox_KeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key != Key.Enter) return;
        SendInput();
        e.Handled = true;
    }

    private void SendInput()
    {
        if (!InputBox.IsEnabled) return;

        var text = InputBox.Text;
        AppendOutput(text + "\r\n");   // echo, since redirected stdin is not echoed by the host
        try
        {
            _runner.SendLine(text);
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or ObjectDisposedException)
        {
            AppendOutput("[input failed: " + ex.Message + "]\r\n");
        }
        InputBox.Clear();

        // Lock input until the script answers, so a second Enter cannot pre-answer the next prompt.
        _awaitingOutput = true;
        _refocusInput = true;
        UpdateButtons();
    }

    private void AddButton_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new Microsoft.Win32.OpenFileDialog
        {
            Title = "Choose a PowerShell script",
            Filter = "PowerShell scripts (*.ps1)|*.ps1|All files (*.*)|*.*"
        };
        if (dialog.ShowDialog(this) != true) return;

        var reject = PluginLoader.RejectReason(dialog.FileName);
        if (reject is not null)
        {
            MessageBox.Show(this, reject, "Add refused", MessageBoxButton.OK, MessageBoxImage.Warning);
            return;
        }

        if (PluginLoader.HasMarkOfTheWeb(dialog.FileName))
        {
            var answer = MessageBox.Show(this,
                "This script was downloaded from the internet or an email attachment.\n\n" +
                "CloudOps Runner starts scripts with -ExecutionPolicy Bypass, so Windows will not block it. " +
                "Add it only if you trust where it came from and have read it.\n\nAdd it anyway?",
                "Downloaded script", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No);
            if (answer != MessageBoxResult.Yes) return;
        }

        try
        {
            var dir = PluginLoader.AddScript(dialog.FileName);
            var folderName = Path.GetFileName(dir);
            LoadPlugins(folderName);
            StatusText.Text = "Added " + folderName;
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, ex.Message, "Add failed", MessageBoxButton.OK, MessageBoxImage.Error);
        }
    }

    private void ClearButton_Click(object sender, RoutedEventArgs e) => OutputBox.Clear();

    private void Window_Closing(object sender, CancelEventArgs e) => _runner.Stop();
}
