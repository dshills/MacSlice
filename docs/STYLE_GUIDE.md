# MacSlice style guide

MacSlice uses the **Lathe** design language, the same one its companion app MacCad is built on. This guide records how MacSlice applies it, so new screens and controls look like they belong. Where this guide and the code disagree, the code in [`Lathe.swift`](../App/Sources/Views/Lathe.swift) wins — fix the guide.

![Prepare mode: ledger on the left, viewport on the right](screenshots/prepare.jpg)

## Principles

1. **One window, two panes.** A ledger on the left states what will be printed; a viewport on the right shows it. Nothing else is permanent.
2. **The ledger is the document.** Every value that affects the print is readable and editable in the ledger, as a numbered line or a labelled row. The viewport never holds a setting.
3. **Numbers are objects you can grab.** A value is a pill: drag it to change it, click it to type. No steppers, no separate unit labels, no sliders for plain numbers.
4. **Colour carries meaning, not decoration.** Cyan is a length. Amber is anything else you can count or dial. Green is ready. Rose is wrong. Everything else is slate or ink.
5. **The viewport floats only what it needs.** Camera dock, layer slider, transport bar, a tool panel while a tool is active. Each is a glass pill; none is a card full of text.
6. **Status is always on screen.** The health card at the foot of the ledger always says whether the plate can be printed and what it will cost.

## Layout

| Region | Rule |
| --- | --- |
| Window | Single window, unified toolbar, title bar and chrome in `Lathe.window` with a line separator. |
| Toolbar | System toolbar. Ledger toggle and add buttons leading, object actions next, the *Prepare / Preview* segmented control centred, AI status, **Slice** and export trailing. |
| Ledger | Left pane, `Lathe.ledger`. Minimum 300 pt, ideal 31 % and maximum 32 % of the window width. Hidden with View ▸ Show Ledger (⌃⌘S). |
| Viewport | Right pane, full bleed, minimum 420 pt. A radial wash, lighter at the centre. |

The ledger stacks, top to bottom:

1. **Top list** — *Plate Ledger* (objects) in Prepare, *Toolpath Ledger* (feature legend) in Preview. It is as tall as its lines, up to 36 % of the pane, then scrolls.
2. **Profile** — printer, filament slots, process. Collapsible.
3. **Tabs** — a system segmented control: *Object* / *Process* / *Filament* / *Printer*. In Preview with a result the first tab is *Print*. Selecting an object in Prepare switches to *Object*; clearing the selection returns to the last settings tab.
4. **Tab content** — scrolls independently.
5. **Health card** — pinned to the bottom, always visible.

Sections are separated by a 1 pt `Hairline`, never by boxes or cards. Standard insets: 12 pt horizontal for section content, 10 pt for list lines, 10 pt above a header.

## Colour

All colours are dynamic and defined once in `Lathe`. Never use `.orange`, `.red`, `.green`, `.blue` or `Color.accentColor` directly.

### Surfaces

| Token | Dark ("Architectural Slate") | Light ("Swiss Drafting Paper") | Use |
| --- | --- | --- | --- |
| `window` | `#16191F` | `#F6F7F9` | Title bar, toolbar, health card, inline editors, search field |
| `ledger` | `#1B1F27` | `#F2F4F7` | Ledger pane |
| `viewportCentre` | `#1B2029` | `#FAFBFD` | Centre of the viewport wash |
| `viewportEdge` | `#12151B` | `#EEF1F5` | Edge of the viewport wash |
| `glass` | `#1C212A` at 78 % | `#FFFFFF` at 82 % | Fill of floating pills, over a blur |
| `hairline` | white at 8 % | `#0F172A` at 9 % | Pane and row dividers |
| `pillEdge` | white at 12 % | `#0F172A` at 12 % | Stroke of floating pills |

### Text

| Token | Dark | Light | Use |
| --- | --- | --- | --- |
| `ink` | `#F1F5F9` | `#0F172A` | Names, values, body text |
| `secondary` | `#8B97AA` | `#5B677A` | Section headers, row labels, units, captions |
| `faint` | `secondary` at 62 % | `secondary` at 66 % | Line numbers, hints, disabled or hidden items |

### Accents

