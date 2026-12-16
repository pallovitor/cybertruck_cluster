param(
    [string]$Notas = "Atualizacao do painel Cybertruck RC"
)

$ErrorActionPreference = "Continue"
$Repo = "pallovitor/cybertruck_cluster"

# 1. Le e incrementa automaticamente a versao (ex: 1.0.9+10 -> 1.0.10+11)
$pubspecPath = "pubspec.yaml"
$conteudo = Get-Content $pubspecPath -Raw

if ($conteudo -match "version:\s*(\d+)\.(\d+)\.(\d+)\+(\d+)") {
    $major = [int]$matches[1]
    $minor = [int]$matches[2]
    $patch = [int]$matches[3] + 1
    $code  = [int]$matches[4] + 1
    $novaVersaoNome = "$major.$minor.$patch"
    $novaLinha = "version: $novaVersaoNome+$code"

    $conteudo = $conteudo -replace "version:\s*\d+\.\d+\.\d+\+\d+", $novaLinha
    Set-Content -Path $pubspecPath -Value $conteudo -NoNewline
    Write-Host "Versao atualizada para $novaVersaoNome (build $code)" -ForegroundColor Cyan
} else {
    throw "Nao foi possivel ler a linha version no pubspec.yaml"
}

# 2. Compila o APK Release
Write-Host "Compilando APK Release..." -ForegroundColor Yellow
flutter build apk --release
if ($LASTEXITCODE -ne 0) { throw "Falha na compilacao do Flutter." }

$apkPath = "build\app\outputs\flutter-apk\app-release.apk"
if (-not (Test-Path $apkPath)) {
    throw "APK nao encontrado em $apkPath"
}

# 3. Procura o .bin compilado do ESP32-C3 (ignora bootloader, partitions e merged)
$binUploadPath = $null
if (Test-Path "firmware") {
    $binOrigem = Get-ChildItem -Path "firmware" -Filter "*.ino.bin" -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notmatch "bootloader|partitions|merged" } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($binOrigem) {
        $binUploadPath = "build\app\outputs\flutter-apk\firmware_esp32c3.bin"
        Copy-Item -Path $binOrigem.FullName -Destination $binUploadPath -Force
        Write-Host "Firmware ESP32-C3 encontrado: $($binOrigem.FullName)" -ForegroundColor Green
    } else {
        Write-Host "Aviso: nenhum .ino.bin encontrado em .\firmware (subindo apenas o APK)." -ForegroundColor DarkYellow
    }
}

# 4. Gera o version.json (ja inclui firmwareUrl para OTA futuro direto do GitHub)
$manifestObj = @{
    versionCode = $code
    versionName = $novaVersaoNome
    notes       = $Notas
    apkUrl      = "https://github.com/$Repo/releases/latest/download/app-release.apk"
    firmwareUrl = "https://github.com/$Repo/releases/latest/download/firmware_esp32c3.bin"
}
$manifestPath = "build\app\outputs\flutter-apk\version.json"
$manifestObj | ConvertTo-Json | Set-Content -Path $manifestPath -Encoding UTF8

# 5. Faz commit e push do codigo-fonte (Flutter + .ino) no Git
if (Test-Path ".git") {
    Write-Host "Enviando codigo-fonte (Flutter + ESP32 .ino) para o Git..." -ForegroundColor Yellow

    # Adiciona arquivos do app e o proprio script
    $pathsGit = @("pubspec.yaml", "publicar_atualizacao.ps1", "lib", "assets") | Where-Object { Test-Path $_ }
    if ($pathsGit.Count -gt 0) {
        git add $pathsGit
    }

    # Adiciona somente os arquivos .ino dentro de firmware\ (sem subir a pasta build)
    if (Test-Path "firmware") {
        $arquivosIno = Get-ChildItem -Path "firmware" -Filter "*.ino" -Recurse -ErrorAction SilentlyContinue
        foreach ($ino in $arquivosIno) {
            git add $ino.FullName
        }
    }

    $mudancas = git status --porcelain
    if ($mudancas) {
        git commit -m "v$novaVersaoNome - $Notas"
        git push
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Aviso: falha no git push (verifique conexao/branch), seguindo para a Release..." -ForegroundColor DarkYellow
        } else {
            Write-Host "Codigo sincronizado no GitHub!" -ForegroundColor Green
        }
    } else {
        Write-Host "Nenhuma alteracao pendente para commit no Git." -ForegroundColor DarkGray
    }
}

# 6. Monta a lista de anexos e publica/atualiza a Release "latest"
$arquivosRelease = @($apkPath, $manifestPath)
if ($binUploadPath -and (Test-Path $binUploadPath)) {
    $arquivosRelease += $binUploadPath
}

Write-Host "Publicando no GitHub Releases ($Repo)..." -ForegroundColor Green
gh release view latest --repo $Repo 2>$null | Out-Null

if ($LASTEXITCODE -ne 0) {
    Write-Host "Criando release 'latest' pela primeira vez..." -ForegroundColor Yellow
    gh release create latest $arquivosRelease --repo $Repo --title "Versao $novaVersaoNome" --notes $Notas
} else {
    Write-Host "Atualizando arquivos da release 'latest'..." -ForegroundColor Yellow
    gh release upload latest $arquivosRelease --repo $Repo --clobber
    gh release edit latest --repo $Repo --title "Versao $novaVersaoNome" --notes $Notas
}

if ($LASTEXITCODE -ne 0) {
    throw "Erro ao publicar arquivos no GitHub Releases."
}

Write-Host "Concluido! v$novaVersaoNome publicada no Git e no GitHub Releases." -ForegroundColor Cyan
