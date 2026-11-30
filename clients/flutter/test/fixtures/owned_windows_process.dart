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
try {
''' +
    body +
    r'''
} finally {
  foreach ($child in $ownedChildren) {
    # Baseline: drop the handle without terminating/waiting for the child, as
    # the original fixture did after the production helper returned.
    $child.Dispose()
  }
}
''';
