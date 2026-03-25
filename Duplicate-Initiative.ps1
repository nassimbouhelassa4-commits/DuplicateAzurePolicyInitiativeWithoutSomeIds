param(
    [Parameter(Mandatory = $true)]
    [string]$SourceInitiativeId,

    [Parameter(Mandatory = $true)]
    [string]$NewInitiativeName,

    [Parameter(Mandatory = $true)]
    [string]$CsvPath,

    [string]$NewDisplayName,
    [string]$NewDescription,

    # Optional target scope
    [string]$TargetManagementGroupName,
    [string]$TargetSubscriptionId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Get-PropertyValue {
    param(
        [Parameter(Mandatory = $true)] $Object,
        [Parameter(Mandatory = $true)] [string]$Name
    )

    if ($null -eq $Object) {
        return $null
    }

    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) {
        return $prop.Value
    }

    return $null
}

function Get-InitiativeParameterUsages {
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$PolicyDefinitions
    )

    $usedParams = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($policyDef in $PolicyDefinitions) {
        $refParams = $null

        if ($null -ne $policyDef.PSObject.Properties['parameters']) {
            $refParams = $policyDef.parameters
        }

        if ($null -eq $refParams) {
            continue
        }

        # Convert the parameters object to JSON text so we can detect:
        # [parameters('myParam')] or [parameters("myParam")]
        $json = $refParams | ConvertTo-Json -Depth 100 -Compress

        $matches = [regex]::Matches(
            $json,
            "\[parameters\((['""])(?<name>[^'""]+)\1\)\]",
            [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
        )

        foreach ($match in $matches) {
            $paramName = $match.Groups['name'].Value
            if (-not [string]::IsNullOrWhiteSpace($paramName)) {
                [void]$usedParams.Add($paramName)
            }
        }
    }

    return $usedParams
}

# Check CSV
if (-not (Test-Path -LiteralPath $CsvPath)) {
    throw "CSV file not found: $CsvPath"
}

$csvRows = Import-Csv -LiteralPath $CsvPath

if (-not $csvRows) {
    throw "The CSV file is empty: $CsvPath"
}

if (-not ($csvRows[0].PSObject.Properties.Name -contains 'ReferenceId')) {
    throw "The CSV must contain a column named 'ReferenceId'."
}

# Build list of reference IDs to remove
$referenceIdsToRemove = $csvRows |
    ForEach-Object { $_.ReferenceId } |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
    ForEach-Object { $_.Trim() } |
    Sort-Object -Unique

if (-not $referenceIdsToRemove) {
    throw "No usable values found in the 'ReferenceId' column."
}

Write-Host "Reference IDs to remove:" -ForegroundColor Cyan
$referenceIdsToRemove | ForEach-Object { Write-Host " - $_" }

# Get source initiative
$source = Get-AzPolicySetDefinition -Id $SourceInitiativeId

if (-not $source) {
    throw "Source initiative not found: $SourceInitiativeId"
}

# Read properties safely
$policyDefinitions = Get-PropertyValue -Object $source -Name "policyDefinition"
if (-not $policyDefinitions) {
    $policyDefinitions = Get-PropertyValue -Object $source -Name "PolicyDefinition"
}

$parameters = Get-PropertyValue -Object $source -Name "parameter"
if ($null -eq $parameters) {
    $parameters = Get-PropertyValue -Object $source -Name "Parameter"
}

$metadata = Get-PropertyValue -Object $source -Name "metadata"
if ($null -eq $metadata) {
    $metadata = Get-PropertyValue -Object $source -Name "Metadata"
}

$policyDefinitionGroups = Get-PropertyValue -Object $source -Name "policyDefinitionGroup"
if ($null -eq $policyDefinitionGroups) {
    $policyDefinitionGroups = Get-PropertyValue -Object $source -Name "PolicyDefinitionGroup"
}

$sourceDisplayName = Get-PropertyValue -Object $source -Name "displayName"
if ([string]::IsNullOrWhiteSpace($sourceDisplayName)) {
    $sourceDisplayName = Get-PropertyValue -Object $source -Name "DisplayName"
}

$sourceDescription = Get-PropertyValue -Object $source -Name "description"
if ([string]::IsNullOrWhiteSpace($sourceDescription)) {
    $sourceDescription = Get-PropertyValue -Object $source -Name "Description"
}

if (-not $policyDefinitions) {
    throw "No policy definitions found in the source initiative."
}

# Filter out policy references listed in the CSV
$filteredPolicyDefinitions = @(
    $policyDefinitions | Where-Object {
        $refId = $_.policyDefinitionReferenceId
        if ([string]::IsNullOrWhiteSpace($refId)) {
            return $true
        }

        return ($referenceIdsToRemove -notcontains $refId)
    }
)

