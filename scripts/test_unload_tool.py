#!/usr/bin/env python3
"""Assert UNLOAD_TOOL unloads a toolhead with a formed tip, and refuses when it shouldn't.

Manual unloads form the tip through _XPLORER_TIP_FORM (hot quick pull, AFC's
tip form at 200 C), then pull tool_stn_unload so the end clears the gears.
It must never run during a print, never unload T0 while its filament belongs
to a Box Turtle lane (only with AFC bypass on), never select a tool through a
gantry-moving Tool<n> macro on an unhomed machine, and must leave the heater
where it found it.

    ~/klippy-env/bin/python scripts/test_unload_tool.py
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from klipper_macro_harness import Checker, Dotted, RaisedError, lines, render  # noqa: E402

CFG = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    os.path.dirname(os.path.abspath(__file__)),
    "..", "config", "Macros", "filament_management.cfg")

check = Checker()
NUM = r"(\.0+)?\b"


def base_printer(active="extruder3", homed="xyz", state="standby", bypass=False,
                 sensor=True, target=0.0):
    p = Dotted({
        "print_stats": Dotted(state=state),
        "toolhead": Dotted(extruder=active, homed_axes=homed),
        "AFC": Dotted(bypass_state=bypass),
    })
    for n in range(4):
        ext = "extruder" if n == 0 else "extruder%d" % n
        p[ext] = Dotted(target=target, temperature=25.0)
        p["AFC_extruder " + ext] = Dotted(tool_start_status=sensor, tool_end_status=sensor,
                                          tool_stn_unload=100.0, tool_unload_speed=25.0)
        p["gcode_macro Tool%d" % n] = Dotted()
    return p


def run(params, **kw):
    return lines(render(CFG, "UNLOAD_TOOL", params, base_printer(**kw)))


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
    except Exception as e:  # a refusal or a render error both mean "did not render"
        check(name, False, "%s: %s" % (type(e).__name__, e))
        return []


def refuses(name, fn):
    """Pass only on the macro's own refusal (action_raise_error), not on a render error."""
    try:
        fn()
    except RaisedError:
        check(name, True)
        return
    except Exception as e:
        check(name, False, "%s: %s" % (type(e).__name__, e))
        return
    check(name, False, "no error raised")


print("UNLOAD_TOOL")

# test_sequence_other_tool_active
seq = renders("T1 from T3 renders", {"TOOL": 1})
check("T1 from T3: select, tip form hot, pull clear of the gears, restore heater, warn",
      in_order(seq, [
          r"^Tool1$",
          r"^SAVE_GCODE_STATE",
          r"^_XPLORER_TIP_FORM QUICK_PULL=1 RESTORE_TEMP=0$",
          r"^M83$",
          r"^G1 E-100" + NUM + r" F1500" + NUM,
          r"^M400$",
          r"^RESTORE_GCODE_STATE",
          r"^SET_HEATER_TEMPERATURE HEATER=extruder1 TARGET=0" + NUM,
          r"^RESPOND TYPE=error .*entry sensor",
      ]), seq)
t = idx(seq, r"^Tool1$")
s = idx(seq, r"^SAVE_GCODE_STATE")
check("T1 from T3: gcode state saved only after Tool1 (restore would undo its offsets)",
      t is not None and s is not None and s > t, seq)

# test_restores_previous_target
seq = renders("T1 at 245 renders", {"TOOL": 1}, target=245.0)
last_heat = [l for l in seq if l.startswith("SET_HEATER_TEMPERATURE")]
check("T1 at 245: heater put back to 245",
      bool(last_heat) and re.search(r"HEATER=extruder1 TARGET=245" + NUM, last_heat[-1]), last_heat)

# test_already_active_no_tool_macro (Review Focus 4)
seq = renders("T1 already active, unhomed: renders", {"TOOL": 1}, active="extruder1", homed="")
check("T1 already active: no Tool1 (no gantry move)", idx(seq, r"^Tool1$") is None, seq)
check("T1 already active: still forms the tip",
      idx(seq, r"^_XPLORER_TIP_FORM QUICK_PULL=1 RESTORE_TEMP=0$") is not None, seq)

# test_refuse_unhomed
refuses("T1 from T3 with X/Y unhomed: refuses", lambda: run({"TOOL": 1}, homed="z"))

# test_refuse_printing
refuses("printing: refuses", lambda: run({"TOOL": 1}, state="printing"))
refuses("paused: refuses", lambda: run({"TOOL": 1}, state="paused"))

# test_refuse_t0_without_bypass
refuses("T0 with its filament on a Box Turtle lane: refuses", lambda: run({"TOOL": 0}))
seq = renders("T0 in bypass renders", {"TOOL": 0}, bypass=True)
check("T0 in bypass: selects Tool0 and restores heater `extruder`",
      in_order(seq, [r"^Tool0$", r"^_XPLORER_TIP_FORM ", r"^SET_HEATER_TEMPERATURE HEATER=extruder TARGET="]),
      seq)

# test_refuse_empty_sensor
refuses("entry sensor empty: refuses", lambda: run({"TOOL": 1}, sensor=False))

# test_refuse_bad_tool (Review Focus 3)
refuses("TOOL=5: refuses", lambda: run({"TOOL": 5}))
refuses("no TOOL: refuses", lambda: run({}))
# review finding 3: |int turned these into 0, i.e. T0
for bad in ("T1", "abc", ""):
    refuses("TOOL=%r: refuses instead of meaning T0" % bad,
            lambda b=bad: run({"TOOL": b}, bypass=True))


def without_afc_extruder2():
    p = base_printer()
    del p["AFC_extruder extruder2"]
    return lines(render(CFG, "UNLOAD_TOOL", {"TOOL": 2}, p))


refuses("TOOL=2 with no [AFC_extruder extruder2]: refuses", without_afc_extruder2)

sys.exit(check.report())
