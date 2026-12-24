# White border: Spec

Status: implemented 2026-12-24.

## 1. Goal

On the near-black canvas a photo looks brighter and more contrasty than on paper or a white page. A white border around it gives the eye a
fixed white to judge brightness and colour by, like the white background in Lightroom Classic.

Done when `B` in the Darkroom puts an even white border around the whole photo with dark canvas outside it, 100% still means one photo pixel
per screen pixel, and with the border off every pixel of the canvas is as before.

## 2. Decisions (user, 2026-12-24)

1. A white border on the dark canvas, not a white canvas.
2. The photo gets smaller to make room. This is not a new zoom step: Fit is still the smallest zoom and is still called "Fit".
3. Darkroom only. Not on the Light Table or in its loupe.
4. Off by default, toggled with `B`, remembered between launches.
5. A view setting only: not in exports, thumbnails, previews, the histogram, the edit or its history.

## 3. Behaviour

- **Colour:** linear Display P3 (1, 1, 1), the screen's normal white. HDR highlights may be brighter than it.
- **Width:** the same on all four sides: 5% of the shorter side of the free area (what the toolbar and panels leave), rounded to whole points,
  at least 16 and at most 60 points. It doesn't grow with the zoom.
- **Canvas margin:** 24 points of dark canvas between border and panels at Fit, instead of today's 8 between photo and panels.
- **Zoomed in:** the border stays attached to the photo's edges and leaves the screen with them.
- **Toggling goes to Fit**, on and off: the border is for judging the whole picture, and a zoom kept across the change would no longer be the
  same percentage.
- **100% and 200%:** unchanged in meaning. The size of the free area that the zoom is worked out from must be the one without margin and border.
- **Before and Split:** the border stays, white in all of them. The split line is drawn on the photo only.
- **Crop mode:** no border, and crop mode's own margins as today. It comes back afterwards.
- **While a photo loads:** the preview has the same frame and border as the photo that replaces it, so nothing jumps. No photo open: no border.
- **Tilted or cropped photos:** the border follows the shown picture's rectangle.

## 4. Controls

- **View menu:** "Show White Border" / "Hide White Border", after the histogram, key `B` without modifiers, disabled outside the Darkroom and in
  crop mode.
- **Toolbar:** a "White Border" toggle under a divider in the zoom menu. No new toolbar button (no room at 1180 points).
- `B` does nothing, without a beep, on the Light Table and in the Export tab, as `M` does. Typing a "b" in a text field stays typing.
- While an agent works the menu is disabled like the others.

## 5. Implementation

- `DarkroomViewModel`: `showWhiteBorder`, saved like `showInfoOverlay`; `effectiveWhiteBorder` next to the other `effective…` in
  `DarkroomViewModel+Crop.swift`.
- `ViewportLayout`: the border width as a small static function of the free area, so that it can be tested. The layout itself needs nothing
  new: border and margin are part of `insets`.
- `DarkroomRootView.canvasInsets` adds them; `loadingPicture` draws the border.
- `MetalViewportView`: `borderWidth` in points, part of `renderChanged`, passed to the shader in screen pixels.
- `DisplayBlit.metal`: a `borderWidth` float at the END of `DisplayUniforms`. Outside the picture but within that distance: white; else the
  background. 0 must give today's output. Keep the Swift struct and the copy in `CropPixelTests.swift` in step.

## 6. Tests

- Shader: border 0 is identical to before; with a border, white on all four sides at the right width, background beyond, the photo's pixels
  untouched, also zoomed and panned; split line not in the border.
- Border width: ordinary, smallest and largest free area.
- 100% with the border on is one photo pixel per screen pixel, worked out from what the canvas view really reports.
- Toggling goes to Fit; the setting is saved; crop mode has none.
- `B` on the Light Table and in the Export tab is swallowed.

## 7. Left out

Other colours, a width setting, the loupe, borders in exported files.

## 8. Outcome

Built as above. The one change beyond it: `canvasInsets` is no longer private, so that the 100% test can use it.

The histogram stays readable over the border, but its glass turns light grey there, so its colours stand out less.

Not checked in the running app: the toggle in the zoom menu, `B` in the Export tab (covered by a test), a tilted crop, and an HDR screen.
