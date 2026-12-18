# Dusk phone review — 18 December 2026

Screens from the Samsung phone (`10.66.167.108:5555`, SM-A256E) while walking
Nexus as a new user: Home in Dusk, Settings → Theme, the picker and the
create-your-own editor with its live preview. Each step was one action after a
screenshot, with controls found from `uiautomator dump` instead of blind taps.

| Image | What it shows |
|---|---|
| `home_dusk_before.png` | Home with Dusk. The header chip cut `No model installed` to `No model inst…`. Error bubbles used red `#FF5252` text on their red wash (4.2:1). |
| `settings_dusk.png` | Settings in Dusk: Theme row says `Dusk · built-in · choose theme`; the rest of the list scrolls under the tab bar. |
| `theme_picker.png` | Theme picker: Dusk, Cyan and Daylight with swatches, Dusk marked selected, and `Create your own theme`. |
| `theme_editor_preview.png` | Create your own theme seeded from Dusk: live preview, name field, five hex fields, `Contrast looks good.`, Cancel and Save theme. |
| `theme_editor_low_contrast.png` | A temporary edit (not saved) while typing a new background: the preview follows the field and the warning panel shows `Low contrast` and `Primary on background contrast is 2.2:1; needs 3.0:1.` in readable text. |
| `home_dusk_after.png` | Home on the rebuilt build: the header chip shows the full `No model installed`, and the error bubbles use the lighter `#FF6E6E` red. |
| `theme_picker_after.png` | Theme picker re-checked on the rebuilt build; unchanged and readable. |
| `theme_editor_preview_after.png` | Create-your-own editor re-checked on the rebuilt build; preview, fields, contrast line and buttons all fit. |

## After-fix phone check

On 18 December at 07:51–07:52 the phone was awake and unlocked on the
Samsung Clock alarm list. Nexus was brought to the front, checked, and the
Clock screen was brought back at the end; nothing on the phone was changed
and no alarm or setting was edited.

* **Home:** the UI dump shows `No model installed` at
  `[304,149][669,204]` (365 px wide, no cut), and the screenshot shows the
  full pill. The error bubble text is the lighter red and reads clearly on its
  wash.
* **Settings → Theme:** still says `Dusk · built-in · choose theme`; the
  picker and editor match the earlier screens. The editor was closed with
  Cancel, so Dusk stayed active and no custom theme was saved.
* **PC asleep:** the PC screen being off did not block anything; adb talks to
the phone over Wi-Fi.

## What was off and what changed

1. **Cut header chip** — `_HomeHeader` put `Flexible(_HiveChip)` next to a
   `Spacer()`, so chip and Spacer split the free width and `No model installed`
   ellipsized. It is now `Expanded(Align(centerLeft, _HiveChip))`: the chip gets
   the whole free width and still shrinks at 360 px with 200 % text.
   After the fix, the UI dump on the phone reads `No model installed`
   (bounds `[304,149][669,204]`, 365 px wide, up from 325 px cut).
2. **Low-contrast error text** — dark pages derived `danger` as `#FF5252`
   (4.2:1 on the error bubble's own red wash, under 4.5:1 for body text).
   `NexusUiColors.fromTheme` now uses `#FF6E6E` on dark themes: 4.8:1 on the
   wash and 5.9:1 on a card. The legacy `NexusUiColors.dark.danger` constant is
   unchanged.

The rest of the screens had no unreadable text, wrong colours or bad spacing:
forms, labels, buttons and small print were readable, pink stayed a small
highlight (mic button, badge, check mark), and the editor fit the phone without
cut rows.

## Release APK on the phone

`app-release.apk` (320.4 MB) was rebuilt and installed with
`adb install -r`, keeping data: `firstInstallTime=2026-12-12 11:50:05` before
and after; `lastUpdateTime` moved to `2026-12-18 07:45:48`.
