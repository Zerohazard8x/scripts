# configure active adapters with Cloudflare malware-blocking DNS and register per-interface DoH flags.
Write-Host "Configuring DNS and DNS-over-HTTPS on active adapters..."
try {
    # Limit changes to active adapters, then assign the same IPv4 and IPv6 resolver set to each.
    $ifaces = Get-NetAdapter | Where-Object Status -eq "Up"
    if (-not $ifaces) { Write-Host "No active network adapters found." }
    $ipv4 = @("1.1.1.2", "1.0.0.2")
    $ipv6 = @("2606:4700:4700::1112", "2606:4700:4700::1002")

    foreach ($i in $ifaces) {
        Set-DnsClientServerAddress -InterfaceIndex $i.ifIndex -ServerAddresses ($ipv4 + $ipv6)
    }

    foreach ($i in $ifaces) {
        foreach ($ip in $ipv4) {
            $p = "HKLM:\System\CurrentControlSet\Services\Dnscache\InterfaceSpecificParameters\$($i.InterfaceGuid)\DohInterfaceSettings\Doh\$ip"
            New-Item -Path $p -Force | Out-Null
            New-ItemProperty -Path $p -Name "DohFlags" -Value 1 -PropertyType QWord -Force | Out-Null
        }

        foreach ($ip in $ipv6) {
            $p = "HKLM:\System\CurrentControlSet\Services\Dnscache\InterfaceSpecificParameters\$($i.InterfaceGuid)\DohInterfaceSettings\Doh6\$ip"
            New-Item -Path $p -Force | Out-Null
            New-ItemProperty -Path $p -Name "DohFlags" -Value 1 -PropertyType QWord -Force | Out-Null
        }
    }
}
catch {
    Write-Warning "DNS/DoH configuration failed (continuing): $_"
}