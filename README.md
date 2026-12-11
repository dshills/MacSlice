# MacSlice

A native macOS slicer for FDM 3D printers. Swift, SwiftUI and Metal, with its own slicing engine and a built-in MCP server so an AI assistant can drive it. No third-party dependencies.

![Sliced tool paths in Preview, coloured by feature, with time and filament estimates](docs/screenshots/preview.jpg)

## Screenshots

| Prepare | Layer view |
| --- | --- |
| ![Four models on the Prusa MK3S bed in Prepare, with the plate ledger, transform values and object options on the left](docs/screenshots/prepare.jpg) | ![Preview cut at layer 40, showing walls, infill and supports](docs/screenshots/layers.jpg) |
| Arrange models, pick printer, filament and process presets, and edit every value in the ledger on the left. | Scrub through layers to see walls, infill and supports as they will print. |

**Paint-on supports.** Brush on where supports must go (blue) or must not go (red). The same tool paints seam positions.

![Paint Supports tool with enforce strokes in blue and block strokes in red](docs/screenshots/paint-supports.jpg)

## Build and run

Requires Xcode 16+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
xcodegen generate
```

```bash
xcodebuild -project MacSlice.xcodeproj -scheme MacSlice -configuration Release -derivedDataPath build build
```

```bash
open build/Build/Products/Release/MacSlice.app
```

Launch arguments: `--demo` loads a sample cube, `--autoslice` slices on launch.

Run the engine tests (410 across six suites):

```bash
cd Core && swift test
```

Run the app tests (110: the ledger's logic, custom presets, the app state behind it, and the ledger views laid out off screen):

```bash
xcodebuild -project MacSlice.xcodeproj -scheme MacSlice -derivedDataPath build test
```

The app tests never launch MacSlice. They build the app's sources into the test bundle, give each test preferences that exist only in memory, and lay views out in a window that is never shown, so they can run while you work and leave your saved settings alone.

## Using the app

There is one window and no wizard. Drop an STL, OBJ or 3MF onto the viewport (or add a built-in shape from the toolbar), and it is sliced in the background. Change any setting and the preview updates.

The window follows the Lathe design language it shares with its companion app MacCad: a ledger on the left at about a third of the width, and a full-bleed viewport on the right. The rules are written down in the [style guide](docs/STYLE_GUIDE.md).

- **Ledger (left):** the numbered list of objects on the plate, then the printer, filament and process presets, then one of four tabs — *Object* (move / rotate / scale / mirror, type, per-object overrides), *Process*, *Filament* and *Printer* (every setting, grouped and searchable). In Preview the list becomes the toolpath legend and the first tab becomes the print summary. The card at the bottom always shows the state of the slice: time, filament, and whether anything needs attention.
- **Values:** numbers are pills, cyan for lengths and amber for angles, counts, speeds and temperatures. Drag a pill sideways to change it (⌥ for fine steps, ⇧ for coarse ones), or click it and type a value or a sum such as `20/3`. Edited values get a dot and a one-click revert. *Advanced* reveals the expert options.
- **Viewport (right):** Metal. *Prepare* shows the models and highlights overhangs; *Preview* shows the toolpaths coloured by feature, speed, layer height, width or fan, with a layer slider and a transport bar that plays the print back against its clock.
- **Export:** the share button, the print summary and the transport bar all write G-code; the summary shows time, filament, weight and cost (per filament when more than one is used).
- **Projects:** File ▸ Save writes a `.3mf` holding the models, transforms, settings, per-object options and paint. Other slicers open it as a plain 3MF.
- **Objects:** each object has a type (model, modifier, support blocker, support enforcer), a filament slot, and optional per-object overrides (walls, infill, seam, speeds, flow). A modifier changes the infill of whatever it overlaps.
- **Filaments:** *Add Filament* in the ledger adds a slot; assign objects to slots for multi-colour or multi-material prints.
- **Your own presets:** set a printer, filament or process up the way you want it (start from one of the generic printers if yours is not listed), then choose *Save as New Printer…*, *Save as New Filament…* or *Save as New Process…* at the bottom of its menu in the ledger. A custom preset's menu also offers *Save Changes*, *Rename* and *Delete*. Deleting one never changes a plate or project that uses it: they keep its values.
- **Paint:** the brush in the toolbar (or View ▸ Paint Supports / Paint Seam) paints where supports must or must not go, and where the seam should or should not sit.
- **Calibration:** the Calibration menu sets up a temperature tower, pressure-advance tower, retraction test, max-flow tower, flow-rate tiles or first-layer patches, and explains how to read the result.
- **Send to printer:** set the print server in Settings ▸ Printer Connection (OctoPrint, PrusaLink or Klipper/Moonraker), then use the paper-plane button. The API key is kept in the Keychain.

## What the engine does

| Area | Features |
| --- | --- |
| Layers | Fixed or adaptive layer height, separate first layer, elephant-foot compensation that keeps thin features and sharp tips |
| Walls | Any wall count, inner/outer ordering, seam aligned / nearest / rear / random / sharpest corner, painted seams, fuzzy skin, thin walls and gap fill |
| Infill | Grid, lines, triangles, cubic, gyroid, honeycomb, concentric, with sparse infill laid out from the centre of each model and joined along the walls into long anchored paths; bridge infill for the first solid layer over sparse infill; solid fill fitted to a whole number of lines; small infill areas filled solid (`process.solidInfillBelowArea`) and solid bands where the walls of nearby layers sit over infill (`process.ensureVerticalShells`); monotonic or concentric top surfaces; ironing |
| Overhangs | Bridge detection with span-aligned direction, normal supports and tree supports, interface layers, build-plate-only option, painted and volume-based support enforcers / blockers |
| Adhesion | Skirt, brim, raft |
| Per object | Filament slot, setting overrides, modifier volumes |
| Multi-material | Any number of filament slots, tool order that minimises filament changes over the whole print, wipe tower with a set purge volume (a small prime only for manual swaps), per-filament temperature / pressure advance / retraction, custom tool-change G-code (`M600` for manual swaps on a single-extruder printer), warnings for mismatched bed temperatures and for a tower that dominates the print |
| Calibration | Temperature, pressure advance, retraction and flow sweeps by height |
| Modes | Spiral vase |
| Motion | Retraction, z-hop, retract only when crossing walls, nearest-neighbour path ordering, per-feature speeds and accelerations, volumetric flow limit, minimum layer time and fan control |
| Output | Marlin, Klipper and RepRapFirmware G-code, optional arc fitting (G2/G3), pressure advance, filament estimate, time estimate from a firmware-style motion planner (Marlin jerk or Klipper corner velocity, start and end G-code included), cooling that caps the fastest moves first on short layers and ramps the fan with layer time, PrusaSlicer/Cura-style header comments |
| Profiles | 28 printers, 14 filaments, 14 process presets. The Original Prusa MK3S/MK3S+ profile, Prusament PLA/PETG and the three `@MK3S` process presets use the values from Prusa's own PrusaSlicer bundle. Projects and the app's saved settings store each profile as its preset plus the values you changed, so later corrections to a preset reach saved work. A printer, filament or process can be saved under a name of your own from its menu in the ledger, edits (and a filament's colour) included; custom presets are listed first in the menu, can be renamed, updated and deleted, and are kept between launches. |

Speed on an M4 Pro (release build): a 20 mm cube slices in about 10 ms; a 1-million-triangle, 50 MB STL loads, slices and writes 13.7 MB of G-code in about 0.6 s.

## AI integration (MCP)

The app runs an MCP server on localhost while it is open. Anything the assistant does shows up live in the window.

```bash
claude mcp add --transport http macslice http://127.0.0.1:47821/mcp
```

For headless use, the bundled CLI speaks MCP over stdio:

```bash
claude mcp add macslice -- "$PWD/build/Build/Products/Release/MacSlice.app/Contents/Helpers/macslice" mcp
```

28 tools: `get_project`, `list_presets`, `select_preset`, `list_settings`, `get_settings`, `set_settings`, `import_model`, `list_primitives`, `add_primitive`, `transform_object`, `duplicate_object`, `remove_object`, `clear_objects`, `arrange_objects`, `lay_flat`, `analyze_object`, `slice`, `get_slice_report`, `get_layer`, `export_gcode`, `get_gcode_excerpt`, `render_view` (returns a PNG of the model or the toolpaths), `set_object_properties` (type, filament slot, overrides), `set_filament_slots`, `list_calibrations`, `run_calibration`, `save_project`, `open_project`.

The server status and these commands are also under the **AI** toolbar button and in Settings ▸ AI Integration.

## Command line

```bash
macslice slice model.stl -o model.gcode --printer bambu-a1 --filament pla --process std-020 --set process.infillPattern=gyroid
```

`macslice presets` and `macslice settings` list the available ids and setting keys; presets saved in the app are listed too, under their `custom-…` ids. `--arrange` lays several models out on the plate; `--json` prints the report as JSON. `--slots pla,petg` prints the Nth model from the Nth filament; `--project file.3mf` slices a saved project and `--save-project out.3mf` writes one.

```bash
macslice calibrate temperature_tower -o tower.gcode --printer prusa-mk3s --filament prusament-pla
```

`macslice calibrate list` shows the available tests.

## Layout

```
Core/                 Swift package
  SliceKit            shared types: mesh, settings, toolpath, scene
  SliceIO             STL / OBJ / 3MF, project files, primitives, calibration models, mesh analysis, arranging
  SliceProfiles       printer, filament and process presets; settings schema
  SliceEngine         slicing pipeline and G-code writer
  SliceRender         Metal renderer and viewport
  SliceNet            upload to OctoPrint, PrusaLink and Moonraker; Keychain storage
  SliceMCP            MCP server (stdio and HTTP) and tools
  macslice            command-line tool