| Token | Dark | Light | Meaning |
| --- | --- | --- | --- |
| `linear` | `#38BDF8` | `#2563EB` | Lengths (mm, mm², mm³, m), selection, the active control, links, the app accent |
| `angular` | `#F59E0B` | `#A65305` | Angles, counts, percentages, speeds, temperatures; "needs attention" |
| `safe` | `#22C55E` | `#15803D` | Sliced and current, connected, valid |
| `removed` | `#F43F5E` | `#BE123C` | Errors, out of bounds, destructive actions |
| `onAccent` | `#08131F` | `#FFFFFF` | Text on a solid accent fill |

Pick a value's tint with `Lathe.tint(forUnit:)`; do not choose by hand. The light variants of `angular`, `safe` and `removed` are the darker, text-legible ones MacCad uses rather than the brighter ones in the original Lathe sheet, because in the ledger these colours are mostly text.

Tinted fills use the accent at low opacity: 10 % at rest, 18 % on hover, 26 % while scrubbing for pills; 14 % for a selected line; 8 % (18 % pressed) for quiet buttons.

## Typography

System font throughout; monospaced for anything that is a number, a code or a read-out.

| Token | Spec | Use |
| --- | --- | --- |
| `sectionFont` | 11 pt semibold, capitals, +0.66 pt tracking | Ledger section headers |
| `rowFont` | 12 pt | Row labels, names |
| `monoFont` | 12 pt mono | Line numbers, sizes, summary values |
| `pillFont` | 11.5 pt semibold mono, monospaced digits | Pill values |
| `captionMono` | 11 pt mono | Health card, transport clock, small read-outs |
| Viewport caption | 10.5 pt medium mono, capitals, +0.6 pt tracking | The caption in the viewport's top-left corner |

The only large type in the app is the print time in the *Print* tab. Warnings come directly under it, before the figures, so they are never below the fold. Write labels in sentence case; capitals come from the header and caption components, never from the source string.

## Components

Reach for these before writing a new view. All are in `Lathe.swift` unless noted.

### `LedgerHeader`

Section title in capitals, `secondary`. Optional SF Symbol, optional collapse chevron, optional trailing control (an add menu, a picker). Minimum height 20 pt.

### Numbered lines — `LedgerLineNumber`

Lists in the top of the ledger are numbered `01`, `02`, … in `faint` mono, right-aligned in a 20 pt gutter. A line is 27 pt tall (objects) or 22–23 pt (features). Selected: `linear` at 14 % with a 2 pt `linear` bar on the leading edge. Hover: `ink` at 4 %. Click selects, ⌘-click toggles, ⇧-click extends, ↑/↓ move, double-click renames.

### Value pill — `NumberField` (`Components.swift`), `ValuePill`

The one way to show a number.

- 21 pt tall, radius 6, 6 pt horizontal padding, `pillFont` in the tint colour on the tint at 10 %.
- The unit sits inside the pill after the number (`0.2 mm`, `15%`, `215 °C`).
- **Scrub:** drag sideways; every 6 pt of travel is one step. ⌥ is a tenth of a step, ⇧ is five steps. Scrubbing stays inside `bounds`, gives haptic feedback, and the whole drag is one undo step.
- **Type:** click to open an inline editor (same size, `window` fill, 1.5 pt tint stroke). It accepts a value or a sum — `+ − × ÷`, brackets, a decimal comma, a trailing unit. Return, losing focus or a click anywhere else commits, Esc cancels, ↑/↓ nudge by one step.
- In a row the pill hugs its text and sits flush right. In a grid (transform X/Y/Z) pass `width: nil` so pills share the row equally.
- `ValuePill` is the same shape for read-only values.

### Setting row (`SettingRow.swift`)

Label left in `rowFont`, info button, control flush right. Minimum height 22 pt, hairline between rows. An edited value gets a small dot after the label and a revert arrow *before* the control, so the control never moves. Booleans are small switches, choices are small pop-up buttons, numbers are pills.

### Ledger menu — `LedgerMenu` (`SettingsLedger.swift`)

A full-width pop-up for a choice that owns its own row (printer, filament, process): the current choice in `rowFont` on `window` with a hairline stroke, radius 6, 22 pt tall, a small up-down chevron at the trailing edge. Menus stacked in a column are always the same width, whatever their text. The options are an ordinary `Picker` inside it, so the current one is ticked. Small right-aligned choices inside a setting row stay system pop-up buttons.

