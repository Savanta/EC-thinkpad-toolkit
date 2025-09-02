# ThinkPad T480 EC mapping — scripts, usage, and findings

## Szybki start (dla użytkownika końcowego)

Chcesz tylko sprawdzić, czy działa szybkie ładowanie (Rapid Charge) i jak to odczytać? Oto najkrótsza droga:

1) Podłącz mocny zasilacz USB‑C (co najmniej 65 W) dobrym kablem (dla >60 W kabel 5 A/E‑marked) do portu USB‑C/Thunderbolt.

2) Jeśli używasz limitów ładowania (np. TLP), wyłącz je na czas testu, aby nie ograniczać prądu ładowania.
  - Przykład (TLP): ustaw docelowo 100% (możesz przywrócić później swoje progi):
    ```zsh
    sudo tlp setcharge 0 100 BAT0
    ```

3) Uruchom prosty podgląd statusu „Rapid” na podstawie zrzutów (bez uprawnień i bez dotykania EC):
  ```zsh
  ./ec-rapid-watch.sh --mode dump --count 10
  ```

4) Interpretacja wyniku:
  - W wierszu zobaczysz kolumnę „rapid”.
  - rapid=1 oznacza: szybkie ładowanie aktywne.
  - rapid=0 oznacza: normalne ładowanie.
  - Dodatkowo zerknij na pola „power_now_uW” (moc ładowania), „voltage_uV” (napięcie) i „pd*_online” (negocjacja zasilacza przez USB‑PD).

Jeśli wciąż jest rapid=0:
- Upewnij się, że zasilacz faktycznie obsługuje ≥65 W i negocjowane jest 20 V (USB‑PD), oraz że kabel to wytrzymuje.
- Odłącz i podłącz ponownie, zmień port, odczekaj kilkanaście sekund.
- Zadbaj o niższą temperaturę baterii i zaktualizowany BIOS/EC.

Bezpieczeństwo:
- Nasze narzędzia w trybie „dump” są tylko do odczytu. Nie zapisujemy do EC, nie modyfikujemy firmware.

FAQ — krótkie odpowiedzi:
- „W BIOSie nie mam opcji Rapid Charge” — to normalne na ThinkPad T480; nie ma tam przełącznika.
- „Czy da się wymusić Rapid Charge programowo?” — nie ma oficjalnego przełącznika w Linux. Da się jedynie zapewnić warunki (mocny zasilacz/kabel, brak limitów ładowania, odpowiednia temperatura), przy których EC samo wchodzi w tryb szybkiego ładowania.
- „Jak to zweryfikować?” — patrz krok 3–4 powyżej; kolumna „rapid” oraz wzrost „power_now_uW”.


This doc summarizes the workflow to map the Embedded Controller (EC) on Linux, how to run scenarios/analyses, the retention/prompt UX, and current candidates.

## Tools in `~/.config`

- ec-dump.sh — safe, read-only EC + power telemetry snapshot to `~/.config/ec-analysis/dumps/ecdump_*/`.
  - Elevation: prefers cached sudo (pkexec optional; default disabled via `PREFER_PKEXEC=0`).
  - Retention: `ECDUMP_PRUNE=1` with `ECDUMP_KEEP_DAYS` and `ECDUMP_KEEP_MAX`; `--prune-only` mode exists.
- ec-scenarios.sh — orchestrates scenarios, captures multiple samples, produces CSV, prunes outputs.
  - Modes: `--charge-only`, `--charge-probe`, `--ac-toggle-probe`, `--fan-probe`, `--load-probe`, `--ac-multi-toggle`, `--ac-usbc-ports-probe`.
  - UX: primes sudo and runs a keep-alive loop to avoid repeated prompts.
  - Per-sample retention: `SCENARIO_KEEP_DUMPS=0` (default) deletes transient `ecdump_*` dirs after CSV extraction.
  - CSV retention: `CSV_PRUNE=1` with `CSV_KEEP_DAYS`, `CSV_KEEP_MAX`.
- ec-analyze.py — analyzer that surfaces candidate EC bytes/bits from scenario CSVs (bit frequency and mean deltas).

## Environment toggles

