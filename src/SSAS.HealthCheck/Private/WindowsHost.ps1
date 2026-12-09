function Get-SsasHealthNumaQueryScriptBlock {
    [CmdletBinding()]
    param()

    $scriptText = @'
    param([switch] $CompileOnly)
$typeName = 'SsasHealthNumaApiReader'
$type = [System.AppDomain]::CurrentDomain.GetAssemblies() |
    ForEach-Object { $_.GetType($typeName, $false) } |
    Where-Object { $null -ne $_ } |
    Select-Object -First 1
if (-not $type) {
    $typeDefinition = @"
using System;
using System.ComponentModel;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class SsasHealthNumaApiReader
{
    [StructLayout(LayoutKind.Sequential)]
    private struct GroupAffinity
    {
        public UIntPtr Mask;
        public ushort Group;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 3)]
        public ushort[] Reserved;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetNumaHighestNodeNumber(out uint highestNodeNumber);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetNumaNodeProcessorMaskEx(ushort nodeNumber, out GroupAffinity processorMask);

    public static object[][] GetNodes()
    {
        uint highestNodeNumber;
        try
        {
            if (!GetNumaHighestNodeNumber(out highestNodeNumber))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if (highestNodeNumber > ushort.MaxValue)
                throw new NotSupportedException("NUMA node identifier exceeds the supported range.");
        }
        catch (EntryPointNotFoundException)
        {
            return new object[0][];
        }

        var nodes = new List<object[]>();
        for (uint nodeNumber = 0; nodeNumber <= highestNodeNumber; nodeNumber++)
        {
            GroupAffinity affinity = new GroupAffinity { Reserved = new ushort[3] };
            bool found;
            try
            {
                found = GetNumaNodeProcessorMaskEx((ushort)nodeNumber, out affinity);
            }
            catch (EntryPointNotFoundException)
            {
                return new object[0][];
            }
            if (!found)
            {
                int error = Marshal.GetLastWin32Error();
                if (error == 87 || error == 1168)
                    continue;
                throw new Win32Exception(error);
            }

            ulong mask = affinity.Mask.ToUInt64();
            int logicalProcessorCount = 0;
            while (mask != 0)
            {
                logicalProcessorCount += (int)(mask & 1UL);
                mask >>= 1;
            }
            if (logicalProcessorCount > 0)
                nodes.Add(new object[] { (int)nodeNumber, (int)affinity.Group, logicalProcessorCount });
        }
        return nodes.ToArray();
    }
}
"@
    $type = Add-Type -TypeDefinition $typeDefinition -Language CSharp -PassThru -ErrorAction Stop |
        Where-Object FullName -eq $typeName |
        Select-Object -First 1
}
if ($CompileOnly) {
    return $type.FullName
}
$rawNodes = $type.GetMethod('GetNodes').Invoke($null, @())
@($rawNodes | ForEach-Object {
    [pscustomobject]@{
        NodeId = [int]$_[0]
        ProcessorGroup = [int]$_[1]
        LogicalProcessorCount = [int]$_[2]
    }
})
'@
    [scriptblock]::Create($scriptText)
}

function Invoke-SsasHealthNumaTopologyQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ComputerName,
        [Parameter(Mandatory)]
        [bool] $IsLocal,
        [System.Management.Automation.PSCredential] $Credential
    )

    $scriptBlock = Get-SsasHealthNumaQueryScriptBlock
    if ($IsLocal) {
        return @(& $scriptBlock)
    }

    $parameters = @{
        ComputerName = $ComputerName
        ScriptBlock = $scriptBlock
        ErrorAction = 'Stop'
    }
    if ($Credential) {
        $parameters.Credential = $Credential
    }
    @(Invoke-Command @parameters)
}

function Get-SsasHealthWindowsTimeSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ComputerName,
        [Parameter(Mandatory)]
        [bool] $IsLocal
    )

    $w32tm = Get-Command -Name 'w32tm.exe' -CommandType Application -ErrorAction Stop
    $arguments = @('/query')
    if (-not $IsLocal) {
        $arguments += "/computer:$ComputerName"
    }
    $arguments += '/source'
    $output = @(& $w32tm.Source @arguments 2>$null)
    if ($LASTEXITCODE -ne 0) {
        throw [System.InvalidOperationException]::new('Windows Time source query returned a non-zero exit code.')
    }
    ($output -join "`n").Trim()
}

function ConvertTo-SsasHealthTimeSourceCategory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Source
    )

    $normalized = $Source.Trim()
    if ([string]::IsNullOrWhiteSpace($normalized)) {
        return 'Unknown'
    }
    if ($normalized -match '^(?i:Local CMOS Clock|Free-running System Clock)$') {
        return 'LocalClock'
    }
    if ($normalized -match '(?i)VM IC Time Synchronization Provider') {
        return 'VirtualMachineProvider'
    }
    'OtherOrUnclassified'
}

function ConvertTo-SsasHealthPowerPlanCategory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $PlanName
    )

    switch -Regex ($PlanName.Trim()) {
        '^(?i:Balanced)(?:\s*\(recommended\))?$' { return 'Balanced' }
        '^(?i:High performance)$' { return 'HighPerformance' }
        '^(?i:Power saver)$' { return 'PowerSaver' }
        '^(?i:Ultimate performance)$' { return 'UltimatePerformance' }
        default { return 'CustomOrUnknown' }
    }
}

function Test-SsasHealthCimClassUnavailable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Exception
    )

    $statusCode = $Exception.PSObject.Properties['StatusCode']
    if (-not $statusCode) {
        return $false
    }
    [string]$statusCode.Value -eq 'InvalidClass'
}
