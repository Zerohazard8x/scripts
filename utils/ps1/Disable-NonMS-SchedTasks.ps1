# Route destructive actions through the script cmdlet ShouldProcess contract when available.
function Invoke-ShouldProcess {
	param(
		[string]$Target,
		[string]$Action
	)

	if ($PSCmdlet) {
		return $PSCmdlet.ShouldProcess($Target, $Action)
	}

	return $true
}

# Read Exec action command nodes with the Task Scheduler XML namespace explicitly registered.
function Get-TaskExecCommandsFromXml {
	param(
		[xml]$Xml
	)

	if (-not $Xml -or -not $Xml.NameTable) {
		return @()
	}

	$ns = [System.Xml.XmlNamespaceManager]::new($Xml.NameTable)
	$ns.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')

	$Xml.SelectNodes('//t:Actions/t:Exec/t:Command', $ns) |
	ForEach-Object { $_.'#text' } |
	Where-Object { $_ }
}

# Expand and resolve a scheduled-task command so path and signature checks inspect the actual executable.
function Resolve-TaskCommandPath {
	param(
		[string]$Command
	)

	if (-not $Command) {
		return $null
	}

	$expanded = [Environment]::ExpandEnvironmentVariables($Command.Trim('"'))

	$cmd = Get-Command $expanded -ErrorAction SilentlyContinue
	if ($cmd -and $cmd.Source) {
		return $cmd.Source
	}

	if (Test-Path -LiteralPath $expanded) {
		return (Resolve-Path -LiteralPath $expanded).Path
	}

	return $expanded
}

# Accept only an existing file with a valid Authenticode signature issued under recognized Microsoft subjects.
function Test-MicrosoftSignedFile {
	param(
		[string]$Path
	)

	if (-not $Path -or -not (Test-Path -LiteralPath $Path)) {
		return $false
	}

	$sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction SilentlyContinue

	if (-not $sig -or $sig.Status -ne 'Valid' -or -not $sig.SignerCertificate) {
		return $false
	}

	$sig.SignerCertificate.Subject -match 'CN=Microsoft (Windows|Corporation|Code Signing PCA|Publisher)'
}

# Resolve a path defensively and test whether it is contained beneath the Windows directory.
function Test-UnderWindows {
	param(
		[string]$Path
	)

	if (-not $Path) {
		return $false
	}

	$expanded = [Environment]::ExpandEnvironmentVariables($Path)

	try {
		$resolved = if (Test-Path -LiteralPath $expanded) {
			(Resolve-Path -LiteralPath $expanded).Path
		}
		else {
			$expanded
		}

		$win = [IO.Path]::GetFullPath($env:WINDIR).TrimEnd('\') + '\'
		$full = [IO.Path]::GetFullPath($resolved)

		return $full.StartsWith($win, [StringComparison]::OrdinalIgnoreCase)
	}
	catch {
		return $false
	}
}

# Optionally inspect non-Microsoft Exec tasks and disable only those without Windows paths or valid Microsoft signatures.
Write-Host "Inspecting scheduled tasks and command signatures..."
$ScheduledTaskMode = 'Disable' # Report | Disable # | Unregister

$scheduledTasks = Get-ScheduledTask

$nonMicrosoftTasks = foreach ($task in $scheduledTasks) {
    if ($task.TaskPath -like '\Microsoft\*') {
        continue
    }

    try {
        $xmlText = Export-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction Stop
        $xml = [xml]$xmlText
    }
    catch {
        Write-Warning "Could not export scheduled task: $($task.TaskPath)$($task.TaskName): $_"
        continue
    }

    $author = $xml.Task.RegistrationInfo.Author

    if ($author -match '^\s*(Microsoft|Microsoft Corporation|Windows)\b') {
        continue
    }

    $commands = @(Get-TaskExecCommandsFromXml -Xml $xml)

    if (-not $commands) {
        continue
    }

    $resolvedCommands = @($commands | ForEach-Object { Resolve-TaskCommandPath $_ })

    $hasWindowsCommand = $false
    $hasMicrosoftSignedCommand = $false

    foreach ($cmdPath in $resolvedCommands) {
        if (Test-UnderWindows -Path $cmdPath) {
            $hasWindowsCommand = $true
        }

        if (Test-MicrosoftSignedFile -Path $cmdPath) {
            $hasMicrosoftSignedCommand = $true
        }
    }

    if ($hasWindowsCommand -or $hasMicrosoftSignedCommand) {
        continue
    }

    [pscustomobject]@{
        TaskName = $task.TaskName
        TaskPath = $task.TaskPath
        State    = $task.State
        Author   = $author
        Command  = ($resolvedCommands -join ' | ')
    }
}

if (-not $nonMicrosoftTasks) {
    Write-Host "No non-Microsoft scheduled task candidates found."
}
else {
    $nonMicrosoftTasks |
    Select-Object TaskPath, TaskName, State, Author, Command |
    Format-Table -AutoSize

    foreach ($item in $nonMicrosoftTasks) {
        $fullName = "$($item.TaskPath)$($item.TaskName)"

        switch ($ScheduledTaskMode) {
            'Report' {
                Write-Host "Candidate scheduled task: $fullName"
            }

            'Disable' {
                if (Invoke-ShouldProcess -Target $fullName -Action 'Disable scheduled task') {
                    Disable-ScheduledTask -TaskName $item.TaskName -TaskPath $item.TaskPath | Out-Null
                }
            }

            # 'Unregister' {
            # 	if (Invoke-ShouldProcess -Target $fullName -Action 'Unregister scheduled task') {
            # 		Unregister-ScheduledTask -TaskName $item.TaskName -TaskPath $item.TaskPath -Confirm:$false
            # 	}
            # }
        }
    }
}