$removedCount = @($policyDefinitions).Count - $filteredPolicyDefinitions.Count

Write-Host "Policies before filtering : $(@($policyDefinitions).Count)"
Write-Host "Policies after filtering  : $($filteredPolicyDefinitions.Count)"
Write-Host "Policies removed          : $removedCount"

if ($filteredPolicyDefinitions.Count -eq 0) {
    throw "All policy references would be removed. Aborting."
}

# Keep only initiative parameters still referenced by remaining policies
$filteredParameters = $null
$usedInitiativeParameters = Get-InitiativeParameterUsages -PolicyDefinitions $filteredPolicyDefinitions

if ($null -ne $parameters) {
    $filteredParameters = [ordered]@{}

    foreach ($paramProperty in $parameters.PSObject.Properties) {
        if ($usedInitiativeParameters.Contains($paramProperty.Name)) {
            $filteredParameters[$paramProperty.Name] = $paramProperty.Value
        }
    }

    $originalParamCount = @($parameters.PSObject.Properties).Count
    $filteredParamCount = @($filteredParameters.Keys).Count
    $removedParamCount = $originalParamCount - $filteredParamCount

    Write-Host "Initiative parameters before filtering : $originalParamCount"
    Write-Host "Initiative parameters after filtering  : $filteredParamCount"
    Write-Host "Initiative parameters removed          : $removedParamCount"
 
    if ($filteredParamCount -eq 0) {
        $filteredParameters = $null
    }
}

# Convert objects to JSON strings for New-AzPolicySetDefinition
$policyDefinitionsJson = $filteredPolicyDefinitions | ConvertTo-Json -Depth 100 -Compress
$parametersJson = if ($null -ne $filteredParameters) { $filteredParameters | ConvertTo-Json -Depth 100 -Compress } else { $null }
$metadataJson = if ($null -ne $metadata) { $metadata | ConvertTo-Json -Depth 100 -Compress } else { $null }
$groupsJson = if ($null -ne $policyDefinitionGroups) { $policyDefinitionGroups | ConvertTo-Json -Depth 100 -Compress } else { $null }

# Default naming if not provided
if ([string]::IsNullOrWhiteSpace($NewDisplayName)) {
    $NewDisplayName = "$sourceDisplayName - copy"
}

if ([string]::IsNullOrWhiteSpace($NewDescription)) {
    $NewDescription = $sourceDescription
}

# Build parameters for New-AzPolicySetDefinition
$newParams = @{
    Name             = $NewInitiativeName
    DisplayName      = $NewDisplayName
    Description      = $NewDescription
    PolicyDefinition = $policyDefinitionsJson
}

if ($parametersJson) {
    $newParams["Parameter"] = $parametersJson
}

if ($metadataJson) {
    $newParams["Metadata"] = $metadataJson
}

if ($groupsJson) {
    $newParams["PolicyDefinitionGroup"] = $groupsJson
}

# Target scope resolution
if (-not [string]::IsNullOrWhiteSpace($TargetManagementGroupName)) {
    $newParams["ManagementGroupName"] = $TargetManagementGroupName
}
elseif (-not [string]::IsNullOrWhiteSpace($TargetSubscriptionId)) {
    $newParams["SubscriptionId"] = $TargetSubscriptionId
}
else {
    # Try to infer from the source initiative ID
    if ($SourceInitiativeId -match "/providers/Microsoft.Management/managementGroups/([^/]+)/") {
        $newParams["ManagementGroupName"] = $Matches[1]
    }
    elseif ($SourceInitiativeId -match "/subscriptions/([^/]+)/") {
        $newParams["SubscriptionId"] = $Matches[1]
    }
    else {
        $ctx = Get-AzContext
        if (-not $ctx -or -not $ctx.Subscription -or -not $ctx.Subscription.Id) {
            throw "Unable to determine the target scope automatically. Please provide -TargetManagementGroupName or -TargetSubscriptionId."
        }

        $newParams["SubscriptionId"] = $ctx.Subscription.Id
    }
}

Write-Host ""
Write-Host "Creating new initiative '$NewInitiativeName'..." -ForegroundColor Yellow

$newInitiative = New-AzPolicySetDefinition @newParams

Write-Host ""
Write-Host "Done." -ForegroundColor Green
Write-Host "New initiative name : $NewInitiativeName"
Write-Host "Display name        : $NewDisplayName"
Write-Host "Removed references  : $removedCount"
Write-Host "New initiative ID   : $($newInitiative.Id)"