- Elevation pref: `PREFER_PKEXEC=0` (reuse sudo timestamp).
- Dump retention: `ECDUMP_PRUNE=1`, `ECDUMP_KEEP_DAYS=21`, `ECDUMP_KEEP_MAX=300`.
- Scenario dump hints: `SCENARIO_ECDUMP_KEEP_DAYS=14`, `SCENARIO_ECDUMP_KEEP_MAX=120`.
- CSV retention: `CSV_PRUNE=1`, `CSV_KEEP_DAYS=21`, `CSV_KEEP_MAX=300`.
- USB‑C port map: `TYPEC_PORT_MAP_FILE=~/.config/ec-analysis/typec-ports.map` to label ports (e.g., TB3 vs USBC).

Example `typec-ports.map`:
```
# index=label (or port{index}=label)
0=TB3
1=USBC
# or
port0=left-TB3
port1=right-USBC
```

## Running scenarios

- Charge modes (auto/inhibit/force):
```zsh
~/.config/ec-scenarios.sh --charge-probe
```
- AC present toggling (BAT↔AC) with settle:
```zsh
AC_CYCLES=2 AC_SETTLE_SEC=5 ~/.config/ec-scenarios.sh --ac-multi-toggle
```
- AC source: USB‑C ports comparison (T480 has no barrel input): use the ports probe below.
- USB‑C ports comparison (maps to TB3/USBC labels if provided):
```zsh
~/.config/ec-scenarios.sh --ac-usbc-ports-probe
```
- Fan and load sweeps:
```zsh
~/.config/ec-scenarios.sh --fan-probe
LOAD_PROCS=4 ~/.config/ec-scenarios.sh --load-probe
```

## Analyzing CSVs

```zsh
# Charge modes
~/.config/.venv/bin/python ~/.config/ec-analyze.py ~/.config/ec-analysis/dumps/charge-probe_*.csv --only charge --top 20
# AC present
~/.config/.venv/bin/python ~/.config/ec-analyze.py ~/.config/ec-analysis/dumps/ac-multi-toggle_*.csv --only ac --top 20
# USB‑C ports
~/.config/.venv/bin/python ~/.config/ec-analyze.py ~/.config/ec-analysis/dumps/ac-usbc-ports-probe_*.csv --only port --top 20
```

## Findings to date (candidates)

Notation: `ecXX_hex` = EC byte at offset `0xXX`. “bit N” means LSB=bit0. Treat as strong candidates; confirm across more runs.

- AC present (ac* vs bat*):
  - `ec46_hex` bits 1 and 4 flip with AC; `ec49_hex` bit 2; `ec39_hex` bits 2/4/6 align with AC.
  - Sysfs refs: `mains_online` and `pd1_online` correlate with AC=1.
- Charge modes (auto vs inhibit vs force):
  - `ec2f_hex` shifts markedly: ~0x3C (auto), 0x54 (inhibit), 0x04 (force).
  - `ec39_hex` bits 2/4/6 mark force; `b7` flag flips between modes; `power_now_uW` rises in force.
- USB‑C ports (port0 vs port1; map to TB3/USBC via file):
  - `ec49_hex` bit 2 cleanly differs (port identity); `ec27_hex` bits 0/1/2 also differ.
  - `pd1_online` vs `pd2_online` swap across ports (PD source identity).
  

## Sudo + retention

- First run may prompt once (password/fingerprint). Then sudo is kept alive (~55s refresh).
- Per-sample `ecdump_*` dirs are deleted after CSV extraction by default.
- Global pruning keeps artifacts within age/count; `ec-dump.sh --prune-only` runs pruning alone.

## Next steps

- Confirm AC-present masks with multiple `--ac-multi-toggle` cycles and under load.
- T480: focus on `--ac-usbc-ports-probe` (USB‑C only); no barrel source present.
- Fit `ec_volt_mV` (i prąd jeśli dostępny) do sysfs podczas `--load-probe`.
- Zweryfikować bajty wentylatora vs RPM w `--fan-probe`.

## Consolidated masks

Merged candidate masks from recent probes are written to `~/.config/ec-analysis/ec-masks.json` via `ec-merge-masks.py`. Individual per-feature masks live in `~/.config/ec-analysis/ec-masks_*.json`.

