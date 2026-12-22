/*
 * Vuarbit for ReShade — First-Person Clinical Vision Impairment Simulator
 * Copyright (C) 2026 Tomaso Bulligan (vuarbit@bulligan.com)
 * https://vuarbit.bulligan.com
 *
 * Licensed under GNU General Public License v3.0 (GPL-3.0-or-later).
 * Ported from Vuarbit (vision.frag.glsl + optics.js + personas.js).
 *
 * Pipeline:
 *   Pass 1 (LinearizePS)     : sRGB -> linear + invertible SDR highlight shoulder + depth (meters) packed in .a
 *   Pass 2 (DownQuarterPS)   : 4x4 box downsample to quarter-res linear buffer
 *   Pass 3 (BlurHPS)         : 15-tap horizontal Gaussian (quarter-res)
 *   Pass 4 (BlurVPS)         : 15-tap vertical Gaussian (quarter-res)
 *   Pass 5 (AmbientPS)       : 4x4 frame-wide (256-sample) ambient luminance map
 *   Pass 6 (AcuityDownPS)    : Perceptual sqrt downsample (capped 540p, skipped when acuity >= 0.30)
 *   Pass 7 (AcuityHPS)       : 15-tap horizontal MAR-calibrated perceptual Gaussian
 *   Pass 8 (AcuityVPS)       : 15-tap vertical MAR-calibrated perceptual Gaussian + sqrt decode
 *   Pass 9 (VuarbitMainPS)   : Full clinical optics, spectacle lenses, pathologies, diplopia, entoptics
 */

#include "ReShade.fxh"

#ifndef RESHADE_DEPTH_LINEARIZATION_FAR_PLANE
    #define RESHADE_DEPTH_LINEARIZATION_FAR_PLANE 1000.0
#endif

#if BUFFER_HEIGHT > 540
    #define VUARBIT_ACUITY_H 540
    #define VUARBIT_ACUITY_W ((BUFFER_WIDTH * 540) / BUFFER_HEIGHT)
#else
    #define VUARBIT_ACUITY_H BUFFER_HEIGHT
    #define VUARBIT_ACUITY_W BUFFER_WIDTH
#endif

#if BUFFER_WIDTH > 4
    #define VUARBIT_QUARTER_W (BUFFER_WIDTH / 4)
#else
    #define VUARBIT_QUARTER_W 1
#endif

#if BUFFER_HEIGHT > 4
    #define VUARBIT_QUARTER_H (BUFFER_HEIGHT / 4)
#else
    #define VUARBIT_QUARTER_H 1
#endif

// ============================================================================
// Runtime Inputs & UI Uniforms
// ============================================================================

uniform float Timer < source = "timer"; >;

// --- 0. Quick Controls ---
uniform int Preset <
    ui_type = "combo";
    ui_label = "Clinical Preset";
    ui_tooltip = "Choose a built-in Vuarbit clinical profile, or 'Custom' to edit individual sliders below. Using this dropdown preserves your game's Depth Scale & FOV calibration.";
    ui_items =
        "Custom (Sliders Below)\0"
        "Frut (Childhood Aphakia)\0"
        "Grant (Adult Pseudophakic IOL)\0"
        "Glaucoma\0"
        "Wet AMD\0"
        "Cataracts\0"
        "Diabetic Retinopathy\0"
        "Retinitis Pigmentosa\0"
        "Ocular Albinism\0"
        "Deuteranopia (Red-Green CVD)\0"
        "Achromatopsia (Rod Monochromacy)\0"
        "Myopia (-4.0 D)\0"
        "Astigmatism\0"
        "Presbyopia\0"
        "Low Vision (20/200)\0";
    ui_category = "Quick Controls";
> = 1;

uniform float PresetSeverity <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_units = "x";
    ui_label = "Preset Severity Scale";
    ui_tooltip = "Scales primary severity for single-condition presets 3-14 (0.0 = healthy, 1.0 = clinical default, 2.0 = extreme; full CVD like Deuteranopia caps at 1.0x = 100%). No effect on Custom, Frut, or Grant.";
    ui_category = "Quick Controls";
> = 1.0;

uniform int CompareMode <
    ui_type = "combo";
    ui_label = "Compare Normal (20/20)";
    ui_tooltip = "Compare against healthy 20/20 vision: Off (Active Profile), Split-Screen (left = 20/20, right = active profile), or Full 20/20 Bypass.";
    ui_items = "Off (Active Profile)\0Split-Screen (Left 20/20)\0Full 20/20 Bypass\0";
    ui_spacing = 1;
    ui_category = "Quick Controls";
> = 0;

uniform float SplitPosition <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
    ui_units = "%";
    ui_label = "Split-Screen Position";
    ui_tooltip = "Horizontal divider position when Compare Normal is set to Split-Screen (left = 20/20, right = active profile).";
    ui_category = "Quick Controls";
> = 50.0;

uniform int GlassesMode <
    ui_type = "combo";
    ui_label = "Glasses";
    ui_tooltip = "Preset Default uses each profile's starting state. Force On/Off toggles spectacles on profiles with lenses (Frut, Grant, Albinism, Achromatopsia, Myopia, Astigmatism, Presbyopia, or Custom with Lens Profile set).";
    ui_items = "Preset Default\0Force On\0Force Off\0";
    ui_spacing = 1;
    ui_category = "Quick Controls";
> = 0;

uniform int IolGlassesSlot <
    ui_type = "combo";
    ui_label = "IOL Glasses Pair (Grant)";
    ui_tooltip = "Active spectacle pair for Pseudophakic IOL profile (Grant): Distance (-1.0 D), Computer (0.0 D), OTC Reading (+3.5 D), or Off.";
    ui_items = "Distance (-1.0 D)\0Intermediate / Computer (0.0 D)\0Near Reading (+3.5 D OTC)\0Off (Bare IOL)\0";
    ui_category = "Quick Controls";
> = 0;

// --- 1. Depth & Game Calibration ---
uniform int DepthMode <
    ui_type = "combo";
    ui_label = "Depth Source";
    ui_text = "Calibrate once per game. Switch conditions via Clinical Preset dropdown (not .ini presets) to keep Depth Scale & FOV intact.";
    ui_tooltip = "Auto 3D Depth reads ReShade's depth buffer; Fixed Distance disables depth DoF; Debug Depth visualizes meters with an on-screen calibration bar.";
    ui_items = "Auto 3D Depth\0Fixed Distance\0Debug Depth\0";
    ui_category = "Depth & Game Calibration";
    ui_category_closed = true;
> = 0;

uniform float DepthScaleMeters <
    ui_type = "drag";
    ui_min = 0.001; ui_max = 20.0; ui_step = 0.001;
    ui_units = " m";
    ui_text = "Debug Depth bar: Red <1m | Yellow 1-2.5m | Green 2.5-6m | Cyan 6-15m | Blue 15-40m (white marker = center crosshair depth).";
    ui_label = "Depth Scale";
    ui_tooltip = "Calibrates ReShade linear depth to meters (drag finely or double-click to type). Aim crosshair at a known distance in Debug Depth and align the bar marker.";
    ui_category = "Depth & Game Calibration";
> = 0.15;

uniform float VerticalFovDeg <
    ui_type = "slider";
    ui_min = 40.0; ui_max = 110.0; ui_step = 1.0;
    ui_units = " deg";
    ui_label = "Game Vertical FOV";
    ui_tooltip = "Match the game's vertical FOV so angular blur, scotoma size, and spectacle coverage stay calibrated (62 deg = Vuarbit baseline).";
    ui_category = "Depth & Game Calibration";
> = 68.0;

uniform float FallbackDistanceM <
    ui_type = "slider";
    ui_min = 0.20; ui_max = 30.0; ui_step = 0.1;
    ui_units = " m";
    ui_spacing = 1;
    ui_label = "Fixed Distance";
    ui_tooltip = "Viewing distance in meters when Depth Source is set to Fixed Distance.";
    ui_category = "Depth & Game Calibration";
> = 4.0;

uniform bool AutoAmbient <
    ui_spacing = 1;
    ui_label = "Auto Scene Brightness";
    ui_tooltip = "Estimates live scene luminance to drive night pupil dilation, RP nyctalopia, HOA glare, and albinism photophobia.";
    ui_category = "Depth & Game Calibration";
> = true;

uniform float ManualAmbient <
    ui_type = "slider";
    ui_min = 0.03; ui_max = 1.0; ui_step = 0.02;
    ui_label = "Manual Scene Brightness";
    ui_tooltip = "Override ambient brightness (0.03 = dark night, 1.0 = bright sunny day) when Auto Scene Brightness is off.";
    ui_category = "Depth & Game Calibration";
> = 0.80;

uniform float HdrHighlightBoost <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_units = "x";
    ui_spacing = 1;
    ui_label = "SDR Highlight Recovery";
    ui_tooltip = "Invertible shoulder expansion on clipped SDR headlights/lamps/sun (>0.70 linear) so HOA streaks, IOL halos & glare trigger without shifting midtones.";
    ui_category = "Depth & Game Calibration";
> = 1.0;

uniform bool FastOptics <
    ui_label = "Fast Optics Mode (4K / High FPS)";
    ui_tooltip = "Reduces blur and glare tap counts for higher framerates with minor visual softening.";
    ui_category = "Depth & Game Calibration";
> = false;

// --- 2. Eye Conditions (Custom) ---
uniform float Glaucoma <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_text = "Requires Clinical Preset = 'Custom (Sliders Below)' in Quick Controls.";
    ui_label = "Glaucoma";
    ui_tooltip = "Crabb (2013) arcuate & nasal-step perceptual filling-in; 1.0 reaches total blindness (NLP).";
    ui_category = "Eye Conditions (Custom)";
    ui_category_closed = true;
> = 0.0;

uniform float WetAMD <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_label = "Wet AMD (Macular Degeneration)";
    ui_tooltip = "Retinal-locked Amsler metamorphopsia (wavy lines) and central perceptual scotoma.";
    ui_category = "Eye Conditions (Custom)";
> = 0.0;

uniform float Cataract <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_label = "Cataracts";
    ui_tooltip = "Forward disability glare scatter, monocular polyplopia, contrast loss & nuclear yellowing; 1.0 is light-perception only.";
    ui_category = "Eye Conditions (Custom)";
> = 0.0;

uniform float DiabeticRetinopathy <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_label = "Diabetic Retinopathy";
    ui_tooltip = "Patchy macular edema/scotomas, vitreous-blood wisps, and dense hemorrhage at high severity.";
    ui_category = "Eye Conditions (Custom)";
> = 0.0;

uniform float RetinitisPigmentosa <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_label = "Retinitis Pigmentosa";
    ui_tooltip = "Progressive tunnel constriction, border photopsia, and night blindness (nyctalopia); 1.0 is total blindness.";
    ui_category = "Eye Conditions (Custom)";
> = 0.0;

uniform float OcularAlbinism <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_label = "Ocular Albinism";
    ui_tooltip = "Foveal hypoplasia acuity floor, bright-light photophobia transillumination glare, and ~3.8 Hz infantile nystagmus.";
    ui_category = "Eye Conditions (Custom)";
> = 0.0;

uniform int CvdType <
    ui_type = "combo";
    ui_spacing = 1;
    ui_label = "Color Vision Deficiency (CVD)";
    ui_tooltip = "Machado (2009) linear-RGB cone shift or rod monochromacy (Achromatopsia).";
    ui_items = "None\0Deuteranopia (Red-Green M-cone)\0Protanopia (Red-Green L-cone)\0Tritanopia (Blue-Yellow S-cone)\0Achromatopsia (Rod Monochromacy)\0";
    ui_category = "Eye Conditions (Custom)";
> = 0;

uniform float CvdSeverity <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_label = "CVD Severity";
    ui_tooltip = "Color deficiency intensity (0.0 = normal trichromacy, 0.5 = anomalous trichromacy, 1.0 = full dichromacy / rod monochromacy).";
    ui_category = "Eye Conditions (Custom)";
> = 0.0;

// --- 3. Optics, Acuity & Lenses (Custom) ---
uniform bool Aphakia <
    ui_text = "Requires Clinical Preset = 'Custom (Sliders Below)' in Quick Controls.";
    ui_label = "Aphakic Eye (No Crystalline Lens)";
    ui_tooltip = "Missing natural lens: requires high-plus (+13/+17 D) correction; heavy bare-eye defocus outside lenses.";
    ui_category = "Optics, Acuity & Lenses (Custom)";
    ui_category_closed = true;
> = false;

uniform int LensProfile <
    ui_type = "combo";
    ui_label = "Spectacle / Lens Profile";
    ui_tooltip = "Optical lens design when Glasses are on: Aphakic Bifocal (+13/+17 D), Single-Vision, Flat-Top Bifocal, Progressive (PAL), Pseudophakic IOL, or Tinted Sunglasses.";
    ui_items = "None\0Aphakic Bifocal (+13/+17 D)\0Single-Vision\0Bifocal (Flat-Top D-Seg)\0Progressive (PAL)\0Pseudophakic IOL\0Tinted Sunglasses\0";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 0;

uniform float LensPowerD <
    ui_type = "slider";
    ui_min = -12.0; ui_max = 18.0; ui_step = 0.25;
    ui_units = " D";
    ui_label = "Lens Power";
    ui_tooltip = "Spherical spectacle lens power in diopters (negative corrects myopia, high positive corrects aphakia).";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 0.0;

uniform float NearAddD <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 5.0; ui_step = 0.25;
    ui_units = " D";
    ui_label = "Near Add Power";
    ui_tooltip = "Additional reading power in diopters for bifocal segments, progressive corridors, or IOL OTC readers.";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 0.0;

uniform float LensCylD <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 5.0; ui_step = 0.25;
    ui_units = " D";
    ui_label = "Lens Toric Cylinder";
    ui_tooltip = "Astigmatic cylinder power in the spectacle lens (cancels Eye Astigmatism via Jackson cross-cylinder math).";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 0.0;

uniform float LensAxisDeg <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 180.0; ui_step = 1.0;
    ui_units = " deg";
    ui_label = "Lens Cylinder Axis";
    ui_tooltip = "Orientation of the spectacle toric cylinder in TABO degrees (0-180 deg).";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 90.0;

uniform float MyopiaD <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 10.0; ui_step = 0.25;
    ui_units = " D";
    ui_spacing = 1;
    ui_text = "Eye Refractive Error";
    ui_label = "Myopia";
    ui_tooltip = "Nearsightedness in diopters (shifts far point inward to 1/D meters; e.g. 4.0 D blurs beyond 25 cm without glasses).";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 0.0;

uniform float PresbyopiaD <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.25;
    ui_units = " D";
    ui_label = "Presbyopia";
    ui_tooltip = "Age-related loss of crystalline lens accommodation (Hofstetter amplitude drop), blurring near objects.";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 0.0;

uniform float AstigmatismD <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 5.0; ui_step = 0.25;
    ui_units = " D";
    ui_label = "Eye Astigmatism";
    ui_tooltip = "Corneal/lenticular astigmatism in diopters, producing directional Conoid of Sturm blur and HOA light streaks.";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 0.0;

uniform float AstigmatismAxisDeg <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 180.0; ui_step = 1.0;
    ui_units = " deg";
    ui_label = "Eye Astigmatism Axis";
    ui_tooltip = "Principal meridian of corneal astigmatism in TABO degrees (0-180 deg).";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 90.0;

uniform int DominantEye <
    ui_type = "combo";
    ui_spacing = 1;
    ui_text = "Acuity Decimal: 1.00 = 20/20 | 0.50 = 20/40 | 0.25 = 20/80 | 0.10 = 20/200 | 0.05 = 20/400";
    ui_label = "Dominant Eye";
    ui_tooltip = "Fixating eye for primary acuity, glaucoma nasal step orientation, and nystagmus drift direction.";
    ui_items = "OD (Right)\0OS (Left)\0";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 0;

uniform float VodAcuity <
    ui_type = "slider";
    ui_min = 0.05; ui_max = 1.0; ui_step = 0.01;
    ui_label = "OD Visual Acuity (Decimal)";
    ui_tooltip = "Right-eye best-corrected visual acuity (1.00 = 20/20, 0.70 = 20/29, 0.25 = 20/80, 0.15 = 20/133, 0.10 = 20/200, 0.05 = 20/400).";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 1.0;

uniform float VosAcuity <
    ui_type = "slider";
    ui_min = 0.05; ui_max = 1.0; ui_step = 0.01;
    ui_label = "OS Visual Acuity (Decimal)";
    ui_tooltip = "Left-eye best-corrected visual acuity (drives non-dominant eye sharpness and diplopia ghost clarity).";
    ui_category = "Optics, Acuity & Lenses (Custom)";
> = 1.0;

// --- 4. Binocular, Motion & Entoptic (Custom) ---
uniform float DiplopiaH <
    ui_type = "slider";
    ui_min = -6.0; ui_max = 6.0; ui_step = 0.1;
    ui_units = " deg";
    ui_text = "Requires Clinical Preset = 'Custom (Sliders Below)' in Quick Controls.";
    ui_label = "Horizontal Diplopia";
    ui_tooltip = "Horizontal strabismic ghost separation in degrees (negative = exotropia/left shift, positive = esotropia/right shift).";
    ui_category = "Binocular, Motion & Entoptic (Custom)";
    ui_category_closed = true;
> = 0.0;

uniform float DiplopiaV <
    ui_type = "slider";
    ui_min = -4.0; ui_max = 4.0; ui_step = 0.1;
    ui_units = " deg";
    ui_label = "Vertical Diplopia";
    ui_tooltip = "Vertical strabismic ghost separation in degrees (hypertropia / hypotropia).";
    ui_category = "Binocular, Motion & Entoptic (Custom)";
> = 0.0;

uniform float MlnScale <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_units = "x";
    ui_spacing = 1;
    ui_label = "Nystagmus (MLN) Scale";
    ui_tooltip = "Manifest Latent Nystagmus amplitude multiplier (~2.5 Hz slow-drift / fast-recovery jerk oscillation).";
    ui_category = "Binocular, Motion & Entoptic (Custom)";
> = 0.0;

uniform float Phosphenes <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_units = "x";
    ui_label = "Photopsia / Phosphenes";
    ui_tooltip = "Entoptic colored micro-flashes (more prominent in dim lighting).";
    ui_category = "Binocular, Motion & Entoptic (Custom)";
> = 0.0;

uniform float Floaters <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_units = "x";
    ui_label = "Vitreous Floaters";
    ui_tooltip = "Translucent vitreous strands, beads, and shadows (muscae volitantes) drifting across bright backgrounds.";
    ui_category = "Binocular, Motion & Entoptic (Custom)";
> = 0.0;

// ============================================================================
// Render Targets & Samplers
// ============================================================================

