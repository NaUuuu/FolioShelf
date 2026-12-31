$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$iconPath = Join-Path (Split-Path -Parent $scriptDir) "Assets\IMG_7666.ico"

Push-Location $scriptDir
try {
    python -m PyInstaller `
        --noconfirm `
        --clean `
        --onefile `
        --windowed `
        --name "FolioShelfSync" `
        --icon "$iconPath" `
        --add-data "$iconPath;." `
        --hidden-import "pystray._win32" `
        --hidden-import "PIL._tkinter_finder" `
        "app_gui.py"

    Copy-Item -Force (Join-Path $scriptDir "dist\FolioShelfSync.exe") (Join-Path $scriptDir "FolioShelfSync.exe")
    Write-Host "Built successfully: $(Join-Path $scriptDir 'FolioShelfSync.exe')"
} finally {
    Pop-Location
}