---

### 2025-09-01 session recap (new data)

- USB‑C ports probe:
  - Strong flips: `ec49_hex` bits 1 & 3; `ec39_hex` bits 2/4/6; `ec27_hex` bits 2 & 4.
  - PD identity swaps: `pd1_online` vs `pd2_online` as ports switch.
  - Means: `ec27_hex` and `ec49_hex` show distinct per-port averages.

- Load probe (idle vs load vs cool):
  - Load raises `power_now_uW` and `voltage_uV` (expected under forced discharge load).
  - EC candidates under load: `ec2f_hex` bits 4/6 clear in idle, cleared in load; `ec39_hex` bits 2/4/6 align with load/cool separation; `ec27_hex` bits 1/3 differ.

- Fan probe (levels 0/3/5/7 vs auto):
  - Fan control correlates with `ec2f_hex` (bits 0/1 set at higher levels; bits 4/6 cleared vs auto), and with `d_ec27` / `ec27_dec` magnitude.
  - `ec_volt_mV` increases with higher commanded fan (likely proxy via power/thermal state, not direct fan RPM).

- Charge probe (auto/inhibit/force):
  - Auto vs inhibit: `ec2f_hex` lowers in inhibit; `ec27_*` deltas flip; `ec_volt_mV` higher in inhibit.
  - Auto vs force: `ec27_dec` jumps; `ec2f_hex` collapses; `ec_volt_mV` slightly decreases; `power_now_uW` rises.
  - Inhibit vs force: `ec27_hex` bit 4 and `ec27_dec` bit-patterns strongly separate modes; `ec_volt_mV` drops in force.

Notes:
- Values labeled `ec*_hex/dec` are EC bytes; `d_ec*` are per-byte deltas from previous sample (good for edge detection).
- Sysfs numeric fields (`power_now_uW`, `voltage_uV`, thermal) are included in mean deltas only; bit-flip scoring focuses on EC bytes.

## Troubleshooting

- Repeated prompts: wykonaj `sudo -v` lub pozwól na jednorazową weryfikację; keep-alive utrzyma sesję.
- Brak barrel: scenariusz źródła AC nie jest obsługiwany; użyj porównania portów USB‑C.
- Dziwne etykiety portów: ustaw czystą mapę w `typec-ports.map`.

## Rapid Charge – co da się wymusić na T480

- Brak opcji w BIOS i brak oficjalnego przełącznika w Linux (thinkpad_acpi/TLP nie udostępniają trybu „Rapid Charge” dla ThinkPad). Na IdeaPadach istnieją obejścia przez ACPI, ale nie dotyczą T480.
- „Wymuszenie” polega na spełnieniu warunków, przy których EC wchodzi w szybkie ładowanie:
  - Zasilacz ≥65 W i właściwy kabel USB‑C (negocjacja USB‑PD 20 V; dla >60 W kabel 5 A/E‑marked).
  - Wyłącz limity ładowania (progi) i używaj charge_behaviour=auto.
  - Zadbaj o temperaturę (chłodniejsza bateria), aktualny BIOS/EC.
- Nie zapisujemy do EC „na ślepo”. Używamy tylko odczytu i warunków.

Weryfikacja na żywo:
- Monitoruj bit kandydata „rapid”: `ec49_hex` bit 2 (0 => rapid) naszym watcherem dump/live:
  - Dump mode (bez uprawnień):
    ```zsh
    ./ec-rapid-watch.sh --mode dump --count 10
    ```
  - Live (wymaga uprawnień do debugfs EC):
    ```zsh
    ./ec-rapid-watch.sh --mode live --count 10
    ```
- Obserwuj jednocześnie `power_now_uW`, `voltage_uV`, `pd*_online` w wierszu.
- Jeśli po podpięciu mocnego zasilacza i odpowiedniego kabla bit spada do 0, a moc ładowania rośnie – warunki „rapid” są spełnione.

Źródła: dokumentacja thinkpad_acpi (progi ładowania tylko), TLP Battery Care (ThinkPad – progi/kalibracja, bez „rapid” toggle).
