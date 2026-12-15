# Convert blank-line-delimited pnputil text into normalized objects using caller-supplied field mappings.
function Parse-PnpUtilBlocks {
	param(
		[string[]]$Lines,
		[hashtable]$Map,
		[string]$RequiredKey
	)

	$items = @()
	$current = [ordered]@{}

	foreach ($line in $Lines) {
		if ($line -match '^\s*$') {
			if ($current[$RequiredKey]) {
				$items += [pscustomobject]$current
			}
			$current = [ordered]@{}
			continue
		}

		foreach ($label in $Map.Keys) {
			if ($line -match "^\s*$([regex]::Escape($label))\s*:\s*(.+)$") {
				$value = $matches[1].Trim()

				if ($label -in 'Instance ID', 'Published Name', 'Driver Name') {
					$value = $value.ToLowerInvariant()
				}

				$current[$Map[$label]] = $value
				break
			}
		}
	}

	# Flush the final record explicitly because pnputil does not always terminate its output with a blank separator.
	if ($current[$RequiredKey]) {
		$items += [pscustomobject]$current
	}

	$items
}

# remove disconnected devices, then uninstall associated driver packages unless the provider is exactly Microsoft.
Write-Host "Enumerating disconnected devices and driver packages..."
$devices = Parse-PnpUtilBlocks `
    -Lines (pnputil /enum-devices /disconnected) `
    -RequiredKey InstanceId `
    -Map @{
    'Instance ID'        = 'InstanceId'
    'Device Description' = 'Description'
    'Driver Name'        = 'DriverName'
}

$drivers = Parse-PnpUtilBlocks `
    -Lines (pnputil /enum-drivers) `
    -RequiredKey PublishedName `
    -Map @{
    'Published Name'          = 'PublishedName'
    'Provider Name'           = 'ProviderName'
    'Driver Package Provider' = 'ProviderName'
}

$driverByInf = @{}
foreach ($driver in $drivers) {
    $driverByInf[$driver.PublishedName] = $driver
}

if (-not $devices) {
    Write-Host "No disconnected devices found."
} else {
    foreach ($device in $devices) {
        Write-Host "`nRemoving device: $($device.Description)"
        pnputil /remove-device "$($device.InstanceId)"

        if ($LASTEXITCODE -or !$device.DriverName) { continue }
        $driver = $driverByInf[$device.DriverName]

        # Protect only the canonical Microsoft provider string; other providers remain eligible for package deletion.
        if ($driver -and $driver.ProviderName -and $driver.ProviderName -notmatch '^\s*Microsoft\s*$') {
            Write-Host "Deleting driver package: $($device.DriverName)"
            pnputil /delete-driver "$($device.DriverName)"
        }
        elseif ($device.DriverName) {
            Write-Host "Keeping driver package: $($device.DriverName)"
        }
    }
}