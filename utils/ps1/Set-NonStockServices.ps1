function Get-ExePathFromServicePath {
	param([string]$PathName)

	if ([string]::IsNullOrWhiteSpace($PathName)) { return $null }

	$expanded = [Environment]::ExpandEnvironmentVariables($PathName.Trim())

	if ($expanded -match '^\s*"([^"]+)"') {
		return $matches[1]
	}

	if ($expanded -match '^\s*(.+?\.exe)(?:\s|$)') {
		return $matches[1]
	}

	if ($expanded -match '^\s*([^\s]+)') {
		return $matches[1]
	}

	return $expanded
}

# Classify a service executable by a case-insensitive prefix comparison with the Windows directory.
function Test-IsUnderWindowsDirectory {
	param([string]$ExePath)

	if ([string]::IsNullOrWhiteSpace($ExePath)) { return $false }

	$winDir = [Environment]::GetFolderPath('Windows')
	$full = [Environment]::ExpandEnvironmentVariables($ExePath)

	return $full.StartsWith(($winDir + '\'), [System.StringComparison]::OrdinalIgnoreCase)
}

# set non-driver services outside the Windows directory to Manual and apply low resource priorities.
Write-Host "Inspecting non-Windows services..."
$services = Get-CimInstance Win32_Service | ForEach-Object {
    $exePath = Get-ExePathFromServicePath $_.PathName

    [PSCustomObject]@{
        Name         = $_.Name
        ServiceType  = $_.ServiceType
        ExePath      = $exePath
        UnderWindows = Test-IsUnderWindowsDirectory $exePath
    }
}

$nonSystemServices = $services | Where-Object {
    $_.ExePath -and
    $_.ServiceType -notmatch 'Kernel Driver|File System Driver' -and
    -not $_.UnderWindows
}

if ($nonSystemServices) {
    foreach ($svc in $nonSystemServices) {
        if ($PSCmdlet.ShouldProcess($svc.Name, 'Set startup type to Manual')) {
            Set-Service -Name $svc.Name -StartupType Manual
        }

        # Apply Image File Execution Options by executable name so future service processes inherit low CPU, I/O, and page priorities.
        $exeName = [IO.Path]::GetFileName($svc.ExePath)
        reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\$exeName\PerfOptions" /v CpuPriorityClass /t REG_DWORD /d 1 /f
        reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\$exeName\PerfOptions" /v IoPriority /t REG_DWORD /d 0 /f
        reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\$exeName\PerfOptions" /v PagePriority /t REG_DWORD /d 1 /f
    }
}
else {
    Write-Host "No eligible non-Windows services found."
}