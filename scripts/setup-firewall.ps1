#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Idempotent Windows Firewall configuration for phoneTyping (Private network profile only).
#>

$rules = @(
    @{ Name = 'phoneTyping WSS (TCP 17890)'; Protocol = 'TCP'; Port = 17890 },
    @{ Name = 'phoneTyping LAN Discovery (UDP 17891)'; Protocol = 'UDP'; Port = 17891 }
)

foreach ($r in $rules) {
    $existing = Get-NetFirewallRule -DisplayName $r.Name -ErrorAction SilentlyContinue
    if ($existing) {
        Write-Output "[OK] Firewall rule already exists: $($r.Name)"
        continue
    }
    New-NetFirewallRule `
        -DisplayName $r.Name `
        -Direction Inbound `
        -Protocol $r.Protocol `
        -LocalPort $r.Port `
        -Profile Private `
        -Action Allow | Out-Null
    if ($?) {
        Write-Output "[OK] Created Private-profile firewall rule: $($r.Name)"
    } else {
        Write-Output "[ERR] Failed to create firewall rule: $($r.Name)"
    }
}
