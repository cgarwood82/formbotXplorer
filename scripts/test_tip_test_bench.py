#!/usr/bin/env python3
"""Assert the TIP_TEST bench forms tips through the production wrapper.

The bench must exercise the same path real unloads use (_XPLORER_TIP_FORM),
and T0_ORDER=1 must replay what AFC does on T0 before calling it: a 2 mm pull
at print temp, then the cool-down to the tip temp with the strand already
pulled back. Per-run SET_TIP_FORMING overrides must always be put back.

    ~/klippy-env/bin/python scripts/test_tip_test_bench.py
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from klipper_macro_harness import Checker, Dotted, RaisedError, lines, render  # noqa: E402

CFG = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    os.path.dirname(os.path.abspath(__file__)),
    "..", "config", "Macros", "tip_test.cfg")

check = Checker()
NUM = r"(\.0+)?\b"

# [AFC_form_tip] in config/AFC/AFC.cfg, as Klipper reports it in configfile.settings
AFC_FORM_TIP = {
    "ramming_volume": 22.0, "toolchange_temp": 0.0, "unloading_speed_start": 80.0,
    "unloading_speed": 12.0, "cooling_tube_position": 37.0, "cooling_tube_length": 26.0,
    "initial_cooling_speed": 10.0, "final_cooling_speed": 40.0, "cooling_moves": 4,
    "use_skinnydip": False, "skinnydip_distance": 30.0, "dip_insertion_speed": 30.0,
    "dip_extraction_speed": 70.0, "melt_zone_pause": 0.0, "cooling_zone_pause": 0.0,
}


def base_printer(ext="extruder1", end=True):
    p = Dotted(
        toolhead=Dotted(extruder=ext),
        print_stats=Dotted(state="standby"),
        save_variables=Dotted(variables=Dotted(tip_test_run=12)),
        configfile=Dotted(settings={"afc_form_tip": Dotted(AFC_FORM_TIP)}),
    )
    p["AFC_extruder " + ext] = Dotted(tool_start=True, tool_end=True, tool_start_status=True,
                                      tool_end_status=end, tool_stn_unload=100.0,
                                      tool_unload_speed=25.0)
    p["gcode_macro _XPLORER_TIP_FORM"] = Dotted(tip_temp=200, fan_assist=False, active=0,
                                                heater="", prev_target=0)
    return p


def run(params, **kw):
    return lines(render(CFG, "TIP_TEST", params, base_printer(**kw)))


def idx(seq, pattern, start=0):
    rx = re.compile(pattern)
    for i in range(start, len(seq)):
        if rx.search(seq[i]):
            return i
    return None


def in_order(seq, patterns):
    pos = 0
    for p in patterns:
        i = idx(seq, p, pos)
        if i is None:
            return False
        pos = i + 1
    return True


def renders(name, params, **kw):
    try:
        return run(params, **kw)
    except Exception as e:
        check(name, False, "%s: %s" % (type(e).__name__, e))
        return []


def refuses(name, fn):
    try:
        fn()
    except RaisedError:
        check(name, True)
        return
    except Exception as e:
        check(name, False, "%s: %s" % (type(e).__name__, e))
        return
    check(name, False, "no error raised")


print("TIP_TEST bench")

# test_default_uses_wrapper
seq = renders("ASA at 200 renders", {"MATERIAL": "ASA", "TEMP": 200})
check("default: tip form through the wrapper with its hot quick pull, then the eject",
      in_order(seq, [r"^_XPLORER_TIP_FORM TEMP=200" + NUM + r" QUICK_PULL=1 RESTORE_TEMP=0$",
                     r"^G1 E-100" + NUM + r" F1500" + NUM]), seq)
check("default: no tip form or quick pull of its own",
      idx(seq, r"^TEST_AFC_TIP_FORMING$") is None and idx(seq, r"^G1 E-2" + NUM) is None, seq)

seq = renders("no TEMP renders", {"MATERIAL": "ASA"})
check("no TEMP: uses the wrapper's tip temp (200), not the old 250 default",
      idx(seq, r"^_XPLORER_TIP_FORM TEMP=200" + NUM + r" ") is not None, seq)

# test_t0_order
seq = renders("T0_ORDER=1 renders", {"MATERIAL": "ASA", "TEMP": 200, "T0_ORDER": 1})
check("T0_ORDER=1: pull 2 mm at 250 first, then cool through the wrapper, then eject",
      in_order(seq, [r"^SET_HEATER_TEMPERATURE HEATER=extruder1 TARGET=250" + NUM,
                     r"^TEMPERATURE_WAIT SENSOR=extruder1 MINIMUM=248" + NUM + r" MAXIMUM=253" + NUM,
                     r"^G1 E-2" + NUM + r" F1500" + NUM,
                     r"^_XPLORER_TIP_FORM TEMP=200" + NUM + r" QUICK_PULL=0 RESTORE_TEMP=0$",
                     r"^G1 E-100" + NUM + r" F1500" + NUM]), seq)
seq = renders("START_TEMP=240 renders", {"MATERIAL": "ASA", "T0_ORDER": 1, "START_TEMP": 240})
check("T0_ORDER=1 START_TEMP=240: the pre-pull happens at 240",
      in_order(seq, [r"^SET_HEATER_TEMPERATURE HEATER=extruder1 TARGET=240" + NUM,
                     r"^TEMPERATURE_WAIT SENSOR=extruder1 MINIMUM=238" + NUM,
                     r"^G1 E-2" + NUM]), seq)

# test_overrides_restored_t0_order (Review Focus 5)
seq = renders("override renders", {"MATERIAL": "ASA", "T0_ORDER": 1, "COOLING_TUBE_LENGTH": 12})
sets = [l for l in seq if l.startswith("SET_TIP_FORMING")]
check("override applied for the run", bool(sets) and "COOLING_TUBE_LENGTH=12" in sets[0], sets)
check("override put back to the config value afterwards",
      len(sets) >= 2 and re.search(r"COOLING_TUBE_LENGTH=26(\.0)?\b", sets[-1]), sets)

# refusals kept
refuses("T0 active: refuses", lambda: run({"MATERIAL": "ASA"}, ext="extruder"))
refuses("after-gears sensor empty: refuses", lambda: run({"MATERIAL": "ASA"}, end=False))

sys.exit(check.report())