Commands that act on the choice itself go under the options, after a divider (`commands:`): the printer, filament and process menus end with *Save as New…* and, for a custom preset, *Save Changes to “name”*, *Rename “name”…* and *Delete “name”…*. A command that needs more from the user ends in an ellipsis. Custom presets are listed first, in a section called Custom.

### Sheets (`PresetSheets.swift`, `SendToPrinterSheet.swift`)

A sheet is system chrome, not ledger: `.headline` title, a `.callout` line in secondary saying what will happen, system text fields and buttons, 20 pt padding, a fixed width (380–440 pt), Cancel on ⎋ and the action on ↩ at the trailing edge. When the action cannot run, it is disabled and the reason is shown in `removed` under the field; the line is always present so the sheet does not change height.

### `LedgerValueRow`

Read-only label–value line: label in `secondary`, value in mono `ink` or a tint.

### Buttons

| Style | Look | Use |
| --- | --- | --- |
| `LatheProminentButtonStyle` | Solid accent fill, `onAccent` text, 24 pt (30 pt large), radius 6 (8) | The one primary action of a surface: Import, Export G-code |
| `LatheQuietButtonStyle` | Text in its tint on the tint at 8 %, 22 pt, radius 6 | Ledger actions: Drop, Centre, Reset, mirror, secondary export |
| Toolbar **Slice** | System prominent button tinted `linear`, or `safe` once sliced | Slice / Sliced |

One prominent button per surface. Destructive quiet buttons take `Lathe.removed` as their tint.

### Health card (`LedgerView.swift`)

A two-line mono card on `window` with a hairline stroke, radius 6, pinned to the foot of the ledger. Line one is the headline (`8h 8m · 30.60 m · 91.3 g`), shown once there is a result. Line two is a coloured dot and one status:

| Status | Colour | Click |
| --- | --- | --- |
| *Stage* · *n* % (with a progress bar) | `angular` | Cancel |
| Slice failed | `removed` | Slice again |
| Empty plate | `secondary` | — |
| *n* objects outside the build volume | `removed` | — (figures stay on show) |
| *n* objects on an unprintable area | `removed` | — (figures stay on show) |
| Not sliced | `angular` | Slice |
| Out of date · slice again | `angular` | Slice |
| Sliced · *n* layers · no warnings | `safe` | Open Preview (from Prepare) |
| Sliced · *n* warnings | `angular` | Open Preview (from Prepare); the tooltip lists the warnings |

New conditions that stop or degrade a print belong here, not in an alert.

### Floating glass — `GlassPanel`, `OverlayIconButton` (`Components.swift`)

Ultra-thin material under `glass`, 1 pt `pillEdge` stroke, soft shadow, radius 10 (`dockRadius`). Used for the camera dock, layer slider, transport bar, tool panels and status banners. Icon buttons inside are `linear` at 16 % when on and `ink` at 8 % on hover.

### Viewport furniture

- **Caption** (`ViewportCaption`) — top-left: `PLATE · PRINTER · W × D × H MM` or `TOOLPATH · LAYER n / N · Z z MM`.
- **Camera dock** — bottom-left.
- **Transport bar** — bottom-centre in Preview: play, previous/next layer, scrubber, `elapsed / total` clock in mono, hairline, Export G-code.
- **Layer slider** — right edge in Preview: 3 pt track, `linear` fill between two ringed thumbs, the layer number in `angular` and its height in `linear` at each end.
- **Tool panel** — under the caption while a paint tool is active.
- **Banners** — top-centre, one line, glass.

Keep the bottom row in one `HStack` so docks never overlap.

## Viewport colours

Set in `Core/Sources/SliceRender`. The backdrop is a radial wash from `viewportCentre` to `viewportEdge`.

| Element | Dark | Light |
| --- | --- | --- |
| Bed | `#20252F` | `#FFFFFF` |
| Grid | `#373F4E` | `#CCD4DF` |
| Build volume wire | `secondary` | `secondary` |
| Selection outline | `#38BDF8` | `#2563EB` |
| Axes | X `removed`, Y `safe`, Z `linear` | same |

Models are drawn in their filament colour.

### Toolpath palette

Feature colours are fixed in both appearances and must stay distinct from one another (a test enforces it).

