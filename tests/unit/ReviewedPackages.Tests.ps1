BeforeDiscovery { $skipWindowsHooks = $env:OS -ne 'Windows_NT' }

BeforeAll {
    function Read-BucketManifest([string]$Name) {
        Get-Content -LiteralPath (Join-Path $PSScriptRoot "../../bucket/$Name.json") -Raw | ConvertFrom-Json
    }
}

Describe 'commeon transport' {
    It 'uses the official HTTPS page for version discovery and HTTPS for both download paths' {
        $manifest = Read-BucketManifest 'commeon'
        $manifest.homepage | Should -Be 'https://air.fem.jp/commeon/'
        $manifest.checkver | Should -BeOfType [string]
        $manifest.url | Should -Be 'https://air.fem.jp/commeon/commeon.zip'
        $manifest.autoupdate.url | Should -Be $manifest.url
    }
}

Describe 'Architecture selection for <Name>' -ForEach @(
    @{ Name = 'Niconicome'; Expected = '64bit' }
    @{ Name = 'psc-package'; Expected = '64bit' }
    @{ Name = 'wasm-pack'; Expected = '64bit,arm64' }
) {
    It 'selects the supported downloads using the pinned Scoop resolver' {
        . (Join-Path $env:SCOOP_HOME 'lib/manifest.ps1')
        . (Join-Path $env:SCOOP_HOME 'lib/json.ps1')
        $manifest = Read-BucketManifest $Name
        # These are explicit package variants. Scoop handles x64 emulation separately.
        $actual = foreach ($arch in '32bit', '64bit', 'arm64') {
            if ($arch -eq 'arm64' -and !$manifest.architecture.arm64) { continue }
            Get-SupportedArchitecture $manifest $arch
        }
        $actual -join ',' | Should -Be $Expected
    }
}

Describe 'Verified release assets' {

    It 'detects a GanttProject ZIP even where the release tag differs from the asset version' {
        . (Join-Path $env:SCOOP_HOME 'lib/json.ps1')
        $manifest = Read-BucketManifest 'ganttproject'
        $manifest.checkver.github | Should -Be 'https://api.github.com/repos/bardsoftware/ganttproject/releases/latest'
        $zip = 'https://github.com/bardsoftware/ganttproject/releases/download/ganttproject-3.2.3200/ganttproject-3.2.3230.zip'
        $release = '{"assets":[{"browser_download_url":"' + $zip + '"}]}'
        $match = [regex]::Match((json_path $release $manifest.checkver.jsonpath), $manifest.checkver.regex)
        $match.Groups['version'].Value | Should -Be '3.2.3230'
        $manifest.autoupdate.url.Replace('$matchTag', $match.Groups['tag'].Value).Replace('$version', $match.Groups['version'].Value) | Should -Be $zip
        $manifest.url | Should -BeOfType [string]
        $manifest.extract_dir | Should -BeNullOrEmpty
        $manifest.shortcuts[0][0] | Should -Be 'ganttproject.bat'
    }

    It 'uses Scoop SHA-256 discovery and downloads for psc-package' {
        $manifest = Read-BucketManifest 'psc-package'
        $manifest.architecture.'64bit'.hash | Should -Match '^[0-9a-f]{64}$'
        $manifest.autoupdate.hash | Should -BeNullOrEmpty
        $manifest.autoupdate.architecture.'64bit'.url.Replace('$version', $manifest.version) | Should -Be $manifest.architecture.'64bit'.url
    }

    It 'installs the wasm-pack CLI from the matching archives' {
        $manifest = Read-BucketManifest 'wasm-pack'
        $manifest.bin | Should -Be 'wasm-pack.exe'
        foreach ($arch in '64bit', 'arm64') {
            $release = $manifest.architecture.$arch
            $update = $manifest.autoupdate.architecture.$arch
            $release.url | Should -BeLike "*/$($release.extract_dir).tar.gz"
            $update.url.Replace('$version', $manifest.version) | Should -Be $release.url
            $update.extract_dir.Replace('$version', $manifest.version) | Should -Be $release.extract_dir
        }
    }

}

