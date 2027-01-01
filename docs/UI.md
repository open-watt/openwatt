# Panel UI

The `ui` module draws screens of text and controls on a board's built-in display. It works on colour (RGB565)
and monochrome panels. PC builds include it; a board needs `WITH=ui` and a display.

## Showing a screen

Copy a layout file to the device filesystem and load it. This example is for the
[Guition ESP32-S3-4848S040](BOARDS.md), using its [layout](../platforms/esp32s3/boards/guition-4848s040/controls.ui)
and [skin](../platforms/esp32s3/boards/guition-4848s040/controls.skin):

```text
/ui/skin file=controls.skin
/ui/load file=controls.ui
/automation/add name=brightness on="ui:backlight/change" do={ /ui/backlight level=$value }
```

To show the screen at every start, put these lines in `startup.conf`. That file is skipped once a configuration has
been saved, and saving does not record the screen. A screen loaded before the display is ready appears once it is. The automation makes the example's slider set the panel brightness.

## Layout files

Each line adds one widget. Lines starting with `#` are comments, and indentation is ignored.

```text
24 text Mixer
row
  button apply Apply
  toggle mute Mute
end
slider volume 50
scroll Drag the slider to adjust the volume
```

The screen is a column. Open a nested group with `row`, `column`, `stack`, `at` or `when`, and close it with `end`.
A number before a widget sets its height in pixels, or its width inside a row. Widgets without one share the space
that is left. Groups can be nested up to 16 deep. A file can be up to 32 KB and hold up to 512 widgets, groups included.

| Widget | Shows |
| --- | --- |
| `text <caption>` | One line of text. |
| `large <caption>` | Text at twice the panel font's normal size, whatever the skin's `scale`. |
| `large-number @<element>` | A number at the same size as `large`, with one decimal place and no unit. |
| `scroll <caption>` | Text that scrolls when it is too long to fit. |
| `button <id> <caption>` | A button. |
| `toggle <id> <caption>` | A checkbox. |
| `slider <id> [value]` | A slider from 0 to 100. |
| `icon <name>` | `plug`, `bolt`, `warning`, `sun`, `grid`, `check` or `temperature`. |
| `rule` | A one-pixel line. |
| `ink` | A block filled with the foreground colour. |
| `space` | Nothing. |

| Group | Arranges its contents |
| --- | --- |
| `row`, `column` | Side by side, or top to bottom. |
| `stack` | On top of each other, the last one in front. |
| `at <x> <y> <width> <height>` | In a rectangle measured from the corner of the enclosing `stack`. |
| `when @<element> <value>` | As a column, shown only while the element has that value. The value is one word. `present` and `missing` test whether it has any value. |

Put `center` or `right` before `text`, `large` or `large-number` to align it. Put `reverse` before `text`, `large`
or `icon` to draw it in the background colour, for use over `ink`. `reverse` comes first when both are used.

## Element bindings

Put `@device.component.element` after `text`, or after a control's ID, to bind it to an element:

```text
text @inverter.battery.soc Battery
toggle pump-switch @pool.pump.enable Pump
```

- Text shows the caption and the element's value, or `--` when it has none.
- A toggle shows a boolean element, and writes the opposite value when clicked.
- A slider shows a number without a unit, and writes the new value while it is dragged.
- A button writes `true` when clicked.

A binding waits for an element that doesn't exist yet. If a write is refused, the control keeps its old value and
sends no click or change signal.

## Signals

Controls send signals that [automations](AUTOMATION.md) can use. `$value` holds a toggle's new
state on `ui:<id>`, `/click` and `/dblclick`, and a slider's position on all of its signals. It is empty otherwise.
An id cannot contain `/` or `?`.

| Signal | Sent by | When |
| --- | --- | --- |
| `ui:<id>` | All | On each click, or each change of a slider. |
| `ui:<id>/down`, `ui:<id>/up` | Button, toggle | When a finger lands on it, and when that finger lifts anywhere. |
| `ui:<id>/click` | Button, toggle | When the finger lifts while still on it. |
| `ui:<id>/dblclick` | Button, toggle | After the second of two quick clicks. Both clicks are also sent. |
| `ui:<id>/drag-start`, `ui:<id>/drag-stop` | Slider | When a drag starts and ends. |
| `ui:<id>/change` | Slider | On each change of value. |

## Skins

Each line of a skin file sets one property. Properties that are left out return to their defaults.

| Property | Values | Default | Sets |
| --- | --- | --- | --- |
| `background`, `foreground` | `#rrggbb` | black, white | Screen and text colours. |
| `surface` | `#rrggbb` | the background | The fill of buttons and toggles. |
| `accent` | `#rrggbb` | white | Outlines, check marks and the filled part of sliders. |
| `scale` | `1` to `4` | `1` | Size of plain text, checkboxes and slider tracks. |
| `margin`, `gap` | `0` to `32` pixels | `0` | Space around the screen, and between widgets. |
| `radius` | `0` to `32` pixels | `0` | Button corners. |
| `button-align` | `left`, `center`, `right` | `center` | Button and toggle captions. |

Colours have no effect on monochrome panels.
