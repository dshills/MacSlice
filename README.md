# MacSlice

A native macOS slicer for FDM 3D printers. Swift, SwiftUI and Metal, with its own slicing engine and a built-in MCP server so an AI assistant can drive it. No third-party dependencies.

![Sliced tool paths in Preview, coloured by feature, with time and filament estimates](docs/screenshots/preview.jpg)

## Screenshots

| Prepare | Layer view |
| --- | --- |
| ![Four models on the Prusa MK3S bed in Prepare, with the transform panel and settings inspector](docs/screenshots/prepare.jpg) | ![Preview cut at layer 41, showing walls, infill and supports](docs/screenshots/layers.jpg) |
| Arrange models, pick printer, filament and process presets, and edit settings in the inspector. | Scrub through layers to see walls, infill and supports as they will print. |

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

Run the tests (246 across six suites):

```bash
cd Core && swift test
```

## Using the app

There is one window and no wizard. Drop an STL, OBJ or 3MF onto the viewport (or add a built-in shape from the toolbar), and it is sliced in the background. Change any setting and the preview updates.

- **Left:** objects on the plate, with move / rotate / scale / mirror, lay flat, duplicate and auto-arrange.
- **Centre:** Metal viewport. *Prepare* shows the models and highlights overhangs; *Preview* shows the toolpaths coloured by feature, speed, layer height, width or fan, with a layer slider and a playback scrubber.
- **Right:** printer, filament and process presets, then every setting grouped and searchable. Edited values get a blue dot and a one-click revert. *Advanced* reveals the expert options.
- **Export:** the share button writes G-code; the stats card shows time, filament, weight and cost (per filament when more than one is used).
- **Projects:** File ▸ Save writes a `.3mf` holding the models, transforms, settings, per-object options and paint. Other slicers open it as a plain 3MF.
- **Objects:** each object has a type (model, modifier, support blocker, support enforcer), a filament slot, and optional per-object overrides (walls, infill, seam, speeds, flow). A modifier changes the infill of whatever it overlaps.
- **Filaments:** *Add Filament* in the inspector adds a slot; assign objects to slots for multi-colour or multi-material prints.
- **Paint:** the brush in the toolbar (or View ▸ Paint Supports / Paint Seam) paints where supports must or must not go, and where the seam should or should not sit.
- **Calibration:** the Calibration menu sets up a temperature tower, pressure-advance tower, retraction test, max-flow tower, flow-rate tiles or first-layer patches, and explains how to read the result.
- **Send to printer:** set the print server in Settings ▸ Printer Connection (OctoPrint, PrusaLink or Klipper/Moonraker), then use the paper-plane button. The API key is kept in the Keychain.

## What the engine does

| Area | Features |
| --- | --- |
| Layers | Fixed or adaptive layer height, separate first layer, elephant-foot compensation that keeps thin features and sharp tips |
| Walls | Any wall count, inner/outer ordering, seam aligned / nearest / rear / random / sharpest corner, painted seams, fuzzy skin, thin walls and gap fill |
| Infill | Grid, lines, triangles, cubic, gyroid, honeycomb, concentric, with sparse infill joined along the walls into long anchored paths; monotonic or concentric top surfaces; ironing |
| Overhangs | Bridge detection with span-aligned direction, normal supports and tree supports, interface layers, build-plate-only option, painted and volume-based support enforcers / blockers |
| Adhesion | Skirt, brim, raft |
| Per object | Filament slot, setting overrides, modifier volumes |
| Multi-material | Any number of filament slots, tool order that minimises filament changes over the whole print, wipe tower with a set purge volume (a small prime only for manual swaps), per-filament temperature / pressure advance / retraction, custom tool-change G-code (`M600` for manual swaps on a single-extruder printer), warnings for mismatched bed temperatures and for a tower that dominates the print |
| Calibration | Temperature, pressure advance, retraction and flow sweeps by height |
| Modes | Spiral vase |
| Motion | Retraction, z-hop, retract only when crossing walls, nearest-neighbour path ordering, per-feature speeds and accelerations, volumetric flow limit, minimum layer time and fan control |
| Output | Marlin, Klipper and RepRapFirmware G-code, optional arc fitting (G2/G3), pressure advance, filament estimate, time estimate from a firmware-style motion planner (Marlin jerk or Klipper corner velocity), PrusaSlicer/Cura-style header comments |
| Profiles | 28 printers, 14 filaments, 14 process presets. The Original Prusa MK3S/MK3S+ profile, Prusament PLA/PETG and the three `@MK3S` process presets use the values from Prusa's own PrusaSlicer bundle |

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

`macslice presets` and `macslice settings` list the available ids and setting keys. `--arrange` lays several models out on the plate; `--json` prints the report as JSON. `--slots pla,petg` prints the Nth model from the Nth filament; `--project file.3mf` slices a saved project and `--save-project out.3mf` writes one.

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
- Thick bridge infill for the first solid layer over sparse infill. PrusaSlicer prints that layer heavier, which is most of why MacSlice uses about 2 % less filament on the MK3S cube and gear.
- Paint is per whole triangle, so a coarse mesh paints in large facets. There is no MCP tool for painting.
- Colour changes inside one object (painted multi-colour); filament slots are per object.
- Purge volumes per filament pair; one volume applies to every change.
- Bambu Lab network printing, and PrusaLink username/password (digest) login. Only API-key servers are supported.

Known inaccuracies:

- Sparse infill is placed on a grid fixed to the bed, not to the part, so the amount varies a little with where the part sits. Against PrusaSlicer on a 20 mm cube: gyroid, cubic, triangles and lines are within 4 %, grid is about 11 % lighter and honeycomb about a third lighter. Concentric sparse infill is not anchored to the walls.
- Solid fill in a strip a few lines wide is within 3 % of the modelled volume when the strip is square to the fill direction, and within about 6 % when it is turned.
- The time estimate leaves out the start and end G-code (about 12 s on the MK3S). Z and extruder jerk use the MK3S values for every Marlin printer, and Marlin printers other than the Prusa ones use a guessed jerk.
- With cooling slowdown active, layers are slowed proportionally until they meet the minimum layer time; PrusaSlicer caps the fastest moves instead, so the two give different times for small parts.

Things to check before a real print:

- Nothing here has been printed on real hardware, and network printing has only been run against mock servers built from the public API documentation.
- Printer profiles other than the Prusa MK3S were written from memory, not from vendor files, and their start and end G-code is generic. Only the motion limits of the other Prusa printers and the Sovol SV06 have been checked against PrusaSlicer's bundled profiles. Bambu Lab machines in particular expect their own start sequence.
- Arc fitting needs firmware support: `ARC_SUPPORT` in Marlin, `[gcode_arcs]` in Klipper.
- Automatic filament changes purge 140 mm³ each (`process.purgeVolume`), which makes the wipe tower the largest part of a small multi-material print; the slicer warns when it is more than half the filament. Manual `M600` swaps only prime 15 mm³ (`process.manualPurgeVolume`) but are estimated at 90 s each (`printer.manualFilamentChangeTime`).
- In a multi-material print the bed stays at the temperature of the filament that prints most of the first layer, with a warning when the filaments differ by more than 10 °C.
- A spiral vase has no seam; seam paint only places the single mark where the spiral starts.

## License

MIT. See [LICENSE](LICENSE).
