# Build QUANT on Windows x64

For the Linux build see [linux.md](linux.md), for macOS see [macos.md](macos.md).

Install stable Rust with the MSVC toolchain, Visual Studio Build Tools with **Desktop development with C++**, and the Windows SDK. Use PowerShell from the project root. The GitHub repository contains the app, UI, native code, tests, and packaging scripts.

## Compile from source

```powershell
git clone https://github.com/noqter/QUANT.git
Set-Location QUANT
cargo check --locked --all-targets
.\sestavit.ps1
```

The build produces `QUANT.exe`. Compilation works without the optional runtime files. Some tools, tests, and the installer need the files listed in [tools.sha256](../tools.sha256).

## Restore runtime files

Install the [official Windows release for 1.24.1](https://github.com/noqter/QUANT/releases/tag/v1.24.1) for the current user. Exit QUANT from the tray before starting your local build. The following command reads the installed tools from `%LOCALAPPDATA%\Programs\QUANT\tools` and copies them into the checkout after verifying their SHA-256 hashes.

```powershell
.\restore-tools.ps1 -Installed
```

If you already have the matching portable package, you can instead run `.\restore-tools.ps1 -Archive .\QUANT-1.24.1-Windows-x64.zip`. GitHub's automatic source ZIP contains source files only. A hash mismatch stops the restore without overwriting an existing tool.

## Verify the build

```powershell
.\sestavit.ps1 -Test
.\tools\node.exe --test ui\mcp.test.cjs ui\phone.test.cjs
$check = Start-Process .\QUANT.exe -ArgumentList '--check-package' -Wait -PassThru -WindowStyle Hidden
if ($check.ExitCode -ne 0) { throw 'QUANT package check failed' }
```

The package check validates the bundled tools without starting capture or changing preferences. The regular tests skip cases that require special hardware or live services.

## Create packages

For the portable ZIP, install the x64 MSVC redistributable files in Visual Studio Build Tools. For the MSI and bootstrapper, also install WiX Toolset 4.0.6 and its matching Bal extension.

```powershell
wix extension add WixToolset.Bal.wixext/4.0.6
.\portable.ps1
.\installer\build.ps1 -Archive .\dist\QUANT-1.24.1-Windows-x64.zip
```

Follow the [security checklist](../SECURITY.md) before sharing changes. Use `sestavit.ps1` for release builds so Rust remaps local paths. If the packaging check detects a profile path in QUANT.exe, review the build flags and rebuild.

Use a fresh output directory for each build. The MSI installs per user. Keep both installer files together for offline use. The web installer and updater point to the official QUANT releases. If you distribute a fork, give it its own installer identifiers, release URLs and update verification key. Local builds and tests require no signing credentials.
