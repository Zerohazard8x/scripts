# Extract the executable token from a service command line after expanding environment variables.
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

$services = Get-CimInstance Win32_Service | Where-Object State -eq Running | ForEach-Object {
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

if ($IncludeRunningServices -and $nonSystemServices) {
foreach ($svc in $nonSystemServices) {
    Start-MemoryLimitedApp $svc.ExePath -Running
}
}
else {
Write-Host "No running non-Windows services eligible for memory limitation were found."
}