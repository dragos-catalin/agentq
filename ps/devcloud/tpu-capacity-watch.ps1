# tpu-capacity-watch: retry TPU allocation (v6e/v5e/v5p), Asia first; on a HIT, CONSUME it:
# JAX probe + the torch-xla LoRA smoke from scripts/training/tpu (SmolLM2-360M, 50 steps),
# pull the adapter back + push to GCS, ALWAYS delete, write the marker + notify via agentq.
# Cost: $0 per failed run; <= ~$2 per HIT (~25 min hold incl. stack install + LoRA smoke).
# FIX 2026-12-17 1) shape keys: 'ct6e|ct5lp|ct5p' never matched the accelerator-types list
# ('v6e-1|v5litepod-1|...') -> ZERO create attempts ever; now 'v6e-1\b' style keys.
# 2) ssh/scp go DIRECT (ssh.exe/scp.exe + google_compute_engine, accept-new + BatchMode) because
# gcloud's bundled plink stalls on an uncached host key and prompts (hangs unattended); gcloud is
# used for create/describe/delete (API only). 3) REQUIRES firewall 'allow-ssh' (tcp:22) in the
# project - created in codai-training 2026-12-17; without it every ssh times out.
$ErrorActionPreference='Continue'
$log = "$env:USERPROFILE\.codai\coord\tpu-capacity-watch.log"
function L($m){ "$(Get-Date -Format s) $m" | Out-File $log -Append -Encoding utf8 }
function Tail($t,$n){ (($t -split "`n" | Where-Object { $_.Trim() }) | Select-Object -Last $n) -join ' | ' }
$marker = "$env:USERPROFILE\.codai\coord\tpu-capacity-hit.json"
if (Test-Path $marker) {
  try {
    $mj = Get-Content $marker -Raw | ConvertFrom-Json
    $age = ((Get-Date).ToUniversalTime() - ([datetime]$mj.at).ToUniversalTime()).TotalHours
    if ($age -lt 6 -and $mj.state -ne 'CONSUMED') { L "skip: a TPU hit was recorded $([math]::Round($age,1))h ago (state=$($mj.state)) - waiting for it to be consumed"; exit 0 }
    if ($age -lt 6 -and $mj.state -eq 'CONSUMED') { L "note: last hit ($([math]::Round($age,1))h ago) was consumed; resuming the hunt" }
  } catch {}
}
$agentq = "$env:USERPROFILE\.copilot\bin\agentq.ps1"
$payload = "$env:USERPROFILE\.codai\coord\tpu-smoke"
$key = "$env:USERPROFILE\.ssh\google_compute_engine"
$SSHOPT = @('-i', $key, '-o', 'StrictHostKeyChecking=no', '-o', "UserKnownHostsFile=$payload\kh_tpu", '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', '-o', 'ServerAliveInterval=30')
L "=== run start ==="
$zones = @('asia-northeast1-a','asia-northeast1-b','asia-southeast1-a','asia-southeast1-b','asia-east1-c','asia-south1-b','asia-south1-c','europe-west4-a','europe-west4-b','us-central1-a','us-east5-a','us-south1-a')
$projects = @('codai-training','codai-inference')
$shapes = @(
  @('v6e-1\b','v6e-1','v2-alpha-tpuv6e'),
  @('v5litepod-1\b','v5litepod-1','v2-alpha-tpuv5-lite'),
  @('v5p-8\b','v5p-8','v2-alpha-tpuv5')
)
$ok = $null
foreach ($P in $projects) {
  foreach ($z in $zones) {
    if ($ok) { break }
    $a = gcloud compute tpus accelerator-types list --zone $z --project $P --format='value(type)' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { continue }
    foreach ($pair in $shapes) {
      if ($ok) { break }
      if ($a -notmatch $pair[0]) { continue }
      L "  attempting $($pair[1]) at $z ($P)"
      $r = gcloud compute tpus tpu-vm create kdwn-tpu-watch --zone $z --project $P --accelerator-type $pair[1] --version $pair[2] --quiet 2>&1 | Out-String
      $code = $LASTEXITCODE
      if ($code -eq 0) { $ok = [pscustomobject]@{z=$z;p=$P;name='kdwn-tpu-watch';shape=$pair[1]}; L "ALLOCATED $($pair[1]) at $z ($P)"; break }
      L "  $P $z $($pair[1]): exit=$code $(Tail $r 1)"
    }
  }
}
if (-not $ok) { L "no capacity this run"; exit 0 }

# marker immediately - cleanup handle, and other runs stop while we consume this hit
@{ at=(Get-Date).ToUniversalTime().ToString('o'); zone=$ok.z; project=$ok.p; shape=$ok.shape; state='ALLOCATED'; ssh_exit=$null; probe='watch-consumer'; loss=$null; adapter=$null } | ConvertTo-Json | Out-File $marker -Encoding utf8

# external IP (one gcloud API call)
$ip = (gcloud compute tpus tpu-vm describe $ok.name --zone $ok.z --project $ok.p --format='value(networkEndpoints[0].accessConfig.externalIp)' 2>&1 | Out-String).Trim()
$target = "vladu@$ip"
L "consuming: target=$target shape=$($ok.shape)"

# wait for ssh (bounded ~12 min; also covers the READY-to-sshd delay)
$up = $false
if ($ip -match '^\d+\.\d+\.\d+\.\d+$') {
  for ($i=0; $i -lt 36; $i++) {
    $c = & ssh.exe @SSHOPT $target "echo ssh-ready" 2>&1 | Out-String
    if ($c -match 'ssh-ready') { $up = $true; break }
    Start-Sleep -Seconds 20
  }
}
L "ssh up=$up"

