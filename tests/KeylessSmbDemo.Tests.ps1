# Windows, Pester 5+. No Azure accounts, keys or network connections are used.
Describe 'Task-local SMB drive mapping' {
    BeforeAll {
        $helper = Join-Path $PSScriptRoot '..\scripts\Connect-BatchSmbShare.ps1'
        $client = Join-Path $TestDrive 'fake-client.ps1'
        Set-Content -LiteralPath $client -Value '$global:LASTEXITCODE = 0'
        function net.exe {
            if (($args -join ' ') -ne 'use S: \\filesdemo.file.core.windows.net\hpcshare /persistent:no') {
                throw "Unexpected net.exe arguments: $args"
            }
            $global:LASTEXITCODE = $mapExitCode
        }
    }

    BeforeEach {
        $mapExitCode = 0
        Mock Join-Path { $client } -ParameterFilter { $ChildPath -eq 'AzFilesSmbMIClient.exe' }
        Mock Get-SmbMapping { [pscustomobject]@{ LocalPath = 'T:' } }
        Mock Remove-SmbMapping { throw 'Unexpected removal of an SMB mapping' }
        $params = @{ StorageAccountName = 'filesdemo'; ClientDir = $TestDrive; DriveLetter = 's'; SkipUncProbe = $true }
    }

    It 'maps an unused letter without disconnecting any drive' {
        (& $helper @params).DriveRoot | Should -Be 'S:\'
        Should -Invoke Remove-SmbMapping -Times 0 -Exactly
    }

    It 'replaces a mapping only for the requested letter' {
        Mock Get-SmbMapping { @([pscustomobject]@{ LocalPath = 'S:' }, [pscustomobject]@{ LocalPath = 'T:' }) }
        Mock Remove-SmbMapping {} -ParameterFilter { $LocalPath -eq 'S:' -and $Force -and $UpdateProfile }
        (& $helper @params).DriveRoot | Should -Be 'S:\'
        Should -Invoke Remove-SmbMapping -Times 1 -Exactly -ParameterFilter { $LocalPath -eq 'S:' }
    }

    It 'does not return a drive root when the mapping fails' {
        $mapExitCode = 2
        { & $helper @params } | Should -Throw "*Failed to map 'S:'*"
    }
}

