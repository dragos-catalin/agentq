# git-freshness.ps1 - the body of the `git-freshness` recipe: a DETERMINISTIC, model-free report of the
# local repo's freshness using GIT ONLY (no network, no AI, no spend). It reads local refs only - the
# remote-tracking ref that `@{u}` resolves to is whatever the last fetch left - so it is safe on a schedule
# and gives the same answer for the same tree state.
#
# Always exits 0: this is a REPORT, not a gate. A missing upstream is a fact it PRINTS, not a failure.
[CmdletBinding()]
param()
$ErrorActionPreference = 'SilentlyContinue'
$top = "$(& git rev-parse --show-toplevel 2>$null)".Trim()
if (-not $top) { Write-Output 'git-freshness: not inside a git repository'; exit 0 }
$head = "$(& git -C $top rev-parse --short HEAD 2>$null)".Trim()
$branch = "$(& git -C $top rev-parse --abbrev-ref HEAD 2>$null)".Trim()
$up = "$(& git -C $top rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>$null)".Trim()
Write-Output "repo      $top"
Write-Output "head      $head ($branch)"
if ($up) {
  # Assign the range to a variable FIRST: a double-quoted range nested inside a `$( )` inside a double-quoted
  # string is the quote-nesting trap that strands a terminal at `>>`.
  $range = 'HEAD...' + $up
  $lr = "$(& git -C $top rev-list --left-right --count $range 2>$null)".Trim()
  $parts = @($lr -split '\s+' | Where-Object { $_ })
  $ahead = if ($parts.Count -ge 1) { $parts[0] } else { '?' }
  $behind = if ($parts.Count -ge 2) { $parts[1] } else { '?' }
  Write-Output "upstream  $up (ahead $ahead, behind $behind)"
} else {
  Write-Output 'upstream  (none - this branch has no tracking ref)'
}
$dirty = @(& git -C $top status --porcelain 2>$null | Where-Object { $_ })
Write-Output ("dirty     {0} path(s)" -f $dirty.Count)
exit 0
