param(
    [string]$Who = 'world',
    [string]$Color = 'green',
    [switch]$Loud
)

$msg = "Hello, $Who (color: $Color)"
if ($Loud) { $msg = $msg.ToUpper() }
Write-Output $msg
Write-Output "PowerShell $($PSVersionTable.PSVersion)"
[Console]::Error.WriteLine('demo stderr line')

for ($i = 30; $i -ge 1; $i--) {
    Write-Host "tick $i"
    Start-Sleep -Seconds 1
}
exit 0
