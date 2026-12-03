using System.Windows;
using System.Windows.Threading;

namespace CloudOpsRunner;

public partial class App : Application
{
    public App()
    {
        // Last line of defence: show the error and keep the app alive instead of crashing mid-run.
        DispatcherUnhandledException += OnDispatcherUnhandledException;
    }

    private static void OnDispatcherUnhandledException(object sender, DispatcherUnhandledExceptionEventArgs e)
    {
        MessageBox.Show(e.Exception.Message, "CloudOps Runner error", MessageBoxButton.OK, MessageBoxImage.Error);
        e.Handled = true;
    }
}
