// Test-only ownership around the *real* production updater script. Production
// must not wait for the restarted app; a disposable fixture must release it
// before deleting its executable and working directory.
String withOwnedWindowsProcesses(String body) =>
    r'''
$ownedChildren = [Collections.Generic.List[Diagnostics.Process]]::new()
function Start-Process {
  param($FilePath, $WorkingDirectory, $ErrorAction)
  $child = Microsoft.PowerShell.Management\Start-Process -FilePath $FilePath -WorkingDirectory $WorkingDirectory -ErrorAction $ErrorAction -PassThru
  # Retain the actual OS handle before the child can exit: later PID lookup can
  # target a reused PID. Never discover/kill processes by image name.
  $null = $child.Handle
  $ownedChildren.Add($child)
  return $child
}
$bodyFailed = $false
try {
''' +
    body +
    r'''
} catch {
  $bodyFailed = $true
  throw
} finally {
  $cleanupFailed = $false
  foreach ($child in $ownedChildren) {
    try {
      if (!$child.HasExited) {
        try { $child.Kill() }
        catch { if (!$child.HasExited) { throw } }
      }
      if (!$child.WaitForExit(10000)) { throw 'Owned fixture child did not exit.' }
    } catch {
      $cleanupFailed = $true
      Write-Warning 'Owned fixture child cleanup failed.'
    } finally {
      $child.Dispose()
    }
  }
  if ($cleanupFailed) {
    if ($bodyFailed) {
      # Preserve the original terminating error, while also reporting cleanup.
      Write-Error 'Owned fixture cleanup failed after body failure.' -ErrorAction Continue
    } else {
      throw 'Owned fixture cleanup failed.'
    }
  }
}
''';
