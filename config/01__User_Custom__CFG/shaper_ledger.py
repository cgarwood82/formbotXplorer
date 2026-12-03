#!/usr/bin/env python3
# Keeps input shaper results from being lost during RESONANCE_CALIBRATION_ALL.
#
# The resonances_*.sh scripts sed their results straight into variables.cfg,
# but Klipper's SAVE_VARIABLE rewrites that file from the copy it loaded at
# startup, so the next tool or mode change wipes them. "collect" copies the
# named results aside right after each test, and "apply" writes them all back
# once the run is over. Restart Klipper afterwards to load them.
#
# Usage: shaper_ledger.py reset | collect <suffix>... | apply
#   suffix is the part after shaper_type_/shaper_freq_, e.g. xt0 or yiqexcp
import os
import sys

CONFIG_DIR = os.path.expanduser("~/printer_data/config")
VARIABLES = os.path.join(CONFIG_DIR, "variables.cfg")
LEDGER = os.path.join(CONFIG_DIR, ".shaper_ledger")


def read_entries(path):
    try:
        with open(path) as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        return {}
    return {line.split(" = ", 1)[0]: line for line in lines if " = " in line}


def write_lines(path, lines):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp, path)


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: shaper_ledger.py reset | collect <suffix>... | apply")
    cmd, args = sys.argv[1], sys.argv[2:]

    if cmd == "reset":
        write_lines(LEDGER, [])
        print("Shaper ledger cleared")
    elif cmd == "collect":
        wanted = [f"shaper_{kind}_{suffix}" for suffix in args for kind in ("type", "freq")]
        current = read_entries(VARIABLES)
        ledger = read_entries(LEDGER)
        found = [key for key in wanted if key in current]
        for key in found:
            ledger[key] = current[key]
        write_lines(LEDGER, list(ledger.values()))
        print("Collected: " + ", ".join(current[key] for key in found))
        missing = [key for key in wanted if key not in current]
        if missing:
            print("Missing from variables.cfg: " + ", ".join(missing))
    elif cmd == "apply":
        ledger = read_entries(LEDGER)
        with open(VARIABLES) as f:
            lines = f.read().splitlines()
        applied = set()
        for i, line in enumerate(lines):
            key = line.split(" = ", 1)[0]
            if key in ledger:
                lines[i] = ledger[key]
                applied.add(key)
        lines += [line for key, line in ledger.items() if key not in applied]
        write_lines(VARIABLES, lines)
        print(f"Wrote {len(ledger)} shaper values to variables.cfg; restart Klipper to load them")
    else:
        sys.exit(f"unknown command: {cmd}")


if __name__ == "__main__":
    main()
