#!/bin/zsh
# Run only on a private fixture made by perf.sh. Never add source fixtures to a budget trial.
set -euo pipefail
work="${1:A}"
runs="${2:-1}"
binary="$work/FolmiPerf.app/Contents/MacOS/Folmi"
[[ "${work:t}" == folmi-perf.* && -x "$binary" && -f "$work/warmup.tsv" && -d "$work/repository/.git" ]] || exit 2
output="$(mktemp -d "$work/details.XXXXXXXX")"
print "专项数据：$output"
python3 - "$work/repository" <<'PY'
from pathlib import Path
import sys
for i in range(3):
    path = Path(sys.argv[1]) / f"FolmiBenchmark-{i}.swift"
    text = "".join(f"let value{n} = {n+i}\n" for n in range(200))
    if not path.exists():
        with path.open("x") as f:
            f.write(text)
    elif path.read_text() != text:
        raise ValueError("Unexpected source fixture")
PY
for run in $(seq 1 "$runs"); do
  # Start each trial in the same small project with the same tabs and cached statuses.
  /usr/bin/ditto "$work/settings" "$output/settings-$run"
  chmod 700 "$output/settings-$run"
  chmod 600 "$output/settings-$run/workspace.json"
  args=("$binary" --workspace-file "$output/settings-$run/workspace.json" --perf-log "$output/run-$run.tsv" --perf-run --perf-details)
  if [[ "${FOLMI_TIME_PROFILER:-}" == 1 ]]; then
    # --launch can resolve the installed Folmi instead. Attach only to the child we started.
    "${args[@]}" > "$output/run-$run.log" 2>&1 &
    child=$!
    xcrun xctrace record --template 'Time Profiler' --time-limit 90s --output "$output/run-$run.trace" --attach "$child" > "$output/profile-$run.log" 2>&1
    wait "$child"
  else
    timeout 120 "${args[@]}" > "$output/run-$run.log" 2>&1
  fi
  print "专项第 $run 轮完成"
done

python3 - "$output" "$runs" <<'PY'
from collections import Counter, defaultdict
from pathlib import Path
from statistics import median
import sys
expected = {"sidebar": 1, "markdownFirst": 1, "markdownNext": 2, "sourceFirst": 1, "sourceNext": 2,
            "hugeRefresh": 3, "hugeStall": 3, "listUpdate": 6, "layout": 7, "display": 7, "toDisplay": 7}
totals = defaultdict(list)
errors = []
for i in range(1, int(sys.argv[2])+1):
    counts = Counter()
    project = None
    phases = Counter()
    for line in (Path(sys.argv[1]) / f"run-{i}.tsv").read_text().splitlines():
        key, value, detail = line.split("\t", 2)
        if key == "error":
            errors.append((i, detail))
        if key == "project.switch.begin":
            project = detail
        if project and key in ("project.saveBeforeOpen", "project.cacheWait", "project.prepareList", "detail.install"):
            phases[(project, key)] += 1
            totals[project+" "+key].append(float(value))
        if key == project:
            project = None
        if key.startswith("detail."):
            name = key.removeprefix("detail.")
            counts[name] += 1
            if name in ("listUpdate", "layout", "display", "toDisplay"):
                key += " "+detail
            if name not in ("projectStart", "install"):
                totals[key].append(float(value))
    for switch in ("switch.largeProject", "switch.hugeProject"):
        for phase in ("project.saveBeforeOpen", "project.cacheWait", "project.prepareList", "detail.install"):
            if phases[switch, phase] != 3:
                errors.append((i, switch, phase, phases[switch, phase], 3))
    for name, count in expected.items():
        if counts[name] != count:
            errors.append((i, name, counts[name], count))
for key, values in sorted(totals.items()):
    print(f"{key:48} 中位 {median(values):7.1f} ms   P90 {sorted(values)[int(len(values)*.9)]:7.1f} ms   n={len(values)}")
if errors:
    raise SystemExit(f"专项样本不完整 {errors}")
PY