Describe 'Niconicome persistence' {
    BeforeAll {
        $manifest = Read-BucketManifest 'Niconicome'
        $preInstall = [scriptblock]::Create($manifest.pre_install -join "`n")
        $preUninstall = [scriptblock]::Create($manifest.pre_uninstall -join "`n")
    }

    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $dir = Join-Path $root 'app [test space]'
        $persist_dir = Join-Path $root 'persist [test space]'
        $null = [IO.Directory]::CreateDirectory($dir)
        $null = [IO.Directory]::CreateDirectory($persist_dir)
        $db = Join-Path $dir 'niconicome.db'
        $savedDb = Join-Path $persist_dir 'niconicome.db'
        Mock Start-Process { throw 'Unexpected GUI launch' }
        Mock Stop-Process { throw 'Unexpected process stop' }
    }

    It 'creates only an empty database file for Scoop to hard-link on first install' {
        & $preInstall
        (Get-Item -LiteralPath $db).Length | Should -Be 0
        Test-Path -LiteralPath $db -PathType Leaf | Should -BeTrue
        $manifest.persist | Should -Contain 'niconicome.db'
        Should -Invoke Start-Process -Times 0 -Exactly
        Should -Invoke Stop-Process -Times 0 -Exactly
    }

    It 'preserves an existing persisted database and rejects a directory in its place' {
        [IO.File]::WriteAllText($savedDb, 'database contents')
        & $preInstall
        Test-Path -LiteralPath $db | Should -BeFalse
        [IO.File]::ReadAllText($savedDb) | Should -Be 'database contents'
        Remove-Item -LiteralPath $savedDb
        $null = [IO.Directory]::CreateDirectory($savedDb)
        { & $preInstall } | Should -Throw '*is a directory*'
        Test-Path -LiteralPath $savedDb -PathType Container | Should -BeTrue
    }

    It 'stops cleanup when a restored database diverges or a journal remains' {
        [IO.File]::WriteAllText($db, 'initial database')
        [IO.File]::WriteAllText($savedDb, 'initial database')
        { & $preUninstall } | Should -Not -Throw
        $journal = Join-Path $dir 'niconicome-log.db'
        [IO.File]::WriteAllText($journal, 'pending data')
        { & $preUninstall } | Should -Throw '*pending database journal*'
        Remove-Item -LiteralPath $journal
        [IO.File]::WriteAllText($db, 'restored database')
        { & $preUninstall } | Should -Throw '*differs from Scoop persist*'
        [IO.File]::ReadAllText($db) | Should -Be 'restored database'
        [IO.File]::ReadAllText($savedDb) | Should -Be 'initial database'
    }

    It 'keeps prerelease migration opt-in' {
        $manifest.checkver | Should -BeNullOrEmpty
        $manifest.autoupdate | Should -BeNullOrEmpty
    }

    It 'persists downloads, backups and styles and documents migration from every version' {
        $manifest.persist | Should -Contain 'downloaded'
        $manifest.persist | Should -Contain 'backups'
        $manifest.persist | Should -Contain 'chrome'
        $manifest.notes -join ' ' | Should -Match 'outside Scoop'
        $manifest.notes -join ' ' | Should -Match 'existing installed manifest'
        $readme = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../README.md') -Raw
        $readme | Should -Match '_0\.11\.0\.old'
        $readme | Should -Match 'separate folder for each source'
    }

    It 'keeps downloads, backups and styles after Scoop unlinks and removes the app directory' -Skip:$skipWindowsHooks {
        . (Join-Path $env:SCOOP_HOME 'lib/core.ps1')
        . (Join-Path $env:SCOOP_HOME 'lib/install.ps1')
        $dir = Join-Path $root 'app'
        $persist_dir = Join-Path $root 'persist'
        $null = [IO.Directory]::CreateDirectory($dir)
        & $preInstall

        $folders = 'downloaded', 'backups', 'chrome'
        foreach ($name in $folders) {
            $source = Join-Path $dir $name
            $null = [IO.Directory]::CreateDirectory($source)
            [IO.File]::WriteAllText((Join-Path $source 'fixture.txt'), $name)
        }
        persist_data $manifest $dir $persist_dir
        foreach ($name in $folders) {
            (Get-Item -LiteralPath (Join-Path $dir $name)).LinkType | Should -Be 'Junction'
        }

        unlink_persist_data $manifest $dir
        foreach ($name in $folders) {
            Test-Path -LiteralPath (Join-Path $dir $name) | Should -BeFalse
        }
        Remove-Item -LiteralPath $dir -Recurse
        foreach ($name in $folders) {
            Get-Content -LiteralPath (Join-Path $persist_dir "$name/fixture.txt") | Should -Be $name
        }
    }
}
