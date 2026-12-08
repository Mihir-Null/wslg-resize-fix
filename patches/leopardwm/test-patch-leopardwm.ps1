param([string]$SourceRepo)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

# Load only pure helpers; never execute the build/install/UAC paths.
$scriptPath = Join-Path $PSScriptRoot 'patch-leopardwm.ps1'
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$parseErrors)
if ($parseErrors) { throw ($parseErrors | Out-String) }
foreach ($name in 'Get-PatchInfo', 'Assert-ClassSkipsGuarded') {
  $definition = $ast.Find({ param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
  }, $true)
  if (-not $definition) { throw "Missing helper: $name" }
  . ([scriptblock]::Create($definition.Extent.Text))
}

function Assert-True([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}
function Assert-GuardRejects([string]$Root, [string]$Case) {
  $rejected = $false
  try { Assert-ClassSkipsGuarded $Root } catch { $rejected = $true }
  Assert-True $rejected "Guard accepted $Case"
}

$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
$fixture = [IO.Path]::GetFullPath((Join-Path $tempRoot ('leopardwm-patch-test-' + [guid]::NewGuid())))
if (-not $fixture.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe test directory' }
New-Item -ItemType Directory -Path $fixture | Out-Null
try {
  foreach ($release in '0.3.4', '0.3.5') {
    $info = Get-PatchInfo $release $PSScriptRoot
    Assert-True ((Split-Path $info.Path -Leaf) -eq 'leopardwm-allow-rail-legacy.patch') "Wrong patch for $release"
    Assert-True ($info.BaseVersion -eq '0.3.4') 'Wrong legacy patch base'
  }
  $info = Get-PatchInfo '0.4.3' $PSScriptRoot
  Assert-True ((Split-Path $info.Path -Leaf) -eq 'leopardwm-allow-rail.patch') 'Wrong 0.4.3 patch'
  Assert-True ($info.BaseVersion -eq '0.4.3') 'Wrong current patch base'

  $rustDir = Join-Path $fixture 'crates\platform_win32\src'
  New-Item -ItemType Directory -Path $rustDir -Force | Out-Null
  $policyPath = Join-Path $rustDir 'enumeration.rs'
  $policy = @'
pub(crate) fn should_skip_window_class(class_name: &str, ex_style: u32, has_owner: bool, title: &str) -> bool {
    should_skip_window_by_class(class_name)
        && !is_app_dialog(class_name, ex_style, has_owner)
        && !crate::wslg_toplevel::is_wslg_toplevel(class_name, title)
}
'@
  Set-Content -LiteralPath $policyPath -Value $policy
  Assert-ClassSkipsGuarded $fixture
  Set-Content -LiteralPath $policyPath -Value ($policy.Replace('        && !crate::wslg_toplevel::is_wslg_toplevel(class_name, title)', ''))
  Assert-GuardRejects $fixture 'a missing WSLg exception'
  Set-Content -LiteralPath $policyPath -Value ($policy.Replace('        && !is_app_dialog(class_name, ex_style, has_owner)', ''))
  Assert-GuardRejects $fixture 'a missing app-dialog exception'
  Set-Content -LiteralPath $policyPath -Value $policy
  $bypassPath = Join-Path $rustDir 'bypass.rs'
  Set-Content -LiteralPath $bypassPath -Value 'if should_skip_window_by_class(&class_name) { return false; }'
  Assert-GuardRejects $fixture 'a new raw class-filter bypass'
  Remove-Item -LiteralPath $bypassPath
  Set-Content -LiteralPath $policyPath -Value 'if should_skip_window_by_class(&class_name) && !crate::wslg_toplevel::is_wslg_toplevel_hwnd(&class_name, hwnd) { return false; }'
  Assert-ClassSkipsGuarded $fixture
  Write-Output 'PASS: script syntax, release selection, current/legacy guards, and three guard regressions'

  if ($SourceRepo) {
    foreach ($release in '0.3.4', '0.3.5', '0.4.1', '0.4.2', '0.4.3') {
      $info = Get-PatchInfo $release $PSScriptRoot
      $archive = Join-Path $fixture "$release.zip"
      $checkout = Join-Path $fixture $release
      git -C $SourceRepo archive --format=zip "--output=$archive" "v$release"
      if ($LASTEXITCODE) { throw "Could not export v$release" }
      Expand-Archive -LiteralPath $archive -DestinationPath $checkout
      git -C $checkout apply --check --whitespace=error-all $info.Path
      if ($LASTEXITCODE) { throw "Patch check failed for v$release" }
      git -C $checkout apply $info.Path
      if ($LASTEXITCODE) { throw "Patch application failed for v$release" }
      Assert-ClassSkipsGuarded $checkout
      Write-Output "PASS: clean patch application and class-filter guard on v$release"
    }
  }
} finally {
  # The full target was checked to be inside the temporary directory before creation.
  Remove-Item -LiteralPath $fixture -Recurse -Force
}
