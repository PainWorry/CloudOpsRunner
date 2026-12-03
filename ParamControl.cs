using System.Windows;
using System.Windows.Controls;
using CloudOpsRunner.Models;

namespace CloudOpsRunner;

/// <summary>Builds one input control from a plugin.json parameter and maps its value to script arguments.</summary>
public sealed class ParamControl
{
    private readonly PluginParameter _def;
    private readonly TextBox? _text;
    private readonly ComboBox? _combo;
    private readonly CheckBox? _check;

    public FrameworkElement Element { get; }

    private string Label => string.IsNullOrWhiteSpace(_def.Label) ? _def.Name : _def.Label;

    public ParamControl(PluginParameter def)
    {
        _def = def;
        var label = string.IsNullOrWhiteSpace(def.Label) ? def.Name : def.Label;
        var panel = new StackPanel { Margin = new Thickness(0, 0, 0, 8) };

        switch ((def.Type ?? "text").ToLowerInvariant())
        {
            case "checkbox":
                _check = new CheckBox { Content = label, IsChecked = def.DefaultBool };
                panel.Children.Add(_check);
                break;

            case "dropdown":
                panel.Children.Add(new TextBlock { Text = label, Margin = new Thickness(0, 0, 0, 2) });
                var options = def.Options ?? new List<string>();
                var defaultText = def.DefaultText;
                var items = new List<string>();
                if (!options.Contains(defaultText)) items.Add("");   // blank = "not passed"
                items.AddRange(options);
                _combo = new ComboBox
                {
                    ItemsSource = items,
                    SelectedItem = items.Contains(defaultText) ? defaultText : items[0]
                };
                panel.Children.Add(_combo);
                break;

            default:
                panel.Children.Add(new TextBlock { Text = label, Margin = new Thickness(0, 0, 0, 2) });
                _text = new TextBox { Text = def.DefaultText };
                panel.Children.Add(_text);
                break;
        }

        Element = panel;
    }

    /// <summary>
    /// Checkbox: "-Name" only when checked. Text/dropdown: "-Name" "value" only when non-blank.
    /// Blank fields are not passed, so the script's own defaults or Read-Host prompts still apply.
    /// </summary>
    public IEnumerable<string> ToArgs()
    {
        var flag = "-" + _def.Name;

        if (_check is not null)
        {
            if (_check.IsChecked == true) yield return flag;
            yield break;
        }

        var value = _combo is not null
            ? (_combo.SelectedItem as string ?? "")
            : (_text?.Text ?? "");

        value = value.Trim();
        if (value.Length == 0) yield break;

        // "-x" would be read by PowerShell as another parameter, not as this value.
        if (value.StartsWith('-'))
            throw new ArgumentException($"\"{Label}\" cannot start with \"-\": {value}");

        yield return flag;
        yield return value;
    }
}
