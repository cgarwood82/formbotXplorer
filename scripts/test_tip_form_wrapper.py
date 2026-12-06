#!/usr/bin/env python3
"""Assert _XPLORER_TIP_FORM drops to the tip temp, runs AFC's tip form, and restores.

The tip that reloads cleanly on the Rapido 2 UHF + G2SA comes from AFC's own
tip-form routine run entirely at 200 C (docs/tip-forming-log.md, runs 5-12).
AFC calls this wrapper through `form_tip_cmd` mid-print, so it must also put
the print temperature and the part-fan speed back afterwards, hold the fan at 0
during the tip form (the bench ran fan-off), and refuse to touch anything on a
print where other extruders are synced to head 0 (copy/mirror modes).

    ~/klippy-env/bin/python scripts/test_tip_form_wrapper.py
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from klipper_macro_harness import Checker, Dotted, RaisedError, lines, render  # noqa: E402

CFG = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    os.path.dirname(os.path.abspath(__file__)),
    "..", "config", "Macros", "filament_management.cfg")
MACRO = "_XPLORER_TIP_FORM"

check = Checker()


NOT_SYNCED = {"dual_carriage gantry1": "PRIMARY", "dual_carriage t1": "INACTIVE",
              "dual_carriage t2": "INACTIVE", "dual_carriage t3": "INACTIVE"}


def base_printer(ext="extruder1", temp=250.0, target=250.0, fan=0.4,
                 state="standby", pmode=0, fan_assist=False, carriages=None):
    n = "0" if ext == "extruder" else ext[-1]
    return Dotted({
        "toolhead": Dotted(extruder=ext),
        "dual_carriage": Dotted(carriages=dict(NOT_SYNCED, **(carriages or {}))),
        ext: Dotted(temperature=temp, target=target),
        "fan_generic Tool_%s_partfan" % n: Dotted(speed=fan),
        "print_stats": Dotted(state=state),
        "save_variables": Dotted(variables=Dotted(pmode=pmode)),
        "AFC_extruder " + ext: Dotted(tool_unload_speed=25.0, tool_stn_unload=100.0),
        "gcode_macro " + MACRO: Dotted(tip_temp=200, fan_assist=fan_assist, active=0,
                                       heater="", prev_target=0, fan="", prev_fan=0),
    })


def run(params=None, **kw):
    return lines(render(CFG, MACRO, params or {}, base_printer(**kw)))


def idx(seq, pattern, start=0):
    """Index of the first line at or after `start` matching regex `pattern`, else None."""
    rx = re.compile(pattern)
    for i in range(start, len(seq)):
        if rx.search(seq[i]):
            return i
    return None


def in_order(seq, patterns):
    """True if every pattern matches a line, each after the previous match."""
    pos = 0
    for p in patterns:
        i = idx(seq, p, pos)
        if i is None:
            return False
        pos = i + 1
    return True


NUM = r"(\.0+)?\b"

print("_XPLORER_TIP_FORM")

# test_default_sequence
seq = run()
check("default: drop, wait, tip form, wait for moves, restore fan + temp, clear flag",
      in_order(seq, [
          r"^SET_GCODE_VARIABLE MACRO=_XPLORER_TIP_FORM VARIABLE=active VALUE=1$",
          r"^SET_FAN_SPEED FAN=Tool_1_partfan SPEED=0" + NUM,
          r"^SET_HEATER_TEMPERATURE HEATER=extruder1 TARGET=200" + NUM,
          r"^TEMPERATURE_WAIT SENSOR=extruder1 MINIMUM=198" + NUM + r" MAXIMUM=203" + NUM,
          r"^TEST_AFC_TIP_FORMING$",
          r"^M400$",
          r"^SET_FAN_SPEED FAN=Tool_1_partfan SPEED=0\.4\b",
          r"^SET_HEATER_TEMPERATURE HEATER=extruder1 TARGET=250" + NUM,
          r"^SET_GCODE_VARIABLE MACRO=_XPLORER_TIP_FORM VARIABLE=active VALUE=0$",
      ]), seq)
first_heat = idx(seq, r"^SET_HEATER_TEMPERATURE")
saved_prev = idx(seq, r"^SET_GCODE_VARIABLE MACRO=_XPLORER_TIP_FORM VARIABLE=prev_target VALUE=250" + NUM)
saved_heater = idx(seq, r"""^SET_GCODE_VARIABLE MACRO=_XPLORER_TIP_FORM VARIABLE=heater VALUE='"extruder1"'$""")
check("default: prev_target 250 saved before the first heater change",
      saved_prev is not None and first_heat is not None and saved_prev < first_heat, seq)
check("default: heater name saved before the first heater change",
      saved_heater is not None and first_heat is not None and saved_heater < first_heat, seq)
check("default: no extruder move of its own", idx(seq, r"^G1 .*E") is None, seq)

# test_quick_pull
seq = run({"QUICK_PULL": 1})
check("QUICK_PULL=1: hot 2 mm pull at tool_unload_speed after the wait, before the tip form",
      in_order(seq, [
          r"^TEMPERATURE_WAIT SENSOR=extruder1",
          r"^SAVE_GCODE_STATE",
          r"^M83$",
          r"^G1 E-2" + NUM + r" F1500" + NUM,
          r"^RESTORE_GCODE_STATE",
          r"^TEST_AFC_TIP_FORMING$",
      ]), seq)

# test_no_restore
seq = run({"RESTORE_TEMP": 0})
check("RESTORE_TEMP=0: heater left at the tip temp",
      idx(seq, r"^SET_HEATER_TEMPERATURE HEATER=extruder1 TARGET=250") is None, seq)
check("RESTORE_TEMP=0: fan still restored and flag still cleared",
      in_order(seq, [r"^TEST_AFC_TIP_FORMING$",
                     r"^SET_FAN_SPEED FAN=Tool_1_partfan SPEED=0\.4\b",
                     r"^SET_GCODE_VARIABLE MACRO=_XPLORER_TIP_FORM VARIABLE=active VALUE=0$"]),
      seq)

# test_temp_override
seq = run({"TEMP": 220})
check("TEMP=220: tip temp and wait band follow the override",
      in_order(seq, [r"^SET_HEATER_TEMPERATURE HEATER=extruder1 TARGET=220" + NUM,
                     r"^TEMPERATURE_WAIT SENSOR=extruder1 MINIMUM=218" + NUM + r" MAXIMUM=223" + NUM]),
      seq)

# test_fan_assist_cooling
seq = run(fan_assist=True)
check("fan assist, cooling from 250: fan full during the wait, off before the tip form",
      in_order(seq, [r"^SET_FAN_SPEED FAN=Tool_1_partfan SPEED=1" + NUM,
                     r"^TEMPERATURE_WAIT SENSOR=extruder1",
                     r"^SET_FAN_SPEED FAN=Tool_1_partfan SPEED=0" + NUM,
                     r"^TEST_AFC_TIP_FORMING$"]), seq)

# test_fan_assist_heating (Review Focus 1)
seq = run(fan_assist=True, temp=25.0, target=0.0)
check("fan assist, heating from cold: fan never at full",
      idx(seq, r"^SET_FAN_SPEED .*SPEED=1" + NUM) is None, seq)
check("fan assist, heating from cold: heater restored to off",
      idx(seq, r"^SET_HEATER_TEMPERATURE HEATER=extruder1 TARGET=0" + NUM,
          (idx(seq, r"^TEST_AFC_TIP_FORMING$") or 0)) is not None, seq)

# test_head0_fan
seq = run(ext="extruder")
check("head 0: uses Tool_0_partfan and heater `extruder`",
      in_order(seq, [r"^SET_FAN_SPEED FAN=Tool_0_partfan SPEED=0" + NUM,
                     r"^SET_HEATER_TEMPERATURE HEATER=extruder TARGET=200" + NUM]), seq)

# test_refuse_synced (review finding 1): refuse on the real sync state, not on pmode
for label, carriages in [("COPY_MODE01 (t1 in COPY)", {"dual_carriage t1": "COPY"}),
                         ("MIRROR_MODE0123 (gantry1 in MIRROR)", {"dual_carriage gantry1": "MIRROR"})]:
    check.raises("extruders synced, %s: refuses" % label,
                 lambda c=carriages: run(state="printing", pmode=3, carriages=c))
check.raises("extruders synced while idle: still refuses",
             lambda: run(state="standby", carriages={"dual_carriage t1": "COPY"}))
try:
    seq = run(state="printing", pmode=1)
    check("copy print not yet synced (PRINT_START's first lane swap): renders",
          idx(seq, r"^TEST_AFC_TIP_FORMING$") is not None, seq)
except RaisedError as e:
    check("copy print not yet synced (PRINT_START's first lane swap): renders", False, e)

# test_saves_fan_for_resume (review finding 2)
seq = run()
first_fan = idx(seq, r"^SET_FAN_SPEED")
saved_fan = idx(seq, r"""^SET_GCODE_VARIABLE MACRO=_XPLORER_TIP_FORM VARIABLE=fan VALUE='"Tool_1_partfan"'$""")
saved_prev_fan = idx(seq, r"^SET_GCODE_VARIABLE MACRO=_XPLORER_TIP_FORM VARIABLE=prev_fan VALUE=0\.4\b")
check("fan name and prior speed saved before the fan is touched",
      None not in (first_fan, saved_fan, saved_prev_fan) and max(saved_fan, saved_prev_fan) < first_fan, seq)

sys.exit(check.report())