Describe 'Windows Batch demo contract' {
    BeforeAll {
        $scripts = Join-Path $PSScriptRoot '..\scripts'
        $demo = Join-Path $scripts 'Invoke-KeylessSmbDemo.ps1'
        function az {
            $global:LASTEXITCODE = 0
            switch ("$($args[0]) $($args[1]) $($args[2])") {
                'storage directory create' { return }
                'storage file upload' { return }
                'batch account login' { return }
                'batch job create' { return }
                'batch task create' { return }
                'batch node list' { return $nodeList }
                'batch pool show' { return '4' }
                'batch task show' { return '{"state":"completed","exitCode":0,"failure":null}' }
                'storage file download' {
                    $dest = $args[[array]::IndexOf($args, '--dest') + 1]
                    $id = [IO.Path]::GetFileNameWithoutExtension($dest).Substring('output-'.Length)
                    $second = $id -eq 'nonadmin-2'
                    @{
                        jobId = 'example-job'; taskId = $id
                        nodeId = if ($second -and $bad -eq 'node') { 'node2' } else { 'node1' }
                        isElevated = ($id -eq 'admin')
                        userSid = if ($second -and $bad -eq 'user') { 'S-1-5-22' } else { 'S-1-5-21' }
                        logonLuid = if ($second -and $bad -ne 'session') { '0x0000000000000002' } else { '0x0000000000000001' }
                        computedSum = if ($bad -eq 'sum') { 0 } else { 1010 }
                    } | ConvertTo-Json | Set-Content -LiteralPath $dest
                    return
                }
                default { throw "Unexpected CLI operation: $($args[0..2])" }
            }
        }
    }

    BeforeEach {
        Mock Start-Sleep {}
        $bad = ''
        $nodeList = '[{"id":"node1","state":"idle","schedulingState":"enabled","usedSlots":0}]'
        $params = @{
            ResourceGroupName = 'rg-demo'; BatchAccountName = 'batchdemo'; FileStorageAccountName = 'filesdemo'
            UamiClientId = [guid]::Empty.ToString(); JobId = 'example-job'; LocalOutputDirectory = $TestDrive
        }
    }

    It 'submits NonAdmin tasks and runs the generated Windows command with intact arguments' {
        $results = @(& $demo @params)
        $results.Count | Should -Be 2
        $spec = Get-Content -Raw "$TestDrive\nonadmin-1.spec.json" | ConvertFrom-Json
        $spec.userIdentity.autoUser.elevationLevel | Should -Be 'nonadmin'

        $startup = Join-Path $TestDrive 'startup with spaces'
        $payload = Join-Path $startup 'wd\azfilessmbmi'
        $run = Join-Path $TestDrive 'share\demo\example-job'
        New-Item -ItemType Directory -Path $payload,$run -Force | Out-Null
        Copy-Item "$scripts\Invoke-KeylessSmbTask.ps1","$scripts\Test-BatchLogonSessionProbe.ps1" $payload
        Copy-Item "$TestDrive\input.json" $run
        @'
param($StorageAccountName,$ShareName,$ClientId,$ClientDir)
if ($StorageAccountName -ne 'filesdemo' -or $ShareName -ne 'hpcshare' -or $ClientId -ne [guid]::Empty.ToString()) {
    throw 'Task arguments were corrupted.'
}
[pscustomobject]@{ UncPath = $env:TEST_SHARE; ElapsedMilliseconds = 1; ReportedLifetimeSeconds = 123 }
'@ | Set-Content "$payload\Connect-BatchSmbShare.ps1"
        $start = [Diagnostics.ProcessStartInfo]::new()
        $start.UseShellExecute = $false
        $start.FileName, $start.Arguments = $spec.commandLine -split ' ',2
        $start.EnvironmentVariables['AZ_BATCH_NODE_STARTUP_DIR'] = $startup
        $start.EnvironmentVariables['AZ_BATCH_NODE_ID'] = 'node1'
        $start.EnvironmentVariables['AZ_BATCH_TASK_ID'] = $spec.id
        $start.EnvironmentVariables['AZ_BATCH_JOB_ID'] = $params.JobId
        $start.EnvironmentVariables['TEST_SHARE'] = Join-Path $TestDrive 'share'
        foreach ($setting in $spec.environmentSettings) { $start.EnvironmentVariables[$setting.name] = $setting.value }
        $process = [Diagnostics.Process]::Start($start)
        try { $process.WaitForExit(); $process.ExitCode | Should -Be 0 } finally { $process.Dispose() }
        $out = Get-Content -Raw "$run\output-nonadmin-1.json" | ConvertFrom-Json
        $out.computedSum | Should -Be 1010
        $out.logonLuid | Should -Match '^0x[0-9a-f]{16}$'
        $out.reportedLifetimeSeconds | Should -Be 123
    }

    It 'keeps the elevated comparison separate from the NonAdmin pair' {
        $results = @(& $demo @params -IncludeAdminComparison)
        $results.Count | Should -Be 3
        $spec = Get-Content -Raw "$TestDrive\admin.spec.json" | ConvertFrom-Json
        $spec.userIdentity.autoUser.elevationLevel | Should -Be 'admin'
    }

    It 'accepts a single running node with just one slot left for sequential tasks' {
        $nodeList = '[{"id":"node1","state":"running","schedulingState":"enabled","usedSlots":3}]'
        @(& $demo @params).Count | Should -Be 2
    }

    It 'rejects a running node with <reason>' -ForEach @(
        @{ reason = 'all slots occupied'; scheduling = 'enabled'; used = 4; message = '*no free task slot*' }
        @{ reason = 'unknown slot usage'; scheduling = 'enabled'; used = $null; message = '*Cannot determine available task slots*' }
        @{ reason = 'scheduling disabled'; scheduling = 'disabled'; used = 1; message = '*scheduling-enabled*' }
    ) {
        $nodeList = ConvertTo-Json -InputObject @(@{ id = 'node1'; state = 'running'; schedulingState = $scheduling; usedSlots = $used })
        { & $demo @params } | Should -Throw $message
    }

    It 'rejects invalid same-user round-trip evidence: <fault>' -ForEach @(
        @{ fault = 'sum'; message = '*round-trip result*' }
        @{ fault = 'node'; message = '*round-trip result*' }
        @{ fault = 'user'; message = '*same user SID*' }
        @{ fault = 'session'; message = '*distinct Windows logon sessions*' }
    ) {
        $bad = $fault
        { & $demo @params } | Should -Throw $message
    }

    Describe 'Bootstrap manifest staging' {
        It 'copies the same flat package file to flat and multi-level manifest destinations' {
            $stage = 'Stage-AzFilesSmbMIClient.ps1'
            Copy-Item (Join-Path $PSScriptRoot "..\scripts\$stage") $TestDrive
            $entries = @('AzFilesSmbMI.dll','runtimes/win-x64/native/AzFilesSmbMI.dll')
            $entries | ConvertTo-Json | Set-Content "$TestDrive\bootstrap-files.json"
            $output = Join-Path $TestDrive 'stage'
            $bin = New-Item -ItemType Directory -Path "$output\psgallery\AzFilesSmbMIClient\1.3.0\bin" -Force
            Set-Content "$bin\AzFilesSmbMI.dll" 'test payload'
            Mock Save-Module {}

            $result = & "$TestDrive\$stage" -StageOnly -OutputDirectory $output
            foreach ($entry in $entries) {
                Get-Content -LiteralPath (Join-Path $result.PayloadPath $entry) | Should -Be 'test payload'
            }
        }
    }
}