App/                  SwiftUI application
project.yml           XcodeGen project definition
```

## Known gaps

Not implemented:

- True variable-width (Arachne) walls. Thin features get single gap-fill lines of matching width, not walls that vary along their length.
- Paint is per whole triangle, so a coarse mesh paints in large facets. There is no MCP tool for painting.
- Colour changes inside one object (painted multi-colour); filament slots are per object.
- Purge volumes per filament pair; one volume applies to every change.
- Bambu Lab network printing, and PrusaLink username/password (digest) login. Only API-key servers are supported.

Known inaccuracies:

- Against PrusaSlicer with Prusa's own MK3S values, filament use is within 0.5 % for a 20 mm cube, a gear, a torus and a twisted vase, and 2 % under for the overhang test, where PrusaSlicer bridges one whole layer and makes another a top surface. Sparse infill alone is within 3 % for every pattern on the cube, the gear and five test boxes.
- The three `@MK3S` process presets leave small infill areas sparse, as Prusa's profiles do; every other preset fills areas under 70 mm² solid, which is PrusaSlicer's default.
- Honeycomb cells are centred on the model where PrusaSlicer's are offset.
- The time estimate counts motion and dwells in the start and end G-code, but not heating, homing or bed levelling. Arcs are timed as the segments stock firmware cuts them into (Marlin 2, Prusa MK3 and Klipper rules, in every plane the firmware supports).
- Cooling slowdown follows PrusaSlicer's rule and reproduces its layer times and speeds on PrusaSlicer's own paths. With several filaments on one layer the order they are settled in is MacSlice's own choice, and there is no equivalent of PrusaSlicer's "fan always on" switch: the fan runs at the filament's fan speed on long layers.
- The solid bands under sloped walls make a large curved part slice more slowly (a 164 mm torus of a million triangles goes from about 0.7 s to about 1.0 s).
- The Klipper estimate follows Klipper's look-ahead as published and agrees with an independent reference of it, but has not been compared with a real printer; the corner velocity (`printer.squareCornerVelocity`) and the Z and extruder limits in a printer's own `printer.cfg` are what count there.

Things to check before a real print:

- Nothing here has been printed on real hardware, and network printing has only been run against mock servers built from the public API documentation.
- Bed size, retraction and motion limits for every printer come from published profiles: PrusaSlicer's bundle for Prusa and the Sovol SV06, Voron's own `printer.cfg` files for the Vorons, stock Marlin for the generic Marlin and delta profiles, and OrcaSlicer's profiles for the rest. Where a preset's speed or acceleration cap is lower than the vendor's, that is deliberate.
- Start and end G-code for printers other than the Prusa range is MacSlice's own plain sequence, not the vendor's:
  - Bambu Lab machines expect their own start routine, which is not reproduced.
  - Creality K1 / K1 Max, Sovol SV08 and Qidi X-Plus 4 normally start through the vendor's `START_PRINT` / `PRINT_START` macros (Qidi's also sets the chamber); MacSlice sends plain commands.
  - Anycubic Kobra 3 and Elegoo Centauri Carbon use vendor-specific commands; whether their firmware accepts `BED_MESH_CALIBRATE` has not been checked.
  - Ender-3 V3 SE and KE, Kobra 2, Neptune 4 Pro and SV06: MacSlice probes the bed on every print where the vendor profile does not, or probes differently.
  - A stock Voron 2.4 or Trident config has no `[bed_mesh]`; Klipper answers the mesh line with "Unknown command" and carries on.
- Five printers have parts of the plate that cannot be printed on (Bambu P1S / X1C, Centauri Carbon, Kobra 3, Qidi X-Plus 4), taken from OrcaSlicer's `bed_exclude_area` and editable as `printer.unprintableAreas`. They are drawn hatched on the bed. Auto-arrange, the skirt, the purge line and the wipe tower keep clear of them; a part, brim, raft or support that reaches into one is printed where you put it, with a warning. Travel moves may cross them: the vendor data says nothing about travel.
- Arc fitting needs firmware support: `ARC_SUPPORT` in Marlin, `[gcode_arcs]` in Klipper. Stock Voron configs do not enable it.
- A project or settings saved by an earlier build is brought up to the current presets when opened: a value that matches what an earlier build shipped for that preset follows the preset, anything else is kept as your change.
- Automatic filament changes purge 140 mm³ each (`process.purgeVolume`), which makes the wipe tower the largest part of a small multi-material print; the slicer warns when it is more than half the filament. Manual `M600` swaps only prime 15 mm³ (`process.manualPurgeVolume`) but are estimated at 90 s each (`printer.manualFilamentChangeTime`).
- In a multi-material print the bed stays at the temperature of the filament that prints most of the first layer, with a warning when the filaments differ by more than 10 °C.
- A spiral vase has no seam; seam paint only places the single mark where the spiral starts.

## License

MIT. See [LICENSE](LICENSE).