| Feature | Colour | Feature | Colour |
| --- | --- | --- | --- |
| Outer wall | `#38BDF8` | Support | `#22C55E` |
| Inner wall | `#3B82F6` | Support interface | `#A3E635` |
| Sparse infill | `#FB923C` | Skirt / brim | `#94A3B8` |
| Solid infill | `#A78BFA` | Ironing | `#FDE047` |
| Top surface | `#F472B6` | Gap fill | `#E2E8F0` |
| Bottom surface | `#2DD4BF` | Wipe tower | `#CA8A04` |
| Bridge | `#818CF8` | Travel | `#F59E0B` |
| Retraction | `#F43F5E` | Unretraction | `#34D399` |

The outer wall is cyan because it is the surface the print is judged by; travel is amber because it is a rapid.

### Paint and object roles

| Meaning | Colour |
| --- | --- |
| Support enforce, support enforcer object | `#38BDF8` |
| Support block, support blocker object | `#F43F5E` |
| Seam enforce | `#22C55E` |
| Seam block | `#A78BFA` |
| Modifier object | neutral grey |

## Accessibility

- Every pill has a label (`label:`), and the inline editor carries the same one.
- A list line is one element: pressing it selects; hide/show and rename are named actions.
- Collapsible headers announce "collapsed" or "expanded"; plain headers have the header trait.
- Decorative pieces (hairlines, line numbers, the viewport caption, the symbol in a section header) are hidden from assistive tools. A symbol left visible is read out by its own name.
- Every control has a name: a text field or switch whose visible label is separate text gets an `accessibilityLabel`.
- Colour swatches carry a faint ink edge so the palest ones stay visible on the light ledger.
- Never signal state by colour alone: the health card always has words, an edited setting has a dot and a revert button, an out-of-bounds object has an icon.
- Use `.allowsHitTesting(false)` rather than `.disabled` on a read-out that has no action, so its text is not dimmed.

The app tests (`App/Tests/LedgerViewTests.swift`) hold the ledger to these: they lay it out off screen in every tab and both modes, and fail on a control with no name, a heading that is not a section title, or anything reaching past the ledger's 300 pt minimum width. `LatheTokenTests.swift` checks the text colours against both surfaces in both appearances.

## Do and don't

| Do | Don't |
| --- | --- |
| Put a new setting in a ledger section with a pill, switch or pop-up | Add a floating settings card to the viewport |
| Use `Lathe.tint(forUnit:)` | Colour a value by taste |
| Put the unit inside the pill | Add a stepper, a slider or a loose unit label beside a number |
| Divide with a `Hairline` | Wrap sections in bordered or shadowed boxes |
| Report a blocking condition in the health card | Raise an alert for something the user can see and fix |
| Use `Lathe.safe` / `angular` / `removed` | Use `.green` / `.orange` / `.red` |
| Keep one prominent button per surface | Make every action solid |
| Check both appearances | Hard-code a hex value in a view |

## Where it lives

| File | What |
| --- | --- |
| `App/Sources/Views/Lathe.swift` | Tokens, fonts, headers, line numbers, value rows, button styles, viewport caption |
| `App/Sources/Views/Components.swift` | `NumberField` pill, `GlassPanel`, `OverlayIconButton`, layer range slider |
| `App/Sources/Views/LedgerView.swift` | Ledger structure, tabs, health card |
| `App/Sources/Views/LedgerLogic.swift` | What the ledger decides, apart from how it is drawn: health card status, list selection, which settings a tab lists, pill text |
| `App/Sources/Views/PlateLedger.swift` | Plate Ledger, transform values |
| `App/Sources/Views/SettingsLedger.swift`, `SettingRow.swift` | Profile pickers, settings sections and rows |
| `App/Sources/Views/PresetSheets.swift` | The name sheet for saving and renaming a custom preset |
| `App/Sources/Views/PreviewOverlays.swift` | Toolpath Ledger, print summary, layer slider, transport bar |
| `App/Sources/Views/ViewportContainer.swift` | Viewport caption, docks, banners, tool panels |
| `App/Sources/Utilities.swift` | `MathExpression`, the sums a pill accepts |
| `Core/Sources/SliceRender/Types.swift`, `Renderer.swift`, `Shaders.swift` | Toolpath and paint palettes, bed, grid and backdrop |
| `App/Resources/Assets.xcassets/AccentColor.colorset` | App accent (`linear`) |
| `App/Tests/` | Tests for all of the above; they run without launching the app |
