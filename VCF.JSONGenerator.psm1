#1.9.0.005 /1820
#1.9.0.006 /1820
#1.9.0.007 /1821
#1.9.0.127 /1822

$Global:version = ((Get-InstalledModule VCF.JSONGenerator).version -as [STRING])
$Global:baseSupportedUserVersion = [INT]("190005")
$Global:supportedAutomationVersions = @(
    @{ version = "9.0"; supportedAutomationVersion = [INT]("90003") },
    @{ version = "9.1"; supportedAutomationVersion = [INT]("91002") }
)
If ($PSEdition -eq 'Core') {
    #$PSDefaultParameterValues.Add("Invoke-RestMethod:SkipCertificateCheck",$true)
    $Script:PSDefaultParameterValues = @{
        "invoke-restmethod:SkipCertificateCheck" = $true
        "invoke-webrequest:SkipCertificateCheck" = $true
    }
}
else
{
    Add-Type @"
        using System.Net;
        using System.Security.Cryptography.X509Certificates;
        public class TrustAllCertsPolicy : ICertificatePolicy {
            public bool CheckValidationResult(
                ServicePoint srvPoint, X509Certificate certificate,
                WebRequest request, int certificateProblem) {
                return true;
            }
        }
"@

    [System.Net.ServicePointManager]::CertificatePolicy = New-Object TrustAllCertsPolicy
}

#Region Internal Helper Functions (not exported)

# Checks the prerequisites the generator actually depends on, without mutating global
# PowerCLI configuration or auto-installing anything. Reports every unmet prerequisite
# at once and returns $false so the caller can bail before doing any real work.
Function Test-VCFJsonGeneratorPrerequisite
{
    $allPrerequisitesMet = $true

    If ($PSVersionTable.PSVersion.Major -lt 7)
    {
        LogMessage -type ERROR -message "PowerShell 7.0 or later is required. Detected version: $($PSVersionTable.PSVersion). Download the latest release from https://github.com/PowerShell/PowerShell/releases"
        $allPrerequisitesMet = $false
    }

    $importExcelPresent = Get-Module -ListAvailable -Name ImportExcel
    If (!($importExcelPresent))
    {
        LogMessage -type ERROR -message "The ImportExcel PowerShell module is required but was not found. Install it with: Install-Module -Name ImportExcel -Scope CurrentUser"
        $allPrerequisitesMet = $false
    }

    $vmwarePowerCliPresent = Get-Module -ListAvailable -Name VMware.PowerCLI
    $vcfPowerCliPresent = Get-Module -ListAvailable -Name VCF.PowerCLI
    If ((!($vmwarePowerCliPresent)) -and (!($vcfPowerCliPresent)))
    {
        LogMessage -type ERROR -message "VCF.PowerCLI (or VMware.PowerCLI) is required but was not found. Install it with: Install-Module -Name VCF.PowerCLI -Scope CurrentUser"
        $allPrerequisitesMet = $false
    }

    $opensslCommandName = If ($IsWindows) { "openssl.exe" } else { "openssl" }
    $opensslPresent = Get-Command -Name $opensslCommandName -ErrorAction SilentlyContinue
    If (!($opensslPresent))
    {
        LogMessage -type WARNING -message "OpenSSL was not found on the PATH. This will prevent retrieval of SSL/SSH fingerprints in interactive mode. Install OpenSSL and ensure its installation path is added to the system PATH variable"
    }

    Return $allPrerequisitesMet
}

# Wraps Connect-VIServer with a friendly, specific message when the failure is due to
# an untrusted certificate. We deliberately do not suggest -InvalidCertificateAction
# Ignore; the fix is to trust the vCenter certificate, not to stop validating it.
Function Connect-VCFJsonGeneratorVCenter
{
    Param (
        [Parameter(Mandatory = $true)] [String]$Server,
        [Parameter(Mandatory = $true)] [String]$User,
        [Parameter(Mandatory = $true)] [String]$Password
    )

    Try
    {
        Return Connect-VIServer -server $Server -user $User -password $Password -errorAction Stop
    }
    Catch
    {
        If ($_.Exception.Message -match 'SSL connection could not be established|invalid.*certificate|certificate.*invalid')
        {
            LogMessage -type ERROR -message "Failed to connect to $Server because its certificate is not trusted. Install a CA-signed certificate on $Server, or import its certificate into your trusted store, then try again."
            Throw [System.Security.Authentication.AuthenticationException]::new("Untrusted certificate on $Server")
        }
        else
        {
            LogMessage -type ERROR -message "Failed to connect to $Server`: $($_.Exception.Message)"
        }
        Return $null
    }
}
#EndRegion Internal Helper Functions

#Region Exported Functions
Function Start-VCFJsonGeneration
{
    If (!(Test-VCFJsonGeneratorPrerequisite))
    {
        LogMessage -type ERROR -message "One or more prerequisites were not met. Resolve the items above and run Start-VCFJsonGeneration again."
        Return
    }

    # Common Functions
    Function New-JsonGenerationMenu
    {
        $disabledColour = "DarkGray"
        $enabledColour = "White"
        Do {
            Clear-Host
            $headingItem01 = "Load Workbook (Enabled)"
            $menuItem01 = "Choose Planning & Preparation Workbook to use for JSON Generation"
            $menuItem02 = "Transfer contents from older Planning & Preparation Workbook to current version"

            $menuItem10 = "Management Domain JSON for use in VCF Installer"
            If ($managementObject)
            {
                $headingItem02 = "Management Domain JSON Generation (Enabled)"
                $managementMenuItemColour = $enabledColour
                
                If ($managementObject.stretchCluster.required)
                {
                    If ($managementObject.networkPoolCreationRequired -eq $false)
                    {
                        $menuItem11 = "Network Pool for AZ2 (Disabled: Pool not required)"
                        $managementMenuNetworkPoolColour = $disabledColour
                    }
                    else
                    {
                        $menuItem11 = "Network Pool for AZ2"
                        $managementMenuNetworkPoolColour = $enabledColour
                    }
                    $menuItem12 = "Commission AZ2 Hosts"
                    $menuItem13 = "Stretch Initial Cluster"
                    $managementMenuStretchedClusterColour = $enabledColour
                }
                else
                {
                    $menuItem11 = "Network Pool for AZ2 (Disabled: Pool not required)"
                    $menuItem12 = "Commission AZ2 Hosts (Disabled: Stretch cluster not selected)"
                    $menuItem13 = "Stretch Initial Cluster (Disabled: Stretch cluster not selected)"
                    $managementMenuNetworkPoolColour = $disabledColour
                    $managementMenuStretchedClusterColour = $disabledColour
                }
                If ($managementObject.edgeCluster)
                {
                    $menuItem14 = "Centralized Transit Gateway"
                    $managementMenuEdgeClusterColour = $enabledColour    
                }
                else
                {
                    $menuItem14 = "Centralized Transit Gateway (Disabled: Centralized Transit Gateway not required)"
                    $managementMenuEdgeClusterColour = $disabledColour
                }
                If ($workbookProfile.mgmtAviLbDeployment -eq "Include")
                {
                    $menuItem15 = "AVI Load Balancer (Management Domain)"
                    $managementMenuAviLbColour = $enabledColour
                }
                else
                {
                    $menuItem15 = "AVI Load Balancer (Management Domain) (Disabled: Not applicable based on loaded workbook)"
                    $managementMenuAviLbColour = $disabledColour
                }
            }
            else
            {
                $headingItem02 = "Management Domain JSON Generation (Disabled: Not applicable based on loaded workbook)"
                $managementMenuItemColour = $disabledColour
                $menuItem11 = "Network Pool for AZ2"
                $managementMenuNetworkPoolColour = $disabledColour
                $menuItem12 = "Commission AZ2 Hosts"
                $managementMenuStretchedClusterColour = $disabledColour
                $menuItem13 = "Stretch Initial Cluster"
                $managementMenuStretchedClusterColour = $disabledColour
                $menuItem14 = "Centralized Transit Gateway"
                $managementMenuEdgeClusterColour = $disabledColour
                $menuItem15 = "AVI Load Balancer (Management Domain)"
                $managementMenuAviLbColour = $disabledColour
            }

            If ($workloadObject)
            {
                $headingItem03 = "Workload Domain JSON Generation (Enabled)"
                $workloadMenuItemColour = $enabledColour
                If ($workloadObject.networkPoolCreationRequired -eq $false)
                {
                    $menuItem20 = "Network Pool (Disabled: Pool not required)"
                }
                else
                {
                    $menuItem20 = "Network Pool"
                }
                $menuItem21 = "Commission Hosts"

                If ($workloadObject.stretchCluster.required)
                {
                    if ($workloadObject.rackinformation.multiRackResult -eq "Included")
                    {
                        $menuItem23 = "Stretch Initial Cluster (Disabled: Not supported with Multi-Rack cluster)"
                        $workloadMenuStretchedClusterColour = $disabledColour
                    }
                    else
                    {
                        $menuItem23 = "Stretch Initial Cluster"
                        $workloadMenuStretchedClusterColour = $enabledColour
                    }
                }
                else
                {
                    $menuItem23 = "Stretch Initial Cluster (Disabled: Stretch cluster not selected)"
                    $workloadMenuStretchedClusterColour = $disabledColour
                }
                If ($workloadObject.edgecluster)
                {
                    $menuItem24 = "Centralized Transit Gateway"
                    $workloadMenuEdgeClusterColour = $enabledColour    
                }
                else
                {
                       $menuItem24 = "Centralized Transit Gateway"
                       $workloadMenuEdgeClusterColour = $disabledColour
                }
                If ($workbookProfile.wldAviLbDeployment -eq "Include")
                {
                    $menuItem25 = "AVI Load Balancer (Workload Domain)"
                    $workloadMenuAviLbColour = $enabledColour
                }
                else
                {
                    $menuItem25 = "AVI Load Balancer (Workload Domain) (Disabled: Not applicable based on loaded workbook)"
                    $workloadMenuAviLbColour = $disabledColour
                }
            }
            else
            {
                $headingItem03 = "Workload Domain JSON Generation (Disabled: Not applicable based on loaded workbook)"
                $workloadMenuItemColour = $disabledColour
                $workloadMenuStretchedClusterColour = $disabledColour
                $workloadMenuEdgeClusterColour = $disabledColour
                $menuItem20 = "Network Pool"
                $menuItem21 = "Commission Hosts"
                $menuItem22 = "Workload Domain JSON for use in SDDC Manager"
                $menuItem23 = "Stretch Initial Cluster"
                $menuItem24 = "Centralized Transit Gateway"
                $menuItem25 = "AVI Load Balancer (Workload Domain)"
                $workloadMenuAviLbColour = $disabledColour
            }
            
            If ($managementObject.vnaCluster.nodeAFqdn -and $managementObject.vnaCluster.nodeBFqdn -and
                $managementObject.vnaCluster.nodeAIpAddress -and $managementObject.vnaCluster.nodeBIpAddress)
            {
                $menuItem16 = "Distributed Transit Gateway"
                $managementMenuVnaClusterColour = $enabledColour
            }
            else
            {
                $menuItem16 = "Distributed Transit Gateway (Disabled: VNA settings missing)"
                $managementMenuVnaClusterColour = $disabledColour
            }

            If ($workloadObject.vnaCluster.nodeAFqdn -and $workloadObject.vnaCluster.nodeBFqdn -and
                $workloadObject.vnaCluster.nodeAIpAddress -and $workloadObject.vnaCluster.nodeBIpAddress)
            {
                $menuItem26 = "Distributed Transit Gateway"
                $workloadMenuVnaClusterColour = $enabledColour
            }
            else
            {
                $menuItem26 = "Distributed Transit Gateway (Disabled: VNA settings missing)"
                $workloadMenuVnaClusterColour = $disabledColour
            }

            If ($clusterObject)
            {
                $headingItem04 = "Cluster Creation JSON Generation (Enabled)"
                #Network Pool Option
                If ($clusterObject.networkPoolCreationRequired -eq $false)
                {
                    $menuItem30 = "Network Pool (Disabled: Pool reuse selected)"
                    $clusterMenuNetworkPoolColour = $disabledColour
                }
                else
                {
                    $menuItem30 = "Network Pool"
                    $clusterMenuNetworkPoolColour = $enabledColour
                }
                #Cluster Options
                If ($clusterObject.determinedClusterConfig -eq "Single-Rack HCI")
                {
                    $menuItem31 = "Commission Hosts"
                    $menuItem32 = "Single-Rack HCI Cluster"
                    $menuItem33 = "Single-Rack vSAN Storage Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem34 = "Single-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook) (Future)"
                    $menuItem35 = "Multi-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem36 = "Multi-Rack vSAN Storage Cluster (Disabled: Not supported)"
                    $menuItem37 = "Multi-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook) (Future)"
                    If ($clusterObject.stretchCluster.required)
                    {
                        $menuItem38 = "Stretch $($clusterObject.determinedClusterConfig) Cluster"
                        $clusterMenuStretchedColour = $enabledColour
                    }
                    else
                    {
                        $menuItem38 = "Stretch $($clusterObject.determinedClusterConfig) Cluster (Disabled: Not applicable based on loaded workbook)"
                        $clusterMenuStretchedColour = $disabledColour
                    }
                    $clusterMenuCommissionHostsColour = $enabledColour
                    $clusterMenuSingleRackHCIColour = $enabledColour
                    $clusterMenuSingleRackStorageColour = $disabledColour
                    $clusterMenuSingleRackComputeColour = $disabledColour
                    $clusterMenuMultiRackHCIColour = $disabledColour
                    $clusterMenuMultiRackStorageColour = $disabledColour
                    $clusterMenuMultiRackComputeColour = $disabledColour
                }
                elseif ($clusterObject.determinedClusterConfig -eq "Single-Rack vSAN Storage")
                {
                    $menuItem31 = "Commission Hosts"
                    $menuItem32 = "Single-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem33 = "Single-Rack vSAN Storage Cluster"
                    $menuItem34 = "Single-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook (Future)"
                    $menuItem35 = "Multi-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem36 = "Multi-Rack vSAN Storage Cluster (Disabled: Not supported)"
                    $menuItem37 = "Multi-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook) (Future)"
                    If ($clusterObject.stretchCluster.required)
                    {
                        $menuItem38 = "Stretch $($clusterObject.determinedClusterConfig) Cluster"
                        $clusterMenuStretchedColour = $enabledColour
                    }
                    else
                    {
                        $menuItem38 = "Stretch $($clusterObject.determinedClusterConfig) Cluster (Disabled: Not applicable based on loaded workbook)"
                        $clusterMenuStretchedColour = $disabledColour    
                    }
                    $clusterMenuCommissionHostsColour = $enabledColour
                    $clusterMenuSingleRackHCIColour = $disabledColour
                    $clusterMenuSingleRackStorageColour = $enabledColour
                    $clusterMenuSingleRackComputeColour = $disabledColour
                    $clusterMenuMultiRackHCIColour = $disabledColour
                    $clusterMenuMultiRackStorageColour = $disabledColour
                    $clusterMenuMultiRackComputeColour = $disabledColour
                }
                elseIf ($clusterObject.determinedClusterConfig -eq "Single-Rack Compute Only")
                {
                    $menuItem31 = "Commission Hosts"
                    $menuItem32 = "Single-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem33 = "Single-Rack vSAN Storage Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem34 = "Single-Rack Compute Only Cluster"
                    $menuItem35 = "Multi-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem36 = "Multi-Rack vSAN Storage Cluster (Disabled: Not supported)"
                    $menuItem37 = "Multi-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook) (Future)"
                    $menuItem38 = "Stretch $($clusterObject.determinedClusterConfig) Cluster (Disabled: Not Supported)"
                    $clusterMenuStretchedColour = $disabledColour
                    $clusterMenuCommissionHostsColour = $enabledColour
                    $clusterMenuSingleRackHCIColour = $disabledColour
                    $clusterMenuSingleRackStorageColour = $disabledColour
                    $clusterMenuSingleRackComputeColour = $enabledColour
                    $clusterMenuMultiRackHCIColour = $disabledColour
                    $clusterMenuMultiRackStorageColour = $disabledColour
                    $clusterMenuMultiRackComputeColour = $disabledColour
                }
                elseIf ($clusterObject.determinedClusterConfig -eq "Stretched Compute Only")
                {
                    $menuItem31 = "Commission Hosts"
                    $menuItem32 = "Single-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem33 = "Single-Rack vSAN Storage Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem34 = "Single-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem35 = "Multi-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem36 = "Multi-Rack vSAN Storage Cluster (Disabled: Not supported)"
                    $menuItem37 = "Multi-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook) (Future)"
                    $menuItem38 = "Single Operation $($clusterObject.determinedClusterConfig) Cluster"
                    $clusterMenuStretchedColour = $enabledColour
                    $clusterMenuCommissionHostsColour = $enabledColour
                    $clusterMenuSingleRackHCIColour = $disabledColour
                    $clusterMenuSingleRackStorageColour = $disabledColour
                    $clusterMenuSingleRackComputeColour = $disabledColour
                    $clusterMenuMultiRackHCIColour = $disabledColour
                    $clusterMenuMultiRackStorageColour = $disabledColour
                    $clusterMenuMultiRackComputeColour = $disabledColour
                }
                elseIf ($clusterObject.determinedClusterConfig -eq "Multi-Rack HCI")
                { 
                    $menuItem31 = "Commission Hosts"
                    $menuItem32 = "Single-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem33 = "Single-Rack vSAN Storage Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem34 = "Single-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem35 = "Multi-Rack HCI Cluster"
                    $menuItem36 = "Multi-Rack vSAN Storage Cluster (Disabled: Not supported)"
                    $menuItem37 = "Multi-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook) (Future)"
                    $menuItem38 = "Stretch $($clusterObject.determinedClusterConfig) Cluster (Disabled: Not supported)"
                    $clusterMenuStretchedColour = $disabledColour
                    $clusterMenuCommissionHostsColour = $enabledColour
                    $clusterMenuSingleRackHCIColour = $disabledColour
                    $clusterMenuSingleRackStorageColour = $disabledColour
                    $clusterMenuSingleRackComputeColour = $disabledColour
                    $clusterMenuMultiRackHCIColour = $enabledColour
                    $clusterMenuMultiRackStorageColour = $disabledColour
                    $clusterMenuMultiRackComputeColour = $disabledColour
                }
                elseif ($clusterObject.determinedClusterConfig -eq "Multi-Rack vSAN Storage")
                {
                    $menuItem31 = "Commission Hosts"
                    $menuItem32 = "Single-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem33 = "Single-Rack vSAN Storage Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem34 = "Single-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem35 = "Multi-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem36 = "Multi-Rack vSAN Storage Cluster (Disabled: Not supported)"
                    $menuItem37 = "Multi-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook) (Future)"
                    $menuItem38 = "Stretch $($clusterObject.determinedClusterConfig) Cluster (Disabled: Not supported)"
                    $clusterMenuStretchedColour = $disabledColour
                    $clusterMenuCommissionHostsColour = $enabledColour
                    $clusterMenuSingleRackHCIColour = $disabledColour
                    $clusterMenuSingleRackStorageColour = $disabledColour
                    $clusterMenuSingleRackComputeColour = $disabledColour
                    $clusterMenuMultiRackHCIColour = $disabledColour
                    $clusterMenuMultiRackStorageColour = $disabledColour
                    $clusterMenuMultiRackComputeColour = $disabledColour
                }
                elseIf ($clusterObject.determinedClusterConfig -eq "Multi-Rack Compute Only")
                {
                    $menuItem31 = "Commission Hosts"
                    $menuItem32 = "Single-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem33 = "Single-Rack vSAN Storage Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem34 = "Single-Rack Compute Only Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem35 = "Multi-Rack HCI Cluster (Disabled: Not applicable based on loaded workbook)"
                    $menuItem36 = "Multi-Rack vSAN Storage Cluster (Disabled: Not supported)"
                    $menuItem37 = "Multi-Rack Compute Only Cluster"
                    $menuItem38 = "Stretch $($clusterObject.determinedClusterConfig) Cluster (Disabled: Not supported)"
                    $clusterMenuStretchedColour = $disabledColour
                    $clusterMenuCommissionHostsColour = $enabledColour
                    $clusterMenuSingleRackHCIColour = $disabledColour
                    $clusterMenuSingleRackStorageColour = $disabledColour
                    $clusterMenuSingleRackComputeColour = $disabledColour
                    $clusterMenuMultiRackHCIColour = $disabledColour
                    $clusterMenuMultiRackStorageColour = $disabledColour
                    $clusterMenuMultiRackComputeColour = $enabledColour
                }
            }
            else
            {
                $headingItem04 = "Cluster Creation JSON Generation (Disabled: Not applicable based on loaded workbook)"
                $menuItem30 = "Network Pool"
                $menuItem31 = "Commission Hosts"
                $menuItem32 = "Single-Rack HCI Cluster"
                $menuItem33 = "Single-Rack vSAN Storage Cluster"
                $menuItem34 = "Single-Rack Compute Only Cluster"
                $menuItem35 = "Multi-Rack HCI Cluster"
                $menuItem36 = "Multi-Rack vSAN Storage Cluster"
                $menuItem37 = "Multi-Rack Compute Only Cluster"
                $menuItem38 = "Stretch Cluster"
                $clusterMenuNetworkPoolColour = $disabledColour
                $clusterMenuCommissionHostsColour = $disabledColour
                $clusterMenuSingleRackHCIColour = $disabledColour
                $clusterMenuSingleRackStorageColour = $disabledColour
                $clusterMenuSingleRackComputeColour = $disabledColour
                $clusterMenuMultiRackHCIColour = $disabledColour
                $clusterMenuMultiRackStorageColour = $disabledColour
                $clusterMenuMultiRackComputeColour = $disabledColour
                $clusterMenuStretchedColour = $disabledColour
            }

            $headingItem05 = "Additional Components JSON Generation"

            If (-not $sharedInstanceObject)
            {
                $menuItem40 = "VCF Complete Fleet Deployment (Disabled: No workbook loaded)"
                $completeFleetDayNColour = $disabledColour
            }
            elseIf ($workbookProfile.automationDayNDeployment -eq "Selected")
            {
                $menuItem40 = "VCF Complete Fleet Deployment (Disabled: Not applicable based on loaded workbook)"
                $completeFleetDayNColour = $disabledColour
            }
            elseIf ($workbookProfile.opsAutomationDayNDeployment -eq "Selected")
            {
                If ($sharedInstanceObject.version -like "9.0*")
                {
                    $menuItem40 = "VCF Operations and Automation Post Bringup"
                }
                else
                {
                    $menuItem40 = "VCF Complete Fleet Deployment"
                }
                $completeFleetDayNColour = $enabledColour
            }
            else
            {
                $menuItem40 = "VCF Complete Fleet Deployment (Disabled: Not applicable based on loaded workbook)"
                $completeFleetDayNColour = $disabledColour
            }

            $logsDayNLabel = If ($sharedInstanceObject.version -like "9.0*") { "VCF Operations for Logs" } else { "VCF Log Management" }
            If (-not $sharedInstanceObject)
            {
                $menuItem42 = "VCF Operations for Logs (Disabled: No workbook loaded)"
                $logsDayNColour = $disabledColour
            }
            elseIf ($workbookProfile.logsDayNDeployment -eq "Include")
            {
                $menuItem42 = $logsDayNLabel
                $logsDayNColour = $enabledColour
            }
            elseif ($workbookProfile.logsDayNDeployment -eq "Exclude")
            {
                $menuItem42 = "$logsDayNLabel (Disabled: Not applicable based on loaded workbook)"
                $logsDayNColour = $disabledColour
            }
            else
            {
                $menuItem42 = $logsDayNLabel
                $logsDayNColour = $disabledColour
            }

            If (-not $sharedInstanceObject)
            {
                $menuItem43 = "VCF Operations for Networks (Disabled: No workbook loaded)"
                $networksDayNColour = $disabledColour
            }
            elseIf ($workbookProfile.networksDayNDeployment -eq "Include")
            {
                $menuItem43 = "VCF Operations for Networks"
                $networksDayNColour = $enabledColour
            }
            elseif ($workbookProfile.networksDayNDeployment -eq "Exclude")
            {
                $menuItem43 = "VCF Operations for Networks (Disabled: Not applicable based on loaded workbook)"
                $networksDayNColour = $disabledColour
            }
            else
            {
                $menuItem43 = "VCF Operations for Networks"
                $networksDayNColour = $disabledColour
            }

            If (-not $sharedInstanceObject)
            {
                $menuItem44 = "VCF Identity Broker Appliance (Disabled: No workbook loaded)"
                $idbDayNColour = $disabledColour
            }
            elseIf ($sharedInstanceObject.version -notlike "9.0*")
            {
                $menuItem44 = "VCF Identity Broker Appliance (Disabled: Not applicable for VCF $($sharedInstanceObject.version))"
                $idbDayNColour = $disabledColour
            }
            elseIf ($workbookProfile.idbDayNDeployment -eq "Identity Broker Appliance")
            {
                $menuItem44 = "VCF Identity Broker Appliance"
                $idbDayNColour = $enabledColour
            }
            else
            {
                $menuItem44 = "VCF Identity Broker Appliance (Disabled: Not applicable based on loaded workbook)"
                $idbDayNColour = $disabledColour
            }

            If (-not $sharedInstanceObject)
            {
                $menuItem45 = "VCF Real Time Metrics (Disabled: No workbook loaded)"
                $realTimeMetricsDayNColour = $disabledColour
            }
            elseIf ($sharedInstanceObject.version -like "9.0*")
            {
                $menuItem45 = "VCF Real Time Metrics (Disabled: Not applicable for VCF $($sharedInstanceObject.version))"
                $realTimeMetricsDayNColour = $disabledColour
            }
            elseIf ($workbookProfile.realTimeMetricsDayNDeployment -eq "Include")
            {
                $menuItem45 = "VCF Real Time Metrics"
                $realTimeMetricsDayNColour = $enabledColour
            }
            else
            {
                $menuItem45 = "VCF Real Time Metrics (Disabled: Not applicable based on loaded workbook)"
                $realTimeMetricsDayNColour = $disabledColour
            }
            
            If (-not $sharedInstanceObject)
            {
                $menuItem41 = "VCF Automation Post Bringup (Disabled: No workbook loaded)"
                $automationDayNColour = $disabledColour
            }
            elseIf ($sharedInstanceObject.version -like "9.0*")
            {
                $menuItem41 = "VCF Automation Post Bringup (Disabled: Not applicable for VCF $($sharedInstanceObject.version))"
                $automationDayNColour = $disabledColour
            }
            elseIf ($workbookProfile.automationDayNDeployment -eq "Selected")
            {
                $menuItem41 = "VCF Automation Post Bringup"
                $automationDayNColour = $enabledColour
            }
            else
            {
                $menuItem41 = "VCF Automation Post Bringup (Disabled: Not applicable based on loaded workbook)"
                $automationDayNColour = $disabledColour
            }

            If ($workbookProfile) 
            {
                $specificationText = $workbookProfile.deploymentSpecification
                $instanceText = $workbookProfile.instance
                $operationText = $workbookProfile.granularOperation
                $workbookText = $workbookProfile.chosenWorkBook
            }
            else
            {
                $specificationText = "None"
                $instanceText =  "None"
                $operationText =  "None"
                $workbookText =  "None"
            }

            Write-Host ""; Write-Host " VCF JSON Generator Utility ($version)" -ForegroundColor Yellow
            Write-Host " *************************************** " -ForegroundColor Yellow
            Write-Host " Workbook Loaded: " -nonewline -ForegroundColor Cyan
            Write-Host "$workbookText" -ForegroundColor Green
            Write-Host " Deployment Specification: " -nonewline -ForegroundColor Cyan
            Write-Host "$specificationText" -nonewline -ForegroundColor Green
            Write-Host " | Instance: " -nonewline -ForegroundColor Cyan
            Write-Host "$instanceText"  -nonewline -ForegroundColor Green
            Write-Host " | Operation: " -nonewline -ForegroundColor Cyan
            Write-Host "$operationText" -ForegroundColor Green
            
            Write-Host ""; Write-Host -Object " $headingItem01" -ForegroundColor Yellow
            Write-Host -Object " 01. $menuItem01" -ForegroundColor White
            Write-Host -Object " 02. $menuItem02" -ForegroundColor White
            
            Write-Host ""; Write-Host -Object " $headingItem02" -ForegroundColor Yellow
            Write-Host -Object " 10. $menuItem10" -ForegroundColor $managementMenuItemColour
            Write-Host -Object " 11. $menuItem11" -ForegroundColor $managementMenuNetworkPoolColour
            Write-Host -Object " 12. $menuItem12" -ForegroundColor $managementMenuStretchedClusterColour
            Write-Host -Object " 13. $menuItem13" -ForegroundColor $managementMenuStretchedClusterColour
            Write-Host -Object " 14. $menuItem14" -ForegroundColor $managementMenuEdgeClusterColour
            Write-Host -Object " 15. $menuItem15" -ForegroundColor $managementMenuAviLbColour
            Write-Host -Object " 16. $menuItem16" -ForegroundColor $managementMenuVnaClusterColour
            
            Write-Host ""; Write-Host -Object " $headingItem03" -ForegroundColor Yellow
            Write-Host -Object " 20. $menuItem20" -ForegroundColor $workloadMenuItemColour
            Write-Host -Object " 21. $menuItem21" -ForegroundColor $workloadMenuItemColour
            Write-Host -Object " 22. $menuItem22" -ForegroundColor $workloadMenuItemColour
            Write-Host -Object " 23. $menuItem23" -ForegroundColor $workloadMenuStretchedClusterColour
            Write-Host -Object " 24. $menuItem24" -ForegroundColor $workloadMenuEdgeClusterColour
            Write-Host -Object " 25. $menuItem25" -ForegroundColor $workloadMenuAviLbColour
            Write-Host -Object " 26. $menuItem26" -ForegroundColor $workloadMenuVnaClusterColour

            Write-Host ""; Write-Host -Object " $headingItem04" -ForegroundColor Yellow
            Write-Host -Object " 30. $menuItem30" -ForegroundColor $clusterMenuNetworkPoolColour
            Write-Host -Object " 31. $menuItem31" -ForegroundColor $clusterMenuCommissionHostsColour
            Write-Host -Object " 32. $menuItem32" -ForegroundColor $clusterMenuSingleRackHCIColour
            Write-Host -Object " 33. $menuItem33" -ForegroundColor $clusterMenuSingleRackStorageColour
            Write-Host -Object " 34. $menuItem34" -ForegroundColor $clusterMenuSingleRackComputeColour
            Write-Host -Object " 35. $menuItem35" -ForegroundColor $clusterMenuMultiRackHCIColour
            Write-Host -Object " 36. $menuItem36" -ForegroundColor $clusterMenuMultiRackStorageColour
            Write-Host -Object " 37. $menuItem37" -ForegroundColor $clusterMenuMultiRackComputeColour
            Write-Host -Object " 38. $menuItem38" -ForegroundColor $clusterMenuStretchedColour
            
            Write-Host ""; Write-Host -Object " $headingItem05" -ForegroundColor Yellow
            Write-Host -Object " 40. $menuItem40" -ForegroundColor $completeFleetDayNColour
            Write-Host -Object " 41. $menuItem41" -ForegroundColor $automationDayNColour
            Write-Host -Object " 42. $menuItem42" -ForegroundColor $logsDayNColour
            Write-Host -Object " 43. $menuItem43" -ForegroundColor $networksDayNColour
            Write-Host -Object " 44. $menuItem44" -ForegroundColor $idbDayNColour
            Write-Host -Object " 45. $menuItem45" -ForegroundColor $realTimeMetricsDayNColour
            
            Write-Host -Object ''
            $MenuInput = Read-Host -Prompt ' Select Option (or Q to go Quit)'
            $MenuInput = $MenuInput -replace "`t|`n|`r",""
            If ($MenuInput -like "0*") {$MenuInput = ($MenuInput -split("0"),2)[1]}
            Switch ($MenuInput)
            {
                1 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > Load Planning & Preparation Workbook  > $menuItem01" -Foregroundcolor Cyan; Write-Host -Object ''
                    Show-PnPFilesInFolder
                    If ($Global:xlsxFilesExist -eq $true)
                    {
                        Get-PnPInputFileInputs
                    }                    
                    anykey
                }
                2 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > Load Planning & Preparation Workbook  > $menuItem02" -Foregroundcolor Cyan; Write-Host -Object ''
                    New-TransferExcelContents
                    anykey
                }
                10 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem10" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($managementObject -and $sharedInstanceObject)
                    {
                        New-ManagementDomainJsonFile -instanceObject $managementObject -sharedInstanceObject $sharedInstanceObject                        
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                11 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem11" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($managementObject)
                    {
                        New-NetworkPoolJsonFile -instanceObject $managementObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                12 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem12" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($managementObject)
                    {
                        New-RackBasedHostCommissioning -instanceObject $managementObject -az "az2"
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                13
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem13" -Foregroundcolor Cyan; Write-Host -Object ''
                    If (($managementObject) -and ($managementObject.stretchCluster.required))
                    {
                        New-StretchedClusterJsonFile -instanceObject $managementObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                14
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem14" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($managementObject.edgecluster)
                    {
                        New-CentralizedTransitGatewayJsonFile -instanceObject $managementObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                15
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem15" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($managementObject -and ($workbookProfile.mgmtAviLbDeployment -eq "Include"))
                    {
                        New-AviLbJsonFile -instanceObject $managementObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                16
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem16" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($managementMenuVnaClusterColour -eq $enabledColour)
                    {
                        Try
                        {
                            $null = New-DistributedTransitGatewayJsonFile -instanceObject $managementObject
                        }
                        Catch
                        {
                            LogMessage -type ERROR -message $_.Exception.Message
                        }
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a Planning & Preparation Workbook with Distributed Transit Gateway and VNA settings for this domain."
                    }
                    anykey
                }
                20 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem20" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($workloadObject)
                    {
                        New-NetworkPoolJsonFile -instanceObject $workloadObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                21 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem21" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($workloadObject)
                    {
                        New-RackBasedHostCommissioning -instanceObject $workloadObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                22 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem22" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($workloadObject)
                    {
                        New-WorkloadDomainJsonFile -instanceObject $workloadObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                23
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem23" -Foregroundcolor Cyan; Write-Host -Object ''
                    If (($workloadObject) -and ($workloadObject.stretchCluster.required))
                    {
                        New-StretchedClusterJsonFile -instanceObject $workloadObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                24
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem24" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($workloadObject.edgecluster)
                    {
                        New-CentralizedTransitGatewayJsonFile -instanceObject $workloadObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                25
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem25" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($workloadObject -and ($workbookProfile.wldAviLbDeployment -eq "Include"))
                    {
                        New-AviLbJsonFile -instanceObject $workloadObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                26
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem26" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($workloadMenuVnaClusterColour -eq $enabledColour)
                    {
                        Try
                        {
                            $null = New-DistributedTransitGatewayJsonFile -instanceObject $workloadObject
                        }
                        Catch
                        {
                            LogMessage -type ERROR -message $_.Exception.Message
                        }
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a Planning & Preparation Workbook with Distributed Transit Gateway and VNA settings for this domain."
                    }
                    anykey
                }
                30 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem30" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($clusterObject.networkPoolCreationRequired -eq $true)
                    {
                        New-NetworkPoolJsonFile -instanceObject $clusterObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                31 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem31" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($clusterObject)
                    {
                        New-RackBasedHostCommissioning -instanceObject $clusterObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                32 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem32" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($clusterObject.determinedClusterConfig -eq "Single-Rack HCI")
                    {
                        New-L2vSphereClusterJsonFile -clusterObject $clusterObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                33 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem33" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($clusterObject.determinedClusterConfig -eq "Single-Rack vSAN Storage")
                    {
                        New-L2vSphereClusterJsonFile -clusterObject $clusterObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                34 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem34" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($clusterObject.determinedClusterConfig -eq "Single-Rack Compute Only")
                    {
                        New-L2vSphereClusterJsonFile -clusterObject $clusterObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                35 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem35" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($clusterObject.determinedClusterConfig -eq "Multi-Rack HCI")
                    {
                        New-L3vSphereClusterJsonFile -clusterObject $clusterObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                <# 36 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem36" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($clusterObject.determinedClusterConfig -eq "Multi-Rack vSAN Storage")
                    {
                        New-L3vSphereClusterJsonFile -clusterObject $clusterObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                } #>
                37 {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem37" -Foregroundcolor Cyan; Write-Host -Object ''
                    If ($clusterObject.determinedClusterConfig -eq "Multi-Rack Compute Only")
                    {
                        New-L3vSphereClusterJsonFile -clusterObject $clusterObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                38
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem38" -Foregroundcolor Cyan; Write-Host -Object ''
                    If (($clusterObject) -and ($($clusterObject.determinedClusterConfig -eq "Stretched Compute Only")))
                    {
                        New-SingleOperationStretchedComputeClusterJsonFile -clusterObject $clusterObject
                    }
                    elseIf (($clusterObject) -and ($clusterObject.stretchCluster.required) -and ($($clusterObject.determinedClusterConfig -notlike "Multi*")))
                    {
                        New-StretchedClusterJsonFile -instanceObject $clusterObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                40
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem40" -Foregroundcolor Cyan; Write-Host -Object ''
                    If (($sharedInstanceObject) -and ($workbookProfile.automationDayNDeployment -ne "Selected") -and ($workbookProfile.opsAutomationDayNDeployment -eq "Selected"))
                    {
                        If ($sharedInstanceObject.version -like "9.0*")
                        {
                            New-DayNOpsAndAutomationJsonFile -sharedInstanceObject $sharedInstanceObject
                        }
                        else
                        {
                            New-DayNCompleteFleet -sharedInstanceObject $sharedInstanceObject -managementObject $managementObject
                        }
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                41
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem41" -Foregroundcolor Cyan; Write-Host -Object ''
                    If (($sharedInstanceObject) -and ($sharedInstanceObject.version -notlike "9.0*") -and ($workbookProfile.automationDayNDeployment -eq "Selected"))
                    {
                        New-DayNAutomationModernJsonFile -sharedInstanceObject $sharedInstanceObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                42
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem42" -Foregroundcolor Cyan; Write-Host -Object ''
                    If (($sharedInstanceObject) -and ($workbookProfile.logsDayNDeployment -eq "Include"))
                    {
                        If ($sharedInstanceObject.version -like "9.0*")
                        {
                            New-DayNLogsLegacyJsonFile -sharedInstanceObject $sharedInstanceObject
                        }
                        else
                        {
                            New-DayNLogsModernJsonFile -sharedInstanceObject $sharedInstanceObject
                        }
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                43
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem43" -Foregroundcolor Cyan; Write-Host -Object ''
                    If (($sharedInstanceObject) -and ($workbookProfile.networksDayNDeployment -eq "Include"))
                    {
                        If ($sharedInstanceObject.version -like "9.0*")
                        {
                            New-DayNNetworksLegacyJsonFile -sharedInstanceObject $sharedInstanceObject
                        }
                        else
                        {
                            New-DayNNetworksModernJsonFile -sharedInstanceObject $sharedInstanceObject
                        }
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                44
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem44" -Foregroundcolor Cyan; Write-Host -Object ''
                    If (($sharedInstanceObject) -and ($sharedInstanceObject.version -like "9.0*") -and ($workbookProfile.idbDayNDeployment -eq "Identity Broker Appliance"))
                    {
                        New-DayNIdbJsonFile -sharedInstanceObject $sharedInstanceObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                45
                {
                    Clear-Host; Write-Host `n " Version $utilityBuild > VCF JSON File Generation > $menuItem45" -Foregroundcolor Cyan; Write-Host -Object ''
                    If (($sharedInstanceObject) -and ($sharedInstanceObject.version -notlike "9.0*") -and ($workbookProfile.realTimeMetricsDayNDeployment -eq "Include"))
                    {
                        New-DayNRealTimeMetrics -sharedInstanceObject $sharedInstanceObject
                    }
                    else
                    {
                        LogMessage -type ERROR -message "Please load a relevant Planning & Preparation Workbook and try again"
                    }
                    anykey
                }
                Q {
                    $Host.UI.RawUI.WindowTitle = $Global:originalWindowTitle
                    Break
                }
            }
        }
        Until ($MenuInput -eq 'Q')
    }

    #Execute
    Clear-Host
    If ([System.Environment]::OSVersion.Platform -eq 'Win32NT')
    {
        Set-ConsoleParameters
    }
    Remove-Variable workbookProfile -scope Global -ErrorAction SilentlyContinue
    Remove-Variable chosenWorkBook -scope Global -ErrorAction SilentlyContinue
    Remove-Variable sharedInstanceObject -scope Global -ErrorAction SilentlyContinue
    Remove-Variable managementObject -scope Global -ErrorAction SilentlyContinue
    Remove-Variable workloadObject -scope Global -ErrorAction SilentlyContinue
    Remove-Variable clusterObject -scope Global -ErrorAction SilentlyContinue
    New-JsonGenerationMenu
}
Export-ModuleMember -function Start-VCFJsonGeneration
#EndRegion Exported Functions

#Region Common Supporting Functions
Function Set-ConsoleParameters
{
    $ErrorActionPreference = "Stop"
    #Set-Item wsman:\localhost\client\trustedhosts * -Force
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    # Change size, buffer and Background
        If ($Env:OS = "Windows_NT")
        {
        #ideal dimensions
        $Height = 60
        $Width = 190

        $console = $host.ui.rawui
        $ConBuffer  = $console.BufferSize
        $ConSize = $console.WindowSize
        
        $currWidth = $ConSize.Width
        $currHeight = $ConSize.Height
        
        # if height is too large, set to max allowed size
        if ($Height -gt $host.UI.RawUI.MaxPhysicalWindowSize.Height) {
            $Height = $host.UI.RawUI.MaxPhysicalWindowSize.Height
        }
        
        # if width is too large, set to max allowed size
        if ($Width -gt $host.UI.RawUI.MaxPhysicalWindowSize.Width) {
            $Width = $host.UI.RawUI.MaxPhysicalWindowSize.Width
        }
        
        # If the Buffer is wider than the new console setting, first reduce the width
        If ($ConBuffer.Width -gt $Width ) {
        $currWidth = $Width
        }
        # If the Buffer is higher than the new console setting, first reduce the height
        If ($ConBuffer.Height -gt $Height ) {
            $currHeight = $Height
        }
        # initial resizing if needed
        $host.UI.RawUI.WindowSize = New-Object System.Management.Automation.Host.size($currWidth,$currHeight)
        
        # Set the Buffer
        $host.UI.RawUI.BufferSize = New-Object System.Management.Automation.Host.size($Width,2000)
        
        # Now set the WindowSize
        $host.UI.RawUI.WindowSize = New-Object System.Management.Automation.Host.size($Width,$Height)

        $ConColour = $Console.BackgroundColor
        $Console.BackgroundColor = "Black"
        $Global:originalWindowTitle = $Host.UI.RawUI.WindowTitle
        $Host.UI.RawUI.WindowTitle = "VCF JSON Generator Utility $version"
        }
}

Function anyKey
{
    Write-Host ''; Write-Host -Object ' Press any key to continue/return to menu...' -ForegroundColor Yellow; Write-Host '';
    If ($headlessPassed){
        $response = if (!$clioptions) { Read-Host } else { "" }
    } else {
        $null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
    }
}

Function LogMessage
{
    Param (
        [Parameter (Mandatory = $true)] [AllowEmptyString()] [String]$message,
        [Parameter (Mandatory = $false)] [ValidateSet("INFO", "ERROR", "WARNING", "EXCEPTION","ADVISORY","NOTE","QUESTION","WAIT")] [String]$type = "INFO",
        [Parameter (Mandatory = $false)] [String]$colour,
        [Parameter (Mandatory = $false)] [Switch]$skipnewline
    )

    If (!$colour) {
        $colour = "92m" #Green
    }

    If ($type -eq "INFO")
    {
        $messageColour = "92m" #Green
    }
    elseIf ($type -in "ERROR","EXCEPTION")
    {
        $messageColour = "91m" # Red
    }
    elseIf ($type -in "WARNING","ADVISORY","QUESTION")
    {
        $messageColour = "93m" #Yellow
    }
    elseIf ($type -in "NOTE","WAIT")
    {
        $messageColour = "97m" # White
    }

    If (!$threadTag) {$threadTag = "..."; $threadColour = "97m"}

    $ESC = [char]0x1b
    $timestampColour = "97m"

    $timeStamp = Get-Date -Format "MM-dd-yyyy_HH:mm:ss"

    $threadTag = $threadTag.toUpper()
    If ($skipnewline)
    {
        Write-Host -NoNewline "$ESC[${timestampcolour} [$timestamp]$ESC[${threadColour} [$threadTag]$ESC[${messageColour} [$type] $message$ESC[0m"
    }
    else
    {
        Write-Host "$ESC[${timestampcolour} [$timestamp]$ESC[${threadColour} [$threadTag]$ESC[${messageColour} [$type] $message$ESC[0m"
    }
}

Function catchWriter
{
    Param (
        [Parameter (mandatory = $true)] [PSObject]$object
    )
    $lineNumber = $object.InvocationInfo.ScriptLineNumber
    $lineText = $object.InvocationInfo.Line.trim()
    $errorMessage = $object.Exception.Message
    LogMessage -Type EXCEPTION -Message "Error at Script Line $lineNumber"
    LogMessage -Type EXCEPTION -Message "Relevant Command: $lineText"
    LogMessage -Type EXCEPTION -Message "Error Message: $errorMessage"
}

Function Get-InstalledSoftware
{
    $software = @()
    $reg = [Microsoft.Win32.RegistryKey]::OpenRemoteBaseKey('LocalMachine', $env:COMPUTERNAME)
    $apps = $reg.OpenSubKey("SOFTWARE\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall").GetSubKeyNames()
    foreach ($app in $apps) {
        $program = $reg.OpenSubKey("SOFTWARE\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\$app")
        $name = $program.GetValue('DisplayName')
        $software += $name
    }
    $reg = [Microsoft.Win32.RegistryKey]::OpenRemoteBaseKey('LocalMachine', $env:COMPUTERNAME)
    $apps = $reg.OpenSubKey("SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall").GetSubKeyNames()
    foreach ($app in $apps) {
        $program = $reg.OpenSubKey("SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$app")
        $name = $program.GetValue('DisplayName')
        $software += $name
    }
    $reg = [Microsoft.Win32.RegistryKey]::OpenRemoteBaseKey('CurrentUser', $env:COMPUTERNAME)
    $apps = $reg.OpenSubKey("SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall").GetSubKeyNames()
    foreach ($app in $apps) {
        $program = $reg.OpenSubKey("SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$app")
        $name = $program.GetValue('DisplayName')
        $software += $name
    }
    Return $software
}

Function Filter-X509()
{
    begin
    {
        $doOutput = $false
    }
    process
    {
        if ( $_.Contains("-----BEGIN CERTIFICATE-----") )
        {
            $doOutput = $true
        }
        if ($doOutput)
        {
            Write-Output $_
        }
        if ( $_.Contains("-----END CERTIFICATE-----") )
        {
            $doOutput = $false
        }
    }
    end
    {
        if ($doOutput)
        {
            throw "still printing certificate"
        }
    }
}

Function cidrToMask 
{
    Param (
        [Parameter (Mandatory = $true)] [String]$cidr
    )

    $subnetMasks = @(
        ($32 = @{ cidr = "32"; mask = "255.255.255.255" }),
        ($31 = @{ cidr = "31"; mask = "255.255.255.254" }),
        ($30 = @{ cidr = "30"; mask = "255.255.255.252" }),
        ($29 = @{ cidr = "29"; mask = "255.255.255.248" }),
        ($28 = @{ cidr = "28"; mask = "255.255.255.240" }),
        ($27 = @{ cidr = "27"; mask = "255.255.255.224" }),
        ($26 = @{ cidr = "26"; mask = "255.255.255.192" }),
        ($25 = @{ cidr = "25"; mask = "255.255.255.128" }),
        ($24 = @{ cidr = "24"; mask = "255.255.255.0" }),
        ($23 = @{ cidr = "23"; mask = "255.255.254.0" }),
        ($22 = @{ cidr = "22"; mask = "255.255.252.0" }),
        ($21 = @{ cidr = "21"; mask = "255.255.248.0" }),
        ($20 = @{ cidr = "20"; mask = "255.255.240.0" }),
        ($19 = @{ cidr = "19"; mask = "255.255.224.0" }),
        ($18 = @{ cidr = "18"; mask = "255.255.192.0" }),
        ($17 = @{ cidr = "17"; mask = "255.255.128.0" }),
        ($16 = @{ cidr = "16"; mask = "255.255.0.0" }),
        ($15 = @{ cidr = "15"; mask = "255.254.0.0" }),
        ($14 = @{ cidr = "14"; mask = "255.252.0.0" }),
        ($13 = @{ cidr = "13"; mask = "255.248.0.0" }),
        ($12 = @{ cidr = "12"; mask = "255.240.0.0" }),
        ($11 = @{ cidr = "11"; mask = "255.224.0.0" }),
        ($10 = @{ cidr = "10"; mask = "255.192.0.0" }),
        ($9 = @{ cidr = "9"; mask = "255.128.0.0" }),
        ($8 = @{ cidr = "8"; mask = "255.0.0.0" }),
        ($7 = @{ cidr = "7"; mask = "254.0.0.0" }),
        ($6 = @{ cidr = "6"; mask = "252.0.0.0" }),
        ($5 = @{ cidr = "5"; mask = "248.0.0.0" }),
        ($4 = @{ cidr = "4"; mask = "240.0.0.0" }),
        ($3 = @{ cidr = "3"; mask = "224.0.0.0" }),
        ($2 = @{ cidr = "2"; mask = "192.0.0.0" }),
        ($1 = @{ cidr = "1"; mask = "128.0.0.0" }),
        ($0 = @{ cidr = "0"; mask = "0.0.0.0" })
    )
    $foundMask = $subnetMasks | Where-Object { $_.'cidr' -eq $cidr }
    Return $foundMask.mask
}

Function Get-NetworkDetailsFromGateway
{
    Param (
        [Parameter (Mandatory = $true)] [String]$gatewayCidr
    )

    $parts = $gatewayCidr -split '/'
    If ($parts.Count -ne 2)
    {
        LogMessage -type ERROR -message "Invalid input '$gatewayCidr'. Expected format: <gateway>/<prefix>, e.g. 192.168.1.1/24"
    }

    $gwAddress  = $parts[0]
    $cidrPrefix = $parts[1]

    $netmask = cidrToMask -cidr $cidrPrefix

    $gwOctets   = $gwAddress -split '\.'
    $maskOctets = $netmask   -split '\.'

    $networkOctets = @()
    For ($i = 0; $i -lt 4; $i++)
    {
        $networkOctets += ([int]$gwOctets[$i] -band [int]$maskOctets[$i])
    }
    $networkAddress = $networkOctets -join '.'

    $result = New-Object -TypeName PSObject
    $result | Add-Member -NotePropertyName 'netmask'  -NotePropertyValue $netmask
    $result | Add-Member -NotePropertyName 'cidr'     -NotePropertyValue "$networkAddress/$cidrPrefix"
    $result | Add-Member -NotePropertyName 'network'  -NotePropertyValue $networkAddress
    $result | Add-Member -NotePropertyName 'gw'       -NotePropertyValue $gwAddress

    Return $result
}

Function New-BasicAuthHeader
{
    Param(
    [Parameter (Mandatory=$true)]
    [String] $username,
    [Parameter (Mandatory=$true)]
    [String] $password
    )
    $base64AuthInfo = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(("{0}:{1}" -f $username,$password))) # Create Basic Authentication Encoded Credentials
    $headers = @{"Accept" = "application/json"}
    $headers.Add("Authorization", "Basic $base64AuthInfo")
    
    Return $headers
}

Function New-VCFToken {
    
    Param (
        [Parameter (Mandatory = $true)] [ValidateNotNullOrEmpty()] [String]$fqdn,
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$username,
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$password,
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [Switch]$skipCertificateCheck
    )

    if ( -not $PsBoundParameters.ContainsKey("username") -or ( -not $PsBoundParameters.ContainsKey("password"))) {
        $creds = Get-Credential # Request Credentials
        $username = $creds.UserName.ToString()
        $password = $creds.GetNetworkCredential().password
    }

    if ($PsBoundParameters.ContainsKey("skipCertificateCheck")) {
        if (-not("placeholder" -as [type])) {
            add-type -TypeDefinition @"
using System;
using System.Net;
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;

public static class Placeholder {
    public static bool ReturnTrue(object sender,
        X509Certificate certificate,
        X509Chain chain,
        SslPolicyErrors sslPolicyErrors) { return true; }

    public static RemoteCertificateValidationCallback GetDelegate() {
        return new RemoteCertificateValidationCallback(Placeholder.ReturnTrue);
    }
}
"@
}
        [System.Net.ServicePointManager]::ServerCertificateValidationCallback = [placeholder]::GetDelegate()
    }

    $Global:sddcManager = $fqdn
    $headers = @{"Content-Type" = "application/json" }
    $uri = "https://$sddcManager/v1/tokens" # Set URI for executing an API call to validate authentication
    $body = '{"username": "' + $username + '","password": "' + $password + '"}'

    Try {
        # Checking authentication with SDDC Manager
        if ($PSEdition -eq 'Core') {
            $response = Invoke-RestMethod -Method POST -Uri $uri -Headers $headers -Body $body -SkipCertificateCheck # PS Core has -SkipCertificateCheck implemented
            $Global:accessToken = $response.accessToken
            $Global:refreshToken = $response.refreshToken.id
        } else {
            $response = Invoke-RestMethod -Method POST -Uri $uri -Headers $headers -Body $body
            $Global:accessToken = $response.accessToken
            $Global:refreshToken = $response.refreshToken.id
        }
        if ($response.accessToken) {
            Write-Output "Successfully Requested New API Token From SDDC Manager: $sddcManager"
        }
    } Catch {
        ResponseException -object $_
    }
}

Function New-VCFBearerAuthHeader {
    $Global:headers = @{"Accept" = "application/json" }
    $Global:headers.Add("Authorization", "Bearer $accessToken")
}

Function New-RackBasedHostCommissioning
{
    Param (
        [Parameter(Mandatory = $true)][Object]$instanceObject,
        [Parameter(Mandatory = $false)][string]$az,
        [Parameter(Mandatory = $false)][switch]$userPromptBypass,
        [Parameter(Mandatory = $false)][bool]$componentInterrogationEnabled
    )
    Remove-Variable commissionNestedHosts -errorAction silentlyContinue

    If (!$userPromptBypass)
    {
        Do
        {
            LogMessage -Type QUESTION -Message "Do you wish to create a commissioning JSON for submission via API (A) or UI (U)? " -skipnewline
            $jsonMode = Read-Host    
        } Until ($jsonMode -in "A","U")
        Do
        {
            LogMessage -Type QUESTION -Message "Do you wish to retrieve network pool IDs from SDDC Manager? (Y/N): " -skipnewline
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }
    else
    {
        $sddcMgrFqdn = $instanceObject.sddcManager.fqdn
        $sddcMgrUser = $instanceObject.sddcManager.adminUser
        $decodedPassword = $instanceObject.sddcManager.adminPassword
        $jsonMode = "A"
    }
    If ($componentInterrogationEnabled)
    {
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "SDDC Manager FQDN: " -skipnewline
                $sddcMgrFqdn = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator: " -skipnewline
                $sddcMgrUser = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator password: " -skipnewline
                $adminPassword = Read-Host -AsSecureString
                $decodedPassword = New-DecodedPassword -securePassword $adminPassword
                New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
                If (!($accessToken))
                {
                    LogMessage -type ERROR -message "Failed to connect to $sddcMgrFqdn. Please check details and try again"
                }
            } Until ($accessToken)
        }
        else
        {
            New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
        }
    }

    If (!($az))
    {
        If ($instanceObject.az2)
        { 
            $azs = @("az1","az2") 
        }
        else
        {
            $azs = @("az1")
        }
    }
    else
    {
        $azs = @($az)
    }
    
    Foreach ($az in $azs)
    {
        $selectedRackArray = @(($instanceObject.$($az) | Get-Member -type NoteProperty).name)
        $commissionNestedHosts = @()
        If (!$exitFunction)
        {
            Foreach ($rack in $selectedRackArray)
            {
                $selectedHostArray = @($instanceObject.$($az).$($rack).hosts)
    
                If (!$exitFunction)
                {
                    If ($instanceObject.vsphereClusters[0].storageModel -eq "VSAN-ESA") 
                    {
                        $vSanTypeObject="VSAN_ESA" 
                    }
                    elseIf ($instanceObject.vsphereClusters[0].storageModel -eq "vSAN Storage Cluster")
                    {
                        $vSanTypeObject="VSAN_MAX"
                    }
                    else
                    {
                        $vSanTypeObject="VSAN"
                    }
        
                    If ($componentInterrogationEnabled)
                    {
                        LogMessage -Type INFO -Message "Obtaining Network Pool ID from SDDC Manager for pool $($instanceObject.$($az).$($rack).network.vcfNetworkPoolName): Found"
                        $networkPool = (Get-VCFNetworkPoolDetails | Where-Object { $_.name -eq $instanceObject.$($az).$($rack).network.vcfNetworkPoolName }).id
                    }
                    else
                    {
                        $networkPool = '<--ENTER-NETWORK-POOL-ID-HERE-->'
                    }
    
                    Foreach ($selectedHost in $selectedHostArray)
                    {
                        $commissionNestedHosts += [pscustomobject]@{
                            "fqdn" = $selectedHost.fqdn
                            "username" = "root"
                            "storageType" = $vSanTypeObject
                            "password" = $instanceObject.hostCredentials.esxiPassword
                            'networkPoolName' = $instanceObject.$($az).$($rack).network.vcfNetworkPoolName
                            'networkPoolId'   = $networkPool
                        } 
                    }
                Remove-Variable selectedHostArray
                }
            }
    
            If (!$exitFunction)
            {
                
                If ($jsonMode -eq "A")
                {
                    #Create API JSON Spec
                    LogMessage -Type INFO -Message "Exporting API Commissioning JSON to commissionHostSpec-$($instanceObject.vsphereClusters[0].clustername)-$($az)-api.json"
                    ConvertTo-Json $commissionNestedHosts -Depth 10 | Out-File -FilePath "commissionHostSpec-$($instanceObject.vsphereClusters[0].clustername)-$($az)-api.json"
                }
                else
                {
                    #Create UI JSON Spec
                    $uiSpecObject = @()
                    $uiSpecObject += [pscustomobject]@{
                        'hosts' = $commissionNestedHosts
                    }                
                    $uiSpecObject[0].hosts = $uiSpecObject.hosts | ForEach-Object {            
                        $_ | Select-Object @{Name = 'fqdn'; Expression = {$_.fqdn}}, 'username', 'storageType', 'password', 'networkPoolName'
                    } | Select-Object -Skip 0
                    LogMessage -Type INFO -Message "Exporting UI Commissioning JSON to commissionHostSpec-$($instanceObject.vsphereClusters[0].clustername)-$($az)-ui.json"
                    $uiSpecObject | Convertto-json -depth 10 | Out-File -FilePath "commissionHostSpec-$($instanceObject.vsphereClusters[0].clustername)-$($az)-ui.json"    
                }
                LogMessage -Type NOTE -Message "Completed the Process of Generating the Commissioning JSON"
            }
        }
    }
}

Function New-DecodedPassword
{
    Param (
        [Parameter (Mandatory = $true)] [securestring]$securePassword
    )
    If ([System.Environment]::OSVersion.Platform -eq 'Win32NT')
    {
        $BSTR = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePassword)
        $decodedPassword = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($BSTR)
    }
    else
    {
        $serializedSecureString = $securePassword | ConvertFrom-SecureString
        $byteArray = [byte[]] -split ($serializedSecureString -replace '..', '0x$& ')
        $decodedPassword = [System.Text.Encoding]::Unicode.GetString($byteArray)
    }
    Return $decodedPassword
}
#EndRegion Common Supporting Functions

#Region Supporting SDDC Manager Functions
Function Get-VCFHostDetails {
    [CmdletBinding(DefaultParametersetname = "Default")]

    Param (
        [Parameter (Mandatory = $false, ParameterSetName = "fqdn")] [ValidateNotNullOrEmpty()] [String]$fqdn,
        [Parameter (Mandatory = $false, ParameterSetName = "status")] [ValidateSet('ASSIGNED', 'UNASSIGNED_USEABLE', 'UNASSIGNED_UNUSEABLE', IgnoreCase = $false)] [String]$Status,
        [Parameter (Mandatory = $false, ParameterSetName = "id")] [ValidateNotNullOrEmpty()] [String]$id
    )

    Try {
        New-VCFBearerAuthHeader # Set the Accept and Authorization headers.
        $uri = "https://$sddcManager/v1/hosts"

        Switch ( $PSCmdlet.ParameterSetName ) {
            "id" {
                # Add id to uri.
                $uri += "/$id"
            }
            "status" {
                # Add status to uri.
                $uri += "?status=$status"
            }
        }

        $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers

        Switch ( $PSCmdlet.ParameterSetName ) {
            "id" {
                # When there is an id, it is directly the response.
                $response
            }
            "fqdn" {
                # When there is an fqdn, we need to filter the response.
                $response.elements | Where-Object { $_.fqdn -eq $fqdn }
            }
            Default {
                $response.elements
            }
        }
    } Catch {
        ResponseException -object $_
    }
}

Function Get-VCFNetworkPoolDetails {
    Param (
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$name,
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$id
    )

    Try {
        New-VCFBearerAuthHeader # Set the Accept and Authorization headers.
        if ( -not $PsBoundParameters.ContainsKey("name") -and ( -not $PsBoundParameters.ContainsKey("id"))) {
            $uri = "https://$sddcManager/v1/network-pools"
            $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
            $response.elements
        }
        if ($PsBoundParameters.ContainsKey("id")) {
            $uri = "https://$sddcManager/v1/network-pools/$id"
            $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
            $response
        }
        if ($PsBoundParameters.ContainsKey("name")) {
            $uri = "https://$sddcManager/v1/network-pools"
            $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
            $response.elements | Where-Object { $_.name -eq $name }
        }
    } Catch {
        ResponseException -object $_
    }
}

Function Get-VCFPersonalityDetails {
    Param (
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$id
    )

    Try {
        New-VCFBearerAuthHeader # Set the Accept and Authorization headers.
        if ( -not $PsBoundParameters.ContainsKey("id")) {
            $uri = "https://$sddcManager/v1/personalities"
            $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
            $response.elements
        }
        if ($PsBoundParameters.ContainsKey("id")) {
            $uri = "https://$sddcManager/v1/personalities/$id"
            $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
            $response
        }
    } Catch {
        ResponseException -object $_
    }
}

Function Get-VCFWorkloadDomainDetails {

    Param (
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$name,
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$id,
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [Switch]$endpoints
    )

    Try {
        New-VCFBearerAuthHeader # Set the Accept and Authorization headers.
        if ($PsBoundParameters.ContainsKey("name")) {
            $uri = "https://$sddcManager/v1/domains"
            $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
            $response.elements | Where-Object { $_.name -eq $name }
        }
        if ($PsBoundParameters.ContainsKey("id")) {
            $uri = "https://$sddcManager/v1/domains/$id"
            $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
            $response
        }
        if ( -not $PsBoundParameters.ContainsKey("name") -and ( -not $PsBoundParameters.ContainsKey("id"))) {
            $uri = "https://$sddcManager/v1/domains"
            $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
            $response.elements
        }
        if ( $PsBoundParameters.ContainsKey("id") -and ( $PsBoundParameters.ContainsKey("endpoints"))) {
            $uri = "https://$sddcManager/v1/domains/$id/endpoints"
            $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
            $response.elements
        }
    } Catch {
        ResponseException -object $_
    }
}

Function Get-VCFBundleDetails {
    Param (
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$version,
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$componentType
    )
    Try {
        New-VCFBearerAuthHeader
        $uri = "https://$sddcManager/v1/bundles"
        $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
        If ($version -and $componentType) {
            $response.elements | Where-Object { $_.version -like "$version*" -and $_.components.type -contains $componentType }
        } elseIf ($componentType) {
            $response.elements | Where-Object { $_.components.type -contains $componentType }
        } elseIf ($version) {
            $response.elements | Where-Object { $_.version -like "$version*" }
        } else {
            $response.elements
        }
    } Catch {
        ResponseException -object $_
    }
}

Function Get-VCFNsxClusterByDomain {
    Param (
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$domainName
    )
    Try {
        New-VCFBearerAuthHeader
        $uri = "https://$sddcManager/v1/domains"
        $response = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers
        If ($domainName) {
            ($response.elements | Where-Object { $_.name -eq $domainName }).nsxTCluster
        } else {
            $response.elements
        }
    } Catch {
        ResponseException -object $_
    }
}
#EndRegion Supporting SDDC Manager Functions

#Region Supporting NSX Functions
Function Get-NsxTransportZones {
    Param (
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtUsername,
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtPassword,
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtManagerFqdn
    )

        $headers = New-BasicAuthHeader -username $nsxtUsername -password $nsxtPassword

        #Get Transport Zones
        Try{
            $uri="https://$nsxtManagerFqdn/policy/api/v1/infra/sites/default/enforcement-points/default/transport-zones"
            $transportZones = (Invoke-WebRequest -Method GET -URI $uri -ContentType application/json -headers $headers).content | ConvertFrom-Json
            Return $transportZones.results
        }
        Catch {
            catchwriter -object $_
        }
}

Function Get-NsxComputeCollections {
    Param (
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtUsername,
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtPassword,
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtManagerFqdn
    )

        $headers = New-BasicAuthHeader -username $nsxtUsername -password $nsxtPassword

        #Get Transport Zones
        Try{
            $uri="https://$nsxtManagerFqdn/api/v1/fabric/compute-collections"
            $computeCollections = (Invoke-WebRequest -Method GET -URI $uri -ContentType application/json -headers $headers).content | ConvertFrom-Json
            Return $computeCollections.results
        }
        Catch {
            catchwriter -object $_
        }
}

Function Get-NsxVpcConnectivityProfiles {
    Param (
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtUsername,
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtPassword,
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtManagerFqdn
    )

    $headers = New-BasicAuthHeader -username $nsxtUsername -password $nsxtPassword

    #Get Transport Zones
    Try{
        $uri="https://$nsxtManagerFqdn/policy/api/v1/orgs/default/projects/default/vpc-connectivity-profiles"
        $vpcConnectivityProfiles = (Invoke-WebRequest -Method GET -URI $uri -ContentType application/json -headers $headers).content | ConvertFrom-Json
        Return $vpcConnectivityProfiles.results
    }
    Catch {
        catchwriter -object $_
    }
}

Function Get-NsxTransitGateways {
    Param (
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtUsername,
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtPassword,
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$nsxtManagerFqdn
    )

    $headers = New-BasicAuthHeader -username $nsxtUsername -password $nsxtPassword

    #Get Transport Gateways
    Try{
        $uri="https://$nsxtManagerFqdn/policy/api/v1/orgs/default/projects/default/transit-gateways"
        $transitGateways = (Invoke-WebRequest -Method GET -URI $uri -ContentType application/json -headers $headers).content | ConvertFrom-Json
        Return $transitGateways.results
    }
    Catch {
        catchwriter -object $_
    }
}
#EndRegion Supporting NSX Functions

#Region PnP Scraping Functions
Function Show-PnPFilesInFolder
{
    #Get All xlsx Files
    $xlsxFiles = (Get-ChildItem *.xlsx).name

    If ($xlsxFiles.count -ne 0)
    {
        $Global:xlsxFilesExist = $true
        #Select Source File
        $Global:xlsxDisplayObject=@()
        $xlsxIndex = 1
        $Global:xlsxDisplayObject += [pscustomobject]@{
                'ID'    = "ID"
                'FileName' = "File Name"
            }
        $Global:xlsxDisplayObject += [pscustomobject]@{
                'ID'    = "--"
                'FileName' = "------------------"
            }
        Foreach ($xlsxFile in $xlsxFiles)
        {
            $Global:xlsxDisplayObject += [pscustomobject]@{
                'ID'    = $xlsxIndex
                'FileName' = $xlsxFile
            }
            $xlsxIndex++
        }

        #Get Source File	
        $xlsxDisplayObject | format-table -Property @{Expression=" "},id,FileName -autosize -HideTableHeaders | Out-String | ForEach-Object { $_.Trim("`r","`n") }
    }
    else
    {
        $Global:xlsxFilesExist = $false
        Write-Host "  ERROR: No files of type xlsx were found in the current folder. Please change to the correct directory or add files to the current folder" -ForegroundColor Red
    }    
}

Function Get-PnPInputFileInputs
{
    Do
    {
        Write-Host ""; Write-Host " Choose the ID of VCF Planning & Preparation Workbook to create JSON content from (or C to cancel): " -ForegroundColor Yellow -nonewline
        $xlsxSelection = Read-Host
    } Until (($xlsxSelection -in $xlsxDisplayObject.ID) -OR ($xlsxSelection -eq "c"))
    If ($xlsxSelection -eq "c") {Break}
    $chosenWorkBook = ($xlsxDisplayObject | Where-Object {$_.id -eq $xlsxSelection}).FileName
    If ([System.Environment]::OSVersion.Platform -ne 'Win32NT')
    {
        $Global:WarningPreference = "SilentlyContinue"
    }
    $pnpWorkbook = Open-ExcelPackage -path $chosenWorkBook
    If ([System.Environment]::OSVersion.Platform -ne 'Win32NT')
    {
        $Global:WarningPreference = "Continue"
    }
    $vcfVersionChosen = $pnpWorkbook.Workbook.Names["vcf_version_chosen"].Value
    $pnpVersionHistory = $pnpWorkbook.Workbook.Names["pnp_version_history"].Value
    $matchingVersion = $Global:supportedAutomationVersions | Where-Object { $vcfVersionChosen.StartsWith($_.version) }
    If ($matchingVersion -and ([int]$pnpVersionHistory -eq [int]$matchingVersion.supportedAutomationVersion))
    {
        Remove-Variable workbookProfile -scope Global -ErrorAction SilentlyContinue
        Remove-Variable chosenWorkBook -scope Global -ErrorAction SilentlyContinue
        Remove-Variable sharedInstanceObject -scope Global -ErrorAction SilentlyContinue
        Remove-Variable managementObject -scope Global -ErrorAction SilentlyContinue
        Remove-Variable workloadObject -scope Global -ErrorAction SilentlyContinue
        Remove-Variable clusterObject -scope Global -ErrorAction SilentlyContinue

        $Global:workbookProfile = New-Object -type psobject
        $Global:workbookProfile | Add-Member -NotePropertyName 'granularOperation' -NotePropertyValue $pnpWorkbook.Workbook.Names["vcf_granular_option_chosen"].Value
        $Global:workbookProfile | Add-Member -NotePropertyName 'deploymentSpecification' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_domain_deployment_type_chosen"].Value
        $Global:workbookProfile | Add-Member -NotePropertyName 'instance' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_domain_chosen"].Value
        $Global:workbookProfile | Add-Member -NotePropertyName 'chosenWorkbook' -NotePropertyValue $chosenWorkBook
        $Global:workbookProfile | Add-Member -NotePropertyName 'clusterResult' -NotePropertyValue $pnpWorkbook.Workbook.Names["cluster_result"].Value
        $Global:workbookProfile | Add-Member -NotePropertyName 'mgmtAviLbDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_avi_loadbalancer_chosen"].Value
        $Global:workbookProfile | Add-Member -NotePropertyName 'wldAviLbDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_avi_loadbalancer_chosen"].Value
        If ($pnpWorkbook.Workbook.Names["vcf_granular_option_chosen"].Value -eq "Deploy a new VCF fleet")
        {
            #Q1
            $Global:workbookProfile | Add-Member -NotePropertyName 'automationDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_domain_vcf_automation_later_chosen"].Value
            #Q2
            $Global:workbookProfile | Add-Member -NotePropertyName 'opsAutomationDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_domain_ops_automation_later_chosen"].Value
        
            #Yes to 1, and No to 2, 
            #   means Ops/Ops Proxy/License Manager. 
            #   complete the fleet is not relevant
            #   Use DayNAutomation via Fleet Manager
            
            #Yes to 1, and Yes to 2, or No to 1 and Yes to 2
            #   means nothing - have to use deferred deployment Ops and Automation together. 
            #   no option in 9.1.0 to deploy Ops on its own. thats coming in 9.1.1
            #   can choose to put proxy on different network
            #   block 1
            $Global:workbookProfile | Add-Member -NotePropertyName 'opsProxyOnDifferentNetwork' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_def_vcf_custom_network_chosen"].Value
            #Impacts only Complete the Fleet
        
            #9.0 Only
            $Global:workbookProfile | Add-Member -NotePropertyName 'idbDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_vidb_chosen"].Value
            
            #Common for 9.0 and 9.1
            $Global:workbookProfile | Add-Member -NotePropertyName 'logsDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_logs_chosen"].Value
            $Global:workbookProfile | Add-Member -NotePropertyName 'networksDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_net_chosen"].Value
            
            #9.1 Only
            $Global:workbookProfile | Add-Member -NotePropertyName 'realTimeMetricsDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_logs_chosen"].value
            #QFuture 9.1.1)
            $Global:workbookProfile | Add-Member -NotePropertyName 'opsDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_domain_vcf_ops_later_chosen"].Value
        }
        Try
        {
            If ($pnpWorkbook.Workbook.Names["vcf_granular_option_chosen"].Value -eq "Create Cluster")
            {
                $Global:clusterObject = New-ClusterObject -pnpWorkbook $pnpWorkbook
            }
            elseIf ($pnpWorkbook.Workbook.Names["vcf_granular_option_chosen"].Value -in "Create Workload Domain", "Create VI Workload Domain")
            {
                $Global:workloadObject = New-WorkloadInstanceObject -pnpWorkbook $pnpWorkbook
            }
            else
            {
                $Global:sharedInstanceObject = New-SharedInstanceObject -pnpWorkbook $pnpWorkbook
                $Global:managementObject = New-ManagementInstanceObject -pnpWorkbook $pnpWorkbook
                If ($pnpWorkbook.Workbook.Names["wld_domain_chosen"].Value -in "Deploy Workload Domain with a Single-Rack / Multi-Rack Layer 2 Cluster","Deploy Workload Domain with a Multi-Rack Layer 3 Cluster")
                {
                    $Global:workloadObject = New-WorkloadInstanceObject -pnpWorkbook $pnpWorkbook
                }        
            }
        }
        Catch
        {
            # Error messages already logged by the called function.
            # The caller's anyKey prompt will hold the screen.
        }
    }
    else{
        LogMessage -type ERROR -message "The Planning & Preparation Workbook version you supplied is not the version supported for $vcfVersionChosen by this version of VCF.JSONGenerator"
        LogMessage -type ERROR -message "Please source the latest version from the Broadcom website"
    }
    Close-ExcelPackage $pnpWorkbook -NoSave -ErrorAction SilentlyContinue
}

Function New-TransferExcelContents
{    
    #Get Source File
    Show-PnPFilesInFolder
    If ($Global:xlsxFilesExist -eq $true)
    {
        Do
        {
            Write-Host ""; Write-Host " Choose the ID of the older VCF Planning & Preparation Workbook containing the source data (or C to cancel): " -ForegroundColor Yellow -nonewline
            $sourceFile = Read-Host
        } Until (($sourceFile -in $xlsxDisplayObject.ID) -OR ($sourceFile -eq "c"))
        If ($sourceFile -eq "c") {Break}
        $sourceXlsx = ($xlsxDisplayObject | Where-Object {$_.id -eq $sourceFile}).FileName

        #Get Template File
        Write-Host ""; Show-PnPFilesInFolder
        Do
        {
            Write-Host ""; Write-Host " Choose the ID of the current VCF Planning & Preparation Workbook template to transfer data to (or C to cancel): " -ForegroundColor Yellow -nonewline
            $templateFile = Read-Host
        } Until (($templateFile -in $xlsxDisplayObject.ID) -OR ($templateFile -eq "c"))
        If ($templateFile -eq "c") {Break}
        $targetXlsx = ($xlsxDisplayObject | Where-Object {$_.id -eq $templateFile}).FileName

        #Create New Target File from Template
        $newBlankFile = "Updated-"+($sourceXlsx.split(".xlsx")[0])+".xlsx"
        If (Test-Path -path $newBlankFile)
        {
            Remove-Item $newBlankFile
        }
        Copy-Item $targetXlsx $newBlankFile

        #Open and Check Excel Files
        $sourceWorkbook = Open-ExcelPackage -Path $sourceXlsx
        $sourceWorkbookUserVersion = [INT](($sourceWorkbook.Workbook.Names["pnp_version_number"].Value).split("v",2)[1]).replace(".","")
        If ($sourceWorkbookUserVersion -lt $baseSupportedUserVersion)
        {
            LogMessage -type ERROR -message "Source file $sourceXlsx is not supported for content transfer"
            LogMessage -type ERROR -message "Source file is $($sourceWorkbook.Workbook.Names["pnp_version_number"].Value) but must be version v1.9.0.005 or higher"
            anyKey
            Break
        }
        else
        {
            LogMessage -type INFO -message "Source file $sourceXlsx is supported for content transfer"
        }

        $targetWorkbook = Open-ExcelPackage -Path $newBlankFile
        $targetWorkbookAutomationVersion = [INT]($targetWorkbook.Workbook.Names["pnp_version_history"].Value)
        $targetVcfVersionChosen = $targetWorkbook.Workbook.Names["vcf_version_chosen"].Value
        $sourceVcfVersionChosen = $sourceWorkbook.Workbook.Names["vcf_version_chosen"].Value
        
        $targetVersionPrefix = ($Global:supportedAutomationVersions | Where-Object { $targetVcfVersionChosen.StartsWith($_.version) }).version
        $sourceVersionPrefix = ($Global:supportedAutomationVersions | Where-Object { $sourceVcfVersionChosen.StartsWith($_.version) }).version
        
        If ($sourceVersionPrefix -ne $targetVersionPrefix)
        {
            LogMessage -type ERROR -message "Source and target workbooks must be for the same VCF version"
            LogMessage -type ERROR -message "Source file is for VCF $sourceVcfVersionChosen but target file is for VCF $targetVcfVersionChosen"
            LogMessage -type ERROR -message "Content transfer is only supported between workbooks of the same VCF version (e.g., 9.0 to 9.0 or 9.1 to 9.1)"
            Close-ExcelPackage $sourceWorkbook -NoSave -ErrorAction SilentlyContinue
            Close-ExcelPackage $targetWorkbook -NoSave -ErrorAction SilentlyContinue
            anyKey
            Break
        }
        
        $targetMatchingVersion = $Global:supportedAutomationVersions | Where-Object { $targetVcfVersionChosen.StartsWith($_.version) }
        If ($targetMatchingVersion -and ($targetWorkbookAutomationVersion -eq $targetMatchingVersion.supportedAutomationVersion))
        {
            LogMessage -type INFO -message "Template file $targetXlsx is the correct version for VCF.JSONGenerator"
            $changedNamesOld = @($targetWorkbook.Workbook.Names["change_control_old"].Value | Where-Object {$_ -ne $null})
            $changedNamesNew = @($targetWorkbook.Workbook.Names["change_control_new"].Value | Where-Object {$_ -ne $null})
        }
        else
        {
            LogMessage -type ERROR -message "Template file $targetXlsx is the not correct version for VCF.JSONGenerator" 
            LogMessage -type ERROR -message "Please source the latest version from the Broadcom website"
            anyKey
            Break
        }
        
        #Get Named Cell Count in source workbook
        $noOfNamedCells = $sourceWorkbook.Workbook.Names.Count

        #Get Inputs
        LogMessage -type INFO -message "Getting inputs from source file $sourceXlsx"
        $inputsHash = @{}
        $counter = 1
        Do
        {
            $namedCellName = $sourceWorkbook.Workbook.Names[$counter].Name | Where-Object {$sourceWorkbook.Workbook.Names[$counter].Name -like "input*"}
            $namedCellValue = $sourceWorkbook.Workbook.Names[$counter].Value | Where-Object {$sourceWorkbook.Workbook.Names[$counter].Name -like "input*"}
            If ($namedCellName)
            {
                $inputsHash.Add($namedCellName, $namedCellValue)
            }
            $counter++
        } Until ($counter -gt $noOfNamedCells)

        #Get Choices
        LogMessage -type INFO -message "Getting choices from source file $sourceXlsx"
        $choicesHash = @{}
        $counter = 1
        Do
        {
            $namedCellName = $sourceWorkbook.Workbook.Names[$counter].Name | Where-Object {$sourceWorkbook.Workbook.Names[$counter].Name -like "*chosen"}
            $namedCellValue = $sourceWorkbook.Workbook.Names[$counter].Value | Where-Object {$sourceWorkbook.Workbook.Names[$counter].Name -like "*chosen"}
            If ($namedCellName)
            {
                $choicesHash.Add($namedCellName, $namedCellValue)
            }
            $counter++
        }Until ($counter -gt $noOfNamedCells)

        Function insertValuesToExcelObject
        {
            Param(
            [Parameter(mandatory=$true)][hashtable]$hash,
            [Parameter(mandatory=$true)][array]$changedNamesOld,
            [Parameter(mandatory=$true)][array]$changedNamesNew
            )
            foreach ($h in $hash.GetEnumerator()) {
                If (($h.name -ne $null) -AND ($h.value -ne $null))
                {
                    If ($targetWorkbook.Workbook.Names[$h.name])
                    {
                        $targetWorkbook.Workbook.Names[$h.name].Value = $h.value
                    }
                    else
                    {
                        If ($h.name -in $changedNamesOld)
                        {
                            $oldName = $h.name
                            Do{            
                                $index = [array]::IndexOf($changedNamesOld, $oldName)
                                $newName = $changedNamesNew[$index]
                                $oldName = $newName
                            }Until ($newname -notin $changedNamesOld)
                            LogMessage -type INFO -message "$($h.name) was remapped to $($newName)"
                            If ($targetWorkbook.Workbook.Names[$newName])
                            {
                                $targetWorkbook.Workbook.Names[$newName].Value = $h.value
                            }
                            else
                            {
                                LogMessage -type ERROR -message "Failed to remap $($h.name) to $($newName) as could not find target cell"
                                LogMessage -type ERROR -message "Please report bug on Planning & Preparation Workbook"
                            }                    
                        }
                        else
                        {
                            LogMessage -type INFO -message "$($h.name) was deprecated"
                        }
                    }
                }
            }
        }
        LogMessage -type INFO -message "Injecting inputs into target file $newBlankFile"
        insertValuesToExcelObject -hash $inputsHash -changedNamesOld $changedNamesOld -changedNamesNew $changedNamesNew
        LogMessage -type INFO -message "Injecting choices into target file $newBlankFile"
        insertValuesToExcelObject -hash $choicesHash -changedNamesOld $changedNamesOld -changedNamesNew $changedNamesNew
        Close-ExcelPackage $targetWorkbook -calculate
        LogMessage -type NOTE -message "Transfer to $newBlankFile complete"
        LogMessage -type WARNING -message "Review updated file and populate fields that are new/unique to the latest workbook version"
    } 
    
}

Function New-WorkbookDeploymentProfile
{
    Param (
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][object]$pnpWorkbook,
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][String]$vcfVersion,
        [Parameter (Mandatory=$true)][ValidateNotNullOrEmpty()][ValidateSet("management", "workload")][String]$type,
        [Parameter (Mandatory=$false)][ValidateNotNullOrEmpty()][String]$chosenWorkBook
    )

    If ($pnpWorkbook.Workbook.Names["mgmt_domain_chosen"].Value -eq "First Instance")
    {
        $instance = "InstanceA"
    }
    else
    {
        $instance = "InstanceB"
    }

    If ($type -eq "workload")
    {
        If ($pnpWorkbook.Workbook.Names["wld_nsx_ha_mode_chosen"].Value -eq "High-Availbility")
        {
            $singleNSXTManager = "N"
        }
        else
        {
            $singleNSXTManager = "Y"
        }
    }
    else
    {

        If ($pnpWorkbook.Workbook.Names["mgmt_domain_vcf_operations_ha_mode_chosen"].Value -eq "High Availability (Three-node)")
        {
            $singleNSXTManager = "N"
            $fleetManagementDeploymentModel = "highlyAvailable"
        }
        else
        {
            $singleNSXTManager = "Y"
            $fleetManagementDeploymentModel = "single"
        }
        
        #get fleet management deployment timing
        If ($pnpWorkbook.Workbook.Names["mgmt_domain_ops_automation_later_chosen"].Value -eq "Selected")
        {
            $fleetManagementTiming = "later"
        }
        else
        {
            $fleetManagementTiming = "bringup"
        }

        If ($instance -eq "InstanceA")
        {
            $joinFleet = "N"
        }
        else
        {
            $joinFleet = "Y"
        }

        If ($pnpWorkbook.Workbook.Names["mgmt_domain_vcf_automation_later_chosen"].Value -eq "Selected")
        {
            $skipAutomation = "Y"   
        }
        else
        {
            $skipAutomation = "N"
        }
    
        If ($vcfVersion -like "9.0*")
        {
            If ($fleetManagementTiming -eq "bringup")
            {
                $vcfManagementNetworkModel = "SharedManagement"
            }
            else
            {
                If ($pnpWorkbook.Workbook.Names["flt_custom_network_chosen"].Value -eq "Dedicated Management Network")
                {
                    $vcfManagementNetworkModel = "DedicatedManagement"
                }
                elseIf ($pnpWorkbook.Workbook.Names["flt_custom_network_chosen"].Value -eq "NSX Overlay Segment")
                {
                    $vcfManagementNetworkModel = "Overlay"
                }
                elseIf ($pnpWorkbook.Workbook.Names["flt_custom_network_chosen"].Value -eq "Shared Management Network")
                {
                    $vcfManagementNetworkModel = "SharedManagement"
                }
                else
                {
                    $vcfManagementNetworkModel = "nsxVlan"
                }
            }
        }
        else
        {
            If ($pnpWorkbook.Workbook.Names["mgmt_vcf_management_network_chosen"].Value -eq "Use VM management network")
            {
                $vcfmsNetworkModel = "SharedManagement"
            }
            else
            {
                $vcfmsNetworkModel = "DedicatedManagement"
            }
    
            If ($fleetManagementTiming -eq "bringup")
            {
                $vcfManagementNetworkModel = $vcfmsNetworkModel
            }
            else
            {
                If ($pnpWorkbook.Workbook.Names["flt_custom_network_chosen"].Value -eq "Dedicated Management Network")
                {
                    $vcfManagementNetworkModel = "DedicatedManagement"
                }
                elseIf ($pnpWorkbook.Workbook.Names["flt_custom_network_chosen"].Value -eq "NSX Overlay Segment")
                {
                    $vcfManagementNetworkModel = "Overlay"
                }
                elseIf ($pnpWorkbook.Workbook.Names["flt_custom_network_chosen"].Value -eq "Shared Management Network")
                {
                    $vcfManagementNetworkModel = "SharedManagement"
                }
            }
        }
    }
    
    $deploymentProfileObject = New-Object -TypeName psobject
    $deploymentProfileObject | Add-Member -notepropertyname 'instance' -notepropertyvalue $instance
    $deploymentProfileObject | Add-Member -notepropertyname 'singleNSXTManager' -notepropertyvalue $singleNSXTManager
    
    If ($type -eq 'management')
    {
        $deploymentProfileObject | Add-Member -notepropertyname 'skipAutomation' -notepropertyvalue $skipAutomation
        $deploymentProfileObject | Add-Member -notepropertyname 'joinFleet' -notepropertyvalue $joinFleet
        $deploymentProfileObject | Add-Member -notepropertyname 'fleetManagementDeploymentModel' -notepropertyvalue $fleetManagementDeploymentModel
        $deploymentProfileObject | Add-Member -notepropertyname 'fleetManagementTiming' -notepropertyvalue $fleetManagementTiming
        $deploymentProfileObject | Add-Member -notepropertyname 'vcfManagementNetworkModel' -notepropertyvalue $vcfManagementNetworkModel
        $deploymentProfileObject | Add-Member -NotePropertyName 'deploymentSpecification' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_domain_deployment_type_chosen"].Value
        $deploymentProfileObject | Add-Member -NotePropertyName 'automationDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_domain_vcf_automation_later_chosen"].Value
        $deploymentProfileObject | Add-Member -NotePropertyName 'opsAutomationDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_domain_ops_automation_later_chosen"].Value
        $deploymentProfileObject | Add-Member -NotePropertyName 'opsProxyOnDifferentNetwork' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_def_vcf_custom_network_chosen"].Value
        $deploymentProfileObject | Add-Member -NotePropertyName 'idbDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_vidb_chosen"].Value
        $deploymentProfileObject | Add-Member -NotePropertyName 'logsDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_logs_chosen"].Value
        $deploymentProfileObject | Add-Member -NotePropertyName 'networksDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_net_chosen"].Value
        $deploymentProfileObject | Add-Member -NotePropertyName 'realTimeMetricsDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_logs_chosen"].value #review
        $deploymentProfileObject | Add-Member -NotePropertyName 'opsDayNDeployment' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_domain_vcf_ops_later_chosen"].Value
        $deploymentProfileObject | Add-Member -NotePropertyName 'deferredCustomPasswords' -NotePropertyValue $pnpWorkbook.Workbook.Names["flt_def_vcf_custom_passwords_chosen"].Value        
        If ($vcfVersion -notlike "9.0*")
        {
            $deploymentProfileObject | Add-Member -notepropertyname 'vcfmsNetworkModel' -notepropertyvalue $vcfmsNetworkModel
        }                
    }
    
    
    Return $deploymentProfileObject
}
#EndRegion PnP Scraping Functions

#Region Generate Global Objects
Function New-SharedInstanceObject
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$pnpWorkbook,
        [Parameter (Mandatory = $false)] [Switch]$silent,
        [Parameter (Mandatory = $false)] [switch]$platformTools,
        [Parameter (Mandatory = $false)] [string]$workbookLayout
    )

    Try {
        If (!$silent)
        {
            LogMessage -type NOTE -message "Planning & Preparation Workbook to $($pnpWorkbook.Workbook.Names["mgmt_domain_chosen"].Value) discovered"
            LogMessage -type INFO -message "Extracting data common to Management and Workload Domains"    
        }
        
        $vcfVersion = $pnpWorkbook.Workbook.Names["vcf_version_chosen"].Value

    If (!$workbookLayout) {
        If ($vcfVersion -like "9.0*") {
        $workbookLayout = "9.0"
        }
        elseif ($vcfVersion -like "9.1.0*" -or $vcfVersion -eq "9.1") {
        $workbookLayout = "9.1"
        }
        else {
        $workbookLayout = "9.1.1"
        }
        }
        If ($pnpWorkbook.Workbook.Names["mgmt_domain_chosen"].Value -eq "First Instance")
        {
            $instance = "InstanceA"
        }
        else
        {
            $instance = "InstanceB"
        }
        $vcfInstanceName = $pnpWorkbook.Workbook.Names["vcf_instance_name"].Value
        $domainName = $pnpWorkbook.Workbook.Names["mgmt_sddc_domain"].Value    
        $deploymentProfileObject = New-WorkbookDeploymentProfile -pnpWorkbook $pnpWorkbook -vcfVersion $vcfVersion -type management

        $sddcManagerObject = New-Object -TypeName psobject
        $sddcManagerObject | Add-Member -notepropertyname 'hostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_hostname"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_fqdn"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'ipAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_ip"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'rootUser' -notepropertyvalue "root"
        $sddcManagerObject | Add-Member -notepropertyname 'adminUser' -notepropertyvalue ("administrator@"+$pnpWorkbook.Workbook.names["mgmt_sso_domain"].Value)
        $sddcManagerObject | Add-Member -notepropertyname 'vcfUser' -notepropertyvalue "vcf"
        $sddcManagerObject | Add-Member -notepropertyname 'rootPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_root_password"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'vcfPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_vcf_password"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'adminPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_admin_local_password"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'localAdminPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_admin_local_password"].Value
       
        $dnsObject = New-Object -TypeName psobject
        $dnsObject | Add-Member -notepropertyname 'rootDnsDomain' -notepropertyvalue $pnpWorkbook.Workbook.names["parent_dns_zone"].Value
        $dnsObject | Add-Member -notepropertyname 'childDnsDomain' -notepropertyvalue $pnpWorkbook.Workbook.names["child_dns_zone"].Value
        $dnsObject | Add-Member -notepropertyname 'dnsServer1' -notepropertyvalue $pnpWorkbook.Workbook.names["region_dns1_ip"].Value
        $dnsObject | Add-Member -notepropertyname 'dnsServer2' -notepropertyvalue $pnpWorkbook.Workbook.names["region_dns2_ip"].Value
        
        $ntpObject = New-Object -TypeName psobject
        $ntpObject | Add-Member -notepropertyname 'ntpServer1' -notepropertyvalue $pnpWorkbook.Workbook.Names["region_ntp1_server"].Value
        $ntpObject | Add-Member -notepropertyname 'ntpServer2' -notepropertyvalue $pnpWorkbook.Workbook.Names["region_ntp2_server"].Value
        
        $ssoObject = New-Object -TypeName psobject
        $ssoObject | Add-Member -notepropertyname 'domain' -notepropertyvalue $pnpWorkbook.Workbook.names["mgmt_sso_domain"].Value 
        $ssoObject | Add-Member -notepropertyname 'adminPassword' -notepropertyvalue $pnpWorkbook.Workbook.names["administrator_vsphere_local_password"].Value 
        
        #Ops Object
        $vcfOperationsObject = New-Object -TypeName psobject
        If (($pnpWorkbook.Workbook.Names["mgmt_domain_ops_automation_later_chosen"].Value -eq "Unselected") -OR ($instance -eq "InstanceB"))
        {
            $vcfOperationsObject | Add-Member -notepropertyname 'vipAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_virtual_ip"].Value
            $vcfOperationsObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_nodea_ip"].Value
            $vcfOperationsObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_nodeb_ip"].Value
            $vcfOperationsObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_nodec_ip"].Value
            $vcfOperationsObject | Add-Member -notepropertyname 'nodeAFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_nodea_fqdn"].Value
            $vcfOperationsObject | Add-Member -notepropertyname 'nodeBFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_nodeb_fqdn"].Value
            $vcfOperationsObject | Add-Member -notepropertyname 'nodeCFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_nodec_fqdn"].Value
            $vcfOperationsObject | Add-Member -notepropertyname 'vipFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_virtual_fqdn"].Value
            If (($vcfVersion -like "9.0*"))
            {
                $vcfOperationsObject | Add-Member -notepropertyname 'applianceSize' -notepropertyvalue ($pnpWorkbook.Workbook.Names["mgmt_vcfops_appliance_size_chosen"].Value).tolower()
            }
            else 
            {
                If ($platformTools)
                {
                    $vcfOperationsObject | Add-Member -notepropertyname 'applianceSize' -notepropertyvalue ($pnpWorkbook.Workbook.Names["mgmt_vcfops_appliance_size_chosen"].Value).tolower()
                    $vcfOperationsObject | Add-Member -notepropertyname 'collectorApplianceSize' -notepropertyvalue 'standard'
                }
                else
                {
                    $vcfOperationsObject | Add-Member -notepropertyname 'applianceSize' -notepropertyvalue ($pnpWorkbook.Workbook.Names["mgmt_vcfops_appliance_size_result"].Value).tolower()
                    $vcfOperationsObject | Add-Member -notepropertyname 'collectorApplianceSize' -notepropertyvalue ($pnpWorkbook.Workbook.Names["mgmt_vcfops_collector_size_result"].Value).tolower()
                }
            }

            $vcfOperationsObject | Add-Member -notepropertyname 'adminUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_admin_password"].Value
            $vcfOperationsObject | Add-Member -notepropertyname 'rootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_root_password"].Value
            $vcfOperationsObject | Add-Member -notepropertyname 'opsCollectorFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_collector_fqdn"].Value
            $vcfOperationsObject | Add-Member -notepropertyname 'opsCollectorRootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrops_collector_root_password"].Value
        }
        else
        {
            If ($workbookLayout -eq "9.0")
            {
                $vcfOperationsObject | Add-Member -notepropertyname 'vipAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_vip_ip"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_nodea_ip"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_nodeb_ip"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_nodec_ip"].Value    
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeAFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_nodea_fqdn"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeBFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_nodeb_fqdn"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeCFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_nodec_fqdn"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'vipFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_vip_fqdn"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'applianceSize' -notepropertyvalue ($pnpWorkbook.Workbook.Names["flt_custom_network_ops_size_chosen"].Value).tolower()
                $vcfOperationsObject | Add-Member -notepropertyname 'adminUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_admin_password"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'rootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_root_password"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'opsCollectorFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_collector_fqdn"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'opsCollectorRootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_collector_root_password"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'fltMgmtPortgroup' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_x_reg_pg"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'fltMgmtSubnetMask' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_x_reg_mask"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'fltMgmtGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_x_reg_gateway_ip"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'collectorMgmtPortgroup' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_local_reg_pg"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'collectorMgmtSubnetMask' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_local_reg_mask"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'collectorMgmtGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_local_reg_gateway_ip"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'fleetManagementDeploymentModel' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ha_mode_chosen"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'collectorApplianceSize' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ops_collector_size_chosen"].Value
                If ($pnpWorkbook.Workbook.Names["mgmt_domain_existing_vcf_operations_chosen"].Value -eq 'Unselected')
                {
                    $vcfOperationsObject | Add-Member -notepropertyname 'useExisting' -notepropertyvalue $false
                }
                else
                {
                    $vcfOperationsObject | Add-Member -notepropertyname 'useExisting' -notepropertyvalue $true
                }
            }
            else
            {
                #9.1 ++ Day N Complete the Fleet
                $opsNetworkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_az1_vcf_mgmt_gateway_cidr"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'applianceSize' -notepropertyvalue ($pnpWorkbook.Workbook.Names["flt_def_vcf_operations_size_result"].Value).tolower()
                $vcfOperationsObject | Add-Member -notepropertyname 'fltMgmtPortgroup' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_az1_vcf_mgmt_pg"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'fltMgmtGwCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_az1_vcf_mgmt_gateway_cidr"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'fltMgmtGw' -notepropertyvalue $opsNetworkDetails.gw
                $vcfOperationsObject | Add-Member -notepropertyname 'fltMgmtSubnetMask' -notepropertyvalue $opsNetworkDetails.netmask
                $vcfOperationsObject | Add-Member -notepropertyname 'fleetManagementDeploymentModel' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_ha_mode_chosen"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'vipFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_virtual_fqdn"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'vipAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_virtual_ip"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_nodea_ip"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_nodeb_ip"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_nodec_ip"].Value   
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeAFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_nodea_fqdn"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeBFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_nodeb_fqdn"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'nodeCFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_nodec_fqdn"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'rootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_root_password"].Value
                if ($workbookLayout -ne "9.1")
                    {
                $vcfOperationsObject | Add-Member -notepropertyname 'replicaRootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_replica_root_password"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'dataRootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_data_root_password"].Value
                    }
                $vcfOperationsObject | Add-Member -notepropertyname 'adminUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_admin_password"].Value
                
                If ($pnpWorkbook.Workbook.Names["flt_def_vcf_custom_network_chosen"].Value -eq "Selected")
                {
                    $collectorNetworkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_proxy_az1_vcf_mgmt_gateway_cidr"].Value
                    $vcfOperationsObject | Add-Member -notepropertyname 'collectorMgmtPortgroup' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_proxy_az1_vcf_mgmt_pg"].Value
                    $vcfOperationsObject | Add-Member -notepropertyname 'collectorMgmtGwCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_proxy_az1_vcf_mgmt_gateway_cidr"].Value
                }                
                $vcfOperationsObject | Add-Member -notepropertyname 'collectorApplianceSize' -notepropertyvalue ($pnpWorkbook.Workbook.Names["flt_def_vcf_operations_proxy_size_result"].Value).tolower()
                $vcfOperationsObject | Add-Member -notepropertyname 'collectorMgmtGw' -notepropertyvalue $collectorNetworkDetails.gw
                $vcfOperationsObject | Add-Member -notepropertyname 'collectorMgmtSubnetMask' -notepropertyvalue $collectorNetworkDetails.netmask
                $vcfOperationsObject | Add-Member -notepropertyname 'opsCollectorFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_proxy_fqdn"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'opsCollectorRootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_proxy_root_password"].Value
                $vcfOperationsObject | Add-Member -notepropertyname 'useExisting' -notepropertyvalue $false
            }
            
        }  
        
        #Automation Object
        $vcfAutomationObject = New-Object -TypeName psobject
        If ($pnpWorkbook.Workbook.Names["mgmt_domain_vcf_automation_later_chosen"].Value -eq "Selected")
        {
            #9.1 Automation on its own via Fleet Manager
            $vcfAutomationObject | Add-Member -notepropertyname 'platformFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_automation_sr_fqdn"].Value

            If ($pnpWorkbook.Workbook.Names["vcf_automation_node_pool_chosen"].Value -eq "Selected")
            {
                $vcfAutomationObject | Add-Member -notepropertyname 'addressingMode' -notepropertyvalue "pool"
                $vcfAutomationObject | Add-Member -notepropertyname 'startIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_automation_node_pool_start_ip"].Value
                $vcfAutomationObject | Add-Member -notepropertyname 'endIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_automation_node_pool_end_ip"].Value
            }
            else
            {
                $vcfAutomationObject | Add-Member -notepropertyname 'addressingMode' -notepropertyvalue "cidr"
                $vcfAutomationObject | Add-Member -notepropertyname 'cidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_automation_runtime_cidr"].Value
            }
            $vcfAutomationObject | Add-Member -notepropertyname 'vipFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_automation_vip_fqdn"].Value
            #$vcfAutomationObject | Add-Member -notepropertyname 'internalClusterCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_k8s_cluster_cidr_chosen"].Value
            $vcfAutomationObject | Add-Member -notepropertyname 'adminUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_automation_admin_password"].Value
            #$vcfAutomationObject | Add-Member -notepropertyname 'vcfaNodePrefix' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_prefix"].Value
            $vcfAutomationObject | Add-Member -notepropertyname 'size' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_automation_size_chosen"].Value
        }
        else
        {
            If ($pnpWorkbook.Workbook.Names["mgmt_domain_ops_automation_later_chosen"].Value -eq "Unselected")
            {
                # Common Day 0 Bringup
                $vcfAutomationObject | Add-Member -notepropertyname 'platformFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_auto_sr_fqdn"].Value        
                $vcfAutomationObject | Add-Member -notepropertyname 'vipFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_virtual_fqdn"].Value
                $vcfAutomationObject | Add-Member -notepropertyname 'internalClusterCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_k8s_cluster_cidr_chosen"].Value
                $vcfAutomationObject | Add-Member -notepropertyname 'adminUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_admin_password"].Value
                $vcfAutomationObject | Add-Member -notepropertyname 'vcfaNodePrefix' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_prefix"].Value                
                If ($vcfVersion -like "9.0*")
                {
                    # 9.0 Day 0 Bringup
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_nodea_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_nodeb_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_nodec_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeDIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_noded_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeEIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_nodee_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeFIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_nodef_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'extraNodeIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vra_noded_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'size' -notepropertyvalue "small"
                }
                else
                {
                    # 9.1 Day 0 Bringup
                    If ($instance -eq "instanceA")
                    {
                        $firstIpAddress = $pnpWorkbook.Workbook.Names["flt_auto_node_pool_start_ip"].Value
                        $lastIpAddress = $pnpWorkbook.Workbook.Names["flt_auto_node_pool_end_ip"].Value
                        $firstIpInt = [System.BitConverter]::ToUInt32([System.Net.IPAddress]::Parse($firstIpAddress).GetAddressBytes()[3..0], 0)
                        $lastIpInt  = [System.BitConverter]::ToUInt32([System.Net.IPAddress]::Parse($lastIpAddress).GetAddressBytes()[3..0], 0)
                        $ipAddressPool = for ([uint32]$ipIndex = $firstIpInt; $ipIndex -le $lastIpInt; $ipIndex++) {
                            [System.Net.IPAddress]::new([byte[]]([System.BitConverter]::GetBytes($ipIndex)[3..0])).ToString()
                        }
                        $vcfAutomationObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $ipAddressPool[0]
                        $vcfAutomationObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $ipAddressPool[1]
                        $vcfAutomationObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $ipAddressPool[2]
                        $vcfAutomationObject | Add-Member -notepropertyname 'nodeDIpAddress' -notepropertyvalue $ipAddressPool[3]
                        $vcfAutomationObject | Add-Member -notepropertyname 'nodeEIpAddress' -notepropertyvalue $ipAddressPool[4]
                    }                    
                    If ($platformTools)
                    {
                        If ($deploymentProfileObject.fleetManagementDeploymentModel -eq "highlyAvailable")
                        {
                            $vcfAutomationObject | Add-Member -notepropertyname 'size' -notepropertyvalue "medium"
                        }
                        else 
                        {
                            $vcfAutomationObject | Add-Member -notepropertyname 'size' -notepropertyvalue "small"
                        }                       
                    }
                    else
                    {
                        $vcfAutomationObject | Add-Member -notepropertyname 'size' -notepropertyvalue ($pnpWorkbook.Workbook.Names["mgmt_vcf_auto_size_result"].Value).toLower()
                    }
                }
            }
            else
            {
                If ($workbookLayout -eq "9.0")
                {
                    #9.0 Day N Ops & Automation via SDDC Manager
                    $vcfAutomationObject | Add-Member -notepropertyname 'platformFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_auto_sr_fqdn"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_nodea_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_nodeb_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_nodec_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeDIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_noded_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeEIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_nodee_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeFIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_nodef_ip"].Value            
                    $vcfAutomationObject | Add-Member -notepropertyname 'extraNodeIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_noded_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'vipFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_vip_fqdn"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'internalClusterCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_cluster_cidr_chosen"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'adminUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_admin_password"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'vcfaNodePrefix' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_auto_prefix"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'fltMgmtPortgroup' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_x_reg_pg"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'fltMgmtSubnetMask' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_x_reg_mask"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'fltMgmtGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_x_reg_gateway_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'collectorMgmtPortgroup' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_local_reg_pg"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'collectorMgmtSubnetMask' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_local_reg_mask"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'collectorMgmtGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_local_reg_gateway_ip"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'fleetManagementDeploymentModel' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_ha_mode_chosen"].Value
                    If ($deploymentProfileObject.fleetManagementDeploymentModel -eq "highlyAvailable")
                    {
                        $vcfAutomationObject | Add-Member -notepropertyname 'size' -notepropertyvalue "medium"
                    }
                    else 
                    {
                        $vcfAutomationObject | Add-Member -notepropertyname 'size' -notepropertyvalue "small"                                  
                    }
                }
                else
                {
                    #9.1 ++ Day N Complete the Fleet
                    $vcfAutomationObject | Add-Member -notepropertyname 'platformFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_auto_sr_fqdn"].Value                   
                    $vcfAutomationObject | Add-Member -notepropertyname 'vipFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vra_virtual_fqdn"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'fltMgmtPortgroup' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_az1_vcf_mgmt_pg"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'fltMgmtGwCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_operations_az1_vcf_mgmt_gateway_cidr"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'adminUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_auto_admin_password"].Value                    
                    $vcfAutomationObject | Add-Member -notepropertyname 'internalClusterCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_auto_cluster_cidr"].Value
                    $vcfAutomationObject | Add-Member -notepropertyname 'vcfaNodePrefix' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_auto_node_prefix"].Value
                    if ($workbookLayout -notin@("9.0", "9.1"))
                    {
                        $vcfAutomationObject | Add-Member -notepropertyname 'vcfaSkip' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_vcf_skip_vcfa_chosen"].Value
                    }
                    $firstIpAddress = $pnpWorkbook.Workbook.Names["flt_def_auto_node_pool_start_ip"].Value
                    $lastIpAddress = $pnpWorkbook.Workbook.Names["flt_def_auto_node_pool_end_ip"].Value
                    $firstIpInt = [System.BitConverter]::ToUInt32([System.Net.IPAddress]::Parse($firstIpAddress).GetAddressBytes()[3..0], 0)
                    $lastIpInt  = [System.BitConverter]::ToUInt32([System.Net.IPAddress]::Parse($lastIpAddress).GetAddressBytes()[3..0], 0)
                    $ipAddressPool = for ([uint32]$ipIndex = $firstIpInt; $ipIndex -le $lastIpInt; $ipIndex++) {
                        [System.Net.IPAddress]::new([byte[]]([System.BitConverter]::GetBytes($ipIndex)[3..0])).ToString()
                    }
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $ipAddressPool[0]
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $ipAddressPool[1]
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $ipAddressPool[2]
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeDIpAddress' -notepropertyvalue $ipAddressPool[3]
                    $vcfAutomationObject | Add-Member -notepropertyname 'nodeEIpAddress' -notepropertyvalue $ipAddressPool[4]
                    $vcfAutomationObject | Add-Member -notepropertyname 'size' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_def_auto_size_result"].Value.toLower()
                }
            }
        }

        #license Object
        $vcfLicenseServerObject = New-Object -TypeName psobject
        If (($pnpWorkbook.Workbook.Names["mgmt_domain_ops_automation_later_chosen"].Value -eq "Unselected") -or $platformTools)
        {
            $vcfLicenseServerObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_lc_fqdn"].Value
        }
        else
        {
            $vcfLicenseServerObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_def_vcf_operations_lc_fqdn"].Value
        }
        
          
        #Fleet Manager Object
        $vcfFleetManagerObject = New-Object -TypeName psobject
        If ($pnpWorkbook.Workbook.Names["mgmt_domain_ops_automation_later_chosen"].Value -eq "Unselected")
        {
            $vcfFleetManagerObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["xreg_vrslcm_fqdn"].Value
            $vcfFleetManagerObject | Add-Member -notepropertyname 'adminUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["vrslcm_admin_password"].Value
            $vcfFleetManagerObject | Add-Member -notepropertyname 'rootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["vrslcm_root_password"].Value
        }
        else
        {
            $vcfFleetManagerObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_flt_fqdn"].Value
            $vcfFleetManagerObject | Add-Member -notepropertyname 'adminUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_flt_admin_password"].Value
            $vcfFleetManagerObject | Add-Member -notepropertyname 'rootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_network_flt_root_password"].Value
        }  
        
        $vcfIdbObject = New-Object -TypeName psobject
        $vcfIdbObject | Add-Member -notepropertyname 'certAlias' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_cert_alias"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'vipAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_vip_ip"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_nodea_ip"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_nodeb_ip"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_nodec_ip"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'extraNodeIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_noded_ip"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'vCenter' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_vcenter_fqdn"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'cluster' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_cluster"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'folder' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_folder"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'resourcePool' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_resource_pool"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'portgroup' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_pg"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'datastore' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_datastore"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'domainName' -notepropertyvalue $pnpWorkbook.Workbook.names["parent_dns_zone"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'searchPath' -notepropertyvalue $pnpWorkbook.Workbook.names["parent_dns_zone"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'dnsServers' -notepropertyvalue "$($dnsObject.dnsserver1),$($dnsObject.dnsServer2)"
        $vcfIdbObject | Add-Member -notepropertyname 'timeSyncMode' -notepropertyvalue "ntp"
        $vcfIdbObject | Add-Member -notepropertyname 'ntpServers' -notepropertyvalue "$($ntpObject.ntpServer1),$($ntpObject.ntpServer2)"
        $vcfIdbObject | Add-Member -notepropertyname 'gateway' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_gateway_ip"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'mask' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_mask"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'systemUserPasswordAlias' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_system_user_alias"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'systemUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_system_user_password"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'rootUserPasswordAlias' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_password_alias"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'rootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_password"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'nodePrefix' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_node_prefix"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'internalClusterCidr' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_internal_cidr_chosen"].Value
        $vcfIdbObject | Add-Member -notepropertyname 'vipFqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_vidb_vip_fqdn"].Value

        $vcfLogsObject = New-Object -TypeName psobject
        $vcfLogsObject | Add-Member -notepropertyname 'deploymentType' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_ha_mode_chosen"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'certAlias' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_cert_alias"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'vipAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_vip_ip"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_nodea_ip"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_nodeb_ip"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_nodec_ip"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'vCenter' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_vcenter_fqdn"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'cluster' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_cluster"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'folder' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_folder"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'resourcePool' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_resource_pool"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'portgroup' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_portgroup"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'datastore' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_datastore"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'domainName' -notepropertyvalue $pnpWorkbook.Workbook.names["parent_dns_zone"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'searchPath' -notepropertyvalue $pnpWorkbook.Workbook.names["parent_dns_zone"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'dnsServers' -notepropertyvalue "$($dnsObject.dnsserver1),$($dnsObject.dnsServer2)"
        $vcfLogsObject | Add-Member -notepropertyname 'timeSyncMode' -notepropertyvalue "ntp"
        $vcfLogsObject | Add-Member -notepropertyname 'ntpServers' -notepropertyvalue "$($ntpObject.ntpServer1),$($ntpObject.ntpServer2)"
        $vcfLogsObject | Add-Member -notepropertyname 'diskMode' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_cert_disk_mode"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'gateway' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_gateway_ip"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'mask' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_mask"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'systemUserPasswordAlias' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_admin_password_alias"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'systemUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_admin_password"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'rootUserPasswordAlias' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_root_password_alias"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'rootUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_root_password"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'vipFqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_vip_fqdn"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'nodeAfqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_nodea_fqdn"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'nodeBfqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_nodeb_fqdn"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'nodeCfqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_nodec_fqdn"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'nodeSize' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_node_size_chosen"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'adminEmail' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_admin_email"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'fipsMode' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_fips_mode_chosen"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'configureAffinity' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_affinty_rule_chosen"].Value
        $vcfLogsObject | Add-Member -notepropertyname 'noOfReplicas' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_logs_number_replicas_chosen"].Value
        
        $vcfNetworksObject = New-Object -TypeName psobject
        $vcfNetworksObject | Add-Member -notepropertyname 'deploymentType' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_ha_mode_chosen"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'certAlias' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_cert_alias"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_nodea_ip"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_nodeb_ip"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_nodec_ip"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'proxyIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_prxy_ip"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'vCenter' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_vcenter_fqdn"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'cluster' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_cluster"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'folder' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_folder"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'resourcePool' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_resource_pool"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'datastore' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_datastore"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'domainName' -notepropertyvalue $pnpWorkbook.Workbook.names["parent_dns_zone"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'searchPath' -notepropertyvalue $pnpWorkbook.Workbook.names["parent_dns_zone"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'dnsServers' -notepropertyvalue "$($dnsObject.dnsserver1),$($dnsObject.dnsServer2)"
        $vcfNetworksObject | Add-Member -notepropertyname 'timeSyncMode' -notepropertyvalue "ntp"
        $vcfNetworksObject | Add-Member -notepropertyname 'ntpServers' -notepropertyvalue "$($ntpObject.ntpServer1),$($ntpObject.ntpServer2)"
        $vcfNetworksObject | Add-Member -notepropertyname 'diskMode' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_disk_mode_chosen"].Value

        $vcfNetworksObject | Add-Member -notepropertyname 'systemUserPasswordAlias' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_admin_password_alias"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'systemUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_admin_password"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'nodeAfqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_nodea_fqdn"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'nodeBfqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_nodeb_fqdn"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'nodeCfqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_nodec_fqdn"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'nodeASize' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_nodea_size_chosen"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'nodeBSize' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_nodeb_size_chosen"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'nodeCSize' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_nodec_size_chosen"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'proxyFqdn' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_prxy_fqdn"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'proxySize' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_prxy_size_chosen"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'fipsMode' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_fips_mode_chosen"].Value
        $vcfNetworksObject | Add-Member -notepropertyname 'configureAffinity' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_affinty_rule_chosen"].Value
        If ($workbookLayout -in @("9.0","9.1"))
            {
            $vcfNetworksObject | Add-Member -notepropertyname 'nodeGateway' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_node_gateway_ip"].Value
            $vcfNetworksObject | Add-Member -notepropertyname 'nodeNetmask' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_node_mask"].Value
            $vcfNetworksObject | Add-Member -notepropertyname 'proxyGateway' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_prxy_gateway_ip"].Value
            $vcfNetworksObject | Add-Member -notepropertyname 'proxyNetmask' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_prxy_mask"].Value
            $vcfNetworksObject | Add-Member -notepropertyname 'nodePortgroup' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_node_portgroup"].Value
            $vcfNetworksObject | Add-Member -notepropertyname 'proxyPortgroup' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_prxy_portgroup"].Value
            }
            else 
            {
                If ($pnpWorkbook.Workbook.names["flt_net_chosen"].Value -eq "Selected")
                {
                    $vcfNetworksNodeNetworkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["flt_net_nodea_gateway_cidr"].Value
                    $vcfNetworksObject | Add-Member -notepropertyname 'nodePortgroup' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_nodea_pg"].Value
                    $vcfNetworksObject | Add-Member -notepropertyname 'nodeNetmask' -notepropertyvalue $vcfNetworksNodeNetworkDetails.netmask
                    $vcfNetworksObject | Add-Member -notepropertyname 'nodeGateway' -notepropertyvalue $vcfNetworksNodeNetworkDetails.gw

                    #Proxy Details
                    $vcfNetworksProxyNetworkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["flt_net_prxy_gateway_cidr"].Value
                    $vcfNetworksObject | Add-Member -notepropertyname 'proxyPortgroup' -notepropertyvalue $pnpWorkbook.Workbook.names["flt_net_prxy_pg"].Value
                    $vcfNetworksObject | Add-Member -notepropertyname 'proxyNetmask' -notepropertyvalue $vcfNetworksProxyNetworkDetails.netmask
                    $vcfNetworksObject | Add-Member -notepropertyname 'proxyGateway' -notepropertyvalue $vcfNetworksProxyNetworkDetails.gw
                }
            }

        $vspObject = New-Object -TypeName psobject
        $vspObject | Add-Member -notepropertyname 'platformFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_sr_fqdn"].Value
        $vspObject | Add-Member -notepropertyname 'instanceFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_ic_fqdn"].Value
        $vspObject | Add-Member -notepropertyname 'fleetFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_fc_fqdn"].Value
        If ($platformTools)
        {
            $vspObject | Add-Member -notepropertyname 'systemUserPassword' -notepropertyvalue $infrastructureSettings.environment.commonComplexPassword
        }
        else
        {
            $vspObject | Add-Member -notepropertyname 'systemUserPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcfms_system_password"].Value
        }
        
        If ($pnpWorkbook.Workbook.Names["mgmt_domain_vcf_operations_ha_mode_chosen"].Value -eq "High Availability (Three-node)")
        {
            $vspObject | Add-Member -notepropertyname 'size' -notepropertyvalue "medium"
        }
        else 
        {
            $vspObject | Add-Member -notepropertyname 'size' -notepropertyvalue "small"
        }
        If ($workbookLayout -notin @("9.0", "9.1"))
        {
        $vspObject | Add-Member -notepropertyname 'internalClusterCidrIpv4' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_vcfms_k8s_cluster_cidr_chosen"].Value
        }
        else {
        $vspObject | Add-Member -notepropertyname 'internalClusterCidrIpv4' -notepropertyvalue "198.18.0.0/15"
        }
        $vspObject | Add-Member -notepropertyname 'startIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_vcfms_node_pool_start_ip"].Value
        $vspObject | Add-Member -notepropertyname 'endIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_vcfms_node_pool_end_ip"].Value

        $sharedInstanceObject = New-Object -TypeName psobject
        $sharedInstanceObject | Add-Member -notepropertyname 'instance' -notepropertyvalue $instance
        $sharedInstanceObject | Add-Member -notepropertyname 'domainName' -notepropertyvalue $domainName
        $sharedInstanceObject | Add-Member -notepropertyname 'vcfInstanceName' -notepropertyvalue $vcfInstanceName
        $sharedInstanceObject | Add-Member -notepropertyname 'version' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_version_chosen"].Value
        $sharedInstanceObject | Add-Member -notepropertyname 'workbookLayout' -notepropertyvalue $workbookLayout
        $sharedInstanceObject | Add-Member -notepropertyname 'deploymentProfile' -notepropertyvalue $deploymentProfileObject    
        $sharedInstanceObject | Add-Member -notepropertyname 'sddcManager' -notepropertyvalue $sddcManagerObject            
        $sharedInstanceObject | Add-Member -notepropertyname 'dns' -notepropertyvalue $dnsObject
        $sharedInstanceObject | Add-Member -notepropertyname 'ntp' -notepropertyvalue $ntpObject
        $sharedInstanceObject | Add-Member -notepropertyname 'sso' -notepropertyvalue $ssoObject
        $sharedInstanceObject | Add-Member -notepropertyname 'operations' -notepropertyvalue $vcfOperationsObject
        $sharedInstanceObject | Add-Member -notepropertyname 'automation' -notepropertyvalue $vcfAutomationObject
        $sharedInstanceObject | Add-Member -notepropertyname 'idb' -notepropertyvalue $vcfIdbObject
        $sharedInstanceObject | Add-Member -notepropertyname 'logs' -notepropertyvalue $vcfLogsObject
        $sharedInstanceObject | Add-Member -notepropertyname 'networks' -notepropertyvalue $vcfNetworksObject
        $sharedInstanceObject | Add-Member -notepropertyname 'fleetManager' -notepropertyvalue $vcfFleetManagerObject
        $sharedInstanceObject | Add-Member -notepropertyname 'vsp' -notepropertyvalue $vspObject
        $sharedInstanceObject | Add-Member -notepropertyname 'licenseServer' -notepropertyvalue $vcfLicenseServerObject
        $sharedInstanceObject | Add-Member -notepropertyname 'subscriptionLicensing' -notepropertyvalue "NotApplicable"
        Return $sharedInstanceObject
    }
    Catch {
        LogMessage -type ERROR -message "Shared Object failed to generate for $instance Instance. Please consult the error message and remediate"
        LogMessage -type ERROR -message "At $($_.InvocationInfo.ScriptName):$($_.InvocationInfo.ScriptLineNumber)"
        LogMessage -type ERROR -message "$($_.InvocationInfo.Line.Trim())"
        LogMessage -type ERROR -message "$($_.Exception.Message)"
        Throw $_
    }
}

Function New-ManagementInstanceObject
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$pnpWorkbook,
        [Parameter (Mandatory = $false)] [Switch]$silent,
        [Parameter (Mandatory = $false)] [INT]$totalRackCount,
        [Parameter (Mandatory = $false)] [switch]$platformTools,
        [Parameter (Mandatory = $false)] [string]$workbookLayout
        )

    Try {
        If (!$silent)
        {
            LogMessage -type INFO -message "Extracting data specific to Management Domain Creation"
        }

        If (!$totalRackCount)  { $totalRackCount = 1}
        $vcfInstanceName = $pnpWorkbook.Workbook.Names["vcf_instance_name"].Value

        $vcfVersion = $pnpWorkbook.Workbook.Names["vcf_version_chosen"].Value

       If (!$workbookLayout)
       {
            If ($vcfVersion -like "9.0*") {
            $workbookLayout = "9.0"
            }
            elseif ($vcfVersion -like "9.1.0*" -or $vcfVersion -eq "9.1") {
            $workbookLayout = "9.1"
            }
            else {
            $workbookLayout = "9.1.1"
            }
        }
        If ($pnpWorkbook.Workbook.Names["mgmt_domain_chosen"].Value -eq "First Instance")
        {
            $instance = "InstanceA"
        }
        else
        {
            $instance = "InstanceB"
        }

        $includeAz2 = ($pnpWorkbook.Workbook.Names["mgmt_stretched_cluster_result"].Value -eq "Included") -or ($platformTools)

        $deploymentProfileObject = New-WorkbookDeploymentProfile -pnpWorkbook $pnpWorkbook -vcfVersion $vcfVersion -type management

        $domainName = $pnpWorkbook.Workbook.Names["mgmt_sddc_domain"].Value
        $sddcManagerObject = New-Object -TypeName psobject
        $sddcManagerObject | Add-Member -notepropertyname 'hostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_hostname"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_fqdn"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'ipAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_ip"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'rootUser' -notepropertyvalue "root"
        $sddcManagerObject | Add-Member -notepropertyname 'adminUser' -notepropertyvalue ("administrator@"+$pnpWorkbook.Workbook.names["mgmt_sso_domain"].Value)
        $sddcManagerObject | Add-Member -notepropertyname 'vcfUser' -notepropertyvalue "vcf"
        $sddcManagerObject | Add-Member -notepropertyname 'rootPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_root_password"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'vcfPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_vcf_password"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'adminPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_admin_local_password"].Value
        $sddcManagerObject | Add-Member -notepropertyname 'localAdminPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["sddc_mgr_admin_local_password"].Value
        
        $vcenterServerObject = New-Object -TypeName psobject
        $vcenterServerObject | Add-Member -notepropertyname 'hostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_vc_hostname"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_vc_fqdn"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'ipAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_vc_ip"].Value 
        $vcenterServerObject | Add-Member -notepropertyname 'adminUser' -notepropertyvalue ("administrator@"+$pnpWorkbook.Workbook.names["mgmt_sso_domain"].Value)
        $vcenterServerObject | Add-Member -notepropertyname 'rootUser' -notepropertyvalue 'root'
        $vcenterServerObject | Add-Member -notepropertyname 'adminPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["administrator_vsphere_local_password"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'rootPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcenter_root_password"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'datacenter' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_datacenter"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'ceipStatus' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_ceip_status_chosen"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'mgmtVmFolder' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_mgmt_vm_folder"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'nsxVmFolder' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsx_vm_folder"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'edgeVmFolder' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_edge_vm_folder"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'mgmtRp' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_mgmt_rp"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'nsxRp' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsx_rp"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'userEdgeRp' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_user_edge_rp"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'userVmRp' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_user_vm_rp"].Value
        If ($workbookLayout -eq "9.0")
        {
            $vcenterServerObject | Add-Member -notepropertyname 'vcSize' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_vcenter_appliance_size_chosen"].Value
            $vcenterServerObject | Add-Member -notepropertyname 'vcStorage' -notepropertyvalue $pnpWorkbook.Workbook.Names["sizing_m01_vcenter_storage_size_chosen"].Value
        }
        else
        {
            $vcenterServerObject | Add-Member -notepropertyname 'vcSize' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_vcenter_appliance_size_result"].Value
            $vcenterServerObject | Add-Member -notepropertyname 'vcStorage' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_vcenter_storage_size_result"].Value
        }
        
        If ($pnpWorkbook.Workbook.Names["mgmt_domain_existing_vcenter_chosen"].Value -eq 'Unselected')
        {
            $vcenterServerObject | Add-Member -notepropertyname 'useExisting' -notepropertyvalue $false
        }
        else
        {
            $vcenterServerObject | Add-Member -notepropertyname 'useExisting' -notepropertyvalue $true
        }      

        $vdsArray = @()
        $vdsArray += [PSCustomObject]@{
            'vdsName' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds01_name"].Value
            'pNics' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds01_pnics"].Value
            'mtu' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds01_mtu"].Value -as [STRING]
            'type' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds01_link_type_chosen"].Value
        }
        If ($vdsArray[0].type -eq "VDS LAG")
        {
            $vdsArray[0] | Add-Member -notePropertyName 'lagName' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds01_lag_name"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'lagMode' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds01_lacp_mode_chosen"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'lagLoadBalancing' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds01_lag_lbt_chosen"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'lagTimeout' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds01_lacp_timeout_chosen"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'uplinkCount' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds01_uplink_count"].Value            
        }
        $vdsArray += [PSCustomObject]@{
            'vdsName' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds02_name"].Value
            'pNics' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds02_pnics"].Value
            'mtu' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds02_mtu"].Value -as [STRING]
            'type' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds02_link_type_chosen"].Value
        }
        If ($vdsArray[1].type -eq "VDS LAG")
        {
            $vdsArray[1] | Add-Member -notePropertyName 'lagName' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds02_lag_name"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'lagMode' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds02_lacp_mode_chosen"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'lagLoadBalancing' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds02_lag_lbt_chosen"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'lagTimeout' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds02_lacp_timeout_chosen"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'uplinkCount' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds02_uplink_count"].Value
        }
        $vdsArray += [PSCustomObject]@{
            'vdsName' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds03_name"].Value
            'pNics' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds03_pnics"].Value
            'mtu' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds03_mtu"].Value -as [STRING]
            'type' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds03_link_type_chosen"].Value
        }
        If ($vdsArray[2].type -eq "VDS LAG")
        {
            $vdsArray[2] | Add-Member -notePropertyName 'lagName' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds03_lag_name"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'lagMode' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds03_lacp_mode_chosen"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'lagLoadBalancing' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds03_lag_lbt_chosen"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'lagTimeout' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds03_lacp_timeout_chosen"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'uplinkCount' -notePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_vds03_uplink_count"].Value
        }
        
        $az1PortGroups = New-Object -TypeName psobject
        $az1PortGroups | Add-Member -notepropertyname 'mgmtVm' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_az1_mgmt_vm_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'mgmt' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_az1_mgmt_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'vmotion' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_az1_vmotion_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'vsan' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_az1_vsan_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'fleetMgmt' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_az1_vcf_mgmt_pg"].Value
        
        $az2PortGroups = New-Object -TypeName psobject
        $az2PortGroups | Add-Member -notepropertyname 'mgmtVm' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_az1_mgmt_vm_pg"].Value
        $az2PortGroups | Add-Member -notepropertyname 'mgmt' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_az2_mgmt_pg"].Value
        $az2PortGroups | Add-Member -notepropertyname 'vmotion' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_az2_vmotion_pg"].Value
        $az2PortGroups | Add-Member -notepropertyname 'vsan' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_az2_vsan_pg"].Value
        
        $portGroupNames = New-Object -TypeName psobject
        $portGroupNames | Add-Member -notepropertyname 'az1' -notepropertyvalue $az1PortGroups
        $portGroupNames | Add-Member -notepropertyname 'az2' -notepropertyvalue $az2PortGroups

        $vsphereClusterArray = @()
        $vsphereClusterArray += [PSCustomObject]@{
            'clusterName' = $pnpWorkbook.Workbook.Names["mgmt_cl01_cluster"].Value
            'vssSwitch' = 'vSwitch0'
            'vsanDatastore' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vsan_datastore"].Value
            'vsanftt' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vsan_ftt_chosen"].Value
            'vsanDedup' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vsan_dedupe_compression_chosen"].Value
            'primaryAzVmGroup' = ($pnpWorkbook.Workbook.Names["mgmt_cl01_cluster"].Value + "_primary-az-vmgroup")
            'evcMode' = $pnpWorkbook.Workbook.Names["mgmt_cl01_evc_mode_chosen"].Value
            'vdsProfile' = $pnpWorkbook.Workbook.Names["mgmt_cl01_vds_profile_chosen"].Value
            'nsxOperationDefaultMode' = $pnpWorkbook.Workbook.Names["mgmt_default_nsx_operation_mode_chosen"].Value
            'nsxOperationSelectedMode' = $pnpWorkbook.Workbook.Names["mgmt_nsx_operation_mode_chosen"].Value                        
            'vds' = $vdsArray
            'portGroupNames' = $portGroupNames
            'storageModel' = $pnpWorkbook.Workbook.Names["mgmt_principal_storage_chosen"].Value
            'secondaryStorage' = $pnpWorkbook.Workbook.Names["mgmt_secondary_storage_chosen"].Value
        }
        If ($workbookLayout -ne "9.0")
        {
            $vsphereClusterArray[0] | Add-Member -notepropertyname 'vsanDIT' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_vsan_data_in_transit_chosen"].Value
            $vsphereClusterArray[0] | Add-Member -notepropertyname 'vsanRekey' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_cl01_vsan_dit_rekey_result"].Value
        }

        $supervisorSpecObject = New-Object -TypeName psobject
        $supervisorSpecObject | Add-Member -notepropertyname 'name'                   -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_name"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'zoneName'               -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_zone_name"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'gateway'                -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_gateway_cidr"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'controlPlaneRange'      -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_ip_address_range"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'serviceCidr'            -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_vpc_service_cidr"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'privateCidr'            -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_vpc_priv_cidr"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'nsxProject'             -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_nsx_project"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'vpcProfile'             -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_vpc_connectivity_profile"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'dns'                    -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_wld_dns_server"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'ntp'                    -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_wld_ntp_server"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'managementDns'          -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_mgmt_dns_server"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'managementNtp'          -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_mgmt_ntp_server"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'searchDomains'          -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_mgmt_dns_zones"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'storagePolicy'          -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_cp_storage_policy"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'ephemeralStoragePolicy' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_ed_storage_policy"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'imageStoragePolicy'     -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_ic_storage_policy"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'controlPlaneSize'       -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_ctrl_plane_size_chosen"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'controlPlaneHa'         -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_ctrl_plane_ha_chosen"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'apiServerFqdn'          -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_api_server_fqdn"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'ipMode'                 -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_supvr_ip_mode_chosen"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'privateTgwCidr'         -notepropertyvalue $null
        $vsphereClusterArray[0] | Add-Member -notepropertyname 'supervisorSpec' -notepropertyvalue $supervisorSpecObject

        $nsxtManagerObject = New-Object -TypeName psobject
        $nsxtManagerObject | Add-Member -notepropertyname 'hostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_hostname"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'ipAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_vip_ip"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_vip_fqdn"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'adminUser' -notepropertyvalue "admin"
        $nsxtManagerObject | Add-Member -notepropertyname 'adminPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["nsxt_lm_admin_password"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'rootPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["nsxt_lm_root_password"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'auditPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["nsxt_lm_audit_password"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeAFQDN' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_mgra_fqdn"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeBFQDN' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_mgrb_fqdn"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeCFQDN' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_mgrc_fqdn"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeAHostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_mgra_hostname"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeBHostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_mgrb_hostname"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeCHostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_mgrc_hostname"].Value        
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_mgra_ip"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_mgrb_ip"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_mgrc_ip"].Value

        If ($workbookLayout -eq "9.0")
        {
            $nsxtManagerObject | Add-Member -notepropertyname 'mgrFormfactor' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_appliance_size_chosen"].Value
        }
        else
        {
            $nsxtManagerObject | Add-Member -notepropertyname 'mgrFormfactor' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_nsxt_appliance_size_result"].Value
        }
        If ($pnpWorkbook.Workbook.Names["mgmt_domain_existing_nsx_manager_chosen"].Value -eq 'Unselected')
        {
            $nsxtManagerObject | Add-Member -notepropertyname 'useExisting' -notepropertyvalue $false
        }
        else
        {
            $nsxtManagerObject | Add-Member -notepropertyname 'useExisting' -notepropertyvalue $true
        }  

        $hostCredentialsObject = New-Object -TypeName psobject
        $hostCredentialsObject | Add-Member -notepropertyname 'esxiPassword' -notepropertyvalue $pnpWorkbook.Workbook.names["esxi_root_password"].Value
        $hostCredentialsObject | Add-Member -notepropertyname 'esxiUsername' -notepropertyvalue "root"

        # End Domain Specific Stuff

        #Define AZs for the domain
        $az1Object = New-Object -TypeName psobject
        If ($includeAz2)
        {
            $az2Object = New-Object -TypeName psobject
        }

        # Start Rack Specific Stuff
        $rackIDArray = @()
        Foreach ($_ in (1..$totalRackCount)) {$rackIDArray += "rack$($_)"}
        Foreach ($rack in $rackIDArray)
        {
            If ($platformTools)
            {
                If ($rack -eq "rack1")
                {
                    $rackVariableModifier = ""
                    $pnpVariableNameModifier = "mgmt"
                    $storageModifier = "vsan"
                }
                else
                {
                    $rackVariableModifier = "$($rack)_"
                    $pnpVariableNameModifier = "wld"
                    $storageModifier = "principal_storage"
                }
            }
            else
            {
                #Always One Rack if not Platform Tools
                $rackVariableModifier = ""
                $pnpVariableNameModifier = "mgmt"
                $storageModifier = "vsan"
            }
            $az1RackHostNames = @(($pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_hostnames"].Value) | Where-Object {$_ -notin "Value Missing","Not Required"})
            $az1RackHostMgmtIps = @(($pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_mgmt_ips"].Value) | Where-Object {$_ -notin "Value Missing","Not Required"})
            $az1RackHostFqdns = @(($pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_fqdns"].Value) | Where-Object {$_ -notin "Value Missing","Not Required" -and $_ -ne ""})
            
            $az1RackHostsObject = @()
            Foreach ($az1RackHost in $az1RackHostFqdns)
            {
                $az1RackHostObject = [pscustomobject]@{
                    'mgmtIp'   = $az1RackHostMgmtIps[$az1RackHostFqdns.indexof($az1RackHost)]
                    'hostname' = $az1RackHostNames[$az1RackHostFqdns.indexof($az1RackHost)]
                    'fqdn'     = $az1RackHostFqdns[$az1RackHostFqdns.indexof($az1RackHost)]
                }
                $az1RackHostsObject += $az1RackHostObject           
            }

            If ($includeAz2)
            {
                $az2RackHostNames = @(($pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_hostnames"].Value) | Where-Object {$_ -notin "Value Missing","Not Required"})
                $az2RackHostMgmtIps = @(($pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_mgmt_ips"].Value) | Where-Object {$_ -notin "Value Missing","Not Required"})
                $az2RackHostFqdns = @(($pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_fqdns"].Value) | Where-Object {$_ -notin "Value Missing","Not Required" -and $_ -ne ""})
                
                $az2RackHostsObject = @()
                Foreach ($az2RackHost in $az2RackHostFqdns)
                {
                    $az2RackHostObject = [pscustomobject]@{
                        'mgmtIp'   = $az2RackHostMgmtIps[$az2RackHostFqdns.indexof($az2RackHost)]
                        'hostname' = $az2RackHostNames[$az2RackHostFqdns.indexof($az2RackHost)]
                        'fqdn'     = $az2RackHostFqdns[$az2RackHostFqdns.indexof($az2RackHost)]
                    }
                    $az2RackHostsObject += $az2RackHostObject
                }
            }            
                
            $az1RackNetworkObject = New-Object -TypeName psobject
            
            #VMs
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_mtu"].Value
            If ($workbookLayout -eq "9.0")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_gateway_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_network"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_mask"].Value
            }
            else 
            {
                $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_gateway_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmGw' -notepropertyvalue $networkDetails.gw
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmCidr' -notepropertyvalue $networkDetails.cidr
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmNetwork' -notepropertyvalue $networkDetails.network
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmNetmask' -notepropertyvalue $networkDetails.netmask
            }        

            #Hosts
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)mgmt_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)mgmt_mtu"].Value
            
            If ($workbookLayout -eq "9.0")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)mgmt_gateway_ip"].Value            
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)mgmt_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)mgmt_network"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)mgmt_mask"].Value    
            }
            else 
            {
                $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)mgmt_gateway_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtGw' -notepropertyvalue $networkDetails.gw
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtCidr' -notepropertyvalue $networkDetails.cidr
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtNetwork' -notepropertyvalue $networkDetails.network
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtNetmask' -notepropertyvalue $networkDetails.netmask
            }

            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_mtu"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_pool_start_ip"].Value        
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_pool_end_ip"].Value
            If ($workbookLayout -eq "9.0")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_gateway_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_network"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_mask"].Value    
            }
            else 
            {
                $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_gateway_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionGw' -notepropertyvalue $networkDetails.gw
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionCidr' -notepropertyvalue $networkDetails.cidr
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionNetwork' -notepropertyvalue $networkDetails.network
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionNetmask' -notepropertyvalue $networkDetails.netmask
            }

            If ($pnpWorkbook.Workbook.Names["mgmt_principal_storage_chosen"].Value -in "vSAN-ESA","vSAN-OSA")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)$($storageModifier)_vlan"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)$($storageModifier)_mtu"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)$($storageModifier)_pool_start_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)$($storageModifier)_pool_end_ip"].Value
                If ($workbookLayout -eq "9.0")
                {
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)$($storageModifier)_gateway_ip"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)$($storageModifier)_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)$($storageModifier)_network"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)$($storageModifier)_mask"].Value    
                }
                else 
                {
                    $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)$($storageModifier)_gateway_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $networkDetails.gw
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $networkDetails.cidr
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $networkDetails.network
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $networkDetails.netmask
                }
            }

            If ($rack -eq "rack1")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_vlan"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_mtu"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_pool_start_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_pool_end_ip"].Value
                If ($workbookLayout -eq "9.0")
                {
                    $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_gateway_ip"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_network"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_mask"].Value
                }
                else
                {
                    If ($pnpWorkbook.Workbook.Names["mgmt_principal_storage_chosen"].Value -eq "NFSv3")
                    {
                        $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["mgmt_az1_$($rackVariableModifier)secondary_storage_gateway_cidr"].Value
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageGw' -notepropertyvalue $networkDetails.gw
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageCidr' -notepropertyvalue $networkDetails.cidr
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetwork' -notepropertyvalue $networkDetails.network
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetmask' -notepropertyvalue $networkDetails.netmask
                    }
                }

                $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_dtgw_vlan"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_dtgw_mtu"].Value
                If ($workbookLayout -eq "9.0")
                {
                    $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_dtgw_gateway_ip"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_dtgw_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_dtgw_network"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_dtgw_mask"].Value
                }
                else 
                {
                    $dtgwGatewayCidr = $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_dtgw_gateway_cidr"].Value
                    If ($dtgwGatewayCidr -notin $null, "", "Value Missing", "Not Required")
                    {
                        $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $dtgwGatewayCidr
                        $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwGw' -notepropertyvalue $networkDetails.gw
                        $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwCidr' -notepropertyvalue $networkDetails.cidr
                        $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwNetwork' -notepropertyvalue $networkDetails.network
                        $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwNetmask' -notepropertyvalue $networkDetails.netmask
                    }
                }
            }
            
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_mtu"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_pool_start_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_pool_end_ip"].Value
            If ($workbookLayout -eq "9.0")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_gateway_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_network"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_mask"].Value
            }
            else 
            {
                If ($pnpWorkbook.Workbook.Names["mgmt_nsx_vpc_type_chosen"].Value -ne "VLAN backed VPC")
                {
                    $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_gateway_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayGw' -notepropertyvalue $networkDetails.gw
                    $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayCidr' -notepropertyvalue $networkDetails.cidr
                    $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayNetwork' -notepropertyvalue $networkDetails.network
                    $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayNetmask' -notepropertyvalue $networkDetails.netmask
                }
            }

            $az1RackNetworkObject | Add-Member -notepropertyname 'networkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_network_profile_name"].Value
            If ($rack -ne 'rack1')
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfNetworkPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)pool_name"].Value
            }
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostIpAddressPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_network_pool_name"].Value 
            If ($workbookLayout -eq "9.0")
            {
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostIpAddressPoolDesc' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_network_pool_description"].Value 
            }
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayAddressing' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_host_overlay_addressing_chosen"].Value
            
            If ($workbookLayout -eq "9.0")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_management_vlan"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_management_mtu"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_management_gateway_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_management_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_management_network"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["flt_custom_management_mask"].Value
            }
            else 
            {             
                If ($pnpWorkbook.Workbook.Names["mgmt_vcf_management_network_chosen"].Value -eq "Use a separate dedicated network")
                {
                    $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["mgmt_az1_vcf_mgmt_gateway_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_vcf_mgmt_vlan"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_vcf_mgmt_mtu"].Value
                }
                elseIf ($pnpWorkbook.Workbook.Names["mgmt_dpg_reuse_chosen"].Value -eq "Use a separate dedicated network")
                {
                    $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_gateway_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_vlan"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_mtu"].Value    
                }
                else
                {
                    $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_gateway_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vlan"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_mtu"].Value    
                }
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkGw' -notepropertyvalue $networkDetails.gw
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkCidr' -notepropertyvalue $networkDetails.cidr
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkNetwork' -notepropertyvalue $networkDetails.network
                $az1RackNetworkObject | Add-Member -notepropertyname 'vcfManagementNetworkNetmask' -notepropertyvalue $networkDetails.netmask
            }

            $az1RackObject = New-Object -TypeName psobject
            $az1RackObject | Add-Member -notepropertyname 'hosts' -notepropertyvalue $az1RackHostsObject
            $az1RackObject | Add-Member -notepropertyname 'network' -notepropertyvalue $az1RackNetworkObject
            $az1Object | Add-Member -notepropertyname $rack -notepropertyvalue $az1RackObject

            If ($includeAz2)
            {
                If ($rack -eq "rack1")
                {
                    $az2RackNetworkObject = New-Object -TypeName psobject
                    #VMs
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVmVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_$($rackVariableModifier)mgmt_vm_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVmMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_$($rackVariableModifier)mgmt_vm_mtu"].Value
                    If ($workbookLayout -eq "9.0")
                    {
                        $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVmGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_$($rackVariableModifier)mgmt_vm_gateway_ip"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVmCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_$($rackVariableModifier)mgmt_vm_cidr"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVmNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_$($rackVariableModifier)mgmt_vm_network"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVmNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_$($rackVariableModifier)mgmt_vm_mask"].Value
                    }
                    else 
                    {
                        $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["mgmt_az1_$($rackVariableModifier)mgmt_vm_gateway_cidr"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVmGw' -notepropertyvalue $networkDetails.gw
                        $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVmCidr' -notepropertyvalue $networkDetails.cidr
                        $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVmNetwork' -notepropertyvalue $networkDetails.network
                        $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVmNetmask' -notepropertyvalue $networkDetails.netmask
                    }
                    
                    #Hosts
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)mgmt_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)mgmt_mtu"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)mgmt_gateway_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)mgmt_cidr"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)mgmt_network"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)mgmt_mask"].Value
        
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vmotion_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vmotion_mtu"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vmotion_pool_start_ip"].Value        
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vmotion_pool_end_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vmotion_gateway_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vmotion_cidr"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vmotion_network"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vmotion_mask"].Value
                    
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vsan_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vsan_mtu"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vsan_pool_start_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vsan_pool_end_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vsan_gateway_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vsan_cidr"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vsan_network"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)vsan_mask"].Value
            
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_mtu"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_pool_start_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_pool_end_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_gateway_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_cidr"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_network"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_mask"].Value
        
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_mtu"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_pool_start_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_pool_end_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_gateway_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_cidr"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_network"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_mask"].Value
            
                    $az2RackNetworkObject | Add-Member -notepropertyname 'uplinkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_uplink_profile_name"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'networkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_network_profile_name"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vcfNetworkPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)pool_name"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostIpAddressPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_network_pool_name"].Value 
                    If ($workbookLayout -eq "9.0")
                    {
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostIpAddressPoolDesc' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_network_pool_description"].Value 
                    }
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayAddressing' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_host_overlay_addressing_chosen"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'reuseExistingVcfNetworkPool' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)reuse_vcf_networkpool_chosen"].Value
                    $az2RackNetworkObject | Add-Member -NotePropertyName 'reuseExistingStaticIpPool' -NotePropertyValue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)host_overlay_new_pool_chosen"].Value

                    $az2RackObject = New-Object -TypeName psobject
                    $az2RackObject | Add-Member -notepropertyname 'hosts' -notepropertyvalue $az2RackHostsObject
                    $az2RackObject | Add-Member -notepropertyname 'network' -notepropertyvalue $az2RackNetworkObject
                    $az2Object | Add-Member -notepropertyname $rack -notepropertyvalue $az2RackObject    
                }
            }
        }
        #  End Rack Specific Stuff

        If ($pnpWorkbook.Workbook.Names["mgmt_vns_chosen"].value -eq "Centralized Connectivity")
        {
            $edgeNode1Object = New-Object -TypeName psobject
            $edgeNode1Object | Add-Member -NotePropertyName 'hostGroupName' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_ec01_en01_host_group_affinity_rule_name"].value
            $edgeNode1Object | Add-Member -NotePropertyName 'clusterName' -NotePropertyValue $vsphereClusterArray[0].clusterName
            $edgeNode1Object | Add-Member -NotePropertyName 'datastoreName' -NotePropertyValue $vsphereClusterArray[0].vsanDatastore
            $edgeNode1Object | Add-Member -NotePropertyName 'vmManagementPortgroupName' -NotePropertyValue $vsphereClusterArray[0].portGroupNames.az1.mgmtVm
            $edgeNode1Object | Add-Member -NotePropertyName 'name' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_fqdn"].value).split(".",2)[0]
            $edgeNode1Object | Add-Member -NotePropertyName 'hostname' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_en1_fqdn"].value
            $edgeNode1Object | Add-Member -NotePropertyName 'mgmtAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_mgmt_cidr"].value).split("/",2)[0]
            $edgeNode1Object | Add-Member -NotePropertyName 'mgmtGateway' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_gateway_ip"].value
            $edgeNode1Object | Add-Member -NotePropertyName 'mgmtPrefixLength' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_mgmt_cidr"].value).split("/",2)[1]
            If ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_edge_overlay_network_ip_allocation_chosen"].value -eq "Static IP List")
            {
                $edgeNode1Object | Add-Member -NotePropertyName 'overlayIpAddress1' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_en1_edge_overlay_interface_ip_1_ip"].value
                $edgeNode1Object | Add-Member -NotePropertyName 'overlayIpAddress2' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_en1_edge_overlay_interface_ip_2_ip"].value    
            }
            $edgeNode1Object | Add-Member -NotePropertyName 'overlayGateway' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_edge_overlay_gateway_ip"].value
            $edgeNode1Object | Add-Member -NotePropertyName 'overlayMask' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_edge_overlay_mask"].value
            If ($workbookLayout -eq "9.0")
            {
                $edgeNode1Object | Add-Member -NotePropertyName 'formfactor' -NotePropertyValue $pnpWorkbook.Workbook.Names["sizing_mgmt_ec_formfactor_chosen"].value
            }
            else
            {
                $edgeNode1Object | Add-Member -NotePropertyName 'formfactor' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_ec_formfactor_chosen"].value
            }
            
            $edgeNode1Object | Add-Member -NotePropertyName 'uplink01IpAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_uplink01_interface_cidr"].value).split("/",2)[0]
            $edgeNode1Object | Add-Member -NotePropertyName 'uplink02IpAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_uplink02_interface_cidr"].value).split("/",2)[0]

            $edgeNode2Object = New-Object -TypeName psobject
            $edgeNode2Object | Add-Member -NotePropertyName 'hostGroupName' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_ec01_en02_host_group_affinity_rule_name"].value
            $edgeNode2Object | Add-Member -NotePropertyName 'clusterName' -NotePropertyValue $vsphereClusterArray[0].clusterName
            $edgeNode2Object | Add-Member -NotePropertyName 'datastoreName' -NotePropertyValue $vsphereClusterArray[0].vsanDatastore
            $edgeNode2Object | Add-Member -NotePropertyName 'vmManagementPortgroupName' -NotePropertyValue $vsphereClusterArray[0].portGroupNames.az1.mgmtVm
            $edgeNode2Object | Add-Member -NotePropertyName 'name' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en2_fqdn"].value).split(".",2)[0]
            $edgeNode2Object | Add-Member -NotePropertyName 'hostname' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_en2_fqdn"].value
            $edgeNode2Object | Add-Member -NotePropertyName 'mgmtAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en2_mgmt_cidr"].value).split("/",2)[0]
            $edgeNode2Object | Add-Member -NotePropertyName 'mgmtGateway' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_mgmt_vm_gateway_ip"].value
            $edgeNode2Object | Add-Member -NotePropertyName 'mgmtPrefixLength' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en2_mgmt_cidr"].value).split("/",2)[1]
            If ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_edge_overlay_network_ip_allocation_chosen"].value -eq "Static IP List")
            {
                $edgeNode2Object | Add-Member -NotePropertyName 'overlayIpAddress1' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_en2_edge_overlay_interface_ip_1_ip"].value
                $edgeNode2Object | Add-Member -NotePropertyName 'overlayIpAddress2' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_en2_edge_overlay_interface_ip_2_ip"].value    
            }

            $edgeNode2Object | Add-Member -NotePropertyName 'overlayGateway' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_edge_overlay_gateway_ip"].value
            $edgeNode2Object | Add-Member -NotePropertyName 'overlayMask' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_edge_overlay_mask"].value
            If ($workbookLayout -eq "9.0")
            {
                $edgeNode2Object | Add-Member -NotePropertyName 'formfactor' -NotePropertyValue $pnpWorkbook.Workbook.Names["sizing_mgmt_ec_formfactor_chosen"].value
            }
            else 
            {
                $edgeNode2Object | Add-Member -NotePropertyName 'formfactor' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_ec_formfactor_chosen"].value
            }
            $edgeNode2Object | Add-Member -NotePropertyName 'uplink01IpAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en2_uplink01_interface_cidr"].value).split("/",2)[0]
            $edgeNode2Object | Add-Member -NotePropertyName 'uplink02IpAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en2_uplink02_interface_cidr"].value).split("/",2)[0]


            $nodesObject= New-Object -TypeName psobject
            $nodesObject | Add-Member -NotePropertyName 'node1' -NotePropertyValue $edgeNode1Object
            $nodesObject | Add-Member -NotePropertyName 'node2' -NotePropertyValue $edgeNode2Object

            $bgpPeer1Object = New-Object -TypeName psobject
            $bgpPeer1Object | Add-Member -NotePropertyName 'asn' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_tor1_peer_asn"].value
            $bgpPeer1Object | Add-Member -NotePropertyName 'id' -NotePropertyValue "-1"
            $bgpPeer1Object | Add-Member -NotePropertyName 'address' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_tor1_peer_ip"].value
            $bgpPeer1Object | Add-Member -NotePropertyName 'password' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_tor1_peer_bgp_password"].value

            $bgpPeer2Object = New-Object -TypeName psobject
            $bgpPeer2Object | Add-Member -NotePropertyName 'asn' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_tor2_peer_asn"].value
            $bgpPeer2Object | Add-Member -NotePropertyName 'id' -NotePropertyValue "-2"
            $bgpPeer2Object | Add-Member -NotePropertyName 'address' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_tor2_peer_ip"].value
            $bgpPeer2Object | Add-Member -NotePropertyName 'password' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_tor2_peer_bgp_password"].value

            $bgpObject = New-Object -TypeName psobject
            $bgpObject | Add-Member -NotePropertyName 'peer1' -NotePropertyValue $bgpPeer1Object
            $bgpObject | Add-Member -NotePropertyName 'peer2' -NotePropertyValue $bgpPeer2Object

            $edgeClusterObject = New-Object -TypeName psobject
            $edgeClusterObject | Add-Member -NotePropertyName 'name' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_ec_name"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'hostGroupAffinity' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_ec01_host_group_affinity_rule_chosen"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'hostSwitchProfileId' -NotePropertyValue "ce821684-e8b4-11e8-a5a1-5b81d6551107"
            $edgeClusterObject | Add-Member -NotePropertyName 'vlanTransportZoneId' -NotePropertyValue "1027ca04-24a8-11ef-9e70-06252099f24a"
            $edgeClusterObject | Add-Member -NotePropertyName 'edgeTrunk01PortgroupName' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_az1_uplink01_pg"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'edgeTrunk02PortgroupName' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_cl01_az1_uplink02_pg"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'placementType' -NotePropertyValue "PolicyVsphereDeploymentConfig"
            $edgeClusterObject | Add-Member -NotePropertyName 'edgeNodeTunnelEndpointVlan' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_edge_overlay_vlan"].value
            $edgeClusterObject | Add-Member -notepropertyname 'edgeNodeTunnelEndpointGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_edge_overlay_gateway_ip"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'edgeNodeTunnelEndpointNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_edge_overlay_network"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'edgeNodeTunnelEndpointCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_edge_overlay_cidr"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'edgeNodeTunnelEndpointNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_edge_overlay_mask"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'edgeNodeTunnelEndpointMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_ec_mtu"].Value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink01VlanId' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_uplink01_vlan"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink01Mtu' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_uplink01_mtu"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink01PrefixLength' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_uplink01_interface_cidr"].value).split("/",2)[1]
            $edgeClusterObject | Add-Member -notepropertyname 'uplink01Gw' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_uplink01_gateway_ip"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'uplink01Netmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_uplink01_mask"].Value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink02VlanId' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_uplink02_vlan"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink02Mtu' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_uplink02_mtu"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink02PrefixLength' -NotePropertyValue ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_uplink02_interface_cidr"].value).split("/",2)[1]
            $edgeClusterObject | Add-Member -notepropertyname 'uplink02Gw' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_uplink02_gateway_ip"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'uplink02Netmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_az1_uplink02_mask"].Value
            $edgeClusterObject | Add-Member -NotePropertyName 'localServicesID' -NotePropertyValue "ac4b6e79-e7ce-4458-9bdb-40d8c964b1d8"
            $edgeClusterObject | Add-Member -NotePropertyName 't0DisplayName' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_tier0_name"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'localAsnNumber' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_en_asn"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'transitSubnet' -NotePropertyValue "100.64.0.0/21"
            $edgeClusterObject | Add-Member -NotePropertyName 'bgp' -NotePropertyValue $bgpObject
            $edgeClusterObject | Add-Member -NotePropertyName 'nodes' -NotePropertyValue $nodesObject
            $edgeClusterObject | Add-Member -NotePropertyName 'haMode' -NotePropertyValue (($pnpWorkbook.Workbook.Names["mgmt_tier0_ha_chosen"].value).ToUpper()).replace(" ","_")
            If ($workbookLayout -eq "9.0")
            {
                $edgeClusterObject | Add-Member -NotePropertyName 'externalIpBlocks' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_vpc_ext_ip_blocks"].value
                $edgeClusterObject | Add-Member -NotePropertyName 'privateTgwIpBlocks' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_vpc_transit_gateway_ip_blocks"].value            
            }
            else
            {
                $edgeClusterObject | Add-Member -NotePropertyName 'externalIpBlocks' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_vpc_ext_ip_blocks_cidr"].value
                $edgeClusterObject | Add-Member -NotePropertyName 'privateTgwIpBlocks' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_vpc_transit_gateway_ip_blocks_cidr"].value
            } 
            If ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_edge_overlay_network_ip_allocation_chosen"].value -eq "Static IP List")
            {
                $edgeClusterObject | Add-Member -NotePropertyName 'tepMode' -NotePropertyValue 'StaticIpv4List'
            }
            elseif ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_edge_overlay_network_ip_allocation_chosen"].value -eq "IP Pool")
            {
                $edgeClusterObject | Add-Member -NotePropertyName 'tepMode' -NotePropertyValue 'StaticIpv4Pool'
                $edgeClusterObject | Add-Member -NotePropertyName 'ipPoolName' -NotePropertyValue $pnpWorkbook.Workbook.Names["mgmt_az1_edge_overlay_network_pool_name"].value                
            }
            elseif ($pnpWorkbook.Workbook.Names["mgmt_az1_en1_edge_overlay_network_ip_allocation_chosen"].value -eq "DHCP")
            {
                $edgeClusterObject | Add-Member -NotePropertyName 'tepMode' -NotePropertyValue 'Dhcpv4'
            }
        }
        
        $managementInstanceObject = New-Object -TypeName psobject
        $managementInstanceObject | Add-Member -notepropertyname 'instance' -notepropertyvalue $instance
        $managementInstanceObject | Add-Member -notepropertyname 'version' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_version_chosen"].Value
        $managementInstanceObject | Add-Member -notepropertyname 'deploymentProfile' -notepropertyvalue $deploymentProfileObject
        $managementInstanceObject | Add-Member -notepropertyname 'vcfInstanceName' -notepropertyvalue $vcfInstanceName
        $managementInstanceObject | Add-Member -notepropertyname 'domainType' -notepropertyvalue "Management"
        $managementInstanceObject | Add-Member -notepropertyname 'domainName' -notepropertyvalue $domainName
        $managementInstanceObject | Add-Member -notepropertyname 'az1' -notepropertyvalue $az1Object
        If ($az2Object)
        {
            $managementInstanceObject | Add-Member -notepropertyname 'az2' -notepropertyvalue $az2Object
        }        
        $managementInstanceObject | Add-Member -notepropertyname 'autoGeneratedPasswords' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_domain_password_creation_chosen"].Value
        $managementInstanceObject | Add-Member -notepropertyname 'hostCredentials' -notepropertyvalue $hostCredentialsObject
        $managementInstanceObject | Add-Member -notepropertyname 'sddcManager' -notepropertyvalue $sddcManagerObject
        $managementInstanceObject | Add-Member -notepropertyname 'vcenterServer' -notepropertyvalue $vcenterServerObject
        $managementInstanceObject | Add-Member -notepropertyname 'vsphereClusters' -notepropertyvalue $vsphereClusterArray
        $managementInstanceObject | Add-Member -notepropertyname 'nsxtManager' -notepropertyvalue $nsxtManagerObject

        If ($pnpWorkbook.Workbook.Names["mgmt_vns_chosen"].value -eq "Centralized Connectivity")
        {
            $managementInstanceObject | Add-Member -notepropertyname 'edgeCluster' -notepropertyvalue $edgeClusterObject
        }

        $missingVnaValues = @($null, "", "Value Missing", "Not Required")
        $vnaClusterName = $null
        $vnaNodeACidr = $null
        $vnaNodeBCidr = $null
        $vnaNodeAIpAddress = $null
        $vnaNodeBIpAddress = $null
        $vnaNodeAFqdn = $pnpWorkbook.Workbook.Names["mgmt_vnaa_fqdn"].Value
        $vnaNodeBFqdn = $pnpWorkbook.Workbook.Names["mgmt_vnab_fqdn"].Value
        If ($workbookLayout -eq "9.0")
        {
            $vnaNodeAIpAddress = $pnpWorkbook.Workbook.Names["mgmt_vnaa_ip"].Value
            $vnaNodeBIpAddress = $pnpWorkbook.Workbook.Names["mgmt_vnab_ip"].Value
            $vnaExternalIpBlocks = $null

            $vnaManagementPrefixLength = 0
            If ([int]::TryParse(($az1Object.rack1.network.mgmtVmCidr -split "/", 2)[1], [ref]$vnaManagementPrefixLength) -and
                $vnaManagementPrefixLength -ge 0 -and $vnaManagementPrefixLength -le 32)
            {
                If ($vnaNodeAIpAddress -notin $missingVnaValues)
                {
                    $vnaNodeACidr = "$vnaNodeAIpAddress/$vnaManagementPrefixLength"
                }
                If ($vnaNodeBIpAddress -notin $missingVnaValues)
                {
                    $vnaNodeBCidr = "$vnaNodeBIpAddress/$vnaManagementPrefixLength"
                }
            }
        }
        else
        {
            $vnaClusterName = $pnpWorkbook.Workbook.Names["mgmt_vpc_vna_cluster_name"].Value
            $vnaExternalIpBlocks = $pnpWorkbook.Workbook.Names["mgmt_vpc_ext_ip_blocks_cidr"].Value
            $vnaNodeACidr = $pnpWorkbook.Workbook.Names["input_mgmt_vnaa_cidr"].Value
            $vnaNodeBCidr = $pnpWorkbook.Workbook.Names["input_mgmt_vnab_cidr"].Value
            If ($vnaNodeACidr -notin $missingVnaValues)
            {
                $vnaNodeAIpAddress = ($vnaNodeACidr -split "/", 2)[0]
            }
            If ($vnaNodeBCidr -notin $missingVnaValues)
            {
                $vnaNodeBIpAddress = ($vnaNodeBCidr -split "/", 2)[0]
            }
        }
        If ($vnaClusterName -in $missingVnaValues -and $vnaNodeAFqdn -notin $missingVnaValues)
        {
            $vnaClusterName = ($vnaNodeAFqdn -split "\.", 2)[0]
        }

        If ($workbookLayout -ne "9.0" -and $vnaExternalIpBlocks -in $missingVnaValues)
        {
            $vnaExternalIpBlocks = $az1Object.rack1.network.dtgwCidr
        }

        $vnaClusterObject = New-Object -TypeName psobject
        $vnaClusterObject | Add-Member -NotePropertyName 'name' -NotePropertyValue ($vnaClusterName | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'formFactor' -NotePropertyValue "MEDIUM"
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeAFqdn' -NotePropertyValue ($vnaNodeAFqdn | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeBFqdn' -NotePropertyValue ($vnaNodeBFqdn | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeAIpAddress' -NotePropertyValue ($vnaNodeAIpAddress | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeBIpAddress' -NotePropertyValue ($vnaNodeBIpAddress | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeACidr' -NotePropertyValue ($vnaNodeACidr | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeBCidr' -NotePropertyValue ($vnaNodeBCidr | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'externalIpBlocks' -NotePropertyValue ($vnaExternalIpBlocks | Where-Object { $_ -notin $missingVnaValues })
        $managementInstanceObject | Add-Member -NotePropertyName 'vnaCluster' -NotePropertyValue $vnaClusterObject
        
        If ($az2Object)
        {
            $stretchClusterObject = New-Object -type pscustomobject
            $stretchClusterObject | Add-Member -notepropertyname 'required' -notepropertyvalue $true
            $stretchClusterObject | Add-Member -notepropertyname 'witnessFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_witness_fqdn"].Value
            $stretchClusterObject | Add-Member -notepropertyname 'witnessVsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_witnessaz_mgmt_cidr"].Value
            $stretchClusterObject | Add-Member -notepropertyname 'witnessVsanIp' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_witness_ip"].Value
            $managementInstanceObject | Add-Member -notepropertyname 'stretchCluster' -notepropertyvalue $stretchClusterObject
        }

        $networkPoolCreationRequired = $false
        
        Foreach ($rack in $rackIDArray)
        {
            Foreach ($az in "az1","az2")
            {
                If ($managementInstanceObject.$($az).$($rack).network.reuseExistingVcfNetworkPool -in "Exclude","Create a new VCF Network Pool")
                {
                    $networkPoolCreationRequired = $true
                }        
            }            
        }
        $managementInstanceObject | Add-Member -notepropertyname 'networkPoolCreationRequired' -notepropertyvalue $networkPoolCreationRequired

        # AVI Load Balancer
        If ($pnpWorkbook.Workbook.Names["mgmt_avi_loadbalancer_chosen"].Value -eq "Include")
        {
            $aviLbObject = New-Object -TypeName psobject
            $aviLbObject | Add-Member -notepropertyname 'formFactor' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_avilb_cluster_formfactor_chosen"].Value
            $aviLbObject | Add-Member -notepropertyname 'haMode' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_avilb_ha_chosen"].Value
            $aviLbObject | Add-Member -notepropertyname 'version' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_avilb_cluster_version"].Value
            $aviLbObject | Add-Member -notepropertyname 'rootPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_avilb_root_password"].Value
            $aviLbObject | Add-Member -notepropertyname 'mgraIp' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_avilb_mgra_ip"].Value
            $aviLbObject | Add-Member -notepropertyname 'mgrbIp' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_avilb_mgrb_ip"].Value
            $aviLbObject | Add-Member -notepropertyname 'mgrcIp' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_avilb_mgrc_ip"].Value
            $aviLbObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_avilb_fqdn"].Value
            $aviLbObject | Add-Member -notepropertyname 'clusterName' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_avilb_cluster_name"].Value
            $aviLbObject | Add-Member -notepropertyname 'vcfopsAdminPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["mgmt_avilb_vcfops_password"].Value
            $managementInstanceObject | Add-Member -notepropertyname 'aviLb' -notepropertyvalue $aviLbObject
        }

        Return $managementInstanceObject
    }
    Catch {
        LogMessage -type ERROR -message "Management Object failed to generate for $instance Instance. Please consult the error message and remediate"
        LogMessage -type ERROR -message "At $($_.InvocationInfo.ScriptName):$($_.InvocationInfo.ScriptLineNumber)"
        LogMessage -type ERROR -message "$($_.InvocationInfo.Line.Trim())"
        LogMessage -type ERROR -message "$($_.Exception.Message)"
        Throw $_
    }
}

Function New-WorkloadInstanceObject
{   
    Param (
        [Parameter (Mandatory = $true)] [Object]$pnpWorkbook,
        [Parameter (Mandatory = $false)] [Switch]$silent,
        [Parameter (Mandatory = $false)] [switch]$platformTools,
        [Parameter (Mandatory = $false)] [string]$workbookLayout
    )

    Try {
        
        If (!$silent)
        {
            LogMessage -type INFO -message "Extracting data specific to Workload Domain Creation"
        }

        $vcfVersion = $pnpWorkbook.Workbook.Names["vcf_version_chosen"].Value

        If (!$workbookLayout)
       {
            If ($vcfVersion -like "9.0*") {
            $workbookLayout = "9.0"
            }
            elseif ($vcfVersion -like "9.1.0*" -or $vcfVersion -eq "9.1") {
            $workbookLayout = "9.1"
            }
            else {
            $workbookLayout = "9.1.1"
            }
        }
        If ($pnpWorkbook.Workbook.Names["mgmt_domain_chosen"].Value -eq "First Instance")
        {
            $instance = "InstanceA"
        }
        else
        {
            $instance = "InstanceB"
        }
        
        $includeAz2 = ($pnpWorkbook.Workbook.Names["wld_stretched_cluster_result"].Value -eq "Included") -or ($platformTools)
        
        If ($pnpWorkbook.Workbook.Names["wld_domain_chosen"].Value -eq "Deploy Workload Domain with a Multi-Rack Layer 3 Cluster")
        {
            $multiRackChosen = "Y"
        }
        else
        {
            $multiRackChosen = "N"
        }
        If ($multiRackChosen -eq "Y")
        {
            $totalRackCount = ([INT]($pnpWorkbook.Workbook.Names["wld_multi_rack_count_chosen"].Value) + 1)
            $computeRackCount = $totalRackCount
        }
        else
        {
            $totalRackCount = 1
            $computeRackCount = 1
        }
        $dedicatedEdgeClusters = $false
        $computeHostsPerRack = $pnpWorkbook.Workbook.Names["wld_compute_hosts_per_rack_chosen"].Value
        
        $rackInformation = New-Object -TypeName psobject
        $rackInformation | Add-Member -notepropertyname 'multiRackChosen' -notepropertyvalue $multiRackChosen
        $rackInformation | Add-Member -notepropertyname 'totalRackCount' -notepropertyvalue $totalRackCount
        $rackInformation | Add-Member -notepropertyname 'computeRackCount' -notepropertyvalue $computeRackCount
        $rackInformation | Add-Member -notepropertyname 'computeHostsPerRack' -notepropertyvalue $computeHostsPerRack
        $rackInformation | Add-Member -notepropertyname 'dedicatedEdgeClusters' -notepropertyvalue $dedicatedEdgeClusters

        $domainName = $pnpWorkbook.Workbook.Names["wld_sddc_domain"].Value

        $vcenterServerObject = New-Object -TypeName psobject
        $vcenterServerObject | Add-Member -notepropertyname 'vcenterSize' -notepropertyvalue "Medium"
        $vcenterServerObject | Add-Member -notepropertyname 'hostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_vc_hostname"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_vc_fqdn"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'ipAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_vc_ip"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'adminUser' -notepropertyvalue "administrator@$($pnpWorkbook.Workbook.Names["wld_sso_domain_name"].Value)"
        $vcenterServerObject | Add-Member -notepropertyname 'rootUser' -notepropertyvalue 'root'
        $vcenterServerObject | Add-Member -notepropertyname 'adminPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_administrator_vsphere_local_password"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'rootPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_vcenter_root_password"].Value
        $vcenterServerObject | Add-Member -notepropertyname 'datacenter' -notepropertyvalue "$($domainName)-dc"

        $vdsArray = @()
        $vdsArray += [PSCustomObject]@{
            'vdsName' = $pnpWorkbook.Workbook.Names["wld_cl01_vds01_name"].Value
            'pNics' = $pnpWorkbook.Workbook.Names["wld_cl01_vds01_pnics"].Value
            'mtu' = $pnpWorkbook.Workbook.Names["wld_cl01_vds01_mtu"].Value -as [STRING]
            'type' = $pnpWorkbook.Workbook.Names["wld_cl01_vds01_link_type_chosen"].Value
        }
        If ($vdsArray[0].type -eq "VDS LAG")
        {
            $vdsArray[0] | Add-Member -notePropertyName 'lagName' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds01_lag_name"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'lagMode' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds01_lacp_mode_chosen"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'lagLoadBalancing' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds01_lag_lbt_chosen"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'lagTimeout' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds01_lacp_timeout_chosen"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'uplinkCount' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds01_uplink_count"].Value            
        }
        $vdsArray += [PSCustomObject]@{
            'vdsName' = $pnpWorkbook.Workbook.Names["wld_cl01_vds02_name"].Value
            'pNics' = $pnpWorkbook.Workbook.Names["wld_cl01_vds02_pnics"].Value
            'mtu' = $pnpWorkbook.Workbook.Names["wld_cl01_vds02_mtu"].Value -as [STRING]
            'type' = $pnpWorkbook.Workbook.Names["wld_cl01_vds02_link_type_chosen"].Value
        }
        If ($vdsArray[1].type -eq "VDS LAG")
        {
            $vdsArray[1] | Add-Member -notePropertyName 'lagName' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds02_lag_name"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'lagMode' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds02_lacp_mode_chosen"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'lagLoadBalancing' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds02_lag_lbt_chosen"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'lagTimeout' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds02_lacp_timeout_chosen"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'uplinkCount' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds02_uplink_count"].Value
        }
        $vdsArray += [PSCustomObject]@{
            'vdsName' = $pnpWorkbook.Workbook.Names["wld_cl01_vds03_name"].Value
            'pNics' = $pnpWorkbook.Workbook.Names["wld_cl01_vds03_pnics"].Value
            'mtu' = $pnpWorkbook.Workbook.Names["wld_cl01_vds03_mtu"].Value -as [STRING]
            'type' = $pnpWorkbook.Workbook.Names["wld_cl01_vds03_link_type_chosen"].Value
        }
        If ($vdsArray[2].type -eq "VDS LAG")
        {
            $vdsArray[2] | Add-Member -notePropertyName 'lagName' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds03_lag_name"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'lagMode' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds03_lacp_mode_chosen"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'lagLoadBalancing' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds03_lag_lbt_chosen"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'lagTimeout' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds03_lacp_timeout_chosen"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'uplinkCount' -notePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_vds03_uplink_count"].Value
        }

        $az1PortGroups = New-Object -TypeName psobject
        $az1PortGroups | Add-Member -notepropertyname 'mgmtVm' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_az1_mgmt_vm_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'mgmt' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_az1_mgmt_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'vmotion' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_az1_vmotion_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'vsan' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_az1_principal_storage_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'vsanClient' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_az1_vsan_storage_client_pg"].Value
        
        $az2PortGroups = New-Object -TypeName psobject
        $az2PortGroups | Add-Member -notepropertyname 'mgmtVm' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_az1_mgmt_vm_pg"].Value
        $az2PortGroups | Add-Member -notepropertyname 'mgmt' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_az2_mgmt_pg"].Value
        $az2PortGroups | Add-Member -notepropertyname 'vmotion' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_az2_vmotion_pg"].Value
        $az2PortGroups | Add-Member -notepropertyname 'vsan' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_az2_principal_storage_pg"].Value
        $az2PortGroups | Add-Member -notepropertyname 'vsanClient' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_az2_vsan_storage_client_pg"].Value

        $portGroupNames = New-Object -TypeName psobject
        $portGroupNames | Add-Member -notepropertyname 'az1' -notepropertyvalue $az1PortGroups
        $portGroupNames | Add-Member -notepropertyname 'az2' -notepropertyvalue $az2PortGroups

        $vsphereClusterArray = @()
        $vsphereClusterArray += [PSCustomObject]@{
            'clusterName' = $pnpWorkbook.Workbook.Names["wld_cl01_cluster"].Value
            'clusterIndex' = 1
            'vlcmModel' = 'Images'
            'vsanDatastore' = $pnpWorkbook.Workbook.Names["wld_cl01_vsan_datastore"].Value
            'vsanftt' = $pnpWorkbook.Workbook.Names["wld_cl01_vsan_ftt_chosen"].Value
            'vsanDedup' = $pnpWorkbook.Workbook.Names["wld_cl01_vsan_dedupe_compression_chosen"].Value
            'nfsDatastoreName' = $pnpWorkbook.Workbook.Names["wld_cl01_nfs_datastore_name"].Value
            'nfsSharePath' = $pnpWorkbook.Workbook.Names["wld_cl01_nfs_share_path"].Value
            'nfsServerAddress' = $pnpWorkbook.Workbook.Names["wld_cl01_nfs_server_address"].Value
            'primaryAzVmGroup' = ($pnpWorkbook.Workbook.Names["wld_cl01_cluster"].Value + "_primary-az-vmgroup")
            'evcMode' = $pnpWorkbook.Workbook.Names["wld_cl01_evc_mode"].Value
            'vdsProfile' = $pnpWorkbook.Workbook.Names["wld_cl01_vds_profile_chosen"].Value
            'nsxOperationDefaultMode' = $pnpWorkbook.Workbook.Names["wld_nsx_default_operation_mode_chosen"].Value
            'nsxOperationSelectedMode' = $pnpWorkbook.Workbook.Names["wld_nsx_operation_mode_chosen"].Value
            'vds' = $vdsArray
            'portGroupNames' = $portGroupNames
            'storageModel' = $pnpWorkbook.Workbook.Names["wld_principal_storage_chosen"].Value
            'secondaryStorage' = $pnpWorkbook.Workbook.Names["wld_secondary_storage_chosen"].Value
            'imageName' = $pnpWorkbook.Workbook.Names["wld_cl01_image_name"].Value
        }
        If ($workbookLayout -ne "9.0")
        {
            $vsphereClusterArray[0] | Add-Member -notepropertyname 'vsanDIT' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_vsan_dit_chosen"].Value
            $vsphereClusterArray[0] | Add-Member -notepropertyname 'vsanRekey' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_vsan_dit_rekey_result"].Value
        }

        $supervisorActivationSpecObject = New-Object -TypeName psobject
        $supervisorActivationSpecObject | Add-Member -notepropertyname 'name'                   -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_name"].Value
        $supervisorActivationSpecObject | Add-Member -notepropertyname 'serviceCidr'            -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_service_cidr"].Value
        $supervisorActivationSpecObject | Add-Member -notepropertyname 'zoneName'               -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_cluster_zn_name"].Value
        $supervisorActivationSpecObject | Add-Member -notepropertyname 'controlPlaneRange'      -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_control_plane_ip_range"].Value
        $supervisorActivationSpecObject | Add-Member -notepropertyname 'dns'                    -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_dns"].Value
        $supervisorActivationSpecObject | Add-Member -notepropertyname 'ntp'                    -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_ntp"].Value
        $supervisorActivationSpecObject | Add-Member -notepropertyname 'privateTgwCidr'         -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_private_transit_gateway_cidr"].Value
        $supervisorActivationSpecObject | Add-Member -notepropertyname 'privateCidr'            -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_private_cidr"].Value
        $supervisorActivationSpecObject | Add-Member -notepropertyname 'nsxProject'             -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_nsx_project"].Value
        $supervisorActivationSpecObject | Add-Member -notepropertyname 'vpcProfile'             -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_vpc_profile"].Value
        $vsphereClusterArray[0] | Add-Member -notepropertyname 'supervisorActivationSpec' -notepropertyvalue $supervisorActivationSpecObject

        $supervisorSpecObject = New-Object -TypeName psobject
        $supervisorSpecObject | Add-Member -notepropertyname 'name'                   -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_name"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'zoneName'               -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_zone_name"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'gateway'                -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_mgmt_vm_gateway_cidr"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'controlPlaneRange'      -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_ip_address_range"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'serviceCidr'            -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_vpc_service_cidr"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'privateCidr'            -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_vpc_priv_cidr"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'nsxProject'             -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_nsx_project"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'vpcProfile'             -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_vpc_connectivity_profile"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'dns'                    -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_wld_dns_server"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'ntp'                    -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_wld_ntp_server"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'managementDns'          -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_mgmt_dns_server"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'managementNtp'          -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_mgmt_ntp_server"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'searchDomains'          -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_mgmt_dns_zones"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'storagePolicy'          -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_cp_storage_policy"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'ephemeralStoragePolicy' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_ed_storage_policy"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'imageStoragePolicy'     -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_ic_storage_policy"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'controlPlaneSize'       -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_ctrl_plane_size_chosen"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'controlPlaneHa'         -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_ctrl_plane_ha_chosen"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'apiServerFqdn'          -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_api_server_fqdn"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'ipMode'                 -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_supvr_ip_mode_chosen"].Value
        $supervisorSpecObject | Add-Member -notepropertyname 'privateTgwCidr'         -notepropertyvalue $null

        # Only 9.0 shares the Deploy inputs. Never fill blank Configure fields from Deploy on 9.1.
        If (!$pnpWorkbook.Workbook.Names["wld_supvr_name"])
        {
            $supervisorSpecObject.name              = $supervisorActivationSpecObject.name
            $supervisorSpecObject.zoneName          = $supervisorActivationSpecObject.zoneName
            $supervisorSpecObject.controlPlaneRange = $supervisorActivationSpecObject.controlPlaneRange
            $supervisorSpecObject.serviceCidr       = $supervisorActivationSpecObject.serviceCidr
            $supervisorSpecObject.privateCidr       = $supervisorActivationSpecObject.privateCidr
            $supervisorSpecObject.privateTgwCidr    = $supervisorActivationSpecObject.privateTgwCidr
            $supervisorSpecObject.nsxProject        = $supervisorActivationSpecObject.nsxProject
            $supervisorSpecObject.vpcProfile        = $supervisorActivationSpecObject.vpcProfile
            $supervisorSpecObject.dns               = $supervisorActivationSpecObject.dns
            $supervisorSpecObject.ntp               = $supervisorActivationSpecObject.ntp
        }
        $vsphereClusterArray[0] | Add-Member -notepropertyname 'supervisorSpec' -notepropertyvalue $supervisorSpecObject

        $nsxtManagerObject = New-Object -TypeName psobject
        $nsxtManagerObject | Add-Member -notepropertyname 'hostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_hostname"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'ipAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_vip_ip"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_vip_fqdn"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'adminUser' -notepropertyvalue "admin"
        $nsxtManagerObject | Add-Member -notepropertyname 'adminPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_lm_admin_password"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'rootPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_lm_root_password"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'auditPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_lm_audit_password"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeAFQDN' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_mgra_fqdn"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeBFQDN' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_mgrb_fqdn"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeCFQDN' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_mgrc_fqdn"].Value        
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeAHostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_mgra_hostname"].Value        
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeBHostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_mgrb_hostname"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeCHostname' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_mgrc_hostname"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeAIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_mgra_ip"].Value        
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeBIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_mgrb_ip"].Value
        $nsxtManagerObject | Add-Member -notepropertyname 'nodeCIpAddress' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_mgrc_ip"].Value        
        $nsxtManagerObject | Add-Member -notepropertyname 'formFactor' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsxt_appliance_size_chosen"].Value

        $hostCredentialsObject = New-Object -TypeName psobject
        $hostCredentialsObject | Add-Member -notepropertyname 'esxiPassword' -notepropertyvalue $pnpWorkbook.Workbook.names["wld_esx_root_password"].Value
        $hostCredentialsObject | Add-Member -notepropertyname 'esxiUsername' -notepropertyvalue $pnpWorkbook.Workbook.names["wld_esx_root_username"].Value
        
        # End Domain Specific Stuff

        #Define AZs for the domain
        $az1Object = New-Object -TypeName psobject

        # Start Rack Specific Stuff
        $rackIDArray = @()
        Foreach ($_ in (1..$totalRackCount)) {$rackIDArray += "rack$($_)"}
        Foreach ($rack in $rackIDArray)
        {   
            If ($rack -eq "rack1")
            {
                $rackVariableModifier = ""
            }
            else
            {
                $rackVariableModifier = "$($rack)_"
            }

            $az1RackHostNames = @(($pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_hostnames"].Value) | Where-Object {$_ -notin "Value Missing","Not Required"})
            $az1RackHostMgmtIps = @(($pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_mgmt_ips"].Value) | Where-Object {$_ -notin "Value Missing","Not Required"})
            $az1RackHostFqdns = @(($pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_fqdns"].Value) | Where-Object {$_ -notin "Value Missing","Not Required" -and $_ -ne ""})
            
            $az1RackHostsObject = @()
            Foreach ($az1RackHost in $az1RackHostFqdns)
            {
                $az1RackHostObject = [pscustomobject]@{
                    'mgmtIp'   = $az1RackHostMgmtIps[$az1RackHostFqdns.indexof($az1RackHost)]
                    'hostname' = $az1RackHostNames[$az1RackHostFqdns.indexof($az1RackHost)]
                    'fqdn'     = $az1RackHostFqdns[$az1RackHostFqdns.indexof($az1RackHost)]
                }
                $az1RackHostsObject += $az1RackHostObject
            }
             
            $az1RackNetworkObject = New-Object -TypeName psobject
            
            #VMs
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_mgmt_vm_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_mgmt_vm_gateway_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmGatewayCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_mgmt_vm_gateway_cidr"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_mgmt_vm_mtu"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_mgmt_vm_cidr"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_mgmt_vm_network"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVmNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_mgmt_vm_mask"].Value
            
            #Hosts
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)mgmt_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)mgmt_mtu"].Value
            If ($workbookLayout -eq "9.0")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)mgmt_gateway_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)mgmt_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)mgmt_network"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)mgmt_mask"].Value
            }
            else
            {
                $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)mgmt_gateway_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtGw' -notepropertyvalue $networkDetails.gw
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtCidr' -notepropertyvalue $networkDetails.cidr
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtNetwork' -notepropertyvalue $networkDetails.network
                $az1RackNetworkObject | Add-Member -notepropertyname 'mgmtNetmask' -notepropertyvalue $networkDetails.netmask
            }

            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)vmotion_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)vmotion_mtu"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)vmotion_pool_start_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)vmotion_pool_end_ip"].Value
            If ($workbookLayout -eq "9.0")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)vmotion_gateway_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)vmotion_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)vmotion_network"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)vmotion_mask"].Value
            }
            else
            {
                $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)vmotion_gateway_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionGw' -notepropertyvalue $networkDetails.gw
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionCidr' -notepropertyvalue $networkDetails.cidr
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionNetwork' -notepropertyvalue $networkDetails.network
                $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionNetmask' -notepropertyvalue $networkDetails.netmask
            }
            
            If (($pnpWorkbook.Workbook.Names["wld_secondary_storage_chosen"].Value -eq "vSAN Storage Client Network") -and ($rack -eq "rack1"))
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)storage_cluster_vlan"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)storage_cluster_mtu"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)storage_cluster_pool_start_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)storage_cluster_pool_end_ip"].Value
                If ($workbookLayout -eq "9.0")
                {
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)storage_cluster_gateway_ip"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)storage_cluster_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)storage_cluster_network"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)storage_cluster_mask"].Value
                }
                else
                {
                    $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)storage_cluster_gateway_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterGw' -notepropertyvalue $networkDetails.gw
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterCidr' -notepropertyvalue $networkDetails.cidr
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterNetwork' -notepropertyvalue $networkDetails.network
                    $az1RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterNetmask' -notepropertyvalue $networkDetails.netmask
                }
            }

            $az1RackNetworkObject | Add-Member -notepropertyname 'vsanVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)principal_storage_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vsanMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)principal_storage_mtu"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vsanPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)principal_storage_pool_start_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vsanPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)principal_storage_pool_end_ip"].Value
            If ($workbookLayout -eq "9.0")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)principal_storage_gateway_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)principal_storage_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)principal_storage_network"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)principal_storage_mask"].Value
            }
            else
            {
                $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)principal_storage_gateway_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $networkDetails.gw
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $networkDetails.cidr
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $networkDetails.network
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $networkDetails.netmask
            }
    
            If ($rack -eq "rack1") 
            {
                If ($pnpWorkbook.Workbook.Names["wld_secondary_storage_chosen"].Value -ne "Exclude")
                {
                    $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)secondary_storage_vlan"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)secondary_storage_mtu"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)secondary_storage_pool_start_ip"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)secondary_storage_pool_end_ip"].Value
                    If ($workbookLayout -eq "9.0")
                    {
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)secondary_storage_gateway_ip"].Value
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)secondary_storage_cidr"].Value
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)secondary_storage_network"].Value
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)secondary_storage_mask"].Value
                    }
                    else
                    {
                        $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)secondary_storage_gateway_cidr"].Value
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageGw' -notepropertyvalue $networkDetails.gw
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageCidr' -notepropertyvalue $networkDetails.cidr
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetwork' -notepropertyvalue $networkDetails.network
                        $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetmask' -notepropertyvalue $networkDetails.netmask
                    }
                }
                
                $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_dtgw_mtu"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_dtgw_vlan"].Value
                If ($workbookLayout -eq "9.0")
                {
                    $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_dtgw_gateway_ip"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_dtgw_cidr"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_dtgw_network"].Value
                    $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_dtgw_mask"].Value
                }
                else 
                {
                    $dtgwGatewayCidr = $pnpWorkbook.Workbook.Names["wld_az1_dtgw_gateway_cidr"].Value
                    If ($dtgwGatewayCidr -notin $null, "", "Value Missing", "Not Required")
                    {
                        $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $dtgwGatewayCidr
                        $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwGw' -notepropertyvalue $networkDetails.gw
                        $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwCidr' -notepropertyvalue $networkDetails.cidr
                        $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwNetwork' -notepropertyvalue $networkDetails.network
                        $az1RackNetworkObject | Add-Member -notepropertyname 'dtgwNetmask' -notepropertyvalue $networkDetails.netmask
                    }
                }
            }

            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_mtu"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_pool_start_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_pool_end_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_gateway_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_cidr"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_Network"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_mask"].Value
        
            $az1RackNetworkObject | Add-Member -notepropertyname 'vcfNetworkPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)pool_name"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'networkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_network_profile_name"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'uplinkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_uplink_profile_name"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostIpAddressPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_network_pool_name"].Value 
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayAddressing' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_host_overlay_addressing_chosen"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'reuseExistingVcfNetworkPool' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)reuse_vcf_networkpool_chosen"].Value
            $az1RackNetworkObject | Add-Member -NotePropertyName 'reuseExistingStaticIpPool' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_$($rackVariableModifier)host_overlay_new_pool_chosen"].Value

            $az1RackObject = New-Object -TypeName psobject
            $az1RackObject | Add-Member -notepropertyname 'hosts' -notepropertyvalue $az1RackHostsObject
            $az1RackObject | Add-Member -notepropertyname 'network' -notepropertyvalue $az1RackNetworkObject
            $az1Object | Add-Member -notepropertyname $rack -notepropertyvalue $az1RackObject
      
            If ($includeAz2)
            {
                If ($rack -eq "rack1")
                {                                       
                    #Hosts
                    $az2RackHostNames = @(($pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_hostnames"].Value) | Where-Object {$_ -notin "Value Missing","Not Required"})
                    $az2RackHostMgmtIps = @(($pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_mgmt_ips"].Value) | Where-Object {$_ -notin "Value Missing","Not Required"})
                    $az2RackHostFqdns = @(($pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_fqdns"].Value) | Where-Object {$_ -notin "Value Missing","Not Required" -and $_ -ne ""})
                    
                    $az2RackHostsObject = @()
                    Foreach ($az2RackHost in $az2RackHostFqdns)
                    {
                        $az2RackHostObject = [pscustomobject]@{
                            'mgmtIp'   = $az2RackHostMgmtIps[$az2RackHostFqdns.indexof($az2RackHost)]
                            'hostname' = $az2RackHostNames[$az2RackHostFqdns.indexof($az2RackHost)]
                            'fqdn'     = $az2RackHostFqdns[$az2RackHostFqdns.indexof($az2RackHost)]
                        }
                        $az2RackHostsObject += $az2RackHostObject
                    }        
                    
                    $az2RackNetworkObject = New-Object -TypeName psobject
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)mgmt_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)mgmt_mtu"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)mgmt_gateway_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)mgmt_cidr"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)mgmt_network"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'mgmtNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)mgmt_mask"].Value
    
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)vmotion_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)vmotion_mtu"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)vmotion_pool_start_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)vmotion_pool_end_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)vmotion_gateway_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)vmotion_cidr"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)vmotion_network"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)vmotion_mask"].Value                
                    
                    If ($pnpWorkbook.Workbook.Names["wld_secondary_storage_chosen"].Value -eq "vSAN Storage Client Network")
                    {
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)storage_cluster_vlan"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)storage_cluster_mtu"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)storage_cluster_pool_start_ip"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)storage_cluster_pool_end_ip"].Value
                        If ($workbookLayout -eq "9.0")
                        {
                            $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)storage_cluster_gateway_ip"].Value
                            $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)storage_cluster_cidr"].Value
                            $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)storage_cluster_network"].Value
                            $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)storage_cluster_mask"].Value
                        }
                        else
                        {
                            $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)storage_cluster_gateway_cidr"].Value
                            $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterGw' -notepropertyvalue $networkDetails.gw
                            $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterCidr' -notepropertyvalue $networkDetails.cidr
                            $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterNetwork' -notepropertyvalue $networkDetails.network
                            $az2RackNetworkObject | Add-Member -notepropertyname 'vsanStorageClusterNetmask' -notepropertyvalue $networkDetails.netmask
                        }
                    }

                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)principal_storage_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)principal_storage_mtu"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)principal_storage_pool_start_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vsanPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)principal_storage_pool_end_ip"].Value
                    If ($workbookLayout -eq "9.0")
                    {
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)principal_storage_gateway_ip"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)principal_storage_cidr"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)principal_storage_network"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)principal_storage_mask"].Value
                    }
                    else
                    {
                        $networkDetails = Get-NetworkDetailsFromGateway -gatewayCidr $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)principal_storage_gateway_cidr"].Value
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $networkDetails.gw
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $networkDetails.cidr
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $networkDetails.network
                        $az2RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $networkDetails.netmask
                    }
                    
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)secondary_storage_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)secondary_storage_mtu"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)secondary_storage_pool_start_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)secondary_storage_pool_end_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)secondary_storage_gateway_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)secondary_storage_cidr"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)secondary_storage_network"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)secondary_storage_mask"].Value
    
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_vlan"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_mtu"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_pool_start_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_pool_end_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_gateway_ip"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_cidr"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_network"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_mask"].Value             
            
                    $az2RackNetworkObject | Add-Member -notepropertyname 'vcfNetworkPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)pool_name"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'networkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_network_profile_name"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'uplinkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_uplink_profile_name"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostIpAddressPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_network_pool_name"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayAddressing' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_host_overlay_addressing_chosen"].Value
                    $az2RackNetworkObject | Add-Member -notepropertyname 'reuseExistingVcfNetworkPool' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)reuse_vcf_networkpool_chosen"].Value
                    $az2RackNetworkObject | Add-Member -NotePropertyName 'reuseExistingStaticIpPool' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az2_$($rackVariableModifier)host_overlay_new_pool_chosen"].Value
    
                    $az2RackObject = New-Object -TypeName psobject           
                    $az2RackObject | Add-Member -notepropertyname 'hosts' -notepropertyvalue $az2RackHostsObject
                    $az2RackObject | Add-Member -notepropertyname 'network' -notepropertyvalue $az2RackNetworkObject
                    $az2Object = New-Object -TypeName psobject
                    $az2Object | Add-Member -notepropertyname $rack -notepropertyvalue $az2RackObject    
                }
            }
        }

        $ssoObject = New-Object -TypeName psobject
        $ssoObject | Add-Member -notepropertyname 'domain' -notepropertyvalue $pnpWorkbook.Workbook.names["wld_sso_domain_name"].Value 
        $ssoObject | Add-Member -notepropertyname 'adminPassword' -notepropertyvalue $pnpWorkbook.Workbook.names["wld_administrator_vsphere_local_password"].Value 

        $deploymentProfileObject = New-WorkbookDeploymentProfile -pnpWorkbook $pnpWorkbook -vcfVersion $vcfVersion -type workload

        If ($pnpWorkbook.Workbook.Names["wld_bgp_chosen"].value -eq "Centralized Connectivity")
        {
            $edgeNode1Object = New-Object -TypeName psobject
            $edgeNode1Object | Add-Member -NotePropertyName 'hostGroupName' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_ec01_en01_host_group_affinity_rule_name"].value
            $edgeNode1Object | Add-Member -NotePropertyName 'clusterName' -NotePropertyValue $vsphereClusterArray[0].clusterName
            $edgeNode1Object | Add-Member -NotePropertyName 'datastoreName' -NotePropertyValue $vsphereClusterArray[0].vsanDatastore
            $edgeNode1Object | Add-Member -NotePropertyName 'vmManagementPortgroupName' -NotePropertyValue $vsphereClusterArray[0].portGroupNames.az1.mgmtVm
            $edgeNode1Object | Add-Member -NotePropertyName 'name' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en1_fqdn"].value).split(".",2)[0]
            $edgeNode1Object | Add-Member -NotePropertyName 'hostname' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_en1_fqdn"].value
            $edgeNode1Object | Add-Member -NotePropertyName 'mgmtAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en1_mgmt_cidr"].value).split("/",2)[0]
            $edgeNode1Object | Add-Member -NotePropertyName 'mgmtGateway' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_mgmt_vm_gateway_ip"].value
            $edgeNode1Object | Add-Member -NotePropertyName 'mgmtPrefixLength' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en1_mgmt_cidr"].value).split("/",2)[1]
            If ($pnpWorkbook.Workbook.Names["wld_az1_en1_edge_overlay_network_ip_allocation_chosen"].value -eq "Static IP List")
            {
                $edgeNode1Object | Add-Member -NotePropertyName 'overlayIpAddress1' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_en1_edge_overlay_interface_ip_1_ip"].value
                $edgeNode1Object | Add-Member -NotePropertyName 'overlayIpAddress2' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_en1_edge_overlay_interface_ip_2_ip"].value    
            }
            $edgeNode1Object | Add-Member -NotePropertyName 'overlayGateway' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_edge_overlay_gateway_ip"].value
            $edgeNode1Object | Add-Member -NotePropertyName 'overlayMask' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_edge_overlay_mask"].value
            $edgeNode1Object | Add-Member -NotePropertyName 'formfactor' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_ec_formfactor_chosen"].value
            $edgeNode1Object | Add-Member -NotePropertyName 'uplink01IpAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en1_uplink01_interface_cidr"].value).split("/",2)[0]
            $edgeNode1Object | Add-Member -NotePropertyName 'uplink02IpAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en1_uplink02_interface_cidr"].value).split("/",2)[0]

            $edgeNode2Object = New-Object -TypeName psobject
            $edgeNode2Object | Add-Member -NotePropertyName 'hostGroupName' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_ec01_en02_host_group_affinity_rule_name"].value
            $edgeNode2Object | Add-Member -NotePropertyName 'clusterName' -NotePropertyValue $vsphereClusterArray[0].clusterName
            $edgeNode2Object | Add-Member -NotePropertyName 'datastoreName' -NotePropertyValue $vsphereClusterArray[0].vsanDatastore
            $edgeNode2Object | Add-Member -NotePropertyName 'vmManagementPortgroupName' -NotePropertyValue $vsphereClusterArray[0].portGroupNames.az1.mgmtVm
            $edgeNode2Object | Add-Member -NotePropertyName 'name' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en2_fqdn"].value).split(".",2)[0]
            $edgeNode2Object | Add-Member -NotePropertyName 'hostname' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_en2_fqdn"].value
            $edgeNode2Object | Add-Member -NotePropertyName 'mgmtAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en2_mgmt_cidr"].value).split("/",2)[0]
            $edgeNode2Object | Add-Member -NotePropertyName 'mgmtGateway' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_mgmt_vm_gateway_ip"].value
            $edgeNode2Object | Add-Member -NotePropertyName 'mgmtPrefixLength' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en2_mgmt_cidr"].value).split("/",2)[1]
            If ($pnpWorkbook.Workbook.Names["wld_az1_en1_edge_overlay_network_ip_allocation_chosen"].value -eq "Static IP List")
            {
                $edgeNode2Object | Add-Member -NotePropertyName 'overlayIpAddress1' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_en2_edge_overlay_interface_ip_1_ip"].value
                $edgeNode2Object | Add-Member -NotePropertyName 'overlayIpAddress2' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_en2_edge_overlay_interface_ip_2_ip"].value    
            }
            $edgeNode2Object | Add-Member -NotePropertyName 'overlayGateway' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_edge_overlay_gateway_ip"].value
            $edgeNode2Object | Add-Member -NotePropertyName 'overlayMask' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_edge_overlay_mask"].value
            $edgeNode2Object | Add-Member -NotePropertyName 'formfactor' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_ec_formfactor_chosen"].value
            $edgeNode2Object | Add-Member -NotePropertyName 'uplink01IpAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en2_uplink01_interface_cidr"].value).split("/",2)[0]
            $edgeNode2Object | Add-Member -NotePropertyName 'uplink02IpAddress' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en2_uplink02_interface_cidr"].value).split("/",2)[0]


            $nodesObject= New-Object -TypeName psobject
            $nodesObject | Add-Member -NotePropertyName 'node1' -NotePropertyValue $edgeNode1Object
            $nodesObject | Add-Member -NotePropertyName 'node2' -NotePropertyValue $edgeNode2Object

            $bgpPeer1Object = New-Object -TypeName psobject
            $bgpPeer1Object | Add-Member -NotePropertyName 'asn' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_tor1_peer_asn"].value
            $bgpPeer1Object | Add-Member -NotePropertyName 'id' -NotePropertyValue "-1"
            $bgpPeer1Object | Add-Member -NotePropertyName 'address' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_tor1_peer_ip"].value
            $bgpPeer1Object | Add-Member -NotePropertyName 'password' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_tor1_peer_bgp_password"].value

            $bgpPeer2Object = New-Object -TypeName psobject
            $bgpPeer2Object | Add-Member -NotePropertyName 'asn' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_tor2_peer_asn"].value
            $bgpPeer2Object | Add-Member -NotePropertyName 'id' -NotePropertyValue "-2"
            $bgpPeer2Object | Add-Member -NotePropertyName 'address' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_tor2_peer_ip"].value
            $bgpPeer2Object | Add-Member -NotePropertyName 'password' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_tor2_peer_bgp_password"].value

            $bgpObject = New-Object -TypeName psobject
            $bgpObject | Add-Member -NotePropertyName 'peer1' -NotePropertyValue $bgpPeer1Object
            $bgpObject | Add-Member -NotePropertyName 'peer2' -NotePropertyValue $bgpPeer2Object

            $edgeClusterObject = New-Object -TypeName psobject
            $edgeClusterObject | Add-Member -NotePropertyName 'name' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_ec_name"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'hostGroupAffinity' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_ec01_host_group_affinity_rule_chosen"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'hostSwitchProfileId' -NotePropertyValue "ce821684-e8b4-11e8-a5a1-5b81d6551107"
            $edgeClusterObject | Add-Member -NotePropertyName 'vlanTransportZoneId' -NotePropertyValue "1027ca04-24a8-11ef-9e70-06252099f24a"
            $edgeClusterObject | Add-Member -NotePropertyName 'edgeTrunk01PortgroupName' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_az1_uplink01_pg"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'edgeTrunk02PortgroupName' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_cl01_az1_uplink02_pg"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'placementType' -NotePropertyValue "PolicyVsphereDeploymentConfig"
            $edgeClusterObject | Add-Member -NotePropertyName 'edgeNodeTunnelEndpointVlan' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_edge_overlay_vlan"].value
            $edgeClusterObject | Add-Member -notepropertyname 'edgeNodeTunnelEndpointGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_edge_overlay_gateway_ip"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'edgeNodeTunnelEndpointNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_edge_overlay_network"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'edgeNodeTunnelEndpointCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_edge_overlay_cidr"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'edgeNodeTunnelEndpointNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_edge_overlay_mask"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'edgeNodeTunnelEndpointMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_ec_mtu"].Value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink01VlanId' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_uplink01_vlan"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink01Mtu' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_uplink01_mtu"].value
            $edgeClusterObject | Add-Member -notepropertyname 'uplink01Gw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_uplink01_gateway_ip"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'uplink01Netmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_uplink01_mask"].Value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink01PrefixLength' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en1_uplink01_interface_cidr"].value).split("/",2)[1]            
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink02VlanId' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_uplink02_vlan"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink02Mtu' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_uplink02_mtu"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'uplink02PrefixLength' -NotePropertyValue ($pnpWorkbook.Workbook.Names["wld_az1_en1_uplink02_interface_cidr"].value).split("/",2)[1]
            $edgeClusterObject | Add-Member -notepropertyname 'uplink02Gw' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_uplink02_gateway_ip"].Value
            $edgeClusterObject | Add-Member -notepropertyname 'uplink02Netmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_az1_uplink02_mask"].Value
            $edgeClusterObject | Add-Member -NotePropertyName 'localServicesID' -NotePropertyValue "ac4b6e79-e7ce-4458-9bdb-40d8c964b1d8"
            $edgeClusterObject | Add-Member -NotePropertyName 't0DisplayName' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_tier0_name"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'localAsnNumber' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_en_asn"].value
            $edgeClusterObject | Add-Member -NotePropertyName 'transitSubnet' -NotePropertyValue "100.64.0.0/21"
            $edgeClusterObject | Add-Member -NotePropertyName 'bgp' -NotePropertyValue $bgpObject
            $edgeClusterObject | Add-Member -NotePropertyName 'nodes' -NotePropertyValue $nodesObject
            $edgeClusterObject | Add-Member -NotePropertyName 'haMode' -NotePropertyValue (($pnpWorkbook.Workbook.Names["wld_tier0_ha_chosen"].value).ToUpper()).replace(" ","_")
            If ($workbookLayout -eq "9.0")
            {
                $edgeClusterObject | Add-Member -NotePropertyName 'externalIpBlocks' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_vpc_ext_ip_blocks"].value
                $edgeClusterObject | Add-Member -NotePropertyName 'privateTgwIpBlocks' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_vpc_transit_gateway_ip_blocks"].value  
            }
            else
            {
                $edgeClusterObject | Add-Member -NotePropertyName 'externalIpBlocks' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_vpc_ext_ip_blocks_cidr"].value
                $edgeClusterObject | Add-Member -NotePropertyName 'privateTgwIpBlocks' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_vpc_transit_gateway_ip_blocks_cidr"].value
            }            
            If ($pnpWorkbook.Workbook.Names["wld_az1_en1_edge_overlay_network_ip_allocation_chosen"].value -eq "Static IP List")
            {
                $edgeClusterObject | Add-Member -NotePropertyName 'tepMode' -NotePropertyValue 'StaticIpv4List'
            }
            elseif ($pnpWorkbook.Workbook.Names["wld_az1_en1_edge_overlay_network_ip_allocation_chosen"].value -eq "IP Pool")
            {
                $edgeClusterObject | Add-Member -NotePropertyName 'tepMode' -NotePropertyValue 'StaticIpv4Pool'
                $edgeClusterObject | Add-Member -NotePropertyName 'ipPoolName' -NotePropertyValue $pnpWorkbook.Workbook.Names["wld_az1_edge_overlay_network_pool_name"].value                
            }
            elseif ($pnpWorkbook.Workbook.Names["wld_az1_en1_edge_overlay_network_ip_allocation_chosen"].value -eq "DHCP")
            {
                $edgeClusterObject | Add-Member -NotePropertyName 'tepMode' -NotePropertyValue 'Dhcpv4'
            }
        }

        $workloadInstanceObject = New-Object -TypeName psobject
        $workloadInstanceObject | Add-Member -notepropertyname 'instance' -notepropertyvalue $instance
        $workloadInstanceObject | Add-Member -notepropertyname 'version' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_version_chosen"].Value
        $workloadInstanceObject | Add-Member -notepropertyname 'deploymentProfile' -notepropertyvalue $deploymentProfileObject
        $workloadInstanceObject | Add-Member -notepropertyname 'granularOperation' -notepropertyvalue $pnpWorkbook.Workbook.Names["vcf_granular_option_chosen"].Value
        $workloadInstanceObject | Add-Member -notepropertyname 'domainType' -notepropertyvalue "Workload"
        $workloadInstanceObject | Add-Member -notepropertyname 'domainName' -notepropertyvalue $domainName
        $workloadInstanceObject | Add-Member -notepropertyname 'rackInformation' -notepropertyvalue $rackInformation
        $workloadInstanceObject | Add-Member -notepropertyname 'az1' -notepropertyvalue $az1Object
        If ($az2Object)
        {
            $workloadInstanceObject | Add-Member -notepropertyname 'az2' -notepropertyvalue $az2Object
        }
        $workloadInstanceObject | Add-Member -notepropertyname 'hostCredentials' -notepropertyvalue $hostCredentialsObject
        $workloadInstanceObject | Add-Member -notepropertyname 'vcenterServer' -notepropertyvalue $vcenterServerObject
        $workloadInstanceObject | Add-Member -notepropertyname 'sso' -notepropertyvalue $ssoObject
        $workloadInstanceObject | Add-Member -notepropertyname 'vsphereClusters' -notepropertyvalue $vsphereClusterArray
        $workloadInstanceObject | Add-Member -notepropertyname 'nsxtManager' -notepropertyvalue $nsxtManagerObject

        If ($workbookLayout -ne "9.0")
        {
            $vnaObject = New-Object -TypeName psobject
            $vnaObject | Add-Member -notepropertyname 'nodeAFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_vnaa_fqdn"].Value
            $vnaObject | Add-Member -notepropertyname 'nodeBFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_vnab_fqdn"].Value
            $workloadInstanceObject | Add-Member -notepropertyname 'nsxVpcType'                   -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_nsx_vpc_type_chosen"].Value
            $workloadInstanceObject | Add-Member -notepropertyname 'centralizedConnectivityChosen' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_centralized_connectivity_chosen"].Value
            $workloadInstanceObject | Add-Member -notepropertyname 'iaasChosen'                   -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_iaas_chosen"].Value
            $vpcExtIpBlockGatewayCidr = $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_ext_ip_block_gateway_cidr"].Value
            $vpcExtIpBlockCidr = $null
            If ($vpcExtIpBlockGatewayCidr -notin $null, "", "Value Missing", "Not Required")
            {
                $vpcExtIpBlockCidr = (Get-NetworkDetailsFromGateway -gatewayCidr $vpcExtIpBlockGatewayCidr).cidr
            }
            $workloadInstanceObject | Add-Member -notepropertyname 'vpcExtIpBlockCidr'            -notepropertyvalue $vpcExtIpBlockCidr
            $workloadInstanceObject | Add-Member -notepropertyname 'vpcExtIpBlockGatewayCidr'     -notepropertyvalue $vpcExtIpBlockGatewayCidr
            $workloadInstanceObject | Add-Member -notepropertyname 'vpcExtIpBlockVlanID'          -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_cl01_supervisor_ext_ip_block_vlan"].Value
            $workloadInstanceObject | Add-Member -notepropertyname 'vna'                          -notepropertyvalue $vnaObject
        }

        If ($pnpWorkbook.Workbook.Names["wld_bgp_chosen"].value -eq "Centralized Connectivity")
        {
            $workloadInstanceObject | Add-Member -notepropertyname 'edgeCluster' -notepropertyvalue $edgeClusterObject
        }

        $missingVnaValues = @($null, "", "Value Missing", "Not Required")
        $vnaClusterName = $null
        $vnaNodeACidr = $null
        $vnaNodeBCidr = $null
        $vnaNodeAIpAddress = $null
        $vnaNodeBIpAddress = $null
        If ($workbookLayout -eq "9.0")
        {
            $vnaNodeAFqdn = $pnpWorkbook.Workbook.Names["wld_vnaa_fqdn"].Value
            $vnaNodeBFqdn = $pnpWorkbook.Workbook.Names["wld_vnab_fqdn"].Value
            $vnaNodeAIpAddress = $pnpWorkbook.Workbook.Names["wld_vnaa_ip"].Value
            $vnaNodeBIpAddress = $pnpWorkbook.Workbook.Names["wld_vnab_ip"].Value
            $vnaExternalIpBlocks = $null

            $vnaManagementPrefixLength = 0
            If ([int]::TryParse(($az1Object.rack1.network.mgmtVmCidr -split "/", 2)[1], [ref]$vnaManagementPrefixLength) -and
                $vnaManagementPrefixLength -ge 0 -and $vnaManagementPrefixLength -le 32)
            {
                If ($vnaNodeAIpAddress -notin $missingVnaValues)
                {
                    $vnaNodeACidr = "$vnaNodeAIpAddress/$vnaManagementPrefixLength"
                }
                If ($vnaNodeBIpAddress -notin $missingVnaValues)
                {
                    $vnaNodeBCidr = "$vnaNodeBIpAddress/$vnaManagementPrefixLength"
                }
            }
        }
        else
        {
            $vnaClusterName = $pnpWorkbook.Workbook.Names["wld_vpc_vna_cluster_name"].Value
            $vnaExternalIpBlocks = $pnpWorkbook.Workbook.Names["wld_vpc_ext_ip_blocks_cidr"].Value
            $vnaNodeAFqdn = $pnpWorkbook.Workbook.Names["wld_day2_vnaa_fqdn"].Value
            $vnaNodeBFqdn = $pnpWorkbook.Workbook.Names["wld_day2_vnab_fqdn"].Value
            $vnaNodeACidr = $pnpWorkbook.Workbook.Names["input_wld_vnaa_cidr"].Value
            $vnaNodeBCidr = $pnpWorkbook.Workbook.Names["input_wld_vnab_cidr"].Value
            If ($vnaNodeACidr -notin $missingVnaValues)
            {
                $vnaNodeAIpAddress = ($vnaNodeACidr -split "/", 2)[0]
            }
            If ($vnaNodeBCidr -notin $missingVnaValues)
            {
                $vnaNodeBIpAddress = ($vnaNodeBCidr -split "/", 2)[0]
            }
        }
        If ($vnaClusterName -in $missingVnaValues -and $vnaNodeAFqdn -notin $missingVnaValues)
        {
            $vnaClusterName = ($vnaNodeAFqdn -split "\.", 2)[0]
        }

        If ($workbookLayout -ne "9.0" -and $vnaExternalIpBlocks -in $missingVnaValues)
        {
            $vnaExternalIpBlocks = $az1Object.rack1.network.dtgwCidr
        }

        $vnaClusterObject = New-Object -TypeName psobject
        $vnaClusterObject | Add-Member -NotePropertyName 'name' -NotePropertyValue ($vnaClusterName | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'formFactor' -NotePropertyValue "MEDIUM"
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeAFqdn' -NotePropertyValue ($vnaNodeAFqdn | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeBFqdn' -NotePropertyValue ($vnaNodeBFqdn | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeAIpAddress' -NotePropertyValue ($vnaNodeAIpAddress | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeBIpAddress' -NotePropertyValue ($vnaNodeBIpAddress | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeACidr' -NotePropertyValue ($vnaNodeACidr | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'nodeBCidr' -NotePropertyValue ($vnaNodeBCidr | Where-Object { $_ -notin $missingVnaValues })
        $vnaClusterObject | Add-Member -NotePropertyName 'externalIpBlocks' -NotePropertyValue ($vnaExternalIpBlocks | Where-Object { $_ -notin $missingVnaValues })
        $workloadInstanceObject | Add-Member -NotePropertyName 'vnaCluster' -NotePropertyValue $vnaClusterObject

        If ($az2Object)
        {
            $stretchClusterObject = New-Object -type pscustomobject
            $stretchClusterObject | Add-Member -notepropertyname 'required' -notepropertyvalue $true
            $stretchClusterObject | Add-Member -notepropertyname 'witnessFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_witness_fqdn"].Value
            $stretchClusterObject | Add-Member -notepropertyname 'witnessVsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_witnessaz_mgmt_cidr"].Value
            $stretchClusterObject | Add-Member -notepropertyname 'witnessVsanIp' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_witness_ip"].Value
            $workloadInstanceObject | Add-Member -notepropertyname 'stretchCluster' -notepropertyvalue $stretchClusterObject
        }

        $networkPoolCreationRequired = $false
        
        Foreach ($rack in $rackIDArray)
        {
            Foreach ($az in "az1","az2")
            {
                If ($workloadInstanceObject.$($az).$($rack).network.reuseExistingVcfNetworkPool -in "Exclude","Create a new VCF Network Pool")
                {
                    $networkPoolCreationRequired = $true
                }        
            }            
        }
        $workloadInstanceObject | Add-Member -notepropertyname 'networkPoolCreationRequired' -notepropertyvalue $networkPoolCreationRequired

        # AVI Load Balancer
        If ($pnpWorkbook.Workbook.Names["wld_avi_loadbalancer_chosen"].Value -eq "Include")
        {
            $aviLbObject = New-Object -TypeName psobject
            $aviLbObject | Add-Member -notepropertyname 'formFactor' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_avilb_cluster_formfactor_chosen"].Value
            $aviLbObject | Add-Member -notepropertyname 'haMode' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_avilb_ha_chosen"].Value
            $aviLbObject | Add-Member -notepropertyname 'version' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_avilb_cluster_version"].Value
            $aviLbObject | Add-Member -notepropertyname 'rootPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_avilb_root_password"].Value
            $aviLbObject | Add-Member -notepropertyname 'mgraIp' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_avilb_mgra_ip"].Value
            $aviLbObject | Add-Member -notepropertyname 'mgrbIp' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_avilb_mgrb_ip"].Value
            $aviLbObject | Add-Member -notepropertyname 'mgrcIp' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_avilb_mgrc_ip"].Value
            $aviLbObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_avilb_fqdn"].Value
            $aviLbObject | Add-Member -notepropertyname 'clusterName' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_avilb_cluster_name"].Value
            $aviLbObject | Add-Member -notepropertyname 'vcfopsAdminPassword' -notepropertyvalue $pnpWorkbook.Workbook.Names["wld_avilb_vcfops_password"].Value
            $workloadInstanceObject | Add-Member -notepropertyname 'aviLb' -notepropertyvalue $aviLbObject
        }

        Return $workloadInstanceObject
    }
    Catch {
        LogMessage -type ERROR -message "Workload object failed to generate for $($workloadInstanceObject.instance). Please consult the error message and remediate"
        LogMessage -type ERROR -message "At $($_.InvocationInfo.ScriptName):$($_.InvocationInfo.ScriptLineNumber)"
        LogMessage -type ERROR -message "$($_.InvocationInfo.Line.Trim())"
        LogMessage -type ERROR -message "$($_.Exception.Message)"
        Throw $_
    }
}

Function New-ClusterObject
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$pnpWorkbook
    )
    Try 
    {
        LogMessage -type INFO -message "Extracting data specific to Cluster Creation"
        If ($pnpWorkbook.Workbook.Names["cluster_chosen"].Value -eq "Deploy a Multi-Rack Layer 3 Cluster")
        {
            #$clusterType = "M"
            $totalRackCount = ([INT]($pnpWorkbook.Workbook.Names["cluster_multi_rack_count_chosen"].Value) + 1)
            $computeHostsPerRack = $pnpWorkbook.Workbook.Names["cluster_compute_hosts_per_rack_chosen"].Value
            $multiRackChosen = "Y"
        }
        else
        {
            $multiRackChosen = "N"
            $totalRackCount = 1
        }

        $rackInformation = New-Object -TypeName psobject
        $rackInformation | Add-Member -notepropertyname 'multiRackChosen' -notepropertyvalue $multiRackChosen
        $rackInformation | Add-Member -notepropertyname 'totalRackCount' -notepropertyvalue $totalRackCount
        $rackInformation | Add-Member -notepropertyname 'computeHostsPerRack' -notepropertyvalue $computeHostsPerRack   
        
        $vdsArray = @()
        $vdsArray += [PSCustomObject]@{
            'vdsName' = $pnpWorkbook.Workbook.Names["cluster_vds01_name"].Value
            'pNics' = $pnpWorkbook.Workbook.Names["cluster_vds01_pnics"].Value
            'mtu' = $pnpWorkbook.Workbook.Names["cluster_vds01_mtu"].Value -as [STRING]
            'type' = $pnpWorkbook.Workbook.Names["cluster_vds01_link_type_chosen"].Value
        }
        If ($vdsArray[0].type -eq "VDS LAG")
        {
            $vdsArray[0] | Add-Member -notePropertyName 'lagName' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds01_lag_name"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'lagMode' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds01_lacp_mode_chosen"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'lagLoadBalancing' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds01_lag_lbt_chosen"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'lagTimeout' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds01_lacp_timeout_chosen"].Value
            $vdsArray[0] | Add-Member -notePropertyName 'uplinkCount' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds01_uplink_count"].Value            
        }
        $vdsArray += [PSCustomObject]@{
            'vdsName' = $pnpWorkbook.Workbook.Names["cluster_vds02_name"].Value
            'pNics' = $pnpWorkbook.Workbook.Names["cluster_vds02_pnics"].Value
            'mtu' = $pnpWorkbook.Workbook.Names["cluster_vds02_mtu"].Value -as [STRING]
            'type' = $pnpWorkbook.Workbook.Names["cluster_vds02_link_type_chosen"].Value
        }
        If ($vdsArray[1].type -eq "VDS LAG")
        {
            $vdsArray[1] | Add-Member -notePropertyName 'lagName' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds02_lag_name"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'lagMode' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds02_lacp_mode_chosen"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'lagLoadBalancing' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds02_lag_lbt_chosen"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'lagTimeout' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds02_lacp_timeout_chosen"].Value
            $vdsArray[1] | Add-Member -notePropertyName 'uplinkCount' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds02_uplink_count"].Value
        }
        $vdsArray += [PSCustomObject]@{
            'vdsName' = $pnpWorkbook.Workbook.Names["cluster_vds03_name"].Value
            'pNics' = $pnpWorkbook.Workbook.Names["cluster_vds03_pnics"].Value
            'mtu' = $pnpWorkbook.Workbook.Names["cluster_vds03_mtu"].Value -as [STRING]
            'type' = $pnpWorkbook.Workbook.Names["cluster_vds03_link_type_chosen"].Value
        }
        If ($vdsArray[2].type -eq "VDS LAG")
        {
            $vdsArray[2] | Add-Member -notePropertyName 'lagName' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds03_lag_name"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'lagMode' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds03_lacp_mode_chosen"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'lagLoadBalancing' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds03_lag_lbt_chosen"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'lagTimeout' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds03_lacp_timeout_chosen"].Value
            $vdsArray[2] | Add-Member -notePropertyName 'uplinkCount' -notePropertyValue $pnpWorkbook.Workbook.Names["cluster_vds03_uplink_count"].Value
        }

        $az1PortGroups = New-Object -TypeName psobject
        $az1PortGroups | Add-Member -notepropertyname 'mgmtVm' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az1_mgmt_vm_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'mgmt' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az1_mgmt_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'vmotion' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az1_vmotion_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'vsan' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az1_principal_storage_pg"].Value
        $az1PortGroups | Add-Member -notepropertyname 'vsanClient' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_cl01_az1_vsan_storage_client_pg"].Value

        $portGroupNames = New-Object -TypeName psobject
        $portGroupNames | Add-Member -notepropertyname 'az1' -notepropertyvalue $az1PortGroups

        #Define AZs for the domain
        $az1Object = New-Object -TypeName psobject

        $rackIDArray = @()
        Foreach ($_ in (1..$totalRackCount)) {$rackIDArray += "rack$($_)"}
        Foreach ($rack in $rackIDArray)
        { 
            If ($rack -eq "rack1")
            {
                $rackVariableModifier = ""
                $pnpVariableNameModifier = "cluster"
            }
            else
            {
                $rackVariableModifier = "$($rack)_"
                $pnpVariableNameModifier = "wld"
            }
            $az1RackHostMgmtIps = @(($pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_mgmt_ips"].Value) | Where-Object {$_ -notin "Value Missing","Not Required"})
            $az1RackHostFqdns = @(($pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_fqdns"].Value) | Where-Object {$_ -notin "Value Missing","Not Required" -and $_ -ne ""})
            
            $az1RackHostsObject = @()
            Foreach ($az1RackFqdn in $az1RackHostFqdns)
            {
                $az1RackHostObject = [pscustomobject]@{
                    'mgmtIp'   = $az1RackHostMgmtIps[$az1RackHostFqdns.indexof($az1RackFqdn)]
                    'fqdn'     = $az1RackHostFqdns[$az1RackHostFqdns.indexof($az1RackFqdn)]
                }
                $az1RackHostsObject += $az1RackHostObject
            }
            
            $az1RackNetworkObject = New-Object -TypeName psobject

            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_gateway_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_cidr"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_network"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_mask"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_mtu"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_pool_start_ip"].Value        
            $az1RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)vmotion_pool_end_ip"].Value

            If ($pnpWorkbook.Workbook.Names["cluster_secondary_storage_chosen"].Value -eq "vSAN Storage Client Network")
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)storage_cluster_vlan"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)storage_cluster_gateway_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)storage_cluster_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)storage_cluster_network"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)storage_cluster_mask"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)storage_cluster_mtu"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)storage_cluster_pool_start_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)storage_cluster_pool_end_ip"].Value
            }
            else 
            {
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)principal_storage_vlan"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)principal_storage_gateway_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)principal_storage_cidr"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)principal_storage_network"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)principal_storage_mask"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)principal_storage_mtu"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)principal_storage_pool_start_ip"].Value
                $az1RackNetworkObject | Add-Member -notepropertyname 'vsanPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)principal_storage_pool_end_ip"].Value
            }      
            
            $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_gateway_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_cidr"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_network"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_mask"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_mtu"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_pool_start_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)secondary_storage_pool_end_ip"].Value

            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_vlan"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_gateway_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_cidr"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_pool_start_ip"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_pool_end_ip"].Value
            
            $az1RackNetworkObject | Add-Member -notepropertyname 'hostIpAddressPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_network_pool_name"].Value 
            $az1RackNetworkObject | Add-Member -notepropertyname 'uplinkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_uplink_profile_name"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'vcfNetworkPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)pool_name"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'networkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_network_profile_name"].Value

            $az1RackNetworkObject | Add-Member -notepropertyname 'hostOverlayAddressing' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_host_overlay_addressing_chosen"].Value
            $az1RackNetworkObject | Add-Member -notepropertyname 'reuseExistingVcfNetworkPool' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)reuse_vcf_networkpool_chosen"].Value
            $az1RackNetworkObject | Add-Member -NotePropertyName 'reuseExistingStaticIpPool' -NotePropertyValue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az1_$($rackVariableModifier)host_overlay_new_pool_chosen"].Value
            $az1RackObject = New-Object -TypeName psobject
            $az1RackObject | Add-Member -notepropertyname 'hosts' -notepropertyvalue $az1RackHostsObject
            $az1RackObject | Add-Member -notepropertyname 'network' -notepropertyvalue $az1RackNetworkObject
            $az1Object | Add-Member -notepropertyname $rack -notepropertyvalue $az1RackObject
        }

        If ($pnpWorkbook.Workbook.Names["cluster_stretched_cluster_chosen"].value -eq "Include")
        {
            $az2Object = New-Object -TypeName psobject

            $az2RackHostMgmtIps = @(($pnpWorkbook.Workbook.Names["cluster_az2_host_mgmt_ips"].Value) | Where-Object {$_ -notin "Value Missing","Not Required"})
            $az2RackHostFqdns = @(($pnpWorkbook.Workbook.Names["cluster_az2_host_fqdns"].Value) | Where-Object {$_ -notin "Value Missing","Not Required" -and $_ -ne ""})
            
            $az2RackHostsObject = @()
            Foreach ($az2RackHost in $az2RackHostFqdns)
            {
                $az2RackHostObject = [pscustomobject]@{
                    'mgmtIp'   = $az2RackHostMgmtIps[$az2RackHostFqdns.indexof($az2RackHost)]
                    'fqdn'     = $az2RackHostFqdns[$az2RackHostFqdns.indexof($az2RackHost)]
                }
                $az2RackHostsObject += $az2RackHostObject
            }
            
            $az2RackNetworkObject = New-Object -TypeName psobject
            
            $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_vmotion_vlan"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_vmotion_gateway_ip"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_vmotion_cidr"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_vmotion_network"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_vmotion_mask"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_vmotion_mtu"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_vmotion_pool_start_ip"].Value        
            $az2RackNetworkObject | Add-Member -notepropertyname 'vmotionPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_vmotion_pool_end_ip"].Value
            
            If ($pnpWorkbook.Workbook.Names["cluster_secondary_storage_chosen"].Value -eq "vSAN Storage Client Network")
            {
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_storage_cluster_vlan"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_storage_cluster_gateway_ip"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_storage_cluster_cidr"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_storage_cluster_network"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_storage_cluster_mask"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_storage_cluster_mtu"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_storage_cluster_pool_start_ip"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_storage_cluster_pool_end_ip"].Value                    
            }
            else
            {
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_principal_storage_vlan"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_principal_storage_gateway_ip"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_principal_storage_cidr"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_principal_storage_network"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_principal_storage_mask"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_principal_storage_mtu"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_principal_storage_pool_start_ip"].Value
                $az2RackNetworkObject | Add-Member -notepropertyname 'vsanPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_principal_storage_pool_end_ip"].Value
            }

            $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_vlan"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_gateway_ip"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_cidr"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetwork' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_network"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageNetmask' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_mask"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStorageMtu' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_mtu"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_pool_start_ip"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'secondaryStoragePoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["$($pnpVariableNameModifier)_az2_$($rackVariableModifier)secondary_storage_pool_end_ip"].Value
            
            $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayVlanID' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_host_overlay_vlan"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayGw' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_host_overlay_gateway_ip"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_host_overlay_cidr"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolStartIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_host_overlay_pool_start_ip"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayPoolEndIP' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_host_overlay_pool_end_ip"].Value
            
            $az2RackNetworkObject | Add-Member -notepropertyname 'hostIpAddressPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_host_overlay_network_pool_name"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'uplinkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_$($rackVariableModifier)host_overlay_uplink_profile_name"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'vcfNetworkPoolName' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_pool_name"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'hostOverlayAddressing' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_host_overlay_addressing_chosen"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'networkProfileName' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_host_overlay_network_profile_name"].Value
            $az2RackNetworkObject | Add-Member -notepropertyname 'reuseExistingVcfNetworkPool' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_az2_reuse_vcf_networkpool_chosen"].Value
            $az2RackNetworkObject | Add-Member -NotePropertyName 'reuseExistingStaticIpPool' -NotePropertyValue $pnpWorkbook.Workbook.Names["cluster_az2_host_overlay_new_pool_chosen"].Value
            #$az2RackNetworkObject | Add-Member -notepropertyname 'reuseExistingVcfNetworkPool' -notepropertyvalue "Exclude"
            #$az2RackNetworkObject | Add-Member -NotePropertyName 'reuseExistingStaticIpPool' -NotePropertyValue "Create New Static IP Pool"
            
            $az2RackObject = New-Object -TypeName psobject
            $az2RackObject | Add-Member -notepropertyname 'hosts' -notepropertyvalue $az2RackHostsObject
            $az2RackObject | Add-Member -notepropertyname 'network' -notepropertyvalue $az2RackNetworkObject
            $az2Object | Add-Member -notepropertyname 'rack1' -notepropertyvalue $az2RackObject
        }

        $hostCredentialsObject = New-Object -TypeName psobject
        $hostCredentialsObject | Add-Member -notepropertyname 'esxiPassword' -notepropertyvalue $pnpWorkbook.Workbook.names["cluster_esx_root_password"].Value
        $hostCredentialsObject | Add-Member -notepropertyname 'esxiUsername' -notepropertyvalue $pnpWorkbook.Workbook.names["cluster_esx_root_username"].Value


        $vsphereClusterArray = @()
        $vsphereClusterArray += [PSCustomObject]@{
            'clusterName' = $pnpWorkbook.Workbook.Names["cluster_name"].Value
            'vlcmModel' = 'Images'
            'vsanDatastore' = $pnpWorkbook.Workbook.Names["cluster_vsan_datastore"].Value
            'vsanStorageClusterName' = $pnpWorkbook.Workbook.Names["cluster_storage_cluster_name"].Value            
            'vsanftt' =$pnpWorkbook.Workbook.Names["cluster_vsan_ftt_chosen"].Value
            'vsanDedup' =$pnpWorkbook.Workbook.Names["cluster_vsan_dedupe_compression_chosen"].Value
            'nfsDatastoreName' = $pnpWorkbook.Workbook.Names["cluster_nfs_datastore_name"].Value
            'nfsSharePath' = $pnpWorkbook.Workbook.Names["cluster_nfs_share_path"].Value
            'nfsServerAddress' = $pnpWorkbook.Workbook.Names["cluster_nfs_server_address"].Value
            'primaryAzVmGroup' = ($pnpWorkbook.Workbook.Names["cluster_name"].Value + "_primary-az-vmgroup")
            'vdsProfile' = $pnpWorkbook.Workbook.Names["cluster_vds_profile_chosen"].Value
            'nsxOperationDefaultMode' = $pnpWorkbook.Workbook.Names["cluster_default_nsx_operation_mode_chosen"].Value
            'nsxOperationSelectedMode' = $pnpWorkbook.Workbook.Names["cluster_nsx_operation_mode_chosen"].Value            
            'vds' = $vdsArray
            'portGroupNames' = $portGroupNames
            'storageModel' = $pnpWorkbook.Workbook.Names["cluster_principal_storage_chosen"].Value
            'imageName' = $pnpWorkbook.Workbook.Names["cluster_image_name"].Value
            'secondaryStorage' = $pnpWorkbook.Workbook.Names["cluster_secondary_storage_chosen"].Value
            'vsanType' = $pnpWorkbook.Workbook.Names["cluster_vsan_type"].Value
        }
          If ($workbookLayout -ne "9.0")
        {
            $vsphereClusterArray[0] | Add-Member -notepropertyname 'vsanDIT' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_vsan_dit_chosen"].Value
            $vsphereClusterArray[0] | Add-Member -notepropertyname 'vsanRekey' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_vsan_dit_rekey_result"].Value
        }

        $clusterObject = New-Object -type pscustomobject
        $clusterObject | Add-Member -NotePropertyName "domainName" -NotePropertyValue $pnpWorkbook.Workbook.Names["cluster_domain_name"].Value #fix
        $clusterObject | Add-Member -notepropertyname 'rackInformation' -notepropertyvalue $rackInformation
        $clusterObject | Add-Member -notepropertyname 'az1' -notepropertyvalue $az1Object
        If ($az2Object)
        {
            $clusterObject | Add-Member -notepropertyname 'az2' -notepropertyvalue $az2Object
        }
        $clusterObject | Add-Member -notepropertyname 'hostCredentials' -notepropertyvalue $hostCredentialsObject
        $clusterObject | Add-Member -notepropertyname 'tzName' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_host_overlay_transport_zone"].Value
        $clusterObject | Add-Member -notepropertyname 'vsphereClusters' -notepropertyvalue $vsphereClusterArray
        If ($pnpWorkbook.Workbook.Names["cluster_stretched_cluster_chosen"].value -eq "Include")
        {
            $stretchClusterObject = New-Object -type pscustomobject
            $stretchClusterObject | Add-Member -notepropertyname 'required' -notepropertyvalue $true
            $stretchClusterObject | Add-Member -notepropertyname 'witnessFqdn' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_witness_fqdn"].Value
            $stretchClusterObject | Add-Member -notepropertyname 'witnessVsanCidr' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_witnessaz_mgmt_cidr"].Value
            $stretchClusterObject | Add-Member -notepropertyname 'witnessVsanIp' -notepropertyvalue $pnpWorkbook.Workbook.Names["cluster_witness_ip"].Value
            $stretchClusterObject | Add-Member -NotePropertyName 'networkTopology' -NotePropertyValue $pnpWorkbook.Workbook.Names["cluster_vsan_compute_network_topology_chosen"].Value
            $stretchClusterObject | Add-Member -NotePropertyName 'faultDomainMapping' -NotePropertyValue $pnpWorkbook.Workbook.Names["cluster_vsan_compute_fault_domain_mapping_chosen"].Value
            $clusterObject | Add-Member -notepropertyname 'stretchCluster' -notepropertyvalue $stretchClusterObject
        }
        
        $networkPoolCreationRequired = $false
        Foreach ($rack in $rackIDArray)
        {
            Foreach ($az in "az1","az2")
            {
                If ($clusterObject.$($az).$($rack).network.reuseExistingVcfNetworkPool -in "Exclude","Create a new VCF Network Pool")
                {
                    $networkPoolCreationRequired = $true
                }        
            }            
        }
        $clusterObject | Add-Member -notepropertyname 'networkPoolCreationRequired' -notepropertyvalue $networkPoolCreationRequired
        
        If ($clusterObject.rackinformation.multiRackChosen -eq "N")
        {
            If ($clusterObject.vsphereClusters[0].vsanType -eq "vSAN HCI")
            {
                $determinedClusterConfig = "Single-Rack HCI"
            }
            elseif ($clusterObject.vsphereClusters[0].vsanType -eq "vSAN Storage")
            {
                $determinedClusterConfig = "Single-Rack vSAN Storage"
            }
            elseIf ($clusterObject.vsphereClusters[0].vsanType -eq "Compute Cluster")
            {
                If ($clusterObject.stretchCluster.required -eq $true)
                {
                    $determinedClusterConfig = "Stretched Compute Only"
                }
                else
                {
                    $determinedClusterConfig = "Single-Rack Compute Only"
                }                
            }
        }
        elseIf ($clusterObject.rackinformation.multiRackChosen -eq "Y")
        {
            If ($clusterObject.vsphereClusters[0].vsanType -eq "vSAN HCI")
            {
                $determinedClusterConfig = "Multi-Rack HCI"
            }
            elseif ($clusterObject.vsphereClusters[0].vsanType -eq "vSAN Storage")
            {
                $determinedClusterConfig = "Multi-Rack vSAN Storage"
            }
            elseIf ($clusterObject.vsphereClusters[0].vsanType -eq "Compute Cluster")
            {
                $determinedClusterConfig = "Multi-Rack Compute Only"
            }
        }
        $clusterObject | Add-Member -notepropertyname 'determinedClusterConfig' -notepropertyvalue $determinedClusterConfig
        
        Return $clusterObject
    }
    Catch 
    {
        LogMessage -type ERROR -message "Cluster object failed to generate. Please consult the error message and remediate"
        LogMessage -type ERROR -message "At $($_.InvocationInfo.ScriptName):$($_.InvocationInfo.ScriptLineNumber)"
        LogMessage -type ERROR -message "$($_.InvocationInfo.Line.Trim())"
        LogMessage -type ERROR -message "$($_.Exception.Message)"
        Throw $_
    } 
    
}
#EndRegion Generate Global Objects

#Region Domain JSON Files
Function New-ManagementDomainJsonFile
{

    Param (
        [Parameter (Mandatory = $true)] [Object]$instanceObject,
        [Parameter (Mandatory = $true)] [Object]$sharedInstanceObject,
        [Parameter (Mandatory = $false)] [string]$singleNSXTManager,
        [Parameter (Mandatory = $false)] [string]$skipAutomation,
        [Parameter (Mandatory = $false)] [string]$joinFleet,
        [Parameter (Mandatory = $false)] [Object[]]$hostsToProcess,
        [Parameter (Mandatory = $false)] [Switch]$noHostFingerprints,
        [Parameter (Mandatory = $false)] [String]$targetFilePath,
        [Parameter (Mandatory = $false)] [Switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [switch]$platformTools,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )

    Try {
        
        LogMessage -type INFO -message "Generating Management Domain JSON (V3)"
        
        #Region Parameter Resolution
        #Single NSX Manager
        If ($platformTools)
        {
            If (!$singleNSXTManager)
            {
                Do
                {
                    LogMessage -Type QUESTION -Message "Do you wish to use a single NSX-T Manager to conserve resources? (Y/N): " -skipnewline
                    $singleNSXTManager = Read-Host
                } Until ($singleNSXTManager -in "Y","N")
                $singleNSXTManager = $singleNSXTManager -replace "`t|`n|`r", ""  
            }
        }
        else
        {
            $singleNSXTManager = $instanceObject.deploymentProfile.singleNSXTManager
        }

        #Instance B Join Fleet or Not
        If ($instanceObject.instance -eq "InstanceA")
        {
            $joinFleet = "N"
        }
        else
        {
            If (!($joinFleet))
            {
                If ($platformTools)
                {
                    $joinFleet = $instanceObject.deploymentProfile.joinFleet
                }
                else
                {
                    Do
                    {
                        LogMessage -Type QUESTION -Message "Do you wish this additional instance to join the existing VCF Fleet? (Y/N): " -skipnewline
                        $joinFleet = Read-Host
                    } Until ($joinFleet -in "Y","N")
                    $joinFleet = $joinFleet -replace "`t|`n|`r", ""  
                }
            }
        }

        #Skip Automation
        If ($platformTools)
        {
            If (!($skipAutomation))
            {
                Do
                {
                    If ($instanceObject.instance -eq "InstanceA")
                    {
                        LogMessage -Type QUESTION -Message "Do you wish to skip the deployment of VCF Automation? (Y/N): " -skipnewline
                    }
                    else
                    {
                        LogMessage -Type QUESTION -Message "Do you wish to skip the connection of this instance to VCF Automation? (Y/N): " -skipnewline
                    }                    
                    $skipAutomation = Read-Host
                } Until ($skipAutomation -in "Y","N")
                $skipAutomation = $skipAutomation -replace "`t|`n|`r", "" 
            }
        }
        else
        {
            $skipAutomation = $instanceObject.deploymentProfile.skipAutomation
        }

        #Instance B joining the fleet with no VCF Automation FQDN provided
        If (($instanceObject.instance -eq "InstanceB") -and ($joinFleet -eq "Y") -and ($skipAutomation -eq "N") -and ($sharedInstanceObject.automation.vipFqdn -eq "Value Missing"))
        {
            Do
            {
                LogMessage -Type QUESTION -Message "No VCF Automation FQDN was provided. Was this intentional (i.e. you do not wish to connect this instance to VCF Automation)? (Y/N): " -skipnewline
                $vcfaIntenionallyBlank = Read-Host
            } Until ($vcfaIntenionallyBlank -in "Y","N")
            If ($vcfaIntenionallyBlank -eq "N")
            {
                LogMessage -Type ERROR -Message "No VCF Automation FQDN was provided. Please add the FQDN to your Planning & Preparation Workbook and retry"
                Break
            }
            $skipAutomation = "Y"
        }

        #Determine if component interaction is required
        If (!$userPromptBypass)
        {
            If (($joinFleet -eq "Y") -and ($instanceObject.instance -eq "InstanceB"))
            {
                LogMessage -Type QUESTION -Message "Do you wish to retrieve fingerprints for ESX hosts plus existing Operations and Automation components? (Y/N): " -skipnewline
            }
            else
            {
                LogMessage -Type QUESTION -Message "Do you wish to retrieve fingerprints for ESX hosts? (Y/N): " -skipnewline
            }
            Do
            {  
                $componentInterrogationResponse = Read-Host    
            } Until ($componentInterrogationResponse -in "Y","N")
            $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
        }

        #Operations Collector Size (9.0 only, defaults to small)
        $upgradeCollectorSize = $false
        If (!$userPromptBypass -and ($instanceObject.version -like "9.0*") -and ($instanceObject.deploymentProfile.fleetManagementTiming -ne "later") -and (($instanceObject.instance -eq "InstanceA") -or (($instanceObject.instance -eq "InstanceB") -and ($joinFleet -eq "Y"))))
        {
            Do
            {
                LogMessage -Type QUESTION -Message "Do you wish to upgrade the size of the VCF Operations collector from small to standard? (Y/N): " -skipnewline
                $upgradeCollectorResponse = (Read-Host) -replace "`t|`n|`r", ""
            } Until ($upgradeCollectorResponse -in "Y","N")
            $upgradeCollectorSize = ($upgradeCollectorResponse -eq "Y")
        }
        #EndRegion Parameter Resolution



        If (($joinFleet -eq "Y") -and ($instanceObject.instance -eq "InstanceB"))
        {
            #Get FingerPrints
            If ($componentInterrogationEnabled)
            {
                $ops01fingerprint = (echo "Q" | openssl.exe s_client -connect "$($sharedInstanceObject.operations.nodeAFqdn):443" -showcerts 2>$null | Filter-X509 | openssl.exe x509 -noout -fingerprint -sha256).split("sha256 Fingerprint=")[1]
                If ($instanceObject.version -like "9.0*")
                {
                    $fm01fingerprint = (echo "Q" | openssl.exe s_client -connect "$($sharedInstanceObject.fleetManager.fqdn):443" -showcerts 2>$null | Filter-X509 | openssl.exe x509 -noout -fingerprint -sha256).split("sha256 Fingerprint=")[1]
                }
                If ($skipAutomation -eq "N")
                {
                    $auto01fingerprint = (echo "Q" | openssl.exe s_client -connect "$($sharedInstanceObject.automation.vipFqdn):443" -showcerts 2>$null | Filter-X509 | openssl.exe x509 -noout -fingerprint -sha256).split("sha256 Fingerprint=")[1]
                }
            }
            else
            {
                $ops01fingerprint = "<-- ENTER OPS FINGERPRINT HERE -->"
                If ($instanceObject.version -like "9.0*")
                {
                    $fm01fingerprint = "<-- ENTER FLEET MANAGER FINGERPRINT HERE -->"
                }
                If ($skipAutomation -eq "N")
                {
                    $auto01fingerprint = "<-- ENTER AUTOMATION FINGERPRINT HERE -->"
                }
            }            

            #Report on Missing Fingerprints
            If ($instanceObject.version -like "9.0*")
            {
                If ($skipAutomation -eq "N")
                {
                    If ((!($fm01fingerprint)) -or (!($ops01fingerprint)) -or (!($auto01fingerprint)))
                    {
                        LogMessage -type ERROR -message "One or more of $($sharedInstanceObject.fleetManager.fqdn), $($sharedInstanceObject.operations.nodeAFqdn) or $($sharedInstanceObject.automation.vipFqdn) are not reachable. Unable to Join Fleet"
                        anykey
                        Break
                    }
                }
                else
                {
                    If ((!($fm01fingerprint)) -or (!($ops01fingerprint)))
                    {
                        LogMessage -type ERROR -message "One or more of $($sharedInstanceObject.fleetManager.fqdn) or $($sharedInstanceObject.operations.nodeAFqdn) are not reachable. Unable to Join Fleet"
                        anykey
                        Break
                    }   
                }
            }
            else
            {
                If ($skipAutomation -eq "N")
                {
                    If ((!($ops01fingerprint)) -or (!($auto01fingerprint)))
                    {
                        LogMessage -type ERROR -message "One or more of $($sharedInstanceObject.operations.nodeAFqdn) or $($sharedInstanceObject.automation.vipFqdn) are not reachable. Unable to Join Fleet"
                        anykey
                        Break
                    }
                }
                else
                {
                    If (!($ops01fingerprint))
                    {
                        LogMessage -type ERROR -message "$($sharedInstanceObject.operations.nodeAFqdn) is not reachable. Unable to Join Fleet"
                        anykey
                        Break
                    }
                }
            }
        }

        #dnsSpec
        If ($sharedInstanceObject.dns.dnsServer2 -eq "n/a") {
            [Array]$nameServers =  $sharedInstanceObject.dns.dnsServer1
        }
        else {
            [Array]$nameServers =  $sharedInstanceObject.dns.dnsServer1,  $sharedInstanceObject.dns.dnsServer2
        }
        $dnsObject = @()
        $dnsObject += [pscustomobject]@{
            'nameservers'         = $nameServers
            'subdomain'           = $sharedInstanceObject.dns.rootDnsDomain
        }

        #ntpServers
        If ($sharedInstanceObject.ntp.ntpServer2 -eq "n/a") {
            [Array]$ntpServers =  $sharedInstanceObject.ntp.ntpserver1
        }
        else {
            [Array]$ntpServers =  $sharedInstanceObject.ntp.ntpserver1,  $sharedInstanceObject.ntp.ntpServer2
        }

        #vcenterSpec
        $vcenterObject = [pscustomobject]@{
            'vcenterHostname'       = $instanceObject.vcenterServer.fqdn
            'vmSize'                = $instanceObject.vcenterServer.vcSize.tolower()
            'useExistingDeployment' = $instanceObject.vcenterServer.useExisting
            'ssoDomain'             = $sharedInstanceObject.sso.domain
        }
        If ($instanceObject.vcenterServer.vcSize -ieq 'default')
        {
            $vcenterObject | Add-Member -NotePropertyName 'storageSize' -NotePropertyValue ""
        }
        else
        {
            $vcenterObject | Add-Member -NotePropertyName 'storageSize' -NotePropertyValue $instanceObject.vcenterServer.vcStorage.tolower()
        }
        If ($instanceObject.autoGeneratedPasswords -ne "Selected")
        {
            $vcenterObject | Add-Member -NotePropertyName 'rootVcenterPassword' -NotePropertyValue $instanceObject.vcenterServer.rootPassword
            $vcenterObject | Add-Member -NotePropertyName 'adminUserSsoPassword' -NotePropertyValue $instanceObject.vcenterServer.adminPassword
        }

        #clusterSpec
        $clusterObject = [pscustomobject]@{
            'clusterName'    = $instanceObject.vsphereClusters[0].clusterName
            'datacenterName'    = $instanceObject.vcenterServer.datacenter
        }

        #vsanSpec
        If ($instanceObject.vsphereClusters[0].storageModel -eq "VSAN-ESA") {
            $ESAenabledtrueobject = @()
            $ESAenabledtrueobject  += [pscustomobject]@{
                    'enabled' = $true
                }
        }
        elseIf ($instanceObject.vsphereClusters[0].storageModel -eq "VSAN-OSA")
        {
            $ESAenabledtrueobject = @()
            $ESAenabledtrueobject  += [pscustomobject]@{
                    'enabled' = $false
            }
            $excelvsanDedup = $instanceObject.vsphereClusters[0].vsanDedup
            If ($excelvsanDedup -eq "No") {
                $vsanDedup = $false
            }
            elseIf ($excelvsanDedup -eq "Yes") {
                $vsanDedup = $true
            }
        }
        If ($instanceObject.vsphereClusters[0].vsanDIT -eq "Selected")
        {
            $DITAenabledobject = [pscustomobject]@{
                'enable' = $true
                'rekeyInterval' = $instanceObject.vsphereClusters[0].vsanRekey
            }
        }
        else
        {
            $DITAenabledobject = [pscustomobject]@{
                'enable' = $false
                'rekeyInterval' = $null
            }
        }
        $vsanObject = @()
        $vsanObject += [pscustomobject]@{
            'datastoreName' = $instanceObject.vsphereClusters[0].vsanDatastore
            'esaConfig' =  ($ESAenabledtrueobject | Select-Object -Skip 0)
        }
        If ($instanceObject.vsphereClusters[0].storageModel -eq "VSAN-OSA") {
            $vsanObject | Add-Member -NotePropertyName 'vsanDedup' -NotePropertyValue $vsanDedup
            $vsanObject | Add-Member -NotePropertyName 'failuresToTolerate' -NotePropertyValue $($instanceObject.vsphereClusters[0].vsanftt -as [INT])
        }
        If ($instanceObject.version -notlike "9.0*") {
            $ditobject = new-object -type pscustomobject
            $ditobject | Add-Member -NotePropertyName 'dataInTransitConfig' -NotePropertyValue $DITAenabledobject
            $vsanObject | Add-Member -NotePropertyName 'encryptionConfig' -NotePropertyValue $ditobject
        }
        $datastoreSpecObject = [pscustomobject]@{
            'vsanSpec' = ($vsanObject | Select-Object -Skip 0)
        }

        #nsxtSpec
        $nsxtManagerObject = @()
        $nsxtManagerObject += [pscustomobject]@{
            'hostname' = $instanceObject.nsxtManager.nodeAFqdn
        }
        If ($singleNSXTManager -eq "N")
        {
            $nsxtManagerObject += [pscustomobject]@{
                'hostname' = $instanceObject.nsxtManager.nodeBFqdn
            }
            $nsxtManagerObject += [pscustomobject]@{
                'hostname' = $instanceObject.nsxtManager.nodeCFqdn
            }
        }

        $nsxtObject = [pscustomobject]@{
            'nsxtManagerSize'                       = $instanceObject.nsxtManager.mgrFormfactor.tolower()            
            'nsxtManagers'                          = $nsxtManagerObject
            'vipFqdn'                               = $instanceObject.nsxtManager.fqdn
            'useExistingDeployment'                 = $instanceObject.nsxtManager.useExisting                        
            'skipNsxOverlayOverManagementNetwork'   = $true
            'transportVlanId'                       = $instanceObject.az1.rack1.network.hostOverlayVlanID -as [int]            
        }
        If ($platformTools)
        {
            $nsxtObject | Add-Member -NotePropertyName 'rootLoginEnabledForNsxtManager' -NotePropertyValue "true"
            $nsxtObject | Add-Member -NotePropertyName 'sshEnabledForNsxtManager' -NotePropertyValue "true"
        }
        If ($instanceObject.autoGeneratedPasswords -ne "Selected")
        {
            $nsxtObject | Add-Member -NotePropertyName 'nsxtAdminPassword' -NotePropertyValue $instanceObject.nsxtManager.adminPassword
            $nsxtObject | Add-Member -NotePropertyName 'nsxtAuditPassword'-NotePropertyValue $instanceObject.nsxtManager.auditPassword
            $nsxtObject | Add-Member -NotePropertyName 'rootNsxtManagerPassword' -NotePropertyValue $instanceObject.nsxtManager.rootPassword
        }

        $ipAddressPoolSpec = New-Object -type PSObject
        If ($instanceObject.az1.rack1.network.hostOverlayAddressing -eq "IP Pool")
        {
            $ipAddressPoolRangesArray += [pscustomobject]@{
                'start' = $instanceObject.az1.rack1.network.hostOverlayPoolStartIP
                'end' = $instanceObject.az1.rack1.network.hostOverlayPoolEndIP
            }
            
            $subnetsArray = @()
            $subnetsArray += [pscustomobject]@{
                'cidr' = $instanceObject.az1.rack1.network.hostOverlayCidr
                'gateway' = $instanceObject.az1.rack1.network.hostOverlayGw
                'ipAddressPoolRanges' = @($ipAddressPoolRangesArray)
            }

            
            $ipAddressPoolSpec | Add-Member -NotePropertyName 'name' -NotePropertyValue $instanceObject.az1.rack1.network.hostIpAddressPoolName
               If ($workbookLayout -eq "9.0")
        {
             $ipAddressPoolSpec | Add-Member -NotePropertyName 'description' -NotePropertyValue $instanceObject.az1.rack1.network.hostIpAddressPoolDesc
        }
            $ipAddressPoolSpec | Add-Member -NotePropertyName 'subnets' -NotePropertyValue $subnetsArray
            
        }
        else
        {
            $ipAddressPoolSpec = $null
        } 
        $nsxtObject | Add-Member -NotePropertyName 'ipAddressPoolSpec' -NotePropertyValue $ipAddressPoolSpec

        If ($instanceObject.version -notlike "9.0.*")
        {
            #vspClusterSpec
            $ipRangeObject = New-Object -type PSObject
            $ipRangeObject | Add-Member -NotePropertyName 'startIpAddress' -NotePropertyValue $sharedInstanceObject.vsp.startIpAddress
            $ipRangeObject | Add-Member -NotePropertyName 'endIpAddress' -NotePropertyValue $sharedInstanceObject.vsp.endIpAddress            
            
            $ipv4PoolObject = New-Object -type PSObject
            $ipv4PoolObject | Add-Member -NotePropertyName 'ipRange' -NotePropertyValue $ipRangeObject
            
            $vspClusterSpecObject = New-Object -type PSObject
            $vspClusterSpecObject | Add-Member -NotePropertyName 'platformFqdn' -NotePropertyValue $sharedInstanceObject.vsp.platformFqdn
            $vspClusterSpecObject | Add-Member -NotePropertyName 'instanceFqdn' -NotePropertyValue $sharedInstanceObject.vsp.instanceFqdn
            If ($instanceObject.instance -eq 'instanceA')
            {
                $vspClusterSpecObject | Add-Member -NotePropertyName 'fleetFqdn' -NotePropertyValue $sharedInstanceObject.vsp.fleetFqdn
            }

            $vspClusterSpecObject | Add-Member -NotePropertyName 'size' -NotePropertyValue $sharedInstanceObject.vsp.size
            $vspClusterSpecObject | Add-Member -NotePropertyName 'internalClusterCidrIpv4' -NotePropertyValue $sharedInstanceObject.vsp.internalClusterCidrIpv4
            $vspClusterSpecObject | Add-Member -NotePropertyName 'ipv4Pool' -NotePropertyValue $ipv4PoolObject
            If ($instanceObject.autoGeneratedPasswords -ne "Selected")
            {
                $vspClusterSpecObject | Add-Member -NotePropertyName 'systemUserPassword' -NotePropertyValue $sharedInstanceObject.vsp.systemUserPassword
            }
            
            <#>
            #vcfOperationsLogsSpec
            $vcfOperationsLogsSpecObject += [pscustomobject]@{
                'hostname' = $sharedInstanceObject.operationsLogs.vipFqdn
                'password' = $sharedInstanceObject.operationsLogs.systemUserPassword
            }#>

            #sddcLcmSpec
            #$fleetLcmSpecObject += [pscustomobject]@{
            #    'hostname' = $sharedInstanceObject.vsp.fleetFqdn
            #}

            #sddcLcmSpec
            $sddcLcmSpecObject += [pscustomobject]@{
                'hostname' = $sharedInstanceObject.vsp.instanceFqdn
            }
        }

        #vcfOperationsSpec
        $vcfOpsNodesObject = @()

        If ($instanceObject.instance -eq "InstanceA")
        {
            If ($instanceObject.deploymentProfile.fleetManagementDeploymentModel -eq "single")
            {
                $vcfOpsNodesObjectNodeA = [pscustomobject]@{
                    'hostname' = $sharedInstanceObject.operations.nodeAFqdn
                    'type' = 'master'                    
                }
                If ($instanceObject.autoGeneratedPasswords -ne "Selected")
                {
                    $vcfOpsNodesObjectNodeA | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.rootUserPassword
                }
                $vcfOpsNodesObject += $vcfOpsNodesObjectNodeA
            }
            elseif ($instanceObject.deploymentProfile.fleetManagementDeploymentModel -eq "highlyAvailable")
            {
                $vcfOpsNodesObjectNodeA = [pscustomobject]@{
                    'hostname' = $sharedInstanceObject.operations.nodeAFqdn
                    'type' = 'master'                    
                }

                $vcfOpsNodesObjectNodeB = [pscustomobject]@{
                    'hostname' = $sharedInstanceObject.operations.nodeBFqdn
                    'type' = 'replica'                    
                }
                
                $vcfOpsNodesObjectNodeC = [pscustomobject]@{
                    'hostname' = $sharedInstanceObject.operations.nodeCFqdn
                    'type' = 'data'                    
                }

                If ($instanceObject.autoGeneratedPasswords -ne "Selected")
                {
                    $vcfOpsNodesObjectNodeA | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.rootUserPassword
                    $vcfOpsNodesObjectNodeB | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.rootUserPassword
                    $vcfOpsNodesObjectNodeC | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.rootUserPassword
                }
                $vcfOpsNodesObject += $vcfOpsNodesObjectNodeA
                $vcfOpsNodesObject += $vcfOpsNodesObjectNodeB
                $vcfOpsNodesObject += $vcfOpsNodesObjectNodeC
            }
        }
        else
        {
            $vcfOpsNodesObject += [pscustomobject]@{
                'hostname' = $sharedInstanceObject.operations.nodeAFqdn
                'type' = 'master'
                'sslThumbprint' = $ops01fingerprint
            }
        }

        $vcfOperationsSpecObject = @()
        $vcfOperationsSpecObject = [pscustomobject]@{
            'nodes' = $vcfOpsNodesObject
            
        }
        If ((($instanceObject.instance -eq "instanceA") -and ($instanceObject.autoGeneratedPasswords -ne "Selected")) -or ($instanceObject.instance -eq "instanceB"))
        {
            $vcfOperationsSpecObject | Add-Member -notepropertyName 'adminUserPassword' -NotePropertyValue $sharedInstanceObject.operations.adminUserPassword
        }

        If ($joinFleet -eq "N")
        {
            $vcfOperationsSpecObject | Add-Member -NotePropertyName 'applianceSize' -NotePropertyValue $sharedInstanceObject.operations.applianceSize
            $vcfOperationsSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue $sharedInstanceObject.operations.useExisting
        }
        else
        {
            $vcfOperationsSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue $true
        }
        If (($instanceObject.deploymentProfile.fleetManagementDeploymentModel -eq "highlyAvailable") -and ($sharedInstanceObject.operations.vipFqdn -ne "Value Missing"))
        {
            $vcfOperationsSpecObject | Add-Member -NotePropertyName 'loadBalancerFqdn' -NotePropertyValue $sharedInstanceObject.operations.vipFqdn
        }

        #vcfOperationsManagementSpec
        $vcfOperationsManagementSpecObject = [pscustomobject]@{
            'hostname' = $sharedInstanceObject.fleetManager.fqdn
        } 
        If ($instanceObject.autoGeneratedPasswords -ne "Selected")
        {
            $vcfOperationsManagementSpecObject | Add-Member -NotePropertyName 'adminUserPassword' -NotePropertyValue $sharedInstanceObject.fleetManager.adminUserPassword
            If ($joinFleet -eq "N")
            {
                $vcfOperationsManagementSpecObject | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.fleetManager.rootUserPassword
            }
        }
        
        If ($joinFleet -eq "N")
        {
            $vcfOperationsManagementSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue $false
        }
        else
        {
            $vcfOperationsManagementSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue $true
            $vcfOperationsManagementSpecObject | Add-Member -NotePropertyName 'sslThumbprint'  -NotePropertyValue $fm01fingerprint
        }

        #vcfOperationsCloudProxySpec
        $vcfOperationsCloudProxySpecObject = [pscustomobject]@{
            'hostname' = $sharedInstanceObject.operations.opsCollectorFqdn
            'useExistingDeployment' = $false
        }
        If ($instanceObject.autoGeneratedPasswords -ne "Selected")
        {
            $vcfOperationsCloudProxySpecObject | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.opsCollectorRootUserPassword
        }
        If ($instanceObject.version -notlike "9.0.*")
        {
            $vcfOperationsCloudProxySpecObject | Add-Member -NotePropertyName 'applianceSize' -NotePropertyValue $sharedInstanceObject.operations.collectorApplianceSize
        }
        else
        {
            $collectorSize = If ($upgradeCollectorSize) {'standard'} else {'small'}
            $vcfOperationsCloudProxySpecObject | Add-Member -NotePropertyName 'applianceSize' -NotePropertyValue $collectorSize
        }

        #vcfAutomationSpecObject
        If ($instanceObject.version -like "9.0.*")
        {
            $ipPoolObject = @()
            $ipPoolObject += $sharedInstanceObject.automation.nodeAIpAddress
            $ipPoolObject += $sharedInstanceObject.automation.nodeBIpAddress
            If ($instanceObject.deploymentProfile.fleetManagementDeploymentModel -eq "highlyAvailable")
            {
                $ipPoolObject += $sharedInstanceObject.automation.nodeCIpAddress
                $ipPoolObject += $sharedInstanceObject.automation.nodeDIpAddress
            }
        }
        elseif ($instanceObject.version -notlike "9.0.*")        
        {                        
            $ipPoolObject = @()
            $ipPoolObject += $sharedInstanceObject.automation.nodeAIpAddress
            $ipPoolObject += $sharedInstanceObject.automation.nodeBIpAddress
            $ipPoolObject += $sharedInstanceObject.automation.nodeCIpAddress
            $ipPoolObject += $sharedInstanceObject.automation.nodeDIpAddress
            $ipPoolObject += $sharedInstanceObject.automation.nodeEIpAddress
        }
        
        $vcfAutomationSpecObject = [pscustomobject]@{
            'hostname' = $sharedInstanceObject.automation.vipFqdn            
        }
        
        If ($instanceObject.version -notlike "9.0.*" -and $sharedInstanceObject.automation.platformFqdn -and $instanceObject.instance -eq "instanceA") {
            $vcfAutomationSpecObject | Add-Member -NotePropertyName 'platformFqdn' -NotePropertyValue $sharedInstanceObject.automation.platformFqdn -Force
        }
        If ($instanceObject.autoGeneratedPasswords -ne "Selected")
        {
            $vcfAutomationSpecObject | Add-Member -NotePropertyName 'adminUserPassword' -NotePropertyValue $sharedInstanceObject.automation.adminUserPassword
        }

        If ($joinFleet -eq "N")
        {
            $vcfAutomationSpecObject | Add-Member -NotePropertyName 'nodePrefix' -NotePropertyValue $sharedInstanceObject.automation.vcfaNodePrefix
            $vcfAutomationSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue $false
            $vcfAutomationSpecObject | Add-Member -NotePropertyName 'ipPool' -NotePropertyValue $ipPoolObject
            $vcfAutomationSpecObject | Add-Member -NotePropertyName 'internalClusterCidr' -NotePropertyValue $sharedInstanceObject.automation.internalClusterCidr
            If ($instanceObject.version -notlike "9.0.*")
            {
                $vcfAutomationSpecObject | Add-Member -NotePropertyName 'size' -NotePropertyValue $sharedInstanceObject.automation.size
            }
        }
        else
        {
            $vcfAutomationSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue $true
            $vcfAutomationSpecObject | Add-Member -NotePropertyName 'sslThumbprint'  -NotePropertyValue $auto01fingerprint
        }

        #vidbSpecObject
        $vidbSpecObject += [pscustomobject]@{
            'hostname' = $sharedInstanceObject.idb.vipFqdn
        }

        #licenseServerObject
        $licenseServerSpecObject += [pscustomobject]@{
            'hostname' = $sharedInstanceObject.licenseServer.fqdn
        }

        #saltSpecObject
        $saltSpecObject = [pscustomobject]@{
        }

        #saltRaasSpecObject
        $saltRaasSpecObject = [pscustomobject]@{
        }

        #telemetryAcceptorSpecObject
        $telemetryAcceptorSpecObject = [pscustomobject]@{
        }

        #fleetDepotSpecObject
        $fleetDepotSpecObject = [pscustomobject]@{
        }

        #hostSpecsObject
        $hostCredentialsObject = @()
        $hostCredentialsObject += [pscustomobject]@{
            'username' = $instanceObject.hostcredentials.esxiUsername
            'password' = $instanceObject.hostcredentials.esxiPassword
        }
        
        $hostSpecs = @()
        If (-not $hostsToProcess) {
            $hostsToProcess = $instanceObject.az1.rack1.hosts
        }
        Foreach ($hostInstance in $hostsToProcess)
        {
            If (!$noHostFingerprints)
            {
                If ($componentInterrogationEnabled)
                {
                    If ([System.Environment]::OSVersion.Platform -eq 'Win32NT')
                    {
                        $fingerprint = (echo "Q" | openssl.exe s_client -connect "$($hostInstance.fqdn):443" -showcerts 2>$null | Filter-X509 | openssl.exe x509 -noout -fingerprint -sha256).split("sha256 Fingerprint=")[1]
                    }
                    else
                    {
                        $fingerprint = (echo "Q" | openssl s_client -connect "$($hostInstance.fqdn):443" -showcerts 2>$null | Filter-X509 | openssl x509 -noout -fingerprint -sha256).split("sha256 Fingerprint=")[1]
                    }
                    If ($fingerprint)
                    {
                        LogMessage -Type INFO -Message "Obtaining fingerprint for host $($hostInstance.fqdn): Found"
                        $fingerprintText = $fingerprint
                    }
                    else
                    {
                        LogMessage -Type WARNING -Message "Obtaining fingerprint for host $($hostInstance.fqdn): Not found. Adding placeholder to JSON File"
                        $fingerprintText = "<--ENTER-ESX-THUMBPRINT-HERE-->"
                    }
                }
                else
                {
                    LogMessage -Type INFO -Message "Adding fingerprint placeholder for host $($hostInstance.fqdn) to JSON File"
                    $fingerprintText = "<--ENTER-ESX-THUMBPRINT-HERE-->"
                }                     
            }
            else
            {
                LogMessage -Type INFO -Message "Adding fingerprint placeholder for host $($hostInstance.fqdn) to JSON File"
                $fingerprintText = "<--ENTER-ESX-THUMBPRINT-HERE-->"
            }
                            
            $hostSpecs += [pscustomobject]@{
                'hostname'       = $hostInstance.fqdn
                'credentials'      = ($hostCredentialsObject | Select-Object -Skip 0)
                'sslThumbprint' = $fingerprintText
            }
        }

        #dvsSpecsObject
        $networks = New-Object System.Collections.ArrayList
        [Array]$networks = "MANAGEMENT", "VMOTION", "VSAN","VM_MANAGEMENT"
        If (($instanceObject.version -notlike "9.0*") -and ($instanceObject.deploymentProfile.vcfmsNetworkModel -eq "DedicatedManagement"))
        {
            $networks += "FLEET_MANAGEMENT"
        }

        If ($instanceObject.vsphereClusters[0].nsxOperationDefaultMode -eq "Selected")
        {
            $operationMode = "ENS_INTERRUPT"
        }
        else
        {
            If ($instanceObject.vsphereClusters[0].nsxOperationSelectedMode -eq "Standard")
            {
                $operationMode = "STANDARD"
            }
            elseif ($instanceObject.vsphereClusters[0].nsxOperationSelectedMode -eq "Enhanced Datapath Standard")
            {
                $operationMode = "ENS_INTERRUPT"
            }
            else 
            {
                $operationMode = "ENS"
            }
        }

        $overlayTransportZone = [pscustomobject]@{
            'name'          = "overlay-tz-$($instanceObject.nsxtManager.hostname)"
            'transportType' = "OVERLAY"
        }
        
        
        $dvsObject = @()
        If ($instanceObject.vsphereClusters[0].vdsProfile -eq "Default")
        {
            ##### VDS 0 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-0"
                'transportType' = "VLAN"
            }
            If ($instanceObject.version -notlike "9.0.*")
            {
                $transportZones = @($overlayTransportZone)
            }
            else
            {
                $transportZones = @($vlanTransportZone, $overlayTransportZone)
            }
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZones
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode

            #figure out teamingArray
            If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[0].lagName)
                $policy = "FAILOVER_ORDER"
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-1"
            }
            else
            {
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            }
            $teamingsArray = @()
            $teamingsArray += [pscustomobject]@{
                'policy' = $policy
                'standByUplinks' = @()
                'activeUplinks' = $activeUplinksArray
            }
        
            $vmnicObject = @()
            $vmnicObject += [pscustomobject]@{
                'id'      =  $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[0]
                'uplink' = $uplink1Name
            }
            $vmnicObject += [pscustomobject]@{
                'id'      =  $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[1]
                'uplink' = $uplink2Name
            }
            $dvsObject += [pscustomobject]@{
                'dvsName'  = $instanceObject.vsphereClusters[0].vds[0].vdsName
                'networks' = $networks
                'mtu' = $instanceObject.vsphereClusters[0].vds[0].mtu -as [int]
                'vmnicsToUplinks' = $vmnicObject
                'nsxtSwitchConfig' = $nsxtSwitchConfigObject
                'nsxTeamings' = $teamingsArray
            }
            If  ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[0].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[0].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[0].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[0].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[0].uplinkCount -as [INT]
                }
                $dvsObject[0] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }
        }
        elseif ($instanceObject.vsphereClusters[0].vdsProfile -eq "Storage Traffic Separation")
        {
            ##### VDS 0 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-0"
                'transportType' = "VLAN"
            }
            If ($instanceObject.version -notlike "9.0.*")
            {
                $transportZones = @($overlayTransportZone)
            }
            else
            {
                $transportZones = @($vlanTransportZone, $overlayTransportZone)
            }
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZones
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode

            #figure out teamingArray
            If  ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[0].lagName)
                $policy = "FAILOVER_ORDER"
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-1"
            }
            else
            {
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            }
            $teamingsArray = @()
            $teamingsArray += [pscustomobject]@{
                'policy' = $policy
                'standByUplinks' = @()
                'activeUplinks' = $activeUplinksArray
            }
        
            $vmnicObject = @()
            $vmnicObject += [pscustomobject]@{
                'id'      =  $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[0]
                'uplink' = $uplink1Name
            }
            $vmnicObject += [pscustomobject]@{
                'id'      =  $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[1]
                'uplink' = $uplink2Name
            }
            $dvsObject += [pscustomobject]@{
                'dvsName'  = $instanceObject.vsphereClusters[0].vds[0].vdsName
                'networks' = $networks | Where-Object { $_ -in "MANAGEMENT", "VM_MANAGEMENT", "VMOTION", "FLEET_MANAGEMENT" }
                'mtu' = $instanceObject.vsphereClusters[0].vds[0].mtu -as [int]
                'vmnicsToUplinks' = $vmnicObject
                'nsxtSwitchConfig' = $nsxtSwitchConfigObject
                'nsxTeamings' = $teamingsArray
            }
            If  ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[0].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[0].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[0].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[0].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[0].uplinkCount -as [INT]
                }
                $dvsObject[0] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }

            ##### VDS 1 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-1"
                'transportType' = "VLAN"
            }
            $transportZones = @($vlanTransportZone)
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZones
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode

            #figure out teamingArray
            If  ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[1].lagName)
                $policy = "FAILOVER_ORDER"
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-1"
            }
            else
            {
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            }
            $teamingsArray = @()
            $teamingsArray += [pscustomobject]@{
                'policy' = $policy
                'standByUplinks' = @()
                'activeUplinks' = $activeUplinksArray
            }

            $vmnicObject = @()
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
                'uplink' = $uplink1Name
            }
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
                'uplink' = $uplink2Name
            }
            $dvsObject += [pscustomobject]@{
                'dvsName'  = $instanceObject.vsphereClusters[0].vds[1].vdsName
                'networks' =  @($networks | Where-Object {$_ -in "VSAN"})
                'mtu'      = $instanceObject.vsphereClusters[0].vds[1].mtu -as [int]
                'vmnicsToUplinks' = $vmnicObject
            }
            If  ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[1].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[1].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[1].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[1].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[1].uplinkCount -as [INT]
                }
                If ($instanceObject.version -in "9.0.0.0","9.0.1.0")
                {
                    $dvsObject[1] | Add-Member -notePropertyName 'nsxtSwitchConfig' -notePropertyValue $nsxtSwitchConfigObject
                    $dvsObject[1] | Add-Member -notePropertyName 'nsxTeamings' -notePropertyValue $teamingsArray     
                }
                $dvsObject[1] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }
        }
        elseif ($instanceObject.vsphereClusters[0].vdsProfile -eq "NSX Traffic Separation")
        {
            ##### VDS 0 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-0"
                'transportType' = "VLAN"
            }
            If ($instanceObject.version -notlike "9.0.*")
            {
                $transportZones = @($overlayTransportZone)
            }
            else
            {
                $transportZones = @($vlanTransportZone, $overlayTransportZone)
            }
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZones
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode

            #figure out teamingArray
            If  ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[0].lagName)
                $policy = "FAILOVER_ORDER"
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-1"
            }
            else
            {
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            }
            $teamingsArray = @()
            $teamingsArray += [pscustomobject]@{
                'policy' = $policy
                'standByUplinks' = @()
                'activeUplinks' = $activeUplinksArray
            }
        
            $vmnicObject = @()
            $vmnicObject += [pscustomobject]@{
                'id'      =  $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[0]
                'uplink' = $uplink1Name
            }
            $vmnicObject += [pscustomobject]@{
                'id'      =  $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[1]
                'uplink' = $uplink2Name
            }
            $dvsObject += [pscustomobject]@{
                'dvsName'  = $instanceObject.vsphereClusters[0].vds[0].vdsName
                'networks' = $networks | Where-Object {$_ -in "MANAGEMENT","VM_MANAGEMENT","VMOTION","VSAN","FLEET_MANAGEMENT"}
                'mtu' = $instanceObject.vsphereClusters[0].vds[0].mtu -as [int]
                'vmnicsToUplinks' = $vmnicObject
            }
            If  ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[0].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[0].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[0].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[0].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[0].uplinkCount -as [INT]
                }
                If ($instanceObject.version -like "9.0.*")
                {
                    $dvsObject[0] | Add-Member -notePropertyName 'nsxtSwitchConfig' -notePropertyValue $nsxtSwitchConfigObject
                    $dvsObject[0] | Add-Member -notePropertyName 'nsxTeamings' -notePropertyValue $teamingsArray        
                }
                $dvsObject[0] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }

            ##### VDS 1 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-1"
                'transportType' = "VLAN"
            }
            If ($instanceObject.version -notlike "9.0.*")
            {
                $transportZones = @($overlayTransportZone)
            }
            else
            {
                $transportZones = @($vlanTransportZone, $overlayTransportZone)
            }
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZones
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode

            #figure out teamingArray
            If  ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[1].lagName)
                $policy = "FAILOVER_ORDER"
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-1"
            }
            else
            {
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            }
            $teamingsArray = @()
            $teamingsArray += [pscustomobject]@{
                'policy' = $policy
                'standByUplinks' = @()
                'activeUplinks' = $activeUplinksArray
            }

            $vmnicObject = @()
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
                'uplink' = $uplink1Name
            }
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
                'uplink' = $uplink2Name
            }

            $dvsObject += [pscustomobject]@{
                'dvsName'  = $instanceObject.vsphereClusters[0].vds[1].vdsName
                'mtu'      = $instanceObject.vsphereClusters[0].vds[1].mtu -as [int]
                'vmnicsToUplinks' = $vmnicObject
                'nsxtSwitchConfig' = $nsxtSwitchConfigObject
                'nsxTeamings' = $teamingsArray
            }
            If  ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[1].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[1].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[1].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[1].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[1].uplinkCount -as [INT]
                }
                $dvsObject[1] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }
        }
        else
        {
            ##### VDS 0 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-0"
                'transportType' = "VLAN"
            }
            $transportZones = @($vlanTransportZone)
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZones
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode

            #figure out teamingArray
            If  ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[0].lagName)
                $policy = "FAILOVER_ORDER"
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-1"
            }
            else
            {
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            }
            $teamingsArray = @()
            $teamingsArray += [pscustomobject]@{
                'policy' = $policy
                'standByUplinks' = @()
                'activeUplinks' = $activeUplinksArray
            }

            $vmnicObject = @()
            $vmnicObject += [pscustomobject]@{
                'id'      =  $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[0]
                'uplink' = $uplink1Name
            }
            $vmnicObject += [pscustomobject]@{
                'id'      =  $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[1]
                'uplink' = $uplink2Name
            }

            $dvsObject += [pscustomobject]@{
                'dvsName'  = $instanceObject.vsphereClusters[0].vds[0].vdsName
                'networks' = $networks | Where-Object {$_ -in "MANAGEMENT","VM_MANAGEMENT","VMOTION","FLEET_MANAGEMENT"}
                'mtu'      = $instanceObject.vsphereClusters[0].vds[0].mtu -as [int]
                'vmnicsToUplinks' = $vmnicObject
            }
            If  ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[0].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[0].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[0].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[0].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[0].uplinkCount -as [INT]
                }
                If ($instanceObject.version -like "9.0.*")
                {
                    $dvsObject[0] | Add-Member -notePropertyName 'nsxtSwitchConfig' -notePropertyValue $nsxtSwitchConfigObject
                    $dvsObject[0] | Add-Member -notePropertyName 'nsxTeamings' -notePropertyValue $teamingsArray    
                }
                $dvsObject[0] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }

            ##### VDS 1 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-1"
                'transportType' = "VLAN"
            }
            $transportZones = @($vlanTransportZone)
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZones
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode

            #figure out teamingArray
            If  ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[1].lagName)
                $policy = "FAILOVER_ORDER"
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-1"
            }
            else
            {
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            }
            $teamingsArray = @()
            $teamingsArray += [pscustomobject]@{
                'policy' = $policy
                'standByUplinks' = @()
                'activeUplinks' = $activeUplinksArray
            }
 
           $vmnicObject = @()
           $vmnicObject += [pscustomobject]@{
               'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
               'uplink' = $uplink1Name
           }
           $vmnicObject += [pscustomobject]@{
               'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
               'uplink' = $uplink2Name
           }
           $dvsObject += [pscustomobject]@{
               'dvsName'  = $instanceObject.vsphereClusters[0].vds[1].vdsName
               'networks' =  @($networks | Where-Object {$_ -in "VSAN"})
               'mtu'      = $instanceObject.vsphereClusters[0].vds[1].mtu -as [int]
               'vmnicsToUplinks' = $vmnicObject
           }
           If  ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
           {
               $lagSpecsObject = @()
               $lagSpecsObject += [pscustomobject]@{
                   'name' = $instanceObject.vsphereClusters[0].vds[1].lagName
                   'lacpMode' = ($instanceObject.vsphereClusters[0].vds[1].lagMode).toUpper()
                   'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[1].lagLoadBalancing).replace(" ","_")).toUpper()
                   'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[1].lagTimeout).toUpper()
                   'uplinksCount' = $instanceObject.vsphereClusters[0].vds[1].uplinkCount -as [INT]
               }
               If ($instanceObject.version -in "9.0.0.0","9.0.1.0")
               {
                   $dvsObject[1] | Add-Member -notePropertyName 'nsxtSwitchConfig' -notePropertyValue $nsxtSwitchConfigObject
                   $dvsObject[1] | Add-Member -notePropertyName 'nsxTeamings' -notePropertyValue $teamingsArray     
               }
               $dvsObject[1] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
           }

            ##### VDS 2 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            If ($instanceObject.version -in "9.0.0.0","9.0.1.0")
            {
                $vlanTransportZoneName = "nsx-vlan-transportzone-2"
            }
            else 
            {
                $vlanTransportZoneName = "nsx-vlan-transportzone-1"
            }
            $vlanTransportZone = [pscustomobject]@{
                'name'          = $vlanTransportZoneName
                'transportType' = "VLAN"
            }
            If ($instanceObject.version -notlike "9.0.*")
            {
                $transportZones = @($overlayTransportZone)
            }
            else
            {
                $transportZones = @($vlanTransportZone, $overlayTransportZone)
            }
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZones
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode

            #figure out teamingArray
            If  ($instanceObject.vsphereClusters[0].vds[2].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[2].lagName)
                $policy = "FAILOVER_ORDER"
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[2].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[2].lagName)-1"
            }
            else
            {
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            }
            $teamingsArray = @()
            $teamingsArray += [pscustomobject]@{
                'policy' = $policy
                'standByUplinks' = @()
                'activeUplinks' = $activeUplinksArray
            }

            $vmnicObject = @()
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[2].pnics.split(",")[0]
                'uplink' = $uplink1Name
            }
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[2].pnics.split(",")[1]
                'uplink' = $uplink2Name
            }

            $dvsObject += [pscustomobject]@{
                'dvsName'  = $instanceObject.vsphereClusters[0].vds[2].vdsName
                'mtu'      = $instanceObject.vsphereClusters[0].vds[2].mtu -as [int]
                'vmnicsToUplinks' = $vmnicObject
                'nsxtSwitchConfig' = $nsxtSwitchConfigObject
                'nsxTeamings' = $teamingsArray
            }
            If  ($instanceObject.vsphereClusters[0].vds[2].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[2].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[2].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[2].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[2].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[2].uplinkCount -as [INT]
                }
                $dvsObject[2] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }
        }

        #networkSpecsObject
        $vmotionIpObject = @()
        $vmotionIpObject += [pscustomobject]@{
            'startIpAddress' = $instanceObject.az1.rack1.network.vmotionPoolStartIP
            'endIpAddress'   = $instanceObject.az1.rack1.network.vmotionPoolEndIP
        }

        $vsanIpObject = @()
        $vsanIpObject += [pscustomobject]@{
            'startIpAddress' = $instanceObject.az1.rack1.network.vsanPoolStartIP
            'endIpAddress'   = $instanceObject.az1.rack1.network.vsanPoolEndIP
        }

        $networkObject = @()
        $networkObject += [pscustomobject]@{
            'networkType'  = "VM_MANAGEMENT"
            'subnet' = $instanceObject.az1.rack1.network.mgmtVmCidr
            'gateway' = $instanceObject.az1.rack1.network.mgmtVmGw
            'subnetMask' = $null
            'includeIpAddress' = $null
            'includeIpAddressRanges' =$null
            'vlanId' = $instanceObject.az1.rack1.network.mgmtVmVlanID -as [int]
            'mtu' = $instanceObject.az1.rack1.network.mgmtVmMtu -as [int]
            'teamingPolicy' =  'loadbalance_loadbased'
            'activeUplinks' = $activeUplinksArray
            'standbyUplinks' = $null
            'portGroupKey' = $instanceObject.vsphereClusters[0].portgroupNames.az1.mgmtVm
        } 
        $networkObject += [pscustomobject]@{
            'networkType'  = "MANAGEMENT"
            'subnet' = $instanceObject.az1.rack1.network.mgmtCidr
            'gateway' = $instanceObject.az1.rack1.network.mgmtGw
            'subnetMask' = $null
            'includeIpAddress' = $null
            'includeIpAddressRanges' =$null
            'vlanId' = $instanceObject.az1.rack1.network.mgmtVlanID -as [int]
            'mtu' = $instanceObject.az1.rack1.network.mgmtMtu -as [int]
            'teamingPolicy' =  'loadbalance_loadbased'
            'activeUplinks' = $activeUplinksArray
            'standbyUplinks' = $null
            'portGroupKey' = $instanceObject.vsphereClusters[0].portgroupNames.az1.mgmt
        }
        $networkObject += [pscustomobject]@{
            'networkType' = "VMOTION"
            'subnet'  = $instanceObject.az1.rack1.network.vmotionCidr
            'gateway' = $instanceObject.az1.rack1.network.vmotionGw
            'subnetMask' = $null
            'includeIpAddress' = $null
            'includeIpAddressRanges' = $vmotionIpObject
            'vlanId' = $instanceObject.az1.rack1.network.vmotionVlanID -as [int]
            'mtu' = $instanceObject.az1.rack1.network.vmotionMtu -as [int]
            'teamingPolicy' =  'loadbalance_loadbased'
            'activeUplinks' = $activeUplinksArray
            'standbyUplinks' = $null
            'portGroupKey' = $instanceObject.vsphereClusters[0].portgroupNames.az1.vmotion
        }
        $networkObject += [pscustomobject]@{
            'networkType'          = "VSAN"
            'subnet'               = $instanceObject.az1.rack1.network.vsanCidr
            'gateway'              = $instanceObject.az1.rack1.network.vsanGw
            'subnetMask' = $null
            'includeIpAddress' = $null
            'includeIpAddressRanges' = $vsanIpObject
            'vlanId'               = $instanceObject.az1.rack1.network.vsanVlanID  -as [int]
            'mtu'                  = $instanceObject.az1.rack1.network.vsanMtu -as [int]
            'teamingPolicy' =  'loadbalance_loadbased'
            'activeUplinks' = $activeUplinksArray
            'standbyUplinks' = $null
            'portGroupKey' = $instanceObject.vsphereClusters[0].portgroupNames.az1.vsan
        }
        If (($instanceObject.version -notlike "9.0*") -and ($instanceObject.deploymentProfile.vcfmsNetworkModel -eq "DedicatedManagement"))
        {
            $networkObject += [pscustomobject]@{
                'networkType'  = "FLEET_MANAGEMENT"
                'subnet' = $instanceObject.az1.rack1.network.vcfManagementNetworkCidr
                'gateway' = $instanceObject.az1.rack1.network.vcfManagementNetworkGw
                'subnetMask' = $null
                'includeIpAddress' = $null
                'includeIpAddressRanges' =$null
                'vlanId' = $instanceObject.az1.rack1.network.vcfManagementNetworkVlanID  -as [int]
                'mtu' = $instanceObject.az1.rack1.network.vcfManagementNetworkMtu -as [int]
                'teamingPolicy' =  'loadbalance_loadbased'
                'activeUplinks' = $activeUplinksArray
                'standbyUplinks' = $null
                'portGroupKey' = $instanceObject.vsphereClusters[0].portgroupNames.az1.fleetMgmt
            }
        }

        # Update activeUplinks if Lag is required
        Foreach ($network in $networkObject)
        {
            $networkType = $network.networkType
            $matchingDvsSpec = $dvsObject | Where-Object { $networkType -in $_.networks } | Select-Object -First 1
            $dvsName = $matchingDvsSpec.dvsName
            $matchingVds = $instanceObject.vsphereClusters[0].vds | Where-Object { $_.vdsName -eq $dvsName } | Select-Object -First 1
            If ($matchingVds.type -eq "VDS LAG")
            {
                $network.activeUplinks = @($matchingVds.lagName)
                $network.teamingPolicy = "failover_explicit"
            }
            else
            {
                $network.activeUplinks = @("uplink1", "uplink2")
            }
        }

        #sddcManagerSpecObject
        $rootUserObject = @()
        $rootUserObject += [pscustomobject]@{
            'username' = "root"
            'password' = $instanceObject.sddcManager.rootPassword
        }

        $secondUserObject = @()
        $secondUserObject += [pscustomobject]@{
            'username' = "vcf"
            'password' = $instanceObject.sddcManager.vcfPassword
        }

        $localAdminObject = @()
        $localAdminObject += [pscustomobject]@{
            'username' = "admin"
            'password' = $instanceObject.sddcManager.localAdminPassword
        }

        #$sddcManagerObject = @()
        $sddcManagerObject = [pscustomobject]@{
            'hostname'            = $instanceObject.sddcManager.fqdn
            'useExistingDeployment' = $false
        }
        If ($instanceObject.autoGeneratedPasswords -ne "Selected")
        {
            $sddcManagerObject | Add-Member -notepropertyName 'rootPassword' -NotePropertyValue $instanceObject.sddcManager.rootPassword
            $sddcManagerObject | Add-Member -notepropertyName 'sshPassword' -NotePropertyValue $instanceObject.sddcManager.vcfPassword
            $sddcManagerObject | Add-Member -notepropertyName 'localUserPassword' -NotePropertyValue $instanceObject.sddcManager.localAdminPassword
        }

        #final spec
        $ceipState = $instanceObject.vcenterServer.ceipStatus
        If ($ceipState -eq "Selected") {
            $ceipEnabled = "$true"
        }
        else {
            $ceipEnabled = "$false"
        }

        $managementDomainObject = New-Object -TypeName psobject
        $managementDomainObject | Add-Member -notepropertyname 'sddcId' -notepropertyvalue $instanceObject.domainName
        $managementDomainObject | Add-Member -notepropertyname 'vcfInstanceName' -notepropertyvalue $instanceObject.vcfInstanceName
        If ($instanceObject.instance -eq "InstanceA")
        {
            $managementDomainObject | Add-Member -notepropertyname 'workflowType' -notepropertyvalue "VCF"
        }
        else
        {
            $managementDomainObject | Add-Member -notepropertyname 'workflowType' -notepropertyvalue "VCF_EXTEND"
        }
        $managementDomainObject | Add-Member -notepropertyname 'version' -notepropertyvalue $instanceObject.version
        $managementDomainObject | Add-Member -notepropertyname 'ceipEnabled' -notepropertyvalue $ceipEnabled
        $managementDomainObject | Add-Member -notepropertyname 'managementPoolName' -notepropertyvalue $instanceObject.az1.rack1.network.vcfNetworkPoolName
        $managementDomainObject | Add-Member -notepropertyname 'dnsSpec' -notepropertyvalue ($dnsObject | Select-Object -Skip 0)
        $managementDomainObject | Add-Member -notepropertyname 'ntpServers' -notepropertyvalue $ntpServers
        $managementDomainObject | Add-Member -notepropertyname 'vcenterSpec' -notepropertyvalue $vcenterObject
        $managementDomainObject | Add-Member -notepropertyname 'clusterSpec' -notepropertyvalue $clusterObject 
        $managementDomainObject | Add-Member -notepropertyname 'datastoreSpec' -notepropertyvalue $datastoreSpecObject
        $managementDomainObject | Add-Member -notepropertyname 'nsxtSpec' -notepropertyvalue $nsxtObject
        If (($instanceObject.deploymentProfile.fleetManagementTiming -ne "later") -and (($instanceObject.instance -eq "InstanceA") -OR (($instanceObject.instance -eq "InstanceB") -AND ($joinFleet -eq "Y")))){$managementDomainObject | Add-Member -notepropertyname 'vcfOperationsSpec' -notepropertyvalue ($vcfOperationsSpecObject | Select-Object -Skip 0)}
        If (($instanceObject.version -like "9.0.*") -and ($instanceObject.deploymentProfile.fleetManagementTiming -ne "later") -and (($instanceObject.instance -eq "InstanceA") -OR (($instanceObject.instance -eq "InstanceB") -AND ($joinFleet -eq "Y")))) {$managementDomainObject | Add-Member -notepropertyname 'vcfOperationsFleetManagementSpec' -notepropertyvalue ($vcfOperationsManagementSpecObject | Select-Object -Skip 0)}
        If (($instanceObject.deploymentProfile.fleetManagementTiming -ne "later") -and (($instanceObject.instance -eq "InstanceA") -OR (($instanceObject.instance -eq "InstanceB") -AND ($joinFleet -eq "Y")))) {$managementDomainObject | Add-Member -notepropertyname 'vcfOperationsCollectorSpec' -notepropertyvalue ($vcfOperationsCloudProxySpecObject | Select-Object -Skip 0)}
        If ((($instanceObject.deploymentProfile.fleetManagementTiming -ne "later") -and ($instanceObject.instance -eq "InstanceA") -AND ($skipAutomation -eq 'N')) -or (($instanceObject.instance -eq "InstanceB") -and ($joinFleet -eq "Y") -AND ($skipAutomation -eq 'N'))) {$managementDomainObject | Add-Member -notepropertyname 'vcfAutomationSpec' -notepropertyvalue ($vcfAutomationSpecObject | Select-Object -Skip 0)}
        If ($instanceObject.version -notlike "9.0.*")
        {            
            $managementDomainObject | Add-Member -notepropertyname 'vspClusterSpec' -notepropertyvalue $vspClusterSpecObject
            $managementDomainObject | Add-Member -notepropertyname 'sddcLcmSpec' -notepropertyvalue $sddcLcmSpecObject
            $managementDomainObject | Add-Member -notepropertyname 'saltSpec' -notepropertyvalue $saltSpecObject            
            $managementDomainObject | Add-Member -notepropertyname 'telemetryAcceptorSpec' -notepropertyvalue $telemetryAcceptorSpecObject            
            If ($instanceObject.instance -eq "instanceA")
            {
                $managementDomainObject | Add-Member -notepropertyname 'vidbSpec' -notepropertyvalue $vidbSpecObject
                If ($instanceObject.deploymentProfile.fleetManagementTiming -ne "later")
                {
                    $managementDomainObject | Add-Member -notepropertyname 'licenseServerSpec' -notepropertyvalue $licenseServerSpecObject    
                }
                #$managementDomainObject | Add-Member -notepropertyname 'fleetLcmSpec' -notepropertyvalue $fleetLcmSpecObject
                $managementDomainObject | Add-Member -notepropertyname 'saltRaasSpec' -notepropertyvalue $saltRaasSpecObject
                $managementDomainObject | Add-Member -notepropertyname 'fleetDepotSpec' -notepropertyvalue $fleetDepotSpecObject            
            }
        }   
        $managementDomainObject | Add-Member -notepropertyname 'hostSpecs' -notepropertyvalue $hostSpecs
        $managementDomainObject | Add-Member -notepropertyname 'networkSpecs' -notepropertyvalue $networkObject
        $managementDomainObject | Add-Member -notepropertyname 'dvsSpecs' -notepropertyvalue $dvsObject
        $managementDomainObject | Add-Member -notepropertyname 'sddcManagerSpec' -notepropertyvalue ($sddcManagerObject | Select-Object -Skip 0)

        $outputFileName = If ($targetFilePath) {
            $targetFilePath
        } else {
            "managementDomainSpec-$($instanceObject.domainName).json"
        }
        LogMessage -Type INFO -Message "Exporting the Management Domain JSON to $outputFileName"
        $managementDomainObject | ConvertTo-Json -Depth 12 | Out-File -Encoding UTF8 -FilePath $outputFileName
        LogMessage -Type NOTE -Message "Completed the Process of Generating the Management Domain JSON File"
    }
    Catch {
        catchWriter -object $_
    }
}

Function New-WorkloadDomainJsonFile 
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$instanceObject,
        [Parameter (Mandatory = $false)] [Switch]$noHostFingerprints,
        [Parameter (Mandatory = $false)] [Switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled,
        [Parameter (Mandatory = $false)] [String]$targetFilePath,
        [Parameter (Mandatory = $false)] [String]$singleNSXTManager,
        [Parameter (Mandatory = $false)] [Object]$selectedNSXManagerWorkloadObject        
    )

    Try 
    {
        LogMessage -type INFO -message "Generating Workload Domain JSON"
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -Type QUESTION -Message "Do you wish to retrieve host and personality IDs from SDDC Manager? (Y/N): " -skipnewline
                $componentInterrogationResponse = Read-Host    
            } Until ($componentInterrogationResponse -in "Y","N")
            $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
        }
        else
        {
            $sddcMgrFqdn = $instanceObject.sddcManager.fqdn
            $sddcMgrUser = $instanceObject.sddcManager.adminUser
            $decodedPassword = $instanceObject.sddcManager.adminPassword
        }
        If ($componentInterrogationEnabled)
        {
            If (!$userPromptBypass)
            {
                Do
                {
                    LogMessage -type INFO -message "SDDC Manager FQDN: " -skipnewline
                    $sddcMgrFqdn = Read-Host
                    LogMessage -type INFO -message "SDDC Manager Administrator: " -skipnewline
                    $sddcMgrUser = Read-Host
                    LogMessage -type INFO -message "SDDC Manager Administrator password: " -skipnewline
                    $adminPassword = Read-Host -AsSecureString
                    $decodedPassword = New-DecodedPassword -securePassword $adminPassword
                    New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
                    If (!($accessToken))
                    {
                        LogMessage -type ERROR -message "Failed to connect to $sddcMgrFqdn. Please check details and try again"
                    }
                } Until ($accessToken)
            }
            else
            {
                New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
            }
            
        }

        If (!$selectedNSXManagerWorkloadObject) {$selectedNSXManagerWorkloadObject = $instanceObject}
        If (!$singleNSXTManager) { $singleNSXTManager = $selectedNSXManagerWorkloadObject.deploymentProfile.singleNSXTManager }

        $nsxVpcType   = $instanceObject.nsxVpcType
        $connectivity = $null
        If ($nsxVpcType -ne "VLAN backed VPC") { $connectivity = $instanceObject.centralizedConnectivityChosen }
        $iaasChosen   = $instanceObject.iaasChosen

        $nsxtNode1Object = @()
        $nsxtNode1Object += [pscustomobject]@{
            'ipAddress'  = $selectedNSXManagerWorkloadObject.nsxtManager.nodeAIpAddress
            'dnsName'    = $selectedNSXManagerWorkloadObject.nsxtManager.nodeAFQDN
        }

        $nsxtNode2Object = @()
        $nsxtNode2Object += [pscustomobject]@{
            'ipAddress'  = $selectedNSXManagerWorkloadObject.nsxtManager.nodeBIpAddress
            'dnsName'    = $selectedNSXManagerWorkloadObject.nsxtManager.nodeBFQDN
        }

        $nsxtNode3Object = @()
        $nsxtNode3Object += [pscustomobject]@{
            'ipAddress'  = $selectedNSXManagerWorkloadObject.nsxtManager.nodeCIpAddress
            'dnsName'    = $selectedNSXManagerWorkloadObject.nsxtManager.nodeCFQDN
        }

        $nsxtManagerObject = @()
        $nsxtManagerObject += [pscustomobject]@{
            'name'             = $selectedNSXManagerWorkloadObject.nsxtManager.nodeAHostname
            'networkDetailsSpec' = ($nsxtNode1Object | Select-Object -Skip 0)
        }
        If ($singleNSXTManager -eq "N")
        {
            $nsxtManagerObject += [pscustomobject]@{
                'name'             = $selectedNSXManagerWorkloadObject.nsxtManager.nodeBHostname
                'networkDetailsSpec' = ($nsxtNode2Object | Select-Object -Skip 0)
            }
            $nsxtManagerObject += [pscustomobject]@{
                'name'             = $selectedNSXManagerWorkloadObject.nsxtManager.nodeCHostname
                'networkDetailsSpec' = ($nsxtNode3Object | Select-Object -Skip 0)
            }
        }
        
        $nsxtObject = @()
        $nsxtObject += [pscustomobject]@{
            'formFactor'              = $selectedNSXManagerWorkloadObject.nsxtManager.formFactor
            'nsxManagerSpecs'         = $nsxtManagerObject
            'vip'                     = $selectedNSXManagerWorkloadObject.nsxtManager.ipAddress
            'vipFqdn'                 = $selectedNSXManagerWorkloadObject.nsxtManager.fqdn
            'nsxManagerAdminPassword' = $selectedNSXManagerWorkloadObject.nsxtManager.adminPassword
        }
        If (($connectivity -eq "Distributed Connectivity") -or ($nsxVpcType -eq "VLAN backed VPC" -and $iaasChosen -eq "Include" -and $instanceObject.version -notlike "9.0*"))
        {
            $vpcExtIpBlockVlanID = $instanceObject.az1.rack1.network.dtgwVlanID
            If ($instanceObject.PSObject.Properties['vpcExtIpBlockVlanID'])
            {
                $vpcExtIpBlockVlanID = $instanceObject.vpcExtIpBlockVlanID
            }
            $nsxtObject[0] | Add-Member -NotePropertyName 'vpcSpec' -NotePropertyValue (
                [pscustomobject]@{
                    'dtgwSpec' = [pscustomobject]@{
                        'vlan'                  = [string][INT]$vpcExtIpBlockVlanID
                        'gatewayCidr'           = $instanceObject.vpcExtIpBlockGatewayCidr
                        'externalIpBlockCidr'   = $instanceObject.vpcExtIpBlockCidr
                        'privateTgwIpBlockCidr' = "172.31.0.0/16"
                    }
                }
            )
            $nsxtObject[0] | Add-Member -NotePropertyName 'vnaSpec' -NotePropertyValue (
                [pscustomobject]@{
                    'vnaNodesSpec'             = @($instanceObject.vna.nodeAFqdn, $instanceObject.vna.nodeBFqdn)
                    'vnaManagementGatewayCidr' = $instanceObject.az1.rack1.network.mgmtVmGatewayCidr
                    'vnaManagementVlanId'      = [string][INT]$instanceObject.az1.rack1.network.mgmtVmVlanID
                }
            )
        }

        $vmnicObject = @()
        If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
        {
            $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-0"
            $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-1"
        }
        else
        {
            $uplink1Name = "uplink1"
            $uplink2Name = "uplink2"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[0]
            'vdsName' = $instanceObject.vsphereClusters[0].vds[0].vdsName
            'uplink' = $uplink1Name
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[1]
            'vdsName' = $instanceObject.vsphereClusters[0].vds[0].vdsName
            'uplink' = $uplink2Name
        }
        If ($instanceObject.vsphereClusters[0].vdsProfile -in "Storage Traffic Separation","NSX Traffic Separation")
        {
            If ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-1"
            }
            else
            {
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            }
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
                'vdsName' = $instanceObject.vsphereClusters[0].vds[1].vdsName
                'uplink' = $uplink1Name
            }
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
                'vdsName' = $instanceObject.vsphereClusters[0].vds[1].vdsName
                'uplink' = $uplink2Name
            }
        }
        If ($instanceObject.vsphereClusters[0].vdsProfile -eq "Storage Traffic and NSX Traffic Separation")
        {
            If ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-1"
            }
            else
            {
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            } 
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
                'vdsName' = $instanceObject.vsphereClusters[0].vds[1].vdsName
                'uplink' = $uplink1Name
            }
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
                'vdsName' = $instanceObject.vsphereClusters[0].vds[1].vdsName
                'uplink' = $uplink2Name
            }
            If ($instanceObject.vsphereClusters[0].vds[2].type -eq "VDS LAG")
            {
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[2].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[2].lagName)-1"
            }
            else
            {
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
            } 
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[2].pnics.split(",")[0]
                'vdsName' = $instanceObject.vsphereClusters[0].vds[2].vdsName
                'uplink' = $uplink1Name
            }
            $vmnicObject += [pscustomobject]@{
                'id'      = $instanceObject.vsphereClusters[0].vds[2].pnics.split(",")[1]
                'vdsName' = $instanceObject.vsphereClusters[0].vds[2].vdsName
                'uplink' = $uplink2Name
            }
        }

        $hostArray = @()
        $hostCounter = 0
        $maxClusterNodeCount = 64
        $rackArray = @(($instanceObject.az1 | Get-Member -type NoteProperty).name)
        Foreach ($rack in $rackArray)
        {
            $selectedHosts = @(0..$([INT]$instanceObject.rackInformation.computeHostsPerRack -1))
            <#If (-not $selectedHosts) {
                $selectedHosts = @(0..$([INT]$instanceObject.az1.$($rack).hosts.count -1))
            }#>
            Foreach ($selectedHost in $selectedHosts)
            {
                $hostnetworkObject = @()
                $hostnetworkObject += [pscustomobject]@{
                    'vmNics' = $vmnicObject
                }
                If ($instanceObject.rackinformation.multiRackResult -eq "Included")
                {
                    $hostnetworkObject | Add-Member -notepropertyName 'networkProfileName' -NotePropertyValue $instanceObject.az1.$($rack).network.networkProfileName
                }

                If (($componentInterrogationEnabled) -and (!$noHostFingerprints))
                {
                    $hostID = Get-VCFHostDetails -Status UNASSIGNED_USEABLE | Select-Object fqdn, id | Where-Object { $_.fqdn -eq $instanceObject.az1.$($rack).hosts[$selectedHost].fqdn }
                    If ($hostID)
                    {
                        LogMessage -Type INFO -Message "Obtaining Host ID from SDDC Manager for host $($instanceObject.az1.$($rack).hosts[$selectedHost].fqdn): Found"
                        $hostIdValue = $hostId.id
                    }
                    else
                    {
                        LogMessage -Type WARNING -Message "Obtaining Host ID from SDDC Manager for host $($instanceObject.az1.$($rack).hosts[$selectedHost].fqdn): Not found. Not adding to JSON File"
                        $hostIdValue = "None Found"
                    }
                }
                else
                {
                    $hostIdValue = "<--ENTER-SDDC-HOSTID-HERE-->"
                }
                If ($hostIdValue -ne "None Found")
                {
                    $newHost = [pscustomobject]@{
                        'id'                = "$hostIdValue"
                        'hostname'          = $instanceObject.az1.$($rack).hosts[$selectedHost].fqdn
                        'hostNetworkSpec'   = ($hostnetworkObject | Select-Object -Skip 0)
                    }
                    $hostArray += $newHost
                }
                $hostCounter++
            }
            
        }
        If ($hostCounter -gt $maxClusterNodeCount)
        {
            LogMessage -type ERROR -message "Your cluster configuration exceeds the maximum limit of $maxClusterNodeCount. Please adjust the total node count across racks and retry"
        }

        #work out portgroup configuration based on lag or not, by portgroup type
        $portgroupObject = @()
        
        #managment portgroup, always on vds1
        If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
        {
            $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[0].lagName)
            $teamingPolicy = "failover_explicit"
        }
        else
        {
            $activeUplinksArray = @()
            $activeUplinksArray += "uplink1"
            $activeUplinksArray += "uplink2"
            $teamingPolicy = "loadbalance_loadbased"
        }        
        $portgroupObject += [pscustomobject]@{
            'name'          = $instanceObject.vsphereClusters[0].portgroupNames.az1.mgmt
            'transportType' = "MANAGEMENT"
            'standByUplinks' = @()
            'teamingPolicy' = $teamingPolicy
            'activeUplinks' = $activeUplinksArray
        }

        #vmotion portgroup, always on vds1
        If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
        {
            $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[0].lagName) 
            $teamingPolicy = "failover_explicit"
        }
        else
        {
            $activeUplinksArray = @()
            $activeUplinksArray += "uplink1"
            $activeUplinksArray += "uplink2"
            $teamingPolicy = "loadbalance_loadbased"
        }   
        $portgroupObject += [pscustomobject]@{
            'name'          = $instanceObject.vsphereClusters[0].portgroupNames.az1.vmotion
            'transportType' = "VMOTION"
            'standByUplinks' = @()
            'teamingPolicy' = $teamingPolicy
            'activeUplinks' = $activeUplinksArray
        }

        #vsan portgroup, always on vds1 or vds2
        If ($instanceObject.vsphereClusters[0].vdsProfile -in "Default","NSX Traffic Separation")
        {
            #vsan is on first vds
            If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[0].lagName) 
                $teamingPolicy = "failover_explicit"
            }
            else
            {
                $activeUplinksArray = @()
                $activeUplinksArray += "uplink1"
                $activeUplinksArray += "uplink2"
                $teamingPolicy = "loadbalance_loadbased"
            }  
        }
        else
        {
            #vsan is on second vds
            If ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[1].lagName) 
                $teamingPolicy = "failover_explicit"
            }
            else
            {
                $activeUplinksArray = @()
                $activeUplinksArray += "uplink1"
                $activeUplinksArray += "uplink2"
                $teamingPolicy = "loadbalance_loadbased"
            }
        }
        $portgroupObject += [pscustomobject]@{
            'name'          = $instanceObject.vsphereClusters[0].portgroupNames.az1.vsan
            'transportType' = "VSAN"
            'standByUplinks' = @()
            'teamingPolicy' = $teamingPolicy
            'activeUplinks' = $activeUplinksArray
        }
        
        #vsan external portgroup. always on first vds, and must be in a multi-vds configuration
        If (($instanceObject.vsphereClusters[0].storageModel -eq "vSAN Storage Cluster") -and ($instanceObject.vsphereClusters[0].secondaryStorage -eq "vSAN Storage Client Network") -and ($instanceObject.vsphereClusters[0].vdsProfile -ne "Default"))
        {
            If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[0].lagName) 
                $teamingPolicy = "failover_explicit"
            }
            else
            {
                $activeUplinksArray = @()
                $activeUplinksArray += "uplink1"
                $activeUplinksArray += "uplink2"
                $teamingPolicy = "loadbalance_loadbased"
            }   
            $portgroupObject += [pscustomobject]@{
                'name'          = $instanceObject.vsphereClusters[0].portgroupNames.az1.vsanClient
                'transportType' = "VSAN_EXTERNAL"
                'standByUplinks' = @()
                'teamingPolicy' = $teamingPolicy
                'activeUplinks' = $activeUplinksArray
            }
        }
        
        $vdsMtu = $([INT]$instanceObject.vsphereClusters[0].vds[0].mtu)
        $overlayTransportZone = [pscustomobject]@{
            'name'          = "overlay-tz-$($selectedNSXManagerWorkloadObject.nsxtManager.hostname)"
            'transportType' = "OVERLAY"
        }
        
        $nsxtSwitchConfigObject = New-Object -type psobject
        If ($instanceObject.vsphereClusters[0].nsxOperationDefaultMode -eq "Selected")
        {
            $operationMode = "ENS_INTERRUPT"
        }
        else
        {
            If ($instanceObject.vsphereClusters[0].nsxOperationSelectedMode -eq "Standard")
            {
                $operationMode = "STANDARD"
            }
            elseif ($instanceObject.vsphereClusters[0].nsxOperationSelectedMode -eq "Enhanced Datapath Standard")
            {
                $operationMode = "ENS_INTERRUPT"
            }
            else 
            {
                $operationMode = "ENS"
            }
        }

        $vdsSpecObject = @()
        If ($instanceObject.vsphereClusters[0].vdsProfile -eq "Default")
        {
            ##### VDS 1 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-0"
                'transportType' = "VLAN"
            }
            $transportZoneArray = @()
            $transportZoneArray += $vlanTransportZone
            $transportZoneArray += $overlayTransportZone
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZoneArray
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode
            $vdsSpecObject += [pscustomobject]@{
                'name'         = $instanceObject.vsphereClusters[0].vds[0].vdsName
                'mtu' = $vdsMtu
                'portGroupSpecs' = $portgroupObject
                'nsxtSwitchConfig' = $nsxtSwitchConfigObject
            }
            If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[0].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[0].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[0].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[0].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[0].uplinkCount -as [INT]
                }
                $vdsSpecObject[0] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }
        }
        elseif ($instanceObject.vsphereClusters[0].vdsProfile -eq "Storage Traffic Separation")
        {
            ##### VDS 1 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-0"
                'transportType' = "VLAN"
            }
            $transportZoneArray = @()
            $transportZoneArray += $vlanTransportZone
            $transportZoneArray += $overlayTransportZone
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZoneArray
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode
            $vdsSpecObject += [pscustomobject]@{
                'name'         = $instanceObject.vsphereClusters[0].vds[0].vdsName
                'mtu' = $vdsMtu
                'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN_EXTERNAL"}
                'nsxtSwitchConfig' = $nsxtSwitchConfigObject
            }
            If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[0].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[0].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[0].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[0].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[0].uplinkCount -as [INT]
                }
                $vdsSpecObject[0] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }
            
            ##### VDS 2 #####
            $vdsSpecObject += [pscustomobject]@{
                'name'         = $instanceObject.vsphereClusters[0].vds[1].vdsName
                'mtu' = $vdsMtu
                'portGroupSpecs' = @($portgroupObject | Where-Object {$_.transportType -in "VSAN"})
            }
            If ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[1].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[1].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[1].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[1].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[1].uplinkCount -as [INT]
                }
                $vdsSpecObject[1] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }
        }
        elseif ($instanceObject.vsphereClusters[0].vdsProfile -eq "NSX Traffic Separation")
        {
            ##### VDS 1 #####
            $vdsSpecObject += [pscustomobject]@{
                'name'         = $instanceObject.vsphereClusters[0].vds[0].vdsName
                'mtu' = $vdsMtu
                'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN","VSAN_EXTERNAL"}
            }
            If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[0].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[0].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[0].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[0].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[0].uplinkCount -as [INT]
                }
                $vdsSpecObject[0] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }
            
            ##### VDS 2 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-0"
                'transportType' = "VLAN"
            }
            $transportZoneArray = @()
            $transportZoneArray += $vlanTransportZone
            $transportZoneArray += $overlayTransportZone
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZoneArray
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode
            $vdsSpecObject += [pscustomobject]@{
                'name'         = $instanceObject.vsphereClusters[0].vds[1].vdsName
                'mtu' = $vdsMtu
                'nsxtSwitchConfig' = $nsxtSwitchConfigObject
            }
            If ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[1].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[1].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[1].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[1].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[1].uplinkCount -as [INT]
                }
                $vdsSpecObject[1] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }
        }
        else
        {
            ##### VDS 1 #####
            $vdsSpecObject += [pscustomobject]@{
                'name'         = $instanceObject.vsphereClusters[0].vds[0].vdsName
                'mtu' = $vdsMtu
                'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN_EXTERNAL"}
            }
            If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[0].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[0].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[0].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[0].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[0].uplinkCount -as [INT]
                }
                $vdsSpecObject[0] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }

            ##### VDS 2 #####
            $vdsSpecObject += [pscustomobject]@{
                'name'         = $instanceObject.vsphereClusters[0].vds[1].vdsName
                'mtu' = $vdsMtu
                'portGroupSpecs' = @($portgroupObject | Where-Object {$_.transportType -in "VSAN"})
            }
            If ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[1].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[1].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[1].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[1].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[1].uplinkCount -as [INT]
                }
                $vdsSpecObject[1] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }

            ##### VDS 3 #####
            #Figure out nsxtSwitchConfig
            $nsxtSwitchConfigObject = New-Object -type psobject
            $vlanTransportZone = [pscustomobject]@{
                'name'          = "nsx-vlan-transportzone-0"
                'transportType' = "VLAN"
            }
            $transportZoneArray = @()
            $transportZoneArray += $vlanTransportZone
            $transportZoneArray += $overlayTransportZone
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZoneArray
            $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode
            $vdsSpecObject += [pscustomobject]@{
                'name'         = $instanceObject.vsphereClusters[0].vds[2].vdsName
                'mtu' = $vdsMtu
                'nsxtSwitchConfig' = $nsxtSwitchConfigObject
            }
            If ($instanceObject.vsphereClusters[0].vds[2].type -eq "VDS LAG")
            {
                $lagSpecsObject = @()
                $lagSpecsObject += [pscustomobject]@{
                    'name' = $instanceObject.vsphereClusters[0].vds[2].lagName
                    'lacpMode' = ($instanceObject.vsphereClusters[0].vds[2].lagMode).toUpper()
                    'loadBalancingMode' = (($instanceObject.vsphereClusters[0].vds[2].lagLoadBalancing).replace(" ","_")).toUpper()
                    'lacpTimeoutMode' = ($instanceObject.vsphereClusters[0].vds[2].lagTimeout).toUpper()
                    'uplinksCount' = $instanceObject.vsphereClusters[0].vds[2].uplinkCount -as [INT]
                }
                $vdsSpecObject[2] | Add-Member -notePropertyName 'lagSpecs' -notePropertyValue $lagSpecsObject
            }
        }

        If ($instanceObject.vsphereClusters[0].vdsProfile -in "NSX Traffic Separation")
        {
            $vdsNumber = 1
            $vdsName = $instanceObject.vsphereClusters[0].vds[1].vdsName
            If ($instanceObject.vsphereClusters[0].vds[1].type -eq "VDS LAG")
            {
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[1].lagName)-1"
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[1].lagName)
                $policy = "FAILOVER_ORDER"
            }
            else
            {
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
            }
        }
        elseIf ($instanceObject.vsphereClusters[0].vdsProfile -in "Storage Traffic and NSX Traffic Separation")
        {
            $vdsNumber = 2
            $vdsName = $instanceObject.vsphereClusters[0].vds[2].vdsName
            If ($instanceObject.vsphereClusters[0].vds[2].type -eq "VDS LAG")
            {
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[2].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[2].lagName)-1"
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[2].lagName)
                $policy = "FAILOVER_ORDER"
            }
            else
            {
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
            }
        }
        else
        {
            $vdsNumber = 0
            $vdsName = $instanceObject.vsphereClusters[0].vds[0].vdsName
            If ($instanceObject.vsphereClusters[0].vds[0].type -eq "VDS LAG")
            {
                $uplink1Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-0"
                $uplink2Name = "$($instanceObject.vsphereClusters[0].vds[0].lagName)-1"
                $activeUplinksArray = @($instanceObject.vsphereClusters[0].vds[0].lagName)
                $policy = "FAILOVER_ORDER"
            }
            else
            {
                $uplink1Name = "uplink1"
                $uplink2Name = "uplink2"
                $activeUplinksArray = @("uplink1","uplink2")
                $policy = "LOADBALANCE_SRCID"
            }
        }

        $vdsUplinkToNsxUplinkArray = @()
        If ($instanceObject.vsphereClusters[0].vds[$vdsNumber].type -eq "VDS LAG")
        {
            $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
                'nsxUplinkName' = $instanceObject.vsphereClusters[0].vds[$vdsNumber].lagName
                'vdsUplinkName' =$instanceObject.vsphereClusters[0].vds[$vdsNumber].lagName
            }    
        }
        else
        {
            $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
                'nsxUplinkName' = $uplink1Name
                'vdsUplinkName' = $uplink1Name
            }
            $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
                'nsxUplinkName' = $uplink2Name
                'vdsUplinkName' = $uplink2Name
            }    
        }

        $rackArray = @(($instanceObject.az1 | Get-Member -type NoteProperty).name)
        
        $networkProfilesArray = @()
        Foreach ($rack in $rackArray)
        {
            If ($instanceObject.az1.rack1.network.hostOverlayAddressing -eq "Static IP Pool")
            {
                $ipaddressPoolName = $instanceObject.az1.$($rack).network.hostIpAddressPoolName
            }
            else
            {
                $ipaddressPoolName = $null
            }
            $nsxtHostSwitchConfigs = @()
            $nsxtHostSwitchConfigs += [pscustomobject]@{
                'ipAddressPoolName' = $ipaddressPoolName
                'uplinkProfileName' = $instanceObject.az1.$($rack).network.uplinkProfileName
                'vdsName' = $vdsName
                'vdsUplinkToNsxUplink' = $vdsUplinkToNsxUplinkArray
            }
                            
            $rackNetworkProfile = New-Object -type psobject
            $rackNetworkProfile | Add-Member -NotePropertyName 'isDefault' -NotePropertyValue $(If ($networkProfilesArray.count -eq 0) {$true} else {$false})
            $rackNetworkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $instanceObject.az1.$($rack).network.networkProfileName
            $rackNetworkProfile | Add-Member -NotePropertyName 'nsxtHostSwitchConfigs' -NotePropertyValue $nsxtHostSwitchConfigs
            $networkProfilesArray += $rackNetworkProfile
        }

        If ($instanceObject.az1.rack1.network.hostOverlayAddressing -eq "Static IP Pool")
        {
            $ipAddressPoolsSpecArray = @()
            Foreach ($rack in $rackArray)
            {
                If ($instanceObject.az1.$($rack).network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
                {
                    $ipAddressPoolRangesArray = @()
                    $ipAddressPoolRangesArray += [pscustomobject]@{
                        'start' = $instanceObject.az1.$($rack).network.hostOverlayPoolStartIP
                        'end' = $instanceObject.az1.$($rack).network.hostOverlayPoolEndIP
                    }
                    
                    $subnetsArray = @()
                    $subnetsArray += [pscustomobject]@{
                        'cidr' = $instanceObject.az1.$($rack).network.hostOverlayCidr
                        'gateway' = $instanceObject.az1.$($rack).network.hostOverlayGw
                        'ipAddressPoolRanges' = $ipAddressPoolRangesArray
                    }
                }
                $ipAddressSpec = New-Object -type PSObject
                $ipAddressSpec | Add-Member -NotePropertyName 'name' -NotePropertyValue $instanceObject.az1.$($rack).network.hostIpAddressPoolName
                If ($instanceObject.az1.$($rack).network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
                {
                    $ipAddressSpec | Add-Member -NotePropertyName 'subnets' -NotePropertyValue $subnetsArray
                }
                $ipAddressPoolsSpecArray += $ipAddressSpec
            }
        }
        else
        {
            $ipAddressPoolsSpecArray = $null
        }

        $teamingsArray = @()
        $teamingsArray += [pscustomobject]@{
            'name' = "DEFAULT"
            'policy' = $policy
            'standByUplinks' = @()
            'activeUplinks' = $activeUplinksArray
        }

        $uplinkProfilesArray = @()
        If ($nsxVpcType -ne "VLAN backed VPC")
        {
            Foreach ($rack in $rackArray)
            {
                If ((($instanceObject.rackInformation.dedicatedEdgeClusters -eq $true ) -AND ($rack -ne $instanceObject.rackInformation.edgeRackFirst) -AND ($rack -ne $instanceObject.rackInformation.edgeRackSecond)) -OR ($instanceObject.rackInformation.dedicatedEdgeClusters -eq $false))
                {
                    $uplinkProfile = New-Object -type PSObject
                    $uplinkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $instanceObject.az1.$($rack).network.uplinkProfileName
                    $uplinkProfile | Add-Member -NotePropertyName 'transportVlan' -NotePropertyValue $([INT]($instanceObject.az1.$($rack).network.hostOverlayVlanID))
                    $uplinkProfile | Add-Member -NotePropertyName 'teamings' -NotePropertyValue $teamingsArray
                    $uplinkProfilesArray += $uplinkProfile
                }
            }
        }

        $nsxTClusterObject = @()
        $nsxClusterObject  = @()
        If ($nsxVpcType -eq "VLAN backed VPC")
        {
            $nsxTClusterObject += [pscustomobject]@{
                'overlayVtepSpec' = [pscustomobject]@{ 'vtepType' = 'NO_IP' }
            }
            $nsxClusterObject += [pscustomobject]@{
                'nsxTClusterSpec' = ($nsxTClusterObject | Select-Object -Skip 0)
            }
            $networkObject = @()
            $networkObject += [pscustomobject]@{
                'vdsSpecs'       = $vdsSpecObject
                'nsxClusterSpec' = ($nsxClusterObject | Select-Object -Skip 0)
            }
        }
        else
        {
            $nsxTClusterObject += [pscustomobject]@{
                'ipAddressPoolsSpec' = $ipAddressPoolsSpecArray
                'uplinkProfiles'     = $uplinkProfilesArray
            }
            $nsxClusterObject += [pscustomobject]@{
                'nsxTClusterSpec' = ($nsxTClusterObject | Select-Object -Skip 0)
            }
            $networkObject = @()
            $networkObject += [pscustomobject]@{
                'vdsSpecs'        = $vdsSpecObject
                'networkProfiles' = @($networkProfilesArray | Select-Object)
                'nsxClusterSpec'  = ($nsxClusterObject | Select-Object -Skip 0)
            }
        }

        If ($instanceObject.vsphereClusters[0].storageModel -eq "VSAN-ESA")
        {
            $ESAenabledtrueobject = @()
            $ESAenabledtrueobject  += [pscustomobject]@{
                'enabled' = "true"
            }                    
        }
        elseIf ($instanceObject.vsphereClusters[0].storageModel -eq "vSAN Storage Cluster")
        {
            $vsanMaxConfigObject = New-Object -type psobject
            If ($instanceObject.vsphereClusters[0].secondaryStorage -eq "vSAN Storage Client Network")
            {
                $vsanMaxConfigObject | Add-Member -NotePropertyName 'enableVsanExternalNetwork' -NotePropertyValue $true
            }
            else
            {
                $vsanMaxConfigObject | Add-Member -NotePropertyName 'enableVsanExternalNetwork' -NotePropertyValue $false
            }
            $vsanMaxConfigObject | Add-Member -NotePropertyName 'enableVsanMax' -NotePropertyValue $true
            $ESAenabledtrueobject = @()
            $ESAenabledtrueobject  += [pscustomobject]@{
                'enabled' = "true"
                'vsanMaxConfig' = $vsanMaxConfigObject
            }  
        }
        elseIf ($instanceObject.vsphereClusters[0].storageModel -eq "VSAN-OSA")
        {
            $ESAenabledtrueobject = @()
            $ESAenabledtrueobject  += [pscustomobject]@{
                'enabled' = "false"
            } 
        }

        If ($instanceObject.vsphereClusters[0].vsanDIT -eq "Selected")
        {
            $DITAenabledobject = [pscustomobject]@{
                'enable' = $true
                'rekeyInterval' = $instanceObject.vsphereClusters[0].vsanRekey
            }
        }
        else
        {
            $DITAenabledobject = [pscustomobject]@{
                'enable' = $false
                'rekeyInterval' = $null
            }
        }
        $vsanDatastoreObject = @()
        If ($instanceObject.vsphereClusters[0].storageModel -in "VSAN-ESA","vSAN Storage Cluster")
        {
            $vsanDatastoreObject += [pscustomobject]@{
            'datastoreName'      = $instanceObject.vsphereClusters[0].vsanDatastore
            'esaConfig' =  ($ESAenabledtrueobject | Select-Object -Skip 0)
            }
        }
        elseIf ($instanceObject.vsphereClusters[0].storageModel -eq "VSAN-OSA") 
        {
            $vsanDatastoreObject += [pscustomobject]@{
            'failuresToTolerate' = "1"
            'datastoreName'      = $instanceObject.vsphereClusters[0].vsanDatastore
            }
        }
        If ($instanceObject.version -notlike "9.0*")
        {
            $ditobject = new-object -type pscustomobject
            $ditobject | Add-Member -NotePropertyName 'dataInTransitConfig' -NotePropertyValue $DITAenabledobject
            $vsanDatastoreObject | Add-Member -NotePropertyName 'encryptionConfig' -NotePropertyValue $ditobject
        }
        
        $vsanObject = @()
        $vsanObject += [pscustomobject]@{
            'vsanDatastoreSpec' = ($vsanDatastoreObject | Select-Object -Skip 0)
        }

        $clusterObject = @()
        $clusterObject += [pscustomobject]@{
            'name'        = $instanceObject.vsphereClusters[0].clusterName
            'hostSpecs'     = $hostArray
            'datastoreSpec' = ($vsanObject | Select-Object -Skip 0)
            'networkSpec'   = ($networkObject | Select-Object -Skip 0)
        }

        If ($instanceObject.vsphereClusters[0].vlcmModel -eq "Images") 
        {
            If ($componentInterrogationEnabled)
            {
                LogMessage -Type INFO -Message "Obtaining Cluster Image Personality ID from SDDC Manager"
                $clusterImageId = (Get-VCFPersonalityDetails | Where-Object { $_.personalityName -eq $instanceObject.vsphereClusters[0].imageName }).personalityId
            }
            else
            {
                $clusterImageId = "<--ENTER-SDDC-PERSONALITY-NAME-HERE-->"
            }
            $clusterObject[0] | Add-Member -NotePropertyName 'clusterImageId' -NotePropertyValue $clusterImageId
        }
        If ($iaasChosen -eq "Include" -and $instanceObject.version -notlike "9.0*")
        {
            $svcCidr  = $instanceObject.vsphereClusters[0].supervisorActivationSpec.serviceCidr.Split("/")
            $cpRange  = $instanceObject.vsphereClusters[0].supervisorActivationSpec.controlPlaneRange.Split("-")
            $dnsArray = @($instanceObject.vsphereClusters[0].supervisorActivationSpec.dns.Split(",").Trim())
            $ntpArray = @($instanceObject.vsphereClusters[0].supervisorActivationSpec.ntp.Split(",").Trim())
            $mgmtNet  = Get-NetworkDetailsFromGateway -gatewayCidr $instanceObject.az1.rack1.network.mgmtVmGatewayCidr

            $vpcNetworkObject = @()
            $vpcNetworkObject += [pscustomobject]@{
                'dnsServers' = $dnsArray
                'ntpServers' = $ntpArray
            }
            If ($nsxVpcType -ne "VLAN backed VPC" -and $connectivity -eq "Distributed Connectivity")
            {
                $privCidr = $instanceObject.vsphereClusters[0].supervisorActivationSpec.privateTgwCidr.Split("/")
                $vpcNetworkObject[0] | Add-Member -NotePropertyName 'privateCidr' -NotePropertyValue (
                    [pscustomobject]@{ 'address' = $privCidr[0]; 'prefix' = [INT]$privCidr[1] }
                )
            }
            $supervisorActivationObject = @()
            $supervisorActivationObject += [pscustomobject]@{
                'supervisorName' = $instanceObject.vsphereClusters[0].supervisorActivationSpec.name
                'serviceCidr'    = [pscustomobject]@{ 'address' = $svcCidr[0]; 'prefix' = [INT]$svcCidr[1] }
                'zoneName'       = $instanceObject.vsphereClusters[0].supervisorActivationSpec.zoneName
                'managementNetwork' = [pscustomobject]@{
                    'details' = [pscustomobject]@{
                        'vlanId'  = [string][INT]$instanceObject.az1.rack1.network.mgmtVmVlanID
                        'gateway' = $mgmtNet.gw
                        'netMask' = $mgmtNet.netmask
                        'vdsName' = $instanceObject.vsphereClusters[0].vds[0].vdsName
                    }
                    'controlPlaneIpRange' = [pscustomobject]@{
                        'startIpAddress' = $cpRange[0]
                        'endIpAddress'   = $cpRange[1]
                    }
                }
                'vpcNetwork' = ($vpcNetworkObject | Select-Object -Skip 0)
            }
            $clusterObject[0] | Add-Member -NotePropertyName 'supervisorActivationSpec' -NotePropertyValue ($supervisorActivationObject | Select-Object -Skip 0)
        }

        $computeObject = @()
        $computeObject += [pscustomobject]@{
            'clusterSpecs' = $clusterObject
        }

        $vcenterNetworkObject = @()
        $vcenterNetworkObject += [pscustomobject]@{
            'ipAddress'  = $instanceObject.vcenterServer.ipAddress
            'dnsName'    = $instanceObject.vcenterServer.fqdn
        }

        $vcenterObject = @()
        $vcenterObject += [pscustomobject]@{
            'name'             = $instanceObject.vcenterServer.hostname
            'networkDetailsSpec' = ($vcenterNetworkObject | Select-Object -Skip 0)
            'rootPassword'     = $($instanceObject.vcenterServer.rootPassword)
            'datacenterName'   = $instanceObject.vcenterServer.datacenter
            'vmSize'   = $instanceObject.vcenterServer.vcenterSize
            }

        If ($instanceObject.vcenterServer.vcenterSize -eq "large")
        {
            $vcenterObject[0] | Add-Member -notepropertyName 'storageSize' -NotePropertyValue "lstorage"
        }
        elseif ($instanceObject.vcenterServer.vcenterSize -eq "xlarge")
        {
            $vcenterObject[0] | Add-Member -notepropertyName 'storageSize' -NotePropertyValue "xlstorage"
        }

        $ssoDomainSpecObject = @()
        $ssoDomainSpecObject += [pscustomobject]@{
            'ssoDomainName' = $instanceObject.sso.domain
            'ssoDomainPassword' = $instanceObject.sso.adminPassword
        }

        $workloadDomainObject = @()
        $workloadDomainObject += [pscustomobject]@{
            'domainName' = $instanceObject.domainName
            'vcenterSpec'  = ($vcenterObject | Select-Object -Skip 0)
            'computeSpec'  = ($computeObject | Select-Object -Skip 0)
            'nsxTSpec'     = ($nsxtObject | Select-Object -Skip 0)
        }

        $workloadDomainObject[0] | Add-Member -NotePropertyName 'ssoDomainSpec' -NotePropertyValue ($ssoDomainSpecObject | Select-Object -Skip 0)
        $workloadDomainObject[0] | Add-Member -NotePropertyName 'deployWithoutLicenseKeys' -NotePropertyValue "true"

        $outputFileName = If ($targetFilePath) {
            $targetFilePath
        } else {
            "workloadDomainSpec-$($instanceObject.domainName).json"
        }
        LogMessage -Type INFO -Message "Exporting the Workload Domain JSON to $outputFileName"
        $workloadDomainObject | ConvertTo-Json -Depth 12 | Out-File -Encoding UTF8 -FilePath $outputFileName
        LogMessage -Type NOTE -Message "Completed the Process of Generating the Workload Domain JSON"
    }
    Catch 
    {
        catchWriter -object $_
    }
}
#EndRegion Domain JSON Files

#Region Network Pools Functions
Function New-NetworkPoolJsonFile 
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$instanceObject
        )

    Try {
        LogMessage -type INFO -message "Generating Required Network Pool JSON files"      
        $selectedRackArray = @(($instanceObject.az1 | Get-Member -type NoteProperty).name)
        Foreach ($rack in $selectedRackArray)
        {
            Foreach ($az in "az1","az2")
            {
                If ($instanceObject.$($az).$($rack).network.reuseExistingVcfNetworkPool -in "Exclude","Create a new VCF Network Pool")
                {
                    $networkObject = @()

                    $vmotionMtu = $instanceObject.$($az).$($rack).network.vmotionMtu -as [string]                    
                    $vmotionIpPoolObject = @()
                    $vmotionIpPoolObject += [pscustomobject]@{
                        'start' = $instanceObject.$($az).$($rack).network.vmotionPoolStartIP
                        'end'   = $instanceObject.$($az).$($rack).network.vmotionPoolEndIP
                    }       
                    $networkObject += [pscustomobject]@{
                        'type'    = "VMOTION"
                        'vlanId'  = $instanceObject.$($az).$($rack).network.vmotionVlanID -as [string]
                        'mtu'     = $vmotionMtu
                        'subnet'  = $instanceObject.$($az).$($rack).network.vmotionNetwork
                        'mask'    = $instanceObject.$($az).$($rack).network.vmotionNetmask
                        'gateway' = $instanceObject.$($az).$($rack).network.vmotionGw
                        'ipPools'   = $vmotionIpPoolObject
                    }

                    If ($instanceObject.vsphereClusters[0].storageModel -eq "vSAN Storage Cluster")
                    {
                        $vsanStorageClusterMtu = $instanceObject.$($az).$($rack).network.vsanStorageClusterMtu -as [string]
                        $vsanStorageClusterIpPoolObject = @()
                        $vsanStorageClusterIpPoolObject += [pscustomobject]@{
                            'start' = $instanceObject.$($az).$($rack).network.vsanStorageClusterPoolStartIP
                            'end'   = $instanceObject.$($az).$($rack).network.vsanStorageClusterPoolEndIP
                        }
                        $networkObject += [pscustomobject]@{
                            'type'    = "VSAN"
                            'vlanId'  = $instanceObject.$($az).$($rack).network.vsanStorageClusterVlanID -as [string]
                            'mtu'     = $vsanStorageClusterMtu
                            'subnet'  = $instanceObject.$($az).$($rack).network.vsanStorageClusterNetwork
                            'mask'    = $instanceObject.$($az).$($rack).network.vsanStorageClusterNetmask
                            'gateway' = $instanceObject.$($az).$($rack).network.vsanStorageClusterGw
                            'ipPools'   = $vsanStorageClusterIpPoolObject
                        }
                    }
                    else 
                    {
                        $vsanMtu = $instanceObject.$($az).$($rack).network.vsanMtu -as [string]
                        $vsanIpPoolObject = @()
                        $vsanIpPoolObject += [pscustomobject]@{
                            'start' = $instanceObject.$($az).$($rack).network.vsanPoolStartIP
                            'end'   = $instanceObject.$($az).$($rack).network.vsanPoolEndIP
                        }
                        $networkObject += [pscustomobject]@{
                            'type'    = "VSAN"
                            'vlanId'  = $instanceObject.$($az).$($rack).network.vsanVlanID -as [string]
                            'mtu'     = $vsanMtu
                            'subnet'  = $instanceObject.$($az).$($rack).network.vsanNetwork
                            'mask'    = $instanceObject.$($az).$($rack).network.vsanNetmask
                            'gateway' = $instanceObject.$($az).$($rack).network.vsanGw
                            'ipPools'   = $vsanIpPoolObject
                        }
                    }
                    
                    If (($instanceObject.vsphereClusters[0].storageModel -eq "vSAN Storage Cluster") -and ($instanceObject.vsphereClusters[0].secondaryStorage -eq "vSAN Storage Client Network"))
                    {
                        $secondaryStorageMtu = $instanceObject.$($az).$($rack).network.secondaryStorageMtu -as [string]
                        $secondaryStorageIpPoolObject = @()
                        $secondaryStorageIpPoolObject += [pscustomobject]@{
                            'start' = $instanceObject.$($az).$($rack).network.secondaryStoragePoolStartIp
                            'end'   = $instanceObject.$($az).$($rack).network.secondaryStoragePoolEndIp
                        }   
                        $networkObject += [pscustomobject]@{
                            'type'    = "VSAN_EXTERNAL"
                            'vlanId'  = $instanceObject.$($az).$($rack).network.secondaryStorageVlanID
                            'mtu'     = $secondaryStorageMtu
                            'subnet'  = $instanceObject.$($az).$($rack).network.secondaryStorageNetwork
                            'mask'    = $instanceObject.$($az).$($rack).network.secondaryStorageNetmask
                            'gateway' = $instanceObject.$($az).$($rack).network.secondaryStorageGw
                            'ipPools'   = $secondaryStorageIpPoolObject
                        }
                    }
            
                    $networkPoolObject = @()
                    $networkPoolObject += [pscustomobject]@{
                        'name'   = $instanceObject.$($az).$($rack).network.vcfNetworkPoolName
                        'networks' = $networkObject
                    }
        
                    LogMessage -Type INFO -Message "Exporting Network Pool JSON to networkPoolSpec-$($instanceObject.$($az).$($rack).network.vcfNetworkPoolName).json"
                    $networkPoolObject | ConvertTo-Json -Depth 4 | Out-File -Encoding UTF8 -FilePath "networkPoolSpec-$($instanceObject.$($az).$($rack).network.vcfNetworkPoolName).json"                
                }
            }
        }
        LogMessage -Type NOTE -Message "Completed the Process of Generating the Workload Domain Network Pool JSON(s)"
    }
    Catch {
        catchWriter -object $_
    }
}
#EndRegion Network Pools Functions

#Region Cluster JSON Files
Function New-L2vSphereClusterJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$clusterObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )
    If (!$userPromptBypass)
    {
        Do
        {
            If ($clusterObject.determinedClusterConfig -eq "Single-Rack Compute Only")
            {
                LogMessage -Type QUESTION -Message "Do you wish to retrieve Domain, Host, Image and Datastore IDs from SDDC Manager/vCenter? (Y/N): " -skipnewline
            }
            else
            {
                LogMessage -Type QUESTION -Message "Do you wish to retrieve Domain, Host and Image IDs from SDDC Manager? (Y/N): " -skipnewline
            }
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }
    else
    {
        $sddcMgrFqdn = $clusterObject.sddcManager.fqdn
        $sddcMgrUser = $clusterObject.sddcManager.adminUser
        $decodedPassword = $clusterObject.sddcManager.adminPassword
        $vCenterFqdn = $clusterObject.vcenterServer.fqdn
        $vCenterAdminUser = $clusterObject.vcenterServer.adminUser
        $decodedVcenterPassword = $clusterObject.vcenterServer.adminPassword
    }
    If ($componentInterrogationEnabled)
    {
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "SDDC Manager FQDN: " -skipnewline
                $sddcMgrFqdn = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator: " -skipnewline
                $sddcMgrUser = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator password: " -skipnewline
                $adminPassword = Read-Host -AsSecureString
                $decodedPassword = New-DecodedPassword -securePassword $adminPassword
                New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
                If (!($accessToken))
                {
                    LogMessage -type ERROR -message "Failed to connect to $sddcMgrFqdn. Please check details and try again"
                }
            } Until ($accessToken)
            If ($clusterObject.determinedClusterConfig -eq "Single-Rack Compute Only")
            {
                Do
                {
                    LogMessage -type INFO -message "vCenter FQDN: " -skipnewline
                    $vCenterFqdn = Read-Host
                    LogMessage -type INFO -message "vCenter Administrator: " -skipnewline
                    $vCenterAdminUser = Read-Host
                    LogMessage -type INFO -message "vCenter Administrator password: " -skipnewline
                    $vCenterPassword = Read-Host -AsSecureString
                    $decodedVcenterPassword = New-DecodedPassword -securePassword $vCenterPassword
                    Try
                    {
                        $vCenterConnection = Connect-VCFJsonGeneratorVCenter -Server $vCenterFQDN -User $vCenterAdminUser -Password $decodedvCenterPassword
                    }
                    Catch [System.Security.Authentication.AuthenticationException]
                    {
                        Return
                    }
                    If (!($vCenterConnection))
                    {
                        LogMessage -type ERROR -message "Failed to connect to successfully read information from $vCenterFqdn. Please check details and try again"
                    }
                } Until ($vCenterConnection)
            }
        }
        else
        {
            New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
            If ($clusterObject.determinedClusterConfig -eq "Single-Rack Compute Only")
            {
                $vCenterConnection = Connect-VCFJsonGeneratorVCenter -Server $vCenterFqdn -User $vCenterAdminUser -Password $decodedVcenterPassword
            }
        }
    }
    
    $rack = "rack1"

    $vmnicObject = @()
    $vmnicObject += [pscustomobject]@{
        'id'      = $clusterObject.vsphereClusters[0].vds[0].pnics.split(",")[0]
        'vdsName' = $clusterObject.vsphereClusters[0].vds[0].vdsName
        'uplink' = "uplink1"
    }
    $vmnicObject += [pscustomobject]@{
        'id'      = $clusterObject.vsphereClusters[0].vds[0].pnics.split(",")[1]
        'vdsName' = $clusterObject.vsphereClusters[0].vds[0].vdsName
        'uplink' = "uplink2"
    }
    If ($clusterObject.vsphereClusters[0].vdsProfile -in "Storage Traffic Separation","NSX Traffic Separation")
    {
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink2"
        }
    }
    If ($clusterObject.vsphereClusters[0].vdsProfile -eq "Storage Traffic and NSX Traffic Separation")
    {
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink2"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[2].pnics.split(",")[0]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[2].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[2].pnics.split(",")[1]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[2].vdsName
            'uplink' = "uplink2"
        }
    }     

    $hostArray = @()
    $hostCounter = 0
    #$selectedHosts = @(0..$([INT]$clusterObject.az1.$($rack).hosts.count -1))

    Foreach ($selectedHost in $clusterObject.az1.$($rack).hosts)
    {
        If ($componentInterrogationEnabled)
        {
            $hostID = Get-VCFHostDetails -Status UNASSIGNED_USEABLE | Select-Object fqdn, id | Where-Object { $_.fqdn -eq $selectedHost.fqdn }
            If ($hostID)
            {
                LogMessage -Type INFO -Message "Obtaining Host ID from SDDC Manager for host $($selectedHost.fqdn): Found"
                $hostIdValue = $hostId.id
            }
            else
            {
                LogMessage -Type WARNING -Message "Obtaining Host ID from SDDC Manager for host $($selectedHost.fqdn): Not found. Not adding to JSON File"
                $hostIdValue = "None Found"
            }
        }
        else
        {
            $hostIdValue = "<--ENTER-SDDC-HOSTID-HERE-->"
        }
        
        $hostnetworkObject = @()
        $hostnetworkObject += [pscustomobject]@{
            'vmNics' = $vmnicObject
        }
        If ($hostIdValue -ne "None Found")
        {
            $newHost = [pscustomobject]@{
                'id'                = $hostIdValue
                'hostname'          = $selectedHost.fqdn
                'hostNetworkSpec'   = ($hostnetworkObject | Select-Object -Skip 0)
            }
            $hostArray += $newHost
        }
        $hostCounter++
    }


    If ($clusterObject.vsphereClusters[0].vsanDIT -eq "Selected")
    {
        $DITAenabledobject = [pscustomobject]@{
            'enable' = $true
            'rekeyInterval' = $clusterObject.vsphereClusters[0].vsanRekey
        }
    }
    else
    {
        $DITAenabledobject = [pscustomobject]@{
            'enable' = $false
            'rekeyInterval' = $null
        }
    }

    If ($clusterObject.vsphereClusters[0].storageModel -eq "VSAN-ESA")
    {
        $ESAenabledtrueobject = @()
        $ESAenabledtrueobject  += [pscustomobject]@{
            'enabled' = "true"
        }                    
    }
    elseIf ($clusterObject.vsphereClusters[0].storageModel -eq "vSAN Storage Cluster")
    {
        $vsanMaxConfigObject = New-Object -type psobject
        If ($clusterObject.vsphereClusters[0].secondaryStorage -eq "vSAN Storage Client Network")
        {
            $vsanMaxConfigObject | Add-Member -NotePropertyName 'enableVsanExternalNetwork' -NotePropertyValue $true
        }
        else
        {
            $vsanMaxConfigObject | Add-Member -NotePropertyName 'enableVsanExternalNetwork' -NotePropertyValue $false
        }
        $vsanMaxConfigObject | Add-Member -NotePropertyName 'enableVsanMax' -NotePropertyValue $true
        $ESAenabledtrueobject = @()
        $ESAenabledtrueobject  += [pscustomobject]@{
            'enabled' = "true"
            'vsanMaxConfig' = $vsanMaxConfigObject
        }  
    }
    elseIf ($clusterObject.vsphereClusters[0].storageModel -eq "VSAN-OSA")
    {
        $ESAenabledtrueobject = @()
        $ESAenabledtrueobject  += [pscustomobject]@{
            'enabled' = "false"
        } 
    }

    If ($clusterObject.determinedClusterConfig -eq "Single-Rack Compute Only")
    {
        If ($componentInterrogationEnabled)
        {
            $datastoreUuid = (Get-Datastore -name $clusterObject.vsphereClusters[0].vsanDatastore).ExtensionData.info.ContainerId
        }
        else
        {
            $datastoreUuid = '<-- ENTER UUID OF REMOTE DATASTORE HERE -->'
        }
        $vsanRemoteDatastoreObject = @()
        $vsanRemoteDatastoreObject += [pscustomobject]@{
            'datastoreUuid'      = $datastoreUuid
        }

        $vsanRemoteDatastoreSpecArray = @()
        $vsanRemoteDatastoreSpecArray += $vsanRemoteDatastoreObject

        $vsanRemoteDatastoreClusterSpecObject = New-Object -type psobject
        $vsanRemoteDatastoreClusterSpecObject | Add-Member -NotePropertyName 'vsanRemoteDatastoreSpec' -NotePropertyValue $vsanRemoteDatastoreSpecArray

        $vsanObject = @()
        $vsanObject += [pscustomobject]@{
            'vsanRemoteDatastoreClusterSpec' = $vsanRemoteDatastoreClusterSpecObject
        }
    }
    else
    {
        $vsanDatastoreObject = @()
        If ($clusterObject.vsphereClusters[0].storageModel -in "VSAN-ESA","vSAN Storage Cluster")
        {
            $vsanDatastoreObject += [pscustomobject]@{
            'datastoreName'      = $clusterObject.vsphereClusters[0].vsanDatastore
            'esaConfig' =  ($ESAenabledtrueobject | Select-Object -Skip 0)
            }
        }
        elseIf ($clusterObject.vsphereClusters[0].storageModel -eq "VSAN-OSA") 
        {
            $vsanDatastoreObject += [pscustomobject]@{
            'failuresToTolerate' = "1"
            'datastoreName'      = $clusterObject.vsphereClusters[0].vsanDatastore
            }
        }
       If ($clusterObject.version -notlike "9.0*") {
        $ditobject = new-object -type pscustomobject
        $ditobject | Add-Member -NotePropertyName 'dataInTransitConfig' -NotePropertyValue $DITAenabledobject
        $vsanDatastoreObject | Add-Member -NotePropertyName 'encryptionConfig' -NotePropertyValue $ditobject
       }
    
        $vsanObject = @()
        $vsanObject += [pscustomobject]@{
            'vsanDatastoreSpec' = ($vsanDatastoreObject | Select-Object -Skip 0)
        }
    }

    $activeUplinksArray = @()
    $activeUplinksArray += "uplink1"
    $activeUplinksArray += "uplink2"

    $portgroupObject = @()
    $portgroupObject += [pscustomobject]@{
        'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.mgmt
        'transportType' = "MANAGEMENT"
        'standByUplinks' = @()
        'teamingPolicy' = "loadbalance_loadbased"
        'activeUplinks' = $activeUplinksArray
    }
    $portgroupObject += [pscustomobject]@{
        'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.vmotion
        'transportType' = "VMOTION"
        'standByUplinks' = @()
        'teamingPolicy' = "loadbalance_loadbased"
        'activeUplinks' = $activeUplinksArray
    }
    $portgroupObject += [pscustomobject]@{
        'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.vsan
        'transportType' = "VSAN"
        'standByUplinks' = @()
        'teamingPolicy' = "loadbalance_loadbased"
        'activeUplinks' = $activeUplinksArray
    }
    If (($clusterObject.vsphereClusters[0].storageModel -eq "vSAN Storage Cluster") -and ($clusterObject.vsphereClusters[0].secondaryStorage -eq "vSAN Storage Client Network") -and ($clusterObject.vsphereClusters[0].vdsProfile -ne "Default"))
    {
        $portgroupObject += [pscustomobject]@{
            'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.vsanClient
            'transportType' = "VSAN_EXTERNAL"
            'standByUplinks' = @()
            'teamingPolicy' = "loadbalance_loadbased"
            'activeUplinks' = $activeUplinksArray
        }
    }

    $vdsMtu = $clusterObject.vsphereClusters[0].vds[0].mtu -as [string]
    
    $transportZoneArray = @()
    $transportZoneArray += [pscustomobject]@{
        'name'          = "nsx-vlan-transportzone"
        'transportType' = "VLAN"
    }
    $transportZoneArray += [pscustomobject]@{
        'name'          = "overlay-tz-$($clusterObject.tzName)"
        'transportType' = "OVERLAY"
    }
    
    $nsxtSwitchConfigObject = New-Object -type psobject
    If ($clusterObject.vsphereClusters[0].nsxOperationDefaultMode -eq "Selected")
    {
        $operationMode = "ENS_INTERRUPT"
    }
    else
    {
        If ($clusterObject.vsphereClusters[0].nsxOperationSelectedMode -eq "Standard")
        {
            $operationMode = "STANDARD"
        }
        elseif ($clusterObject.vsphereClusters[0].nsxOperationSelectedMode -eq "Enhanced Datapath Standard")
        {
            $operationMode = "ENS_INTERRUPT"
        }
        else 
        {
            $operationMode = "ENS"
        }
    }
    $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode
    $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZoneArray
        
    $vdsObject = @()
    If ($clusterObject.vsphereClusters[0].vdsProfile -eq "Default")
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
    }
    elseif ($clusterObject.vsphereClusters[0].vdsProfile -eq "Storage Traffic Separation")
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN_EXTERNAL"}
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = @($portgroupObject | Where-Object {$_.transportType -in "VSAN"})
        }
    }
    elseif ($clusterObject.vsphereClusters[0].vdsProfile -eq "NSX Traffic Separation")
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN","VSAN_EXTERNAL"}
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'mtu' = $vdsMtu
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
    }
    else
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN_EXTERNAL"}
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = @($portgroupObject | Where-Object {$_.transportType -in "VSAN"})
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[2].vdsName
            'mtu' = $vdsMtu
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
    }

    #uplink profiles
    $teamingsArray = @()
    $teamingsArray += [pscustomobject]@{
        'name' = "DEFAULT"
        'policy' = "LOADBALANCE_SRCID"
        'standByUplinks' = @()
        'activeUplinks' = $activeUplinksArray
    }

    $newNetworkProfileName = $clusterObject.az1.$($rack).network.networkProfileName
    
    If ($clusterObject.az1.$($rack).network.hostOverlayAddressing -eq "Static IP Pool")
    {
        $newHostPoolName = $clusterObject.az1.$($rack).network.hostIpAddressPoolName
    }
    else
    {
        $newHostPoolName = $null
    }
    $newUplinkProfileName = $clusterObject.az1.$($rack).network.uplinkProfileName
    $newHostPoolStartIp = $clusterObject.az1.$($rack).network.hostOverlayPoolStartIP
    $newHostPoolEndIp = $clusterObject.az1.$($rack).network.hostOverlayPoolEndIP

    $uplinkProfilesArray = @()
    
    $uplinkProfile = New-Object -type PSObject
    $uplinkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $newUplinkProfileName
    $uplinkProfile | Add-Member -NotePropertyName 'transportVlan' -NotePropertyValue $([INT]($clusterObject.az1.$($rack).network.hostOverlayVlanID))
    $uplinkProfile | Add-Member -NotePropertyName 'teamings' -NotePropertyValue $teamingsArray
    $uplinkProfilesArray += $uplinkProfile

    #ipAddressPoolsSpec
    $ipAddressPoolsSpecArray = @()    
    $ipAddressPoolRangesArray = @()

    If ($clusterObject.az1.$($rack).network.hostOverlayAddressing -eq "Static IP Pool")
    {
        If ($clusterObject.az1.$($rack).network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
        {
            $ipAddressPoolRangesArray += [pscustomobject]@{
                'start' = $newHostPoolStartIp
                'end' = $newHostPoolEndIp
            }
        
            $subnetsArray = @()
            $subnetsArray += [pscustomobject]@{
                'cidr' = $clusterObject.az1.$($rack).network.hostOverlayCidr
                'gateway' = $clusterObject.az1.$($rack).network.hostOverlayGw
                'ipAddressPoolRanges' = $ipAddressPoolRangesArray
            }
        }

        $ipAddressSpec = New-Object -type PSObject
        $ipAddressSpec | Add-Member -NotePropertyName 'name' -NotePropertyValue $newHostPoolName
        If ($clusterObject.az1.$($rack).network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
        {
            $ipAddressSpec | Add-Member -NotePropertyName 'subnets' -NotePropertyValue $subnetsArray
        }

        $ipAddressPoolsSpecArray += $ipAddressSpec
    }
    else
    {
        $ipAddressPoolsSpecArray = $null
    }
    
    $nsxTClusterObject = @()
    $nsxTClusterObject += [pscustomobject]@{
        'ipAddressPoolsSpec' = $ipAddressPoolsSpecArray
        'uplinkProfiles' = $uplinkProfilesArray
    }   

    $nsxClusterObject = @()
    $nsxClusterObject += [pscustomobject]@{
        'nsxTClusterSpec' = ($nsxTClusterObject | Select-Object -Skip 0)
    }

    $vdsUplinkToNsxUplinkArray = @()
    $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
        'nsxUplinkName' = "uplink1"
        'vdsUplinkName' = "uplink1"
    }
    $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
        'nsxUplinkName' = "uplink2"
        'vdsUplinkName' = "uplink2"
    }

    If ($clusterObject.vsphereClusters[0].vdsProfile -in "NSX Traffic Separation")
    {
        $vdsName = $clusterObject.vsphereClusters[0].vds[1].vdsName
    }
    elseIf ($clusterObject.vsphereClusters[0].vdsProfile -in "Storage Traffic and NSX Traffic Separation")
    {
        $vdsName = $clusterObject.vsphereClusters[0].vds[2].vdsName
    }
    else
    {
        $vdsName = $clusterObject.vsphereClusters[0].vds[0].vdsName
    }

    $nsxtHostSwitchConfigs = @()
    $nsxtHostSwitchConfigs += [pscustomobject]@{
        'ipAddressPoolName' = $newHostPoolName
        'uplinkProfileName' = $newUplinkProfileName
        'vdsName' = $vdsName
        'vdsUplinkToNsxUplink' = $vdsUplinkToNsxUplinkArray
    }

    $networkProfilesArray = @()
    $rackNetworkProfile = New-Object -type psobject
    $rackNetworkProfile | Add-Member -NotePropertyName 'isDefault' -NotePropertyValue $(If ($networkProfilesArray.count -eq 0) {$true} else {$false})
    $rackNetworkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $newNetworkProfileName
    $rackNetworkProfile | Add-Member -NotePropertyName 'nsxtHostSwitchConfigs' -NotePropertyValue $nsxtHostSwitchConfigs
    $networkProfilesArray += $rackNetworkProfile  

    $networkObject = @()
    $networkObject += [pscustomobject]@{
        'vdsSpecs'       = $vdsObject
        'nsxClusterSpec' = ($nsxClusterObject | Select-Object -Skip 0)
        'networkProfiles' = $networkProfilesArray
    }

    $clusterSpecObject = @()
    $clusterSpecObject += [pscustomobject]@{
        'name'        = $clusterObject.vsphereClusters[0].clusterName
        'hostSpecs'     = $hostArray
        'datastoreSpec' = ($vsanObject | Select-Object -Skip 0)
        'networkSpec'   = ($networkObject | Select-Object -Skip 0)
    }
    
    If ($clusterObject.vsphereClusters[0].vlcmModel -eq "Images") 
    {
        If ($componentInterrogationEnabled)
        {
            LogMessage -Type INFO -Message "Obtaining Cluster Image Personality ID from SDDC Manager"
            $clusterImageId = (Get-VCFPersonalityDetails | Where-Object { $_.personalityName -eq $clusterObject.vsphereClusters[0].imageName }).personalityId
        }
        else
        {
            $clusterImageId = "<--ENTER-SDDC-PERSONALITY-NAME-HERE-->"
        }
        $clusterSpecObject[0] | Add-Member -NotePropertyName 'clusterImageId' -NotePropertyValue $clusterImageId
    }

    $computeSpecObject = @()
    $computeSpecObject += [pscustomobject]@{
        'clusterSpecs' = $clusterSpecObject
    }

    If ($componentInterrogationEnabled)
    {
        $domainID = (Get-VCFWorkloadDomainDetails -name $clusterObject.domainName).id
        If ($domainID)
        {
            LogMessage -Type INFO -Message "Obtaining Domain ID from SDDC Manager for domain $($clusterObject.domainName): Found"
            $domainIDValue = $domainID
        }
        else
        {
            LogMessage -Type ERROR -Message "Obtaining Domain ID from SDDC Manager for domain $($clusterObject.domainName): Not found. Adding placeholder to JSON File"
            $domainIDValue = "<--ENTER-SDDC-DOMAINID-HERE-->"
        }
    }
    else
    {
        $domainIDValue = "<--ENTER-SDDC-DOMAINID-HERE-->"
    }

    $clusterJsonObject = @()
    $clusterJsonObject += [pscustomobject]@{
        'domainId' = $domainIDValue
        'computeSpec'  = ($computeSpecObject | Select-Object -Skip 0)
    }
    $clusterJsonObject | Add-Member -notepropertyname 'deployWithoutLicenseKeys' -notepropertyvalue "true"
    LogMessage -Type INFO -Message "Exporting the Cluster Creation JSON to clusterSpec-$($clusterObject.vsphereClusters[0].clusterName).json"
    $clusterJsonObject | ConvertTo-Json -Depth 12 | Out-File -Encoding UTF8 -FilePath "clusterSpec-$($clusterObject.vsphereClusters[0].clusterName).json"
    LogMessage -Type NOTE -Message "Completed the Process of Generating the Cluster Creation JSON"
}

Function New-L3vSphereClusterJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$clusterObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )
    If (!$userPromptBypass)
    {
        Do
        {
            If ($clusterObject.determinedClusterConfig -eq "Multi-Rack Compute Only")
            {
                LogMessage -Type QUESTION -Message "Do you wish to retrieve Domain, Host, Image and Datastore IDs from SDDC Manager/vCenter? (Y/N): " -skipnewline
            }
            else
            {
                LogMessage -Type QUESTION -Message "Do you wish to retrieve Domain, Host and Image IDs from SDDC Manager? (Y/N): " -skipnewline
            }
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }
    else
    {
        $sddcMgrFqdn = $clusterObject.sddcManager.fqdn
        $sddcMgrUser = $clusterObject.sddcManager.adminUser
        $decodedPassword = $clusterObject.sddcManager.adminPassword
        $vCenterFqdn = $clusterObject.vcenterServer.fqdn
        $vCenterAdminUser = $clusterObject.vcenterServer.adminUser
        $decodedVcenterPassword = $clusterObject.vcenterServer.adminPassword
    }
    If ($componentInterrogationEnabled)
    {
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "SDDC Manager FQDN: " -skipnewline
                $sddcMgrFqdn = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator: " -skipnewline
                $sddcMgrUser = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator password: " -skipnewline
                $adminPassword = Read-Host -AsSecureString
                $decodedPassword = New-DecodedPassword -securePassword $adminPassword
                New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
                If (!($accessToken))
                {
                    LogMessage -type ERROR -message "Failed to connect to $sddcMgrFqdn. Please check details and try again"
                }
            } Until ($accessToken)
            If ($clusterObject.determinedClusterConfig -eq "Multi-Rack Compute Only")
            {
                Do
                {
                    LogMessage -type INFO -message "vCenter FQDN: " -skipnewline
                    $vCenterFqdn = Read-Host
                    LogMessage -type INFO -message "vCenter Administrator: " -skipnewline
                    $vCenterAdminUser = Read-Host
                    LogMessage -type INFO -message "vCenter Administrator password: " -skipnewline
                    $vCenterPassword = Read-Host -AsSecureString
                    $decodedVcenterPassword = New-DecodedPassword -securePassword $vCenterPassword
                    Try
                    {
                        $vCenterConnection = Connect-VCFJsonGeneratorVCenter -Server $vCenterFQDN -User $vCenterAdminUser -Password $decodedvCenterPassword
                    }
                    Catch [System.Security.Authentication.AuthenticationException]
                    {
                        Return
                    }
                    If (!($vCenterConnection))
                    {
                        LogMessage -type ERROR -message "Failed to connect to successfully read information from $vCenterFqdn. Please check details and try again"
                    }
                } Until ($vCenterConnection)
            }
        }
        else
        {
            New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
            If ($clusterObject.determinedClusterConfig -eq "Multi-Rack Compute Only")
            {
                $vCenterConnection = Connect-VCFJsonGeneratorVCenter -Server $vCenterFqdn -User $vCenterAdminUser -Password $decodedVcenterPassword
            }
        }
    }
    
    $vmnicObject = @()
    $vmnicObject += [pscustomobject]@{
        'id'      = $clusterObject.vsphereClusters[0].vds[0].pnics.split(",")[0]
        'vdsName' = $clusterObject.vsphereClusters[0].vds[0].vdsName
        'uplink' = "uplink1"
    }
    $vmnicObject += [pscustomobject]@{
        'id'      = $clusterObject.vsphereClusters[0].vds[0].pnics.split(",")[1]
        'vdsName' = $clusterObject.vsphereClusters[0].vds[0].vdsName
        'uplink' = "uplink2"
    }
    If ($clusterObject.vsphereClusters[0].vdsProfile -in "Storage Traffic Separation","NSX Traffic Separation")
    {
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink2"
        }
    }
    If ($clusterObject.vsphereClusters[0].vdsProfile -eq "Storage Traffic and NSX Traffic Separation")
    {
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink2"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[2].pnics.split(",")[0]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[2].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[2].pnics.split(",")[1]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[2].vdsName
            'uplink' = "uplink2"
        }
    }   

    $hostArray = @()
    $hostCounter = 0
    
    $rackArray = @(($clusterObject.az1 | Get-Member -type NoteProperty).name)
    Foreach ($rack in $rackArray)
    {
        
        $rackAbbreviation = "r0"+(($rack).substring(4,1))
        $newNetworkProfileName = $clusterObject.az1.$($rack).network.networkProfileName
        Foreach ($selectedHost in $clusterObject.az1.$($rack).hosts)
        {
            If ($componentInterrogationEnabled)
            {
                $hostID = Get-VCFHostDetails -Status UNASSIGNED_USEABLE | Select-Object fqdn, id | Where-Object { $_.fqdn -eq $selectedHost.fqdn }
                If ($hostID)
                {
                    LogMessage -Type INFO -Message "Obtaining Host ID from SDDC Manager for host $($selectedHost.fqdn): Found"
                    $hostIdValue = $hostId.id
                }
                else
                {
                    LogMessage -Type WARNING -Message "Obtaining Host ID from SDDC Manager for host $($selectedHost.fqdn): Not found. Not adding to JSON File"
                    $hostIdValue = "None Found"
                }
            }
            else
            {
                $hostIdValue = "<--ENTER-SDDC-HOSTID-HERE-->"
            }
            
            $hostnetworkObject = @()
            $hostnetworkObject += [pscustomobject]@{
                'networkProfileName' = $newNetworkProfileName
                'vmNics' = $vmnicObject
            }
            
            $newHost = [pscustomobject]@{
                'id'                = $hostIdValue
                'hostname'          = $selectedHost.fqdn
                'hostNetworkSpec'   = ($hostnetworkObject | Select-Object -Skip 0)
            }
            $hostArray += $newHost
            $hostCounter++
        }
    
    }

    If ($clusterObject.vsphereClusters[0].vsanDIT -eq "Selected")
    {
        $DITAenabledobject = [pscustomobject]@{
            'enable' = $true
            'rekeyInterval' = $clusterObject.vsphereClusters[0].vsanRekey
        }
    }
    else
    {
        $DITAenabledobject = [pscustomobject]@{
            'enable' = $false
            'rekeyInterval' = $null
        }
    }

    If ($clusterObject.vsphereClusters[0].storageModel -eq "VSAN-ESA")
    {
        $ESAenabledtrueobject = @()
        $ESAenabledtrueobject  += [pscustomobject]@{
            'enabled' = "true"
        }                    
    }
    elseIf ($clusterObject.vsphereClusters[0].storageModel -eq "vSAN Storage Cluster")
    {
        $vsanMaxConfigObject = New-Object -type psobject
        If ($clusterObject.vsphereClusters[0].secondaryStorage -eq "vSAN Storage Client Network")
        {
            $vsanMaxConfigObject | Add-Member -NotePropertyName 'enableVsanExternalNetwork' -NotePropertyValue $true
        }
        else
        {
            $vsanMaxConfigObject | Add-Member -NotePropertyName 'enableVsanExternalNetwork' -NotePropertyValue $false
        }
        $vsanMaxConfigObject | Add-Member -NotePropertyName 'enableVsanMax' -NotePropertyValue $true
        $ESAenabledtrueobject = @()
        $ESAenabledtrueobject  += [pscustomobject]@{
            'enabled' = "true"
            'vsanMaxConfig' = $vsanMaxConfigObject
        }  
    }
    elseIf ($clusterObject.vsphereClusters[0].storageModel -eq "VSAN-OSA")
    {
        $ESAenabledtrueobject = @()
        $ESAenabledtrueobject  += [pscustomobject]@{
            'enabled' = "false"
        } 
    }

    If ($clusterObject.determinedClusterConfig -eq "Multi-Rack Compute Only")
    {
        If ($componentInterrogationEnabled)
        {
            $datastoreUuid = (Get-Datastore -name $clusterObject.vsphereClusters[0].vsanDatastore).ExtensionData.info.ContainerId
        }
        else
        {
            $datastoreUuid = '<-- ENTER UUID OF REMOTE DATASTORE HERE -->'
        }
        $vsanRemoteDatastoreObject = @()
        $vsanRemoteDatastoreObject += [pscustomobject]@{
            'datastoreUuid'      = $datastoreUuid
        }

        $vsanRemoteDatastoreSpecArray = @()
        $vsanRemoteDatastoreSpecArray += $vsanRemoteDatastoreObject

        $vsanRemoteDatastoreClusterSpecObject = New-Object -type psobject
        $vsanRemoteDatastoreClusterSpecObject | Add-Member -NotePropertyName 'vsanRemoteDatastoreSpec' -NotePropertyValue $vsanRemoteDatastoreSpecArray

        $vsanObject = @()
        $vsanObject += [pscustomobject]@{
            'vsanRemoteDatastoreClusterSpec' = $vsanRemoteDatastoreClusterSpecObject
        }
    }
    else
    {
        $vsanDatastoreObject = @()
        If ($clusterObject.vsphereClusters[0].storageModel -in "VSAN-ESA","vSAN Storage Cluster")
        {
            $vsanDatastoreObject += [pscustomobject]@{
            'datastoreName'      = $clusterObject.vsphereClusters[0].vsanDatastore
            'esaConfig' =  ($ESAenabledtrueobject | Select-Object -Skip 0)
            }
        }
        elseIf ($clusterObject.vsphereClusters[0].storageModel -eq "VSAN-OSA") 
        {
            $vsanDatastoreObject += [pscustomobject]@{
            'failuresToTolerate' = "1"
            'datastoreName'      = $clusterObject.vsphereClusters[0].vsanDatastore
            }
        }
        If ($clusterObject.version -notlike "9.0*") {
        $ditobject = new-object -type pscustomobject
        $ditobject | Add-Member -NotePropertyName 'dataInTransitConfig' -NotePropertyValue $DITAenabledobject
        $vsanDatastoreObject | Add-Member -NotePropertyName 'encryptionConfig' -NotePropertyValue $ditobject
       }
    
        $vsanObject = @()
        $vsanObject += [pscustomobject]@{
            'vsanDatastoreSpec' = ($vsanDatastoreObject | Select-Object -Skip 0)
        }
    }

    $activeUplinksArray = @()
    $activeUplinksArray += "uplink1"
    $activeUplinksArray += "uplink2"

    $portgroupObject = @()
    $portgroupObject += [pscustomobject]@{
        'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.mgmt
        'transportType' = "MANAGEMENT"
        'standByUplinks' = @()
        'teamingPolicy' = "loadbalance_loadbased"
        'activeUplinks' = $activeUplinksArray
    }
    $portgroupObject += [pscustomobject]@{
        'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.vmotion
        'transportType' = "VMOTION"
        'standByUplinks' = @()
        'teamingPolicy' = "loadbalance_loadbased"
        'activeUplinks' = $activeUplinksArray
    }
    $portgroupObject += [pscustomobject]@{
        'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.vsan
        'transportType' = "VSAN"
        'standByUplinks' = @()
        'teamingPolicy' = "loadbalance_loadbased"
        'activeUplinks' = $activeUplinksArray
    }
    If (($clusterObject.vsphereClusters[0].storageModel -eq "vSAN Storage Cluster") -and ($clusterObject.vsphereClusters[0].secondaryStorage -eq "vSAN Storage Client Network") -and ($clusterObject.vsphereClusters[0].vdsProfile -ne "Default"))
    {
        $portgroupObject += [pscustomobject]@{
            'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.vsanClient
            'transportType' = "VSAN_EXTERNAL"
            'standByUplinks' = @()
            'teamingPolicy' = "loadbalance_loadbased"
            'activeUplinks' = $activeUplinksArray
        }
    }

    $vdsMtu = $clusterObject.vsphereClusters[0].vds[0].mtu -as [string]

    $transportZoneArray = @()
    $transportZoneArray += [pscustomobject]@{
        'name'          = "nsx-vlan-transportzone"
        'transportType' = "VLAN"
    }
    $transportZoneArray += [pscustomobject]@{
        'name'          = "overlay-tz-$($clusterObject.tzName)"
        'transportType' = "OVERLAY"
    }
    
    $nsxtSwitchConfigObject = New-Object -type psobject
    If ($clusterObject.vsphereClusters[0].nsxOperationDefaultMode -eq "Selected")
    {
        $operationMode = "ENS_INTERRUPT"
    }
    else
    {
        If ($clusterObject.vsphereClusters[0].nsxOperationSelectedMode -eq "Standard")
        {
            $operationMode = "STANDARD"
        }
        elseif ($clusterObject.vsphereClusters[0].nsxOperationSelectedMode -eq "Enhanced Datapath Standard")
        {
            $operationMode = "ENS_INTERRUPT"
        }
        else 
        {
            $operationMode = "ENS"
        }
    }
    $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode
    $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZoneArray
        
    $vdsObject = @()
    If ($clusterObject.vsphereClusters[0].vdsProfile -eq "Default")
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
    }
    elseif ($clusterObject.vsphereClusters[0].vdsProfile -eq "Storage Traffic Separation")
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN_EXTERNAL"}
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = @($portgroupObject | Where-Object {$_.transportType -in "VSAN"})
        }
    }
    elseif ($clusterObject.vsphereClusters[0].vdsProfile -eq "NSX Traffic Separation")
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN","VSAN_EXTERNAL"}
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'mtu' = $vdsMtu
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
    }
    else
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN_EXTERNAL"}
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = @($portgroupObject | Where-Object {$_.transportType -in "VSAN"})
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[2].vdsName
            'mtu' = $vdsMtu
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
    }

    #uplink profiles
    $teamingsArray = @()
    $teamingsArray += [pscustomobject]@{
        'name' = "DEFAULT"
        'policy' = "LOADBALANCE_SRCID"
        'standByUplinks' = @()
        'activeUplinks' = $activeUplinksArray
    }

    $vdsUplinkToNsxUplinkArray = @()
    $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
        'nsxUplinkName' = "uplink1"
        'vdsUplinkName' = "uplink1"
    }
    $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
        'nsxUplinkName' = "uplink2"
        'vdsUplinkName' = "uplink2"
    }

    $networkProfilesArray = @()
    $ipAddressPoolsSpecArray = @()  
    $uplinkProfilesArray = @()
    Foreach ($rack in $rackArray)
    {
        $rackAbbreviation = "r0"+(($rack).substring(4,1))
        $newNetworkProfileName = $clusterObject.az1.$($rack).network.networkProfileName
    

        If ($clusterObject.az1.$($rack).network.hostOverlayAddressing -eq "Static IP Pool")
        {
            $newHostPoolName = $clusterObject.az1.$($rack).network.hostIpAddressPoolName
        }
        else
        {
            $newHostPoolName = $null
        }
        $newUplinkProfileName = $clusterObject.az1.$($rack).network.uplinkProfileName
        $newHostPoolStartIp = $clusterObject.az1.$($rack).network.hostOverlayPoolStartIP
        $newHostPoolEndIp = $clusterObject.az1.$($rack).network.hostOverlayPoolEndIP

        If ($clusterObject.vsphereClusters[0].vdsProfile -in "NSX Traffic Separation")
        {
            $vdsName = $clusterObject.vsphereClusters[0].vds[1].vdsName
        }
        elseIf ($clusterObject.vsphereClusters[0].vdsProfile -in "Storage Traffic and NSX Traffic Separation")
        {
            $vdsName = $clusterObject.vsphereClusters[0].vds[2].vdsName
        }
        else
        {
            $vdsName = $clusterObject.vsphereClusters[0].vds[0].vdsName
        }

        $nsxtHostSwitchConfigs = @()
        $nsxtHostSwitchConfigs += [pscustomobject]@{
            'ipAddressPoolName' = $newHostPoolName
            'uplinkProfileName' = $newUplinkProfileName
            'vdsName' = $vdsName
            'vdsUplinkToNsxUplink' = $vdsUplinkToNsxUplinkArray
        }
                        
        $rackNetworkProfile = New-Object -type psobject
        $rackNetworkProfile | Add-Member -NotePropertyName 'isDefault' -NotePropertyValue $(If ($networkProfilesArray.count -eq 0) {$true} else {$false})
        $rackNetworkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $newNetworkProfileName
        $rackNetworkProfile | Add-Member -NotePropertyName 'nsxtHostSwitchConfigs' -NotePropertyValue $nsxtHostSwitchConfigs
        $networkProfilesArray += $rackNetworkProfile

        If ($clusterObject.az1.$($rack).network.hostOverlayAddressing -eq "Static IP Pool")
        {
            If ($clusterObject.az1.$($rack).network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
            {
                $ipAddressPoolRangesArray = @()
                $ipAddressPoolRangesArray += [pscustomobject]@{
                    'start' = $newHostPoolStartIp
                    'end' = $newHostPoolEndIp
                }
                
                $subnetsArray = @()
                $subnetsArray += [pscustomobject]@{
                    'cidr' = $clusterObject.az1.$($rack).network.hostOverlayCidr
                    'gateway' = $clusterObject.az1.$($rack).network.hostOverlayGw
                    'ipAddressPoolRanges' = $ipAddressPoolRangesArray
                }
            }
            
            $ipAddressSpec = New-Object -type PSObject
            $ipAddressSpec | Add-Member -NotePropertyName 'name' -NotePropertyValue $newHostPoolName
            If ($clusterObject.az1.$($rack).network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
            {
                $ipAddressSpec | Add-Member -NotePropertyName 'subnets' -NotePropertyValue $subnetsArray
            }
        
            $ipAddressPoolsSpecArray += $ipAddressSpec
        }
    
        $teamingsArray = @()
        $teamingsArray += [pscustomobject]@{
            'name' = "DEFAULT"
            'policy' = "LOADBALANCE_SRCID"
            'standByUplinks' = @()
            'activeUplinks' = $activeUplinksArray
        }
    
        $uplinkProfile = New-Object -type PSObject
        $uplinkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $newUplinkProfileName
        $uplinkProfile | Add-Member -NotePropertyName 'transportVlan' -NotePropertyValue $([INT]($clusterObject.az1.$($rack).network.hostOverlayVlanID))
        $uplinkProfile | Add-Member -NotePropertyName 'teamings' -NotePropertyValue $teamingsArray
        $uplinkProfilesArray += $uplinkProfile
    }

    $nsxTClusterObject = @()
    $nsxTClusterObject += [pscustomobject]@{
        'ipAddressPoolsSpec' = $ipAddressPoolsSpecArray
        'uplinkProfiles' = $uplinkProfilesArray
    }

    $nsxClusterObject = @()
    $nsxClusterObject += [pscustomobject]@{
        'nsxTClusterSpec' = ($nsxTClusterObject | Select-Object -Skip 0)
    }

    $networkObject = @()
    $networkObject += [pscustomobject]@{
        'vdsSpecs'       = $vdsObject
        'networkProfiles' = $networkProfilesArray
        'nsxClusterSpec' = ($nsxClusterObject | Select-Object -Skip 0)
    }

    $clusterSpecObject = @()
    $clusterSpecObject += [pscustomobject]@{
        'name'        = $clusterObject.vsphereClusters[0].clusterName
        'hostSpecs'     = $hostArray
        'datastoreSpec' = ($vsanObject | Select-Object -Skip 0)
        'networkSpec'   = ($networkObject | Select-Object -Skip 0)
    }

    If ($clusterObject.vsphereClusters[0].vlcmModel -eq "Images") 
    {
        If ($componentInterrogationEnabled)
        {
            LogMessage -Type INFO -Message "Obtaining Cluster Image Personality ID from SDDC Manager"
            $clusterImageId = (Get-VCFPersonalityDetails | Where-Object { $_.personalityName -eq $clusterObject.vsphereClusters[0].imageName }).personalityId
        }
        else
        {
            $clusterImageId = "<--ENTER-SDDC-PERSONALITY-NAME-HERE-->"
        }
        $clusterSpecObject[0] | Add-Member -NotePropertyName 'clusterImageId' -NotePropertyValue $clusterImageId
    }

    $computeSpecObject = @()
    $computeSpecObject += [pscustomobject]@{
        'clusterSpecs' = $clusterSpecObject
    }

    If ($componentInterrogationEnabled)
    {
        $domainID = (Get-VCFWorkloadDomainDetails -name $clusterObject.domainName).id
        If ($domainID)
        {
            LogMessage -Type INFO -Message "Obtaining Domain ID from SDDC Manager for domain $($clusterObject.domainName): Found"
            $domainIDValue = $domainID
        }
        else
        {
            LogMessage -Type ERROR -Message "Obtaining Domain ID from SDDC Manager for domain $($clusterObject.domainName): Not found. Adding placeholder to JSON File"
            $domainIDValue = "<--ENTER-SDDC-DOMAINID-HERE-->"
        }
    }
    else
    {
        $domainIDValue = "<--ENTER-SDDC-DOMAINID-HERE-->"
    }

    $clusterJsonObject = @()
    $clusterJsonObject += [pscustomobject]@{
        'domainId' = $domainIDValue
        'computeSpec'  = ($computeSpecObject | Select-Object -Skip 0)
    }
    $clusterJsonObject | Add-Member -notepropertyname 'deployWithoutLicenseKeys' -notepropertyvalue "true"
    LogMessage -Type INFO -Message "Exporting the Cluster Creation JSON to clusterSpec-$($clusterObject.vsphereClusters[0].clusterName).json"
    $clusterJsonObject | ConvertTo-Json -Depth 12 | Out-File -Encoding UTF8 -FilePath "clusterSpec-$($clusterObject.vsphereClusters[0].clusterName).json"
    LogMessage -Type NOTE -Message "Completed the Process of Generating the Cluster Creation JSON"
}

Function New-StretchedClusterJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$instanceObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )

    If (!$userPromptBypass)
    {
        Do
        {
            LogMessage -Type QUESTION -Message "Do you wish to retrieve Host IDs from SDDC Manager? (Y/N): " -skipnewline
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }
    else
    {
        $sddcMgrFqdn = $instanceObject.sddcManager.fqdn
        $sddcMgrUser = $instanceObject.sddcManager.adminUser
        $decodedPassword = $instanceObject.sddcManager.adminPassword
    }
    If ($componentInterrogationEnabled)
    {
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "SDDC Manager FQDN: " -skipnewline
                $sddcMgrFqdn = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator: " -skipnewline
                $sddcMgrUser = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator password: " -skipnewline
                $adminPassword = Read-Host -AsSecureString
                $decodedPassword = New-DecodedPassword -securePassword $adminPassword
                New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
                If (!($accessToken))
                {
                    LogMessage -type ERROR -message "Failed to connect to $sddcMgrFqdn. Please check details and try again"
                }
            } Until ($accessToken)
        }
        else
        {
            New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
        }
    }

    $vmnicObject = @()
    $vmnicObject += [pscustomobject]@{
        'id'      = $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[0]
        'vdsName' = $instanceObject.vsphereClusters[0].vds[0].vdsName
        'uplink' = "uplink1"
    }
    $vmnicObject += [pscustomobject]@{
        'id'      = $instanceObject.vsphereClusters[0].vds[0].pnics.split(",")[1]
        'vdsName' = $instanceObject.vsphereClusters[0].vds[0].vdsName
        'uplink' = "uplink2"
    }
    If ($instanceObject.vsphereClusters[0].vdsProfile -in "Storage Traffic Separation","NSX Traffic Separation","Profile-2","Profile-3")
    {
        $vmnicObject += [pscustomobject]@{
            'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
            'vdsName' = $instanceObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
            'vdsName' = $instanceObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink2"
        }
    }
    If ($instanceObject.vsphereClusters[0].vdsProfile -in "Storage Traffic and NSX Traffic Separation","Profile-4")
    {
        $vmnicObject += [pscustomobject]@{
            'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
            'vdsName' = $instanceObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $instanceObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
            'vdsName' = $instanceObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink2"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $instanceObject.vsphereClusters[0].vds[2].pnics.split(",")[0]
            'vdsName' = $instanceObject.vsphereClusters[0].vds[2].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $instanceObject.vsphereClusters[0].vds[2].pnics.split(",")[1]
            'vdsName' = $instanceObject.vsphereClusters[0].vds[2].vdsName
            'uplink' = "uplink2"
        }
    } 

    $hostNetworkSpecObject = New-Object -TypeName psobject
    If ($instanceObject.az2.rack1.network.hostOverlayAddressing -in "IP Pool", "Static IP Pool")
    {
        $hostNetworkSpecObject | Add-Member -notepropertyname 'networkProfileName' -notepropertyvalue $instanceObject.az2.rack1.network.networkProfileName
    }
    $hostNetworkSpecObject | Add-Member -notepropertyname 'vmNics' -notepropertyvalue @($vmnicObject)

    $hostSpecsObject = @()
    Foreach ($az2Host in $instanceObject.az2.rack1.hosts)
    {
        If ($componentInterrogationEnabled)
        {
            $hostID = Get-VCFHostDetails -Status UNASSIGNED_USEABLE | Select-Object fqdn, id | Where-Object { $_.fqdn -eq $az2Host.fqdn }
            If ($hostID)
            {
                LogMessage -Type INFO -Message "Obtaining Host ID from SDDC Manager for host $($az2Host.fqdn): Found"
                $hostIdValue = $hostId.id
            }
            else
            {
                LogMessage -Type WARNING -Message "Obtaining Host ID from SDDC Manager for host $($az2Host.fqdn): Not found. Not adding to JSON File"
                $hostIdValue = "None Found"
            }
        }
        else
        {
            $hostIdValue = "<--ENTER-SDDC-HOSTID-HERE-->"
        }
        
        $hostSpec = [pscustomobject]@{
            'id'    = $hostIdValue
            'hostname' = $az2Host.fqdn
            'hostNetworkSpec' = $hostNetworkSpecObject
        }
        If ($instanceObject.release -eq "vcf5")
        {
            $hostSpec | Add-Member -NotePropertyName 'licenseKey' -NotePropertyValue $commonObject.licenses.$($instanceObject.release).esxi
        }
        $hostSpecsObject += $hostSpec
    }

    If ($instanceObject.az2.rack1.network.hostOverlayAddressing -in "IP Pool","Static IP Pool")
    {
        $newHostPoolName = $instanceObject.az2.rack1.network.hostIpAddressPoolName
    }
    else
    {
        $newHostPoolName = $null
    }
    $newUplinkProfileName = $instanceObject.az2.rack1.network.uplinkProfileName
    $newNetworkProfileName = $instanceObject.az2.rack1.network.networkProfileName
    $newHostPoolStartIp = $instanceObject.az2.rack1.network.hostOverlayPoolStartIP
    $newHostPoolEndIp = $instanceObject.az2.rack1.network.hostOverlayPoolEndIP

    $vdsUplinkToNsxUplinkArray = @()
    $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
        'nsxUplinkName' = "uplink1"
        'vdsUplinkName' = "uplink1"
    }
    $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
        'nsxUplinkName' = "uplink2"
        'vdsUplinkName' = "uplink2"
    }

    If ($instanceObject.vsphereClusters[0].vdsProfile -in "NSX Traffic Separation","Profile-3")
    {
        $vdsName = $instanceObject.vsphereClusters[0].vds[1].vdsName
    }
    elseIf ($instanceObject.vsphereClusters[0].vdsProfile -in "Storage Traffic and NSX Traffic Separation","Profile-4")
    {
        $vdsName = $instanceObject.vsphereClusters[0].vds[2].vdsName
    }
    else
    {
        $vdsName = $instanceObject.vsphereClusters[0].vds[0].vdsName
    }

    $nsxtHostSwitchConfigs = @()
    $nsxtHostSwitchConfigs += [pscustomobject]@{
        'ipAddressPoolName' = $newHostPoolName
        'uplinkProfileName' = $newUplinkProfileName
        'vdsName' = $vdsName
        'vdsUplinkToNsxUplink' = $vdsUplinkToNsxUplinkArray
    }
                    
    $rackNetworkProfile = New-Object -type psobject
    $rackNetworkProfile | Add-Member -NotePropertyName 'isDefault' -NotePropertyValue $(If ($networkProfilesArray.count -eq 0) {$true} else {$false})
    $rackNetworkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $newNetworkProfileName
    $rackNetworkProfile | Add-Member -NotePropertyName 'nsxtHostSwitchConfigs' -NotePropertyValue $nsxtHostSwitchConfigs
    $networkProfilesArray += $rackNetworkProfile

    $ipAddressPoolsSpecArray = @()  
    $ipAddressSpec = New-Object -type PSObject
    
    If ($instanceObject.az2.rack1.network.hostOverlayAddressing -in "IP Pool", "Static IP Pool")
    {
        $ipAddressSpec | Add-Member -NotePropertyName 'name' -NotePropertyValue $newHostPoolName
        If ($instanceObject.az2.rack1.network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
        {
            $ipAddressPoolRangesArray = @()
            $ipAddressPoolRangesArray += [pscustomobject]@{
                'start' = $newHostPoolStartIp
                'end' = $newHostPoolEndIp
            }
            
            $subnetsArray = @()
            $subnetsArray += [pscustomobject]@{
                'cidr' = $instanceObject.az2.rack1.network.hostOverlayCidr
                'gateway' = $instanceObject.az2.rack1.network.hostOverlayGw
                'ipAddressPoolRanges' = $ipAddressPoolRangesArray
            }
            $ipAddressSpec | Add-Member -NotePropertyName 'subnets' -NotePropertyValue $subnetsArray
        }
        $ipAddressPoolsSpecArray += $ipAddressSpec

        $activeUplinksArray = @()
        $activeUplinksArray += "uplink1"
        $activeUplinksArray += "uplink2"
    
        $teamingsArray = @()
            $teamingsArray += [pscustomobject]@{
                'name' = "DEFAULT"
                'policy' = "LOADBALANCE_SRCID"
                'standByUplinks' = @()
                'activeUplinks' = $activeUplinksArray
            }
        
        $uplinkProfilesArray = @()
        $uplinkProfile = New-Object -type PSObject
        $uplinkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $newUplinkProfileName
        $uplinkProfile | Add-Member -NotePropertyName 'transportVlan' -NotePropertyValue $([INT]($instanceObject.az2.rack1.network.hostOverlayVlanID))
        $uplinkProfile | Add-Member -NotePropertyName 'teamings' -NotePropertyValue $teamingsArray
        $uplinkProfilesArray += $uplinkProfile
    
        $nsxClusterObject = @()
        $nsxClusterObject += [pscustomobject]@{
            'ipAddressPoolsSpec' =  $ipAddressPoolsSpecArray
            'uplinkProfiles' = $uplinkProfilesArray
        }
    
        $networkObject = New-Object -TypeName psobject
        $networkObject | Add-Member -notepropertyname 'networkProfiles' -notepropertyvalue @($networkProfilesArray)
        $networkObject | Add-Member -notepropertyname 'nsxClusterSpec' -notepropertyvalue ($nsxClusterObject | Select-Object -Skip 0)
    
        $networkObject = @()
        $networkObject += [pscustomobject]@{
            'networkProfiles' = @($networkProfilesArray)
            'nsxClusterSpec' = ($nsxClusterObject | Select-Object -Skip 0)
        }
    }

    $witnessSpecObject = New-Object -TypeName psobject
    $witnessSpecObject | Add-Member -notepropertyname 'fqdn' -notepropertyvalue $instanceObject.stretchCluster.witnessFqdn
    $witnessSpecObject | Add-Member -notepropertyname 'vsanCidr' -notepropertyvalue $instanceObject.stretchCluster.witnessVsanCidr
    $witnessSpecObject | Add-Member -notepropertyname 'vsanIp' -notepropertyvalue $instanceObject.stretchCluster.witnessVsanIp

    $stretchedClusterObject = New-Object -TypeName psobject
    If ($instanceObject.release -ne "vcf5")
    {
        $stretchedClusterObject | Add-Member -notepropertyname 'deployWithoutLicenseKeys' -notepropertyvalue $true
    }
    $stretchedClusterObject | Add-Member -notepropertyname 'hostSpecs' -notepropertyvalue $hostSpecsObject
    If ($instanceObject.az2.rack1.network.hostOverlayAddressing -in "IP Pool", "Static IP Pool")
    {
        $stretchedClusterObject | Add-Member -notepropertyname 'networkSpec' -notepropertyvalue ($networkObject | Select-Object -Skip 0)
    }
    else
    {
        $stretchedClusterObject | Add-Member -notepropertyname 'secondaryAzOverlayVlanId' -notepropertyvalue $([INT]($instanceObject.az2.rack1.network.hostOverlayVlanID))
    }
    $stretchedClusterObject | Add-Member -notepropertyname 'isEdgeClusterConfiguredForMultiAZ' -notepropertyvalue $true
    $stretchedClusterObject | Add-Member -notepropertyname 'witnessSpec' -notepropertyvalue $witnessSpecObject
    $stretchedClusterObject | Add-Member -notepropertyname 'witnessTrafficSharedWithVsanTraffic' -notepropertyvalue $false
    
    $jsonObject = New-Object -TypeName psobject
    $jsonObject | Add-Member -notepropertyname 'clusterStretchSpec' -notepropertyvalue $stretchedClusterObject
    LogMessage -Type INFO -Message "Exporting the Cluster stretch JSON to stretchClusterSpec-$($instanceObject.vsphereClusters[0].clusterName).json"
    ConvertTo-Json $jsonObject -depth 12 | Out-File -Encoding UTF8 -FilePath "stretchClusterSpec-$($instanceObject.vsphereClusters[0].clusterName).json"    
}

Function New-SingleOperationStretchedComputeClusterJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$clusterObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )
    If (!$userPromptBypass)
    {
        Do
        {
            LogMessage -Type QUESTION -Message "Do you wish to retrieve Domain, Host, Image and Datastore IDs from SDDC Manager/vCenter? (Y/N): " -skipnewline
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }
    else
    {
        $sddcMgrFqdn = $clusterObject.sddcManager.fqdn
        $sddcMgrUser = $clusterObject.sddcManager.adminUser
        $decodedPassword = $clusterObject.sddcManager.adminPassword
        $vCenterFqdn = $clusterObject.vcenterServer.fqdn
        $vCenterAdminUser = $clusterObject.vcenterServer.adminUser
        $decodedVcenterPassword = $clusterObject.vcenterServer.adminPassword
    }
    If ($componentInterrogationEnabled)
    {
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "SDDC Manager FQDN: " -skipnewline
                $sddcMgrFqdn = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator: " -skipnewline
                $sddcMgrUser = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator password: " -skipnewline
                $adminPassword = Read-Host -AsSecureString
                $decodedPassword = New-DecodedPassword -securePassword $adminPassword
                New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
                If (!($accessToken))
                {
                    LogMessage -type ERROR -message "Failed to connect to $sddcMgrFqdn. Please check details and try again"
                }
            } Until ($accessToken)
            Do
            {
                LogMessage -type INFO -message "vCenter FQDN: " -skipnewline
                $vCenterFqdn = Read-Host
                LogMessage -type INFO -message "vCenter Administrator: " -skipnewline
                $vCenterAdminUser = Read-Host
                LogMessage -type INFO -message "vCenter Administrator password: " -skipnewline
                $vCenterPassword = Read-Host -AsSecureString
                $decodedVcenterPassword = New-DecodedPassword -securePassword $vCenterPassword
                Try
                {
                    $vCenterConnection = Connect-VCFJsonGeneratorVCenter -Server $vCenterFQDN -User $vCenterAdminUser -Password $decodedvCenterPassword
                }
                Catch [System.Security.Authentication.AuthenticationException]
                {
                    Return
                }
                If (!($vCenterConnection))
                {
                    LogMessage -type ERROR -message "Failed to connect to successfully read information from $vCenterFqdn. Please check details and try again"
                }
            } Until ($vCenterConnection)
        }
        else
        {
            New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
            $vCenterConnection = Connect-VCFJsonGeneratorVCenter -Server $vCenterFqdn -User $vCenterAdminUser -Password $decodedVcenterPassword
        }
    }
    
    $rack = "rack1"

    $vmnicObject = @()
    $vmnicObject += [pscustomobject]@{
        'id'      = $clusterObject.vsphereClusters[0].vds[0].pnics.split(",")[0]
        'vdsName' = $clusterObject.vsphereClusters[0].vds[0].vdsName
        'uplink' = "uplink1"
    }
    $vmnicObject += [pscustomobject]@{
        'id'      = $clusterObject.vsphereClusters[0].vds[0].pnics.split(",")[1]
        'vdsName' = $clusterObject.vsphereClusters[0].vds[0].vdsName
        'uplink' = "uplink2"
    }
    If ($clusterObject.vsphereClusters[0].vdsProfile -in "Storage Traffic Separation","NSX Traffic Separation")
    {
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink2"
        }
    }
    If ($clusterObject.vsphereClusters[0].vdsProfile -eq "Storage Traffic and NSX Traffic Separation")
    {
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[0]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[1].pnics.split(",")[1]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'uplink' = "uplink2"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[2].pnics.split(",")[0]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[2].vdsName
            'uplink' = "uplink1"
        }
        $vmnicObject += [pscustomobject]@{
            'id'      = $clusterObject.vsphereClusters[0].vds[2].pnics.split(",")[1]
            'vdsName' = $clusterObject.vsphereClusters[0].vds[2].vdsName
            'uplink' = "uplink2"
        }
    }     

    $hostArray = @()
    $hostCounter = 0
    #$selectedHosts = @(0..$([INT]$clusterObject.az1.$($rack).hosts.count -1))

    Foreach ($selectedHost in $clusterObject.az1.$($rack).hosts)
    {
        If ($componentInterrogationEnabled)
        {
            $hostID = Get-VCFHostDetails -Status UNASSIGNED_USEABLE | Select-Object fqdn, id | Where-Object { $_.fqdn -eq $selectedHost.fqdn }
            If ($hostID)
            {
                LogMessage -Type INFO -Message "Obtaining Host ID from SDDC Manager for host $($selectedHost.fqdn): Found"
                $hostIdValue = $hostId.id
            }
            else
            {
                LogMessage -Type WARNING -Message "Obtaining Host ID from SDDC Manager for host $($selectedHost.fqdn): Not found. Not adding to JSON File"
                $hostIdValue = "None Found"
            }
        }
        else
        {
            $hostIdValue = "<--ENTER-SDDC-HOSTID-HERE-->"
        }
        
        $hostnetworkObject = @()
        $hostnetworkObject += [pscustomobject]@{
            "networkProfileName" =  "$($clusterObject.az1.$($rack).network.networkProfileName)"
            'vmNics' = $vmnicObject
        }
        If ($hostIdValue -ne "None Found")
        {
            $newHost = [pscustomobject]@{
                'id'                = $hostIdValue
                'hostname'          = $selectedHost.fqdn
                'azName'            = "$($clusterObject.vsphereClusters[0].clusterName)_primary-az-faultdomain"
                'hostNetworkSpec'   = ($hostnetworkObject | Select-Object -Skip 0)
            }
            $hostArray += $newHost
        }
        $hostCounter++
    }

    Foreach ($selectedHost in $clusterObject.az2.$($rack).hosts)
    {
        If ($componentInterrogationEnabled)
        {
            $hostID = Get-VCFHostDetails -Status UNASSIGNED_USEABLE | Select-Object fqdn, id | Where-Object { $_.fqdn -eq $selectedHost.fqdn }
            If ($hostID)
            {
                LogMessage -Type INFO -Message "Obtaining Host ID from SDDC Manager for host $($selectedHost.fqdn): Found"
                $hostIdValue = $hostId.id
            }
            else
            {
                LogMessage -Type WARNING -Message "Obtaining Host ID from SDDC Manager for host $($selectedHost.fqdn): Not found. Not adding to JSON File"
                $hostIdValue = "None Found"
            }
        }
        else
        {
            $hostIdValue = "<--ENTER-SDDC-HOSTID-HERE-->"
        }
        
        $hostnetworkObject = @()
        $hostnetworkObject += [pscustomobject]@{
            "networkProfileName" =  "$($clusterObject.az2.$($rack).network.networkProfileName)"
            'vmNics' = $vmnicObject
        }
        If ($hostIdValue -ne "None Found")
        {
            $newHost = [pscustomobject]@{
                'id'                = $hostIdValue
                'hostname'          = $selectedHost.fqdn
                'azName'            = "$($clusterObject.vsphereClusters[0].clusterName)_secondary-az-faultdomain"
                'hostNetworkSpec'   = ($hostnetworkObject | Select-Object -Skip 0)
            }
            $hostArray += $newHost
        }
        $hostCounter++
    }

    
    If ($clusterObject.stretchCluster.networkTopology -eq "Asymmetric")
    {
        $siteAffinity = @()
        If ($clusterObject.stretchCluster.faultDomainMapping -eq "Primary")
        {
            $siteAffinity += [pscustomobject]@{
                'serverSite' = "$($clusterObject.vsphereClusters[0].vsanStorageClusterName)_primary-az-faultdomain"
                'clientSite' = "$($clusterObject.vsphereClusters[0].clusterName)_primary-az-faultdomain"
            }
            $siteAffinity += [pscustomobject]@{
                'serverSite' = "$($clusterObject.vsphereClusters[0].vsanStorageClusterName)_secondary-az-faultdomain"
                'clientSite' = "$($clusterObject.vsphereClusters[0].clusterName)_secondary-az-faultdomain"
            }        
        }
        else 
        {
            $siteAffinity += [pscustomobject]@{
                'serverSite' = "$($clusterObject.vsphereClusters[0].vsanStorageClusterName)_primary-az-faultdomain"
                'clientSite' = "$($clusterObject.vsphereClusters[0].clusterName)_secondary-az-faultdomain"
            }
            $siteAffinity += [pscustomobject]@{
                'serverSite' = "$($clusterObject.vsphereClusters[0].vsanStorageClusterName)_secondary-az-faultdomain"
                'clientSite' = "$($clusterObject.vsphereClusters[0].clusterName)_primary-az-faultdomain"
            }            
        }
    }
    
    If ($clusterObject.determinedClusterConfig -eq "Stretched Compute Only")
    {
        If ($componentInterrogationEnabled)
        {
            $datastoreUuid = (Get-Datastore -name $clusterObject.vsphereClusters[0].vsanDatastore).ExtensionData.info.ContainerId
        }
        else
        {
            $datastoreUuid = '<-- ENTER UUID OF REMOTE DATASTORE HERE -->'
        }
        $vsanRemoteDatastoreObject = @()
        $vsanRemoteDatastoreObject += [pscustomobject]@{
            'datastoreUuid'      = $datastoreUuid
            'networkTopology'    = $clusterObject.stretchCluster.networkTopology
        }
        If ($clusterObject.stretchCluster.networkTopology -eq "Asymmetric")
        {
            $vsanRemoteDatastoreObject | Add-Member -NotePropertyName 'siteAffinity' -NotePropertyValue $siteAffinity
        }

        $vsanRemoteDatastoreSpecArray = @()
        $vsanRemoteDatastoreSpecArray += $vsanRemoteDatastoreObject

        $vsanRemoteDatastoreClusterSpecObject = New-Object -type psobject
        $vsanRemoteDatastoreClusterSpecObject | Add-Member -NotePropertyName 'isStretched' -NotePropertyValue $true
        $vsanRemoteDatastoreClusterSpecObject | Add-Member -NotePropertyName 'primaryAzName' -NotePropertyValue "$($clusterObject.vsphereClusters[0].clusterName)_primary-az-faultdomain"
        $vsanRemoteDatastoreClusterSpecObject | Add-Member -NotePropertyName 'vsanRemoteDatastoreSpec' -NotePropertyValue $vsanRemoteDatastoreSpecArray

        $vsanObject = @()
        $vsanObject += [pscustomobject]@{
            'vsanRemoteDatastoreClusterSpec' = $vsanRemoteDatastoreClusterSpecObject
        }
    }

    $activeUplinksArray = @()
    $activeUplinksArray += "uplink1"
    $activeUplinksArray += "uplink2"

    $portgroupObject = @()
    $portgroupObject += [pscustomobject]@{
        'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.mgmt
        'transportType' = "MANAGEMENT"
        'standByUplinks' = @()
        'teamingPolicy' = "loadbalance_loadbased"
        'activeUplinks' = $activeUplinksArray
    }
    $portgroupObject += [pscustomobject]@{
        'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.vmotion
        'transportType' = "VMOTION"
        'standByUplinks' = @()
        'teamingPolicy' = "loadbalance_loadbased"
        'activeUplinks' = $activeUplinksArray
    }
    $portgroupObject += [pscustomobject]@{
        'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.vsan
        'transportType' = "VSAN"
        'standByUplinks' = @()
        'teamingPolicy' = "loadbalance_loadbased"
        'activeUplinks' = $activeUplinksArray
    }
    If (($clusterObject.vsphereClusters[0].storageModel -eq "vSAN Storage Cluster") -and ($clusterObject.vsphereClusters[0].secondaryStorage -eq "vSAN Storage Client Network") -and ($clusterObject.vsphereClusters[0].vdsProfile -ne "Default"))
    {
        $portgroupObject += [pscustomobject]@{
            'name'          = $clusterObject.vsphereClusters[0].portgroupNames.az1.vsanClient
            'transportType' = "VSAN_EXTERNAL"
            'standByUplinks' = @()
            'teamingPolicy' = "loadbalance_loadbased"
            'activeUplinks' = $activeUplinksArray
        }
    }

    $vdsMtu = $clusterObject.vsphereClusters[0].vds[0].mtu -as [string]
    
    $transportZoneArray = @()
    $transportZoneArray += [pscustomobject]@{
        'name'          = "nsx-vlan-transportzone"
        'transportType' = "VLAN"
    }
    $transportZoneArray += [pscustomobject]@{
        'name'          = "overlay-tz-$($clusterObject.tzName)"
        'transportType' = "OVERLAY"
    }
    
    $nsxtSwitchConfigObject = New-Object -type psobject
    If ($clusterObject.vsphereClusters[0].nsxOperationDefaultMode -eq "Selected")
    {
        $operationMode = "ENS_INTERRUPT"
    }
    else
    {
        If ($clusterObject.vsphereClusters[0].nsxOperationSelectedMode -eq "Standard")
        {
            $operationMode = "STANDARD"
        }
        elseif ($clusterObject.vsphereClusters[0].nsxOperationSelectedMode -eq "Enhanced Datapath Standard")
        {
            $operationMode = "ENS_INTERRUPT"
        }
        else 
        {
            $operationMode = "ENS"
        }
    }
    $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'hostSwitchOperationalMode' -NotePropertyValue $operationMode
    $nsxtSwitchConfigObject | Add-Member -NotePropertyName 'transportZones' -NotePropertyValue $transportZoneArray
        
    $vdsObject = @()
    If ($clusterObject.vsphereClusters[0].vdsProfile -eq "Default")
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
    }
    elseif ($clusterObject.vsphereClusters[0].vdsProfile -eq "Storage Traffic Separation")
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN_EXTERNAL"}
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = @($portgroupObject | Where-Object {$_.transportType -in "VSAN"})
        }
    }
    elseif ($clusterObject.vsphereClusters[0].vdsProfile -eq "NSX Traffic Separation")
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN","VSAN_EXTERNAL"}
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'mtu' = $vdsMtu
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
    }
    else
    {
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[0].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = $portgroupObject | Where-Object {$_.transportType -in "MANAGEMENT","VMOTION","VSAN_EXTERNAL"}
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[1].vdsName
            'mtu' = $vdsMtu
            'portGroupSpecs' = @($portgroupObject | Where-Object {$_.transportType -in "VSAN"})
        }
        $vdsObject += [pscustomobject]@{
            'name'         = $clusterObject.vsphereClusters[0].vds[2].vdsName
            'mtu' = $vdsMtu
            'nsxtSwitchConfig' = $nsxtSwitchConfigObject
        }
    }

    #uplink profiles
    $teamingsArray = @()
    $teamingsArray += [pscustomobject]@{
        'name' = "DEFAULT"
        'policy' = "LOADBALANCE_SRCID"
        'standByUplinks' = @()
        'activeUplinks' = $activeUplinksArray
    }

    
    If ($clusterObject.az1.$($rack).network.hostOverlayAddressing -eq "Static IP Pool")
    {
        $newAz1HostPoolName = $clusterObject.az1.$($rack).network.hostIpAddressPoolName
    }
    else
    {
        $newAz1HostPoolName = $null
    }
    $newAz1NetworkProfileName = $clusterObject.az1.$($rack).network.networkProfileName
    $newAz1UplinkProfileName = $clusterObject.az1.$($rack).network.uplinkProfileName
    $newAz1HostPoolStartIp = $clusterObject.az1.$($rack).network.hostOverlayPoolStartIP
    $newAz1HostPoolEndIp = $clusterObject.az1.$($rack).network.hostOverlayPoolEndIP

    If ($clusterObject.az2.$($rack).network.hostOverlayAddressing -eq "Static IP Pool")
    {
        $newAz2HostPoolName = $clusterObject.az2.$($rack).network.hostIpAddressPoolName
    }
    else
    {
        $newAz2HostPoolName = $null
    }
    $newAz2NetworkProfileName = $clusterObject.az2.$($rack).network.networkProfileName
    $newAz2UplinkProfileName = $clusterObject.az2.$($rack).network.uplinkProfileName
    $newAz2HostPoolStartIp = $clusterObject.az2.$($rack).network.hostOverlayPoolStartIP
    $newAz2HostPoolEndIp = $clusterObject.az2.$($rack).network.hostOverlayPoolEndIP

    $uplinkProfilesArray = @()
    
    $uplinkProfile = New-Object -type PSObject
    $uplinkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $newAz1UplinkProfileName
    $uplinkProfile | Add-Member -NotePropertyName 'transportVlan' -NotePropertyValue $([INT]($clusterObject.az1.$($rack).network.hostOverlayVlanID))
    $uplinkProfile | Add-Member -NotePropertyName 'teamings' -NotePropertyValue $teamingsArray
    $uplinkProfilesArray += $uplinkProfile

    $uplinkProfile = New-Object -type PSObject
    $uplinkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $newAz2UplinkProfileName
    $uplinkProfile | Add-Member -NotePropertyName 'transportVlan' -NotePropertyValue $([INT]($clusterObject.az2.$($rack).network.hostOverlayVlanID))
    $uplinkProfile | Add-Member -NotePropertyName 'teamings' -NotePropertyValue $teamingsArray
    $uplinkProfilesArray += $uplinkProfile

    #ipAddressPoolsSpec
    $ipAddressPoolsSpecArray = @()    
    $ipAddressPoolRangesArray = @()

    If (($clusterObject.az1.$($rack).network.hostOverlayAddressing -ne "Static IP Pool") -and ($clusterObject.az2.$($rack).network.hostOverlayAddressing -ne "Static IP Pool"))
    {
        $ipAddressPoolsSpecArray = $null
    }
    else 
    {
        If ($clusterObject.az1.$($rack).network.hostOverlayAddressing -eq "Static IP Pool")
        {
            If ($clusterObject.az1.$($rack).network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
            {
                $ipAddressPoolRangesArray += [pscustomobject]@{
                    'start' = $newAz1HostPoolStartIp
                    'end' = $newAz1HostPoolEndIp
                }
            
                $subnetsArray = @()
                $subnetsArray += [pscustomobject]@{
                    'cidr' = $clusterObject.az1.$($rack).network.hostOverlayCidr
                    'gateway' = $clusterObject.az1.$($rack).network.hostOverlayGw
                    'ipAddressPoolRanges' = $ipAddressPoolRangesArray
                }
            }
    
            $ipAddressSpec = New-Object -type PSObject
            $ipAddressSpec | Add-Member -NotePropertyName 'name' -NotePropertyValue $newAz1HostPoolName
            If ($clusterObject.az1.$($rack).network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
            {
                $ipAddressSpec | Add-Member -NotePropertyName 'subnets' -NotePropertyValue $subnetsArray
            }
            $ipAddressPoolsSpecArray += $ipAddressSpec
        }
        If ($clusterObject.az2.$($rack).network.hostOverlayAddressing -eq "Static IP Pool")
        {
            If ($clusterObject.az2.$($rack).network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
            {
                $ipAddressPoolRangesArray += [pscustomobject]@{
                    'start' = $newAz2HostPoolStartIp
                    'end' = $newAz2HostPoolEndIp
                }
            
                $subnetsArray = @()
                $subnetsArray += [pscustomobject]@{
                    'cidr' = $clusterObject.az2.$($rack).network.hostOverlayCidr
                    'gateway' = $clusterObject.az2.$($rack).network.hostOverlayGw
                    'ipAddressPoolRanges' = $ipAddressPoolRangesArray
                }
            }

            $ipAddressSpec = New-Object -type PSObject
            $ipAddressSpec | Add-Member -NotePropertyName 'name' -NotePropertyValue $newAz2HostPoolName
            If ($clusterObject.az2.$($rack).network.reuseExistingStaticIpPool -eq "Create New Static IP Pool")
            {
                $ipAddressSpec | Add-Member -NotePropertyName 'subnets' -NotePropertyValue $subnetsArray
            }
            $ipAddressPoolsSpecArray += $ipAddressSpec
        }
    }
    
    
    
    $nsxTClusterObject = @()
    $nsxTClusterObject += [pscustomobject]@{
        'ipAddressPoolsSpec' = $ipAddressPoolsSpecArray
        'uplinkProfiles' = $uplinkProfilesArray
    }   

    $nsxClusterObject = @()
    $nsxClusterObject += [pscustomobject]@{
        'nsxTClusterSpec' = ($nsxTClusterObject | Select-Object -Skip 0)
    }

    $vdsUplinkToNsxUplinkArray = @()
    $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
        'nsxUplinkName' = "uplink1"
        'vdsUplinkName' = "uplink1"
    }
    $vdsUplinkToNsxUplinkArray += [pscustomobject]@{
        'nsxUplinkName' = "uplink2"
        'vdsUplinkName' = "uplink2"
    }

    If ($clusterObject.vsphereClusters[0].vdsProfile -in "NSX Traffic Separation")
    {
        $vdsName = $clusterObject.vsphereClusters[0].vds[1].vdsName
    }
    elseIf ($clusterObject.vsphereClusters[0].vdsProfile -in "Storage Traffic and NSX Traffic Separation")
    {
        $vdsName = $clusterObject.vsphereClusters[0].vds[2].vdsName
    }
    else
    {
        $vdsName = $clusterObject.vsphereClusters[0].vds[0].vdsName
    }

    $nsxtAz1HostSwitchConfigs = @()
    $nsxtAz1HostSwitchConfigs += [pscustomobject]@{
        'ipAddressPoolName' = $newAz1HostPoolName
        'uplinkProfileName' = $newAz1UplinkProfileName
        'vdsName' = $vdsName
        'vdsUplinkToNsxUplink' = $vdsUplinkToNsxUplinkArray
    }

    $networkProfilesArray = @()
    $rackNetworkProfile = New-Object -type psobject
    $rackNetworkProfile | Add-Member -NotePropertyName 'isDefault' -NotePropertyValue $(If ($networkProfilesArray.count -eq 0) {$true} else {$false})
    $rackNetworkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $newAz1NetworkProfileName
    $rackNetworkProfile | Add-Member -NotePropertyName 'nsxtHostSwitchConfigs' -NotePropertyValue $nsxtAz1HostSwitchConfigs
    $networkProfilesArray += $rackNetworkProfile  

    $nsxtAz2HostSwitchConfigs = @()
    $nsxtAz2HostSwitchConfigs += [pscustomobject]@{
        'ipAddressPoolName' = $newAz2HostPoolName
        'uplinkProfileName' = $newAz2UplinkProfileName
        'vdsName' = $vdsName
        'vdsUplinkToNsxUplink' = $vdsUplinkToNsxUplinkArray
    }
    
    $rackNetworkProfile = New-Object -type psobject
    $rackNetworkProfile | Add-Member -NotePropertyName 'isDefault' -NotePropertyValue $(If ($networkProfilesArray.count -eq 0) {$true} else {$false})
    $rackNetworkProfile | Add-Member -NotePropertyName 'name' -NotePropertyValue $newAz2NetworkProfileName
    $rackNetworkProfile | Add-Member -NotePropertyName 'nsxtHostSwitchConfigs' -NotePropertyValue $nsxtAz2HostSwitchConfigs
    $networkProfilesArray += $rackNetworkProfile  

    $networkObject = @()
    $networkObject += [pscustomobject]@{
        'vdsSpecs'       = $vdsObject
        'nsxClusterSpec' = ($nsxClusterObject | Select-Object -Skip 0)
        'networkProfiles' = $networkProfilesArray
    }

    $clusterSpecObject = @()
    $clusterSpecObject += [pscustomobject]@{
        'name'        = $clusterObject.vsphereClusters[0].clusterName
        'hostSpecs'     = $hostArray
        'datastoreSpec' = ($vsanObject | Select-Object -Skip 0)
        'networkSpec'   = ($networkObject | Select-Object -Skip 0)
    }
    
    If ($clusterObject.vsphereClusters[0].vlcmModel -eq "Images") 
    {
        If ($componentInterrogationEnabled)
        {
            LogMessage -Type INFO -Message "Obtaining Cluster Image Personality ID from SDDC Manager"
            $clusterImageId = (Get-VCFPersonalityDetails | Where-Object { $_.personalityName -eq $clusterObject.vsphereClusters[0].imageName }).personalityId
        }
        else
        {
            $clusterImageId = "<--ENTER-SDDC-PERSONALITY-NAME-HERE-->"
        }
        $clusterSpecObject[0] | Add-Member -NotePropertyName 'clusterImageId' -NotePropertyValue $clusterImageId
    }

    $computeSpecObject = @()
    $computeSpecObject += [pscustomobject]@{
        'clusterSpecs' = $clusterSpecObject
    }

    If ($componentInterrogationEnabled)
    {
        $domainID = (Get-VCFWorkloadDomainDetails -name $clusterObject.domainName).id
        If ($domainID)
        {
            LogMessage -Type INFO -Message "Obtaining Domain ID from SDDC Manager for domain $($clusterObject.domainName): Found"
            $domainIDValue = $domainID
        }
        else
        {
            LogMessage -Type ERROR -Message "Obtaining Domain ID from SDDC Manager for domain $($clusterObject.domainName): Not found. Adding placeholder to JSON File"
            $domainIDValue = "<--ENTER-SDDC-DOMAINID-HERE-->"
        }
    }
    else
    {
        $domainIDValue = "<--ENTER-SDDC-DOMAINID-HERE-->"
    }

    $clusterJsonObject = @()
    $clusterJsonObject += [pscustomobject]@{
        'domainId' = $domainIDValue
        'computeSpec'  = ($computeSpecObject | Select-Object -Skip 0)
    }
    $clusterJsonObject | Add-Member -notepropertyname 'deployWithoutLicenseKeys' -notepropertyvalue "true"
    LogMessage -Type INFO -Message "Exporting the Cluster Creation JSON to clusterSpec-$($clusterObject.vsphereClusters[0].clusterName).json"
    $clusterJsonObject | ConvertTo-Json -Depth 12 | Out-File -Encoding UTF8 -FilePath "clusterSpec-$($clusterObject.vsphereClusters[0].clusterName).json"
    LogMessage -Type NOTE -Message "Completed the Process of Generating the Cluster Creation JSON"
}
#EndRegion Cluster JSON Files

#Region Transit Gateways
Function New-CentralizedTransitGatewayJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$instanceObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [switch]$platformTools,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )
    If ($platformTools)
    {
        $nsxtManagerFqdn = $instanceObject.nsxtManager.fqdn
        $nsxtManagerAdminUser = $instanceObject.nsxtManager.adminUser
        $decodedNsxPassword = $instanceObject.nsxtManager.adminPassword
        $jumpboxName = hostname
        $vCenterFqdn = $instanceObject.vcenterServer.fqdn
        $vCenterAdminUser = $instanceObject.vcenterServer.adminUser
        $decodedVcenterPassword = $instanceObject.vcenterServer.adminPassword
    }
    else
    {
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -Type QUESTION -Message "Do you wish to retrieve Transport Zone, Host Switch Profile and Target Infrastructure IDs from NSX Manager/vCenter? (Y/N): " -skipnewline
                $componentInterrogationResponse = Read-Host    
            } Until ($componentInterrogationResponse -in "Y","N")
            $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
        }
        If ($componentInterrogationEnabled)
        {
            Do
            {
                LogMessage -type INFO -message "NSX Manager FQDN: " -skipnewline
                $nsxtManagerFqdn = Read-Host
                LogMessage -type INFO -message "NSX Manager Administrator: " -skipnewline
                $nsxtManagerAdminUser = Read-Host
                LogMessage -type INFO -message "NSX Manager Administrator password: " -skipnewline
                $nsxtManagerPassword = Read-Host -AsSecureString
                $decodedNsxPassword = New-DecodedPassword -securePassword $nsxtManagerPassword
                $overlayTransportZoneId = (Get-NsxTransportZones -nsxtManagerFqdn $nsxtManagerFqdn -nsxtusername $nsxtManagerAdminUser -nsxtpassword $decodedNsxPassword | Where-Object {$_.tz_type -in "OVERLAY_STANDARD","OVERLAY_BACKED" -and $_.is_default -eq "True"}).nsx_id
                If (!($overlayTransportZoneId))
                {
                    LogMessage -type ERROR -message "Failed to connect to successfully read information from $nsxtManagerFqdn. Please check details and try again"
                }
            } Until ($overlayTransportZoneId)
            Do
            {
                LogMessage -type INFO -message "vCenter FQDN: " -skipnewline
                $vCenterFqdn = Read-Host
                LogMessage -type INFO -message "vCenter Administrator: " -skipnewline
                $vCenterAdminUser = Read-Host
                LogMessage -type INFO -message "vCenter Administrator password: " -skipnewline
                $vCenterPassword = Read-Host -AsSecureString
                $decodedVcenterPassword = New-DecodedPassword -securePassword $vCenterPassword
                Try
                {
                    $vCenterConnection = Connect-VCFJsonGeneratorVCenter -Server $vCenterFQDN -User $vCenterAdminUser -Password $decodedvCenterPassword
                }
                Catch [System.Security.Authentication.AuthenticationException]
                {
                    Return
                }
                If (!($vCenterConnection))
                {
                    LogMessage -type ERROR -message "Failed to connect to successfully read information from $vCenterFqdn. Please check details and try again"
                }
            } Until ($vCenterConnection)
        }
    }

    If ($componentInterrogationEnabled)
    {
        $overlayTransportZonePath = (Get-NsxTransportZones -nsxtManagerFqdn $nsxtManagerFqdn -nsxtusername $nsxtManagerAdminUser -nsxtpassword $decodedNsxPassword | Where-Object {$_.tz_type -in "OVERLAY_BACKED" -and $_.is_default -eq "True"}).path
        $computeCollection1 = Get-NsxComputeCollections -nsxtManagerFqdn $nsxtManagerFqdn -nsxtUsername $nsxtManagerAdminUser -nsxtPassword $decodedNSXPassword  | Where-Object {$_.display_name -eq $instanceObject.edgeCluster.nodes.node1.clusterName}
        $computeCollection2 = Get-NsxComputeCollections -nsxtManagerFqdn $nsxtManagerFqdn -nsxtUsername $nsxtManagerAdminUser -nsxtPassword $decodedNSXPassword  | Where-Object {$_.display_name -eq $instanceObject.edgeCluster.nodes.node2.clusterName}
        $vCenterId = $computeCollection1.origin_id
        $computeId1 = $computeCollection1.cm_local_id
        $computeId2 = $computeCollection2.cm_local_id
        $storageId1 = (Get-Cluster -name $instanceObject.edgeCluster.nodes.node1.clusterName | Get-Datastore | Where-Object {$_.name -eq $instanceObject.edgeCluster.nodes.node1.datastoreName}).id.split("Datastore-")[1]
        $storageId2 = (Get-Cluster -name $instanceObject.edgeCluster.nodes.node2.clusterName | Get-Datastore | Where-Object {$_.name -eq $instanceObject.edgeCluster.nodes.node2.datastoreName}).id.split("Datastore-")[1]
        $edgeTrunk01PortgroupId = (Get-VDPortGroup -name $instanceObject.edgeCluster.edgeTrunk01PortgroupName).key
        $edgeTrunk02PortgroupId = (Get-VDPortGroup -name $instanceObject.edgeCluster.edgeTrunk02PortgroupName).key
        $mgmtPortGroupID1 = (Get-VDPortGroup -name $instanceObject.edgeCluster.nodes.node1.vmManagementPortgroupName).key
        $mgmtPortGroupID2 = (Get-VDPortGroup -name $instanceObject.edgeCluster.nodes.node2.vmManagementPortgroupName).key
    }
    else
    {
        $overlayTransportZonePath = '<-- ENTER OVERLAY TRANSPORT ZONE PATH HERE -->'
        $vCenterId = '<-- ENTER VCENTER ID HERE -->'
        $computeId1 = '<-- ENTER CLUSTER ID FOR FIRST EDGE NODE HERE -->'
        $computeId2 = '<-- ENTER CLUSTER ID FOR SECOND EDGE NODE HERE -->'
        $storageId1 = '<-- ENTER DATASTORE ID FOR FIRST EDGE NODE HERE -->'
        $storageId2 = '<-- ENTER DATASTORE ID FOR SECOND EDGE NODE HERE -->'
        $edgeTrunk01PortgroupId = '<-- ENTER EDGE TRUNK01 PORTGROUP ID HERE -->'
        $edgeTrunk02PortgroupId = '<-- ENTER EDGE TRUNK02 PORTGROUP ID HERE -->'
        $mgmtPortGroupID1 = '<-- ENTER MANAGEMENT PORTGROUP ID FOR FIRST EDGE NODE HERE -->'
        $mgmtPortGroupID2 = '<-- ENTER MANAGEMENT PORTGROUP ID FOR SECOND EDGE NODE HERE -->'
    }

    #Start JSON Creation

    $childrenArray = @()

    # Start ChildResource Reference Child

    #common
    $applianceConfigObject = New-Object -type psobject
    $applianceConfigObject | Add-Member -NotePropertyName 'search_domains' -NotePropertyValue @()
    $applianceConfigObject | Add-Member -NotePropertyName 'dns_servers' -NotePropertyValue @()

    #Edge Node 1
    $PolicyEdgeTransportNode1MgmtPortSubnetsArray = @()
    $PolicyEdgeTransportNode1MgmtPortSubnetsArray += [PSCustomObject]@{
        'ip_addresses' = @($instanceObject.edgeCluster.nodes.node1.mgmtAddress)
        'prefix_length' = ($instanceObject.edgeCluster.nodes.node1.mgmtPrefixLength -as [INT])
    }

    $PolicyEdgeTransportNode1IpAssignmentSpecsArray = @()
    $PolicyEdgeTransportNode1IpAssignmentSpecsArray += [PSCustomObject]@{
        'ip_assignment_type' = "StaticIpv4"
        'management_port_subnets' = @($PolicyEdgeTransportNode1MgmtPortSubnetsArray)
        'default_gateway' = @($instanceObject.edgeCluster.nodes.node1.mgmtGateway)
    }

    $PolicyEdgeTransportNode1ManagementInterfaceObject = New-Object -type psobject
    $PolicyEdgeTransportNode1ManagementInterfaceObject | Add-Member -NotePropertyName 'network_id' -NotePropertyValue $mgmtPortGroupID1
    $PolicyEdgeTransportNode1ManagementInterfaceObject | Add-Member -NotePropertyName 'ip_assignment_specs' -NotePropertyValue @($PolicyEdgeTransportNode1IpAssignmentSpecsArray)

    $pnic1Object = New-Object -type psobject
    $pnic1Object | Add-Member -NotePropertyName 'device_name' -NotePropertyValue "fp-eth0"
    $pnic1Object | Add-Member -NotePropertyName 'uplink_name' -NotePropertyValue "uplink-1"
    $pnic1Object | Add-Member -NotePropertyName 'datapath_network_id' -NotePropertyValue $edgeTrunk01PortgroupId

    $pnic2Object = New-Object -type psobject
    $pnic2Object | Add-Member -NotePropertyName 'device_name' -NotePropertyValue "fp-eth1"
    $pnic2Object | Add-Member -NotePropertyName 'uplink_name' -NotePropertyValue "uplink-2"
    $pnic2Object | Add-Member -NotePropertyName 'datapath_network_id' -NotePropertyValue $edgeTrunk02PortgroupId

    $profilePaths = @()
    $profilePaths += [PSCustomObject]@{
        'key' = "UplinkHostSwitchProfile"
        'value' = "/infra/host-switch-profiles/$($instanceObject.edgeCluster.hostSwitchProfileId)"
    }

    $ipAssignmentSpecArray = @()

    $ipAssignmentSpecObject = New-Object -type psobject
    $ipAssignmentSpecObject | Add-Member -NotePropertyName 'ip_assignment_type' -NotePropertyValue $instanceObject.edgeCluster.tepMode
    If ($instanceObject.edgeCluster.tepMode -eq "StaticIpv4List")
    {
        $ipAssignmentSpecObject | Add-Member -NotePropertyName 'ip_list' -NotePropertyValue @($instanceObject.edgeCluster.nodes.node1.overlayIpAddress1,$instanceObject.edgeCluster.nodes.node1.overlayIpAddress2)
        $ipAssignmentSpecObject | Add-Member -NotePropertyName 'default_gateway' -NotePropertyValue $instanceObject.edgeCluster.nodes.node1.overlayGateway
        $ipAssignmentSpecObject | Add-Member -NotePropertyName 'subnet_mask' -NotePropertyValue $instanceObject.edgeCluster.nodes.node1.overlayMask

    }
    elseIf ($instanceObject.edgeCluster.tepMode -eq "StaticIpv4Pool")
    {
        $ipAssignmentSpecObject | Add-Member -NotePropertyName 'ip_pool' -NotePropertyValue "/infra/ip-pools/$($instanceObject.edgeCluster.ipPoolName)"
    }
    $ipAssignmentSpecArray += $ipAssignmentSpecObject

    $tunnelEndpointsObject = New-Object -type psobject
    $tunnelEndpointsObject | Add-Member -NotePropertyName 'ip_assignment_specs' -NotePropertyValue $ipAssignmentSpecArray
    $tunnelEndpointsObject | Add-Member -NotePropertyName 'vlan' -NotePropertyValue ($instanceObject.edgeCluster.edgeNodeTunnelEndpointVlan -as [int])

    $PolicyEdgeTransportNode1SwitchObject = New-Object -type psobject
    $PolicyEdgeTransportNode1SwitchObject | Add-Member -NotePropertyName 'pnics' -NotePropertyValue @($pnic1Object,$pnic2Object)
    $PolicyEdgeTransportNode1SwitchObject | Add-Member -NotePropertyName 'overlay_transport_zone_paths' -NotePropertyValue @($overlayTransportZonePath)
    $PolicyEdgeTransportNode1SwitchObject | Add-Member -NotePropertyName 'vlan_transport_zone_paths' -NotePropertyValue @("/infra/sites/default/enforcement-points/default/transport-zones/$($instanceObject.edgeCluster.vlanTransportZoneId)")
    $PolicyEdgeTransportNode1SwitchObject | Add-Member -NotePropertyName 'profile_paths' -NotePropertyValue @($profilePaths)
    $PolicyEdgeTransportNode1SwitchObject | Add-Member -NotePropertyName 'tunnel_endpoints' -NotePropertyValue @($tunnelEndpointsObject)
    $PolicyEdgeTransportNode1SwitchObject | Add-Member -NotePropertyName 'switch_name' -NotePropertyValue "nsxDefaultHostSwitch"

    $PolicyEdgeTransportNode1SwitchesArray = @()
    $PolicyEdgeTransportNode1SwitchesArray += $PolicyEdgeTransportNode1SwitchObject

    $PolicyEdgeTransportNode1SwitchSpecObject = New-Object -type psobject
    $PolicyEdgeTransportNode1SwitchSpecObject | Add-Member -NotePropertyName 'switches' -NotePropertyValue @($PolicyEdgeTransportNode1SwitchesArray)

    $edge1DeploymentConfig = New-Object -type psobject
    $edge1DeploymentConfig | Add-Member -NotePropertyName 'vc_id' -NotePropertyValue $vCenterId
    $edge1DeploymentConfig | Add-Member -NotePropertyName 'compute_id' -NotePropertyValue $computeId1
    $edge1DeploymentConfig | Add-Member -NotePropertyName 'storage_id' -NotePropertyValue $storageId1
    $edge1DeploymentConfig | Add-Member -NotePropertyName 'placement_type' -NotePropertyValue $instanceObject.edgeCluster.placementType

    If ($instanceObject.edgeCluster.hostGroupAffinity -eq "yes")
    {
        $edge1HostAffinityConfigObject = New-Object -Type psobject
        $edge1HostAffinityConfigObject | Add-Member -NotePropertyName 'host_group_name' -NotePropertyValue $instanceObject.edgeCluster.nodes.node1.hostGroupName
        $edge1DeploymentConfig | Add-Member -NotePropertyName 'edge_host_affinity_config' -NotePropertyValue $edge1HostAffinityConfigObject
    }

    $PolicyEdgeTransportNode1Object = New-Object -type psobject
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'hostname' -NotePropertyValue $instanceObject.edgeCluster.nodes.node1.hostname
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'credentials' -NotePropertyValue (New-Object -type psobject)
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'deployment_type' -NotePropertyValue "VIRTUAL_MACHINE"
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "PolicyEdgeTransportNode"
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'display_name' -NotePropertyValue $instanceObject.edgeCluster.nodes.node1.name
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'id' -NotePropertyValue $instanceObject.edgeCluster.nodes.node1.name
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'vm_deployment_config' -NotePropertyValue $edge1DeploymentConfig
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'management_interface' -NotePropertyValue $PolicyEdgeTransportNode1ManagementInterfaceObject
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'switch_spec' -NotePropertyValue $PolicyEdgeTransportNode1SwitchSpecObject
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'form_factor' -NotePropertyValue $instanceObject.edgeCluster.nodes.node1.formfactor.toUpper()
    $PolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'appliance_config' -NotePropertyValue $applianceConfigObject

    $ChildPolicyEdgeTransportNode1Object = New-Object -type psobject
    $ChildPolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'PolicyEdgeTransportNode' -NotePropertyValue $PolicyEdgeTransportNode1Object
    $ChildPolicyEdgeTransportNode1Object | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildPolicyEdgeTransportNode"

    #Edge Node 2
    $PolicyEdgeTransportNode2MgmtPortSubnetsArray = @()
    $PolicyEdgeTransportNode2MgmtPortSubnetsArray += [PSCustomObject]@{
        'ip_addresses' = @($instanceObject.edgeCluster.nodes.node2.mgmtAddress)
        'prefix_length' = ($instanceObject.edgeCluster.nodes.node2.mgmtPrefixLength -as [INT])
    }

    $PolicyEdgeTransportNode2IpAssignmentSpecsArray = @()
    $PolicyEdgeTransportNode2IpAssignmentSpecsArray += [PSCustomObject]@{
        'ip_assignment_type' = "StaticIpv4"
        'management_port_subnets' = @($PolicyEdgeTransportNode2MgmtPortSubnetsArray)
        'default_gateway' = @($instanceObject.edgeCluster.nodes.node2.mgmtGateway)
    }

    $PolicyEdgeTransportNode2ManagementInterfaceObject = New-Object -type psobject
    $PolicyEdgeTransportNode2ManagementInterfaceObject | Add-Member -NotePropertyName 'network_id' -NotePropertyValue $mgmtPortGroupID2
    $PolicyEdgeTransportNode2ManagementInterfaceObject | Add-Member -NotePropertyName 'ip_assignment_specs' -NotePropertyValue @($PolicyEdgeTransportNode2IpAssignmentSpecsArray)

    $pnic1Object = New-Object -type psobject
    $pnic1Object | Add-Member -NotePropertyName 'device_name' -NotePropertyValue "fp-eth0"
    $pnic1Object | Add-Member -NotePropertyName 'uplink_name' -NotePropertyValue "uplink-1"
    $pnic1Object | Add-Member -NotePropertyName 'datapath_network_id' -NotePropertyValue $edgeTrunk01PortgroupId

    $pnic2Object = New-Object -type psobject
    $pnic2Object | Add-Member -NotePropertyName 'device_name' -NotePropertyValue "fp-eth1"
    $pnic2Object | Add-Member -NotePropertyName 'uplink_name' -NotePropertyValue "uplink-2"
    $pnic2Object | Add-Member -NotePropertyName 'datapath_network_id' -NotePropertyValue $edgeTrunk02PortgroupId

    $profilePaths = @()
    $profilePaths += [PSCustomObject]@{
        'key' = "UplinkHostSwitchProfile"
        'value' = "/infra/host-switch-profiles/$($instanceObject.edgeCluster.hostSwitchProfileId)"
    }

    $ipAssignmentSpecArray = @()

    $ipAssignmentSpecObject = New-Object -type psobject
    $ipAssignmentSpecObject | Add-Member -NotePropertyName 'ip_assignment_type' -NotePropertyValue $instanceObject.edgeCluster.tepMode
    If ($instanceObject.edgeCluster.tepMode -eq "StaticIpv4List")
    {
        $ipAssignmentSpecObject | Add-Member -NotePropertyName 'ip_list' -NotePropertyValue @($instanceObject.edgeCluster.nodes.node2.overlayIpAddress1,$instanceObject.edgeCluster.nodes.node2.overlayIpAddress2)
        $ipAssignmentSpecObject | Add-Member -NotePropertyName 'default_gateway' -NotePropertyValue $instanceObject.edgeCluster.nodes.node2.overlayGateway
        $ipAssignmentSpecObject | Add-Member -NotePropertyName 'subnet_mask' -NotePropertyValue $instanceObject.edgeCluster.nodes.node2.overlayMask

    }
    elseIf ($instanceObject.edgeCluster.tepMode -eq "StaticIpv4Pool")
    {
        $ipAssignmentSpecObject | Add-Member -NotePropertyName 'ip_pool' -NotePropertyValue "/infra/ip-pools/$($instanceObject.edgeCluster.ipPoolName)"
    }
    $ipAssignmentSpecArray += $ipAssignmentSpecObject

    $tunnelEndpointsObject = New-Object -type psobject
    $tunnelEndpointsObject | Add-Member -NotePropertyName 'ip_assignment_specs' -NotePropertyValue $ipAssignmentSpecArray
    $tunnelEndpointsObject | Add-Member -NotePropertyName 'vlan' -NotePropertyValue ($instanceObject.edgeCluster.edgeNodeTunnelEndpointVlan -as [int])

    $PolicyEdgeTransportNode2SwitchObject = New-Object -type psobject
    $PolicyEdgeTransportNode2SwitchObject | Add-Member -NotePropertyName 'pnics' -NotePropertyValue @($pnic1Object,$pnic2Object)
    $PolicyEdgeTransportNode2SwitchObject | Add-Member -NotePropertyName 'overlay_transport_zone_paths' -NotePropertyValue @($overlayTransportZonePath)
    $PolicyEdgeTransportNode2SwitchObject | Add-Member -NotePropertyName 'vlan_transport_zone_paths' -NotePropertyValue @("/infra/sites/default/enforcement-points/default/transport-zones/$($instanceObject.edgeCluster.vlanTransportZoneId)")
    $PolicyEdgeTransportNode2SwitchObject | Add-Member -NotePropertyName 'profile_paths' -NotePropertyValue @($profilePaths)
    $PolicyEdgeTransportNode2SwitchObject | Add-Member -NotePropertyName 'tunnel_endpoints' -NotePropertyValue @($tunnelEndpointsObject)
    $PolicyEdgeTransportNode2SwitchObject | Add-Member -NotePropertyName 'switch_name' -NotePropertyValue "nsxDefaultHostSwitch"

    $PolicyEdgeTransportNode2SwitchesArray = @()
    $PolicyEdgeTransportNode2SwitchesArray += $PolicyEdgeTransportNode2SwitchObject

    $PolicyEdgeTransportNode2SwitchSpecObject = New-Object -type psobject
    $PolicyEdgeTransportNode2SwitchSpecObject | Add-Member -NotePropertyName 'switches' -NotePropertyValue @($PolicyEdgeTransportNode2SwitchesArray)

    $edge2DeploymentConfig = New-Object -type psobject
    $edge2DeploymentConfig | Add-Member -NotePropertyName 'vc_id' -NotePropertyValue $vCenterId
    $edge2DeploymentConfig | Add-Member -NotePropertyName 'compute_id' -NotePropertyValue $computeId2
    $edge2DeploymentConfig | Add-Member -NotePropertyName 'storage_id' -NotePropertyValue $storageId2
    $edge2DeploymentConfig | Add-Member -NotePropertyName 'placement_type' -NotePropertyValue $instanceObject.edgeCluster.placementType

    If ($instanceObject.edgeCluster.hostGroupAffinity -eq "yes")
    {
        $edge2HostAffinityConfigObject = New-Object -Type psobject
        $edge2HostAffinityConfigObject | Add-Member -NotePropertyName 'host_group_name' -NotePropertyValue $instanceObject.edgeCluster.nodes.node2.hostGroupName
        $edge2DeploymentConfig | Add-Member -NotePropertyName 'edge_host_affinity_config' -NotePropertyValue $edge2HostAffinityConfigObject
    }

    $PolicyEdgeTransportNode2Object = New-Object -type psobject
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'hostname' -NotePropertyValue $instanceObject.edgeCluster.nodes.node2.hostname
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'credentials' -NotePropertyValue (New-Object -type psobject)
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'deployment_type' -NotePropertyValue "VIRTUAL_MACHINE"
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "PolicyEdgeTransportNode"
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'display_name' -NotePropertyValue $instanceObject.edgeCluster.nodes.node2.name
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'id' -NotePropertyValue $instanceObject.edgeCluster.nodes.node2.name
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'vm_deployment_config' -NotePropertyValue $edge2DeploymentConfig
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'management_interface' -NotePropertyValue $PolicyEdgeTransportNode2ManagementInterfaceObject
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'switch_spec' -NotePropertyValue $PolicyEdgeTransportNode2SwitchSpecObject
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'form_factor' -NotePropertyValue $instanceObject.edgeCluster.nodes.node2.formfactor.toUpper()
    $PolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'appliance_config' -NotePropertyValue $applianceConfigObject

    $ChildPolicyEdgeTransportNode2Object = New-Object -type psobject
    $ChildPolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'PolicyEdgeTransportNode' -NotePropertyValue $PolicyEdgeTransportNode2Object
    $ChildPolicyEdgeTransportNode2Object | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildPolicyEdgeTransportNode"

    $policyEdgeNodesArray = @()
    $policyEdgeNodesArray += [PSCustomObject]@{
        'id' = $instanceObject.edgeCluster.nodes.node1.name
        'edge_transport_node_path' = "/infra/sites/default/enforcement-points/default/edge-transport-nodes/$($instanceObject.edgeCluster.nodes.node1.name)"
    }
    $policyEdgeNodesArray += [PSCustomObject]@{
        'id' = $instanceObject.edgeCluster.nodes.node2.name
        'edge_transport_node_path' = "/infra/sites/default/enforcement-points/default/edge-transport-nodes/$($instanceObject.edgeCluster.nodes.node2.name)"
    }

    $policyEdgeClusterObject = New-Object -type psobject
    $policyEdgeClusterObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue $instanceObject.edgeCluster.name
    $policyEdgeClusterObject | Add-Member -NotePropertyName 'id' -NotePropertyValue $instanceObject.edgeCluster.name
    $policyEdgeClusterObject | Add-Member -NotePropertyName 'policy_edge_nodes' -NotePropertyValue $policyEdgeNodesArray
    $policyEdgeClusterObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "PolicyEdgeCluster"
    $policyEdgeClusterObject | Add-Member -NotePropertyName 'password_managed_by_vcf' -NotePropertyValue $true

    $ChildPolicyEdgeClusterObject = New-Object -type psobject
    $ChildPolicyEdgeClusterObject | Add-Member -NotePropertyName 'PolicyEdgeCluster' -NotePropertyValue $policyEdgeClusterObject
    $ChildPolicyEdgeClusterObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildPolicyEdgeCluster"

    $ChildResourceReferenceGrandchildrenArray = @()
    $ChildResourceReferenceGrandchildrenArray += $ChildPolicyEdgeTransportNode1Object
    $ChildResourceReferenceGrandchildrenArray += $ChildPolicyEdgeTransportNode2Object
    $ChildResourceReferenceGrandchildrenArray += $ChildPolicyEdgeClusterObject

    $ChildResourceReferenceChildrenObject = New-Object -type psobject
    $ChildResourceReferenceChildrenObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildResourceReference"
    $ChildResourceReferenceChildrenObject | Add-Member -NotePropertyName 'id' -NotePropertyValue "default"
    $ChildResourceReferenceChildrenObject | Add-Member -NotePropertyName 'target_type' -NotePropertyValue "EnforcementPoint"
    $ChildResourceReferenceChildrenObject | Add-Member -NotePropertyName 'children' -NotePropertyValue $ChildResourceReferenceGrandchildrenArray

    $ChildResourceReferenceObject = New-Object -type psobject
    $ChildResourceReferenceObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildResourceReference"
    $ChildResourceReferenceObject | Add-Member -NotePropertyName 'id' -NotePropertyValue "default"
    $ChildResourceReferenceObject | Add-Member -NotePropertyName 'target_type' -NotePropertyValue "Site"
    $ChildResourceReferenceObject | Add-Member -NotePropertyName 'children' -NotePropertyValue @($ChildResourceReferenceChildrenObject)
    # End ChildResource Reference Child

    # Start Tier0 Child
    $routeRedistributionTypesArray = @("TIER0_NAT","TIER0_STATIC","TIER0_CONNECTED","TIER0_DNS_FORWARDER_IP","TIER0_IPSEC_LOCAL_IP","TIER0_EVPN_TEP_IP","TIER1_CONNECTED","TIER1_STATIC","TIER1_NAT","TIER1_LB_VIP","TIER1_LB_SNAT","TIER1_DNS_FORWARDER_IP","TIER1_IPSEC_LOCAL_ENDPOINT","TGW_STATIC")
    $redistributionRulesArray = @()
    $redistributionRulesArray += [PSCustomObject]@{
        'route_redistribution_types' = $routeRedistributionTypesArray
        'destinations' = @("BGP")
    }
    $routeRedistributionConfigObject = New-Object -type psobject
    $routeRedistributionConfigObject | Add-Member -NotePropertyName "bgp_enabled" -NotePropertyValue $true
    $routeRedistributionConfigObject | Add-Member -NotePropertyName "redistribution_rules" -NotePropertyValue $redistributionRulesArray

    $bfdObject = New-Object -type psobject
    $bfdObject | Add-Member -NotePropertyName "enabled" -NotePropertyValue $false

    $BgpRoutingConfig1Object = New-Object -type psobject
    $BgpRoutingConfig1Object | Add-Member -NotePropertyName "display_name" -NotePropertyValue "BgpNeighbor$($instanceObject.edgeCluster.bgp.peer1.id)"
    $BgpRoutingConfig1Object | Add-Member -NotePropertyName "id" -NotePropertyValue "BgpNeighbor$($instanceObject.edgeCluster.bgp.peer1.id)"
    $BgpRoutingConfig1Object | Add-Member -NotePropertyName "neighbor_address" -NotePropertyValue $instanceObject.edgeCluster.bgp.peer1.address
    $BgpRoutingConfig1Object | Add-Member -NotePropertyName "remote_as_num" -NotePropertyValue $instanceObject.edgeCluster.bgp.peer1.asn
    $BgpRoutingConfig1Object | Add-Member -NotePropertyName "bfd" -NotePropertyValue $bfdObject
    $BgpRoutingConfig1Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "BgpNeighborConfig"
    $BgpRoutingConfig1Object | Add-Member -NotePropertyName "password" -NotePropertyValue $instanceObject.edgeCluster.bgp.peer1.password
    $BgpRoutingConfig1Object | Add-Member -NotePropertyName "source_addresses" -NotePropertyValue @($instanceObject.edgeCluster.nodes.node1.uplink01IpAddress,$instanceObject.edgeCluster.nodes.node2.uplink01IpAddress)

    $BgpRoutingConfigChild1Object = New-Object -type psobject
    $BgpRoutingConfigChild1Object | Add-Member -NotePropertyName "BgpNeighborConfig" -NotePropertyValue $BgpRoutingConfig1Object
    $BgpRoutingConfigChild1Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "ChildBgpNeighborConfig"

    $BgpRoutingConfig2Object = New-Object -type psobject
    $BgpRoutingConfig2Object | Add-Member -NotePropertyName "display_name" -NotePropertyValue "BgpNeighbor$($instanceObject.edgeCluster.bgp.peer2.id)"
    $BgpRoutingConfig2Object | Add-Member -NotePropertyName "id" -NotePropertyValue "BgpNeighbor$($instanceObject.edgeCluster.bgp.peer2.id)"
    $BgpRoutingConfig2Object | Add-Member -NotePropertyName "neighbor_address" -NotePropertyValue $instanceObject.edgeCluster.bgp.peer2.address
    $BgpRoutingConfig2Object | Add-Member -NotePropertyName "remote_as_num" -NotePropertyValue $instanceObject.edgeCluster.bgp.peer2.asn
    $BgpRoutingConfig2Object | Add-Member -NotePropertyName "bfd" -NotePropertyValue $bfdObject
    $BgpRoutingConfig2Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "BgpNeighborConfig"
    $BgpRoutingConfig2Object | Add-Member -NotePropertyName "password" -NotePropertyValue $instanceObject.edgeCluster.bgp.peer2.password
    $BgpRoutingConfig2Object | Add-Member -NotePropertyName "source_addresses" -NotePropertyValue @($instanceObject.edgeCluster.nodes.node1.uplink02IpAddress,$instanceObject.edgeCluster.nodes.node2.uplink02IpAddress)

    $BgpRoutingConfigChild2Object = New-Object -type psobject
    $BgpRoutingConfigChild2Object | Add-Member -NotePropertyName "BgpNeighborConfig" -NotePropertyValue $BgpRoutingConfig2Object
    $BgpRoutingConfigChild2Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "ChildBgpNeighborConfig"

    $BgpRoutingConfigChildrenArray = @()
    $BgpRoutingConfigChildrenArray += $BgpRoutingConfigChild1Object
    $BgpRoutingConfigChildrenArray += $BgpRoutingConfigChild2Object

    $BgpRoutingConfigObject = New-Object -type psobject
    $BgpRoutingConfigObject | Add-Member -NotePropertyName "id" -NotePropertyValue "bgp"
    $BgpRoutingConfigObject | Add-Member -NotePropertyName "local_as_num" -NotePropertyValue $instanceObject.edgeCluster.localAsnNumber
    $BgpRoutingConfigObject | Add-Member -NotePropertyName "enabled" -NotePropertyValue $true
    $BgpRoutingConfigObject | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "BgpRoutingConfig"
    $BgpRoutingConfigObject | Add-Member -NotePropertyName "children" -NotePropertyValue $BgpRoutingConfigChildrenArray

    $ChildBgpRoutingConfigObject = New-Object -type psobject
    $ChildBgpRoutingConfigObject | Add-Member -NotePropertyName "BgpRoutingConfig" -NotePropertyValue $BgpRoutingConfigObject
    $ChildBgpRoutingConfigObject | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "ChildBgpRoutingConfig"

    $Tier0Interface1SubnetsObject = New-Object -type psobject
    $Tier0Interface1SubnetsObject | Add-Member -NotePropertyName "ip_addresses" -NotePropertyValue @($instanceObject.edgeCluster.nodes.node1.uplink01IpAddress)
    $Tier0Interface1SubnetsObject | Add-Member -NotePropertyName "prefix_len" -NotePropertyValue ($instanceObject.edgeCluster.uplink01PrefixLength -as [INT])

    $Tier0Interface1Object = New-Object -type psobject
    $Tier0Interface1Object | Add-Member -NotePropertyName "display_name" -NotePropertyValue "$($instanceObject.edgeCluster.nodes.node1.name)-uplink01-interface-$($instanceObject.edgeCluster.uplink01VlanId)"
    $Tier0Interface1Object | Add-Member -NotePropertyName "id" -NotePropertyValue "$($instanceObject.edgeCluster.nodes.node1.name)-uplink01-interface-$($instanceObject.edgeCluster.uplink01VlanId)"
    $Tier0Interface1Object | Add-Member -NotePropertyName "subnets" -NotePropertyValue @($Tier0Interface1SubnetsObject)
    $Tier0Interface1Object | Add-Member -NotePropertyName "mtu" -NotePropertyValue ($instanceObject.edgeCluster.uplink01Mtu -as [int])
    $Tier0Interface1Object | Add-Member -NotePropertyName "edge_path" -NotePropertyValue "/infra/sites/default/enforcement-points/default/edge-clusters/$($instanceObject.edgeCluster.name)/edge-nodes/$($instanceObject.edgeCluster.nodes.node1.name)"
    $Tier0Interface1Object | Add-Member -NotePropertyName "segment_path" -NotePropertyValue "/infra/segments/vlan-segment-teaming-1-$($instanceObject.edgeCluster.nodes.node1.name)"
    $Tier0Interface1Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "Tier0Interface"
    $Tier0Interface1Object | Add-Member -NotePropertyName "type" -NotePropertyValue "EXTERNAL"

    $ChildTier0Interface1Object = New-Object -TypeName psobject
    $ChildTier0Interface1Object | Add-Member -NotePropertyName "Tier0Interface" -NotePropertyValue $Tier0Interface1Object
    $ChildTier0Interface1Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "ChildTier0Interface"

    $Tier0Interface2SubnetsObject = New-Object -type psobject
    $Tier0Interface2SubnetsObject | Add-Member -NotePropertyName "ip_addresses" -NotePropertyValue  @($instanceObject.edgeCluster.nodes.node1.uplink02IpAddress)
    $Tier0Interface2SubnetsObject | Add-Member -NotePropertyName "prefix_len" -NotePropertyValue ($instanceObject.edgeCluster.uplink02PrefixLength -as [INT])

    $Tier0Interface2Object = New-Object -type psobject
    $Tier0Interface2Object | Add-Member -NotePropertyName "display_name" -NotePropertyValue "$($instanceObject.edgeCluster.nodes.node1.name)-uplink01-interface-$($instanceObject.edgeCluster.uplink02VlanId)"
    $Tier0Interface2Object | Add-Member -NotePropertyName "id" -NotePropertyValue "$($instanceObject.edgeCluster.nodes.node1.name)-uplink01-interface-$($instanceObject.edgeCluster.uplink02VlanId)"
    $Tier0Interface2Object | Add-Member -NotePropertyName "subnets" -NotePropertyValue @($Tier0Interface2SubnetsObject)
    $Tier0Interface2Object | Add-Member -NotePropertyName "mtu" -NotePropertyValue ($instanceObject.edgeCluster.uplink02Mtu -as [int])
    $Tier0Interface2Object | Add-Member -NotePropertyName "edge_path" -NotePropertyValue "/infra/sites/default/enforcement-points/default/edge-clusters/$($instanceObject.edgeCluster.name)/edge-nodes/$($instanceObject.edgeCluster.nodes.node1.name)"
    $Tier0Interface2Object | Add-Member -NotePropertyName "segment_path" -NotePropertyValue "/infra/segments/vlan-segment-teaming-2-$($instanceObject.edgeCluster.nodes.node1.name)"
    $Tier0Interface2Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "Tier0Interface"
    $Tier0Interface2Object | Add-Member -NotePropertyName "type" -NotePropertyValue "EXTERNAL"

    $ChildTier0Interface2Object = New-Object -TypeName psobject
    $ChildTier0Interface2Object | Add-Member -NotePropertyName "Tier0Interface" -NotePropertyValue $Tier0Interface2Object
    $ChildTier0Interface2Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "ChildTier0Interface"

    $Tier0Interface3SubnetsObject = New-Object -type psobject
    $Tier0Interface3SubnetsObject | Add-Member -NotePropertyName "ip_addresses" -NotePropertyValue @($instanceObject.edgeCluster.nodes.node2.uplink01IpAddress)
    $Tier0Interface3SubnetsObject | Add-Member -NotePropertyName "prefix_len" -NotePropertyValue ($instanceObject.edgeCluster.uplink01PrefixLength -as [INT])

    $Tier0Interface3Object = New-Object -type psobject
    $Tier0Interface3Object | Add-Member -NotePropertyName "display_name" -NotePropertyValue "$($instanceObject.edgeCluster.nodes.node2.name)-uplink01-interface-$($instanceObject.edgeCluster.uplink01VlanId)"
    $Tier0Interface3Object | Add-Member -NotePropertyName "id" -NotePropertyValue "$($instanceObject.edgeCluster.nodes.node2.name)-uplink01-interface-$($instanceObject.edgeCluster.uplink01VlanId)"
    $Tier0Interface3Object | Add-Member -NotePropertyName "subnets" -NotePropertyValue @($Tier0Interface3SubnetsObject)
    $Tier0Interface3Object | Add-Member -NotePropertyName "mtu" -NotePropertyValue ($instanceObject.edgeCluster.uplink01Mtu -as [int])
    $Tier0Interface3Object | Add-Member -NotePropertyName "edge_path" -NotePropertyValue "/infra/sites/default/enforcement-points/default/edge-clusters/$($instanceObject.edgeCluster.name)/edge-nodes/$($instanceObject.edgeCluster.nodes.node2.name)"
    $Tier0Interface3Object | Add-Member -NotePropertyName "segment_path" -NotePropertyValue "/infra/segments/vlan-segment-teaming-1-$($instanceObject.edgeCluster.nodes.node2.name)"
    $Tier0Interface3Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "Tier0Interface"
    $Tier0Interface3Object | Add-Member -NotePropertyName "type" -NotePropertyValue "EXTERNAL"

    $ChildTier0Interface3Object = New-Object -TypeName psobject
    $ChildTier0Interface3Object | Add-Member -NotePropertyName "Tier0Interface" -NotePropertyValue $Tier0Interface3Object
    $ChildTier0Interface3Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "ChildTier0Interface"

    $Tier0Interface4SubnetsObject = New-Object -type psobject
    $Tier0Interface4SubnetsObject | Add-Member -NotePropertyName "ip_addresses" -NotePropertyValue @($instanceObject.edgeCluster.nodes.node2.uplink02IpAddress)
    $Tier0Interface4SubnetsObject | Add-Member -NotePropertyName "prefix_len" -NotePropertyValue ($instanceObject.edgeCluster.uplink02PrefixLength -as [INT])

    $Tier0Interface4Object = New-Object -type psobject
    $Tier0Interface4Object | Add-Member -NotePropertyName "display_name" -NotePropertyValue "$($instanceObject.edgeCluster.nodes.node2.name)-uplink01-interface-$($instanceObject.edgeCluster.uplink02VlanId)"
    $Tier0Interface4Object | Add-Member -NotePropertyName "id" -NotePropertyValue "$($instanceObject.edgeCluster.nodes.node2.name)-uplink01-interface-$($instanceObject.edgeCluster.uplink02VlanId)"
    $Tier0Interface4Object | Add-Member -NotePropertyName "subnets" -NotePropertyValue @($Tier0Interface4SubnetsObject)
    $Tier0Interface4Object | Add-Member -NotePropertyName "mtu" -NotePropertyValue  ($instanceObject.edgeCluster.uplink02Mtu -as [int])
    $Tier0Interface4Object | Add-Member -NotePropertyName "edge_path" -NotePropertyValue "/infra/sites/default/enforcement-points/default/edge-clusters/$($instanceObject.edgeCluster.name)/edge-nodes/$($instanceObject.edgeCluster.nodes.node2.name)"
    $Tier0Interface4Object | Add-Member -NotePropertyName "segment_path" -NotePropertyValue "/infra/segments/vlan-segment-teaming-2-$($instanceObject.edgeCluster.nodes.node2.name)"
    $Tier0Interface4Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "Tier0Interface"
    $Tier0Interface4Object | Add-Member -NotePropertyName "type" -NotePropertyValue "EXTERNAL"

    $ChildTier0Interface4Object = New-Object -TypeName psobject
    $ChildTier0Interface4Object | Add-Member -NotePropertyName "Tier0Interface" -NotePropertyValue $Tier0Interface4Object
    $ChildTier0Interface4Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "ChildTier0Interface"

    $localeServicesChildrenArray = @()
    $localeServicesChildrenArray += $ChildBgpRoutingConfigObject
    $localeServicesChildrenArray += $ChildTier0Interface1Object
    $localeServicesChildrenArray += $ChildTier0Interface2Object
    $localeServicesChildrenArray += $ChildTier0Interface3Object
    $localeServicesChildrenArray += $ChildTier0Interface4Object

    $localeServicesObject = New-Object -type psobject
    $localeServicesObject | Add-Member -NotePropertyName "id" -NotePropertyValue $instanceObject.edgeCluster.localServicesID
    $localeServicesObject | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "LocaleServices"
    $localeServicesObject | Add-Member -NotePropertyName "edge_cluster_path" -NotePropertyValue "/infra/sites/default/enforcement-points/default/edge-clusters/$($instanceObject.edgeCluster.name)"
    $localeServicesObject | Add-Member -NotePropertyName "route_redistribution_config" -NotePropertyValue $routeRedistributionConfigObject
    $localeServicesObject | Add-Member -NotePropertyName "children" -NotePropertyValue $localeServicesChildrenArray

    $childLocaleServicesObject =  New-Object -type psobject
    $childLocaleServicesObject | Add-Member -NotePropertyName "LocaleServices" -NotePropertyValue $localeServicesObject
    $childLocaleServicesObject | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "ChildLocaleServices"

    $tier0Object = New-Object -type psobject
    $tier0Object | Add-Member -NotePropertyName "display_name" -NotePropertyValue $instanceObject.edgeCluster.t0DisplayName
    $tier0Object | Add-Member -NotePropertyName "id" -NotePropertyValue $instanceObject.edgeCluster.t0DisplayName 
    $tier0Object | Add-Member -NotePropertyName "ha_mode" -NotePropertyValue $instanceObject.edgeCluster.haMode 
    $tier0Object | Add-Member -NotePropertyName "resource_type" -NotePropertyValue "Tier0"
    $tier0Object | Add-Member -NotePropertyName "children" -NotePropertyValue @($childLocaleServicesObject)

    $childTier0Object = New-Object -type psobject
    $childTier0Object | Add-Member -NotePropertyName 'Tier0' -NotePropertyValue $tier0Object
    $childTier0Object | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildTier0"
    # End Tier Child

    # Start Segment Children
    $teaming1AdvancedConfigObject = New-Object -type psobject
    $teaming1AdvancedConfigObject | Add-Member -NotePropertyName 'uplink_teaming_policy_name' -NotePropertyValue "teaming-1"

    $teaming2AdvancedConfigObject = New-Object -type psobject
    $teaming2AdvancedConfigObject | Add-Member -NotePropertyName 'uplink_teaming_policy_name' -NotePropertyValue "teaming-2"

    $childSegment1SegmentObject = New-Object -type psobject
    $childSegment1SegmentObject | Add-Member -NotePropertyName 'vlan_ids' -NotePropertyValue @($instanceObject.edgeCluster.uplink01VlanId)
    $childSegment1SegmentObject | Add-Member -NotePropertyName 'transport_zone_path' -NotePropertyValue "/infra/sites/default/enforcement-points/default/transport-zones/$($instanceObject.edgeCluster.vlanTransportZoneId)"
    $childSegment1SegmentObject | Add-Member -NotePropertyName 'path' -NotePropertyValue "/infra/segments/vlan-segment-teaming-1-$($instanceObject.edgeCluster.nodes.node1.name)"
    $childSegment1SegmentObject | Add-Member -NotePropertyName 'advanced_config' -NotePropertyValue $teaming1AdvancedConfigObject
    $childSegment1SegmentObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "Segment"
    $childSegment1SegmentObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue "vlan-segment-teaming-1-$($instanceObject.edgeCluster.nodes.node1.name)"
    $childSegment1SegmentObject | Add-Member -NotePropertyName 'id' -NotePropertyValue "vlan-segment-teaming-1-$($instanceObject.edgeCluster.nodes.node1.name)"
    $childSegment1Object = New-Object -type psobject
    $childSegment1Object | Add-Member -NotePropertyName 'Segment' -NotePropertyValue $childSegment1SegmentObject
    $childSegment1Object | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildSegment"

    $childSegment2SegmentObject = New-Object -type psobject
    $childSegment2SegmentObject | Add-Member -NotePropertyName 'vlan_ids' -NotePropertyValue @($instanceObject.edgeCluster.uplink02VlanId)
    $childSegment2SegmentObject | Add-Member -NotePropertyName 'transport_zone_path' -NotePropertyValue "/infra/sites/default/enforcement-points/default/transport-zones/$($instanceObject.edgeCluster.vlanTransportZoneId)"
    $childSegment2SegmentObject | Add-Member -NotePropertyName 'path' -NotePropertyValue "/infra/segments/vlan-segment-teaming-2-$($instanceObject.edgeCluster.nodes.node1.name)"
    $childSegment2SegmentObject | Add-Member -NotePropertyName 'advanced_config' -NotePropertyValue $teaming2AdvancedConfigObject
    $childSegment2SegmentObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "Segment"
    $childSegment2SegmentObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue "vlan-segment-teaming-2-$($instanceObject.edgeCluster.nodes.node1.name)"
    $childSegment2SegmentObject | Add-Member -NotePropertyName 'id' -NotePropertyValue "vlan-segment-teaming-2-$($instanceObject.edgeCluster.nodes.node1.name)"
    $childSegment2Object = New-Object -type psobject
    $childSegment2Object | Add-Member -NotePropertyName 'Segment' -NotePropertyValue $childSegment2SegmentObject
    $childSegment2Object | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildSegment"

    $childSegment3SegmentObject = New-Object -type psobject
    $childSegment3SegmentObject | Add-Member -NotePropertyName 'vlan_ids' -NotePropertyValue @($instanceObject.edgeCluster.uplink01VlanId)
    $childSegment3SegmentObject | Add-Member -NotePropertyName 'transport_zone_path' -NotePropertyValue "/infra/sites/default/enforcement-points/default/transport-zones/$($instanceObject.edgeCluster.vlanTransportZoneId)"
    $childSegment3SegmentObject | Add-Member -NotePropertyName 'path' -NotePropertyValue "/infra/segments/vlan-segment-teaming-1-$($instanceObject.edgeCluster.nodes.node2.name)"
    $childSegment3SegmentObject | Add-Member -NotePropertyName 'advanced_config' -NotePropertyValue $teaming1AdvancedConfigObject
    $childSegment3SegmentObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "Segment"
    $childSegment3SegmentObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue "vlan-segment-teaming-1-$($instanceObject.edgeCluster.nodes.node2.name)"
    $childSegment3SegmentObject | Add-Member -NotePropertyName 'id' -NotePropertyValue "vlan-segment-teaming-1-$($instanceObject.edgeCluster.nodes.node2.name)"
    $childSegment3Object = New-Object -type psobject
    $childSegment3Object | Add-Member -NotePropertyName 'Segment' -NotePropertyValue $childSegment3SegmentObject
    $childSegment3Object | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildSegment"

    $childSegment4SegmentObject = New-Object -type psobject
    $childSegment4SegmentObject | Add-Member -NotePropertyName 'vlan_ids' -NotePropertyValue @($instanceObject.edgeCluster.uplink02VlanId)
    $childSegment4SegmentObject | Add-Member -NotePropertyName 'transport_zone_path' -NotePropertyValue "/infra/sites/default/enforcement-points/default/transport-zones/$($instanceObject.edgeCluster.vlanTransportZoneId)"
    $childSegment4SegmentObject | Add-Member -NotePropertyName 'path' -NotePropertyValue "/infra/segments/vlan-segment-teaming-2-$($instanceObject.edgeCluster.nodes.node2.name)"
    $childSegment4SegmentObject | Add-Member -NotePropertyName 'advanced_config' -NotePropertyValue $teaming2AdvancedConfigObject
    $childSegment4SegmentObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "Segment"
    $childSegment4SegmentObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue "vlan-segment-teaming-2-$($instanceObject.edgeCluster.nodes.node2.name)"
    $childSegment4SegmentObject | Add-Member -NotePropertyName 'id' -NotePropertyValue "vlan-segment-teaming-2-$($instanceObject.edgeCluster.nodes.node2.name)"
    $childSegment4Object = New-Object -type psobject
    $childSegment4Object | Add-Member -NotePropertyName 'Segment' -NotePropertyValue $childSegment4SegmentObject
    $childSegment4Object | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildSegment"

    $externalIpAddressBlockObject = New-Object -type psobject
    $externalIpAddressBlockObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue 'IpAddressBlock'
    $externalIpAddressBlockObject | Add-Member -NotePropertyName 'visibility' -NotePropertyValue 'EXTERNAL'
    $externalIpAddressBlockObject | Add-Member -NotePropertyName 'cidr' -NotePropertyValue $instanceObject.edgeCluster.externalIpBlocks
    $externalIpAddressBlockObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue "External-ip-address-block-$($instanceObject.edgeCluster.externalIpBlocks)"
    $externalIpAddressBlockObject | Add-Member -NotePropertyName 'id' -NotePropertyValue (New-Guid).guid

    $externalChildIpAddressBlockObject = New-Object -type psobject
    $externalChildIpAddressBlockObject | Add-Member -NotePropertyName 'IpAddressBlock' -NotePropertyValue $externalIpAddressBlockObject
    $externalChildIpAddressBlockObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue 'ChildIpAddressBlock'

    $privateIpAddressBlockObject = New-Object -type psobject
    $privateIpAddressBlockObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue 'IpAddressBlock'
    $privateIpAddressBlockObject | Add-Member -NotePropertyName 'visibility' -NotePropertyValue 'PRIVATE'
    $privateIpAddressBlockObject | Add-Member -NotePropertyName 'cidr' -NotePropertyValue $instanceObject.edgeCluster.privateTgwIpBlocks
    $privateIpAddressBlockObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue "Private-ip-address-block-$($instanceObject.edgeCluster.privateTgwIpBlocks)"
    $privateIpAddressBlockObject | Add-Member -NotePropertyName 'id' -NotePropertyValue (New-Guid).guid

    $privateChildIpAddressBlockObject = New-Object -type psobject
    $privateChildIpAddressBlockObject | Add-Member -NotePropertyName 'IpAddressBlock' -NotePropertyValue $privateIpAddressBlockObject
    $privateChildIpAddressBlockObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue 'ChildIpAddressBlock'
  
    $childrenArray += $ChildResourceReferenceObject
    $childrenArray += $childTier0Object
    $childrenArray += $childSegment1Object
    $childrenArray += $childSegment2Object
    $childrenArray += $childSegment3Object
    $childrenArray += $childSegment4Object
    $childrenArray += $externalChildIpAddressBlockObject
    $childrenArray += $privateChildIpAddressBlockObject

    # End Segment Children

    # Start Create External Connection
    $GatewayConnectionObject = New-Object -type psobject
    $GatewayConnectionObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "GatewayConnection"
    $GatewayConnectionObject | Add-Member -NotePropertyName 'id' -NotePropertyValue "1b0a7021-abde-4b4f-9862-c18ce36b505c"
    $GatewayConnectionObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue "Gateway-connection-$($instanceObject.edgeCluster.t0DisplayName)"
    $GatewayConnectionObject | Add-Member -NotePropertyName 'tier0_path' -NotePropertyValue "/infra/tier-0s/$($instanceObject.edgeCluster.t0DisplayName)"

    $ChildGatewayConnectionObject = New-Object -type psobject
    $ChildGatewayConnectionObject | Add-Member -NotePropertyName 'GatewayConnection' -NotePropertyValue $GatewayConnectionObject
    $ChildGatewayConnectionObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildGatewayConnection"
    $childrenArray += $ChildGatewayConnectionObject

    # End Ceate External Connection

    # Start ChildVpcConnectivityProfile & ChildTransitGateway

    If ($instanceObject.version -like "9.0*")
    {
        If ($tier0Object.ha_mode -ne "ACTIVE_ACTIVE")
        {
            $snatValue = $true
        }
        else
        {
            $snatValue = $false
        }
    }
    else 
    {
        $snatValue = $true
    }
    
    $natConfigObject = New-Object -type psobject
    $natConfigObject | Add-Member -NotePropertyName 'enable_default_snat' -NotePropertyValue $snatValue

    $serviceGatwayObject = New-Object -type psobject
    $serviceGatwayObject | Add-Member -NotePropertyName 'edge_cluster_paths' -NotePropertyValue @("/infra/sites/default/enforcement-points/default/edge-clusters/$($instanceObject.edgeCluster.name)")
    $serviceGatwayObject | Add-Member -NotePropertyName 'enable' -NotePropertyValue $true
    $serviceGatwayObject | Add-Member -NotePropertyName 'nat_config' -NotePropertyValue $natConfigObject

    
    If ($componentInterrogationEnabled)
    {
        $vpcConnectivityProfileRevision = ((Get-NsxVpcConnectivityProfiles -nsxtUsername $nsxtManagerAdminUser -nsxtManagerFqdn $nsxtManagerFqdn -nsxtPassword $decodedNSXPassword) | Where-Object {$_.display_name -eq "Default VPC Connectivity Profile"})._revision
    }
    else {
        $vpcConnectivityProfileRevision = 0
    }
    $VpcConnectivityProfileObject = New-Object -type psobject
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'unique_id' -NotePropertyValue "8837db1b-4da3-4fa3-96bf-96cda11472d2"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName '_last_modified_user' -NotePropertyValue "Administrator"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName '_revision' -NotePropertyValue "$($vpcConnectivityProfileRevision)"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'owner_id' -NotePropertyValue "2527c603-904c-4acb-ad9c-5535ba0aa631"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName '_system_owned' -NotePropertyValue $false
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "VpcConnectivityProfile"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName '_protection' -NotePropertyValue "NOT_PROTECTED"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'realization_id' -NotePropertyValue "8837db1b-4da3-4fa3-96bf-96cda11472d2"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName '_last_modified_time' -NotePropertyValue 1742554717837
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'overridden' -NotePropertyValue $false
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'is_default' -NotePropertyValue $true
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue "Default VPC Connectivity Profile"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'remote_path' -NotePropertyValue ""
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName '_create_user' -NotePropertyValue "system"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'service_gateway' -NotePropertyValue $serviceGatwayObject
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName '_create_time' -NotePropertyValue 1741799452828
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'path' -NotePropertyValue "/orgs/default/projects/default/vpc-connectivity-profiles/default"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'marked_for_delete' -NotePropertyValue $false
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'transit_gateway_path' -NotePropertyValue "/orgs/default/projects/default/transit-gateways/default"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'parent_path' -NotePropertyValue "/orgs/default/projects/default"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'id' -NotePropertyValue "default"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'relative_path' -NotePropertyValue "default"
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'external_ip_blocks' -NotePropertyValue @("/infra/ip-blocks/$($externalIpAddressBlockObject.id)")
    $VpcConnectivityProfileObject | Add-Member -NotePropertyName 'private_tgw_ip_blocks' -NotePropertyValue @("/infra/ip-blocks/$($privateIpAddressBlockObject.id)")

    $ChildVpcConnectivityProfileObject = New-Object -type psobject
    $ChildVpcConnectivityProfileObject | Add-Member -NotePropertyName 'VpcConnectivityProfile' -NotePropertyValue $VpcConnectivityProfileObject
    $ChildVpcConnectivityProfileObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildVpcConnectivityProfile"

    $TransitGatewayAttachmentObject = New-Object -type psobject
    $TransitGatewayAttachmentObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "TransitGatewayAttachment"
    $TransitGatewayAttachmentObject | Add-Member -NotePropertyName 'id' -NotePropertyValue "af6f2717-dd15-467e-9ba9-ec6f27977dc0"
    $TransitGatewayAttachmentObject | Add-Member -NotePropertyName 'connection_path' -NotePropertyValue "/infra/gateway-connections/1b0a7021-abde-4b4f-9862-c18ce36b505c"

    $ChildTransitGatewayAttachmentObject = New-Object -type psobject
    $ChildTransitGatewayAttachmentObject | Add-Member -NotePropertyName 'TransitGatewayAttachment' -NotePropertyValue $TransitGatewayAttachmentObject
    $ChildTransitGatewayAttachmentObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildTransitGatewayAttachment"

    If ($componentInterrogationEnabled)
    {
        $transitGatewayRevision = ((Get-NsxTransitGateways -nsxtUsername $nsxtManagerAdminUser -nsxtManagerFqdn $nsxtManagerFqdn -nsxtPassword $decodedNSXPassword) | Where-Object {$_.display_name -eq "Default Transit Gateway"})._revision
    }
    else {
        $transitGatewayRevision = 0
    }

    $TransitGatewayObject = New-Object -type psobject
    $TransitGatewayObject | Add-Member -NotePropertyName 'unique_id' -NotePropertyValue "e518bda4-a011-448b-b5e8-99f2746546ea"
    $TransitGatewayObject | Add-Member -NotePropertyName '_last_modified_user' -NotePropertyValue "admin"
    $TransitGatewayObject | Add-Member -NotePropertyName '_revision' -NotePropertyValue "$($transitGatewayRevision)"
    $TransitGatewayObject | Add-Member -NotePropertyName 'owner_id' -NotePropertyValue "2527c603-904c-4acb-ad9c-5535ba0aa631"
    $TransitGatewayObject | Add-Member -NotePropertyName '_system_owned' -NotePropertyValue $false
    $TransitGatewayObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "TransitGateway"
    $TransitGatewayObject | Add-Member -NotePropertyName '_protection' -NotePropertyValue "NOT_PROTECTED"
    $TransitGatewayObject | Add-Member -NotePropertyName 'realization_id' -NotePropertyValue "e518bda4-a011-448b-b5e8-99f2746546ea"
    $TransitGatewayObject | Add-Member -NotePropertyName '_last_modified_time' -NotePropertyValue 1742575290271
    $TransitGatewayObject | Add-Member -NotePropertyName 'overridden' -NotePropertyValue $false
    $TransitGatewayObject | Add-Member -NotePropertyName 'is_default' -NotePropertyValue $true
    $TransitGatewayObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue "Default Transit Gateway"
    $TransitGatewayObject | Add-Member -NotePropertyName 'remote_path' -NotePropertyValue ""
    $TransitGatewayObject | Add-Member -NotePropertyName 'transit_subnets' -NotePropertyValue @($instanceObject.edgeCluster.transitSubnet)
    $TransitGatewayObject | Add-Member -NotePropertyName '_create_user' -NotePropertyValue "system"
    $TransitGatewayObject | Add-Member -NotePropertyName '_create_time' -NotePropertyValue 1741799452768
    $TransitGatewayObject | Add-Member -NotePropertyName 'path' -NotePropertyValue "/orgs/default/projects/default/transit-gateways/default"
    $TransitGatewayObject | Add-Member -NotePropertyName 'marked_for_delete' -NotePropertyValue $false
    $TransitGatewayObject | Add-Member -NotePropertyName 'parent_path' -NotePropertyValue "/orgs/default/projects/default"
    $TransitGatewayObject | Add-Member -NotePropertyName 'id' -NotePropertyValue "default"
    $TransitGatewayObject | Add-Member -NotePropertyName 'relative_path' -NotePropertyValue "default"
    $TransitGatewayObject | Add-Member -NotePropertyName 'children' -NotePropertyValue @($ChildTransitGatewayAttachmentObject)

    $ChildTransitGatewayObject = New-Object -type psobject
    $ChildTransitGatewayObject | Add-Member -NotePropertyName 'TransitGateway' -NotePropertyValue $TransitGatewayObject
    $ChildTransitGatewayObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildTransitGateway"

    $ChildResourceReferenceObject2 = New-Object -type psobject
    $ChildResourceReferenceObject2 | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "ChildResourceReference"
    $ChildResourceReferenceObject2 | Add-Member -NotePropertyName 'id' -NotePropertyValue "default"
    $ChildResourceReferenceObject2 | Add-Member -NotePropertyName 'target_type' -NotePropertyValue "Project"
    $ChildResourceReferenceObject2 | Add-Member -NotePropertyName 'children' -NotePropertyValue @($ChildVpcConnectivityProfileObject,$ChildTransitGatewayObject)

    $singleApiChildrenArray = @()
    $singleApiChildrenArray += [PSCustomObject]@{
        'resource_type' = "ChildResourceReference"
        'id' = "default"
        'target_type' = "Infra"
        'children' = $childrenArray
    }
    $singleApiChildrenArray += [PSCustomObject]@{
        'resource_type' = "ChildResourceReference"
        'id' = "default"
        'target_type' = "Org"
        'children' = @($ChildResourceReferenceObject2)
    }

    $singleApiObject = New-Object -type psobject
    $singleApiObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue "OrgRoot"
    $singleApiObject | Add-Member -NotePropertyName 'children' -NotePropertyValue $singleApiChildrenArray
    If ($platformTools)
    {
        LogMessage -Type INFO -Message "[$jumpboxName] Exporting the Edge Deployment JSON to edgeDeploymentSpec-$($instanceObject.edgeCluster.name).json"
    }
    else
    {
        LogMessage -Type INFO -Message "Exporting the Edge Deployment JSON to ctgwDeploymentSpec-$($instanceObject.edgeCluster.name).json"
    }    
    ConvertTo-Json $singleApiObject -depth 20 | Out-File "ctgwDeploymentSpec-$($instanceObject.edgeCluster.name).json"
}

Function New-DistributedTransitGatewayJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$instanceObject,
        [Parameter (Mandatory = $false)] [Switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [Switch]$platformTools,
        [Parameter (Mandatory = $false)] [Bool]$componentInterrogationEnabled,
        [Parameter (Mandatory = $false)] [String]$outputDirectory = (Get-Location).Path
    )

    $vnaCluster = $instanceObject.vnaCluster
    $network = $instanceObject.az1.rack1.network
    $vsphereCluster = @($instanceObject.vsphereClusters)[0]
    $clusterName = $vnaCluster.name
    $missingValues = @($null, "", "Value Missing", "Not Required")
    If ($clusterName -in $missingValues -or $clusterName -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_.-]*$' -or $vnaCluster.formFactor -in $missingValues)
    {
        Throw "A VNA cluster name and form factor are required for '$($instanceObject.domainName)'."
    }

    $datastoreName = $vsphereCluster.vsanDatastore
    If ($vsphereCluster.storageModel -like 'NFS*')
    {
        $datastoreName = $vsphereCluster.nfsDatastoreName
    }
    $portGroupName = $vsphereCluster.portGroupNames.az1.mgmtVm
    If ($vsphereCluster.clusterName -in $missingValues -or $datastoreName -in $missingValues -or $portGroupName -in $missingValues)
    {
        Throw "The target vSphere cluster, datastore and AZ1 VM management port group are required for '$clusterName'."
    }

    $vlanId = 0
    $dtgwPrefix = 0
    $gatewayAddress = $null
    If (![int]::TryParse($network.dtgwVlanID, [ref]$vlanId) -or $vlanId -notin (0..4094) -or
        ![int]::TryParse(($network.dtgwCidr -split '/', 2)[1], [ref]$dtgwPrefix) -or $dtgwPrefix -lt 0 -or $dtgwPrefix -gt 32 -or
        ![ipaddress]::TryParse($network.dtgwGw, [ref]$gatewayAddress) -or $gatewayAddress.AddressFamily -ne 'InterNetwork')
    {
        Throw "A valid distributed gateway VLAN and IPv4 gateway CIDR are required for '$clusterName'."
    }
    $dtgwGatewayCidr = "$gatewayAddress/$dtgwPrefix"

    $managementGateway = $null
    If (![ipaddress]::TryParse($network.mgmtVmGw, [ref]$managementGateway) -or $managementGateway.AddressFamily -ne 'InterNetwork')
    {
        Throw "An IPv4 VM management gateway is required for '$clusterName'."
    }

    $vnaNodes = ForEach ($node in 'A','B')
    {
        $fqdn = $vnaCluster."node${node}Fqdn"
        $ipAddress = $null
        $cidr = $vnaCluster."node${node}Cidr"
        If ($cidr -in $missingValues)
        {
            $cidr = $network.mgmtVmCidr
        }
        $prefixLength = 0
        If ($fqdn -in $missingValues -or $fqdn -notmatch '^[a-zA-Z0-9][a-zA-Z0-9-]*(\.[a-zA-Z0-9][a-zA-Z0-9-]*)+$' -or
            ![ipaddress]::TryParse($vnaCluster."node${node}IpAddress", [ref]$ipAddress) -or $ipAddress.AddressFamily -ne 'InterNetwork' -or
            ![int]::TryParse(($cidr -split '/', 2)[1], [ref]$prefixLength) -or $prefixLength -lt 0 -or $prefixLength -gt 32)
        {
            Throw "VNA node $node in '$clusterName' requires a FQDN and a static IPv4 management address with a prefix."
        }
        $nodeSubnet = Get-NetworkDetailsFromGateway -gatewayCidr "$ipAddress/$prefixLength"
        $gatewaySubnet = Get-NetworkDetailsFromGateway -gatewayCidr "$managementGateway/$prefixLength"
        If ($nodeSubnet.cidr -ne $gatewaySubnet.cidr -or $ipAddress.Equals($managementGateway))
        {
            Throw "VNA node $node management address '$ipAddress/$prefixLength' must share a subnet with gateway '$managementGateway'."
        }

        [PSCustomObject]@{
            'id' = ($fqdn -split '\.', 2)[0]
            'fqdn' = $fqdn
            'ipAddress' = $ipAddress.ToString()
            'prefixLength' = $prefixLength
        }
    }
    If ($vnaNodes[0].id -eq $vnaNodes[1].id -or $vnaNodes[0].ipAddress -eq $vnaNodes[1].ipAddress)
    {
        Throw "The two VNAs in '$clusterName' require distinct node names and management addresses."
    }

    If (!$userPromptBypass -and !$platformTools -and !$PSBoundParameters.ContainsKey('componentInterrogationEnabled'))
    {
        Do
        {
            LogMessage -Type QUESTION -Message "Retrieve VNA placement IDs and DTGW configuration from NSX Manager? (Y/N): " -skipnewline
            $componentInterrogationResponse = Read-Host
        } Until ($componentInterrogationResponse -in 'Y', 'N')
        $componentInterrogationEnabled = $componentInterrogationResponse -eq 'Y'
    }

    If ($componentInterrogationEnabled)
    {
        $nsxtManagerFqdn = $instanceObject.nsxtManager.fqdn
        $nsxtUsername = $instanceObject.nsxtManager.adminUser
        $nsxtPassword = $instanceObject.nsxtManager.adminPassword
        $vCenterFqdn = $instanceObject.vcenterServer.fqdn
        $vCenterAddresses = @($vCenterFqdn, $instanceObject.vcenterServer.ipAddress)
        If (!$platformTools -and !$userPromptBypass)
        {
            LogMessage -Type INFO -Message "NSX Manager FQDN [$nsxtManagerFqdn]: " -skipnewline
            $managerInput = Read-Host
            If ($managerInput)
            {
                $nsxtManagerFqdn = $managerInput
            }
            LogMessage -Type INFO -Message "NSX Manager Administrator [$nsxtUsername]: " -skipnewline
            $usernameInput = Read-Host
            If ($usernameInput)
            {
                $nsxtUsername = $usernameInput
            }
            LogMessage -Type INFO -Message "NSX Manager Administrator password: " -skipnewline
            $securePassword = Read-Host -AsSecureString
            $nsxtPassword = New-DecodedPassword -securePassword $securePassword
            LogMessage -Type INFO -Message "vCenter FQDN [$vCenterFqdn]: " -skipnewline
            $vCenterInput = Read-Host
            If ($vCenterInput)
            {
                $vCenterFqdn = $vCenterInput
                $vCenterAddresses = @($vCenterFqdn)
            }
        }
        If ($nsxtManagerFqdn -in $missingValues -or $nsxtUsername -in $missingValues -or $nsxtPassword -in $missingValues -or $vCenterFqdn -in $missingValues)
        {
            Throw "NSX Manager credentials and a vCenter FQDN are required for live component interrogation."
        }

        $headers = New-BasicAuthHeader -username $nsxtUsername -password $nsxtPassword
        $nsxUri = "https://$($nsxtManagerFqdn)"
        $request = @{ Method = 'GET'; Headers = $headers; ErrorAction = 'Stop'; TimeoutSec = 60 }
        $computeManagers = Invoke-RestMethod @request -Uri "$nsxUri/api/v1/fabric/compute-managers"
        $computeManager = @($computeManagers.results | Where-Object { $_.server -and $_.server -in $vCenterAddresses })
        If ($computeManager.Count -ne 1 -or !$computeManager[0].id)
        {
            Throw "Expected one NSX compute manager for vCenter '$vCenterFqdn'."
        }
        $computeManagerId = $computeManager[0].id
        $computeCollections = Get-NsxComputeCollections -nsxtManagerFqdn $nsxtManagerFqdn -nsxtUsername $nsxtUsername -nsxtPassword $nsxtPassword
        $computeCollection = @($computeCollections | Where-Object {
            $_.origin_id -eq $computeManagerId -and $_.origin_type -eq 'VC_Cluster' -and $_.display_name -eq $vsphereCluster.clusterName
        })
        If ($computeCollection.Count -ne 1 -or !$computeCollection[0].cm_local_id -or !$computeCollection[0].external_id)
        {
            Throw "Expected one NSX compute collection for cluster '$($vsphereCluster.clusterName)' in '$vCenterFqdn'."
        }

        $computeCollectionId = [uri]::EscapeDataString($computeCollection[0].external_id)
        $computeCollectionUri = "$nsxUri/api/v1/fabric/compute-collections/$computeCollectionId"
        $storageResources = Invoke-RestMethod @request -Uri "$computeCollectionUri/storage-resources?source=realtime"
        $datastore = @($storageResources.storage_resources | Where-Object { $_.name -eq $datastoreName })
        If ($datastore.Count -ne 1 -or !$datastore[0].target_id)
        {
            Throw "Expected one datastore '$datastoreName' accessible from '$($vsphereCluster.clusterName)'."
        }
        $storageId = [uri]::EscapeDataString($datastore[0].target_id)
        $networkResources = Invoke-RestMethod @request -Uri "$computeCollectionUri/network-resources?storage_id=$storageId&ignore_lspg=true&source=realtime"
        $portGroup = @($networkResources.network_resources_hosts.network_resource | Where-Object { $_.name -eq $portGroupName })
        If ($portGroup.Count -ne 1 -or !$portGroup[0].target_id)
        {
            Throw "Expected one management port group '$portGroupName' available with datastore '$datastoreName'."
        }
        $computeId = $computeCollection[0].cm_local_id
        $datastoreId = $datastore[0].target_id
        $managementNetworkId = $portGroup[0].target_id
    }
    Else
    {
        $computeManagerId = '<-- ENTER NSX COMPUTE MANAGER ID -->'
        $computeId = '<-- ENTER CLUSTER OR RESOURCE POOL ID -->'
        $datastoreId = '<-- ENTER DATASTORE ID -->'
        $managementNetworkId = '<-- ENTER VM MANAGEMENT NETWORK ID -->'
    }

    $applianceChildren = ForEach ($node in $vnaNodes)
    {
        [PSCustomObject]@{
            'resource_type' = 'ChildBaseNetworkAppliance'
            'BaseNetworkAppliance' = [PSCustomObject]@{
                'resource_type' = 'VirtualNetworkAppliance'
                'id' = $node.id
                'display_name' = $node.id
                'hostname' = $node.fqdn
                'credentials' = @{}
                'vm_deployment_config' = [PSCustomObject]@{
                    'compute_manager_id' = $computeManagerId
                    'cluster_or_resource_pool_id' = $computeId
                    'datastore_id' = $datastoreId
                }
                'management_interface' = [PSCustomObject]@{
                    'network_id' = $managementNetworkId
                    'ip_assignment_specs' = @([PSCustomObject]@{
                        'ip_assignment_type' = 'StaticIpv4'
                        'management_port_subnets' = @([PSCustomObject]@{
                            'ip_addresses' = @($node.ipAddress)
                            'prefix_length' = $node.prefixLength
                        })
                        'default_gateway' = @($managementGateway.ToString())
                    })
                }
            }
        }
    }
    $vnaClusterObject = New-Object -TypeName psobject
    $vnaClusterObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue 'VirtualNetworkApplianceCluster'
    $vnaClusterObject | Add-Member -NotePropertyName 'id' -NotePropertyValue $clusterName
    $vnaClusterObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue $clusterName
    $vnaClusterObject | Add-Member -NotePropertyName 'appliance_form_factor' -NotePropertyValue $vnaCluster.formFactor
    $vnaClusterObject | Add-Member -NotePropertyName 'children' -NotePropertyValue @($applianceChildren)
    $clusterPath = "/infra/sites/default/enforcement-points/default/virtual-network-appliance-clusters/$clusterName"

    $projectPath = '/orgs/default/projects/default'
    $gatewayPath = "$projectPath/transit-gateways/default"
    $profilePath = "$projectPath/vpc-connectivity-profiles/default"
    If ($componentInterrogationEnabled)
    {
        $transitGateway = Invoke-RestMethod @request -Uri "$nsxUri/policy/api/v1$gatewayPath"
        $connectivityProfile = Invoke-RestMethod @request -Uri "$nsxUri/policy/api/v1$profilePath"
        If ($null -eq $transitGateway._revision -or $null -eq $connectivityProfile._revision)
        {
            Throw 'NSX did not return a revision for the default transit gateway or VPC connectivity profile.'
        }
        If ($connectivityProfile.transit_gateway_path -and $connectivityProfile.transit_gateway_path -ne $gatewayPath)
        {
            Throw "The default VPC connectivity profile points to '$($connectivityProfile.transit_gateway_path)' instead of '$gatewayPath'."
        }
    }
    Else
    {
        $transitGateway = [PSCustomObject]@{
            'resource_type' = 'TransitGateway'
            'id' = 'default'
            '_revision' = '<-- ENTER CURRENT TRANSIT GATEWAY REVISION -->'
            'transit_subnets' = @('<-- COPY CURRENT TRANSIT SUBNETS -->')
        }
        $connectivityProfile = [PSCustomObject]@{
            'resource_type' = 'VpcConnectivityProfile'
            'id' = 'default'
            '_revision' = '<-- ENTER CURRENT VPC CONNECTIVITY PROFILE REVISION -->'
            'external_ip_blocks' = @('<-- COPY CURRENT EXTERNAL IP BLOCK PATHS -->')
            'private_tgw_ip_blocks' = @('<-- COPY CURRENT PRIVATE TRANSIT GATEWAY IP BLOCK PATHS -->')
        }
    }

    $serviceGateway = $connectivityProfile.service_gateway
    If (!$serviceGateway)
    {
        $serviceGateway = New-Object -TypeName psobject
    }
    If ($serviceGateway.edge_cluster_paths | Where-Object { $_ -and $_ -ne $clusterPath })
    {
        Throw "The default VPC connectivity profile already references another service gateway cluster."
    }
    $serviceGateway | Add-Member -NotePropertyName 'edge_cluster_paths' -NotePropertyValue @($clusterPath) -Force
    $serviceGateway | Add-Member -NotePropertyName 'enable' -NotePropertyValue $true -Force
    $natConfig = $serviceGateway.nat_config
    If (!$natConfig)
    {
        $natConfig = New-Object -TypeName psobject
    }
    $natConfig | Add-Member -NotePropertyName 'enable_default_snat' -NotePropertyValue $true -Force
    $serviceGateway | Add-Member -NotePropertyName 'nat_config' -NotePropertyValue $natConfig -Force
    $connectivityProfile | Add-Member -NotePropertyName 'service_gateway' -NotePropertyValue $serviceGateway -Force
    $connectivityProfile | Add-Member -NotePropertyName 'transit_gateway_path' -NotePropertyValue $gatewayPath -Force

    $externalIpBlockPaths = @($connectivityProfile.external_ip_blocks | Where-Object { $_ })
    $externalIpBlockCidr = ([String]$vnaCluster.externalIpBlocks).Trim()
    $externalChildIpAddressBlockObject = $null
    If ($externalIpBlockCidr -notin $missingValues)
    {
        $blockAddress, $blockPrefix = $externalIpBlockCidr -split '/', 2
        $externalIpAddress = $null
        $externalPrefixLength = 0
        If (![ipaddress]::TryParse($blockAddress, [ref]$externalIpAddress) -or $externalIpAddress.AddressFamily -ne 'InterNetwork' -or
            ![int]::TryParse($blockPrefix, [ref]$externalPrefixLength) -or $externalPrefixLength -lt 0 -or $externalPrefixLength -gt 32)
        {
            Throw "The external IP block '$externalIpBlockCidr' for '$clusterName' must be an IPv4 CIDR."
        }
        $externalIpBlockCidr = (Get-NetworkDetailsFromGateway -gatewayCidr "$externalIpAddress/$externalPrefixLength").cidr
        $externalIpBlockId = 'dtgw-external-ip-block-' + ($externalIpBlockCidr -replace '[./]', '-')
        $externalIpBlockPath = "/infra/ip-blocks/$externalIpBlockId"
        $existingBlock = $null
        If ($componentInterrogationEnabled)
        {
            $ipBlocksUri = "$nsxUri/policy/api/v1/infra/ip-blocks"
            $pageUri = $ipBlocksUri
            $matchingBlocks = @(
                Do
                {
                    $page = Invoke-RestMethod @request -Uri $pageUri
                    $page.results | Where-Object { $_.cidr -eq $externalIpBlockCidr -or $_.id -eq $externalIpBlockId }
                    $cursor = $page.cursor
                    If ($cursor)
                    {
                        $pageUri = "${ipBlocksUri}?cursor=$([Uri]::EscapeDataString($cursor))"
                    }
                } While ($cursor)
            )
            ForEach ($profileBlockPath in $externalIpBlockPaths | Where-Object { $_ -like "$projectPath/infra/ip-blocks/*" })
            {
                $profileBlock = Invoke-RestMethod @request -Uri "$nsxUri/policy/api/v1$profileBlockPath"
                If ($profileBlock.cidr -eq $externalIpBlockCidr)
                {
                    $matchingBlocks += $profileBlock
                }
            }

            $matchingExternalBlocks = @($matchingBlocks | Where-Object { $_.cidr -eq $externalIpBlockCidr -and $_.visibility -eq 'EXTERNAL' })
            $attachedBlock = $matchingExternalBlocks | Where-Object { $_.path -in $externalIpBlockPaths } | Select-Object -First 1
            If ($attachedBlock)
            {
                $existingBlock = $attachedBlock
            }
            ElseIf ($matchingExternalBlocks.Count -eq 1)
            {
                $existingBlock = $matchingExternalBlocks[0]
            }
            ElseIf ($matchingBlocks.Count)
            {
                Throw "NSX has conflicting or ambiguous IP blocks for '$externalIpBlockCidr'."
            }
        }
        If ($existingBlock)
        {
            $externalIpBlockPath = $existingBlock.path
        }
        Else
        {
            $externalIpAddressBlockObject = New-Object -TypeName psobject
            $externalIpAddressBlockObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue 'IpAddressBlock'
            $externalIpAddressBlockObject | Add-Member -NotePropertyName 'visibility' -NotePropertyValue 'EXTERNAL'
            $externalIpAddressBlockObject | Add-Member -NotePropertyName 'cidr' -NotePropertyValue $externalIpBlockCidr
            $externalIpAddressBlockObject | Add-Member -NotePropertyName 'display_name' -NotePropertyValue "External-ip-address-block-$externalIpBlockCidr"
            $externalIpAddressBlockObject | Add-Member -NotePropertyName 'id' -NotePropertyValue $externalIpBlockId

            $externalChildIpAddressBlockObject = New-Object -TypeName psobject
            $externalChildIpAddressBlockObject | Add-Member -NotePropertyName 'IpAddressBlock' -NotePropertyValue $externalIpAddressBlockObject
            $externalChildIpAddressBlockObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue 'ChildIpAddressBlock'
        }
        If ($externalIpBlockPath -notin $externalIpBlockPaths)
        {
            $externalIpBlockPaths += $externalIpBlockPath
        }
    }
    If (!$externalIpBlockPaths.Count)
    {
        Throw "Default outbound SNAT requires an external IP block. Set 'vnaCluster.externalIpBlocks' in the domain settings or attach an external IP block to the default VPC connectivity profile."
    }
    $connectivityProfile | Add-Member -NotePropertyName 'external_ip_blocks' -NotePropertyValue $externalIpBlockPaths -Force

    $connection = @()
    $attachment = @()
    $connectionId = "distributed-vlan-connection-$vlanId"
    $attachmentId = "distributed-vlan-$vlanId"
    If ($componentInterrogationEnabled)
    {
        $connections = Invoke-RestMethod @request -Uri "$nsxUri/policy/api/v1/infra/distributed-vlan-connections"
        $connection = @($connections.results | Where-Object { $_.vlan_id -eq $vlanId })
        If ($connection.Count -gt 1 -or ($connection.Count -eq 1 -and $dtgwGatewayCidr -notin $connection[0].gateway_addresses))
        {
            Throw "VLAN $vlanId already has a distributed connection with a different or ambiguous gateway."
        }
        If ($connection.Count -eq 1)
        {
            $connectionId = $connection[0].id
        }
        $connectionPath = "/infra/distributed-vlan-connections/$connectionId"
        $attachments = Invoke-RestMethod @request -Uri "$nsxUri/policy/api/v1$gatewayPath/attachments"
        $attachment = @($attachments.results | Where-Object { $_.connection_path -eq $connectionPath })
        If ($attachment.Count -gt 1)
        {
            Throw "Multiple attachments reference '$connectionPath' on the default transit gateway."
        }
        If ($attachment.Count -eq 1)
        {
            $attachmentId = $attachment[0].id
        }
    }
    $connectionPath = "/infra/distributed-vlan-connections/$connectionId"
    If (!$attachment.Count)
    {
        $transitGateway | Add-Member -NotePropertyName 'children' -NotePropertyValue @([PSCustomObject]@{
            'resource_type' = 'ChildTransitGatewayAttachment'
            'TransitGatewayAttachment' = [PSCustomObject]@{
                'resource_type' = 'TransitGatewayAttachment'
                'id' = $attachmentId
                'connection_path' = $connectionPath
            }
        }) -Force
    }

    $infraChildren = @([PSCustomObject]@{
        'resource_type' = 'ChildResourceReference'
        'id' = 'default'
        'target_type' = 'Site'
        'children' = @([PSCustomObject]@{
            'resource_type' = 'ChildResourceReference'
            'id' = 'default'
            'target_type' = 'EnforcementPoint'
            'children' = @([PSCustomObject]@{
                'resource_type' = 'ChildVirtualNetworkApplianceCluster'
                'VirtualNetworkApplianceCluster' = $vnaClusterObject
            })
        })
    })
    If (!$connection.Count)
    {
        $infraChildren += [PSCustomObject]@{
            'resource_type' = 'ChildDistributedVlanConnection'
            'DistributedVlanConnection' = [PSCustomObject]@{
                'resource_type' = 'DistributedVlanConnection'
                'id' = $connectionId
                'display_name' = "Distributed-vlan-connection-$vlanId"
                'vlan_id' = $vlanId
                'gateway_addresses' = @($dtgwGatewayCidr)
            }
        }
    }

    If ($externalChildIpAddressBlockObject)
    {
        $infraChildren += $externalChildIpAddressBlockObject
    }

    $projectChildren = @([PSCustomObject]@{
        'resource_type' = 'ChildVpcConnectivityProfile'
        'VpcConnectivityProfile' = $connectivityProfile
    })
    If (!$attachment.Count)
    {
        $projectChildren += [PSCustomObject]@{
            'resource_type' = 'ChildTransitGateway'
            'TransitGateway' = $transitGateway
        }
    }
    $deploymentObject = New-Object -TypeName psobject
    $deploymentObject | Add-Member -NotePropertyName 'resource_type' -NotePropertyValue 'OrgRoot'
    $deploymentObject | Add-Member -NotePropertyName 'children' -NotePropertyValue @(
        [PSCustomObject]@{
            'resource_type' = 'ChildResourceReference'
            'id' = 'default'
            'target_type' = 'Infra'
            'children' = $infraChildren
        },
        [PSCustomObject]@{
            'resource_type' = 'ChildResourceReference'
            'id' = 'default'
            'target_type' = 'Org'
            'children' = @([PSCustomObject]@{
                'resource_type' = 'ChildResourceReference'
                'id' = 'default'
                'target_type' = 'Project'
                'children' = $projectChildren
            })
        }
    )

    $directory = New-Item -ItemType Directory -Path $outputDirectory -Force -ErrorAction Stop
    $outputPath = Join-Path $directory.FullName "dtgwDeploymentSpec-$clusterName.json"
    If (!$componentInterrogationEnabled)
    {
        LogMessage -Type WARNING -Message "The DTGW template contains placeholders. Use live interrogation to create a deployment-ready spec with the current NSX configuration."
    }
    LogMessage -Type INFO -Message "Exporting the DTGW deployment JSON to '$outputPath'"
    ConvertTo-Json $deploymentObject -Depth 30 | Out-File -LiteralPath $outputPath -Encoding utf8 -ErrorAction Stop

    Return [PSCustomObject]@{
        'path' = $outputPath
        'clusterPath' = $clusterPath
        'nodePaths' = @($vnaNodes | ForEach-Object { "$clusterPath/virtual-network-appliances/$($_.id)" })
        'attachmentPath' = "$gatewayPath/attachments/$attachmentId"
    }
}
#EndRegion Transit Gateways

#Region Ops & Automation SDDC Manager
Function New-DayNOpsAndAutomationJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$sharedInstanceObject
    )

    $vcfOperationsManagementSpecObject = @()
    $vcfOperationsManagementSpecObject += [pscustomobject]@{
        'hostname' = $sharedInstanceObject.fleetManager.fqdn
        'rootUserPassword' = $sharedInstanceObject.fleetManager.rootUserPassword
        'adminUserPassword' = $sharedInstanceObject.fleetManager.adminUserPassword
        'useExistingDeployment' = $false
    }
    
    $vcfOpsNodesObject = @()
    If ($sharedInstanceObject.operations.fleetManagementDeploymentModel -eq "Standard")
    {
        $vcfOpsNodesObject += [pscustomobject]@{
            'hostname' = $sharedInstanceObject.operations.nodeAFqdn
            'type' = 'master'
            'rootUserPassword' = $sharedInstanceObject.operations.rootUserPassword
        }
    }
    elseif ($sharedInstanceObject.operations.fleetManagementDeploymentModel -eq "Cluster")
    {
        $vcfOpsNodesObject += [pscustomobject]@{
            'hostname' = $sharedInstanceObject.operations.nodeAFqdn
            'type' = 'master'
            'rootUserPassword' = $sharedInstanceObject.operations.rootUserPassword
        }
        $vcfOpsNodesObject += [pscustomobject]@{
            'hostname' = $sharedInstanceObject.operations.nodeBFqdn
            'type' = 'replica'
            'rootUserPassword' = $sharedInstanceObject.operations.rootUserPassword
        }
        $vcfOpsNodesObject += [pscustomobject]@{
            'hostname' = $sharedInstanceObject.operations.nodeCFqdn
            'type' = 'data'
            'rootUserPassword' = $sharedInstanceObject.operations.rootUserPassword
        }
    }
    
    $vcfOperationsSpecObject = @()
    $vcfOperationsSpecObject += [pscustomobject]@{
        'nodes' = $vcfOpsNodesObject
        'adminUserPassword' = $sharedInstanceObject.operations.adminUserPassword
        'applianceSize' = $sharedInstanceObject.operations.applianceSize
        'useExistingDeployment' = $false
        'loadBalancerFqdn' = $sharedInstanceObject.operations.vipFqdn
    }
    
    $vcfOperationsCloudProxySpecObject = @()
    $vcfOperationsCloudProxySpecObject += [pscustomobject]@{
        'hostname' = $sharedInstanceObject.operations.opsCollectorFqdn
        'rootUserPassword' = $sharedInstanceObject.operations.opsCollectorRootUserPassword
        'applianceSize' = $sharedInstanceObject.operations.collectorApplianceSize
        'useExistingDeployment' = $false
    }
    
    #vcfAutomationSpecObject
    $ipPoolObject = @()
    $ipPoolObject += $sharedInstanceObject.automation.nodeAIpAddress
    $ipPoolObject += $sharedInstanceObject.automation.nodeBIpAddress
    If ($sharedInstanceObject.automation.fleetManagementDeploymentModel -eq "Cluster")
    {
        $ipPoolObject += $sharedInstanceObject.automation.nodeCIpAddress
        $ipPoolObject += $sharedInstanceObject.automation.extraNodeIpAddress    
    }
    $vcfAutomationSpecObject = @()
    $vcfAutomationSpecObject += [pscustomobject]@{
        'hostname' = $sharedInstanceObject.automation.vipFqdn   
        'adminUserPassword' = $sharedInstanceObject.automation.adminUserPassword
        'nodePrefix' = $sharedInstanceObject.automation.vcfaNodePrefix
        'useExistingDeployment' = $false
        'ipPool' = $ipPoolObject
        'internalClusterCidr' = $sharedInstanceObject.automation.internalClusterCidr
    }
    
    $localRegionNetworkObject = @()
    $localRegionNetworkObject += [pscustomobject]@{
        'networkName' = $sharedInstanceObject.operations.collectorMgmtPortgroup
        'subnetMask' = $sharedInstanceObject.operations.collectorMgmtSubnetMask
        'gateway' = $sharedInstanceObject.operations.collectorMgmtGw
    }

    $xRegionNetworkObject = @()
    $xRegionNetworkObject += [pscustomobject]@{
        'networkName' = $sharedInstanceObject.operations.fltMgmtPortgroup
        'subnetMask' = $sharedInstanceObject.operations.fltMgmtSubnetMask
        'gateway' = $sharedInstanceObject.operations.fltMgmtGw
    }
    
    $vcfManagementComponentsInfrastructureSpecObject = @()
    $vcfManagementComponentsInfrastructureSpecObject += [pscustomobject]@{
        'localRegionNetwork' = ($localRegionNetworkObject | Select-Object -Skip 0)
        'xRegionNetwork' = ($xRegionNetworkObject | Select-Object -Skip 0)
    }
    
    $dayNOpsAndAutomationSpecObject = New-Object -TypeName psobject
    $dayNOpsAndAutomationSpecObject | Add-Member -notepropertyname 'vcfOperationsFleetManagementSpec' -notepropertyvalue ($vcfOperationsManagementSpecObject | Select-Object -Skip 0)
    $dayNOpsAndAutomationSpecObject | Add-Member -notepropertyname 'vcfOperationsSpec' -notepropertyvalue ($vcfOperationsSpecObject | Select-Object -Skip 0)
    $dayNOpsAndAutomationSpecObject | Add-Member -notepropertyname 'vcfOperationsCollectorSpec' -notepropertyvalue ($vcfOperationsCloudProxySpecObject | Select-Object -Skip 0)
    $dayNOpsAndAutomationSpecObject | Add-Member -notepropertyname 'vcfAutomationSpec' -notepropertyvalue ($vcfAutomationSpecObject | Select-Object -Skip 0)
    $dayNOpsAndAutomationSpecObject | Add-Member -notepropertyname 'vcfManagementComponentsInfrastructureSpec' -notepropertyvalue ($vcfManagementComponentsInfrastructureSpecObject | Select-Object -Skip 0)
    LogMessage -Type INFO -Message "Exporting the VCF Operations and Automation Post Bringup JSON to opsAutomation-dayNDeploymentSpec.json"
    ConvertTo-Json $dayNOpsAndAutomationSpecObject -depth 12 | Out-File -Encoding UTF8 -FilePath "opsAutomation-dayNDeploymentSpec.json"
}
#EndRegion Ops & Automation SDDC Manager

#Region Fleet Manager Supporting Functions
Function createBasicAuthHeader 
{
    $base64AuthInfo = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(("{0}:{1}" -f $username, $password))) # Create Basic Authentication Encoded Credentials
    $headers = @{"Accept" = "application/json" }
    $headers.Add("Authorization", "Basic $base64AuthInfo")
    $headers.Add("Content-Type", "application/json")
    $headers
}

Function Request-FleetManagerToken 
{
    Param (
        [Parameter (Mandatory = $true)] [ValidateNotNullOrEmpty()] [String]$fqdn,
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$username,
        [Parameter (Mandatory = $false)] [ValidateNotNullOrEmpty()] [String]$password
    )

    

    Try {
        $uri = "https://$fqdn/lcmversion"
        if ($PSEdition -eq 'Core') {
            $fmResponse = Invoke-WebRequest -Method GET -Uri $uri -Headers $fmHeaders -SkipCertificateCheck -UseBasicParsing # PS Core has -SkipCertificateCheck implemented, PowerShell 5.x does not
        } else {
            $fmResponse = Invoke-WebRequest -Method GET -Uri $uri -Headers $fmHeaders -UseBasicParsing
        }
    } Catch {
        Write-Error $_.Exception.Message
    }
    Return $fmToken
}

Function Get-FleetManagerLockerPassword 
{
    Param (
        [Parameter (Mandatory = $true)] [ValidateNotNullOrEmpty()] [String]$fqdn,
        [Parameter (Mandatory = $true)] [ValidateNotNullOrEmpty()] [String]$username,
        [Parameter (Mandatory = $true)] [ValidateNotNullOrEmpty()] [String]$password
    )

    $fmHeaders = createBasicAuthHeader $username $password
    Try 
    {
        $uri = "https://$fqdn/lcm/locker/api/v2/passwords?size=100"
        $response = Invoke-RestMethod $uri -Method 'GET' -Headers $fmHeaders
        $response.passwords
    } Catch {
        Write-Error $_.Exception.Message
    }
}

Function Get-FleetManagerLockerCertificate 
{
    Param (
        [Parameter (Mandatory = $true)] [ValidateNotNullOrEmpty()] [String]$fqdn,
        [Parameter (Mandatory = $true)] [ValidateNotNullOrEmpty()] [String]$username,
        [Parameter (Mandatory = $true)] [ValidateNotNullOrEmpty()] [String]$password
    )
    $fmHeaders = createBasicAuthHeader $username $password
    Try 
    {
        $uri = "https://$fqdn/lcm/locker/api/v2/certificates"
        $response = Invoke-RestMethod $uri -Method 'GET' -Headers $fmHeaders
        $response.certificates
    } Catch {
        Write-Error $_.Exception.Message
    }
}

Function New-VSPBearerToken
{
    Param (       
        [Parameter (Mandatory = $true)] [string]$fleetFqdn,
        [Parameter (Mandatory = $true)] [string]$fleetUsername,
        [Parameter (Mandatory = $true)] [string]$fleetPassword
    )
    LogMessage -type INFO -message "[$fleetFqdn] Getting Authentication token"
    $tokenBody = @{
        grant_type = "password"
        username   = $fleetUsername
        password   = $fleetPassword
        }
    $tokenResponse = Invoke-RestMethod -Method Post -Uri "https://$fleetFqdn/api/v1/identity/token" -ContentType "application/x-www-form-urlencoded" -Body $tokenBody -SkipCertificateCheck
    $token = $tokenResponse.access_token
    Return $token
}

Function Get-SddcLcmId
{
    Param (       
        [Parameter (Mandatory = $true)] [string]$fleetFqdn,
        [Parameter (Mandatory = $true)] [string]$fleetUsername,
        [Parameter (Mandatory = $true)] [string]$fleetPassword
    )

    LogMessage -type INFO -message "[$fleetFqdn] Getting SDDC LCM ID"
    $token = New-VSPBearerToken -fleetFqdn $fleetFqdn -fleetUserName $fleetUsername -fleetPassword $fleetPassword 
    $response = Invoke-RestMethod -Uri "https://$fleetFqdn/fleet-lcm/v1/sddc-lcms" -Headers @{ Authorization = "Bearer $token" } -SkipCertificateCheck
    $sddclcmid = $response.sddcLcms[0].id
    Return $sddclcmid
}
#EndRegion Fleet Manager Supporting Functions

#Region IDB
Function New-DayNIdbJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$sharedInstanceObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )

    If (!$userPromptBypass)
    {
        Do
        {
            LogMessage -Type QUESTION -Message "Do you wish to retrieve locker information from Fleet Manager? (Y/N): " -skipnewline
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }
    else
    {
        $fleetManagerFqdn = $sharedInstanceObject.fleetManager.fqdn
        $fleetManagerAdminUser = 'admin@local'
        $decodedFmPassword = $sharedInstanceObject.fleetManager.adminUserPassword
    }
    If ($componentInterrogationEnabled)
    {
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "Fleet Manager FQDN: " -skipnewline
                $fleetManagerFqdn = Read-Host
                LogMessage -type INFO -message "Fleet Manager Administrator: " -skipnewline
                $fleetManagerAdminUser = Read-Host
                LogMessage -type INFO -message "Fleet Manager Administrator password: " -skipnewline
                $fleetManagerPassword = Read-Host -AsSecureString
                $decodedFmPassword = New-DecodedPassword -securePassword $fleetManagerPassword
                $uri = "https://$fleetManagerFqdn/lcmversion"
                $fmHeaders = createBasicAuthHeader $fleetManagerAdminUser $decodedFmPassword
                if ($PSEdition -eq 'Core') {
                    $fmResponse = Invoke-WebRequest -Method GET -Uri $uri -Headers $fmHeaders -SkipCertificateCheck -UseBasicParsing # PS Core has -SkipCertificateCheck implemented, PowerShell 5.x does not
                } else {
                    $fmResponse = Invoke-WebRequest -Method GET -Uri $uri -Headers $fmHeaders -UseBasicParsing
                }
                If (!($fmResponse))
                {
                    LogMessage -type ERROR -message "Failed to connect to successfully read information from $fleetManagerFqdn. Please check details and try again"
                }
            } Until ($fmResponse)
        }
    }

    
    If ($componentInterrogationEnabled)
    {
        $vcLockerPasswordEntry = (Get-FleetManagerLockerPassword -fqdn $fleetManagerFqdn -username $fleetManagerAdminUser -password $decodedFmPassword | Where-Object {$_.alias -like "*$($sharedInstanceObject.idb.vCenter)*"})
        $vcLockerPasswordUsername = $vcLockerPasswordEntry.userName
        $vcLockerPasswordId = $vcLockerPasswordEntry.vmid
        $idblockerCertId = (Get-FleetManagerLockerCertificate -fqdn $fleetManagerFqdn -username $fleetManagerAdminUser -password $decodedFmPassword | Where-Object {$_.alias -eq $sharedInstanceObject.idb.certAlias}).vmid
        $idblockerPasswordVmid = (Get-FleetManagerLockerPassword -fqdn $fleetManagerFqdn -username $fleetManagerAdminUser -password $decodedFmPassword | Where-Object {$_.alias -eq $sharedInstanceObject.idb.systemUserPasswordAlias}).vmid
    }
    else
    {
        $vcLockerPasswordUsername = '<-- REPLACE WITH VC-LOCKER-PASSWORD-USERNAME -->'
        $vcLockerPasswordId = '<-- REPLACE WITH VC-LOCKER-PASSWORD-ID -->'
        $idblockerCertId = '<-- REPLACE WITH FLT-IDB-LOCKER-CERT-ID -->'
        $idblockerPasswordVmid = '<-- REPLACE WITH IDB-LOCKER-PASSWORD-ID -->'
    }

    $infraStructurePropertiesObject = New-Object -type psobject
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'dataCenterVmid' -NotePropertyValue 'DEFAULT_DC'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'regionName' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'zoneName' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vCenterName' -NotePropertyValue $sharedInstanceObject.idb.vCenter
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vCenterHost' -NotePropertyValue $sharedInstanceObject.idb.vCenter
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vcUsername' -NotePropertyValue $vcLockerPasswordUsername
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vcPassword' -NotePropertyValue "locker:password:$($vcLockerPasswordId):VCF-$($sharedInstanceObject.idb.vCenter)-vcPassword"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'acceptEULA' -NotePropertyValue "false"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'enableTelemetry' -NotePropertyValue "true"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'defaultPassword' -NotePropertyValue ""
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'certificate' -NotePropertyValue "locker:certificate:$($idblockerCertId)"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'cluster' -NotePropertyValue $sharedInstanceObject.idb.cluster
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'storage' -NotePropertyValue $sharedInstanceObject.idb.datastore
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'folderName' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'resourcePool' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'diskMode' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'network' -NotePropertyValue $sharedInstanceObject.idb.portgroup
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'masterVidmEnabled' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vmwareSSOEnabled' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'dns' -NotePropertyValue $sharedInstanceObject.idb.dnsServers
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'domain' -NotePropertyValue $sharedInstanceObject.idb.domainName
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'gateway' -NotePropertyValue $sharedInstanceObject.idb.gateway
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'netmask' -NotePropertyValue $sharedInstanceObject.idb.mask
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'searchpath' -NotePropertyValue $sharedInstanceObject.idb.searchpath
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'timeSyncMode' -NotePropertyValue $sharedInstanceObject.idb.timeSyncMode
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'ntp' -NotePropertyValue $sharedInstanceObject.idb.ntpServers
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'isDhcp' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vcfProperties' -NotePropertyValue '{\"vcfEnabled\":true,\"sddcManagerDetails\":[]}'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_selectedProducts' -NotePropertyValue ('[{\"id\":\"vidb\",\"type\":\"new\",\"selected\":true,\"sizes\":{\"'+$sharedInstanceObject.version+'\":[\"small\"]},\"selectedVersion\":\"'+$sharedInstanceObject.version+'\",\"selectedDeploymentType\":\"small\",\"selectedAuthenticationType\":\"\",\"tenantId\":\"Standalone vRASSC\",\"description\":\"VIDB_DESCRIPTION_TRANSLATION_KEY\",\"detailsHref\":\"https://docs.vmware.com/en/.../index.html\",\"errorMessage\":null,\"productVersions\":[{\"version\":\"'+$sharedInstanceObject.version+'\",\"deploymentType\":[\"small\"],\"productDeploymentMetaData\":{\"sizingURL\":null,\"productInfo\":\"Identity Broker - '+$sharedInstanceObject.version+'\",\"deploymentType\":[\"Small\"],\"deploymentItems\":{\"Node Count\":[\"3\"]},\"additionalInfo\":[\"*Small - Three node will be deployed\"],\"disasterRecovery\":null}}],\"disasterRecoveryEnabled\":\"false\"}]')
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_isRedeploy' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_isResume' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_leverageProximity' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '__isInstallerRequest' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'ipv6Gateway' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'ipv6Netmask' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'useIpv4' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'useIpv6' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'useIpv4AndIpv6' -NotePropertyValue ''
    $infraStructureObject = New-Object -type psobject
    $infraStructureObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $infraStructurePropertiesObject

    $productsNodesPropertiesObject = New-Object -type psobject
    $productsNodesPropertiesObject | Add-Member -NotePropertyName 'vmNamePrefix' -NotePropertyValue $sharedInstanceObject.idb.nodePrefix
    $productsNodesPropertiesObject | Add-Member -NotePropertyName 'ipPool' -NotePropertyValue "$($sharedInstanceObject.idb.nodeAIpAddress)-$($sharedInstanceObject.idb.extraNodeIpAddress)"
    $productsNodesPropertiesObject | Add-Member -NotePropertyName 'internalClusterCidr' -NotePropertyValue $sharedInstanceObject.idb.internalClusterCidr
    $productsNodesPropertiesObject | Add-Member -NotePropertyName 'primaryVip' -NotePropertyValue $sharedInstanceObject.idb.vipAddress
    $productsNodesPropertiesObject | Add-Member -NotePropertyName 'additionalVips' -NotePropertyValue ''

    $productNodesObject = New-Object -type psobject
    $productNodesObject | Add-Member -NotePropertyName 'type' -NotePropertyValue 'vidb-primary'
    $productNodesObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsNodesPropertiesObject

    $productNodesArray = @($productNodesObject)

    $productsPropertiesObject = New-Object -type psobject
    $productsPropertiesObject | Add-Member -NotePropertyName 'authenticationType' -NotePropertyValue ''
    $productsPropertiesObject | Add-Member -NotePropertyName 'certificate' -NotePropertyValue "locker:certificate:$($idblockerCertId)"
    $productsPropertiesObject | Add-Member -NotePropertyName 'productPassword' -NotePropertyValue "locker:password:$($idblockerPasswordVmid)"
    $productsPropertiesObject | Add-Member -NotePropertyName 'productHostName' -NotePropertyValue $sharedInstanceObject.idb.vipFqdn
    $productsPropertiesObject | Add-Member -NotePropertyName 'deployOption' -NotePropertyValue 'small'

    $clusterVIPObject = New-Object -type psobject
    $clusterVIPObject | Add-Member -NotePropertyName 'clusterVips' -NotePropertyValue @()
    
    $productsObject = New-Object -type psobject
    $productsObject | Add-Member -NotePropertyName 'tenant' -NotePropertyValue 'default'
    $productsObject | Add-Member -NotePropertyName 'version' -NotePropertyValue $sharedInstanceObject.version
    $productsObject | Add-Member -NotePropertyName 'id' -NotePropertyValue 'vidb'
    $productsObject | Add-Member -NotePropertyName 'fleetEnabled' -NotePropertyValue $true
    $productsObject | Add-Member -NotePropertyName 'nodes' -NotePropertyValue $productNodesArray
    $productsObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsPropertiesObject
    $productsObject | Add-Member -NotePropertyName 'references' -NotePropertyValue @()
    $productsObject | Add-Member -NotePropertyName 'clusterVIP' -NotePropertyValue $clusterVIPObject
    
    $idbJsonObject = New-Object -type psobject
    $idbJsonObject | Add-Member -NotePropertyName 'infrastructure' -NotePropertyValue $infraStructureObject
    $idbJsonObject | Add-Member -NotePropertyName 'products' -NotePropertyValue @($productsObject)
    $idbJsonObject | Add-Member -NotePropertyName 'metaData' -NotePropertyValue (New-Object -type psobject)
    $idbJsonObject | Add-Member -NotePropertyName 'requestId' -NotePropertyValue $null
    $idbJsonObject | Add-Member -NotePropertyName 'fleet' -NotePropertyValue $true

    LogMessage -Type INFO -Message "Exporting the IDB Deployment JSON to idbDeploymentSpec-$(($sharedInstanceObject.idb.vipFqdn).split(".")[0]).json"
    ConvertTo-Json $idbJsonObject -depth 20 | Out-File "idbDeploymentSpec-$(($sharedInstanceObject.idb.vipFqdn).split(".")[0]).json"
}
#EndRegion IDB

#Region Log Managment
Function New-DayNLogsLegacyJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$sharedInstanceObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )

    If (!$userPromptBypass)
    {
        Do
        {
            LogMessage -Type QUESTION -Message "Do you wish to retrieve locker information from Fleet Manager? (Y/N): " -skipnewline
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }
    else
    {
        $fleetManagerFqdn = $sharedInstanceObject.fleetManager.fqdn
        $fleetManagerAdminUser = 'admin@local'
        $decodedFmPassword = $sharedInstanceObject.fleetManager.adminUserPassword
    }
    If ($componentInterrogationEnabled)
    {
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "Fleet Manager FQDN: " -skipnewline
                $fleetManagerFqdn = Read-Host
                LogMessage -type INFO -message "Fleet Manager Administrator: " -skipnewline
                $fleetManagerAdminUser = Read-Host
                LogMessage -type INFO -message "Fleet Manager Administrator password: " -skipnewline
                $fleetManagerPassword = Read-Host -AsSecureString
                $decodedFmPassword = New-DecodedPassword -securePassword $fleetManagerPassword
                $uri = "https://$fleetManagerFqdn/lcmversion"
                $fmHeaders = createBasicAuthHeader $fleetManagerAdminUser $decodedFmPassword
                if ($PSEdition -eq 'Core') {
                    $fmResponse = Invoke-WebRequest -Method GET -Uri $uri -Headers $fmHeaders -SkipCertificateCheck -UseBasicParsing # PS Core has -SkipCertificateCheck implemented, PowerShell 5.x does not
                } else {
                    $fmResponse = Invoke-WebRequest -Method GET -Uri $uri -Headers $fmHeaders -UseBasicParsing
                }
                If (!($fmResponse))
                {
                    LogMessage -type ERROR -message "Failed to connect to successfully read information from $fleetManagerFqdn. Please check details and try again"
                }
            } Until ($fmResponse)
        }
    }

    
    If ($componentInterrogationEnabled)
    {
        $vcLockerPasswordEntry = (Get-FleetManagerLockerPassword -fqdn $fleetManagerFqdn -username $fleetManagerAdminUser -password $decodedFmPassword | Where-Object {$_.alias -like "*$($sharedInstanceObject.logs.vCenter)*"})
        $vcLockerPasswordUsername = $vcLockerPasswordEntry.userName
        $vcLockerPasswordId = $vcLockerPasswordEntry.vmid
        $logslockerCertId = (Get-FleetManagerLockerCertificate -fqdn $fleetManagerFqdn -username $fleetManagerAdminUser -password $decodedFmPassword | Where-Object {$_.alias -eq $sharedInstanceObject.logs.certAlias}).vmid
        $logslockerAdminPasswordVmid = (Get-FleetManagerLockerPassword -fqdn $fleetManagerFqdn -username $fleetManagerAdminUser -password $decodedFmPassword | Where-Object {$_.alias -eq $sharedInstanceObject.logs.systemUserPasswordAlias}).vmid
        $logslockerRootPasswordVmid = (Get-FleetManagerLockerPassword -fqdn $fleetManagerFqdn -username $fleetManagerAdminUser -password $decodedFmPassword | Where-Object {$_.alias -eq $sharedInstanceObject.logs.rootUserPasswordAlias}).vmid
    }
    else
    {
        $vcLockerPasswordUsername = '<-- REPLACE WITH VC-LOCKER-PASSWORD-USERNAME -->'
        $vcLockerPasswordId = '<-- REPLACE WITH VC-LOCKER-PASSWORD-ID -->'
        $logslockerCertId = '<-- REPLACE WITH FLT-LOGS-LOCKER-CERT-ID -->'
        $logslockerAdminPasswordVmid = '<-- REPLACE WITH LOGS-ADMIN-LOCKER-PASSWORD-ID -->'
        $logslockerRootPasswordVmid = '<-- REPLACE WITH LOGS-ROOT-LOCKER-PASSWORD-ID -->'
    }

    $infraStructurePropertiesObject = New-Object -type psobject
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'dataCenterVmid' -NotePropertyValue 'DEFAULT_DC'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'regionName' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'zoneName' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vCenterName' -NotePropertyValue $sharedInstanceObject.logs.vCenter
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vCenterHost' -NotePropertyValue $sharedInstanceObject.logs.vCenter
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vcUsername' -NotePropertyValue $vcLockerPasswordUsername
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vcPassword' -NotePropertyValue "locker:password:$($vcLockerPasswordId):VCF-$($sharedInstanceObject.logs.vCenter)-vcPassword"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'acceptEULA' -NotePropertyValue "false"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'enableTelemetry' -NotePropertyValue "true"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'defaultPassword' -NotePropertyValue ""
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'certificate' -NotePropertyValue "locker:certificate:$($logslockerCertId)"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'cluster' -NotePropertyValue $sharedInstanceObject.logs.cluster
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'storage' -NotePropertyValue $sharedInstanceObject.logs.datastore
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'folderName' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'resourcePool' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'diskMode' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'network' -NotePropertyValue $sharedInstanceObject.logs.portgroup
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'masterVidmEnabled' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vmwareSSOEnabled' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'dns' -NotePropertyValue $sharedInstanceObject.logs.dnsServers
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'domain' -NotePropertyValue $sharedInstanceObject.logs.domainName
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'gateway' -NotePropertyValue $sharedInstanceObject.logs.gateway
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'netmask' -NotePropertyValue $sharedInstanceObject.logs.mask
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'searchpath' -NotePropertyValue $sharedInstanceObject.logs.searchpath
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'timeSyncMode' -NotePropertyValue $sharedInstanceObject.logs.timeSyncMode
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'ntp' -NotePropertyValue $sharedInstanceObject.logs.ntpServers
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'isDhcp' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vcfProperties' -NotePropertyValue '{\"vcfEnabled\":true,\"sddcManagerDetails\":[]}'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_selectedProducts' -NotePropertyValue ('[{\"id\":\"vrli\",\"type\":\"new\",\"selected\":true,\"sizes\":{\"'+$sharedInstanceObject.version+'\":[\"standard\",\"cluster\"]},\"selectedVersion\":\"'+$sharedInstanceObject.version+'\",\"selectedDeploymentType\":\"' + $sharedInstanceObject.logs.deploymentType.toLower() + '\",\"selectedAuthenticationType\":\"\",\"tenantId\":\"Standalone vRASSC\",\"description\":\"Operations-logs delivers heterogeneous and highly scalable log management with intuitive, actionable dashboards, sophisticated analytics and broad third-party extensibility, providing deep operational visibility and faster troubleshooting.\",\"detailsHref\":\"https://docs.vmware.com/en/VMware-Aria-Operations-for-Logs/index.html\",\"errorMessage\":null,\"productVersions\":[{\"version\":\"'+$sharedInstanceObject.version+'\",\"deploymentType\":[\"standard\",\"cluster\"],\"productDeploymentMetaData\":{\"sizingURL\":null,\"productInfo\":\"Operations-logs - '+$sharedInstanceObject.version+'\",\"deploymentType\":[\"Standalone\",\"Cluster\"],\"deploymentItems\":{\"Virtual Machines\":[\"10,000\",\"30,000\"],\"Node Count\":[\"1\",\"3\"],\"Log Ingest Rate Per Day In Gbs\":[\"30\",\"75\"],\"Events Per Second\":[\"2,000\",\"5,000\"]},\"additionalInfo\":[\"*Standalone - Master node provisioned by default\",\"*Cluster - Master and two worker nodes provisioned by default\",\"#Refer to Operations-logs Installation Guide\"],\"disasterRecovery\":null}}],\"disasterRecoveryEnabled\":\"false\"}]')
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_isRedeploy' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_isResume' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_leverageProximity' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '__isInstallerRequest' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'ipv6Gateway' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'ipv6Netmask' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'useIpv4' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'useIpv6' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'useIpv4AndIpv6' -NotePropertyValue ''
    $infraStructureObject = New-Object -type psobject
    $infraStructureObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $infraStructurePropertiesObject

    $productsNodesNodeAPropertiesObject = New-Object -type psobject
    $productsNodesNodeAPropertiesObject | Add-Member -NotePropertyName 'vmName' -NotePropertyValue ($sharedInstanceObject.logs.nodeAFqdn).split(".")[0]
    $productsNodesNodeAPropertiesObject | Add-Member -NotePropertyName 'hostName' -NotePropertyValue $sharedInstanceObject.logs.nodeAFqdn
    $productsNodesNodeAPropertiesObject | Add-Member -NotePropertyName 'ip' -NotePropertyValue $sharedInstanceObject.logs.nodeAIpAddress
    
    If ($sharedInstanceObject.logs.deploymentType -eq "Cluster")
    {
        $productsNodesNodeBPropertiesObject = New-Object -type psobject
        $productsNodesNodeBPropertiesObject | Add-Member -NotePropertyName 'vmName' -NotePropertyValue ($sharedInstanceObject.logs.nodeBFqdn).split(".")[0]
        $productsNodesNodeBPropertiesObject | Add-Member -NotePropertyName 'hostName' -NotePropertyValue $sharedInstanceObject.logs.nodeBFqdn
        $productsNodesNodeBPropertiesObject | Add-Member -NotePropertyName 'ip' -NotePropertyValue $sharedInstanceObject.logs.nodeBIpAddress
    
        $productsNodesNodeCPropertiesObject = New-Object -type psobject
        $productsNodesNodeCPropertiesObject | Add-Member -NotePropertyName 'vmName' -NotePropertyValue ($sharedInstanceObject.logs.nodeCFqdn).split(".")[0]
        $productsNodesNodeCPropertiesObject | Add-Member -NotePropertyName 'hostName' -NotePropertyValue $sharedInstanceObject.logs.nodeCFqdn
        $productsNodesNodeCPropertiesObject | Add-Member -NotePropertyName 'ip' -NotePropertyValue $sharedInstanceObject.logs.nodeCIpAddress
    }

    Foreach ($nodeObject in "productsNodesNodeAPropertiesObject","productsNodesNodeBPropertiesObject","productsNodesNodeCPropertiesObject")
    {
        $object = (Get-Variable -name $nodeObject -errorAction SilentlyContinue).value
        If ($object)
        {
            $object | Add-Member -NotePropertyName 'ipPool' -NotePropertyValue ""
            $object | Add-Member -NotePropertyName 'additionalVips' -NotePropertyValue ""
            $object | Add-Member -NotePropertyName 'installationType' -NotePropertyValue "new"
            $object | Add-Member -NotePropertyName 'gateway' -NotePropertyValue $sharedInstanceObject.logs.gateway
            $object | Add-Member -NotePropertyName 'domain' -NotePropertyValue $sharedInstanceObject.logs.domainName
            $object | Add-Member -NotePropertyName 'searchpath' -NotePropertyValue $sharedInstanceObject.logs.searchpath
            $object | Add-Member -NotePropertyName 'dns' -NotePropertyValue $sharedInstanceObject.logs.dnsServers
            $object | Add-Member -NotePropertyName 'netmask' -NotePropertyValue $sharedInstanceObject.logs.mask
            $object | Add-Member -NotePropertyName 'rootPassword' -NotePropertyValue "locker:$($logslockerRootPasswordVmid):$($sharedInstanceObject.logs.vipFqdn.Split(".")[0])"
            $object | Add-Member -NotePropertyName 'vrliAdminUser' -NotePropertyValue ""
            $object | Add-Member -NotePropertyName 'vrliAdminEmail' -NotePropertyValue ""
            $object | Add-Member -NotePropertyName 'vCenterHost' -NotePropertyValue $sharedInstanceObject.logs.vCenter
            $object | Add-Member -NotePropertyName 'cluster' -NotePropertyValue $sharedInstanceObject.logs.cluster
            $object | Add-Member -NotePropertyName 'resourcePool' -NotePropertyValue ''
            $object | Add-Member -NotePropertyName 'folderName' -NotePropertyValue ''
            $object | Add-Member -NotePropertyName 'network' -NotePropertyValue $sharedInstanceObject.logs.portgroup
            $object | Add-Member -NotePropertyName 'storage' -NotePropertyValue $sharedInstanceObject.logs.datastore
            $object | Add-Member -NotePropertyName 'diskMode' -NotePropertyValue 'thin'
            $object | Add-Member -NotePropertyName 'contentLibraryItemId' -NotePropertyValue ''
            $object | Add-Member -NotePropertyName 'vCenterName' -NotePropertyValue $sharedInstanceObject.logs.vCenter
            $object | Add-Member -NotePropertyName 'vcUsername' -NotePropertyValue $vcLockerPasswordUsername
            $object | Add-Member -NotePropertyName 'vcPassword' -NotePropertyValue "locker:password:$($vcLockerPasswordId):VCF-$($sharedInstanceObject.logs.vCenter)-vcPassword"
        }        
    }
    
    $productNodeAObject = New-Object -type psobject
    $productNodeAObject | Add-Member -NotePropertyName 'type' -NotePropertyValue 'vrli-master'
    $productNodeAObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsNodesNodeAPropertiesObject
    
    $productNodesArray = @($productNodeAObject)
    If ($sharedInstanceObject.logs.deploymentType -eq "Cluster")
    {
        $productNodeBObject = New-Object -type psobject
        $productNodeBObject | Add-Member -NotePropertyName 'type' -NotePropertyValue 'vrli-worker'
        $productNodeBObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsNodesNodeBPropertiesObject
        $productNodesArray += $productNodeBObject

        $productNodeCObject = New-Object -type psobject
        $productNodeCObject | Add-Member -NotePropertyName 'type' -NotePropertyValue 'vrli-worker'
        $productNodeCObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsNodesNodeCPropertiesObject
        $productNodesArray += $productNodeCObject
    }

    $productsPropertiesObject = New-Object -type psobject
    $productsPropertiesObject | Add-Member -NotePropertyName 'authenticationType' -NotePropertyValue ''
    $productsPropertiesObject | Add-Member -NotePropertyName 'ntp' -NotePropertyValue $sharedInstanceObject.logs.ntpServers
    $productsPropertiesObject | Add-Member -NotePropertyName 'certificate' -NotePropertyValue "locker:certificate:$($logslockerCertId)"
    $productsPropertiesObject | Add-Member -NotePropertyName 'contentLibraryItemId' -NotePropertyValue ''
    $productsPropertiesObject | Add-Member -NotePropertyName 'productPassword' -NotePropertyValue "locker:password:$($logslockerAdminPasswordVmid)"
    $productsPropertiesObject | Add-Member -NotePropertyName 'adminEmail' -NotePropertyValue $sharedInstanceObject.logs.adminEmail
    If ($sharedInstanceObject.logs.fipsMode -eq 'Selected')
    {
        $productsPropertiesObject | Add-Member -NotePropertyName 'fipsMode' -NotePropertyValue 'true'
    }
    else
    {
        $productsPropertiesObject | Add-Member -NotePropertyName 'fipsMode' -NotePropertyValue 'false'
    }
    
    $productsPropertiesObject | Add-Member -NotePropertyName 'licenseRef' -NotePropertyValue ''
    $productsPropertiesObject | Add-Member -NotePropertyName 'nodeSize' -NotePropertyValue $sharedInstanceObject.logs.nodeSize.tolower()
    $productsPropertiesObject | Add-Member -NotePropertyName 'configureClusterVIP' -NotePropertyValue 'true'
    If ($sharedInstanceObject.logs.configureAffinity -eq 'Selected')
    {
        $productsPropertiesObject | Add-Member -NotePropertyName 'affinityRule' -NotePropertyValue $true
    }
    else
    {
        $productsPropertiesObject | Add-Member -NotePropertyName 'affinityRule' -NotePropertyValue $false
    }
    $productsPropertiesObject | Add-Member -NotePropertyName 'isUpgradeVmCompatibility' -NotePropertyValue $true
    $productsPropertiesObject | Add-Member -NotePropertyName 'vrliAlwaysUseEnglish' -NotePropertyValue $true
    $productsPropertiesObject | Add-Member -NotePropertyName 'masterVidmEnabled' -NotePropertyValue 'false'
    $productsPropertiesObject | Add-Member -NotePropertyName 'configureAffinitySeparateAll' -NotePropertyValue 'true'
    $productsPropertiesObject | Add-Member -NotePropertyName 'timeSyncMode' -NotePropertyValue $sharedInstanceObject.logs.timeSyncMode
    $productsPropertiesObject | Add-Member -NotePropertyName 'monitorWithvROps' -NotePropertyValue 'false'
    $productsPropertiesObject | Add-Member -NotePropertyName 'vmwareSSOEnabled' -NotePropertyValue 'false'

    $clusterVIPObject = New-Object -type psobject
    $clusterVIPObject | Add-Member -NotePropertyName 'clusterVips' -NotePropertyValue @()
    
    $productsObject = New-Object -type psobject
    $productsObject | Add-Member -NotePropertyName 'tenant' -NotePropertyValue 'default'
    $productsObject | Add-Member -NotePropertyName 'version' -NotePropertyValue $sharedInstanceObject.version
    $productsObject | Add-Member -NotePropertyName 'id' -NotePropertyValue 'vrli'
    $productsObject | Add-Member -NotePropertyName 'clusterVIP' -NotePropertyValue $clusterVIPObject
    $productsObject | Add-Member -NotePropertyName 'fleetEnabled' -NotePropertyValue $true
    $productsObject | Add-Member -NotePropertyName 'nodes' -NotePropertyValue $productNodesArray
    $productsObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsPropertiesObject
    $productsObject | Add-Member -NotePropertyName 'references' -NotePropertyValue @()
    
    $logsJsonObject = New-Object -type psobject
    $logsJsonObject | Add-Member -NotePropertyName 'infrastructure' -NotePropertyValue $infraStructureObject
    $logsJsonObject | Add-Member -NotePropertyName 'products' -NotePropertyValue @($productsObject)
    $logsJsonObject | Add-Member -NotePropertyName 'metaData' -NotePropertyValue (New-Object -type psobject)
    $logsJsonObject | Add-Member -NotePropertyName 'requestId' -NotePropertyValue $null
    $logsJsonObject | Add-Member -NotePropertyName 'fleet' -NotePropertyValue $true

    LogMessage -Type INFO -Message "Exporting the Logs Deployment JSON to opsLogsDeploymentSpec-$(($sharedInstanceObject.logs.vipFqdn).split(".")[0]).json"
    ConvertTo-Json $logsJsonObject -depth 20 | Out-File "opsLogsDeploymentSpec-$(($sharedInstanceObject.logs.vipFqdn).split(".")[0]).json"
}

Function New-DayNLogsModernJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$sharedInstanceObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )

    <# Reference Sample JSON
    '{
    "componentSpecs": [
        {
            "sddcLcmId": "18b9fe29-3db2-46a6-8d98-c13c163e5501",
            "componentType": "OPS_LOGS",
            "deploymentType": "VspComponentSpec",
            "version": "flt_logs_install_version",
            "fqdn": "flt_logs_vip_fqdn",
            "configSpec": {
                "size": "flt_logs_node_size_chosen",
                "numberOfNodes": flt_logs_number_replicas_chosen
            }
        }
    ]
    }'
    #>

    If (!$userPromptBypass)
    {
        LogMessage -Type QUESTION -Message "Do you wish to retrieve SDDC LCM ID? (Y/N): " -skipnewline            
        Do
        {  
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }

    If ($componentInterrogationEnabled)
    { 
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "Fleet FQDN: " -skipnewline
                $fleetFqdn = Read-Host
                LogMessage -type INFO -message "Fleet Username (eg admin@vsp.local): " -skipnewline
                $fleetUserName = Read-Host
                LogMessage -type INFO -message "Fleet Password: " -skipnewline
                $adminPassword = Read-Host -AsSecureString
                $fleetPassword = New-DecodedPassword -securePassword $adminPassword
                $token = New-VSPBearerToken -fleetFqdn $fleetFqdn -fleetUserName $fleetUserName -fleetPassword $fleetPassword
            } Until ($token)
            $sddclcmId = Get-SddcLcmId -fleetUserName $fleetUserName -fleetPassword $fleetPassword -fleetFqdn $fleetFqdn
        }
        else
        {
            $fleetFqdn =  $sharedInstanceObject.vsp.fleetFqdn
            $fleetUserName = 'admin@vsp.local'
            $fleetPassword = $sharedInstanceObject.vsp.systemUserPassword
            $sddclcmId = Get-SddcLcmId -fleetUserName $fleetUserName -fleetPassword $fleetPassword -fleetFqdn $fleetFqdn
        }
    }
    else
    {
        $sddclcmId = "<-- ENTER SDDC LCM ID HERE -->"
    }

    $configSpecObject = New-Object -type psobject
    $configSpecObject | Add-Member -NotePropertyName 'size' -NotePropertyValue $sharedInstanceObject.logs.nodeSize
    $configSpecObject | Add-Member -NotePropertyName 'numberOfNodes' -NotePropertyValue $sharedInstanceObject.logs.noOfReplicas

    $componentSpecObject = New-Object -type psobject
    $componentSpecObject | Add-Member -NotePropertyName 'sddcLcmId' -NotePropertyValue $sddclcmId
    $componentSpecObject | Add-Member -NotePropertyName 'componentType' -NotePropertyValue 'OPS_LOGS'
    $componentSpecObject | Add-Member -NotePropertyName 'deploymentType' -NotePropertyValue 'VspComponentSpec'
    $componentSpecObject | Add-Member -NotePropertyName 'version' -NotePropertyValue $sharedInstanceObject.version
    $componentSpecObject | Add-Member -NotePropertyName 'fqdn' -NotePropertyValue $sharedInstanceObject.logs.vipFqdn
    $componentSpecObject | Add-Member -NotePropertyName 'configSpec' -NotePropertyValue $configSpecObject

    $componentSpecsArray = @()
    $componentSpecsArray += $componentSpecObject

    $logsJsonObject = New-Object -type psobject
    $logsJsonObject | Add-Member -NotePropertyName 'componentSpecs' -NotePropertyValue @($componentSpecsArray)

    LogMessage -Type INFO -Message "Exporting the Logs Management Deployment JSON to logManagementDeploymentSpec-$(($sharedInstanceObject.logs.vipFqdn).split(".")[0]).json"
    ConvertTo-Json $logsJsonObject -depth 20 | Out-File "logManagementDeploymentSpec-$(($sharedInstanceObject.logs.vipFqdn).split(".")[0]).json"

}
#EndRegion Log Managment

#Region Ops for Networks
Function New-DayNNetworksLegacyJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$sharedInstanceObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )

    If (!$userPromptBypass)
    {
        Do
        {
            LogMessage -Type QUESTION -Message "Do you wish to retrieve locker information from Fleet Manager? (Y/N): " -skipnewline
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }
    else
    {
        $fleetManagerFqdn = $sharedInstanceObject.fleetManager.fqdn
        $fleetManagerAdminUser = 'admin@local'
        $decodedFmPassword = $sharedInstanceObject.fleetManager.adminUserPassword
    }
    If ($componentInterrogationEnabled)
    {
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "Fleet Manager FQDN: " -skipnewline
                $fleetManagerFqdn = Read-Host
                LogMessage -type INFO -message "Fleet Manager Administrator: " -skipnewline
                $fleetManagerAdminUser = Read-Host
                LogMessage -type INFO -message "Fleet Manager Administrator password: " -skipnewline
                $fleetManagerPassword = Read-Host -AsSecureString
                $decodedFmPassword = New-DecodedPassword -securePassword $fleetManagerPassword
                $uri = "https://$fleetManagerFqdn/lcmversion"
                $fmHeaders = createBasicAuthHeader $fleetManagerAdminUser $decodedFmPassword
                if ($PSEdition -eq 'Core') {
                    $fmResponse = Invoke-WebRequest -Method GET -Uri $uri -Headers $fmHeaders -SkipCertificateCheck -UseBasicParsing # PS Core has -SkipCertificateCheck implemented, PowerShell 5.x does not
                } else {
                    $fmResponse = Invoke-WebRequest -Method GET -Uri $uri -Headers $fmHeaders -UseBasicParsing
                }
                If (!($fmResponse))
                {
                    LogMessage -type ERROR -message "Failed to connect to successfully read information from $fleetManagerFqdn. Please check details and try again"
                }
            } Until ($fmResponse)
        }
    }

    
    If ($componentInterrogationEnabled)
    {
        $vcLockerPasswordEntry = (Get-FleetManagerLockerPassword -fqdn $fleetManagerFqdn -username $fleetManagerAdminUser -password $decodedFmPassword | Where-Object {$_.alias -like "*$($sharedInstanceObject.networks.vCenter)*"})
        $vcLockerPasswordUsername = $vcLockerPasswordEntry.userName
        $vcLockerPasswordId = $vcLockerPasswordEntry.vmid
        $networkslockerCertId = (Get-FleetManagerLockerCertificate -fqdn $fleetManagerFqdn -username $fleetManagerAdminUser -password $decodedFmPassword | Where-Object {$_.alias -eq $sharedInstanceObject.networks.certAlias}).vmid
        $networkslockerAdminPasswordVmid = (Get-FleetManagerLockerPassword -fqdn $fleetManagerFqdn -username $fleetManagerAdminUser -password $decodedFmPassword | Where-Object {$_.alias -eq $sharedInstanceObject.networks.systemUserPasswordAlias}).vmid
    }
    else
    {
        $vcLockerPasswordUsername = '<-- REPLACE WITH VC-LOCKER-PASSWORD-USERNAME -->'
        $vcLockerPasswordId = '<-- REPLACE WITH VC-LOCKER-PASSWORD-ID -->'
        $networkslockerCertId = '<-- REPLACE WITH FLT-NETWORKS-LOCKER-CERT-ID -->'
        $networkslockerAdminPasswordVmid = '<-- REPLACE WITH NETWORKS-ADMIN-LOCKER-PASSWORD-ID -->'
    }

    $infraStructurePropertiesObject = New-Object -type psobject
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'dataCenterVmid' -NotePropertyValue 'DEFAULT_DC'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'regionName' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'zoneName' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vCenterName' -NotePropertyValue $sharedInstanceObject.networks.vCenter
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vCenterHost' -NotePropertyValue $sharedInstanceObject.networks.vCenter
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vcUsername' -NotePropertyValue $vcLockerPasswordUsername
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vcPassword' -NotePropertyValue "locker:password:$($vcLockerPasswordId):VCF-$($sharedInstanceObject.networks.vCenter)-vcPassword"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'acceptEULA' -NotePropertyValue "false"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'enableTelemetry' -NotePropertyValue "true"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'defaultPassword' -NotePropertyValue ""
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'certificate' -NotePropertyValue "locker:certificate:$($networkslockerCertId)"
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'cluster' -NotePropertyValue $sharedInstanceObject.networks.cluster
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'storage' -NotePropertyValue $sharedInstanceObject.networks.datastore
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'folderName' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'resourcePool' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'diskMode' -NotePropertyValue 'thin'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'network' -NotePropertyValue $sharedInstanceObject.networks.nodePortgroup
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'masterVidmEnabled' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vmwareSSOEnabled' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'dns' -NotePropertyValue $sharedInstanceObject.networks.dnsServers
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'domain' -NotePropertyValue $sharedInstanceObject.networks.domainName
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'gateway' -NotePropertyValue $sharedInstanceObject.networks.nodeGateway
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'netmask' -NotePropertyValue $sharedInstanceObject.networks.nodeNetmask
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'searchpath' -NotePropertyValue $sharedInstanceObject.networks.searchpath
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'timeSyncMode' -NotePropertyValue $sharedInstanceObject.networks.timeSyncMode
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'ntp' -NotePropertyValue $sharedInstanceObject.networks.ntpServers
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'isDhcp' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'vcfProperties' -NotePropertyValue '{\"vcfEnabled\":true,\"sddcManagerDetails\":[]}'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_selectedProducts' -NotePropertyValue ('[{\"id\":\"vrni\",\"type\":\"new\",\"selected\":true,\"sizes\":{\"'+$sharedInstanceObject.version+'\":[\"standard\",\"cluster\"]},\"selectedVersion\":\"'+$sharedInstanceObject.version+'\",\"selectedDeploymentType\":\"' + $sharedInstanceObject.networks.deploymentType.toLower() + '\",\"selectedAuthenticationType\":\"\",\"tenantId\":\"Standalone vRASSC\",\"description\":\"Operations-networks integrates with NSX to deliver intelligent operations for software defined networking. The key features and use cases of Operations-networks include 360 degree visibility and end-to-end troubleshooting across converged infrastructure and physical and virtual networks, performance optimization and topology mapping, physical switch vendor integration, advanced monitoring to ensure health and availability of NSX, rich traffic analytics, change tracking, planning and monitoring of micro-segmentation, and best practice compliance checking.\",\"detailsHref\":\"https://docs.vmware.com/en/VMware-Aria-Operations-for-Networks/index.html\",\"errorMessage\":null,\"productVersions\":[{\"version\":\"'+$sharedInstanceObject.version+'\",\"deploymentType\":[\"standard\",\"cluster\"],\"productDeploymentMetaData\":{\"sizingURL\":null,\"productInfo\":\"Operations-networks - '+$sharedInstanceObject.version+'\",\"deploymentType\":[\"Standalone\",\"Cluster\"],\"deploymentItems\":{\"Number of managed VMs (without flows)\":[\"5,000\",\"30,000\"],\"Platform\":[\"1\",\"3\"],\"Node Count\":[\"2\",\"4\"],\"Flows\":[\"10,000,000\",\"60,000,000\"],\"Collector\":[\"1\",\"1\"],\"Number of managed VMs (with flows)\":[\"3,000\",\"18,000\"]},\"additionalInfo\":[\"*Cluster - Operations-networks clustering is a scale-out solution of platform VM\",\"# Refer to Operations-networks Installation Guide\"],\"disasterRecovery\":null}}],\"disasterRecoveryEnabled\":\"false\"}]')
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_isRedeploy' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_isResume' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '_leverageProximity' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName '__isInstallerRequest' -NotePropertyValue 'false'
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'ipv6Gateway' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'ipv6Netmask' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'useIpv4' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'useIpv6' -NotePropertyValue ''
    $infraStructurePropertiesObject | Add-Member -NotePropertyName 'useIpv4AndIpv6' -NotePropertyValue ''
    $infraStructureObject = New-Object -type psobject
    $infraStructureObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $infraStructurePropertiesObject

    $productsNodesNodeAPropertiesObject = New-Object -type psobject
    $productsNodesNodeAPropertiesObject | Add-Member -NotePropertyName 'vmName' -NotePropertyValue ($sharedInstanceObject.networks.nodeAFqdn).split(".")[0]
    $productsNodesNodeAPropertiesObject | Add-Member -NotePropertyName 'vrniNodeSize' -NotePropertyValue $sharedInstanceObject.networks.nodeASize.tolower()
    $productsNodesNodeAPropertiesObject | Add-Member -NotePropertyName 'hostName' -NotePropertyValue $sharedInstanceObject.networks.nodeAFqdn
    $productsNodesNodeAPropertiesObject | Add-Member -NotePropertyName 'ip' -NotePropertyValue $sharedInstanceObject.networks.nodeAIpAddress
    $productsNodesNodeAPropertiesObject | Add-Member -NotePropertyName 'ipPool' -NotePropertyValue ""
    $productsNodesNodeAPropertiesObject | Add-Member -NotePropertyName 'additionalVips' -NotePropertyValue ""
    
    If ($sharedInstanceObject.networks.deploymentType -eq "Cluster")
    {
        $productsNodesNodeBPropertiesObject = New-Object -type psobject
        $productsNodesNodeBPropertiesObject | Add-Member -NotePropertyName 'vmName' -NotePropertyValue ($sharedInstanceObject.networks.nodeBFqdn).split(".")[0]
        $productsNodesNodeBPropertiesObject | Add-Member -NotePropertyName 'vrniNodeSize' -NotePropertyValue $sharedInstanceObject.networks.nodeBSize.tolower()
        $productsNodesNodeBPropertiesObject | Add-Member -NotePropertyName 'hostName' -NotePropertyValue $sharedInstanceObject.networks.nodeBFqdn
        $productsNodesNodeBPropertiesObject | Add-Member -NotePropertyName 'ip' -NotePropertyValue $sharedInstanceObject.networks.nodeBIpAddress
        $productsNodesNodeBPropertiesObject | Add-Member -NotePropertyName 'ipPool' -NotePropertyValue ""
        $productsNodesNodeBPropertiesObject | Add-Member -NotePropertyName 'additionalVips' -NotePropertyValue ""
    
    
        $productsNodesNodeCPropertiesObject = New-Object -type psobject
        $productsNodesNodeCPropertiesObject | Add-Member -NotePropertyName 'vmName' -NotePropertyValue ($sharedInstanceObject.networks.nodeCFqdn).split(".")[0]
        $productsNodesNodeCPropertiesObject | Add-Member -NotePropertyName 'vrniNodeSize' -NotePropertyValue $sharedInstanceObject.networks.nodeCSize.tolower()
        $productsNodesNodeCPropertiesObject | Add-Member -NotePropertyName 'hostName' -NotePropertyValue $sharedInstanceObject.networks.nodeCFqdn
        $productsNodesNodeCPropertiesObject | Add-Member -NotePropertyName 'ip' -NotePropertyValue $sharedInstanceObject.networks.nodeCIpAddress
        $productsNodesNodeCPropertiesObject | Add-Member -NotePropertyName 'ipPool' -NotePropertyValue ""
        $productsNodesNodeCPropertiesObject | Add-Member -NotePropertyName 'additionalVips' -NotePropertyValue ""
    }

    $productsNodesCollectorPropertiesObject = New-Object -type psobject
    $productsNodesCollectorPropertiesObject | Add-Member -NotePropertyName 'vmName' -NotePropertyValue ($sharedInstanceObject.networks.proxyFqdn).split(".")[0]
    $productsNodesCollectorPropertiesObject | Add-Member -NotePropertyName 'vrniNodeSize' -NotePropertyValue $sharedInstanceObject.networks.proxySize.tolower()
    $productsNodesCollectorPropertiesObject | Add-Member -NotePropertyName 'hostName' -NotePropertyValue $sharedInstanceObject.networks.proxyFqdn
    $productsNodesCollectorPropertiesObject | Add-Member -NotePropertyName 'ip' -NotePropertyValue $sharedInstanceObject.networks.proxyIpAddress
    $productsNodesCollectorPropertiesObject | Add-Member -NotePropertyName 'ipPool' -NotePropertyValue ""
    $productsNodesCollectorPropertiesObject | Add-Member -NotePropertyName 'additionalVips' -NotePropertyValue ""
    $productsNodesCollectorPropertiesObject | Add-Member -NotePropertyName 'network' -NotePropertyValue $sharedInstanceObject.networks.proxyPortgroup
    $productsNodesCollectorPropertiesObject | Add-Member -NotePropertyName 'gateway' -NotePropertyValue $sharedInstanceObject.networks.proxyGateway
    $productsNodesCollectorPropertiesObject | Add-Member -NotePropertyName 'netmask' -NotePropertyValue $sharedInstanceObject.networks.proxyNetmask
    
    $productNodeAObject = New-Object -type psobject
    $productNodeAObject | Add-Member -NotePropertyName 'type' -NotePropertyValue 'vrni-platform'
    $productNodeAObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsNodesNodeAPropertiesObject
    
    $productNodesArray = @($productNodeAObject)
    If ($sharedInstanceObject.networks.deploymentType -eq "Cluster")
    {
        $productNodeBObject = New-Object -type psobject
        $productNodeBObject | Add-Member -NotePropertyName 'type' -NotePropertyValue 'vrni-platform'
        $productNodeBObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsNodesNodeBPropertiesObject
        $productNodesArray += $productNodeBObject

        $productNodeCObject = New-Object -type psobject
        $productNodeCObject | Add-Member -NotePropertyName 'type' -NotePropertyValue 'vrni-platform'
        $productNodeCObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsNodesNodeCPropertiesObject
        $productNodesArray += $productNodeCObject
    }

    $productCollectorObject = New-Object -type psobject
    $productCollectorObject | Add-Member -NotePropertyName 'type' -NotePropertyValue 'vrni-collector'
    $productCollectorObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsNodesCollectorPropertiesObject
    $productNodesArray += $productCollectorObject

    $productsPropertiesObject = New-Object -type psobject
    $productsPropertiesObject | Add-Member -NotePropertyName 'authenticationType' -NotePropertyValue ''
    $productsPropertiesObject | Add-Member -NotePropertyName 'certificate' -NotePropertyValue "locker:certificate:$($networkslockerCertId)"
    $productsPropertiesObject | Add-Member -NotePropertyName 'contentLibraryItemId:platform' -NotePropertyValue ''
    $productsPropertiesObject | Add-Member -NotePropertyName 'contentLibraryItemId:proxy' -NotePropertyValue ''
    $productsPropertiesObject | Add-Member -NotePropertyName 'productPassword' -NotePropertyValue "locker:password:$($networkslockerAdminPasswordVmid)"
    $productsPropertiesObject | Add-Member -NotePropertyName 'licenseRef' -NotePropertyValue ''
    $productsPropertiesObject | Add-Member -NotePropertyName 'ntp' -NotePropertyValue $sharedInstanceObject.networks.ntpServers
    If ($sharedInstanceObject.networks.configureAffinity -eq 'Selected')
    {
        $productsPropertiesObject | Add-Member -NotePropertyName 'affinityRule' -NotePropertyValue $true
    }
    else
    {
        $productsPropertiesObject | Add-Member -NotePropertyName 'affinityRule' -NotePropertyValue $false
    }
    $productsPropertiesObject | Add-Member -NotePropertyName 'configureAffinitySeparateAll' -NotePropertyValue 'true'
    $productsPropertiesObject | Add-Member -NotePropertyName 'masterVidmEnabled' -NotePropertyValue 'false'
    If ($sharedInstanceObject.networks.fipsMode -eq 'Selected')
    {
        $productsPropertiesObject | Add-Member -NotePropertyName 'fipsMode' -NotePropertyValue 'true'
    }
    else
    {
        $productsPropertiesObject | Add-Member -NotePropertyName 'fipsMode' -NotePropertyValue 'false'
    }    
    $productsPropertiesObject | Add-Member -NotePropertyName 'monitorWithvROps' -NotePropertyValue 'false'

    $clusterVIPObject = New-Object -type psobject
    $clusterVIPObject | Add-Member -NotePropertyName 'clusterVips' -NotePropertyValue @()
    
    $productsObject = New-Object -type psobject
    $productsObject | Add-Member -NotePropertyName 'tenant' -NotePropertyValue 'default'
    $productsObject | Add-Member -NotePropertyName 'version' -NotePropertyValue $sharedInstanceObject.version
    $productsObject | Add-Member -NotePropertyName 'id' -NotePropertyValue 'vrni'
    $productsObject | Add-Member -NotePropertyName 'clusterVIP' -NotePropertyValue $clusterVIPObject
    $productsObject | Add-Member -NotePropertyName 'fleetEnabled' -NotePropertyValue $true
    $productsObject | Add-Member -NotePropertyName 'nodes' -NotePropertyValue $productNodesArray
    $productsObject | Add-Member -NotePropertyName 'properties' -NotePropertyValue $productsPropertiesObject
    $productsObject | Add-Member -NotePropertyName 'references' -NotePropertyValue @()
    
    $networksJsonObject = New-Object -type psobject
    $networksJsonObject | Add-Member -NotePropertyName 'infrastructure' -NotePropertyValue $infraStructureObject
    $networksJsonObject | Add-Member -NotePropertyName 'products' -NotePropertyValue @($productsObject)
    $networksJsonObject | Add-Member -NotePropertyName 'metaData' -NotePropertyValue (New-Object -type psobject)
    $networksJsonObject | Add-Member -NotePropertyName 'requestId' -NotePropertyValue $null
    $networksJsonObject | Add-Member -NotePropertyName 'fleet' -NotePropertyValue $true

    LogMessage -Type INFO -Message "Exporting the Logs Deployment JSON to opsNetworksDeploymentSpec-$(($sharedInstanceObject.networks.nodeAFqdn).split(".")[0]).json"
    ConvertTo-Json $networksJsonObject -depth 20 | Out-File "opsNetworksDeploymentSpec-$(($sharedInstanceObject.networks.nodeAFqdn).split(".")[0]).json"
}

Function New-DayNNetworksModernJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$sharedInstanceObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
        )

    <# Reference Sample JSON 9.1
    '{
        "componentSpecs": [
            {
            "sddcLcmId": "18b9fe29-3db2-46a6-8d98-c13c163e5501",
            "componentType": "OPS_NETWORKS",
            "deploymentType": "OvaComponentSpec",
            "nodeSpecs": [
                {
                "nodeType": "PLATFORM",
                "version": "flt_net_install_version",
                "deploymentSpec": {
                    "fqdn": "flt_net_nodea_ip",
                    "deploymentOption": "flt_net_ha_mode_chosen",
                    "password": "flt_net_admin_password",
                    "ipv4Settings": {
                    "address": "flt_net_nodea_ip"
                    }
                }
                },
                {
                "nodeType": "COLLECTOR",
                "version": "flt_net_install_version",
                "deploymentSpec": {
                    "fqdn": "flt_net_prxy_ip",
                    "deploymentOption": "small",
                    "password": "flt_net_admin_password",
                    "ipv4Settings": {
                    "address": "flt_net_prxy_ip"
                    }
                }
                }
            ],
            "configSpec": {
                "adminPassword": "flt_net_admin_password"
            }
            }
        ]
        }'
    #> 
    <# Reference Sample JSON 9.1.1
    '{
        "componentSpecs": [
            {
            "sddcLcmId": "18b9fe29-3db2-46a6-8d98-c13c163e5501",
            "componentType": "OPS_NETWORKS",
            "deploymentType": "OvaComponentSpec",
            "nodeSpecs": [
                {
                "nodeType": "PLATFORM",
                "version": "flt_net_install_version",
                "deploymentSpec": {
                    "fqdn": "flt_net_nodea_ip",
                    "deploymentOption": "flt_net_ha_mode_chosen",
                    "password": "flt_net_admin_password",
                    "ipv4Settings": {
                    "address": "flt_net_nodea_ip",
                    "gateway": "10.11.99.1",
                    "netmask": "255.255.255.0"
                      },
                    "networkName": "flt_net_nodea_pg"
                }
                },
                {
                "nodeType": "COLLECTOR",
                "version": "flt_net_install_version",
                "deploymentSpec": {
                    "fqdn": "flt_net_prxy_ip",
                    "deploymentOption": "small",
                    "password": "flt_net_admin_password",
                    "ipv4Settings": {
                    "address": "flt_net_prxy_ip",
                    "gateway": "10.11.10.1",
                    "netmask": "255.255.255.0"
                    },
                    "networkName": "flt_net_prxy_pg"
                }
                }
            ],
            "configSpec": {
                "adminPassword": "flt_net_admin_password"
            }
            }
        ]
        }'
    #>
    If (!$userPromptBypass)
    {
        LogMessage -Type QUESTION -Message "Do you wish to retrieve SDDC LCM ID? (Y/N): " -skipnewline            
        Do
        {  
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }

    If ($componentInterrogationEnabled)
    { 
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "Fleet FQDN: " -skipnewline
                $fleetFqdn = Read-Host
                LogMessage -type INFO -message "Fleet Username (eg admin@vsp.local): " -skipnewline
                $fleetUserName = Read-Host
                LogMessage -type INFO -message "Fleet Password: " -skipnewline
                $adminPassword = Read-Host -AsSecureString
                $fleetPassword = New-DecodedPassword -securePassword $adminPassword
                $token = New-VSPBearerToken -fleetFqdn $fleetFqdn -fleetUserName $fleetUserName -fleetPassword $fleetPassword
            } Until ($token)
            $sddclcmId = Get-SddcLcmId -fleetUserName $fleetUserName -fleetPassword $fleetPassword -fleetFqdn $fleetFqdn
        }
        else
        {
            $fleetFqdn =  $sharedInstanceObject.vsp.fleetFqdn
            $fleetUserName = 'admin@vsp.local'
            $fleetPassword = $sharedInstanceObject.vsp.systemUserPassword
            $sddclcmId = Get-SddcLcmId -fleetUserName $fleetUserName -fleetPassword $fleetPassword -fleetFqdn $fleetFqdn
        }
    }
    else
    {
        $sddclcmId = "<-- ENTER SDDC LCM ID HERE -->"
    }

    $ipv4SettingsPlatformObject = New-Object -type psobject
    $ipv4SettingsPlatformObject | Add-Member -NotePropertyName 'address' -NotePropertyValue $sharedInstanceObject.networks.nodeAIpAddress
   If ($sharedInstanceObject.workbookLayout -notin @("9.0", "9.1"))
    {
    $ipv4SettingsPlatformObject | Add-Member -NotePropertyName 'gateway' -NotePropertyValue $sharedInstanceObject.networks.nodeGateway
    $ipv4SettingsPlatformObject | Add-Member -NotePropertyName 'netmask' -NotePropertyValue $sharedInstanceObject.networks.nodeNetmask
    }
    $deploymentSpecPlatformObject = New-Object -type psobject
    $deploymentSpecPlatformObject | Add-Member -NotePropertyName 'fqdn' -NotePropertyValue $sharedInstanceObject.networks.nodeAIpAddress
    $deploymentSpecPlatformObject | Add-Member -NotePropertyName 'deploymentOption' -NotePropertyValue $sharedInstanceObject.networks.deploymentType
    $deploymentSpecPlatformObject | Add-Member -NotePropertyName 'password' -NotePropertyValue $sharedInstanceObject.networks.systemUserPassword
    $deploymentSpecPlatformObject | Add-Member -NotePropertyName 'ipv4Settings' -NotePropertyValue $ipv4SettingsPlatformObject
    If ($sharedInstanceObject.workbookLayout -notin @("9.0", "9.1"))
    {
    $deploymentSpecPlatformObject | Add-Member -NotePropertyName 'networkName' -NotePropertyValue $sharedInstanceObject.networks.nodePortgroup
    }
    $ipv4SettingsCollectorObject = New-Object -type psobject
    $ipv4SettingsCollectorObject | Add-Member -NotePropertyName 'address' -NotePropertyValue $sharedInstanceObject.networks.proxyIpAddress
    If ($sharedInstanceObject.workbookLayout -notin @("9.0", "9.1"))
    {
    $ipv4SettingsCollectorObject | Add-Member -NotePropertyName 'gateway' -NotePropertyValue $sharedInstanceObject.networks.proxyGateway
    $ipv4SettingsCollectorObject | Add-Member -NotePropertyName 'netmask' -NotePropertyValue $sharedInstanceObject.networks.proxyNetmask
    }
    $deploymentSpecCollectorObject = New-Object -type psobject
    $deploymentSpecCollectorObject | Add-Member -NotePropertyName 'fqdn' -NotePropertyValue $sharedInstanceObject.networks.proxyIpAddress
    $deploymentSpecCollectorObject | Add-Member -NotePropertyName 'deploymentOption' -NotePropertyValue $sharedInstanceObject.networks.deploymentType
    $deploymentSpecCollectorObject | Add-Member -NotePropertyName 'password' -NotePropertyValue $sharedInstanceObject.networks.systemUserPassword
    $deploymentSpecCollectorObject | Add-Member -NotePropertyName 'ipv4Settings' -NotePropertyValue $ipv4SettingsCollectorObject
     If ($sharedInstanceObject.workbookLayout -notin @("9.0", "9.1"))
    {
    $deploymentSpecCollectorObject | Add-Member -NotePropertyName 'networkName' -NotePropertyValue $sharedInstanceObject.networks.proxyPortgroup
    }
    $nodeSpecsArray = @()
    $nodeSpecsArray += [pscustomobject]@{
        'nodeType' = 'PLATFORM'
        'version' = $sharedInstanceObject.version
        'deploymentSpec' = $deploymentSpecPlatformObject
    }
    $nodeSpecsArray += [pscustomobject]@{
        'nodeType' = 'COLLECTOR'
        'version' = $sharedInstanceObject.version
        'deploymentSpec' = $deploymentSpecCollectorObject
    }

    $configSpecObject = New-Object -type psobject
    $configSpecObject | Add-Member -NotePropertyName 'adminPassword' -NotePropertyValue $sharedInstanceObject.networks.systemUserPassword

    $componentSpecObject = New-Object -type psobject
    $componentSpecObject | Add-Member -NotePropertyName 'sddcLcmId' -NotePropertyValue $sddclcmId
    $componentSpecObject | Add-Member -NotePropertyName 'componentType' -NotePropertyValue 'OPS_NETWORKS'
    $componentSpecObject | Add-Member -NotePropertyName 'deploymentType' -NotePropertyValue 'OvaComponentSpec'
    $componentSpecObject | Add-Member -NotePropertyName 'nodeSpecs' -NotePropertyValue @($nodeSpecsArray)
    $componentSpecObject | Add-Member -NotePropertyName 'configSpec' -NotePropertyValue $configSpecObject

    $networksJsonObject = New-Object -type psobject
    $networksJsonObject | Add-Member -NotePropertyName 'componentSpecs' -NotePropertyValue @($componentSpecObject)

    LogMessage -Type INFO -Message "Exporting the Logs Deployment JSON to opsNetworksDeploymentSpec-$(($sharedInstanceObject.networks.nodeAFqdn).split(".")[0]).json"
    ConvertTo-Json $networksJsonObject -depth 20 | Out-File "opsNetworksDeploymentSpec-$(($sharedInstanceObject.networks.nodeAFqdn).split(".")[0]).json"
}
#EndRegion Ops for Networks

#Region RealTimeMetrics
Function New-DayNRealTimeMetrics
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$sharedInstanceObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )

    <# Reference Sample JSOM
    '{
        "componentSpecs": [
            {
            "sddcLcmId": "18b9fe29-3db2-46a6-8d98-c13c163e5501",
            "deploymentType": "VspComponentSpec",
            "componentType": "OPS_DATA_PLATFORM",
            "version": "9.1.0.0"
            }
        ]
    }'
    #>

    If (!$userPromptBypass)
    {
        LogMessage -Type QUESTION -Message "Do you wish to retrieve SDDC LCM ID? (Y/N): " -skipnewline            
        Do
        {  
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }

    If ($componentInterrogationEnabled)
    { 
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "Fleet FQDN: " -skipnewline
                $fleetFqdn = Read-Host
                LogMessage -type INFO -message "Fleet Username (eg admin@vsp.local): " -skipnewline
                $fleetUserName = Read-Host
                LogMessage -type INFO -message "Fleet Password: " -skipnewline
                $adminPassword = Read-Host -AsSecureString
                $fleetPassword = New-DecodedPassword -securePassword $adminPassword
                $token = New-VSPBearerToken -fleetFqdn $fleetFqdn -fleetUserName $fleetUserName -fleetPassword $fleetPassword
            } Until ($token)
            $sddclcmId = Get-SddcLcmId -fleetUserName $fleetUserName -fleetPassword $fleetPassword -fleetFqdn $fleetFqdn
        }
        else
        {
            $fleetFqdn =  $sharedInstanceObject.vsp.fleetFqdn
            $fleetUserName = 'admin@vsp.local'
            $fleetPassword = $sharedInstanceObject.vsp.systemUserPassword
            $sddclcmId = Get-SddcLcmId -fleetUserName $fleetUserName -fleetPassword $fleetPassword -fleetFqdn $fleetFqdn
        }
    }
    else
    {
        $sddclcmId = "<-- ENTER SDDC LCM ID HERE -->"
    }

    $componentSpecObject = New-Object -type psobject
    $componentSpecObject | Add-Member -NotePropertyName 'sddcLcmId' -NotePropertyValue $sddclcmId
    $componentSpecObject | Add-Member -NotePropertyName 'deploymentType' -NotePropertyValue 'VspComponentSpec'
    $componentSpecObject | Add-Member -NotePropertyName 'componentType' -NotePropertyValue 'OPS_DATA_PLATFORM'
    $componentSpecObject | Add-Member -NotePropertyName 'version' -NotePropertyValue $sharedInstanceObject.version

    $realTimeMetricsJsonObject = New-Object -type psobject
    $realTimeMetricsJsonObject | Add-Member -NotePropertyName 'componentSpecs' -NotePropertyValue @($componentSpecObject)

    LogMessage -Type INFO -Message "Exporting the Real Time Metrics Deployment JSON to realTimeMetricsDeploymentSpec-$($sharedInstanceObject.domainName).json"
    ConvertTo-Json $realTimeMetricsJsonObject -depth 20 | Out-File "realTimeMetricsDeploymentSpec-$($sharedInstanceObject.domainName).json"

}
#EndRegion RealTimeMetrics

#Region Automation
Function New-DayNAutomationModernJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$sharedInstanceObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )

    <# Reference Sample JSON
    '
    {
        "componentSpecs": [
            {
            "componentType": "VCFA",
            "deploymentType": "VspComponentSpec",
            "sddcLcmId": "18b9fe29-3db2-46a6-8d98-c13c163e5501",
            "fqdn": "vcf_automation_vip_fqdn",
            "version": "vcf_automation_version",
            "configSpec": {
                "size": "small",
                "adminSystemPassword": "VMw@re1!VMw@re1!"
            },
            "vspClusterSpec": {
                "deploymentType": "VspClusterSpec",
                "sddcLcmId": "18b9fe29-3db2-46a6-8d98-c13c163e5501",
            "platformFqdn": "vcf_automation_auto_sr_fqdn",
            "systemUserPassword": "vcf_automation_admin_password",
            "size": "vcf_automation_size_chosen",
            "ipv4Pool": {
            "cidr": "vcf_automation_runtime_cidr"
            }
        }
        }
    ]
    }
    '
    #>

    If (!$userPromptBypass)
    {
        LogMessage -Type QUESTION -Message "Do you wish to retrieve SDDC LCM ID? (Y/N): " -skipnewline            
        Do
        {  
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }

    If ($componentInterrogationEnabled)
    { 
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "Fleet FQDN: " -skipnewline
                $fleetFqdn = Read-Host
                LogMessage -type INFO -message "Fleet Username (eg admin@vsp.local): " -skipnewline
                $fleetUserName = Read-Host
                LogMessage -type INFO -message "Fleet Password: " -skipnewline
                $adminPassword = Read-Host -AsSecureString
                $fleetPassword = New-DecodedPassword -securePassword $adminPassword
                $token = New-VSPBearerToken -fleetFqdn $fleetFqdn -fleetUserName $fleetUserName -fleetPassword $fleetPassword
            } Until ($token)
            $sddclcmId = Get-SddcLcmId -fleetUserName $fleetUserName -fleetPassword $fleetPassword -fleetFqdn $fleetFqdn
        }
        else
        {
            $fleetFqdn =  $sharedInstanceObject.vsp.fleetFqdn
            $fleetUserName = 'admin@vsp.local'
            $fleetPassword = $sharedInstanceObject.vsp.systemUserPassword
            $sddclcmId = Get-SddcLcmId -fleetUserName $fleetUserName -fleetPassword $fleetPassword -fleetFqdn $fleetFqdn
        }
    }
    else
    {
        $sddclcmId = "<-- ENTER SDDC LCM ID HERE -->"
    }

    $ipv4PoolObject = New-Object -type psobject
    If ($sharedInstanceObject.automation.addressingMode -eq "pool")
    {
        $ipRangeObject = New-Object -type psobject
        $ipRangeObject | Add-Member -NotePropertyName 'startIpAddress' -NotePropertyValue $sharedInstanceObject.automation.startIpAddress
        $ipRangeObject | Add-Member -NotePropertyName 'endIpAddress' -NotePropertyValue $sharedInstanceObject.automation.endIpAddress
        $ipv4PoolObject | Add-Member -NotePropertyName 'ipRange' -NotePropertyValue $ipRangeObject
    }
    else
    {
        $ipv4PoolObject | Add-Member -NotePropertyName 'cidr' -NotePropertyValue $sharedInstanceObject.automation.cidr
    }

    $vspClusterSpecObject = New-Object -type psobject
    $vspClusterSpecObject | Add-Member -NotePropertyName 'deploymentType' -NotePropertyValue 'VspClusterSpec'
    $vspClusterSpecObject | Add-Member -NotePropertyName 'sddcLcmId' -NotePropertyValue $sddclcmId
    $vspClusterSpecObject | Add-Member -NotePropertyName 'platformFqdn' -NotePropertyValue $sharedInstanceObject.automation.platformFqdn
    $vspClusterSpecObject | Add-Member -NotePropertyName 'systemUserPassword' -NotePropertyValue $sharedInstanceObject.automation.adminUserPassword
    $vspClusterSpecObject | Add-Member -NotePropertyName 'size' -NotePropertyValue $sharedInstanceObject.automation.size
    $vspClusterSpecObject | Add-Member -NotePropertyName 'version' -NotePropertyValue $sharedInstanceObject.version
    $vspClusterSpecObject | Add-Member -NotePropertyName 'ipv4Pool' -NotePropertyValue $ipv4PoolObject

    $vcdMigratorSizeObject = New-Object -type psobject
    $vcdMigratorSizeObject | Add-Member -NotePropertyName 'size' -NotePropertyValue $sharedInstanceObject.automation.size

    $vcdMigratorObject = New-Object -type psobject
    $vcdMigratorObject | Add-Member -NotePropertyName 'deploymentType' -NotePropertyValue 'VspComponentSpec'
    $vcdMigratorObject | Add-Member -NotePropertyName 'sddcLcmId' -NotePropertyValue $sddclcmId
    $vcdMigratorObject | Add-Member -NotePropertyName 'componentType' -NotePropertyValue 'VCD_MIGRATOR'
    $vcdMigratorObject | Add-Member -NotePropertyName 'repository' -NotePropertyValue (New-Object -type psobject)
    $vcdMigratorObject | Add-Member -NotePropertyName 'componentNamespace' -NotePropertyValue 'vcd-migrator'
    $vcdMigratorObject | Add-Member -NotePropertyName 'version' -NotePropertyValue $sharedInstanceObject.version
    $vcdMigratorObject | Add-Member -NotePropertyName 'configSpec' -NotePropertyValue $vcdMigratorSizeObject

    $configSpecObject = New-Object -type psobject
    $configSpecObject | Add-Member -NotePropertyName 'size' -NotePropertyValue $sharedInstanceObject.automation.size
    $configSpecObject | Add-Member -NotePropertyName 'adminSystemPassword' -NotePropertyValue $sharedInstanceObject.automation.adminUserPassword
    $configSpecObject | Add-Member -NotePropertyName 'VCD_MIGRATOR' -NotePropertyValue $vcdMigratorObject

    $componentSpecObject = New-Object -type psobject
    $componentSpecObject | Add-Member -NotePropertyName 'componentType' -NotePropertyValue 'VCFA'
    $componentSpecObject | Add-Member -NotePropertyName 'deploymentType' -NotePropertyValue 'VspComponentSpec'
    $componentSpecObject | Add-Member -NotePropertyName 'sddcLcmId' -NotePropertyValue $sddclcmId
    $componentSpecObject | Add-Member -NotePropertyName 'fqdn' -NotePropertyValue $sharedInstanceObject.automation.vipFqdn
    $componentSpecObject | Add-Member -NotePropertyName 'componentNamespace' -NotePropertyValue 'prelude'
    $componentSpecObject | Add-Member -NotePropertyName 'repository' -NotePropertyValue (New-Object -type psobject)
    $componentSpecObject | Add-Member -NotePropertyName 'version' -NotePropertyValue $sharedInstanceObject.version
    $componentSpecObject | Add-Member -NotePropertyName 'configSpec' -NotePropertyValue $configSpecObject
    $componentSpecObject | Add-Member -NotePropertyName 'vspClusterSpec' -NotePropertyValue $vspClusterSpecObject

    $automationJsonObject = New-Object -type psobject
    $automationJsonObject | Add-Member -NotePropertyName 'componentSpecs' -NotePropertyValue @($componentSpecObject)

    LogMessage -Type INFO -Message "Exporting the Automation Deployment JSON to automationDeploymentSpec-$(($sharedInstanceObject.automation.vipFqdn).split(".")[0]).json"
    ConvertTo-Json $automationJsonObject -depth 20 | Out-File "automationDeploymentSpec-$(($sharedInstanceObject.automation.vipFqdn).split(".")[0]).json"
}
#EndRegion Automation

#Region Installer
Function New-DayNCompleteFleet
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$sharedInstanceObject,
        [Parameter (Mandatory = $true)] [Object]$managementObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [switch]$platformTools,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )

    <# Revised Reference JSON Spec 9.1
        "workflowType": "VCF_COMPLETE",
        "sddcId": "sfo-m01-vc01",
        "vcfInstanceName": "San Francisco",
        "sddcManagerSpec": {
            "hostname": "sfo-vcf01.sfo.rainpole.io",
            "sslThumbprint": "4B:E1:25:02:55:B2:31:E6:D9:DF:5D:D9:1D:F7:1D:6D:D9:46:3A:8B:84:89:DF:91:34:9F:67:F3:62:47:46:3B",
            "useExistingDeployment": true
        },
        "vcenterSpec": {
            "vcenterHostname": "sfo-m01-vc01.sfo.rainpole.io",
            "sslThumbprint": "ED:F2:6A:DC:1D:8E:74:D2:18:49:E5:EB:5C:26:59:7B:45:9D:9D:15:CB:65:4A:84:40:E0:BA:F5:79:87:DD:28",
            "adminUserSsoPassword": "VMw@re1!VMw@re1!",
            "adminUserSsoUsername": "administrator@vsphere.local",
            "useExistingDeployment": true
        },
        "vcfOperationsSpec": {
            "nodes": [
            {
                "hostname": "flt-ops01a.rainpole.io",
                "type": "master",
                "rootUserPassword": "VMw@re1!VMw@re1!"
            }
            ],
            "adminUserPassword": "VMw@re1!VMw@re1!",
            "applianceSize": "medium",
            "useExistingDeployment": false,
            "loadBalancerFqdn": null
        },
        "vcfOperationsCollectorSpec": {
            "hostname": "sfo-cp01.sfo.rainpole.io",
            "rootUserPassword": "VMw@re1!VMw@re1!",
            "applianceSize": "small",
            "useExistingDeployment": false
        },
        "vcfAutomationSpec": {
            "hostname": "flt-auto01.rainpole.io",
            "platformFqdn": "flt-vcfa-sr01.rainpole.io",
            "adminUserPassword": "VMw@re1!VMw@re1!",
            "nodePrefix": "flt-auto",
            "useExistingDeployment": false,
            "ipPool": [
            "10.11.99.151",
            "10.11.99.152",
            "10.11.99.153",
            "10.11.99.154",
            "10.11.99.155"
            ],
            "internalClusterCidr": "198.18.0.0/15"
        },
        "licenseServerSpec": {
            "hostname": "flt-lc01.rainpole.io"
        },
        "vcfManagementComponentsInfrastructureSpec": {
            "localRegionNetwork": {
            "networkName": "sfo-m01-cl01-vds01-pg-vcf-proxy",
            "subnetMask": "255.255.255.0",
            "gateway": "10.13.10.1"
            },
            "xRegionNetwork": {
            "networkName": "sfo-m01-cl01-vds01-pg-vcf-mgmt",
            "subnetMask": "255.255.255.0",
            "gateway": "10.11.99.1"
            }
        }
    #>

     <# Revised Reference JSON Spec 9.1.1 - Small HA - 
        {
          "sddcId": "sfo-m01-vc01",
          "vcfInstanceName": "San Francisco",
          "sddcManagerSpec": {
            "hostname": "sfo-vcf01.sfo.rainpole.io",
            "sslThumbprint": "4D:67:20:7C:5E:0B:78:46:31:F6:24:9E:92:41:7C:90:31:FE:A5:9F:5B:13:AF:5D:01:21:4C:2E:3F:EC:F7:78",
            "useExistingDeployment": true
          },
          "vcenterSpec": {
            "vcenterHostname": "sfo-m01-vc01.sfo.rainpole.io",
            "sslThumbprint": "35:FE:2D:E5:E2:C3:B6:58:E4:06:4F:F2:AC:E5:27:BF:A2:5A:6B:F7:BB:CB:5C:46:5A:C0:33:5D:65:F6:99:5A",
            "adminUserSsoPassword": "VMw@re1!VMw@re1!",
            "adminUserSsoUsername": "administrator@vsphere.local",
            "useExistingDeployment": true
          },
          "workflowType": "VCF_COMPLETE",
          "vcfOperationsSpec": {
            "applianceSize": "small",
            "adminUserPassword": "VMw@re1!VMw@re1!",
            "useExistingDeployment": false,
             "nodes": [
              {
                "hostname": "flt-ops01a.rainpole.io",
                "rootUserPassword": "VMw@re1!VMw@re1!",
                "type": "master"
              },
              {
                "hostname": "flt-ops01b.rainpole.io",
                "rootUserPassword": "VMw@re1!VMw@re1!",
                "type": "replica"
              }
            ]
          },
          "ceipEnabled": true,
          "vcfManagementComponentsInfrastructureSpec": {
            "xRegionNetwork": {
              "networkName": "sfo-m01-cl01-vds01-pg-vcf-mgmt",
              "gateway": "10.11.99.1",
              "subnetMask": "255.255.255.0"
            }
          },
          "vcfAutomationSpec": {
            "ipPool": [
              "10.11.99.46",
              "10.11.99.47",
              "10.11.99.48",
              "10.11.99.49",
              "10.11.99.50"
            ],
            "hostname": "flt-auto01.rainpole.io",
            "platformFqdn": "sfo-sr01.sfo.rainpole.io",
            "adminUserPassword": "VMw@re1!VMw@re1!",
            "nodePrefix": "sfo-m01-vc01-node-01",
            "internalClusterCidr": "240.0.0.0/15",
            "useExistingDeployment": false,
            "size": "small"
          },
          "vcfOperationsCollectorSpec": {
            "applianceSize": "small",
            "hostname": "sfo-w01-vc01.sfo.rainpole.io",
            "rootUserPassword": "VMw@re1!VMw@re1!",
            "useExistingDeployment": false
          },
          "licenseServerSpec": {
            "hostname": "flt-lc01.rainpole.io"
          },
          "version": "9.1.1.0"
        }

               #>

    If (!$userPromptBypass)
    {
        LogMessage -Type QUESTION -Message "Do you wish to retrieve fingerprints for SDDC Manager and vCenter? (Y/N): " -skipnewline
        Do
        {  
            $componentInterrogationResponse = Read-Host    
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }

    #sddcManagerSpec
    If ($componentInterrogationEnabled)
    {
        $sddcMgrFingerprint = (echo "Q" | openssl.exe s_client -connect "$($managementObject.sddcManager.fqdn):443" -showcerts 2>$null | Filter-X509 | openssl.exe x509 -noout -fingerprint -sha256).split("sha256 Fingerprint=")[1]
    }
    else
    {
        $sddcMgrFingerprint = "<--ENTER-SDDCMGR-FINGERPRINT-HERE-->"
    }    
    $sddcManagerSpecObject = New-Object -type psobject
    $sddcManagerSpecObject | Add-Member -NotePropertyName 'hostname' -NotePropertyValue $managementObject.sddcManager.fqdn
    $sddcManagerSpecObject | Add-Member -NotePropertyName 'sslThumbprint' -NotePropertyValue $sddcMgrFingerprint
    $sddcManagerSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue 'true'

    #vcenterSpec
    If ($componentInterrogationEnabled)
    {
        $vCenterFingerprint = (echo "Q" | openssl.exe s_client -connect "$($managementObject.vCenterServer.fqdn):443" -showcerts 2>$null | Filter-X509 | openssl.exe x509 -noout -fingerprint -sha256).split("sha256 Fingerprint=")[1]
    }
    else
    {
        $vCenterFingerprint = "<--ENTER-VCENTER-FINGERPRINT-HERE-->"
    }    
    $vCenterSpecObject = New-Object -type psobject
    $vCenterSpecObject | Add-Member -NotePropertyName 'vcenterHostname' -NotePropertyValue $managementObject.vCenterServer.fqdn
    $vCenterSpecObject | Add-Member -NotePropertyName 'sslThumbprint' -NotePropertyValue $vCenterFingerprint
    $vCenterSpecObject | Add-Member -NotePropertyName 'adminUserSsoUsername' -NotePropertyValue $managementObject.vCenterServer.adminUser
    $vCenterSpecObject | Add-Member -NotePropertyName 'adminUserSsoPassword' -NotePropertyValue $managementObject.vCenterServer.adminPassword    
    $vCenterSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue 'true'

    #vcfOperationsSpec
    $vcfOpsNodesObject = @()
    If (($sharedInstanceObject.operations.fleetManagementDeploymentModel -eq "Simple") -or (($platformTools) -and ($sharedInstanceObject.deploymentProfile.fleetManagementDeploymentModel -eq "single")))
    {
        $vcfOpsNodesObjectNodeA = [pscustomobject]@{
            'hostname' = $sharedInstanceObject.operations.nodeAFqdn
            'type' = 'master'                    
        }
        If ($sharedInstanceObject.deploymentProfile.deferredCustomPasswords -eq "Selected")
        {
            $vcfOpsNodesObjectNodeA | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.rootUserPassword
        }
        $vcfOpsNodesObject += $vcfOpsNodesObjectNodeA
    }
    elseif (($sharedInstanceObject.operations.fleetManagementDeploymentModel -eq "High Availability (Three-node)") -or (($platformTools) -and ($sharedInstanceObject.deploymentProfile.fleetManagementDeploymentModel -eq "highlyAvailable")))
    {
        $vcfOpsNodesObjectNodeA = [pscustomobject]@{
            'hostname' = $sharedInstanceObject.operations.nodeAFqdn
            'type' = 'master'                    
        }

        $vcfOpsNodesObjectNodeB = [pscustomobject]@{
            'hostname' = $sharedInstanceObject.operations.nodeBFqdn
            'type' = 'replica'                    
        }
        
        $vcfOpsNodesObjectNodeC = [pscustomobject]@{
            'hostname' = $sharedInstanceObject.operations.nodeCFqdn
            'type' = 'data'                    
        }
        If ($sharedInstanceObject.deploymentProfile.deferredCustomPasswords -eq "Selected")
        {
            $vcfOpsNodesObjectNodeA | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.rootUserPassword
                         If ($sharedInstanceObject.workbookLayout -eq "9.1.0")
            {
            $vcfOpsNodesObjectNodeB | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.rootUserPassword
            $vcfOpsNodesObjectNodeC | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.rootUserPassword
            }
            else {
            $vcfOpsNodesObjectNodeC | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.dataRootUserPassword
            $vcfOpsNodesObjectNodeB | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.replicaRootUserPassword
            }
        }
        $vcfOpsNodesObject += $vcfOpsNodesObjectNodeA
        $vcfOpsNodesObject += $vcfOpsNodesObjectNodeB
        If (($sharedInstanceObject.workbookLayout -in @("9.0.0", "9.1.0")) -or ($sharedInstanceObject.operations.applianceSize -ne "Small"))
        {
        $vcfOpsNodesObject += $vcfOpsNodesObjectNodeC
        }
    }
    $vcfOperationsSpecObject = New-Object -type psobject
    $vcfOperationsSpecObject | Add-Member -NotePropertyName 'nodes' -NotePropertyValue @($vcfOpsNodesObject)
    If (($sharedInstanceObject.deploymentProfile.deferredCustomPasswords -eq "Selected") -or $platformTools)
    {
        $vcfOperationsSpecObject | Add-Member -NotePropertyName 'adminUserPassword' -NotePropertyValue $sharedInstanceObject.operations.adminUserPassword
    }
    $vcfOperationsSpecObject | Add-Member -NotePropertyName 'applianceSize' -NotePropertyValue $sharedInstanceObject.operations.applianceSize
    $vcfOperationsSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue $false
    If (($sharedInstanceObject.fleetManagementDeploymentModel -eq "highlyAvailable") -and ($sharedInstanceObject.operations.vipFqdn -ne "Value Missing"))
    {
        $vcfOperationsSpecObject | Add-Member -NotePropertyName 'loadBalancerFqdn' -NotePropertyValue $sharedInstanceObject.operations.vipFqdn
    }

    #vcfOperationsCollectorSpec
    $vcfOperationsCollectorSpecObject = New-Object -type psobject
    $vcfOperationsCollectorSpecObject | Add-Member -NotePropertyName 'hostname' -NotePropertyValue $sharedInstanceObject.operations.opsCollectorFqdn
    If (($sharedInstanceObject.deploymentProfile.deferredCustomPasswords -eq "Selected") -or $platformTools)
    {
        $vcfOperationsCollectorSpecObject | Add-Member -NotePropertyName 'rootUserPassword' -NotePropertyValue $sharedInstanceObject.operations.opsCollectorRootUserPassword
    }
    $vcfOperationsCollectorSpecObject | Add-Member -NotePropertyName 'applianceSize' -NotePropertyValue $sharedInstanceObject.operations.collectorApplianceSize
    $vcfOperationsCollectorSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue $false

    #vcfAutomationSpec
     If ($sharedInstanceObject.automation.vcfaSkip -ne "Selected")
    {
        $ipPoolArray = @()
        $ipPoolArray += $sharedInstanceObject.automation.nodeAIpAddress
        $ipPoolArray += $sharedInstanceObject.automation.nodeBIpAddress
        $ipPoolArray += $sharedInstanceObject.automation.nodeCIpAddress
        $ipPoolArray += $sharedInstanceObject.automation.nodeDIpAddress
        $ipPoolArray += $sharedInstanceObject.automation.nodeEIpAddress
        $vcfAutomationSpecObject = New-Object -type psobject
        $vcfAutomationSpecObject | Add-Member -NotePropertyName 'hostname' -NotePropertyValue $sharedInstanceObject.automation.vipFqdn
        $vcfAutomationSpecObject | Add-Member -NotePropertyName 'platformFqdn' -NotePropertyValue $sharedInstanceObject.automation.platformFqdn
        If ($sharedInstanceObject.deploymentProfile.deferredCustomPasswords -eq "Selected")
        {
            $vcfAutomationSpecObject | Add-Member -NotePropertyName 'adminUserPassword' -NotePropertyValue $sharedInstanceObject.automation.adminUserPassword
        }
        $vcfAutomationSpecObject | Add-Member -NotePropertyName 'nodePrefix' -NotePropertyValue $sharedInstanceObject.automation.vcfaNodePrefix
        $vcfAutomationSpecObject | Add-Member -NotePropertyName 'size' -NotePropertyValue $sharedInstanceObject.automation.size
        $vcfAutomationSpecObject | Add-Member -NotePropertyName 'useExistingDeployment' -NotePropertyValue $false
        $vcfAutomationSpecObject | Add-Member -NotePropertyName 'ipPool' -NotePropertyValue $ipPoolArray
        $vcfAutomationSpecObject | Add-Member -NotePropertyName 'internalClusterCidr' -NotePropertyValue $sharedInstanceObject.automation.internalClusterCidr
    }
    #licenseServerSpec
    $licenseServerSpecObject = New-Object -type psobject
    $licenseServerSpecObject | Add-Member -NotePropertyName 'hostname' -NotePropertyValue $sharedInstanceObject.licenseServer.fqdn

    #vcfManagementComponentsInfrastructureSpec
    $localRegionNetworkObject = New-Object -type psobject
    $localRegionNetworkObject | Add-Member -NotePropertyName 'networkName' -NotePropertyValue $sharedInstanceObject.operations.collectorMgmtPortgroup
    $localRegionNetworkObject | Add-Member -NotePropertyName 'subnetMask' -NotePropertyValue $sharedInstanceObject.operations.collectorMgmtSubnetMask
    $localRegionNetworkObject | Add-Member -NotePropertyName 'gateway' -NotePropertyValue $sharedInstanceObject.operations.collectorMgmtGw
    
    $xRegionNetworkObject = New-Object -type psobject
    $xRegionNetworkObject | Add-Member -NotePropertyName 'networkName' -NotePropertyValue $sharedInstanceObject.operations.fltMgmtPortgroup
    $xRegionNetworkObject | Add-Member -NotePropertyName 'subnetMask' -NotePropertyValue $sharedInstanceObject.operations.fltMgmtSubnetMask
    $xRegionNetworkObject | Add-Member -NotePropertyName 'gateway' -NotePropertyValue $sharedInstanceObject.operations.fltMgmtGw

    $vcfManagementComponentsInfrastructureSpecObject = New-Object -type psobject
    If ($sharedInstanceObject.deploymentProfile.opsProxyOnDifferentNetwork -eq "Selected")
    {
        $vcfManagementComponentsInfrastructureSpecObject | Add-Member -NotePropertyName 'localRegionNetwork' -NotePropertyValue $localRegionNetworkObject
    }
    $vcfManagementComponentsInfrastructureSpecObject | Add-Member -NotePropertyName 'xRegionNetwork' -NotePropertyValue $xRegionNetworkObject

    #Assemble Final Object
    $completeFleetJsonObject = New-Object -type psobject
    $completeFleetJsonObject | Add-Member -NotePropertyName 'workflowType' -NotePropertyValue 'VCF_COMPLETE'
    $completeFleetJsonObject | Add-Member -NotePropertyName 'sddcId' -NotePropertyValue $managementObject.domainName
    $completeFleetJsonObject | Add-Member -NotePropertyName 'vcfInstanceName' -NotePropertyValue $sharedInstanceObject.vcfInstanceName
    $completeFleetJsonObject | Add-Member -NotePropertyName 'sddcManagerSpec' -NotePropertyValue $sddcManagerSpecObject
    $completeFleetJsonObject | Add-Member -NotePropertyName 'vcenterSpec' -NotePropertyValue $vCenterSpecObject
    $completeFleetJsonObject | Add-Member -NotePropertyName 'vcfOperationsSpec' -NotePropertyValue $vcfOperationsSpecObject
    $completeFleetJsonObject | Add-Member -NotePropertyName 'vcfOperationsCollectorSpec' -NotePropertyValue $vcfOperationsCollectorSpecObject
    $completeFleetJsonObject | Add-Member -NotePropertyName 'vcfAutomationSpec' -NotePropertyValue $vcfAutomationSpecObject
    $completeFleetJsonObject | Add-Member -NotePropertyName 'licenseServerSpec' -NotePropertyValue $licenseServerSpecObject
    $completeFleetJsonObject | Add-Member -NotePropertyName 'vcfManagementComponentsInfrastructureSpec' -NotePropertyValue $vcfManagementComponentsInfrastructureSpecObject

    LogMessage -Type INFO -Message "Exporting the Complete Fleet Deployment JSON to completeFleetDeploymentSpec-$($managementObject.domainName).json"
    ConvertTo-Json $completeFleetJsonObject -depth 20 | Out-File "completeFleetDeploymentSpec-$($managementObject.domainName).json"
}
#EndRegion Installer

#Region AVI Load Balancer
Function New-AviLbJsonFile
{
    Param (
        [Parameter (Mandatory = $true)] [Object]$instanceObject,
        [Parameter (Mandatory = $false)] [switch]$userPromptBypass,
        [Parameter (Mandatory = $false)] [bool]$componentInterrogationEnabled
    )

    If (!$userPromptBypass)
    {
        Do
        {
            LogMessage -Type QUESTION -Message "Do you wish to retrieve Bundle ID and NSX Cluster ID from SDDC Manager? (Y/N): " -skipnewline
            $componentInterrogationResponse = Read-Host
        } Until ($componentInterrogationResponse -in "Y","N")
        $componentInterrogationEnabled = ($componentInterrogationResponse -eq "Y")
    }

    If ($componentInterrogationEnabled)
    {
        If (!$userPromptBypass)
        {
            Do
            {
                LogMessage -type INFO -message "SDDC Manager FQDN: " -skipnewline
                $sddcMgrFqdn = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator: " -skipnewline
                $sddcMgrUser = Read-Host
                LogMessage -type INFO -message "SDDC Manager Administrator password: " -skipnewline
                $adminPassword = Read-Host -AsSecureString
                $decodedPassword = New-DecodedPassword -securePassword $adminPassword
                New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
                If (!($accessToken))
                {
                    LogMessage -type ERROR -message "Failed to authenticate to SDDC Manager $sddcMgrFqdn. Please check details and try again"
                }
            } Until ($accessToken)
        }
        else
        {
            $sddcMgrFqdn = $instanceObject.sddcManager.fqdn
            $sddcMgrUser = $instanceObject.sddcManager.adminUser
            $decodedPassword = $instanceObject.sddcManager.adminPassword
            New-VCFToken -fqdn $sddcMgrFqdn -username $sddcMgrUser -password $decodedPassword *>$null
        }

        # Retrieve bundleId by matching version and NSX_ALB component type (first 6 chars, e.g. 32.1.3)
        $aviLbVersionPrefix = $instanceObject.aviLb.version.Substring(0, [Math]::Min(6, $instanceObject.aviLb.version.Length))
        LogMessage -type INFO -message "Retrieving AVI Load Balancer Bundle ID from SDDC Manager for version $aviLbVersionPrefix"
        $aviBundle = Get-VCFBundleDetails -version $aviLbVersionPrefix -componentType "NSX_ALB"
        If ($aviBundle)
        {
            $bundleId = $aviBundle.id
            LogMessage -type INFO -message "AVI Load Balancer Bundle ID: $bundleId - Found"
        }
        else
        {
            LogMessage -type WARNING -message "No ALB bundle matched version '$($instanceObject.aviLb.version)'. Falling back to placeholder."
            $bundleId = '<-- ENTER BUNDLE ID FOR AVI VERSION ' + $instanceObject.aviLb.version + ' HERE -->'
        }

        # Retrieve NSX Cluster ID for this domain
        LogMessage -type INFO -message "Retrieving NSX Cluster ID from SDDC Manager for domain $($instanceObject.domainName)"
        $nsxCluster = Get-VCFNsxClusterByDomain -domainName $instanceObject.domainName
        If ($nsxCluster)
        {
            $nsxClusterId = $nsxCluster.id
            LogMessage -type INFO -message "NSX Cluster ID for domain $($instanceObject.domainName): $nsxClusterId - Found"
        }
        else
        {
            LogMessage -type WARNING -message "No NSX cluster found for domain '$($instanceObject.domainName)'. Falling back to placeholder."
            $nsxClusterId = '<-- ENTER NSX CLUSTER ID FOR DOMAIN ' + $instanceObject.domainName + ' HERE -->'
        }
    }
    else
    {
        $bundleId = '<-- ENTER BUNDLE ID FOR AVI VERSION ' + $instanceObject.aviLb.version + ' HERE -->'
        $nsxClusterId = '<-- ENTER NSX CLUSTER ID FOR DOMAIN ' + $instanceObject.domainName + ' HERE -->'
    }

    # Build nodes array - HA mode determines how many nodes are included
    $nodesArray = @()
    $nodesArray += [pscustomobject]@{ 'ipAddress' = $instanceObject.aviLb.mgraIp }
    If ($instanceObject.aviLb.haMode -eq "High-Availability")
    {
        $nodesArray += [pscustomobject]@{ 'ipAddress' = $instanceObject.aviLb.mgrbIp }
        $nodesArray += [pscustomobject]@{ 'ipAddress' = $instanceObject.aviLb.mgrcIp }
    }

    # Assemble the JSON spec
    $aviLbJsonObject = New-Object -type psobject
    $aviLbJsonObject | Add-Member -NotePropertyName 'clusterName' -NotePropertyValue $instanceObject.aviLb.clusterName
    $aviLbJsonObject | Add-Member -NotePropertyName 'formFactor' -NotePropertyValue ($instanceObject.aviLb.formFactor).ToUpper()
    $aviLbJsonObject | Add-Member -NotePropertyName 'adminPassword' -NotePropertyValue $instanceObject.aviLb.rootPassword
    $aviLbJsonObject | Add-Member -NotePropertyName 'clusterFqdn' -NotePropertyValue $instanceObject.aviLb.fqdn
    $aviLbJsonObject | Add-Member -NotePropertyName 'bundleId' -NotePropertyValue $bundleId
    $aviLbJsonObject | Add-Member -NotePropertyName 'nodes' -NotePropertyValue $nodesArray
    $aviLbJsonObject | Add-Member -NotePropertyName 'nsxIds' -NotePropertyValue @($nsxClusterId)
    $aviLbJsonObject | Add-Member -NotePropertyName 'vcfopsAdminPassword' -NotePropertyValue $instanceObject.aviLb.vcfopsAdminPassword

    $outputFileName = "aviLbDeploymentSpec-$(($instanceObject.aviLb.clusterName)).json"
    LogMessage -Type INFO -Message "Exporting AVI Load Balancer Deployment JSON to $outputFileName"
    ConvertTo-Json $aviLbJsonObject -depth 10 | Out-File $outputFileName
}
#EndRegion AVI Load Balancer