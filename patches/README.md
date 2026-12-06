# Local patches to third-party code on the printer

These run on the printer as uncommitted changes in other projects' checkouts.
An update through Moonraker either refuses (the repo shows as dirty) or wipes
them, so re-apply after updating: stash, fast-forward, pop, or `git apply`
the file here.

| Patch | Applies in | Base | Fixes |
|---|---|---|---|
| `afc-AFC_extruder-move_extruder-guards.patch` | `~/AFC-Klipper-Add-On` | DEV 85ee321 (v1.3.0-4) | Klipper crashes (`stepcompress`, `syncemitter`) when AFC borrows an extruder stepper that is active or synced to another extruder. An idle printer now moves the active standalone toolhead with a normal `G1 E`, so auto-load/unload of T1-T3 works; a busy one refuses. A refused move no longer marks the lane loaded, leaves `load_active` stuck, or leaves the nozzle hot. Includes AFC unit test updates (full suite passes) |
| `afc-AFC_led-guard-transmit-error.patch` | `~/AFC-Klipper-Add-On` | DEV 85ee321 (v1.3.0-4) | Klipper hangs after any MCU shutdown: an AFC LED update's send error escaped the reactor |
| `afc-AFC_extruder-cartesian-alloc-klipper-f7e0207c.patch` | `~/AFC-Klipper-Add-On` | DEV 85ee321 (v1.3.0-4) | Klipper v0.14.0-8 (f7e0207c) changed `cartesian_stepper_alloc` to take three coefficients. AFC fixed `AFC_stepper.py` but `AFC_extruder.py` still calls it the old way for standalone toolheads (T1-T3), so Klipper halts at connect with "expects 3 arguments, got 1". Uses AFC's own `_alloc_x_stepper_kinematics` helper |
| `nevermore-port-release-and-ready-timer.patch` | `~/nevermore-controller` | 6c627d9 | `failed to connect - timed out` on restart (serial port never closed; restarts from an error state never disconnected), and a startup crash on `Unknown heater 'heater_bed'` with Klipper v0.13.0-786 |

Upstream status (2026-12-06). Each bug was reproduced on current code before reporting:
- AFC cartesian-alloc and LED-guard bugs: issue drafts are in `~/afc-issue-drafts/` on the dev box.
  AFC's AI policy requires a human to read, edit and post them. The move guard goes up as a PR once
  those land.
- Nevermore: the disconnect fix is SanaaHamel/nevermore-controller#41 and the ready-timer fix is #42,
  both against `development`. The port-close part overlaps their open #32, so it was not sent.

AFC tracks `DEV` (Moonraker `primary_branch: DEV`). After updating AFC, re-apply all three AFC
patches with `git apply` and relink any new `extras/*.py` into `~/klipper/klippy/extras/`
(AFC's installer symlinks every file). Python changes need `sudo systemctl restart klipper`;
RESTART does not re-import modules.

KlipperScreen is not patched: its fixes are an add-on, `klipperscreen/xplorer.py`,
symlinked into `~/KlipperScreen/addons/` and enabled by `enable_addons: True` in
`KlipperScreen.conf`. The KlipperScreen checkout stays clean, so Moonraker updates it
normally. The add-on routes tool selection to the `Tool<n>` macros and sets tool
temperatures by heater name. The temperature part stops applying itself once upstream
KlipperScreen stops sending `M104 T<n>` (KlipperScreen/KlipperScreen#1823).
