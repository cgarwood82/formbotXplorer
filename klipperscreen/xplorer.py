"""KlipperScreen add-on for the Formbot Xplorer with AFC.

AFC owns T0-T3 as lane maps (all four Box Turtle lanes feed extruder), and the
toolheads are selected with the Tool0-Tool3 macros. Stock KlipperScreen assumes
T<n> means "toolhead n", which breaks two things here:

1. Tool temperatures: KlipperScreen sends M104 T<n>. AFC overrides M104 and reads
   T as a lane, so setting T1-T3 heated T0. This sends SET_HEATER_TEMPERATURE for
   extruder<n> instead. Upstream PR pending: once KlipperScreen stops sending
   M104 T<n> on its own, this part steps aside.
2. Toolhead selection: the Extrude and Move panels send a bare T<n>, which AFC
   runs as a lane change (unload and load filament on T0). This sends Tool<n>
   instead whenever that macro exists.

Source: formbotXplorer repo, klipperscreen/addons/xplorer.py, symlinked into
~/KlipperScreen/addons/. Needs `enable_addons: True` under [main] in
KlipperScreen.conf.
"""

import logging
import re

from ks_includes.KlippyGcodes import KlippyGcodes

BARE_TOOL = re.compile(r"\s*T(\d+)\s*")


def fix_tool_temps():
    if not KlippyGcodes.set_ext_temp(0, 1).startswith("M104 T"):
        logging.info("xplorer add-on: KlipperScreen already names the heater, temp fix not needed")
        return
    original = KlippyGcodes.set_ext_temp

    def set_ext_temp(temp, tool=0):
        if tool is None:
            return original(temp, tool)
        return KlippyGcodes.set_heater_temp(f"extruder{tool}" if tool else "extruder", temp)

    KlippyGcodes.set_ext_temp = staticmethod(set_ext_temp)


def tool_macro(printer, number):
    wanted = f"gcode_macro tool{number}"
    for section in printer.get_config_section_list("gcode_macro "):
        if section.lower() == wanted:
            return section.split(" ", 1)[1]
    return None


def route_tool_selection(screen):
    original = screen._send_action

    def send_action(widget, method, params):
        script = params.get("script") if isinstance(params, dict) else None
        if method == "printer.gcode.script" and isinstance(script, str) and screen.printer:
            match = BARE_TOOL.fullmatch(script)
            macro = match and tool_macro(screen.printer, match.group(1))
            if macro:
                logging.info(f"xplorer add-on: sending {macro} instead of {script.strip()}")
                params = {**params, "script": macro}
        return original(widget, method, params)

    screen._send_action = send_action


def init(screen):
    fix_tool_temps()
    route_tool_selection(screen)
