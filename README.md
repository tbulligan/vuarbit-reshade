# Vuarbit for ReShade

First-person clinical vision impairment simulator for PC games via [ReShade](https://reshade.me/) (DX9/10/11/12, Vulkan, OpenGL), ported from **[Vuarbit](https://vuarbit.bulligan.com)**.

Experience photorealistic single-player first-person worlds (open-world games, driving sims, walking sims) through medically modeled ocular optics and retinal pathologies—using the game's live 3D depth buffer and dynamic scene brightness.

> **Interactive 3D & Quest VR version:** Try zero-install clinical scenes (Exam Room, Car Passenger, Bus Stop, Computer, Classroom) and dual-eye WebXR stereo VR at **[vuarbit.bulligan.com](https://vuarbit.bulligan.com)**.

![Vuarbit for ReShade running Double Vision with sharp Pre-HUD UI in Cyberpunk 2077](docs/cyberpunk-double-vision.jpg)

---

## Features

- **14 Built-In Clinical Presets** (selectable directly inside the ReShade UI dropdown, plus editable `.ini` presets):
  - **Profiles:** Frut (Childhood Aphakia `+13/+17 D`), Grant (Adult Pseudophakic IOL with 3-pair glasses switcher)
  - **Eye Conditions:** Crabb (2013) Glaucoma, Wet AMD (Amsler metamorphopsia + perceptual scotoma), Nuclear & Cortical Cataracts, Diabetic Retinopathy, Retinitis Pigmentosa (tunnel + nyctalopia), Ocular Albinism (`3.8 Hz` nystagmus + photophobia)
  - **Refraction & Color:** Deuteranopia / Protanopia / Tritanopia (Machado 2009), Achromatopsia (Purkinje rod monochromacy), Myopia (`-4 D`), Astigmatism (Jackson cross-cylinder + Conoid of Sturm), Presbyopia, Low Vision (`20/200` separable perceptual MAR acuity pass)
- **Live 3D Depth Buffer Optics:** Real vergence-based Circle of Confusion (Myopia, Presbyopia, Aphakia `+13/+17 D`, fixed-plane Monofocal IOL), physiological accommodative range, and perspective-exact 3D foreground diplopia rivalry.
- **Auto Scene Brightness & SDR Highlight Recovery:** Live `16×16` luminance pass automatically drives night pupil dilation, RP nyctalopia, HOA glare streaks, and albinism photophobia as you move between sunny exteriors and dark interiors. Invertible highlight shoulder preserves the game's exact tonemapping in Normal Vision while restoring headlight/sun glare punch.
- **Zero Dependencies Beyond `ReShade.fxh`:** Drop one file (`Vuarbit.fx`) into your game's ReShade folder.

---

## Installation

1. Install [ReShade](https://reshade.me/) (5.x or 6.x) into a **single-player** PC game (single-player is required for 3D depth buffer access; anti-cheat disables depth in multiplayer games).
2. Copy `reshade-shaders/Shaders/Vuarbit.fx` into your game's `reshade-shaders/Shaders/` directory.
3. *(Optional)* Copy `Presets/*.ini` into your game folder (or ReShade presets folder) if you want standalone tweakable `.ini` files.
4. Launch the game, press **Home** to open ReShade, and enable **`Vuarbit Clinical Vision Simulator` (`Vuarbit.fx`)**.

---

## Quick Setup & Calibration

### 1. Pick a Condition
- Use the **`Clinical Preset`** dropdown inside **`Quick Controls`** to switch between all 14 clinical profiles immediately while keeping your per-game `Depth Scale` & `FOV` intact, or choose **`Custom (Sliders Below)`** (or load a `Presets/*.ini` file) to adjust individual parameters.
- Scrub **`Preset Severity Scale`** (`0x–2x`) to dial single-condition presets (3–14) from mild to severe, toggle **`Glasses`** (`Preset Default` / `Force On` / `Force Off`), and switch **`Compare Normal (20/20)`** between **`Off`**, **`Split-Screen`**, and **`Full 20/20`**.

### 2. Calibrate 3D Depth (30 seconds, per game)
1. In ReShade's **Add-ons → Generic Depth** tab, ensure the active 3D scene depth buffer is checked (and `RESHADE_DEPTH_INPUT_IS_REVERSED` / `UPSIDE_DOWN` match the game).
2. Open `Vuarbit.fx` → **`Depth & Game Calibration`** → set **`Depth Source`** to **`Debug Depth`**.
3. Aim the center reticle at an object at a known distance and drag **`Depth Scale`** (or double-click to type) until the live white marker on the bottom scale bar matches (`<1 m` Red, `1–2.5 m` Yellow, `2.5–6 m` Green, `6–15 m` Cyan, `15–40 m` Blue).
4. Switch **`Depth Source`** back to **`Auto 3D Depth`** and set **`Game Vertical FOV`** in the same section to match your game's vertical FOV.
5. If a game has no usable depth buffer, switch **`Depth Source`** to **`Fixed Distance`**—acuity, macular/retinal pathologies, CVD, cataracts, glare, and diplopia still work cleanly.

### 3. Keeping Game HUD / Menus Sharp (Pre-HUD Rendering)
ReShade runs after the game draws its HUD, so heavy blur or scotomas affect menus, minimaps, and subtitles unless excluded:
- **Cross-Game Dynamic UI Exclusion ([REST — ReShade Effect Shader Toggler](https://github.com/4lex4nder/ReshadeEffectShaderToggler)):** Requires ReShade with **Full Add-on Support**; configure a REST group to inject `Vuarbit.fx` right before the game's UI draw calls.

<details>
<summary><strong>Verified Game Recipe: Cyberpunk 2077 (Depth + Clean HUD &amp; Subtitles)</strong></summary>

1. **Depth Calibration (`Vuarbit.fx` → `Depth & Game Calibration`):**
   - Set **`Depth Scale`** to **`0.015`** (and keep `RESHADE_DEPTH_INPUT_IS_REVERSED=1`, `RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN=0` in ReShade Generic Depth).
2. **Pre-HUD Stack (keeps HUD, minimap, and subtitles sharp):**
   - Install **ReShade** with **Full Add-on Support**.
   - Install **RED4ext**, **Cyber Engine Tweaks (CET)**, and **REDGraph** (ensure every plugin version matches your installed game patch).
   - Install **ClearFrame Standalone** (Nexus Mods) — injects ReShade before `DrawHUD` without needing `Mod Settings`, `Codeware`, `ArchiveXL`, or `redscript`.
3. **Important:** Disable **DLSS Frame Generation** in-game graphics settings (DLSS FG + ClearFrame triggers a `DXGI_ERROR_INVALID_CALL` GPU crash).

</details>

### 4. Accessibility QA Workflow (Game Developers)
Use `Vuarbit.fx` as a zero-SDK, engine-agnostic playtest tool on Unreal, Unity, Godot, or custom PC builds without modifying game code:
- **Pre-HUD ON:** audit world readability, lighting transitions, signage, and silhouette contrast.
- **Pre-HUD OFF (vanilla ReShade default — no REST/ClearFrame needed):** audit subtitle sizing/contrast, minimaps, reticles, and color-coded UI under Low Vision, AMD, Cataracts, Presbyopia, or Color Vision Deficiency.
- Switch conditions via **`Clinical Preset`** (or toggle **`Compare Normal (20/20)`** → **`Split-Screen`** / **`Full 20/20`**) to sweep all 14 profiles without resetting your calibrated `Depth Scale` & `FOV` (note: cycling standalone `Presets/*.ini` via ReShade hotkeys overwrites all uniforms unless each `.ini` carries your game's `DepthScaleMeters`).

---

## Vuarbit Ecosystem

| Target | Links | Best For |
| --- | --- | --- |
| **Vuarbit Web & Quest VR** | [Live](https://vuarbit.bulligan.com/) · [GitHub](https://github.com/tbulligan/vuarbit) | Zero-install 3D clinical scenes & true dual-eye stereo OD/OS VR |
| **Vuarbit Vision Overlay** | [Chrome Web Store](https://chromewebstore.google.com/detail/vuarbit-vision-overlay/becncnncemhmmkcilhfbjepelccnllil) · [GitHub](https://github.com/tbulligan/vuarbit-ext) | Live web pages, design prototypes, and fullscreen video |
| **Vuarbit for ReShade** *(this repo)* | [GitHub](https://github.com/tbulligan/vuarbit-reshade) | Any single-player PC game or local dev build with 3D depth |

---

## Known Limitations vs Vuarbit Web / VR

- **SDR Backbuffer:** Most PC games expose tonemapped SDR rather than pre-tonemap linear HDR; glare/starbursts use an invertible highlight shoulder approximation (`SDR Highlight Recovery`).
- **Single-Eye Flat Screen:** No dual-eye independent OD/OS stereo rendering (use [vuarbit.bulligan.com](https://vuarbit.bulligan.com) on Meta Quest WebXR for true stereo OD/OS simulation).
- **No Audio:** Tinnitus synthesis is not included in ReShade FX.

---

## License & Attribution

Licensed under **GNU General Public License v3.0** ([LICENSE](LICENSE)).  
Created by **Tomaso Bulligan** · Support: `vuarbit@bulligan.com` · [vuarbit.bulligan.com](https://vuarbit.bulligan.com)
