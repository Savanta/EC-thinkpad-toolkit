# EC Analysis Toolkit (ThinkPad T480)

Lightweight, read-only tooling to explore the Embedded Controller (EC) on Linux, collect safe snapshots, run scripted scenarios, and analyze candidate EC bytes/bits — with a focus on identifying Rapid Charge indicators on ThinkPad T480.

- Safe by design: default flows read only; no EC writes.
- One-liner scripts for dump, scenarios, extraction, and analysis.
- End-user friendly quick start and FAQ inside `EC-MAPPING.md`.

## Features

- Snapshot EC and power telemetry to timestamped folders.
- Scenario runner (AC toggles, charge modes, fan, load, USB‑C ports).
- CSV extractor with EC bytes, deltas, PD status, power/voltage, thermals.
- Analyzer (`ec-analyze.py`) to surface likely EC bits per scenario.
- Live/dump Rapid-watch for a chosen EC byte:bit.

## Requirements

- Linux with debugfs EC available (module `ec_sys`) for live reads; dump mode requires no elevated access if you already have dumps.
- Python 3.8+ (standard library only).
- Optional: TLP if you manage charge thresholds (not required by this project).

## Install

You can clone and use in place, or put the folder on your PATH. Minimal setup:

```zsh
# clone
git clone <your-repo-url> ec-analysis
cd ec-analysis
# ensure scripts are executable (if needed)
chmod +x ./*.sh
```

Tip: For live EC reads, ensure debugfs EC is mounted and readable via root/sudo. All scripts avoid writes.

## Quick start

See the end-user friendly quick guide in:

- `EC-MAPPING.md` → section “Szybki start (dla użytkownika końcowego)”

Example: check Rapid Charge from dumps (read-only):

```zsh
./ec-rapid-watch.sh --mode dump --count 10
```

## Common tasks

- Take a single safe snapshot:
  ```zsh
  ./ec-dump.sh
  ```
- Run a scenario and extract to CSV:
  ```zsh
  ./ec-scenarios.sh --ac-usbc-ports-probe
  ```
- Analyze a CSV to list top candidate bits:
  ```zsh
  python3 ./ec-analyze.py ./dumps/*.csv --summary --top 20
  ```

## Safety notes

- This toolkit is read-only by default. It never writes to the EC or BIOS.
- Live mode may require sudo to read `/sys/kernel/debug/ec`; dump mode does not.
- Do not attempt arbitrary EC writes — you can brick your device.

## Project layout

- `ec-dump.sh` — take a safe EC+power snapshot.
- `ec-scenarios.sh` — orchestrated captures for AC/charge/fan/load/ports.
- `ec-extract.sh` — produce CSV from a dump directory.
- `ec-analyze.py` — analyze CSV(s) and surface candidate bits.
- `ec-rapid-watch.sh` — monitor a chosen EC byte:bit (live or from dumps).
- `EC-MAPPING.md` — workflows, mapping notes, and end-user quick start/FAQ.

## License

MIT — see `LICENSE`.

## Contributing

Issues and PRs welcome. Please avoid adding EC write operations — keep it safe and read-only.
