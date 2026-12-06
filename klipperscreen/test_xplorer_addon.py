"""Exercise the xplorer add-on against a KlipperScreen checkout (path in KS_DIR)."""
import importlib.util
import os
import sys
import unittest
from unittest.mock import MagicMock

KS_DIR = os.environ["KS_DIR"]
ADDON = os.path.join(os.path.dirname(os.path.abspath(__file__)), "xplorer.py")
sys.path.insert(0, KS_DIR)

# Keep the modules imported (no patch.dict): the add-on must patch the same
# KlippyGcodes class the rest of KlipperScreen uses.
sys.modules.setdefault("gi", MagicMock())
sys.modules.setdefault("gi.repository", MagicMock())
from ks_includes.KlippyGcodes import KlippyGcodes  # noqa: E402
from ks_includes.printer import Printer  # noqa: E402

ORIGINAL = KlippyGcodes.__dict__["set_ext_temp"]


def old_set_ext_temp(temp, tool=0):
    if tool is None:
        return f"M104 S{temp}"
    return f"M104 T{tool} S{temp}"


def load_addon():
    spec = importlib.util.spec_from_file_location("xplorer_addon", ADDON)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def make_printer(sections):
    printer = Printer(state_cb=None, state_callbacks={})
    printer.reinit({"software_version": "test"}, {"configfile": {"config": {s: {} for s in sections}}})
    return printer


class FakeScreen:
    def __init__(self, printer):
        self.printer = printer
        self.sent = []

    def _send_action(self, widget, method, params):
        self.sent.append((method, params))


XPLORER = ["extruder", "extruder1", "extruder2", "extruder3"] + [
    f"gcode_macro {m}" for m in ("Tool0", "Tool1", "Tool2", "Tool3", "PID_Tool2", "Brush_Tool2")
]


class AddonTest(unittest.TestCase):
    def tearDown(self):
        KlippyGcodes.set_ext_temp = ORIGINAL

    def test_temp_fix_applies_on_old_klipperscreen(self):
        KlippyGcodes.set_ext_temp = staticmethod(old_set_ext_temp)
        load_addon().init(FakeScreen(make_printer(XPLORER)))
        self.assertEqual(
            KlippyGcodes.set_ext_temp(250, 2), 'SET_HEATER_TEMPERATURE heater="extruder2" target=250'
        )
        self.assertEqual(
            KlippyGcodes.set_ext_temp(250, 0), 'SET_HEATER_TEMPERATURE heater="extruder" target=250'
        )
        self.assertEqual(KlippyGcodes.set_ext_temp(250, None), "M104 S250")

    def test_temp_fix_steps_aside_once_upstream_is_fixed(self):
        fixed = staticmethod(lambda temp, tool=0: f"SET_HEATER_TEMPERATURE heater=x target={temp}")
        KlippyGcodes.set_ext_temp = fixed
        load_addon().init(FakeScreen(make_printer(XPLORER)))
        self.assertIs(KlippyGcodes.__dict__["set_ext_temp"], fixed)

    def test_bare_t_becomes_tool_macro(self):
        screen = FakeScreen(make_printer(XPLORER))
        load_addon().init(screen)
        screen._send_action(None, "printer.gcode.script", {"script": "T2"})
        screen._send_action(None, "printer.gcode.script", {"script": "T0"})
        self.assertEqual([p["script"] for _, p in screen.sent], ["Tool2", "Tool0"])

    def test_other_scripts_pass_through(self):
        screen = FakeScreen(make_printer(XPLORER))
        load_addon().init(screen)
        for script in ("G28", "T2 S1", "CHANGE_TOOL LANE=lane3", "T7", "M104 T1 S200"):
            screen._send_action(None, "printer.gcode.script", {"script": script})
        screen._send_action(None, "printer.print.start", {"filename": "T2"})
        self.assertEqual(
            [p.get("script", p.get("filename")) for _, p in screen.sent],
            ["G28", "T2 S1", "CHANGE_TOOL LANE=lane3", "T7", "M104 T1 S200", "T2"],
        )

    def test_without_tool_macros_t_is_untouched(self):
        screen = FakeScreen(make_printer(["extruder", "extruder1"]))
        load_addon().init(screen)
        screen._send_action(None, "printer.gcode.script", {"script": "T1"})
        self.assertEqual(screen.sent[0][1]["script"], "T1")

    def test_before_printer_connects(self):
        screen = FakeScreen(None)
        load_addon().init(screen)
        screen._send_action(None, "printer.gcode.script", {"script": "T1"})
        self.assertEqual(screen.sent[0][1]["script"], "T1")


if __name__ == "__main__":
    unittest.main()
