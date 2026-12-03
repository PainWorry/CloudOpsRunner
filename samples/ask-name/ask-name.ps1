param(
    [string]$Tag
)

$name = Read-Host 'Enter your name'
Write-Output "Hi $name $Tag"
$ok = Read-Host 'Continue? (y/n)'
Write-Output "answer: $ok"
$null = Read-Host 'Press Enter to finish'
exit 0