# JAX probe (proves the accelerator serves)
if ($up) {
  $c = & ssh.exe @SSHOPT $target "python3 -c 'import jax; import jax.numpy as jnp; print(jax.devices()); x=jnp.ones((2048,2048)); print(float((x@x).sum()))'" 2>&1 | Out-String
  L "ssh jax exit=$LASTEXITCODE :: $(Tail $c 2)"
}

# LoRA smoke - best effort, bounded; NEVER blocks the delete
$run_exit=$null; $loss=''; $files=''; $gcs=''
$trainer = Join-Path $payload 'train_tpu_lora.py'
$rows = Join-Path $payload 'rows.jsonl'
$installSh = Join-Path $payload 'remote-install.sh'
if ($up -and (Test-Path $trainer) -and (Test-Path $rows)) {
  $c = & ssh.exe @SSHOPT $target "python3 -c 'import torch_xla, torch; print(1, torch_xla.__version__)'" 2>&1 | Out-String
  L "stack-check exit=$LASTEXITCODE :: $(Tail $c 1)"
  if ($LASTEXITCODE -ne 0) {
      $c = Get-Content $installSh -Raw | & ssh.exe @SSHOPT $target "bash -s" 2>&1 | Out-String
  L "stack install+verify exit=$LASTEXITCODE :: $(Tail $c 3)"
  }
  $c = & ssh.exe @SSHOPT $target "timeout 600 python3 -m pip install -q 'transformers<5' peft || timeout 600 python3 -m pip install -q --break-system-packages 'transformers<5' peft" 2>&1 | Out-String
  L "transformers+peft exit=$LASTEXITCODE :: $(Tail $c 1)"
  $c = & scp.exe @SSHOPT $trainer "${target}:~/train_tpu_lora.py" 2>&1 | Out-String
  L "scp trainer exit=$LASTEXITCODE :: $(Tail $c 1)"
  $c = & scp.exe @SSHOPT $rows "${target}:~/rows.jsonl" 2>&1 | Out-String
  L "scp rows exit=$LASTEXITCODE :: $(Tail $c 1)"
  $c = & ssh.exe @SSHOPT $target "timeout 1500 python3 train_tpu_lora.py --base-model HuggingFaceTB/SmolLM2-360M --data rows.jsonl --out adapter-tpu --rank 16 --steps 50 --seq-len 512 --batch 2 --num-procs 1 --profile /tmp/run.json $($env:TPU_TRAIN_FLAGS)" 2>&1 | Out-String
  $run_exit = $LASTEXITCODE
  $c | Out-File "$payload\train-last.out" -Encoding utf8
  $loss = ($c -split "`n" | Where-Object { $_ -match '^step \d+ loss' } | ForEach-Object { $_.Trim() }) -join ' ; '
  L "train exit=$run_exit loss=[$loss] saved=$([bool]($c -match 'saved adapter'))"
  $cmpJson = ''
  if (Test-Path "$payload\run.json") { Remove-Item "$payload\run.json" -Force -EA SilentlyContinue }
  $c = & scp.exe @SSHOPT "${target}:/tmp/run.json" "$payload\run.json" 2>&1 | Out-String
  L "scp run.json exit=$LASTEXITCODE"
  if ((Test-Path "$payload\compare-profile.mjs") -and (Test-Path "$payload\run.json")) {
    $cmpOut = & node.exe "$payload\compare-profile.mjs" "$payload\run.json" --baseline "$payload\baseline-profile.json" --json 2>&1 | Out-String
    $cmpJson = ($cmpOut -replace '\s+',' ').Trim()
    if ($cmpJson.Length -gt 500) { $cmpJson = $cmpJson.Substring(0,500) }
    L "compare :: $cmpJson"
  }
  $ad = "$payload\adapter-tpu"
  if (Test-Path $ad) { Remove-Item $ad -Recurse -Force -ErrorAction SilentlyContinue }
  $c = & scp.exe @SSHOPT -r "${target}:~/adapter-tpu" "$payload\" 2>&1 | Out-String
  L "scp adapter-down exit=$LASTEXITCODE :: $(Tail $c 1)"
  if (Test-Path $ad) {
    $files = (Get-ChildItem $ad | ForEach-Object { $_.Name }) -join ','
    $ts = Get-Date -Format yyyyMMdd-HHmm
    $c = gcloud storage cp -r $ad "gs://codai-training-training-eu/tpu-smoke/adapter-watch-$ts" 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0) { $gcs = "gs://codai-training-training-eu/tpu-smoke/adapter-watch-$ts" }
    L "gcs push exit=$LASTEXITCODE files=[$files]"
  }
} else { L "ssh down or payload missing - skipping LoRA smoke" }

# ALWAYS delete
$d = gcloud compute tpus tpu-vm delete $ok.name --zone $ok.z --project $ok.p --quiet 2>&1 | Out-String
L "delete exit=$LASTEXITCODE :: $(Tail $d 1)"

@{ at=(Get-Date).ToUniversalTime().ToString('o'); zone=$ok.z; project=$ok.p; shape=$ok.shape; state='CONSUMED'; ssh_exit=$run_exit; probe=$ptail; loss=$loss; adapter=$files; adapter_gcs=$gcs; compare=$cmpJson } | ConvertTo-Json | Out-File $marker -Encoding utf8
& $agentq note -Message "TPU CAPACITY HIT (watch): $($ok.shape) at $($ok.z) [$($ok.p)] - LoRA smoke exit=$run_exit loss=[$loss]; adapter files=[$files] gcs=$gcs; compare=$cmpJson; instance deleted. Log: $log"
L "done"