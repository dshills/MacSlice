# MacSlice

A native macOS slicer for FDM 3D printers. Swift, SwiftUI and Metal, with its own slicing engine and a built-in MCP server so an AI assistant can drive it. No third-party dependencies.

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

Run the tests (83 across five suites):

```bash
cd Core && swift test
```

## Using the app

There is one window and no wizard. Drop an STL, OBJ or 3MF onto the viewport (or add a built-in shape from the toolbar), and it is sliced in the background. Change any setting and the preview updates.

- **Left:** objects on the plate, with move / rotate / scale / mirror, lay flat, duplicate and auto-arrange.
- **Centre:** Metal viewport. *Prepare* shows the models and highlights overhangs; *Preview* shows the toolpaths coloured by feature, speed, layer height, width or fan, with a layer slider and a playback scrubber.
- **Right:** printer, filament and process presets, then every setting grouped and searchable. Edited values get a blue dot and a one-click revert. *Advanced* reveals the expert options.
- **Export:** the share button writes G-code; the stats card shows time, filament, weight and cost.

## What the engine does

| Area | Features |
| --- | --- |
| Layers | Fixed or adaptive layer height, separate first layer, elephant-foot compensation |
| Walls | Any wall count, inner/outer ordering, seam aligned / nearest / rear / random / sharpest corner, fuzzy skin |
| Infill | Grid, lines, triangles, cubic, gyroid, honeycomb, concentric; monotonic or concentric top surfaces; ironing |
| Overhangs | Bridge detection with span-aligned direction, normal supports and tree supports, interface layers, build-plate-only option |
| Adhesion | Skirt, brim |
| Modes | Spiral vase |
| Motion | Retraction, z-hop, retract only when crossing walls, nearest-neighbour path ordering, per-feature speeds and accelerations, volumetric flow limit, minimum layer time and fan control |
| Output | Marlin, Klipper and RepRapFirmware G-code, pressure advance, time and filament estimate, PrusaSlicer/Cura-style header comments |
| Profiles | 27 printers, 12 filaments, 11 process presets |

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

22 tools: `get_project`, `list_presets`, `select_preset`, `list_settings`, `get_settings`, `set_settings`, `import_model`, `list_primitives`, `add_primitive`, `transform_object`, `duplicate_object`, `remove_object`, `clear_objects`, `arrange_objects`, `lay_flat`, `analyze_object`, `slice`, `get_slice_report`, `get_layer`, `export_gcode`, `get_gcode_excerpt`, `render_view` (returns a PNG of the model or the toolpaths).

The server status and these commands are also under the **AI** toolbar button and in Settings ▸ AI Integration.

## Command line

```bash
macslice slice model.stl -o model.gcode --printer bambu-a1 --filament pla --process std-020 --set process.infillPattern=gyroid
```

`macslice presets` and `macslice settings` list the available ids and setting keys. `--arrange` lays several models out on the plate; `--json` prints the report as JSON.

## Layout

```
Core/                 Swift package
  SliceKit            shared types: mesh, settings, toolpath, scene
  SliceIO             STL / OBJ / 3MF, primitives, mesh analysis, arranging
  SliceProfiles       printer, filament and process presets; settings schema
  SliceEngine         slicing pipeline and G-code writer
  SliceRender         Metal renderer and viewport
  SliceMCP            MCP server (stdio and HTTP) and tools
  macslice            command-line tool
App/                  SwiftUI application
project.yml           XcodeGen project definition
```

## Known gaps

Not implemented yet:

- Variable-width (Arachne) walls and thin-wall gap fill. Parts with features thinner than two line widths come out under-filled; a gear with fine teeth uses about 7 % less filament than PrusaSlicer.
- Multi-material / multi-extruder, wipe tower, raft.
- Paint-on seams and supports, modifier meshes, per-object settings.
- Arc fitting, input-shaping-aware time estimates.
- Sending prints over the network, and saving a project file. Settings persist between launches; the plate does not.

Things to check before a real print:

- Printer profiles (build volume, speeds, acceleration limits) were written from memory, not from vendor files.
- Start and end G-code is generic. Bambu Lab machines in particular expect their own start sequence, and nothing here has been printed on real hardware.
- The time estimate is a trapezoid model and runs optimistic compared with firmware.
