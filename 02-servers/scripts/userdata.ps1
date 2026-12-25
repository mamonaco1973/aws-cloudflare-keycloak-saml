<powershell>
# ==============================================================================
# userdata.ps1 - Windows client bootstrap (Terraform templatefile)
# ------------------------------------------------------------------------------
#   1. Quiet first-run prompts: Server Manager, network discovery, Edge.
#   2. Edge favorites bar: the two sites and Keycloak's account page.
#   3. Join the AD domain with the admin password from Secrets Manager.
#   4. Let the AD group mcloud-users sign in over Remote Desktop.
#   5. Reboot to finish the join.
#
# Log: C:\ProgramData\userdata.log
# ==============================================================================

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$Log = 'C:\ProgramData\userdata.log'
Start-Transcript -Path $Log -Append -Force

try {
    Write-Output "user-data start: $(Get-Date -Format o)"

    # --------------------------------------------------------------------------
    # 1. First-run prompts
    # --------------------------------------------------------------------------
    # Machine policy, so it applies to every domain user's first sign-in.
    # --------------------------------------------------------------------------
    # New-Item -Force on a key that exists fails on Server 2025 ("Cannot
    # delete a subkey tree"), so create keys only when they are missing.
    function Initialize-Key($path) {
        if (-not (Test-Path $path)) { New-Item -Path $path -Force | Out-Null }
    }

    Initialize-Key 'HKLM:\SOFTWARE\Microsoft\ServerManager'
    Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\ServerManager' `
        -Name DoNotOpenServerManagerAtLogon -Value 1 -Type DWord
    Get-ScheduledTask -TaskName ServerManager -ErrorAction SilentlyContinue |
        Disable-ScheduledTask | Out-Null

    Initialize-Key 'HKLM:\SYSTEM\CurrentControlSet\Control\Network\NewNetworkWindowOff'

    $edge = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
    Initialize-Key $edge
    $dwords = @{
        HideFirstRunExperience          = 1
        BrowserSignin                   = 0
        SyncDisabled                    = 1
        DefaultBrowserSettingEnabled    = 0
        AutoImportAtFirstRun            = 4
        ShowRecommendationsEnabled      = 0
        PersonalizationReportingEnabled = 0
        NewTabPageContentEnabled        = 0
        NewTabPageQuickLinksEnabled     = 0
        HubsSidebarEnabled              = 0
        PasswordManagerEnabled          = 0
        FavoritesBarEnabled             = 1
    }
    foreach ($name in $dwords.Keys) {
        Set-ItemProperty -Path $edge -Name $name -Value $dwords[$name] -Type DWord
    }

    # --------------------------------------------------------------------------
    # 2. Favorites bar
    # --------------------------------------------------------------------------
    $favorites = @(
        @{ toplevel_name = 'cf-kc lab' },
        @{ name = 'aws-saml (SAML)';  url = '${saml_url}' },
        @{ name = 'aws-oidc (OIDC)';  url = '${oidc_url}' },
        @{ name = 'Keycloak account'; url = '${keycloak_url}' }
    ) | ConvertTo-Json -Compress
    Set-ItemProperty -Path $edge -Name ManagedFavorites -Value $favorites -Type String

    # --------------------------------------------------------------------------
    # 3. Join the domain
    # --------------------------------------------------------------------------
    # Amazon's Windows Server 2025 AMIs ship the modular AWS Tools for
    # PowerShell (AWS.Tools.*), not the older monolithic AWSPowerShell.
    # Retried: a brand-new instance can take a few seconds to get its role.
    # --------------------------------------------------------------------------
    Import-Module AWS.Tools.SecretsManager
    $secret = $null
    for ($i = 1; $i -le 20 -and -not $secret; $i++) {
        try {
            $secret = (Get-SECSecretValue -SecretId '${admin_secret}' `
                -Region '${region}').SecretString | ConvertFrom-Json
        } catch {
            Write-Output "secret not readable yet (attempt $i); retrying"
            Start-Sleep -Seconds 15
        }
    }
    if (-not $secret) { throw "could not read ${admin_secret}" }

    $password = $secret.password | ConvertTo-SecureString -AsPlainText -Force
    $cred = New-Object System.Management.Automation.PSCredential `
        -ArgumentList $secret.username, $password

    $joined = $false
    for ($i = 1; $i -le 20 -and -not $joined; $i++) {
        try {
            Add-Computer -DomainName '${domain_fqdn}' -Credential $cred -Force
            $joined = $true
            Write-Output "joined ${domain_fqdn}"
        } catch {
            Write-Output "domain join attempt $i failed: $_"
            Start-Sleep -Seconds 30
        }
    }
    if (-not $joined) { throw "could not join ${domain_fqdn}" }

    # --------------------------------------------------------------------------
    # 4. Remote Desktop for the AD users
    # --------------------------------------------------------------------------
    $added = $false
    for ($i = 1; $i -le 10 -and -not $added; $i++) {
        try {
            Add-LocalGroupMember -Group 'Remote Desktop Users' `
                -Member 'MCLOUD\mcloud-users' -ErrorAction Stop
            $added = $true
            Write-Output "MCLOUD\mcloud-users added to Remote Desktop Users"
        } catch {
            Write-Output "Add-LocalGroupMember attempt $i failed; retrying"
            Start-Sleep -Seconds 30
        }
    }

    # --------------------------------------------------------------------------
    # 5. Reboot
    # --------------------------------------------------------------------------
    Write-Output "user-data complete: $(Get-Date -Format o); rebooting"
    shutdown /r /t 5 /c "Finish joining ${domain_fqdn}" /f /d p:4:1
}
finally {
    Stop-Transcript | Out-Null
}
</powershell>
