import 'dart:io';

import 'package:path/path.dart' as p;

Future<bool> canSelfUpdateInstallDir(
  Directory installDir, {
  String exeName = 'kazumi.exe',
}) async {
  if (!installDir.existsSync()) {
    return false;
  }
  final exeFile = File(p.join(installDir.path, exeName));
  final dataDir = Directory(p.join(installDir.path, 'data'));
  if (!exeFile.existsSync() || !dataDir.existsSync()) {
    return false;
  }
  final parentDir = installDir.parent;
  if (!parentDir.existsSync()) {
    return false;
  }
  return await _isDirectoryWritable(installDir) &&
      await _isDirectoryWritable(parentDir);
}

Future<bool> _isDirectoryWritable(Directory directory) async {
  final probe = File(
    p.join(
      directory.path,
      '.kazumi_write_probe_${pid}_${DateTime.now().microsecondsSinceEpoch}',
    ),
  );
  try {
    await probe.writeAsString('ok', flush: true);
    if (await probe.exists()) {
      await probe.delete();
    }
    return true;
  } on FileSystemException {
    try {
      if (await probe.exists()) {
        await probe.delete();
      }
    } on FileSystemException {
      // Ignore probe cleanup failure on read-only directories.
    }
    return false;
  }
}

List<String> buildWindowsSelfUpdateArgs({
  required String scriptPath,
  required String zipPath,
  required String targetDir,
  required String exeName,
  required int parentPid,
}) {
  return [
    '-NoProfile',
    '-NonInteractive',
    '-ExecutionPolicy',
    'Bypass',
    '-WindowStyle',
    'Hidden',
    '-File',
    scriptPath,
    '-ZipPath',
    zipPath,
    '-TargetDir',
    targetDir,
    '-ExeName',
    exeName,
    '-ParentPid',
    '$parentPid',
  ];
}

/// Pure ASCII PowerShell self-updater script so Windows PowerShell 5.1 never
/// trips on UTF-8 BOM/codepage issues; paths with Unicode are passed as args.
String buildWindowsSelfUpdateScript() => r'''
param(
  [Parameter(Mandatory=$true)][string]$ZipPath,
  [Parameter(Mandatory=$true)][string]$TargetDir,
  [Parameter(Mandatory=$true)][string]$ExeName,
  [Parameter(Mandatory=$true)][int]$ParentPid
)
$ErrorActionPreference = 'Stop'
$TargetDir = $TargetDir.TrimEnd('\', '/')
$logPath = Join-Path $env:TEMP 'kazumi_self_update_error.log'
$parentDir = Split-Path -Parent $TargetDir
$stageDir = Join-Path $parentDir (".kazumi_update_stage_" + $ParentPid)
$backupDir = Join-Path $parentDir (".kazumi_update_backup_" + $ParentPid)
$swappedToBackup = $false
try {
  for ($i = 0; $i -lt 60; $i++) {
    if (-not (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 500
  }
  Start-Sleep -Milliseconds 800

  if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force }
  if (Test-Path -LiteralPath $backupDir) { Remove-Item -LiteralPath $backupDir -Recurse -Force }
  New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

  Add-Type -AssemblyName System.IO.Compression.FileSystem
  [System.IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $stageDir)

  $payloadDir = $stageDir
  if (-not (Test-Path -LiteralPath (Join-Path $payloadDir $ExeName))) {
    $foundExe = Get-ChildItem -LiteralPath $stageDir -Filter $ExeName -Recurse -File | Select-Object -First 1
    if ($null -ne $foundExe) {
      $payloadDir = $foundExe.Directory.FullName
    }
  }

  foreach ($rel in @($ExeName, 'data\app.so', 'flutter_windows.dll')) {
    $checkPath = Join-Path $payloadDir $rel
    if (-not (Test-Path -LiteralPath $checkPath) -or (Get-Item -LiteralPath $checkPath).Length -le 0) {
      throw "Invalid update package: missing or empty $rel"
    }
  }

  $movedOld = $false
  for ($attempt = 0; $attempt -lt 15; $attempt++) {
    try {
      [System.IO.Directory]::Move($TargetDir, $backupDir)
      $movedOld = $true
      $swappedToBackup = $true
      break
    } catch {
      Start-Sleep -Seconds 1
    }
  }
  if (-not $movedOld) {
    throw "Timed out waiting to lock target directory: $TargetDir"
  }

  [System.IO.Directory]::Move($payloadDir, $TargetDir)
  $swappedToBackup = $false

  $newExe = Join-Path $TargetDir $ExeName
  if (-not (Test-Path -LiteralPath $newExe)) {
    throw "Replaced directory missing executable: $newExe"
  }
  Start-Process -FilePath $newExe -WorkingDirectory $TargetDir

  Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $ZipPath -Force -ErrorAction SilentlyContinue
} catch {
  try {
    Set-Content -LiteralPath $logPath -Value ("[" + (Get-Date -Format 's') + "] " + $_.Exception.ToString()) -Encoding UTF8
  } catch {}
  if ($swappedToBackup -and (Test-Path -LiteralPath $backupDir) -and (-not (Test-Path -LiteralPath $TargetDir))) {
    try { [System.IO.Directory]::Move($backupDir, $TargetDir) } catch {}
  }
  if (Test-Path -LiteralPath $stageDir) {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
  }
  $fallbackExe = Join-Path $TargetDir $ExeName
  if (Test-Path -LiteralPath $fallbackExe) {
    Start-Process -FilePath $fallbackExe -WorkingDirectory $TargetDir -ErrorAction SilentlyContinue
  }
} finally {
  if ($PSCommandPath -and (Test-Path -LiteralPath $PSCommandPath)) {
    Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
  }
}
''';

Future<bool> launchWindowsPortableSelfUpdate(
  String zipPath, {
  String? executablePath,
  int? currentPid,
  Directory? tempDirectory,
}) async {
  if (!Platform.isWindows) {
    return false;
  }
  final zipFile = File(zipPath);
  if (!zipFile.existsSync()) {
    return false;
  }
  final resolvedExe = executablePath ?? Platform.resolvedExecutable;
  final exeName = p.basename(resolvedExe);
  final installDir = File(resolvedExe).parent;
  if (!await canSelfUpdateInstallDir(installDir, exeName: exeName)) {
    return false;
  }
  final parentPid = currentPid ?? pid;
  final tempDir = tempDirectory ?? Directory.systemTemp;
  if (!tempDir.existsSync()) {
    await tempDir.create(recursive: true);
  }
  final scriptFile = File(
    p.join(tempDir.path, 'kazumi_self_update_$parentPid.ps1'),
  );
  await scriptFile.writeAsString(buildWindowsSelfUpdateScript(), flush: true);

  final args = buildWindowsSelfUpdateArgs(
    scriptPath: scriptFile.path,
    zipPath: zipFile.path,
    targetDir: installDir.path,
    exeName: exeName,
    parentPid: parentPid,
  );

  try {
    await Process.start(
      'powershell.exe',
      args,
      mode: ProcessStartMode.detached,
    );
    return true;
  } catch (_) {
    try {
      if (await scriptFile.exists()) {
        await scriptFile.delete();
      }
    } catch (_) {
      // Ignore cleanup error after process launch failure.
    }
    return false;
  }
}
