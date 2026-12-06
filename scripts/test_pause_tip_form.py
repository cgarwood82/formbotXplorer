#!/usr/bin/env python3
"""Assert a pause during a tip form resumes at the print temp, not the tip temp.

_XPLORER_TIP_FORM drops the nozzle to 200 C mid-swap. If AFC errors inside it,
CHANGE_TOOL pauses the print, and PAUSE would save that 200 as the temp RESUME
restores, so the rest of the print would run at 200. The wrapper keeps the
print temp in `prev_target` with `active` set while it runs; PAUSE must use it
for that heater only, and RESUME / PRINT_START must clear a flag a failed
wrapper left behind, so a later, unrelated pause isn't fed a stale temp.

    ~/klippy-env/bin/python scripts/test_pause_tip_form.py
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from klipper_macro_harness import Checker, Dotted, lines, render  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
OVERRIDES = os.path.join(HERE, "..", "config", "01__User_Custom__CFG", "overrides.cfg")
PRINT_CONTROL = os.path.join(HERE, "..", "config", "Macros", "print_control.cfg")

check = Checker()
CLEAR = r"^SET_GCODE_VARIABLE MACRO=_XPLORER_TIP_FORM VARIABLE=active VALUE=0$"


def heads(targets):
    return {e: Dotted(target=t, temperature=t) for e, t in targets.items()}


def pause_printer(active, heater, prev_target, targets):
    p = Dotted(
        pause_resume=Dotted(is_paused=0),
        gcode_move=Dotted(position=Dotted(z=20.0)),
        toolhead=Dotted(axis_maximum=Dotted(z=393.0), extruder="extruder"),
    )
    p["gcode_macro _XPLORER_VARIABLES"] = Dotted(tmpout=43200)
    p["gcode_macro _XPLORER_TIP_FORM"] = Dotted(active=active, heater=heater,
                                                prev_target=prev_target, tip_temp=200)
    p.update(heads(targets))
    return p


def saved(seq, var):
    """The value PAUSE stores in RESUME's `var`, as a float, else None."""
    for l in seq:
        m = re.match(r"^SET_GCODE_VARIABLE MACRO=RESUME VARIABLE=%s VALUE=([0-9.]+)$" % var, l)
        if m:
            return float(m.group(1))
    return None


def pause(**kw):
    return lines(render(OVERRIDES, "PAUSE", {}, pause_printer(**kw)))


TARGETS = {"extruder": 200.0, "extruder1": 240.0, "extruder2": 0.0, "extruder3": 0.0}

print("PAUSE / RESUME around _XPLORER_TIP_FORM")

seq = pause(active=1, heater="extruder", prev_target=250.0, targets=TARGETS)
check("pause mid tip form on head 0: RESUME gets the print temp 250, not 200",
      saved(seq, "etemp") == 250.0, saved(seq, "etemp"))
check("pause mid tip form on head 0: extruder1 keeps its own live target 240",
      saved(seq, "e1temp") == 240.0, saved(seq, "e1temp"))

seq = pause(active=1, heater="extruder1", prev_target=255.0,
            targets={"extruder": 230.0, "extruder1": 200.0, "extruder2": 0.0, "extruder3": 0.0})
check("pause mid tip form on extruder1: e1temp is 255, etemp stays 230",
      saved(seq, "e1temp") == 255.0 and saved(seq, "etemp") == 230.0,
      (saved(seq, "etemp"), saved(seq, "e1temp")))

seq = pause(active=0, heater="extruder", prev_target=250.0,
            targets={"extruder": 230.0, "extruder1": 0.0, "extruder2": 0.0, "extruder3": 0.0})
check("no tip form running: PAUSE saves the live target 230 even with a stale prev_target",
      saved(seq, "etemp") == 230.0, saved(seq, "etemp"))

# RESUME clears the flag (Review Focus 2)
rp = Dotted(
    pause_resume=Dotted(is_paused=1),
    configfile=Dotted(settings={"idle_timeout": Dotted(timeout=3600),
                                "extruder": Dotted(min_extrude_temp=180)}),
    toolhead=Dotted(extruder="extruder"),
)
rp.update(heads({"extruder": 250.0, "extruder1": 0.0, "extruder2": 0.0, "extruder3": 0.0}))
RESUME_VARS = dict(zhop=10, etemp=250.0, e1temp=0, e2temp=0, e3temp=0)


def resume(active, fan="Tool_0_partfan", prev_fan=0.6):
    rp["gcode_macro _XPLORER_TIP_FORM"] = Dotted(active=active, heater="extruder",
                                                 prev_target=250.0, fan=fan, prev_fan=prev_fan)
    return lines(render(OVERRIDES, "RESUME", {}, rp, variables=RESUME_VARS))


seq = resume(active=0)
check("RESUME clears the tip-form flag", any(re.match(CLEAR, l) for l in seq), seq)
check("RESUME after a normal pause leaves the part fans alone",
      not any(l.startswith("SET_FAN_SPEED") for l in seq), seq)

# review finding 2: an aborted tip form left that head's part fan at 0
seq = resume(active=1)
fan_at = next((i for i, l in enumerate(seq)
               if re.match(r"^SET_FAN_SPEED FAN=Tool_0_partfan SPEED=0\.6\b", l)), None)
clear_at = next((i for i, l in enumerate(seq) if re.match(CLEAR, l)), None)
check("RESUME after a pause inside the tip form puts that part fan back to 0.6",
      fan_at is not None and clear_at is not None and fan_at < clear_at, seq)

# PRINT_START clears the flag before anything else happens (Review Focus 2)
pp = Dotted(
    save_variables=Dotted(variables=Dotted(tprobe=170, park_safe_dist=80, bed_soak_min=0)),
    toolhead=Dotted(homed_axes="xyz", extruder="extruder", position=[0.0, 0.0, 10.0, 0.0]),
    configfile=Dotted(settings={
        "carriage gantry0": Dotted(position_max=392.0, position_min=77.5),
        "dual_carriage gantry1": Dotted(position_max=392.0, position_min=-1.0),
    }),
    exclude_object=Dotted(objects=[]),
    print_stats=Dotted(state="printing"),
    skew_correction=Dotted(current_profile_name="gantry0"),
)
seq = lines(render(PRINT_CONTROL, "PRINT_START",
                   dict(BED=80, EXTRUDER=250, INITIAL_TOOL=0, MIN_Y=185.0, MAX_Y=329.0), pp))
clear = next((i for i, l in enumerate(seq) if re.match(CLEAR, l)), None)
home = next((i for i, l in enumerate(seq) if l.startswith("G28")), None)
check("PRINT_START clears the tip-form flag before homing",
      clear is not None and home is not None and clear < home, (clear, home))

sys.exit(check.report())
