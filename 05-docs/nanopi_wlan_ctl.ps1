param(
    [Parameter(Mandatory = $true)][ValidateSet('disable', 'enable')][string]$Action
)
$ErrorActionPreference = 'Stop'
$out = 'C:\ProgramData\nanopi-wlan-ctl.json'
try {
    if ($Action -eq 'disable') {
        Disable-NetAdapter -Name 'WLAN' -Confirm:$false
    }
    else {
        Enable-NetAdapter -Name 'WLAN' -Confirm:$false
    }
    $st = (Get-NetAdapter -Name 'WLAN').Status
    @{ ok = $true; action = $Action; status = $st } | ConvertTo-Json | Set-Content -Path $out -Encoding UTF8
}
catch {
    @{ ok = $false; action = $Action; error = $_.Exception.Message } | ConvertTo-Json | Set-Content -Path $out -Encoding UTF8
}
