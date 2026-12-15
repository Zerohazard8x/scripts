$path = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options"

$values = @(
    "CpuPriorityClass",
    "IoPriority",
    "PagePriority"
)

Get-ChildItem -Path $path -Recurse |
    Where-Object { $_.PSChildName -eq "PerfOptions" } |
    ForEach-Object {
        $key = $_
        Write-Host $key.Name $key.GetValueNames()

        foreach ($value in $values) {
            if ($key.GetValueNames() -contains $value) {
                Remove-ItemProperty -LiteralPath $key.PSPath `
                    -Name $value
            }
        }
    }
