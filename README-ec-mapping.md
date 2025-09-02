# EC Mapping Notes (ThinkPad T480)

Updated: 2025-09-01

Mapped / Confirmed
- 0x7B: AC present flag (00=BAT, 01=AC). Matches power_supply Mains online.
- 0x78, 0x79: Temperatures. Strong corr with thermal_avg_mC; likely two sensors.
- 0x2F: Status bitfield — low bits correlate with charge path and flow; upper bits vary by mode.
- 0x94–0x95: Fan RPM (LSB/MSB).
- 0xAA–0xAB: Battery voltage (mV) — now exported as ec_volt_mV for CSV correlation.
- 0xA0–0xA6, 0xA8–0xAD: Fuel gauge counters (energy_now/full, capacity, related).

Likely / Partial
- 0x39: Correlates with power_now under load (r≈0.89). Candidate power/counter.
- 0x27: Moderate corr with power_now (r≈0.54). Secondary indicator/counter.
- 0x46/0x49: Static config/threshold bytes; no RPM correlation in fan-probe.
- 0x21/0x22: Appear AC-related masks (FF on AC, 00 on BAT in earlier dumps); redundant to 0x7B.

Unmapped / To probe
- 0x3A (varied across sessions; requires controlled toggles).
- Upper bits in 0x2F.

Suggested Probes
- ac-multi-toggle: repeat unplug/plug cycles; verify 0x21/0x22 transitions across sources.
- load-probe (done): confirm 0x27/0x39 behavior with power change; add deltas if useful.
- fan-probe (done): no link between 0x46/0x49 and RPM.

Notes
- All scripts live in ~/.config and are read-only for EC (writes limited to safe sysfs like charge_behaviour and fan level).
- CSVs: fan-probe_*.csv, load-probe_*.csv, ac-toggle_*.csv, charge-probe_*.csv.