texture2D texVuarbitLinear {
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D SamplerLinear {
    Texture = texVuarbitLinear;
    MinFilter = LINEAR; MagFilter = LINEAR; MipFilter = POINT;
    AddressU = CLAMP; AddressV = CLAMP;
};
sampler2D SamplerLinearPoint {
    Texture = texVuarbitLinear;
    MinFilter = POINT; MagFilter = POINT; MipFilter = POINT;
    AddressU = CLAMP; AddressV = CLAMP;
};

texture2D texVuarbitBlurH {
    Width = VUARBIT_QUARTER_W;
    Height = VUARBIT_QUARTER_H;
    Format = RGBA16F;
};
sampler2D SamplerBlurH {
    Texture = texVuarbitBlurH;
    MinFilter = LINEAR; MagFilter = LINEAR; MipFilter = POINT;
    AddressU = CLAMP; AddressV = CLAMP;
};

texture2D texVuarbitBlurV {
    Width = VUARBIT_QUARTER_W;
    Height = VUARBIT_QUARTER_H;
    Format = RGBA16F;
};
sampler2D SamplerBlurV {
    Texture = texVuarbitBlurV;
    MinFilter = LINEAR; MagFilter = LINEAR; MipFilter = POINT;
    AddressU = CLAMP; AddressV = CLAMP;
};

texture2D texVuarbitAmbient {
    Width = 4;
    Height = 4;
    Format = R16F;
};
sampler2D SamplerAmbient {
    Texture = texVuarbitAmbient;
    MinFilter = LINEAR; MagFilter = LINEAR; MipFilter = POINT;
    AddressU = CLAMP; AddressV = CLAMP;
};

texture2D texVuarbitAcuityH {
    Width = VUARBIT_ACUITY_W;
    Height = VUARBIT_ACUITY_H;
    Format = RGBA16F;
};
sampler2D SamplerAcuityH {
    Texture = texVuarbitAcuityH;
    MinFilter = LINEAR; MagFilter = LINEAR; MipFilter = POINT;
    AddressU = CLAMP; AddressV = CLAMP;
};

texture2D texVuarbitAcuityV {
    Width = VUARBIT_ACUITY_W;
    Height = VUARBIT_ACUITY_H;
    Format = RGBA16F;
};
sampler2D SamplerAcuityV {
    Texture = texVuarbitAcuityV;
    MinFilter = LINEAR; MagFilter = LINEAR; MipFilter = POINT;
    AddressU = CLAMP; AddressV = CLAMP;
};

// ============================================================================
// Constants & Portable Math Helpers
// ============================================================================

static const float TAN_HALF_Y_62 = 0.6008606; // tan(31 deg) Vuarbit 62 deg VFOV baseline
static const float TWO_PI = 6.28318530;
static const float DEG_TO_RAD = 0.0174532925;
static const float ALBINISM_ACUITY_FLOOR = 0.0085;
static const float ACUITY_RT_MIN_BLUR = 0.0028;
static const float DEFAULT_FOCUS_EFFORT = 0.85;

// Safe smoothstep that works identically across DX9-12, OpenGL & Vulkan even when e0 > e1
float sstep(float e0, float e1, float x) {
    float denom = e1 - e0;
    float t = saturate((x - e0) / (abs(denom) < 1e-6 ? 1e-6 : denom));
    return t * t * (3.0 - 2.0 * t);
}

float modPos(float x, float y) {
    return x - y * floor(x / y);
}

float getFovScale() {
    float halfRad = clamp(VerticalFovDeg, 40.0, 110.0) * 0.5 * DEG_TO_RAD;
    return max(tan(halfRad) / TAN_HALF_Y_62, 0.5);
}

// Invertible SDR <-> pseudo-HDR linear highlight shoulder:
// Leaves [0..0.70] linear 100% untouched (zero game color shift), expands clipped 0.95..1.0 lamps/headlights to ~1.7..3.2+
// so Vuarbit's linear HDR glare/halos/streaks behave authentically; exact inverse restores Normal Vision bit-for-bit.
// shortcut: SDR post-tonemap inverse-shoulder approximation; upgrade if native linear HDR pre-tonemap buffer becomes standard
float getShoulderA() {
    float b = clamp(HdrHighlightBoost, 0.0, 2.0);
    return b <= 0.001 ? 0.0 : (0.93 * (1.0 - exp(-2.85 * b)));
}

float3 srgbToLinear(float3 srgb) {
    float3 c = saturate(srgb);
    float3 lo = c / 12.92;
    float3 hi = pow(max((c + 0.055) / 1.055, float3(1e-6, 1e-6, 1e-6)), float3(2.4, 2.4, 2.4));
    return lerp(lo, hi, step(float3(0.04045, 0.04045, 0.04045), c));
}

float3 linearToSrgb(float3 lin) {
    float3 c = saturate(lin);
    float3 lo = c * 12.92;
    float3 hi = 1.055 * pow(max(c, float3(1e-6, 1e-6, 1e-6)), float3(1.0 / 2.4, 1.0 / 2.4, 1.0 / 2.4)) - 0.055;
    return lerp(lo, hi, step(float3(0.0031308, 0.0031308, 0.0031308), c));
}

float3 displayToLinearHdr(float3 disp) {
    float3 lin = srgbToLinear(disp);
    float a = getShoulderA();
    if (a <= 1e-4) return lin;
    float y = dot(lin, float3(0.2126, 0.7152, 0.0722));
    if (y <= 0.70) return lin;
    float w = min((y - 0.70) / 0.30, 0.9995);
    float yHdr = 0.70 + 0.30 * (w / max(1.0 - a * w, 0.05));
    return lin * (yHdr / max(y, 1e-6));
}

float3 linearHdrToDisplay(float3 linHdr) {
    float3 c = max(linHdr, float3(0.0, 0.0, 0.0));
    float a = getShoulderA();
    if (a > 1e-4) {
        float y = dot(c, float3(0.2126, 0.7152, 0.0722));
        if (y > 0.70) {
            float z = (y - 0.70) / 0.30;
            float w = z / (1.0 + a * z);
            float yOut = 0.70 + 0.30 * w;
            c *= (yOut / max(y, 1e-6));
        }
    }
    return linearToSrgb(c);
}

float ign(float2 p) {
    return frac(52.9829189 * frac(dot(p, float2(0.06711056, 0.00583715))));
}

float hash12(float2 p) {
    float3 p3 = frac(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return frac((p3.x + p3.y) * p3.z);
}

float3 hash32(float2 p) {
    float3 p3 = frac(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
    p3 += dot(p3, p3.yxz + 33.33);
    return frac((p3.xxy + p3.yxx) * p3.zyx);
}

float sdCircle(float2 p, float2 c, float r) {
    return length(p - c) - r;
}

float smin(float a, float b, float k) {
    float h = saturate(0.5 + 0.5 * (b - a) / max(k, 1e-5));
    return lerp(b, a, h) - k * h * (1.0 - h);
}

float sdRoundedBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

float computeAcuityBlurUV(float acuityDecimal) {
    float a = clamp(acuityDecimal, 0.05, 1.0);
    float marQuad = sqrt(max(0.0, 1.0 / (a * a) - 1.0));
    return clamp(0.000775 * marQuad, 0.0, 0.034);
}

float scalePresetAcuity(float baseAcuity, float sev) {
    float mar = 1.0 + (1.0 / max(baseAcuity, 0.05) - 1.0) * clamp(sev, 0.0, 2.0);
    return clamp(1.0 / mar, 0.05, 1.0);
}

float depthMetersToBarFrac(float d) {
    if (d < 1.0)       return saturate(d) * 0.20;
    else if (d < 2.5)  return 0.20 + saturate((d - 1.0) / 1.5) * 0.20;
    else if (d < 6.0)  return 0.40 + saturate((d - 2.5) / 3.5) * 0.20;
    else if (d < 15.0) return 0.60 + saturate((d - 6.0) / 9.0) * 0.20;
    else if (d < 40.0) return 0.80 + saturate((d - 15.0) / 25.0) * 0.20;
    return 1.0;
}

float3 barFracToColor(float t) {
    float f = saturate(t);
    if (f < 0.20)      return lerp(float3(0.95, 0.10, 0.10), float3(1.0, 0.65, 0.10), f / 0.20);
    else if (f < 0.40) return lerp(float3(1.0, 0.65, 0.10), float3(0.15, 0.85, 0.25), (f - 0.20) / 0.20);
    else if (f < 0.60) return lerp(float3(0.15, 0.85, 0.25), float3(0.10, 0.78, 0.90), (f - 0.40) / 0.20);
    else if (f < 0.80) return lerp(float3(0.10, 0.78, 0.90), float3(0.15, 0.30, 0.92), (f - 0.60) / 0.20);
    return lerp(float3(0.15, 0.30, 0.92), float3(0.85, 0.85, 0.95), (f - 0.80) / 0.20);
}

float3 depthMetersToColor(float d) {
    return d >= 40.0 ? float3(1.0, 1.0, 1.0) : barFracToColor(depthMetersToBarFrac(d));
}

// ============================================================================
// Clinical Preset & Parameter Resolution
// ============================================================================

struct ClinicalParams {
    float aphakia;
    float lensProfile;
    float frameShape;
    float frameColor;
    float lensPowerD;
    float nearAddD;
    float lensCylD;
    float lensAxisDeg;
    float myopiaD;
    float presbyopiaD;
    float astigmatismD;
    float astigmatismAxisDeg;
    float domIsOS;
    float vodAcuity;
    float vosAcuity;
    float diplopiaH;
    float diplopiaV;
    float mlnScale;
    float phosphenes;
    float floaters;
    float glaucoma;
    float amd;
    float albinism;
    float cataract;
    float diabeticRetinopathy;
    float retinitisPigmentosa;
    float cvdType;
    float cvdSeverity;
    float glassesOn;
    float osExtraMyopiaD;
    float osResidualCylD;
    float iolHalo;
};

void applyPresetSeverity(inout ClinicalParams cp, int presetId, float presetSev) {
    if (presetId < 3 || abs(presetSev - 1.0) <= 1e-4) return;
    float sev = clamp(presetSev, 0.0, 2.0);
    if (presetId == 3) {
        cp.glaucoma = saturate(cp.glaucoma * sev);
        cp.vodAcuity = scalePresetAcuity(cp.vodAcuity, min(sev, 1.0));
        cp.vosAcuity = scalePresetAcuity(cp.vosAcuity, min(sev, 1.0));
    } else if (presetId == 4) {
        cp.amd = saturate(cp.amd * sev);
        cp.floaters = clamp(cp.floaters * sev, 0.0, 2.0);
    } else if (presetId == 5) {
        cp.cataract = saturate(cp.cataract * sev);
        cp.floaters = clamp(cp.floaters * sev, 0.0, 2.0);
        cp.vodAcuity = scalePresetAcuity(cp.vodAcuity, sev);
        cp.vosAcuity = scalePresetAcuity(cp.vosAcuity, sev);
    } else if (presetId == 6) {
        cp.diabeticRetinopathy = saturate(cp.diabeticRetinopathy * sev);
        cp.floaters = clamp(cp.floaters * sev, 0.0, 2.0);
        cp.vodAcuity = scalePresetAcuity(cp.vodAcuity, sev);
        cp.vosAcuity = scalePresetAcuity(cp.vosAcuity, sev);
    } else if (presetId == 7) {
        cp.retinitisPigmentosa = saturate(cp.retinitisPigmentosa * sev);
        cp.vodAcuity = scalePresetAcuity(cp.vodAcuity, sev);
        cp.vosAcuity = scalePresetAcuity(cp.vosAcuity, sev);
    } else if (presetId == 8) {
        cp.albinism = saturate(cp.albinism * sev);
        cp.astigmatismD = clamp(cp.astigmatismD * min(sev, 1.0), 0.0, 5.0);
        cp.lensCylD = cp.astigmatismD;
        cp.vodAcuity = scalePresetAcuity(cp.vodAcuity, sev);
        cp.vosAcuity = scalePresetAcuity(cp.vosAcuity, sev);
    } else if (presetId == 9) {
        cp.cvdSeverity = saturate(cp.cvdSeverity * sev);
    } else if (presetId == 10) {
        cp.cvdSeverity = saturate(cp.cvdSeverity * sev);
        cp.vodAcuity = scalePresetAcuity(cp.vodAcuity, sev);
        cp.vosAcuity = scalePresetAcuity(cp.vosAcuity, sev);
    } else if (presetId == 11) {
        cp.myopiaD = clamp(cp.myopiaD * sev, 0.0, 10.0);
        cp.lensPowerD = -cp.myopiaD;
    } else if (presetId == 12) {
        cp.astigmatismD = clamp(cp.astigmatismD * sev, 0.0, 5.0);
        cp.lensCylD = cp.astigmatismD;
    } else if (presetId == 13) {
        cp.presbyopiaD = clamp(cp.presbyopiaD * sev, 0.0, 4.0);
        cp.nearAddD = clamp(cp.nearAddD * sev, 0.0, 4.0);
    } else if (presetId == 14) {
        cp.vodAcuity = scalePresetAcuity(cp.vodAcuity, sev);
        cp.vosAcuity = scalePresetAcuity(cp.vosAcuity, sev);
    }
}

ClinicalParams resolveParams() {
    ClinicalParams cp;
    cp.aphakia = 0.0;
    cp.lensProfile = 0.0;
    cp.frameShape = 0.0;
    cp.frameColor = 0.0;
    cp.lensPowerD = 0.0;
    cp.nearAddD = 0.0;
    cp.lensCylD = 0.0;
    cp.lensAxisDeg = 90.0;
    cp.myopiaD = 0.0;
    cp.presbyopiaD = 0.0;
    cp.astigmatismD = 0.0;
    cp.astigmatismAxisDeg = 90.0;
    cp.domIsOS = 0.0;
    cp.vodAcuity = 1.0;
    cp.vosAcuity = 1.0;
    cp.diplopiaH = 0.0;
    cp.diplopiaV = 0.0;
    cp.mlnScale = 0.0;
    cp.phosphenes = 0.0;
    cp.floaters = 0.0;
    cp.glaucoma = 0.0;
    cp.amd = 0.0;
    cp.albinism = 0.0;
    cp.cataract = 0.0;
    cp.diabeticRetinopathy = 0.0;
    cp.retinitisPigmentosa = 0.0;
    cp.cvdType = 0.0;
    cp.cvdSeverity = 0.0;
    cp.glassesOn = 0.0;
    cp.osExtraMyopiaD = 0.0;
    cp.osResidualCylD = 0.0;
    cp.iolHalo = 0.0;

    bool defaultGlasses = false;

    if (Preset == 0) {
        // Custom sliders
        cp.aphakia = Aphakia ? 1.0 : 0.0;
        cp.lensProfile = float(LensProfile);
        cp.lensPowerD = LensPowerD;
        cp.nearAddD = NearAddD;
        cp.lensCylD = LensCylD;
        cp.lensAxisDeg = LensAxisDeg;
        cp.myopiaD = MyopiaD;
        cp.presbyopiaD = PresbyopiaD;
        cp.astigmatismD = AstigmatismD;
        cp.astigmatismAxisDeg = AstigmatismAxisDeg;
        cp.domIsOS = float(DominantEye);
        cp.vodAcuity = VodAcuity;
        cp.vosAcuity = VosAcuity;
        cp.diplopiaH = DiplopiaH;
        cp.diplopiaV = DiplopiaV;
        cp.mlnScale = MlnScale;
        cp.phosphenes = Phosphenes;
        cp.floaters = Floaters;
        cp.glaucoma = Glaucoma;
        cp.amd = WetAMD;
        cp.albinism = OcularAlbinism;
        cp.cataract = Cataract;
        cp.diabeticRetinopathy = DiabeticRetinopathy;
        cp.retinitisPigmentosa = RetinitisPigmentosa;
        cp.cvdType = float(CvdType);
        cp.cvdSeverity = CvdSeverity;
        defaultGlasses = (LensProfile > 0);
    } else if (Preset == 1) {
        // Frut (Childhood Aphakia)
        cp.aphakia = 1.0;
        cp.lensProfile = 1.0;
        cp.lensPowerD = 13.0;
        cp.nearAddD = 4.0;
        cp.lensCylD = 2.0;
        cp.lensAxisDeg = 123.0;
        cp.astigmatismD = 2.0;
        cp.astigmatismAxisDeg = 123.0;
        cp.vodAcuity = 0.70;
        cp.vosAcuity = 0.15;
        cp.diplopiaH = -2.8;
        cp.diplopiaV = 0.3;
        cp.mlnScale = 1.0;
        cp.phosphenes = 1.0;
        cp.floaters = 1.0;
        defaultGlasses = true;
    } else if (Preset == 2) {
        // Grant (Adult Pseudophakic IOL)
        cp.lensProfile = 5.0;
        cp.lensPowerD = -1.0;
        cp.nearAddD = 3.5;
        cp.lensCylD = 2.0;
        cp.lensAxisDeg = 123.0;
        cp.myopiaD = 1.0;
        cp.astigmatismD = 2.0;
        cp.astigmatismAxisDeg = 123.0;
        cp.vodAcuity = 0.70;
        cp.vosAcuity = 0.15;
        cp.diplopiaH = -2.8;
        cp.diplopiaV = 0.3;
        cp.mlnScale = 1.0;
        cp.phosphenes = 1.0;
        cp.floaters = 1.0;
        defaultGlasses = true;
    } else if (Preset == 3) {
        // Glaucoma
        cp.vodAcuity = 0.90;
        cp.vosAcuity = 0.85;
        cp.glaucoma = 0.55;
    } else if (Preset == 4) {
        // Wet AMD
        cp.floaters = 0.20;
        cp.amd = 0.65;
    } else if (Preset == 5) {
        // Cataracts
        cp.vodAcuity = 0.55;
        cp.vosAcuity = 0.50;
        cp.floaters = 0.30;
        cp.cataract = 0.68;
    } else if (Preset == 6) {
        // Diabetic Retinopathy
        cp.vodAcuity = 0.55;
        cp.vosAcuity = 0.50;
        cp.floaters = 0.55;
        cp.diabeticRetinopathy = 0.65;
    } else if (Preset == 7) {
        // Retinitis Pigmentosa
        cp.vodAcuity = 0.80;
        cp.vosAcuity = 0.80;
        cp.retinitisPigmentosa = 0.65;
    } else if (Preset == 8) {
        // Ocular Albinism
        cp.lensProfile = 6.0;
        cp.lensCylD = 2.0;
        cp.lensAxisDeg = 90.0;
        cp.astigmatismD = 2.0;
        cp.astigmatismAxisDeg = 90.0;
        cp.vodAcuity = 0.25;
        cp.vosAcuity = 0.25;
        cp.albinism = 0.75;
        defaultGlasses = true;
    } else if (Preset == 9) {
        // Deuteranopia
        cp.cvdType = 1.0;
        cp.cvdSeverity = 1.0;
    } else if (Preset == 10) {
        // Achromatopsia
        cp.lensProfile = 6.0;
        cp.vodAcuity = 0.15;
        cp.vosAcuity = 0.15;
        cp.cvdType = 4.0;
        cp.cvdSeverity = 1.0;
        defaultGlasses = true;
    } else if (Preset == 11) {
        // Myopia (-4 D)
        cp.lensProfile = 2.0;
        cp.lensPowerD = -4.0;
        cp.myopiaD = 4.0;
        defaultGlasses = false;
    } else if (Preset == 12) {
        // Astigmatism
        cp.lensProfile = 2.0;
        cp.lensCylD = 2.75;
        cp.lensAxisDeg = 135.0;
        cp.astigmatismD = 2.75;
        cp.astigmatismAxisDeg = 135.0;
        defaultGlasses = false;
    } else if (Preset == 13) {
        // Presbyopia
        cp.lensProfile = 4.0;
        cp.nearAddD = 2.5;
        cp.presbyopiaD = 3.0;
        defaultGlasses = false;
    } else if (Preset == 14) {
        // Low Vision (20/200)
        cp.vodAcuity = 0.10;
        cp.vosAcuity = 0.10;
    }

    applyPresetSeverity(cp, Preset, PresetSeverity);

    if (GlassesMode == 1) cp.glassesOn = (cp.lensProfile > 0.5) ? 1.0 : 0.0;
    else if (GlassesMode == 2) cp.glassesOn = 0.0;
    else cp.glassesOn = defaultGlasses ? 1.0 : 0.0;

    // Resolve Pseudophakic IOL 3-glasses slot (matches resolveIolGlassesOptics in personas.js)
    if (abs(cp.lensProfile - 5.0) < 0.5) {
        cp.iolHalo = 1.0;
        float osExtraBase = cp.myopiaD > 0.05 ? min(0.75, cp.myopiaD * 0.75) : 0.0;
        float osCylBase = cp.astigmatismD > 0.05 ? min(1.5, cp.astigmatismD * 0.75) : 0.0;
        int slot = (cp.glassesOn < 0.5) ? 3 : ((GlassesMode == 1 && IolGlassesSlot == 3) ? 0 : IolGlassesSlot);
        if (slot == 0) {
            // Distance
            cp.osExtraMyopiaD = 0.0;
            cp.osResidualCylD = 0.0;
            cp.frameShape = 3.0; // rounded_rect
            cp.frameColor = 6.0; // navy
        } else if (slot == 1) {
            // Intermediate / Computer (+1.0 D over distance Rx)
            cp.lensPowerD = cp.lensPowerD + 1.0;
            cp.osExtraMyopiaD = 0.0;
            cp.osResidualCylD = 0.0;
            cp.frameShape = 2.0; // rect
            cp.frameColor = 2.0; // charcoal
        } else if (slot == 2) {
            // OTC Reading (+3.50 D spherical, no toric)
            cp.lensPowerD = cp.nearAddD;
            cp.lensCylD = 0.0;
            cp.osExtraMyopiaD = osExtraBase;
            cp.osResidualCylD = osCylBase;
            cp.frameShape = 6.0; // half_eye
            cp.frameColor = 7.0; // burgundy
        } else {
            // Off (Bare IOL)
            cp.glassesOn = 0.0;
            cp.lensPowerD = 0.0;
            cp.lensCylD = 0.0;
            cp.osExtraMyopiaD = osExtraBase;
            cp.osResidualCylD = osCylBase;
        }
    }

    return cp;
}

void computeAcuityTargets(ClinicalParams cp, out float acuityBlurDom, out float acuityBlurNonDom, out float bakedTargetBlur, out float stepUV, out bool passActive) {
    float rawDom = computeAcuityBlurUV(cp.domIsOS > 0.5 ? cp.vosAcuity : cp.vodAcuity);
    acuityBlurNonDom = computeAcuityBlurUV(cp.domIsOS > 0.5 ? cp.vodAcuity : cp.vosAcuity);
    bool hasDip = (abs(cp.diplopiaH) >= 0.01) || (abs(cp.diplopiaV) >= 0.01);
    acuityBlurDom = (cp.aphakia <= 0.5 && !hasDip) ? (rawDom * 0.75 + acuityBlurNonDom * 0.25) : rawDom;

    float targetBlur = max(acuityBlurDom, cp.albinism * cp.albinism * ALBINISM_ACUITY_FLOOR);
    float fovScale = getFovScale();
    float acH = float(VUARBIT_ACUITY_H);
    float sigmaUV = (targetBlur * 0.40) / fovScale;
    float ratio = float(BUFFER_HEIGHT) / acH;
    float sBase = ratio > 1.05 ? (0.46 / acH) : 0.0;
    passActive = (DepthMode != 2)
        && (CompareMode != 2)
        && !(cp.glassesOn < 0.5 && cp.aphakia > 0.5)
        && (targetBlur >= ACUITY_RT_MIN_BLUR)
        && (sigmaUV >= sBase * 1.15);
    float sPass = passActive ? sqrt(max(0.0, sigmaUV * sigmaUV - sBase * sBase)) : 0.0;
    stepUV = sPass / 3.06;
    bakedTargetBlur = passActive ? targetBlur : 0.0;
}

// ============================================================================
// Passes 1..8: Linearize + Depth Pack, Quarter-Res Blur, Ambient, MAR Acuity
// ============================================================================

float4 LinearizePS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target {
    if (DepthMode != 2 && CompareMode == 2) discard;
    float depthM = FallbackDistanceM;
    if (DepthMode != 1) {
        float linD = ReShade::GetLinearizedDepth(uv);
        depthM = clamp(linD * float(RESHADE_DEPTH_LINEARIZATION_FAR_PLANE) * DepthScaleMeters, 0.02, 5000.0);
        // Remap compressed FPS viewmodel depth (<0.25m, e.g. hands/weapons at 2-5cm) to near reading/arm range (~0.22-0.25m)
        if (DepthMode == 0 && depthM < 0.25) depthM = 0.22 + depthM * (0.03 / 0.25);
    }
    if (DepthMode == 2) return float4(0.0, 0.0, 0.0, depthM);
    float3 disp = tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb;
    float3 lin = displayToLinearHdr(disp);
    return float4(lin, depthM);
}

float4 DownQuarterPS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target {
    if (DepthMode == 2 || CompareMode == 2) discard;
    float2 d = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
    float3 c =
        tex2Dlod(SamplerLinear, float4(clamp(uv + float2(-d.x, -d.y), 0.001, 0.999), 0.0, 0.0)).rgb +
        tex2Dlod(SamplerLinear, float4(clamp(uv + float2( d.x, -d.y), 0.001, 0.999), 0.0, 0.0)).rgb +
        tex2Dlod(SamplerLinear, float4(clamp(uv + float2(-d.x,  d.y), 0.001, 0.999), 0.0, 0.0)).rgb +
        tex2Dlod(SamplerLinear, float4(clamp(uv + float2( d.x,  d.y), 0.001, 0.999), 0.0, 0.0)).rgb;
    return float4(c * 0.25, 1.0);
}

float4 BlurHPS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target {
    if (DepthMode == 2 || CompareMode == 2) discard;
    float aspect = float(BUFFER_ASPECT_RATIO);
    float2 stepVec = float2(0.0042 / max(aspect, 0.5), 0.0);
    float3 acc = float3(0.0, 0.0, 0.0);
    float wSum = 0.0;
    [unroll]
    for (int i = -7; i <= 7; i++) {
        float fi = float(i);
        float w = exp(-0.5 * (fi * fi) / (3.3 * 3.3));
        acc += tex2Dlod(SamplerBlurV, float4(clamp(uv + stepVec * fi, 0.002, 0.998), 0.0, 0.0)).rgb * w;
        wSum += w;
    }
    return float4(acc / wSum, 1.0);
}

float4 BlurVPS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target {
    if (DepthMode == 2 || CompareMode == 2) discard;
    float2 stepVec = float2(0.0, 0.0042);
    float3 acc = float3(0.0, 0.0, 0.0);
    float wSum = 0.0;
    [unroll]
    for (int i = -7; i <= 7; i++) {
        float fi = float(i);
        float w = exp(-0.5 * (fi * fi) / (3.3 * 3.3));
        acc += tex2Dlod(SamplerBlurH, float4(clamp(uv + stepVec * fi, 0.002, 0.998), 0.0, 0.0)).rgb * w;
        wSum += w;
    }
    return float4(acc / wSum, 1.0);
}

// 4x4 luminance map averaging a 16x16 grid (256 samples = 100% of frame via 4 bilinear reads)
float4 AmbientPS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target {
    if (!AutoAmbient || DepthMode == 2 || CompareMode == 2) discard;
    float lSum = 0.0;
    [unroll]
    for (int y = 0; y < 4; y++) {
        [unroll]
        for (int x = 0; x < 4; x++) {
            float2 sUv = clamp(uv + float2(float(x) - 1.5, float(y) - 1.5) * (1.0 / 16.0), 0.005, 0.995);
            float3 c = tex2Dlod(SamplerBlurV, float4(sUv, 0.0, 0.0)).rgb;
            lSum += dot(c, float3(0.2126, 0.7152, 0.0722));
        }
    }
    return float4(lSum * 0.0625, 0.0, 0.0, 1.0);
}

float4 AcuityDownPS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target {
    ClinicalParams cp = resolveParams();
    float aDom, aNonDom, bakedR, stepUV;
    bool active;
    computeAcuityTargets(cp, aDom, aNonDom, bakedR, stepUV, active);
    if (!active) discard;

    float ratio = float(BUFFER_HEIGHT) / float(VUARBIT_ACUITY_H);
    float2 d = ratio > 1.05 ? float2(0.25 / float(VUARBIT_ACUITY_W), 0.25 / float(VUARBIT_ACUITY_H)) : float2(0.0, 0.0);
    float3 c0 = sqrt(max(tex2Dlod(SamplerLinear, float4(clamp(uv + float2(-d.x, -d.y), float2(0.001, 0.001), float2(0.999, 0.999)), 0.0, 0.0)).rgb, float3(0.0, 0.0, 0.0)));
    float3 c1 = sqrt(max(tex2Dlod(SamplerLinear, float4(clamp(uv + float2( d.x, -d.y), float2(0.001, 0.001), float2(0.999, 0.999)), 0.0, 0.0)).rgb, float3(0.0, 0.0, 0.0)));
    float3 c2 = sqrt(max(tex2Dlod(SamplerLinear, float4(clamp(uv + float2(-d.x,  d.y), float2(0.001, 0.001), float2(0.999, 0.999)), 0.0, 0.0)).rgb, float3(0.0, 0.0, 0.0)));
    float3 c3 = sqrt(max(tex2Dlod(SamplerLinear, float4(clamp(uv + float2( d.x,  d.y), float2(0.001, 0.001), float2(0.999, 0.999)), 0.0, 0.0)).rgb, float3(0.0, 0.0, 0.0)));
    return float4((c0 + c1 + c2 + c3) * 0.25, 1.0);
}

float4 AcuityHPS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target {
    ClinicalParams cp = resolveParams();
    float aDom, aNonDom, bakedR, stepUV;
    bool active;
    computeAcuityTargets(cp, aDom, aNonDom, bakedR, stepUV, active);
    if (!active) discard;

    float aspect = max(float(BUFFER_ASPECT_RATIO), 0.5);
    float2 stepVec = float2(stepUV / aspect, 0.0);
    float3 acc = float3(0.0, 0.0, 0.0);
    float wSum = 0.0;
    [unroll]
    for (int i = -7; i <= 7; i++) {
        float fi = float(i);
        float w = exp(-0.5 * (fi * fi) / (3.3 * 3.3));
        acc += tex2Dlod(SamplerAcuityV, float4(clamp(uv + stepVec * fi, 0.002, 0.998), 0.0, 0.0)).rgb * w;
        wSum += w;
    }
    return float4(acc / wSum, 1.0);
}

float4 AcuityVPS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target {
    ClinicalParams cp = resolveParams();
    float aDom, aNonDom, bakedR, stepUV;
    bool active;
    computeAcuityTargets(cp, aDom, aNonDom, bakedR, stepUV, active);
    if (!active) discard;

    float2 stepVec = float2(0.0, stepUV);
    float3 acc = float3(0.0, 0.0, 0.0);
    float wSum = 0.0;
    [unroll]
    for (int i = -7; i <= 7; i++) {
        float fi = float(i);
        float w = exp(-0.5 * (fi * fi) / (3.3 * 3.3));
        acc += tex2Dlod(SamplerAcuityH, float4(clamp(uv + stepVec * fi, 0.002, 0.998), 0.0, 0.0)).rgb * w;
        wSum += w;
    }
    float3 outCol = acc / wSum;
    return float4(outCol * outCol, 1.0);
}

// ============================================================================
// Clinical Optical Helpers (Ported from vision.frag.glsl)
// ============================================================================

float2 uvOffsetFromYUp(float2 offYUp, float aspect, float invFovScale) {
    return float2(offYUp.x / aspect, -offYUp.y) * invFovScale;
}

float2 uvFromP(float2 pYUp, float aspect, float invFovScale) {
    return float2((pYUp.x * invFovScale) / aspect + 0.5, 0.5 - (pYUp.y * invFovScale));
}

float sampleDepthM(float2 uv) {
    return tex2Dlod(SamplerLinearPoint, float4(clamp(uv, 0.001, 0.999), 0.0, 0.0)).a;
}

float3 sampleColorEye(float2 uv, bool useBakedAcuity) {
    float2 cUv = clamp(uv, 0.001, 0.999);
    return useBakedAcuity
        ? tex2Dlod(SamplerAcuityV, float4(cUv, 0.0, 0.0)).rgb
        : tex2Dlod(SamplerLinear, float4(cUv, 0.0, 0.0)).rgb;
}

float3 sampleBlurEye(float2 uv) {
    return tex2Dlod(SamplerBlurV, float4(clamp(uv, 0.003, 0.997), 0.0, 0.0)).rgb;
}

// Photopsia micro-flashes
float3 flashLayer(float2 coord, float t, float sparkScale, float speedScale, float seedOff) {
    float2 cell = floor(coord);
    float2 f = frac(coord);

    float period = (0.18 + hash12(cell + float2(seedOff, 1.7)) * 0.28) / speedScale;
    float phaseOff = hash12(cell + float2(seedOff, 4.3)) * period;
    float ts = t + phaseOff;
    float cycle = floor(ts / period);
    float age = ts - cycle * period;

    float peakT = 0.015 / speedScale;
    float u = age / peakT;
    float env = (u > 0.0 && u < 6.0) ? (u * exp(1.0 - u)) : 0.0;

    float fireRoll = hash12(cell * 1.37 + float2(cycle * 7.3, seedOff));
    if (env < 0.005 || fireRoll > 0.14) return float3(0.0, 0.0, 0.0);

    float2 center = float2(
        0.16 + 0.68 * hash12(cell + float2(cycle * 11.1, seedOff + 2.1)),
        0.16 + 0.68 * hash12(cell + float2(cycle * 17.7, seedOff + 5.9))
    );
    float2 d = f - center;
    float r = sparkScale * (0.65 + 0.65 * hash12(cell + float2(cycle, seedOff + 8.3)));
    float dotMask = exp(-dot(d, d) / max(1e-5, r * r));

    float3 raw = hash32(cell * 2.13 + float2(cycle * 9.1, seedOff));
    float3 vivid = float3(
        sstep(0.10, 0.88, raw.r),
        sstep(0.10, 0.88, raw.g),
        sstep(0.10, 0.88, raw.b)
    );
    float luma = dot(vivid, float3(0.299, 0.587, 0.114));
    float3 tint = lerp(float3(luma, luma, luma), lerp(float3(0.95, 0.97, 1.0), vivid, 0.92), 0.84);

    return tint * dotMask * env * 0.10;
}

float3 computeFlashPhosphenes(float2 px, float t) {
    float2x2 rot1 = float2x2(0.92, 0.39, -0.39, 0.92);
    float2x2 rot2 = float2x2(0.60, -0.80, 0.80, 0.60);
    float3 fine = flashLayer(mul(rot1, px) / 16.0, t, 0.12, 1.15, 3.1);
    float3 mid  = flashLayer(mul(rot2, px) / 30.0, t, 0.13, 0.85, 19.7) * 0.72;
    return fine + mid;
}

// Pseudophakic IOL positive dysphotopsia halos
float3 sampleIolHalo(float2 baseUv, float iolHalo, float ambientLight, float aspect, float invFovScale) {
    if (iolHalo <= 0.01) return float3(0.0, 0.0, 0.0);
    float iolLo = lerp(1.05, 1.80, saturate(ambientLight));
    float iolHi = lerp(2.25, 3.05, saturate(ambientLight));
    float3 iolGlow = sampleBlurEye(baseUv);
    float glowLuma = dot(iolGlow, float3(0.2126, 0.7152, 0.0722));
    if (glowLuma < iolLo * 0.40) return float3(0.0, 0.0, 0.0);

    float gB = pow(max(sstep(iolLo * 0.55, iolHi * 0.90, glowLuma), 1e-6), 1.5);
    float3 ringAcc = float3(0.0, 0.0, 0.0);
    const int IOL_TAPS = 8;
    int iolTaps = FastOptics ? 4 : IOL_TAPS;
    float fIolTaps = float(iolTaps);
    float ringR = 0.0155;
    for (int k = 0; k < IOL_TAPS; k++) {
        if (k >= iolTaps) break;
        float ang = float(k) * (TWO_PI / fIolTaps);
        float2 uvR = baseUv + uvOffsetFromYUp(float2(cos(ang), sin(ang)) * ringR, aspect, invFovScale);
        float3 cR = sampleBlurEye(uvR);
        float bR = pow(max(sstep(iolLo * 0.65, iolHi * 0.90, dot(cR, float3(0.2126, 0.7152, 0.0722))), 1e-6), 1.5);
        ringAcc += cR * bR;
    }
    return (ringAcc * (0.20 / fIolTaps) + iolGlow * gB * 0.14) * iolHalo;
}

// Shared HOA glare streaks + wide halo (used by OD and OS)
float3 sampleHoaStreaks(
    float2 baseUv,
    float2 astDir,
    float ambientLight,
    float angleSeed,
    float radBase,
    float radSpan,
    float decay,
    float gainScale,
    float haloGain,
    int blurCutFast,
    int blurCutFull,
    float aspect,
    float invFovScale,
    out float hoaLo,
    out float hoaHi,
    out float jitter
) {
    hoaLo = lerp(1.05, 1.65, saturate(ambientLight));
    hoaHi = lerp(2.20, 2.75, saturate(ambientLight));
    jitter = frac(angleSeed * 0.15915494);
    float3 flare = float3(0.0, 0.0, 0.0);
    const int STREAK_STEPS = 8;
    int streakSteps = FastOptics ? 4 : STREAK_STEPS;
    float streakGain = float(STREAK_STEPS) / float(streakSteps);
    int streakBlurCut = FastOptics ? blurCutFast : blurCutFull;
    for (int s = 0; s < STREAK_STEPS; s++) {
        if (s >= streakSteps) break;
        float t = (float(s) + jitter) / float(streakSteps);
        float rad = radBase + t * t * radSpan;
        float w = exp(-t * decay) * gainScale * streakGain;
        float2 dA = uvOffsetFromYUp(astDir * rad, aspect, invFovScale);
        float3 cPos = s >= streakBlurCut ? sampleBlurEye(baseUv + dA) : sampleColorEye(baseUv + dA, false);
        float3 cNeg = s >= streakBlurCut ? sampleBlurEye(baseUv - dA) : sampleColorEye(baseUv - dA, false);
        float loS = s >= streakBlurCut ? hoaLo * 0.55 : hoaLo;
        float hiS = s >= streakBlurCut ? hoaHi * 0.85 : hoaHi;
        float bPos = pow(max(sstep(loS, hiS, dot(cPos, float3(0.2126, 0.7152, 0.0722))), 1e-6), 1.5);
        float bNeg = pow(max(sstep(loS, hiS, dot(cNeg, float3(0.2126, 0.7152, 0.0722))), 1e-6), 1.5);
        flare += (cPos * bPos + cNeg * bNeg) * w;
    }
    float3 haloBase = sampleBlurEye(baseUv);
    float haloB = pow(max(sstep(hoaLo * 0.45, hoaHi * 0.85, dot(haloBase, float3(0.2126, 0.7152, 0.0722))), 1e-6), 1.5);
    return flare + haloBase * haloB * haloGain;
}

// Primary eye sampling (MAR acuity + bilateral depth-guarded Vogel disk CoC + quarter-res heavy blur + HOA streaks)
float3 sampleOD(
    float2 baseUv,
    float centerDepth,
    float depthCocShare,
    float isoBlurUV,
    float remIsoBlur,
    bool useBakedAcuity,
    float neuralMix,
    float astBlurUV,
    float2 astDir,
    float hoaStrength,
    float iolHalo,
    float motionSmearUV,
    float chromaShiftUV,
    float2 radialDir,
    float veilAmount,
    float angleSeed,
    float eyeAphakia,
    float ambientLight,
    float aspect,
    float invFovScale
) {
    float2 perpDir = float2(-astDir.y, astDir.x);
    float3 col = sampleColorEye(baseUv, useBakedAcuity);

    if (chromaShiftUV > 0.0003) {
        float2 cOff = uvOffsetFromYUp(radialDir * chromaShiftUV, aspect, invFovScale);
        col.r = sampleColorEye(baseUv + cOff, useBakedAcuity).r;
        col.b = sampleColorEye(baseUv - cOff, useBakedAcuity).b;
    }

    float heavyBlurMix = sstep(0.010, 0.022, remIsoBlur);
    float fineBlurUV = min(remIsoBlur, 0.012);
    float blurDrive = fineBlurUV + astBlurUV + motionSmearUV;

    if (heavyBlurMix < 0.995 && blurDrive > 0.00012) {
        float3 acc = float3(0.0, 0.0, 0.0);
        float3 accSq = float3(0.0, 0.0, 0.0);
        float wSum = 0.0;
        const int MAX_TAPS = 16;
        int tapCount = FastOptics ? 8 : ((fineBlurUV + astBlurUV) > 0.0035 ? 16 : 12);
        float fTaps = float(tapCount);
        float bokehFlat = sstep(0.15, 0.40, depthCocShare);
        float neuralPool = neuralMix * (1.0 - bokehFlat);
        float diskSeed = lerp(angleSeed, 0.0, neuralPool);
        for (int i = 0; i < MAX_TAPS; i++) {
            if (i >= tapCount) break;
            float fi = float(i);
            float r = sqrt((fi + 0.5) / fTaps);
            float theta = fi * 2.39996323 + diskSeed;
            float2 disk = float2(cos(theta), sin(theta)) * r;
            float dAst = dot(disk, astDir);
            float dPerp = dot(disk, perpDir);
            float2 astOff = astDir * (dAst * astBlurUV) + perpDir * (dPerp * astBlurUV * 0.25);
            float2 offYUp = disk * fineBlurUV + astOff + float2(disk.x * motionSmearUV, 0.0);
            float2 tapUv = clamp(baseUv + uvOffsetFromYUp(offYUp, aspect, invFovScale), 0.001, 0.999);
            float w = lerp(exp(-2.2 * r * r), 1.0, bokehFlat);
            if (depthCocShare > 0.25 && fineBlurUV > 0.0028) {
                float fgIntrude = sstep(0.10, 0.32, centerDepth - sampleDepthM(tapUv));
                w *= (1.0 - 0.90 * depthCocShare * fgIntrude);
            }
            float3 tapCol = sampleColorEye(tapUv, useBakedAcuity);
            acc += tapCol * w;
            if (neuralPool > 0.005) {
                accSq += sqrt(max(tapCol, float3(0.0, 0.0, 0.0))) * w;
            }
            wSum += w;
        }
        float3 blurred = wSum > 0.001 ? (acc / wSum) : col;
        if (neuralPool > 0.005 && wSum > 0.001) {
            float3 pMean = accSq / wSum;
            blurred = lerp(blurred, pMean * pMean, neuralPool);
        }
        col = lerp(col, blurred, sstep(0.00012, 0.00045, blurDrive));
    }

    if (heavyBlurMix > 0.005) {
        float extraR = max(0.0, isoBlurUV - 0.022) * 0.65;
        float3 heavy = float3(0.0, 0.0, 0.0);
        for (int j = 0; j < 4; j++) {
            float ang = float(j) * 1.5707963 + angleSeed * 0.5;
            float2 hOffYUp = float2(cos(ang), sin(ang)) * extraR + astDir * (cos(ang) * astBlurUV * 0.5);
            heavy += sampleBlurEye(baseUv + uvOffsetFromYUp(hOffYUp, aspect, invFovScale));
        }
        heavy *= 0.25;
        col = lerp(col, heavy, heavyBlurMix);
    }

    if (heavyBlurMix < 0.85 && astBlurUV > 0.0001) {
        float2 astEdgeOff = uvOffsetFromYUp(astDir * astBlurUV, aspect, invFovScale);
        float3 astGhost = 0.5 * (
            sampleColorEye(baseUv + astEdgeOff, useBakedAcuity) +
            sampleColorEye(baseUv - astEdgeOff, useBakedAcuity)
        );
        col = lerp(col, astGhost, 0.06 * (1.0 - heavyBlurMix));
    }

    if (hoaStrength > 0.01) {
        float hoaLo, hoaHi, jitter;
        float3 flare = sampleHoaStreaks(
            baseUv, astDir, ambientLight, angleSeed, 0.002, 0.032, 2.30, 0.068, 0.24,
            2, 5, aspect, invFovScale, hoaLo, hoaHi, jitter
        );

        if (eyeAphakia > 0.5) {
            float2 comaAxis = normalize(astDir + float2(0.28, -0.46));
            const int COMA_STEPS = 3;
            int comaSteps = FastOptics ? 2 : COMA_STEPS;
            float comaGain = float(COMA_STEPS) / float(comaSteps);
            for (int jc = 0; jc < COMA_STEPS; jc++) {
                if (jc >= comaSteps) break;
                float ct = (float(jc) + 0.4 + jitter * 0.6) / float(comaSteps);
                float3 comaCol = sampleColorEye(baseUv + uvOffsetFromYUp(comaAxis * (0.004 + ct * 0.018), aspect, invFovScale), false);
                float comaB = pow(max(sstep(hoaLo, hoaHi, dot(comaCol, float3(0.2126, 0.7152, 0.0722))), 1e-6), 1.5);
                flare += comaCol * comaB * exp(-ct * 2.2) * 0.035 * comaGain;
            }
        }
        col += flare * hoaStrength;
    }

    col += sampleIolHalo(baseUv, iolHalo, ambientLight, aspect, invFovScale);
    col += float3(0.98, 0.96, 0.92) * veilAmount;
    return col;
}

// Non-dominant eye sampling for diplopia ghost
float3 sampleOS(
    float2 baseUv,
    float isoBlurUV,
    float bakedAcuityUV,
    float neuralMix,
    float motionSmearUV,
    float2 astDirOS,
    float hoaOS,
    float iolHaloOS,
    float veilAmount,
    float angleSeed,
    float ambientLight,
    float aspect,
    float invFovScale
) {
    float3 col = float3(0.0, 0.0, 0.0);
    float osDiskSeed = lerp(angleSeed, 0.0, neuralMix);
    bool useBakedOS = bakedAcuityUV > 0.0001;
    float remOsBlur = useBakedOS
        ? sqrt(max(0.0, isoBlurUV * isoBlurUV - bakedAcuityUV * bakedAcuityUV))
        : isoBlurUV;
    float heavyBlurMix = sstep(0.0085, 0.022, remOsBlur);
    float fineBlurUV = min(remOsBlur, 0.013);

    if (useBakedOS && fineBlurUV + motionSmearUV <= 0.00012 && heavyBlurMix < 0.005) {
        col = sampleColorEye(baseUv, true);
    } else if (heavyBlurMix < 0.995) {
        const int TAPS = 8;
        int osTaps = FastOptics ? 4 : TAPS;
        float fOsTaps = float(osTaps);
        float rx = fineBlurUV + motionSmearUV;
        float ry = fineBlurUV;
        float3 colSq = float3(0.0, 0.0, 0.0);
        for (int i = 0; i < TAPS; i++) {
            if (i >= osTaps) break;
            float fi = float(i);
            float r = sqrt((fi + 0.5) / fOsTaps);
            float theta = fi * 2.39996323 + osDiskSeed;
            float2 offYUp = float2(cos(theta) * rx, sin(theta) * ry) * r;
            float3 tapCol = sampleColorEye(baseUv + uvOffsetFromYUp(offYUp, aspect, invFovScale), useBakedOS);
            col += tapCol;
            if (neuralMix > 0.005) colSq += sqrt(max(tapCol, float3(0.0, 0.0, 0.0)));
        }
        col /= fOsTaps;
        if (neuralMix > 0.005) {
            float3 pMean = colSq / fOsTaps;
            col = lerp(col, pMean * pMean, neuralMix);
        }
    }
    if (heavyBlurMix > 0.005) {
        col = lerp(col, sampleBlurEye(baseUv), heavyBlurMix);
    }

    if (hoaOS > 0.01) {
        float hoaLo, hoaHi, jitter;
        float3 flareOS = sampleHoaStreaks(
            baseUv, astDirOS, ambientLight, angleSeed, 0.0025, 0.036, 2.40, 0.078, 0.28,
            1, 2, aspect, invFovScale, hoaLo, hoaHi, jitter
        );
        col += flareOS * hoaOS;
    }

    col += sampleIolHalo(baseUv, iolHaloOS, ambientLight, aspect, invFovScale);
    col += float3(0.98, 0.96, 0.92) * veilAmount;
    return col;
}

// Machado (2009) linear-RGB CVD & Achromatopsia
float3 applyMachadoCvdLinear(float3 linCol, float cvdType, float cvdSeverity) {
    if (cvdSeverity <= 0.005 || cvdType <= 0.5) return linCol;
    float3 cvdCol;
    if (cvdType < 1.5) {
        cvdCol = float3(
            dot(float3(0.367322, 0.860646, -0.227968), linCol),
            dot(float3(0.280085, 0.672501,  0.047413), linCol),
            dot(float3(-0.011820, 0.042940, 0.968881), linCol)
        );
    } else if (cvdType < 2.5) {
        cvdCol = float3(
            dot(float3(0.152286, 1.052583, -0.204868), linCol),
            dot(float3(0.114503, 0.786281,  0.099216), linCol),
            dot(float3(-0.003882, -0.048116, 1.051998), linCol)
        );
    } else if (cvdType < 3.5) {
        cvdCol = float3(
            dot(float3(1.255528, -0.076749, -0.178779), linCol),
            dot(float3(-0.078411, 0.930809,  0.147602), linCol),
            dot(float3(0.004733,  0.691367,  0.303900), linCol)
        );
    } else {
        float rodY = dot(linCol, float3(0.05, 0.62, 0.33));
        cvdCol = float3(rodY, rodY, rodY);
    }
    return lerp(linCol, clamp(cvdCol, float3(0.0, 0.0, 0.0), float3(4.0, 4.0, 4.0)), saturate(cvdSeverity));
}

float3 sampleScatterBlur(float2 uv, float spread, float centerW, float inW, float outW, float aspect, float invFovScale) {
    float3 center = sampleBlurEye(uv);
    if (FastOptics) {
        float sFast = spread * 0.48;
        float3 ringFast =
            sampleBlurEye(uv + uvOffsetFromYUp(float2( sFast,  sFast), aspect, invFovScale)) +
            sampleBlurEye(uv + uvOffsetFromYUp(float2(-sFast,  sFast), aspect, invFovScale)) +
            sampleBlurEye(uv + uvOffsetFromYUp(float2( sFast, -sFast), aspect, invFovScale)) +
            sampleBlurEye(uv + uvOffsetFromYUp(float2(-sFast, -sFast), aspect, invFovScale));
        return center * centerW + ringFast * (inW + outW);
    }
    float sIn = spread * 0.50;
    float sDiag = spread * 0.7071068;
    float3 ringIn =
        sampleBlurEye(uv + uvOffsetFromYUp(float2( sIn,  0.0), aspect, invFovScale)) +
        sampleBlurEye(uv + uvOffsetFromYUp(float2(-sIn,  0.0), aspect, invFovScale)) +
        sampleBlurEye(uv + uvOffsetFromYUp(float2( 0.0,  sIn), aspect, invFovScale)) +
        sampleBlurEye(uv + uvOffsetFromYUp(float2( 0.0, -sIn), aspect, invFovScale));
    float3 ringOut =
        sampleBlurEye(uv + uvOffsetFromYUp(float2( sDiag,  sDiag), aspect, invFovScale)) +
        sampleBlurEye(uv + uvOffsetFromYUp(float2(-sDiag,  sDiag), aspect, invFovScale)) +
        sampleBlurEye(uv + uvOffsetFromYUp(float2( sDiag, -sDiag), aspect, invFovScale)) +
        sampleBlurEye(uv + uvOffsetFromYUp(float2(-sDiag, -sDiag), aspect, invFovScale));
    return center * centerW + ringIn * inW + ringOut * outW;
}

float3 computeAmdMasks(float2 pFovea, float amd) {
    float rFov = length(pFovea);
    float ang = rFov > 1e-4 ? atan2(pFovea.y, pFovea.x) : 0.0;
    float irreg = 1.0 + 0.18 * sin(ang * 3.0 + 0.7) + 0.11 * cos(ang * 5.0 - 1.2);
    float scotomaR = (0.032 + 0.128 * amd) * irreg;
    float scotomaMask = 1.0 - sstep(scotomaR * 0.24, scotomaR, rFov);
    float coreMask = 1.0 - sstep(scotomaR * 0.12, scotomaR * 0.72, rFov);
    return float3(scotomaMask, coreMask, scotomaR);
}

float3 evalGlaucomaEye(float2 pFovea, float gRaw, float eyeSign) {
    float g = saturate(gRaw);
    if (g <= 0.005) return float3(0.0, 0.0, 0.0);
    // OD (+1): nasal = left (-x), temporal = right (+x); OS (-1): mirrored with natural inter-eye asymmetry
    float nasalX = -pFovea.x * eyeSign;
    float r = length(pFovea);
    float gAng = r > 1e-4 ? atan2(pFovea.y, nasalX) : 0.0;
    float isOS = step(0.0, -eyeSign);
    float phase = isOS * 1.65;

    float patchTex = clamp(
        0.88 + 0.14 * sin(gAng * 3.0 + 0.7 + phase) * cos(r * 11.0 - 0.4 + phase * 0.5)
             + 0.10 * sin(nasalX * 9.0 + pFovea.y * 8.0 + 0.5 + phase),
        0.72,
        1.12
    );

    // Horizontal nasal raphe with subtle organic undulation (RNFL bundles respect y = 0 nasally)
    float rapheY = pFovea.y + 0.018 * sin(nasalX * 11.0 + phase);
    float supRaphe = sstep(-0.028, 0.038, rapheY);
    float infRaphe = 1.0 - sstep(-0.038, 0.028, rapheY);

    // Superior Bjerrum arcuate + superior Ronne nasal step (dominant in OD, slightly shifted in OS)
    float supWeight = lerp(1.0, 0.86, isOS);
    float supArcW = lerp(0.085, 0.185, sstep(0.15, 0.78, g));
    float rSupArc = length(float2((nasalX - 0.04) * 0.78, (pFovea.y - (0.02 + 0.03 * isOS)) * 1.05));
    float dSupArc = (rSupArc - (0.25 + 0.02 * isOS)) / supArcW;
    float supDiscReach = sstep(-0.28, -0.02, nasalX);
    float supArcuate = exp(-(dSupArc * dSupArc)) * supRaphe * supDiscReach * patchTex;

    float nasalEdge = lerp(0.32, 0.10, sstep(0.12, 0.72, g));
    float supNasalStep = supRaphe * sstep(nasalEdge, nasalEdge + 0.18, nasalX)
        * sstep(0.14, 0.28, r) * patchTex;
    float supField = saturate(max(supArcuate, supNasalStep * sstep(0.12, 0.52, g)))
        * sstep(0.03, 0.44, g) * supWeight;

    // Asymmetric inferior arcuate + inferior-nasal step (emerges earlier in OS for non-mirrored bilateral POAG)
    float infStart = lerp(0.38, 0.18, isOS);
    float infOnset = sstep(infStart, infStart + 0.40, g);
    float infArcW = lerp(0.08, 0.175, sstep(0.32, 0.86, g));
    float rInfArc = length(float2((nasalX - 0.06) * 0.80, (pFovea.y + 0.04) * 1.08));
    float dInfArc = (rInfArc - 0.28) / infArcW;
    float infArcuate = exp(-(dInfArc * dInfArc)) * infRaphe * sstep(-0.20, 0.10, nasalX) * patchTex;
    float infNasalEdge = lerp(0.26, 0.16, isOS);
    float infNasalStep = infRaphe * sstep(infNasalEdge, infNasalEdge + 0.18, nasalX)
        * sstep(0.18, 0.32, r) * patchTex;
    float infField = saturate(max(infArcuate * 0.92, infNasalStep * 0.88)) * infOnset;

    // Advanced constriction (>56%): spares temporal crescent & central macular island until late stage (>80%)
    float adv = sstep(0.56, 0.95, g);
    float tempCrescent = sstep(0.22, 0.46, -nasalX) * (1.0 - sstep(0.16, 0.34, abs(pFovea.y)))
        * (1.0 - sstep(0.76, 0.94, g));
    float constrictR = lerp(0.58, 0.03, adv);
    float constrictW = lerp(0.22, 0.055, adv);
    float effR = r + max(0.0, nasalX) * 0.16 - tempCrescent * 0.28;
    float advPeriph = sstep(constrictR, constrictR + constrictW, effR) * sstep(0.50, 0.82, g);

    // Central foveal preservation until late-stage macular split (>70%)
    float foveaClearR = lerp(0.132, 0.015, sstep(0.70, 0.96, g));
    float foveaGuard = sstep(foveaClearR * 0.70, foveaClearR * 1.35, r);

    float rawLoss = max(max(supField, infField), advPeriph);
    float totalBlind = sstep(0.92, 1.0, g);
    float lossMask = saturate(max(rawLoss * foveaGuard, totalBlind));

    float endStage = sstep(0.72, 0.96, g);
    float outerDark = saturate(lossMask * sstep(lerp(0.26, 0.02, endStage), lerp(0.54, 0.10, endStage), r) * endStage * 0.92);
    return float3(lossMask, outerDark, totalBlind);
}

float3 computeGlaucomaMasks(float2 pFovea, float glaucoma, float domIsOS) {
    float domSign = lerp(1.0, -1.0, step(0.5, domIsOS));
    float3 mA = evalGlaucomaEye(pFovea, glaucoma, domSign);
    // 2D binocular screen-space: Crabb & Viswanathan (2005) Integrated Visual Field + binocular summation/rivalry carry
    float3 mB = evalGlaucomaEye(pFovea, glaucoma, -domSign);
    float fellowCarry = lerp(0.28, 0.78, sstep(0.05, 0.70, saturate(glaucoma)));
    float lossMask = saturate(max(min(mA.x, mB.x), max(mA.x, mB.x) * fellowCarry));
    float outerDark = saturate(max(min(mA.y, mB.y), max(mA.y, mB.y) * fellowCarry * 0.85));
    float totalBlind = min(mA.z, mB.z);
    return float3(lossMask, outerDark, totalBlind);
}

float3 capScotomaTap(float3 c) {
    float y = max(0.0, dot(c, float3(0.2126, 0.7152, 0.0722)));
    float softY = y <= 1.45 ? y : (1.45 + (y - 1.45) / (1.0 + (y - 1.45) * 4.0));
    return y > 1e-4 ? c * (softY / y) : float3(0.0, 0.0, 0.0);
}

float4 computeRpMasks(float2 pFovea, float rp, float dimness) {
    float r = length(pFovea);
    float tunnelR = lerp(0.64, 0.0, pow(max(rp, 1e-6), 0.85)) * (1.0 - dimness * 0.32 * rp);
    float edgeW = lerp(0.18, 0.045, rp);
    float blurBand = sstep(max(0.0, tunnelR - edgeW * 0.55), tunnelR + edgeW * 0.35, r);
    float tunnelMask = sstep(tunnelR, tunnelR + edgeW, r);
    float ringD = (r - 0.34) / 0.11;
    float ringScotoma = exp(-(ringD * ringD)) * sstep(0.08, 0.35, rp) * (1.0 - sstep(0.45, 0.72, rp)) * 0.65;
    float totalRpBlind = sstep(0.93, 1.0, rp);
    float rpDead = max(max(tunnelMask, ringScotoma * 0.70), totalRpBlind);
    return float4(blurBand, tunnelMask, ringScotoma, rpDead);
}

float3 applyLinearPathologies(
    float3 linCol,
    float2 uv,
    float2 p,
    float2 pFovea,
    float sunFilter,
    float3 specMult,
    float3 specAdd,
    ClinicalParams cp,
    float ambientLight,
    float eyelidLight,
    float2 mlnOffsetUV,
    float uTime,
    float aspect,
    float invFovScale,
    inout float retinalVis
) {
    float3 sunTint = lerp(float3(1.0, 1.0, 1.0), float3(0.34, 0.27, 0.14), sunFilter);
    linCol = linCol * sunTint * specMult + specAdd;

    // 1. Cataracts
    if (cp.cataract > 0.005) {
        float spread = 0.014 + 0.020 * cp.cataract;
        float3 wideScatter = sampleScatterBlur(uv, spread, 0.24, 0.12, 0.07, aspect, invFovScale) * sunTint;
        float lpMix = sstep(0.84, 1.0, cp.cataract);
        if (lpMix > 0.005) {
            float3 lpDiffuse =
                sampleBlurEye(uv + uvOffsetFromYUp(float2( 0.09,  0.00), aspect, invFovScale)) +
                sampleBlurEye(uv + uvOffsetFromYUp(float2(-0.09,  0.00), aspect, invFovScale)) +
                sampleBlurEye(uv + uvOffsetFromYUp(float2( 0.00,  0.09), aspect, invFovScale)) +
                sampleBlurEye(uv + uvOffsetFromYUp(float2( 0.00, -0.09), aspect, invFovScale));
            if (FastOptics) {
                wideScatter = lerp(wideScatter, (lpDiffuse * 0.25) * sunTint, lpMix * 0.92);
            } else {
                lpDiffuse +=
                    sampleBlurEye(uv + uvOffsetFromYUp(float2( 0.14,  0.14), aspect, invFovScale)) +
                    sampleBlurEye(uv + uvOffsetFromYUp(float2(-0.14,  0.14), aspect, invFovScale)) +
                    sampleBlurEye(uv + uvOffsetFromYUp(float2( 0.14, -0.14), aspect, invFovScale)) +
                    sampleBlurEye(uv + uvOffsetFromYUp(float2(-0.14, -0.14), aspect, invFovScale));
                wideScatter = lerp(wideScatter, (lpDiffuse * 0.125) * sunTint, lpMix * 0.92);
            }
        }
        float scatterLuma = dot(wideScatter, float3(0.2126, 0.7152, 0.0722));
        float glareLo = lerp(0.14, 0.32, saturate(ambientLight));
        float glareHi = lerp(0.68, 1.35, saturate(ambientLight));
        float glareBoost = sstep(glareLo, glareHi, scatterLuma) * cp.cataract;
        float3 polyA = sampleBlurEye(uv + uvOffsetFromYUp(float2( 0.009, 0.005), aspect, invFovScale)) * sunTint;
        float3 polyB = sampleBlurEye(uv + uvOffsetFromYUp(float2(-0.007, 0.008), aspect, invFovScale)) * sunTint;
        float polyGain = cp.cataract * (1.0 - sstep(0.82, 0.98, cp.cataract)) * 0.22;
        float3 polyGhost = (
            polyA * sstep(0.65, 1.8, dot(polyA, float3(0.2126, 0.7152, 0.0722))) +
            polyB * sstep(0.65, 1.8, dot(polyB, float3(0.2126, 0.7152, 0.0722)))
        ) * polyGain;
        float scatterMix = sstep(0.0, 0.94, cp.cataract);
        linCol = lerp(linCol, wideScatter, scatterMix);
        linCol = lerp(linCol, float3(scatterLuma, scatterLuma, scatterLuma), cp.cataract * 0.30);
        linCol += wideScatter * (0.28 * cp.cataract + 0.42 * glareBoost) + polyGhost;
        linCol *= exp(-cp.cataract * float3(0.06, 0.24, 0.78));
    }

    // 2. Photophobia (Ocular Albinism / Achromatopsia)
    float achromPhoto = cp.cvdType > 3.5 ? saturate(cp.cvdSeverity) * 0.35 : 0.0;
    float photoDrive = max(cp.albinism, achromPhoto);
    if (photoDrive > 0.005) {
        float effAlb = photoDrive * (1.0 - 0.78 * sunFilter);
        float albSpread = 0.016 + 0.018 * photoDrive;
        float3 wideAlb = sampleScatterBlur(uv, albSpread, 0.30, 0.115, 0.06, aspect, invFovScale) * sunTint;
        float wideLuma = dot(wideAlb, float3(0.2126, 0.7152, 0.0722));
        float brightScatter = sstep(0.10, 0.85, wideLuma);
        float brightEnv = sstep(0.28, 0.88, saturate(ambientLight));
        float directGlare = sstep(0.36, 0.95, saturate(eyelidLight));
        float veilDrive = clamp(brightEnv * 0.50 + directGlare * 0.75, 0.0, 1.15) * effAlb;
        float periph = sstep(0.15, 0.85, length(p));
        float3 transillumTint = lerp(float3(1.0, 0.96, 0.93), float3(1.0, 0.74, 0.68), periph * 0.50);
        linCol = lerp(linCol, wideAlb, clamp(veilDrive * 0.32 + brightScatter * effAlb * 0.18, 0.0, 0.55));
        linCol += wideAlb * transillumTint * (0.45 * brightScatter * effAlb + 0.35 * veilDrive);
        linCol += transillumTint * (brightEnv * 0.055 + directGlare * brightScatter * 0.08) * effAlb;
    }

    // 3. Wet AMD
    if (cp.amd > 0.005) {
        float rFov = length(pFovea);
        float3 amdM = computeAmdMasks(pFovea, cp.amd);
        float scotomaMask = amdM.x;
        float coreMask = amdM.y;
        float scotomaR = amdM.z;
        float2 ringDir = rFov > 1e-4 ? (pFovea / rFov) : float2(1.0, 0.0);
        float2 ringOff = uvOffsetFromYUp(ringDir * (scotomaR * 0.65), aspect, invFovScale);
        float3 amdCenter = capScotomaTap(sampleBlurEye(uv) * sunTint);
        float3 amdRing = capScotomaTap(sampleBlurEye(uv + ringOff) * sunTint);
        float3 fillCol = 0.55 * amdCenter + 0.45 * amdRing;
        float fillLuma = dot(fillCol, float3(0.2126, 0.7152, 0.0722));
        float3 mutedFill = lerp(fillCol, float3(fillLuma, fillLuma, fillLuma) * 0.84, 0.56 + 0.36 * cp.amd);
        float centralHalo = 1.0 - sstep(scotomaR * 0.5, scotomaR * 1.55, rFov);
        float amdScotoma = scotomaMask * sstep(0.05, 0.45, cp.amd);
        linCol = lerp(linCol, float3(fillLuma, fillLuma, fillLuma), centralHalo * cp.amd * 0.22);
        linCol = lerp(linCol, mutedFill, amdScotoma);
        float scarDim = sstep(0.78, 1.0, cp.amd) * coreMask;
        linCol = lerp(linCol, float3(fillLuma, fillLuma, fillLuma) * 0.22, scarDim * 0.78);
        retinalVis *= (1.0 - amdScotoma);
    }

    // 4. Crabb (2013) Glaucoma: bilateral IVF Bjerrum arcuate + Ronne nasal step with HDR-safe cortical filling-in
    if (cp.glaucoma > 0.005) {
        float3 gM = computeGlaucomaMasks(pFovea, cp.glaucoma, cp.domIsOS);
        float lossMask = gM.x;
        float outerDark = gM.y;
        float totalBlind = gM.z;
        if (lossMask > 0.005) {
            float3 cC = sampleBlurEye(uv) * sunTint;
            float yC = dot(cC, float3(0.2126, 0.7152, 0.0722));
            float rIn = lerp(0.010, FastOptics ? 0.018 : 0.015, lossMask);
            float dIn = rIn * 0.7071068;
            float rOut = lerp(0.016, 0.026, lossMask);
            float3 r0 = sampleBlurEye(uv + uvOffsetFromYUp(float2( dIn,  dIn), aspect, invFovScale)) * sunTint;
            float3 r1 = sampleBlurEye(uv + uvOffsetFromYUp(float2(-dIn,  dIn), aspect, invFovScale)) * sunTint;
            float3 r2 = sampleBlurEye(uv + uvOffsetFromYUp(float2( dIn, -dIn), aspect, invFovScale)) * sunTint;
            float3 r3 = sampleBlurEye(uv + uvOffsetFromYUp(float2(-dIn, -dIn), aspect, invFovScale)) * sunTint;
            float y0 = dot(r0, float3(0.2126, 0.7152, 0.0722));
            float y1 = dot(r1, float3(0.2126, 0.7152, 0.0722));
            float y2 = dot(r2, float3(0.2126, 0.7152, 0.0722));
            float y3 = dot(r3, float3(0.2126, 0.7152, 0.0722));
            float ySurr = (y0 + y1 + y2 + y3 - max(max(y0, y1), max(y2, y3))) * 0.333333;

            float yRef = min(yC, ySurr);
            float3 r4 = float3(0.0, 0.0, 0.0); float3 r5 = float3(0.0, 0.0, 0.0);
            float3 r6 = float3(0.0, 0.0, 0.0); float3 r7 = float3(0.0, 0.0, 0.0);
            float y4 = 0.0; float y5 = 0.0; float y6 = 0.0; float y7 = 0.0;
            if (!FastOptics) {
                r4 = sampleBlurEye(uv + uvOffsetFromYUp(float2( rOut,  0.0), aspect, invFovScale)) * sunTint;
                r5 = sampleBlurEye(uv + uvOffsetFromYUp(float2(-rOut,  0.0), aspect, invFovScale)) * sunTint;
                r6 = sampleBlurEye(uv + uvOffsetFromYUp(float2( 0.0,  rOut), aspect, invFovScale)) * sunTint;
                r7 = sampleBlurEye(uv + uvOffsetFromYUp(float2( 0.0, -rOut), aspect, invFovScale)) * sunTint;
                y4 = dot(r4, float3(0.2126, 0.7152, 0.0722));
                y5 = dot(r5, float3(0.2126, 0.7152, 0.0722));
                y6 = dot(r6, float3(0.2126, 0.7152, 0.0722));
                y7 = dot(r7, float3(0.2126, 0.7152, 0.0722));
                float yOutTrim = (y4 + y5 + y6 + y7 - max(max(y4, y5), max(y6, y7))) * 0.333333;
                yRef = min(yRef, yOutTrim);
            }
            float yLim = yRef * 1.40 + 0.04;
            float invScale = 4.5 / max(yRef, 0.05);
            float wC = 0.24 / (1.0 + max(0.0, yC - yLim) * invScale);
            float w0 = 0.14 / (1.0 + max(0.0, y0 - yLim) * invScale);
            float w1 = 0.14 / (1.0 + max(0.0, y1 - yLim) * invScale);
            float w2 = 0.14 / (1.0 + max(0.0, y2 - yLim) * invScale);
            float w3 = 0.14 / (1.0 + max(0.0, y3 - yLim) * invScale);
            float3 capC = capScotomaTap(cC);
            float3 fillAcc = capC * wC + capScotomaTap(r0) * w0 + capScotomaTap(r1) * w1 + capScotomaTap(r2) * w2 + capScotomaTap(r3) * w3;
            float wFill = wC + w0 + w1 + w2 + w3;
            if (!FastOptics) {
                float w4 = 0.07 / (1.0 + max(0.0, y4 - yLim) * invScale);
                float w5 = 0.07 / (1.0 + max(0.0, y5 - yLim) * invScale);
                float w6 = 0.07 / (1.0 + max(0.0, y6 - yLim) * invScale);
                float w7 = 0.07 / (1.0 + max(0.0, y7 - yLim) * invScale);
                fillAcc += capScotomaTap(r4) * w4 + capScotomaTap(r5) * w5 + capScotomaTap(r6) * w6 + capScotomaTap(r7) * w7;
                wFill += w4 + w5 + w6 + w7;
            }

            float3 fillMean = fillAcc / max(wFill, 1e-4);
            float fillLuma = dot(fillMean, float3(0.2126, 0.7152, 0.0722));
            float3 filled = lerp(fillMean, float3(fillLuma, fillLuma, fillLuma), 0.64);
            filled = lerp(filled, float3(fillLuma, fillLuma, fillLuma) * 0.90, 0.26);

            float3 stage1 = lerp(linCol, capC, sstep(0.04, 0.48, lossMask));
            linCol = lerp(stage1, filled, sstep(0.20, 0.88, lossMask));
        }
        linCol *= (1.0 - max(outerDark, totalBlind));
        retinalVis *= (1.0 - max(lossMask, max(outerDark, totalBlind)));
    }

    // 5. Diabetic Retinopathy
    if (cp.diabeticRetinopathy > 0.005) {
        float dr = saturate(cp.diabeticRetinopathy);
        float blotch = 0.0;
        float edema = 0.0;
        float vitFloat = 0.0;
        float2 vitLag = mlnOffsetUV * float2(aspect, 1.0) * 1.8;
        for (int k = 0; k < 7; k++) {
            float fk = float(k);
            float onset = sstep(fk * 0.10, fk * 0.10 + 0.28, dr);
            if (onset <= 0.002) continue;
            float2 c = float2(
                (hash12(float2(fk * 3.1, 1.7)) * 2.0 - 1.0) * 0.48,
                (hash12(float2(fk * 2.7, 8.3)) * 2.0 - 1.0) * 0.34
            );
            float ca = cos(fk * 1.37);
            float sa = sin(fk * 1.37);
            float2 d = pFovea - c;
            float du = d.x * ca + d.y * sa;
            float dv = -d.x * sa + d.y * ca;
            float aspectB = 1.0 + 0.55 * hash12(float2(fk, 6.3));
            float baseRad = (0.024 + 0.052 * hash12(float2(fk, 4.9))) * (0.45 + 1.25 * dr);
            float dEllip = length(float2(du / aspectB, dv));
            float2 subOff = float2(baseRad * 0.55, baseRad * (hash12(float2(fk, 9.4)) - 0.5) * 0.7);
            float dCloud = min(dEllip, length(float2(du, dv) - subOff) * 1.25);
            blotch = max(blotch, (1.0 - sstep(baseRad * 0.22, baseRad * 1.15, dCloud)) * onset);
            edema = max(edema, (1.0 - sstep(baseRad * 0.45, baseRad * 1.95, dCloud)) * onset);

            float2 fc = c * 0.85 + vitLag + float2(sin(uTime * 0.24 + fk * 2.1) * 0.035, -0.025 + cos(uTime * 0.19 + fk * 1.7) * 0.03);
            float2 fd = p - fc;
            float fdLen = length(fd);
            float ru = fd.x * ca + fd.y * sa;
            float rv = -fd.x * sa + fd.y * ca;
            float curveDist = abs(ru - sin(rv * 22.0 + fk * 2.7) * 0.011);
            float wispLen = (0.038 + 0.045 * hash12(float2(fk, 7.1))) * (0.55 + 0.85 * dr);
            float wispThin = 0.0045 + 0.0055 * dr;
            float wispMask = (1.0 - sstep(wispThin * 0.35, wispThin * 2.0, curveDist))
                * (1.0 - sstep(wispLen * 0.45, wispLen, abs(rv)));
            float blobR = (0.011 + 0.016 * hash12(float2(fk, 3.9))) * (0.5 + 0.8 * dr);
            float blobMask = 1.0 - sstep(blobR * 0.25, blobR * 1.3, fdLen);
            vitFloat = max(vitFloat, max(wispMask * 0.85, blobMask * 0.72) * onset);
        }
        float3 drBlur = sampleBlurEye(uv) * sunTint;
        float drLuma = dot(drBlur, float3(0.2126, 0.7152, 0.0722));
        linCol = lerp(linCol, lerp(drBlur, float3(drLuma, drLuma, drLuma), 0.35) * 0.88, edema * (0.45 + 0.42 * dr));
        float blotchLoss = blotch * (0.58 + 0.36 * dr);
        linCol *= (1.0 - blotchLoss);
        float3 strandTint = lerp(linCol * 0.35, float3(0.11, 0.045, 0.025) * saturate(drLuma * 2.5), 0.55);
        linCol = lerp(linCol, strandTint, vitFloat * (0.42 + 0.38 * dr));
        float vitHeme = sstep(0.65, 1.0, dr);
        float3 hemeScatter = drBlur * float3(0.42, 0.12, 0.05) * sstep(0.22, 1.15, drLuma) * vitHeme * (1.0 - sstep(0.90, 1.0, dr));
        linCol = lerp(linCol, drBlur * float3(0.28, 0.09, 0.06), vitHeme * 0.74) + hemeScatter * 0.45;
        linCol *= (1.0 - sstep(0.88, 1.0, dr) * 0.90);
        retinalVis *= (1.0 - max(blotchLoss, vitHeme * 0.85));
    }

    // 6. Retinitis Pigmentosa
    if (cp.retinitisPigmentosa > 0.005) {
        float rp = saturate(cp.retinitisPigmentosa);
        float dimness = 1.0 - saturate(ambientLight);
        float r = length(pFovea);
        float rpAng = r > 1e-4 ? atan2(pFovea.y, pFovea.x) : 0.0;
        float4 rpM = computeRpMasks(pFovea, rp, dimness);
        float blurBand = rpM.x;
        float tunnelMask = rpM.y;
        float ringScotoma = rpM.z;
        float rpDead = rpM.w;
        float totalRpBlind = sstep(0.93, 1.0, rp);
        float3 rpBlur = sampleBlurEye(uv) * sunTint;
        float rpBlurLuma = dot(rpBlur, float3(0.2126, 0.7152, 0.0722));
        linCol = lerp(linCol, lerp(rpBlur, float3(rpBlurLuma, rpBlurLuma, rpBlurLuma) * 0.65, 0.72), max(blurBand, ringScotoma) * 0.85);
        float luma = dot(linCol, float3(0.2126, 0.7152, 0.0722));
        float nyctThresh = lerp(0.16, 0.45, dimness);
        float nyctDepth = lerp(0.22, 0.90, sstep(0.15, 0.88, dimness));
        float dimCollapse = (1.0 - sstep(0.015, nyctThresh, luma)) * rp * nyctDepth;
        linCol *= (1.0 - dimCollapse);
        linCol *= (1.0 - rpDead);
        float rpBorder = blurBand * (1.0 - tunnelMask) * (1.0 - totalRpBlind) * sstep(0.15, 0.55, rp);
        float shimmer = pow(max(0.5 + 0.5 * sin(rpAng * 7.0 + uTime * 2.8) * cos(r * 42.0 - uTime * 2.1), 1e-6), 2.0);
        linCol += float3(0.75, 0.84, 1.0) * rpBorder * shimmer * 0.032;
        retinalVis *= (1.0 - rpDead);
    }

    // 7. Machado (2009) CVD & Achromatopsia
    linCol = applyMachadoCvdLinear(linCol, cp.cvdType, cp.cvdSeverity);
    return linCol;
}

// Minmod planar vergence slope for 3D foreground diplopia rivalry
float samplePlanarVergSlope(float2 uv, float centerVerg, float2 stepVec, float epsLen) {
    float vL = 1.0 / max(sampleDepthM(uv - stepVec), 0.02);
    float vR = 1.0 / max(sampleDepthM(uv + stepVec), 0.02);
    float sL = (centerVerg - vL) / epsLen;
    float sR = (vR - centerVerg) / epsLen;
    return (sL * sR > 0.0) ? (abs(sL) < abs(sR) ? sL : sR) : 0.0;
}

// Analytic MLN (2.5 Hz jerk sawtooth) + Albinism/Achromatopsia (3.8 Hz continuous) nystagmus
void computeNystagmus(ClinicalParams cp, float uTime, float aspect, out float2 mlnOffsetUV, out float mlnVelUV) {
    mlnOffsetUV = float2(0.0, 0.0);
    mlnVelUV = 0.0;

    float dxDeg = 0.0;
    float dyDeg = 0.0;
    float velDegS = 0.0;

    if (cp.mlnScale > 0.005) {
        float freqHz = lerp(2.5, 1.125, DEFAULT_FOCUS_EFFORT);
        float phase = frac(uTime * freqHz);
        // Classic slow-drift + fast-recovery jerk waveform (80% slow drift, 20% quick reset)
        float wave = (phase < 0.80) ? (phase / 0.80) : (1.0 - (phase - 0.80) / 0.20);
        float saw = wave * 2.0 - 1.0;
        float deriv = (phase < 0.80) ? (2.5 * freqHz) : (-10.0 * freqHz);
        float amp = clamp(cp.mlnScale, 0.0, 2.2) * lerp(1.05, 0.22, DEFAULT_FOCUS_EFFORT);
        float domSign = cp.domIsOS > 0.5 ? -1.0 : 1.0;
        dxDeg += saw * amp * domSign;
        dyDeg += saw * amp * 0.14;
        velDegS += abs(deriv * amp);
    }

    float photoDrive = max(cp.albinism, cp.cvdType > 3.5 ? saturate(cp.cvdSeverity) * 0.35 : 0.0);
    if (photoDrive > 0.005) {
        float albAmp = photoDrive * 1.45 * (1.0 - 0.55 * DEFAULT_FOCUS_EFFORT);
        float albOmega = TWO_PI * 3.8;
        float albPhase = uTime * albOmega;
        dxDeg += albAmp * (sin(albPhase) + 0.22 * sin(2.0 * albPhase + 0.4));
        velDegS += abs(albAmp * albOmega * (cos(albPhase) + 0.44 * cos(2.0 * albPhase + 0.4)));
    }

    mlnOffsetUV = float2(dxDeg / (62.0 * aspect), dyDeg / 62.0);
    mlnVelUV = clamp(velDegS / 1350.0, 0.0, 0.011);
}

// ============================================================================
// Pass 9: Main Clinical Vision Shader & Stage Helpers
// ============================================================================

float4 renderDebugDepth(float2 uv) {
    float d = sampleDepthM(uv);
    float3 dbg = depthMetersToColor(d);

    // Center reticle showing depth calibration sample point
    float2 dp = (uv - 0.5) * float2(float(BUFFER_ASPECT_RATIO), 1.0);
    float rRet = length(dp);
    if (abs(rRet - 0.012) < 0.0014) dbg = float3(0.0, 0.0, 0.0);
    else if (abs(rRet - 0.0145) < 0.0012) dbg = float3(1.0, 1.0, 1.0);

    // Bottom calibration bar (segments: 0-1m, 1-2.5m, 2.5-6m, 6-15m, 15-40m) + live center depth marker
    if (uv.x >= 0.19 && uv.x <= 0.81 && uv.y >= 0.914 && uv.y <= 0.970) {
        dbg = lerp(dbg, float3(0.05, 0.05, 0.07), 0.84);
        float centerD = sampleDepthM(float2(0.5, 0.5));
        float markerX = 0.20 + depthMetersToBarFrac(centerD) * 0.60;
        if (uv.x >= 0.20 && uv.x <= 0.80 && uv.y >= 0.928 && uv.y <= 0.956) {
            float barT = (uv.x - 0.20) / 0.60;
            dbg = barFracToColor(barT);
            // Landmark ticks at 1m (0.2), 2.5m (0.4), 6m (0.6), 15m (0.8)
            float segDist = abs(frac(barT * 5.0 + 0.5) - 0.5);
            if (barT > 0.05 && barT < 0.95 && segDist < 0.012) {
                dbg = float3(0.06, 0.06, 0.08);
            }
        }
        float mDistPx = abs(uv.x - markerX) * float(BUFFER_WIDTH);
        if (uv.y >= 0.919 && uv.y <= 0.965) {
            if (mDistPx < 1.5) dbg = float3(1.0, 1.0, 1.0);
            else if (mDistPx < 3.0) dbg = float3(0.0, 0.0, 0.0);
        }
    }
    return float4(dbg, 1.0);
}

struct SpectacleState {
    float2 uvOD;
    float2 radialDir;
    float isAphakic;
    float isModernLens;
    float isIol;
    float inLens;
    float inNonDomOnly;
    float isNearBifocalOpt;
    float effModernD;
    float absPowerRatio;
    float periphFactor;
    float bifocalLine;
    float palSwim;
    float rLens;
    float sunFilter;
    float3 specMult;
    float3 specAdd;
};

SpectacleState evalSpectacles(
    ClinicalParams cp,
    float2 p,
    float2 uv,
    float2 baseWorldUv,
    float ambientLight,
    float aspect,
    float invFovScale
) {
    SpectacleState sp;
    float hasLens = step(0.5, cp.lensProfile);
    sp.isAphakic = hasLens * (1.0 - step(1.5, cp.lensProfile));
    float isModernBifocal = step(2.5, cp.lensProfile) * (1.0 - step(3.5, cp.lensProfile));
    float isProgressive = step(3.5, cp.lensProfile) * (1.0 - step(4.5, cp.lensProfile));
    sp.isIol = step(4.5, cp.lensProfile) * (1.0 - step(5.5, cp.lensProfile));
    float isSunglasses = step(5.5, cp.lensProfile);
    sp.isModernLens = step(1.5, cp.lensProfile);
    float glassesOn = hasLens * step(0.5, cp.glassesOn);
    sp.absPowerRatio = clamp(abs(cp.lensPowerD) / 13.0, 0.35, 1.5);
    sp.uvOD = baseWorldUv;
    sp.radialDir = float2(0.0, 0.0);
    sp.inLens = 0.0;
    sp.inNonDomOnly = 0.0;
    sp.isNearBifocalOpt = 0.0;
    sp.effModernD = 0.0;
    sp.periphFactor = 0.0;
    sp.bifocalLine = 0.0;
    sp.palSwim = 0.0;
    sp.rLens = 0.0;
    sp.sunFilter = 0.0;
    sp.specMult = float3(1.0, 1.0, 1.0);
    sp.specAdd  = float3(0.0, 0.0, 0.0);
    if (glassesOn < 0.5) return sp;

    float powerRatio = clamp(cp.lensPowerD / 13.0, -0.95, 1.5);
    float plusPowerRatio = max(0.0, powerRatio);
    float addRatio = clamp(cp.nearAddD / 4.0, 0.0, 1.35);

    float autoLensShape = isSunglasses > 0.5 ? 7.0 : cp.lensProfile;
    float autoLensColor = isSunglasses > 0.5 ? 2.0 : cp.lensProfile;
    float effShape = cp.frameShape > 0.5 ? cp.frameShape : autoLensShape;
    float effColor = cp.frameColor > 0.5 ? cp.frameColor : autoLensColor;
    float shapeRound       = step(0.5, effShape) * (1.0 - step(1.5, effShape));
    float shapeRect        = step(1.5, effShape) * (1.0 - step(2.5, effShape));
    float shapeRoundedRect = step(2.5, effShape) * (1.0 - step(3.5, effShape));
    float shapeSemiRim     = step(3.5, effShape) * (1.0 - step(4.5, effShape));
    float shapeHalfEye     = step(5.5, effShape) * (1.0 - step(6.5, effShape));
    float shapeWrap        = step(6.5, effShape);

    float2 cL = shapeWrap > 0.5
        ? float2(-0.405, 0.0)
        : (shapeHalfEye > 0.5
            ? float2(-0.37, -0.12)
            : (shapeRound > 0.5
                ? float2(-0.36, -0.01)
                : (shapeRect > 0.5 ? float2(-0.375, -0.01) : float2(-0.38, -0.01))));
    float2 cR = float2(-cL.x, cL.y);
    float lensR = 0.47;
    float2 boxHalf = shapeWrap > 0.5
        ? float2(0.495, 0.445)
        : (shapeHalfEye > 0.5
            ? float2(0.46, 0.235)
            : ((shapeRoundedRect > 0.5 || shapeSemiRim > 0.5) ? float2(0.48, 0.40) : float2(0.475, 0.365)));
    float boxRad = shapeWrap > 0.5
        ? 0.20
        : (shapeRoundedRect > 0.5
            ? 0.17
            : (shapeSemiRim > 0.5 ? 0.145 : (shapeHalfEye > 0.5 ? 0.12 : 0.11)));

    float dL = shapeRound > 0.5 ? sdCircle(p, cL, lensR) : sdRoundedBox(p - cL, boxHalf, boxRad);
    float dR = shapeRound > 0.5 ? sdCircle(p, cR, lensR) : sdRoundedBox(p - cR, boxHalf, boxRad);
    float dLenses = shapeRound > 0.5 ? smin(dL, dR, 0.065) : min(dL, dR);

    float rimThickness = shapeWrap > 0.5
        ? 0.028
        : (shapeRound > 0.5
            ? 0.024
            : (shapeRoundedRect > 0.5
                ? 0.019
                : (shapeHalfEye > 0.5 ? 0.017 : (shapeSemiRim > 0.5 ? 0.011 : 0.015))));
    float rimBand = abs(dLenses) - rimThickness * 0.5;

    float rimBlur = sp.isAphakic > 0.5 ? 0.022 : 0.011;
    sp.inLens = glassesOn * (1.0 - sstep(-0.009, 0.009, dLenses));
    float inLeftLens = glassesOn * (1.0 - sstep(-0.016, 0.016, dL));
    float inRightLens = glassesOn * (1.0 - sstep(-0.016, 0.016, dR));
    float inDomLens = lerp(inRightLens, inLeftLens, step(0.5, cp.domIsOS));
    sp.inNonDomOnly = sp.inLens * (1.0 - inDomLens);
    float upperHalfMask = sstep(-0.04, 0.04, p.y);
    float rimMask = glassesOn * (1.0 - sstep(-rimBlur, rimBlur, rimBand)) * lerp(1.0, upperHalfMask, shapeSemiRim);
    float glassEdgeBand = 1.0 - sstep(0.0, 0.013, abs(dLenses));
    float glassEdgeGlint = glassesOn * shapeSemiRim * (1.0 - upperHalfMask) * glassEdgeBand;

    // Executive split, Flat-Top D-Segment, and Progressive PAL corridor
    float splitY = -0.02;
    float dSplit = p.y - splitY;
    float splitBlur = sp.isAphakic > 0.5 ? 0.018 : 0.011;
    float hasAphakicSplit = sp.isAphakic * sstep(0.15, 0.45, cp.nearAddD);
    float inAphakicBifocal = sp.inLens * hasAphakicSplit * (1.0 - sstep(-0.009, 0.009, dSplit));
    float aphakicSplitLine = sp.inLens * hasAphakicSplit * (1.0 - sstep(0.0, splitBlur, abs(dSplit)));

    float hasModernBifocal = isModernBifocal * sstep(0.15, 0.45, cp.nearAddD);
    float dSegL = max(p.y - (-0.075), sdRoundedBox(p - float2(cL.x + 0.16, -0.20), float2(0.25, 0.125), 0.09));
    float dSegR = max(p.y - (-0.075), sdRoundedBox(p - float2(cR.x - 0.16, -0.20), float2(0.25, 0.125), 0.09));
    float dSeg = min(dSegL, dSegR);
    float inModernBifocal = sp.inLens * hasModernBifocal * (1.0 - sstep(-0.008, 0.008, dSeg));
    float dSegLine = sp.inLens * hasModernBifocal * (1.0 - sstep(0.0, 0.013, abs(dSeg)));

    float inBifocal = max(inAphakicBifocal, inModernBifocal);
    sp.bifocalLine = max(aphakicSplitLine, dSegLine);
    sp.isNearBifocalOpt = step(0.5, inBifocal);
    float isModernNearOpt = step(0.5, inModernBifocal);

    float palProg = sstep(-0.03, -0.24, p.y);
    float palBlend = sp.inLens * isProgressive * palProg;
    float palGrad = 4.0 * palProg * (1.0 - palProg);
    float palClearHalfW = lerp(0.40, 0.21, palProg) - 0.08 * palGrad;
    float palLat = max(0.0, abs(p.x) - palClearHalfW) / 0.34;
    sp.palSwim = sp.inLens * isProgressive * sstep(0.0, 1.0, palLat) * sstep(-0.01, -0.12, p.y)
        * (0.65 + 0.55 * palGrad) * clamp(cp.nearAddD / 2.25, 0.0, 1.6);

    float2 pOpt = p - float2(0.0, -0.02);
    float rLen = length(pOpt);
    float r2 = dot(pOpt, pOpt);
    sp.rLens = clamp(min(length(p - cL), length(p - cR)) / lensR, 0.0, 1.2);
    sp.periphFactor = sp.isAphakic * sstep(0.42, 0.98, sp.rLens);
    sp.effModernD = sp.inLens * sp.isModernLens * (cp.lensPowerD + cp.nearAddD * max(isModernNearOpt, palBlend));
    float lensAxisRad = cp.lensAxisDeg * DEG_TO_RAD;

    sp.uvOD = baseWorldUv;
    float scotomaBand = 0.0;
    sp.radialDir = rLen > 1e-4 ? (pOpt / rLen) : float2(0.0, 0.0);

    if (sp.isAphakic > 0.5) {
        float mag = lerp(1.0 + 0.24 * powerRatio, 1.0 + 0.24 * powerRatio + 0.05 * addRatio, sp.isNearBifocalOpt);
        float pincushion = 1.0 + (0.24 * powerRatio) * r2;
        float2 pMag = (pOpt / max(0.55, mag * pincushion)) + float2(0.0, -0.02);
        pMag += float2(0.0, -0.022 * addRatio) * sp.isNearBifocalOpt;
        float2 uvLens = clamp(uvFromP(pMag, aspect, invFovScale) + (baseWorldUv - uv), 0.002, 0.998);
        scotomaBand = glassesOn * (1.0 - sp.inLens) * exp(-max(0.0, dLenses) * 11.0) * plusPowerRatio;
        sp.uvOD = lerp(baseWorldUv, uvLens, sp.inLens);
    } else if (sp.isModernLens > 0.5 && glassesOn > 0.5) {
        float modMag = clamp(1.0 + sp.effModernD * 0.017, 0.82, 1.20);
        float modDist = 1.0 + clamp(sp.effModernD * 0.011, -0.10, 0.14) * r2;
        float2 pMod = pOpt / (modMag * modDist);
        if (cp.lensCylD > 0.1) {
            float2 ax = float2(cos(lensAxisRad), sin(lensAxisRad));
            pMod -= ax * (dot(pMod, ax) * clamp(cp.lensCylD * 0.0085, 0.0, 0.04));
        }
        pMod += float2(0.0, -0.02);
        pMod += float2(0.0, -0.018 * clamp(cp.nearAddD / 2.5, 0.0, 1.5)) * isModernNearOpt;
        pMod += float2(sign(p.x) * p.y * 0.042, p.x * 0.028) * sp.palSwim;
        float2 uvMod = clamp(uvFromP(pMod, aspect, invFovScale) + (baseWorldUv - uv), 0.002, 0.998);
        sp.uvOD = lerp(baseWorldUv, uvMod, sp.inLens);
    }

    sp.sunFilter = sp.inLens * isSunglasses;
    sp.specMult = float3(1.0, 1.0, 1.0);
    sp.specAdd  = float3(0.0, 0.0, 0.0);
    if (glassesOn > 0.5) {
        float frameLight = lerp(0.10, 1.0, sstep(0.03, 0.72, ambientLight));
        float edgeLight  = lerp(0.18, 1.0, sstep(0.03, 0.65, ambientLight));
        sp.specMult *= (1.0 - scotomaBand * 0.44);

        float ledgeShade = sp.isAphakic > 0.5
            ? lerp(-0.045, 0.070, sstep(-0.012, 0.012, dSplit))
            : 0.085;
        if (sp.bifocalLine > 0.002) {
            if (ledgeShade < 0.0) {
                sp.specMult *= (1.0 + ledgeShade * 1.6 * edgeLight * sp.bifocalLine);
            } else {
                float lg = ledgeShade * 0.55 * edgeLight * sp.bifocalLine;
                sp.specAdd += float3(lg, lg, lg);
            }
        }
        sp.specAdd += float3(0.055, 0.062, 0.075) * edgeLight * glassEdgeGlint;

        if (rimMask > 0.01) {
            float3 baseTint = float3(0.11, 0.12, 0.14);
            float isAcetateTrans = 0.0;
            float isMetallic = 0.0;
            if (effColor < 1.5) {
                baseTint = float3(0.72, 0.40, 0.11);
                isAcetateTrans = 1.0;
            } else if (effColor < 2.5) {
                baseTint = float3(0.11, 0.12, 0.14);
            } else if (effColor < 3.5) {
                baseTint = lerp(float3(0.30, 0.16, 0.07), float3(0.56, 0.33, 0.13), 0.5 + 0.5 * sin(p.x * 42.0 + p.y * 36.0));
            } else if (effColor < 4.5) {
                baseTint = float3(0.58, 0.62, 0.68);
                isMetallic = 1.0;
            } else if (effColor < 6.5) {
                baseTint = float3(0.13, 0.20, 0.36);
            } else {
                baseTint = float3(0.44, 0.11, 0.16);
            }
            float rimBevel = sstep(0.0, 0.018, abs(dLenses));
            float3 bevelDisp = float3(0.14, 0.13, 0.12) * frameLight * (1.0 - rimBevel) * (isMetallic > 0.5 ? 0.48 : 0.28);
            float3 rimEmitDisp = baseTint * frameLight * lerp(0.9496, 0.4846, isAcetateTrans) + bevelDisp;
            float3 rimEmitLin = displayToLinearHdr(rimEmitDisp);
            float3 rimTransmit = isAcetateTrans > 0.5 ? (pow(max(baseTint, float3(1e-6, 1e-6, 1e-6)), float3(2.2, 2.2, 2.2)) * 0.75) : float3(0.02, 0.02, 0.02);
            float rimAlpha = saturate(rimMask * lerp(0.84, 0.76, isAcetateTrans));
            float rimAlphaLin = 1.0 - pow(max(1e-4, 1.0 - rimAlpha), 2.2);
            float3 rimKeep = lerp(float3(1.0, 1.0, 1.0), rimTransmit, rimAlphaLin);
            sp.specMult *= rimKeep;
            sp.specAdd = sp.specAdd * rimKeep + rimEmitLin * rimAlphaLin;
        }
    }
    return sp;
}

struct EyeOptics {
    float eyeIsAphakic;
    float effSpecPowerD;
    float targetVergence;
    float dofTolerance;
    float accAmp;
    float refDofTol;
    float pupilScale;
    float acuityBlurDom;
    float acuityBlurNonDom;
    float aphakicBlur;
    float inCorrection;
    float isoBlurOD;
    float astBlurOD;
    float bakedAcuityRt;
    float2 conoidDir;
    float pupilHoaBoost;
    float hoaOD;
    float iolHaloOD;
    float veil;
    float dimness;
    float ambientLight;
    float eyelidLight;
    float achromMix;
    float2 mlnOffsetUV;
    float mlnVelUV;
    float noiseAngle;
    float uTime;
    float aspect;
    float fovScale;
    float invFovScale;
};

float3 applyDiplopiaRivalry(
    float3 colOD,
    float3 areaOdLin,
    float2 uvOD,
    float depthOD,
    float objVergence,
    float2 dipTan,
    float2 p,
    float2 pFovea,
    SpectacleState sp,
    ClinicalParams cp,
    EyeOptics opt,
    inout float retinalVis
) {
    float2 diplopiaUV = float2(
        dipTan.x / (2.0 * opt.aspect * TAN_HALF_Y_62 * opt.fovScale),
        dipTan.y / (2.0 * TAN_HALF_Y_62 * opt.fovScale)
    );
    // ReShade Y-down: horizontal -dip.x shifts ghost left when H<0; vertical +dip.y shifts ghost up when V>0
    float2 uvOS = clamp(uvOD + float2(-diplopiaUV.x, diplopiaUV.y), 0.002, 0.998);
    float depthOS = sampleDepthM(uvOS);
    float focusClamped = DEFAULT_FOCUS_EFFORT;

    float osVerg = 1.0 / max(depthOS, 0.02);
    float cocOS = opt.eyeIsAphakic * max(0.0, abs(osVerg - opt.targetVergence) - opt.dofTolerance);
    float osMinFocusD = cp.myopiaD + cp.osExtraMyopiaD + opt.effSpecPowerD;
    float osEffAccAmp = lerp(opt.accAmp, min(opt.accAmp, 1.5), sstep(0.0, -1.0, osMinFocusD));
    float osMaxFocusD = osMinFocusD + osEffAccAmp + cp.osResidualCylD * 0.5;
    float activeOsFocusD = sp.isIol > 0.5 ? (osMinFocusD + cp.osResidualCylD * 0.25) : clamp(osVerg, osMinFocusD, osMaxFocusD);
    float osRefDefocusD = (1.0 - opt.eyeIsAphakic) * max(0.0, abs(osVerg - activeOsFocusD) - opt.refDofTol);
    float osRefBlur = clamp(osRefDefocusD * 0.0022 * opt.pupilScale, 0.0, 0.038);
    float osCylBlur = (1.0 - opt.eyeIsAphakic) * cp.osResidualCylD * 0.0012 * opt.pupilScale;
    float binocOsBlur = lerp(opt.acuityBlurDom * 1.4, opt.acuityBlurDom * 2.0, focusClamped);
    float osNeuralRaw = lerp(binocOsBlur, opt.acuityBlurNonDom, sp.inNonDomOnly);
    float osNeuralPool = sstep(0.0010, 0.0025, max(osNeuralRaw, cp.albinism * cp.albinism * 0.0065)) * opt.inCorrection;
    float nonDomBlur = max(0.00035, osNeuralRaw) + cp.cataract * 0.0095 + cp.albinism * cp.albinism * 0.0065 + osRefBlur + osCylBlur;
    float isoBlurOS = lerp(opt.aphakicBlur, nonDomBlur + clamp(cocOS * 0.0072 * sp.absPowerRatio, 0.0, 0.028), opt.inCorrection);
    isoBlurOS = max(isoBlurOS, opt.isoBlurOD + opt.astBlurOD * 0.55);
    float bakedAcuityOS = (opt.bakedAcuityRt > 0.0001 && opt.inCorrection > 0.5 && isoBlurOS >= opt.bakedAcuityRt * 0.95)
        ? opt.bakedAcuityRt
        : 0.0;
    float osSturmCenter = osMinFocusD + osEffAccAmp * 0.5 + cp.osResidualCylD * 0.25;
    float osSturmDelta = clamp((osVerg - osSturmCenter) / max(0.35, cp.osResidualCylD * 0.4), -1.0, 1.0);
    float osConoidAniso = abs(osSturmDelta);
    float2 astDirOS = opt.eyeIsAphakic > 0.5
        ? ((osVerg - (opt.targetVergence + 0.5)) < 0.0 ? float2(0.0, 1.0) : float2(1.0, 0.0))
        : (cp.osResidualCylD > 0.05 ? (osSturmDelta < 0.0 ? float2(0.0, 1.0) : float2(1.0, 0.0)) : opt.conoidDir);
    float osOwnHoa = clamp(cp.osResidualCylD * 0.24 * sstep(0.05, 0.55, osConoidAniso), 0.0, 0.85) * opt.pupilHoaBoost;
    float hoaOS = (cp.osResidualCylD > 0.05 ? osOwnHoa : opt.hoaOD) * lerp(0.98, 0.80, focusClamped);
    float iolHaloOS = opt.iolHaloOD * lerp(0.90, 0.72, focusClamped);

    float retinalVisOS = 1.0;
    float3 osAreaLin = sampleBlurEye(uvOS);
    float3 linOS = sampleOS(
        uvOS, isoBlurOS, bakedAcuityOS, osNeuralPool, opt.mlnVelUV, astDirOS,
        hoaOS, iolHaloOS, opt.veil, opt.noiseAngle + 1.57, opt.ambientLight, opt.aspect, opt.invFovScale
    );
    linOS = applyLinearPathologies(
        linOS, uvOS, p, pFovea, sp.sunFilter, sp.specMult, sp.specAdd, cp,
        opt.ambientLight, opt.eyelidLight, opt.mlnOffsetUV, opt.uTime, opt.aspect, opt.invFovScale, retinalVisOS
    );
    float osAreaDarkMask = 1.0 - sstep(0.04, 0.28, dot(osAreaLin, float3(0.2126, 0.7152, 0.0722)));
    float osMesopicPath = opt.dimness * lerp(0.35, 1.0, osAreaDarkMask) * max(max(cp.glaucoma, cp.amd), cp.diabeticRetinopathy * 0.85);
    linOS *= (1.0 - osMesopicPath * 0.48);
    float3 colOS = linearHdrToDisplay(linOS);

    float lumaOS = dot(colOS, float3(0.299, 0.587, 0.114));
    float osDarkMask = 1.0 - sstep(0.04, 0.28, dot(linOS, float3(0.2126, 0.7152, 0.0722)));
    float osScotopic = sstep(0.20, 0.03, opt.ambientLight) * osDarkMask * sstep(0.004, 0.06, lumaOS) * (1.0 - opt.achromMix);
    colOS = lerp(colOS, float3(lumaOS, lumaOS, lumaOS) * float3(0.88, 0.94, 1.06), osScotopic * 0.48);
    colOS = lerp(colOS, float3(lumaOS, lumaOS, lumaOS), 0.04) * 0.99;

    // Levelt contour-dominance & perspective-exact 3D foreground rivalry
    float3 odAreaDisp = linearHdrToDisplay(areaOdLin);
    float3 osAreaDisp = linearHdrToDisplay(osAreaLin);
    float odStim = length(colOD - odAreaDisp);
    float osStim = length(colOS - osAreaDisp);

    float2 dipDelta = uvOS - uvOD;
    float dipLen = length(dipDelta);
    float epsLen = 0.004;
    float2 dipStep = dipLen > 1e-4 ? (dipDelta / dipLen) * epsLen : float2(epsLen, 0.0);
    float slopeOS = samplePlanarVergSlope(uvOS, osVerg, dipStep, epsLen);
    float wallVergAtOD = osVerg - slopeOS * dipLen;
    float depthStepOD = (objVergence - wallVergAtOD) / max(objVergence, 0.01);

    float slopeOD = samplePlanarVergSlope(uvOD, objVergence, dipStep, epsLen);
    float wallVergAtOS = objVergence + slopeOD * dipLen;
    float depthStepOS = (osVerg - wallVergAtOS) / max(osVerg, 0.01);

    float depthAdvOD = sstep(0.014, 0.036, depthStepOD);
    float depthAdvOS = sstep(0.014, 0.036, depthStepOS);
    float domAdv = saturate(max(0.0, odStim - osStim) * 3.4 + depthAdvOD * 0.95);
    float nonDomAdv = saturate(max(0.0, osStim - odStim) * 3.4 + depthAdvOS * 0.95);

    float colorDiff = length(colOD - colOS);
    float overlapConflict = sstep(0.06, 0.24, min(odStim, osStim))
        * sstep(0.08, 0.30, colorDiff) * (1.0 - focusClamped);
    float rivalryPatch = sin(pFovea.x * 26.0 + opt.uTime * 0.45) * cos(pFovea.y * 23.0 - opt.uTime * 0.38);
    float odNearSolid = sstep(0.95, 0.55, depthOD) * sstep(0.08, 0.25, depthOS - depthOD);

    float neutralOs = lerp(0.38, 0.12, focusClamped) + rivalryPatch * 0.12 * overlapConflict;
    float domWinOs = lerp(0.08, 0.03, focusClamped);
    float nonDomWinOs = lerp(0.72, 0.22, focusClamped);
    float rivalryOs = lerp(neutralOs, domWinOs, domAdv);
    rivalryOs = lerp(rivalryOs, nonDomWinOs, nonDomAdv * (1.0 - domAdv));

    float localBg = dot(odAreaDisp, float3(0.299, 0.587, 0.114));
    float bgBright = sstep(0.32, 0.62, localBg);
    float linLumaOS = dot(linOS, float3(0.2126, 0.7152, 0.0722));
    float osGlareBreak = (1.0 - bgBright) * sstep(0.85, 2.20, linLumaOS) * lerp(0.86, 0.58, focusClamped);
    rivalryOs = max(rivalryOs, osGlareBreak);

    float osWeight = clamp(lerp(rivalryOs, 0.08, odNearSolid * 0.70), 0.0, 0.96);
    float3 blended = lerp(colOD, colOS, osWeight);
    blended = lerp(blended, lerp(odAreaDisp, osAreaDisp, 0.5), overlapConflict * 0.14);
    retinalVis = lerp(retinalVis, retinalVisOS, osWeight);
    return blended;
}

float3 applyFloaters(
    float3 col,
    float2 p,
    ClinicalParams cp,
    float ambientLight,
    float2 mlnOffsetUV,
    float uTime,
    float aspect,
    float retinalVis,
    float opticVis
) {
    float fScale = clamp(cp.floaters, 0.0, 2.0);
    float effScale = fScale <= 1.0 ? fScale * 0.65 : 0.65 + (fScale - 1.0) * 1.35;
    float bgLumaF = dot(col, float3(0.299, 0.587, 0.114));
    float lumaGate = sstep(0.18, 0.88, bgLumaF);
    float cataractClear = 1.0 - sstep(0.35, 0.95, cp.cataract) * 0.85;
    float floaterVis = lumaGate * saturate(retinalVis) * opticVis * cataractClear;
    if (floaterVis <= 0.005) return col;

    float speckShadow = 0.0;
    float fringeBright = 0.0;
    float halfW = aspect * 0.48;
    float densityGain = 0.68 + 0.42 * effScale;
    float dimPupil = 1.0 - saturate(ambientLight);
    const int FLOATERS = 14;
    for (int k = 0; k < FLOATERS; k++) {
        float fk = float(k);
        float kOnset = sstep(fk * 0.12 - 0.02, fk * 0.12 + 0.14, effScale);
        if (kOnset <= 0.002) continue;
        float zDepth = hash12(float2(fk, 11.4));
        float posAng = fk * 2.39996323 + 0.55 + (hash12(float2(fk, 2.3)) - 0.5) * 0.45;
        float rNorm = sqrt(clamp(frac((fk + 0.35) * 0.61803399), 0.03, 1.0));
        float2 basePos = float2(
            cos(posAng) * (0.05 + rNorm * halfW * 0.84),
            sin(posAng) * (0.04 + rNorm * 0.42)
        );
        float2 drift = float2(
            sin(fk * 1.93 + uTime * (0.10 + modPos(fk, 4.0) * 0.018)) * (0.028 + 0.020 * zDepth),
            cos(fk * 1.47 + uTime * (0.08 + modPos(fk, 3.0) * 0.018)) * (0.024 + 0.016 * zDepth)
        );
        float2 fPos = basePos + drift + mlnOffsetUV * float2(aspect, 1.0) * (1.4 + 0.9 * zDepth);
        float2 d = p - fPos;
        float edgeSoft = (0.84 + 0.58 * zDepth) * (1.0 + 0.50 * dimPupil);
        float depthAlpha = lerp(1.04, 0.60, zDepth) * (1.0 - 0.22 * dimPupil);
        int kind = (k + 1) - ((k + 1) / 3) * 3;
        if (kind == 0) {
            float r1 = 0.0026 + 0.0022 * hash12(float2(fk, 9.1));
            float2 off2 = float2(r1 * 2.1, -r1 * 1.4);
            float2 off3 = float2(-r1 * 1.5, -r1 * 2.3);
            float d1 = length(d);
            float blob1 = 1.0 - sstep(r1 * 0.25, r1 * 2.1 * edgeSoft, d1);
            float blob2 = (1.0 - sstep(r1 * 0.20, r1 * 1.7 * edgeSoft, length(d - off2))) * 0.72;
            float blob3 = (1.0 - sstep(r1 * 0.18, r1 * 1.5 * edgeSoft, length(d - off3))) * 0.55;
            float halo = (1.0 - sstep(r1 * 0.6, r1 * 2.0 * edgeSoft, abs(d1 - r1 * 1.6 * edgeSoft))) * 0.006;
            speckShadow += max(blob1, max(blob2, blob3)) * 0.056 * depthAlpha * kOnset;
            fringeBright += halo * depthAlpha * kOnset;
        } else if (kind == 1) {
            float ang = fk * 1.73 + 0.4 + sin(uTime * 0.14 + fk) * 0.12;
            float ca = cos(ang);
            float sa = sin(ang);
            float ru = d.x * ca + d.y * sa;
            float rv = -d.x * sa + d.y * ca;
            float wLen = 0.042 + 0.036 * hash12(float2(fk, 7.3));
            float uC = clamp(rv / wLen, -1.35, 1.35);
            float flip = modPos(fk, 2.0) < 0.5 ? 1.0 : -1.0;
            float hook = (uC * uC - 0.35) * (0.015 + 0.013 * hash12(float2(fk, 13.7))) * flip;
            float sWave = sin(uC * 4.4 + fk * 2.3) * (0.009 + 0.005 * hash12(float2(fk, 15.1)));
            float wDist = abs(ru - (hook + sWave));
            float endFade = 1.0 - sstep(wLen * 0.42, wLen, abs(rv));
            float thick = (0.0014 + 0.0010 * (0.5 + 0.5 * sin(uC * 5.2 + fk))) * edgeSoft;
            float core = (1.0 - sstep(thick, thick * 3.4, wDist)) * endFade;
            float fringe = (1.0 - sstep(thick * 1.8, thick * 4.6, abs(wDist - thick * 2.8))) * endFade;
            speckShadow += core * 0.060 * depthAlpha * kOnset;
            fringeBright += fringe * 0.008 * depthAlpha * kOnset;
        } else {
            float ang = fk * 1.31 - 0.6 + cos(uTime * 0.12 + fk) * 0.10;
            float ca = cos(ang);
            float sa = sin(ang);
            float ru = d.x * ca + d.y * sa;
            float rv = -d.x * sa + d.y * ca;
            float beadStep = 0.0115 + 0.0045 * hash12(float2(fk, 8.2));
            float wLen = beadStep * 2.35;
            float uC = clamp(rv / wLen, -1.35, 1.35);
            float flip = modPos(fk, 2.0) < 0.5 ? 1.0 : -1.0;
            float hookAmt = (0.013 + 0.010 * hash12(float2(fk, 14.3))) * flip;
            float spineU = (uC * uC - 0.35) * hookAmt + sin(uC * 3.6 + fk) * 0.0065;
            float endFade = 1.0 - sstep(wLen * 0.48, wLen, abs(rv));
            float strand = (1.0 - sstep(0.0010 * edgeSoft, 0.0038 * edgeSoft, abs(ru - spineU))) * endFade * 0.42;
            float beads = 0.0;
            float beadR = (0.0024 + 0.0011 * hash12(float2(fk, 6.7))) * edgeSoft;
            for (int b = 0; b < 4; b++) {
                float bv = (float(b) - 1.5) * beadStep;
                float buC = bv / wLen;
                float bu = (buC * buC - 0.35) * hookAmt + sin(buC * 3.6 + fk) * 0.0065;
                float bd = length(float2(ru - bu, rv - bv));
                beads = max(beads, 1.0 - sstep(beadR * 0.30, beadR * 1.9, bd));
            }
            speckShadow += max(strand, beads * 0.92) * 0.058 * depthAlpha * kOnset;
        }
    }
    float shadowAmt = clamp(speckShadow * densityGain * floaterVis, 0.0, lerp(0.12, 0.26, saturate(fScale - 1.0)));
    float fb = fringeBright * min(fScale, 1.6) * floaterVis;
    return col * (1.0 - shadowAmt) + float3(fb, fb, fb);
}

float4 VuarbitMainPS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target {
    if (DepthMode == 2) return renderDebugDepth(uv);
    if (CompareMode == 2) return float4(tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb, 1.0);

    float splitX = saturate(SplitPosition * 0.01);
    float2 px = uv * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    if (CompareMode == 1 && uv.x < splitX) {
        float3 splitCol = tex2Dlod(ReShade::BackBuffer, float4(uv, 0.0, 0.0)).rgb;
        float distSplit = abs(px.x - splitX * float(BUFFER_WIDTH));
        if (distSplit < 1.0) splitCol = float3(0.95, 0.95, 0.95);
        else if (distSplit < 2.0) splitCol = float3(0.10, 0.10, 0.10);
        return float4(saturate(splitCol), 1.0);
    }

    ClinicalParams cp = resolveParams();
    float aspect = max(float(BUFFER_ASPECT_RATIO), 0.5);
    float fovScale = getFovScale();
    float invFovScale = 1.0 / fovScale;
    float uTime = Timer * 0.001;
    float noiseAngle = ign(px) * TWO_PI;

    // Frame-wide (4x4 = 256-sample average) & center-gaze scene brightness estimate
    float ambientLight = ManualAmbient;
    float eyelidLight = ManualAmbient;
    if (AutoAmbient) {
        float frameLuma = 0.25 * (
            tex2Dlod(SamplerAmbient, float4(0.25, 0.25, 0.0, 0.0)).r +
            tex2Dlod(SamplerAmbient, float4(0.75, 0.25, 0.0, 0.0)).r +
            tex2Dlod(SamplerAmbient, float4(0.25, 0.75, 0.0, 0.0)).r +
            tex2Dlod(SamplerAmbient, float4(0.75, 0.75, 0.0, 0.0)).r
        );
        float centerLuma = dot(sampleBlurEye(float2(0.5, 0.5)), float3(0.2126, 0.7152, 0.0722));
        ambientLight = clamp(pow(max(frameLuma, 1e-4), 0.52) * 1.15, 0.03, 1.0);
        eyelidLight = clamp(pow(max(centerLuma, 1e-4), 0.55) * 1.15, 0.03, 1.0);
    }

    float2 mlnOffsetUV;
    float mlnVelUV;
    computeNystagmus(cp, uTime, aspect, mlnOffsetUV, mlnVelUV);

    // Y-up aspect-normalized angular coordinates centered at optical axis
    float2 p = float2((uv.x - 0.5) * aspect, 0.5 - uv.y) * fovScale;
    float2 pFovea = p - mlnOffsetUV * float2(aspect, 1.0) * 0.45;
    float2 baseWorldUv = clamp(uv + uvOffsetFromYUp(mlnOffsetUV * float2(aspect, 1.0) * 0.5, aspect, invFovScale), 0.002, 0.998);

    float acuityBlurDom, acuityBlurNonDom, bakedAcuityRt, acStepUnused;
    bool acPassUnused;
    computeAcuityTargets(cp, acuityBlurDom, acuityBlurNonDom, bakedAcuityRt, acStepUnused, acPassUnused);
    float achromMix = cp.cvdType > 3.5 ? saturate(cp.cvdSeverity) : 0.0;

    SpectacleState sp = evalSpectacles(cp, p, uv, baseWorldUv, ambientLight, aspect, invFovScale);
    float2 uvOD = sp.uvOD;

    // Wet AMD Amsler metamorphopsia warp before scene sampling
    if (cp.amd > 0.005) {
        float rFov = length(pFovea);
        float ang = rFov > 1e-4 ? atan2(pFovea.y, pFovea.x) : 0.0;
        float amdEnv = exp(-(rFov * rFov) / 0.032) * sstep(0.0, 0.025, rFov);
        float wave1 = sin(pFovea.x * 38.0 + cos(pFovea.y * 31.0) * 1.6);
        float wave2 = cos(pFovea.y * 42.0 - sin(pFovea.x * 29.0) * 1.5);
        float lobe = 0.65 + 0.35 * sin(ang * 3.0 + 1.1) * cos(ang * 2.0 - 0.7);
        float2 radialFov = rFov > 1e-4 ? (pFovea / rFov) : float2(0.0, 0.0);
        float2 tangFov = float2(-radialFov.y, radialFov.x);
        float2 amdWarp = (
            radialFov * (0.024 * lobe + 0.012 * wave1 - 0.022 * sstep(0.015, 0.16, rFov)) +
            tangFov * (0.014 * wave2)
        ) * amdEnv * cp.amd;
        uvOD = clamp(uvOD + uvOffsetFromYUp(amdWarp, aspect, invFovScale), 0.002, 0.998);
    }

    float dimness = 1.0 - saturate(ambientLight);
    float depthOD = sampleDepthM(uvOD);
    float objVergence = 1.0 / max(depthOD, 0.02);

    float darkDilate = 1.0 + 0.45 * sstep(0.10, 0.92, dimness);
    float brightFactor = sstep(0.05, 0.55, saturate(ambientLight));
    float nearReflex = sstep(0.40, 0.10, depthOD) * (0.45 + 0.55 * brightFactor);
    float pupilScale = max(0.38, darkDilate * (1.0 - nearReflex * 0.18));

    float eyeIsAphakic = step(0.5, cp.aphakia);
    float zonePowerD = cp.lensPowerD + cp.nearAddD * sp.isNearBifocalOpt;
    float effSpecPowerD = sp.isAphakic > 0.5 ? (sp.inLens * zonePowerD) : sp.effModernD;
    float powerErrorD = eyeIsAphakic * sp.inLens * (sp.isAphakic > 0.5 ? (cp.lensPowerD - 13.0) : (effSpecPowerD - 13.0));
    float nearTargetFocus = 1.0 / max(0.35, 0.5454545 + cp.nearAddD);
    float targetVergence = lerp(1.0 / 3.8, 1.0 / nearTargetFocus, sp.isAphakic * sp.isNearBifocalOpt) + powerErrorD;
    float dofScale = sqrt(max(pupilScale, 0.25));
    float dofTolerance = lerp(0.30, 0.72, sp.isAphakic * sp.isNearBifocalOpt) / dofScale;
    float aphakicCocD = eyeIsAphakic * max(0.0, abs(objVergence - targetVergence) - dofTolerance);

    // Jackson cross-cylinder vector subtraction
    float lensAxisRad = cp.lensAxisDeg * DEG_TO_RAD;
    float astigAxisRad = cp.astigmatismAxisDeg * DEG_TO_RAD;
    float2 eyeCylVec = cp.astigmatismD * float2(cos(2.0 * astigAxisRad), sin(2.0 * astigAxisRad));
    float2 lensCylVec = (sp.inLens * sp.isModernLens) * cp.lensCylD * float2(cos(2.0 * lensAxisRad), sin(2.0 * lensAxisRad));
    float2 netCylVec = (1.0 - eyeIsAphakic) * (eyeCylVec - lensCylVec);
    float residualAstigD = length(netCylVec);
    float netAstigAxisRad = residualAstigD > 1e-4 ? (0.5 * atan2(netCylVec.y, netCylVec.x)) : astigAxisRad;

    // Non-aphakic refractive vergence + Hofstetter presbyopia + fixed-plane IOL
    float pFrac = saturate(cp.presbyopiaD / 4.0);
    float accAmp = sp.isIol > 0.5 ? 0.0 : lerp(0.25, 7.5, pow(max(1.0 - pFrac, 1e-6), 1.65));
    float refDofTol = (sp.isIol > 0.5 ? 0.28 : 0.35) / dofScale;
    float minFocusD = cp.myopiaD + effSpecPowerD;
    float effAccAmp = lerp(accAmp, min(accAmp, 1.5), sstep(0.0, -1.0, minFocusD));
    float maxFocusD = minFocusD + effAccAmp + residualAstigD * 0.5;
    // Flat-screen games lack eye tracking: accommodate per-pixel within eye's real ciliary range [minFocusD, maxFocusD]
    // so non-refractive profiles (Wet AMD, Deuteranopia, Glaucoma, etc.) never blur hands/foreground while Myopia, Presbyopia, IOL & Aphakia blur exact out-of-range depths
    float activeFocusD = sp.isIol > 0.5 ? (minFocusD + residualAstigD * 0.25) : clamp(objVergence, minFocusD, maxFocusD);
    float refDefocusD = (1.0 - eyeIsAphakic) * max(0.0, abs(objVergence - activeFocusD) - refDofTol);
    float refBlur = clamp(refDefocusD * 0.0022 * pupilScale, 0.0, 0.038);
    float veil = eyeIsAphakic * sstep(0.45, 0.96, eyelidLight) * 0.032;

    float2 userAstDir = float2(-cos(netAstigAxisRad), sin(netAstigAxisRad));
    float sturmCenter = minFocusD + effAccAmp * 0.5 + residualAstigD * 0.25;
    float sturmDelta = clamp((objVergence - sturmCenter) / max(0.35, residualAstigD * 0.4), -1.0, 1.0);
    float2 conoidDir = sturmDelta < 0.0 ? float2(-userAstDir.y, userAstDir.x) : userAstDir;
    if (conoidDir.y < 0.0) conoidDir = -conoidDir;
    float conoidAniso = abs(sturmDelta);

    float3 areaOdLin = sampleBlurEye(uvOD);
    float localLinLuma = dot(areaOdLin, float3(0.2126, 0.7152, 0.0722));
    float pixelDarkMask = 1.0 - sstep(0.04, 0.28, localLinLuma);
    float scotopicBlur = sstep(0.22, 0.03, ambientLight) * pixelDarkMask * 0.0022;
    float neuralAcuityBlur = lerp(acuityBlurDom, acuityBlurNonDom, sp.inNonDomOnly);
    float acuityFloorAlb = cp.albinism * cp.albinism * ALBINISM_ACUITY_FLOOR;
    float amdMacBlur = cp.amd > 0.005 ? (1.0 - sstep(0.04, 0.16, length(pFovea))) * cp.amd * 0.0052 : 0.0;
    float baseAcuityBlur = max(neuralAcuityBlur + scotopicBlur, acuityFloorAlb) + amdMacBlur + cp.cataract * 0.0095;

    float opticalDefocusBlur = refBlur + residualAstigD * (0.00035 + 0.00045 * (1.0 - conoidAniso)) * pupilScale + sp.palSwim * 0.0052;
    float periphBlur = sp.isAphakic * sp.inLens * sp.periphFactor * sp.periphFactor * 0.0055 * sp.absPowerRatio;
    float aphakicCocBlur = aphakicCocD * 0.0060 * sp.absPowerRatio * pupilScale;
    float depthCocBlur = aphakicCocBlur + refBlur;
    float opticalBlurTotal = opticalDefocusBlur + periphBlur + aphakicCocBlur + sp.bifocalLine * 0.0032;
    float correctedBlur = clamp(length(float2(baseAcuityBlur, opticalBlurTotal)), 0.0, 0.038);
    float aphakicBlur = eyeIsAphakic * 0.044;
    float inCorrection = lerp(1.0, sp.inLens, eyeIsAphakic);
    float isoBlurOD = lerp(aphakicBlur, correctedBlur, inCorrection);

    float bakedAcuityOD = (bakedAcuityRt > 0.0001 && inCorrection > 0.5 && baseAcuityBlur >= bakedAcuityRt * 0.95)
        ? bakedAcuityRt
        : 0.0;
    float remIsoOD = bakedAcuityOD > 0.0001
        ? sqrt(max(0.0, isoBlurOD * isoBlurOD - bakedAcuityOD * bakedAcuityOD))
        : isoBlurOD;
    float depthCocShare = inCorrection * saturate(depthCocBlur / max(remIsoOD, 0.0005));
    float neuralPoolOD = sstep(0.0010, 0.0025, max(neuralAcuityBlur, acuityFloorAlb)) * inCorrection;

    float aphakicAstScale = clamp(cp.astigmatismD / 2.0, 0.0, 2.5);
    float aphakicAxRad = lerp(astigAxisRad, 0.0, sp.inNonDomOnly);
    float2 aphakicAxisDir = float2(-cos(aphakicAxRad), sin(aphakicAxRad));
    float2 aphakicAstDir = (objVergence - (targetVergence + 0.5)) < 0.0 ? float2(-aphakicAxisDir.y, aphakicAxisDir.x) : aphakicAxisDir;
    if (aphakicAstDir.y < 0.0) aphakicAstDir = -aphakicAstDir;
    float2 astDirOD = eyeIsAphakic > 0.5 ? aphakicAstDir : conoidDir;
    float astBlurOD = eyeIsAphakic > 0.5
        ? lerp(0.011, 0.0010 + sp.inNonDomOnly * 0.0010 + sp.periphFactor * 0.0032, sp.inLens) * aphakicAstScale
        : (residualAstigD * 0.0012 * conoidAniso * pupilScale + sp.palSwim * 0.0062);
    float pupilHoaBoost = 1.0 + dimness * 0.75;
    float iolHaloOD = cp.iolHalo * (0.18 + 0.82 * sstep(0.08, 0.88, dimness));
    float hoaOD = (eyeIsAphakic > 0.5
        ? lerp(0.55, 0.34, sp.inLens) * (0.25 + 0.75 * aphakicAstScale)
        : clamp(residualAstigD * 0.24 * sstep(0.05, 0.55, conoidAniso), 0.0, 0.85)) * pupilHoaBoost;
    float chromaOD = sp.isAphakic * sp.inLens * clamp(sp.rLens * sp.rLens * 0.0072 * sp.absPowerRatio, 0.0, 0.009);

    float retinalVis = 1.0;
    float3 linOD = sampleOD(
        uvOD, depthOD, depthCocShare, isoBlurOD, remIsoOD, bakedAcuityOD > 0.0001,
        neuralPoolOD, astBlurOD, astDirOD, hoaOD, iolHaloOD, mlnVelUV,
        chromaOD, sp.radialDir, veil, noiseAngle, eyeIsAphakic, ambientLight, aspect, invFovScale
    );
    linOD = applyLinearPathologies(
        linOD, uvOD, p, pFovea, sp.sunFilter, sp.specMult, sp.specAdd, cp,
        ambientLight, eyelidLight, mlnOffsetUV, uTime, aspect, invFovScale, retinalVis
    );
    float mesopicPath = dimness * lerp(0.35, 1.0, pixelDarkMask) * max(max(cp.glaucoma, cp.amd), cp.diabeticRetinopathy * 0.85);
    linOD *= (1.0 - mesopicPath * 0.48);

    float3 colOD = linearHdrToDisplay(linOD);
    float colLuma = dot(colOD, float3(0.299, 0.587, 0.114));
    float nonBlack = sstep(0.004, 0.06, colLuma);
    float lowAcuityDrop = sstep(0.004, 0.018, baseAcuityBlur) * 0.16 * nonBlack;
    float scotopic = sstep(0.20, 0.03, ambientLight) * pixelDarkMask * nonBlack * (1.0 - achromMix);
    float pivot = min(0.5, colLuma * 0.95);
    colOD = lerp(colOD, lerp(float3(0.42, 0.42, 0.42), colOD, 0.93), sp.inNonDomOnly * nonBlack);
    colOD = lerp(colOD, float3(colLuma, colLuma, colLuma), lowAcuityDrop * 0.35);
    colOD = lerp(colOD, (colOD - pivot) * 0.78 + pivot, lowAcuityDrop);
    colOD = lerp(colOD, float3(colLuma, colLuma, colLuma) * float3(0.86, 0.93, 1.06), scotopic * 0.52);

    float3 col = colOD;
    float2 dipTan = float2(tan(cp.diplopiaH * DEG_TO_RAD), tan(cp.diplopiaV * DEG_TO_RAD));
    if (length(dipTan) >= 1e-4) {
        EyeOptics opt;
        opt.eyeIsAphakic = eyeIsAphakic;
        opt.effSpecPowerD = effSpecPowerD;
        opt.targetVergence = targetVergence;
        opt.dofTolerance = dofTolerance;
        opt.accAmp = accAmp;
        opt.refDofTol = refDofTol;
        opt.pupilScale = pupilScale;
        opt.acuityBlurDom = acuityBlurDom;
        opt.acuityBlurNonDom = acuityBlurNonDom;
        opt.aphakicBlur = aphakicBlur;
        opt.inCorrection = inCorrection;
        opt.isoBlurOD = isoBlurOD;
        opt.astBlurOD = astBlurOD;
        opt.bakedAcuityRt = bakedAcuityRt;
        opt.conoidDir = conoidDir;
        opt.pupilHoaBoost = pupilHoaBoost;
        opt.hoaOD = hoaOD;
        opt.iolHaloOD = iolHaloOD;
        opt.veil = veil;
        opt.dimness = dimness;
        opt.ambientLight = ambientLight;
        opt.eyelidLight = eyelidLight;
        opt.achromMix = achromMix;
        opt.mlnOffsetUV = mlnOffsetUV;
        opt.mlnVelUV = mlnVelUV;
        opt.noiseAngle = noiseAngle;
        opt.uTime = uTime;
        opt.aspect = aspect;
        opt.fovScale = fovScale;
        opt.invFovScale = invFovScale;
        col = applyDiplopiaRivalry(colOD, areaOdLin, uvOD, depthOD, objVergence, dipTan, p, pFovea, sp, cp, opt, retinalVis);
    }

    float opticVis = 1.0 - max(sstep(0.92, 1.0, cp.glaucoma), sstep(0.93, 1.0, cp.retinitisPigmentosa));

    // Cortical photopsia flashes (normalized to 1080p vertical baseline for resolution invariance)
    float phospheneScale = cp.phosphenes * 2.0;
    if (phospheneScale > 0.005) {
        float phosDimBoost = 1.0 + (1.0 - saturate(ambientLight)) * 0.45;
        float pxScale = 1080.0 / max(float(BUFFER_HEIGHT), 1.0);
        float3 phos = computeFlashPhosphenes((px + mlnOffsetUV * float2(BUFFER_WIDTH, BUFFER_HEIGHT) * 0.35) * pxScale, uTime) * phospheneScale * phosDimBoost;
        float phosMag = max(phos.r, max(phos.g, phos.b));
        if (phosMag > 1e-4) {
            float3 phosBgDisp = linearHdrToDisplay(sampleBlurEye(uvOD));
            float edgeContrast = sstep(0.07, 0.34, length(col - phosBgDisp));
            float seeThrough = lerp(1.0, 0.30, edgeContrast);
            float bgLuma = dot(col, float3(0.299, 0.587, 0.114));
            float brightBg = sstep(0.55, 0.92, bgLuma);
            float3 phosHue = phos / phosMag;
            float3 darkBlend = col + phos * seeThrough;
            float3 brightGlint = max(col, col * 0.96 + phosHue * clamp(phosMag * 1.45 * seeThrough, 0.0, 0.34));
            col = lerp(darkBlend, brightGlint, brightBg);
        }
    }

    if (cp.floaters > 0.005) {
        col = applyFloaters(col, p, cp, ambientLight, mlnOffsetUV, uTime, aspect, retinalVis, opticVis);
    }

    if (CompareMode == 1) {
        float distSplit = abs(px.x - splitX * float(BUFFER_WIDTH));
        if (distSplit < 1.0) col = float3(0.95, 0.95, 0.95);
        else if (distSplit < 2.0) col = float3(0.10, 0.10, 0.10);
    }

    return float4(saturate(col), 1.0);
}

// ============================================================================
// Technique Definition
// ============================================================================

technique Vuarbit <
    ui_label = "Vuarbit Clinical Vision Simulator";
    ui_tooltip = "First-person clinical vision simulator (vuarbit.bulligan.com).";
> {
    pass Linearize {
        VertexShader = PostProcessVS;
        PixelShader  = LinearizePS;
        RenderTarget = texVuarbitLinear;
    }
    pass DownQuarter {
        VertexShader = PostProcessVS;
        PixelShader  = DownQuarterPS;
        RenderTarget = texVuarbitBlurV;
    }
    pass BlurH {
        VertexShader = PostProcessVS;
        PixelShader  = BlurHPS;
        RenderTarget = texVuarbitBlurH;
    }
    pass BlurV {
        VertexShader = PostProcessVS;
        PixelShader  = BlurVPS;
        RenderTarget = texVuarbitBlurV;
    }
    pass Ambient {
        VertexShader = PostProcessVS;
        PixelShader  = AmbientPS;
        RenderTarget = texVuarbitAmbient;
    }
    pass AcuityDown {
        VertexShader = PostProcessVS;
        PixelShader  = AcuityDownPS;
        RenderTarget = texVuarbitAcuityV;
    }
    pass AcuityH {
        VertexShader = PostProcessVS;
        PixelShader  = AcuityHPS;
        RenderTarget = texVuarbitAcuityH;
    }
    pass AcuityV {
        VertexShader = PostProcessVS;
        PixelShader  = AcuityVPS;
        RenderTarget = texVuarbitAcuityV;
    }
    pass VuarbitMain {
        VertexShader = PostProcessVS;
        PixelShader  = VuarbitMainPS;
    }
}
