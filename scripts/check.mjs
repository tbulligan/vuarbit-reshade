#!/usr/bin/env node
/**
 * Static syntax, ReShade FX idiom, preset parity, and optical math checks for Vuarbit.fx.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { CLINICAL_FIELDS, buildPresetsFromFx, extractBraceBlock, stripFxComments } from './gen_presets.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const FX_PATH = path.join(ROOT, 'reshade-shaders', 'Shaders', 'Vuarbit.fx');
const PRESETS_DIR = path.join(ROOT, 'Presets');

const fxRaw = fs.readFileSync(FX_PATH, 'utf8');
// String-aware comment strip so URLs like https:// in tooltips never break parsing
const fxNoComments = stripFxComments(fxRaw);
// Strip string literal contents for delimiter & GLSLism scans
const fxCodeOnly = fxNoComments.replace(/"(?:\\.|[^"\\])*"/g, '""');

let failures = 0;
function assert(cond, msg) {
  if (!cond) {
    console.error(`FAIL: ${msg}`);
    failures += 1;
  }
}

// 1. Balanced delimiters & preprocessor guards
let braces = 0;
let parens = 0;
for (const ch of fxCodeOnly) {
  if (ch === '{') braces += 1;
  else if (ch === '}') braces -= 1;
  else if (ch === '(') parens += 1;
  else if (ch === ')') parens -= 1;
  assert(braces >= 0, 'Unmatched closing brace }');
  assert(parens >= 0, 'Unmatched closing paren )');
}
assert(braces === 0, `Unbalanced braces: net ${braces}`);
assert(parens === 0, `Unbalanced parens: net ${parens}`);

const ifCount = (fxCodeOnly.match(/^\s*#if(?:ndef|def)?\b/gm) || []).length;
const endifCount = (fxCodeOnly.match(/^\s*#endif\b/gm) || []).length;
assert(ifCount === endifCount, `Unbalanced #if/#endif (${ifCount} vs ${endifCount})`);

// 2. Zero leftover GLSLisms
const glslForbidden = [
  [/\bvec[234]\b/, 'GLSL vecN'],
  [/\bmat[234]\b/, 'GLSL matN'],
  [/\bmix\s*\(/, 'GLSL mix()'],
  [/\bfract\s*\(/, 'GLSL fract()'],
  [/\btexture2D\s*\(/, 'GLSL texture2D()'],
  [/\bgl_FragColor\b/, 'GLSL gl_FragColor'],
  [/\batan\s*\(/, 'GLSL atan() (use atan2)'],
  [/\bmod\s*\(/, 'GLSL mod() (use modPos)'],
  [/\bvarying\b/, 'GLSL varying'],
  [/\bsmoothstep\s*\(/, 'raw smoothstep() (use portable sstep)'],
];
for (const [re, label] of glslForbidden) {
  assert(!re.test(fxCodeOnly), `Found forbidden ${label} in Vuarbit.fx`);
}

// 3. Parse declared uniforms, textures, samplers, and pixel shaders
const uniforms = new Map();
const uniformRe = /uniform\s+(bool|int|float[234]?)\s+(\w+)\s*<([\s\S]*?)>\s*(?:=\s*([^;]+))?;/g;
let m;
const seenCategories = [];
let prevCategory = null;
while ((m = uniformRe.exec(fxNoComments)) !== null) {
  const [, type, name, meta, defRaw] = m;
  const isSource = /source\s*=\s*"[^"]+"/.test(meta);
  const minMatch = meta.match(/ui_min\s*=\s*([-0-9.]+)/);
  const maxMatch = meta.match(/ui_max\s*=\s*([-0-9.]+)/);
  const typeMatch = meta.match(/ui_type\s*=\s*"([^"]+)"/);
  const catMatch = meta.match(/ui_category\s*=\s*"([^"]+)"/);
  const hasUnits = /ui_units\s*=/.test(meta);
  const hasTooltip = /ui_tooltip\s*=\s*"[^"]+"/.test(meta);
  const uiType = typeMatch ? typeMatch[1] : null;
  const defVal = defRaw !== undefined ? (defRaw.trim() === 'true' ? 1 : defRaw.trim() === 'false' ? 0 : Number(defRaw.trim())) : null;

  if (!isSource) {
    assert(hasTooltip, `UI uniform ${name} missing ui_tooltip`);
  }
  if (hasUnits) {
    assert(uiType === 'slider' || uiType === 'drag', `Uniform ${name} uses ui_units on unsupported ui_type="${uiType}"`);
  }
  if (catMatch) {
    const cat = catMatch[1];
    if (cat !== prevCategory) {
      assert(!seenCategories.includes(cat), `Non-contiguous ui_category "${cat}" (ReShade requires sequential grouping)`);
      seenCategories.push(cat);
      prevCategory = cat;
    }
  }
  if (uiType === 'combo' || uiType === 'radio') {
    const itemsBlock = meta.match(/ui_items\s*=\s*([\s\S]*?);/);
    assert(Boolean(itemsBlock), `Choice uniform ${name} (${uiType}) missing ui_items`);
    if (itemsBlock) {
      const joined = [...itemsBlock[1].matchAll(/"((?:\\.|[^"\\])*)"/g)].map((x) => x[1]).join('');
      assert(joined.endsWith('\\0'), `Choice uniform ${name} (${uiType}) ui_items must end with \\0`);
      const count = joined.split('\\0').filter(Boolean).length;
      uniforms.set(name, { type, min: 0, max: count - 1, defVal, isSource });
      continue;
    }
  }
  uniforms.set(name, {
    type,
    min: minMatch ? Number(minMatch[1]) : type === 'bool' ? 0 : -Infinity,
    max: maxMatch ? Number(maxMatch[1]) : type === 'bool' ? 1 : Infinity,
    defVal,
    isSource,
  });
}
assert(uniforms.size >= 40, `Expected >=40 uniforms, parsed ${uniforms.size}`);

const textures = new Set([...fxCodeOnly.matchAll(/texture2D\s+(\w+)\s*\{/g)].map((x) => x[1]));
const samplers = new Map();
for (const sm of fxCodeOnly.matchAll(/sampler2D\s+(\w+)\s*\{([\s\S]*?)\}/g)) {
  const texMatch = sm[2].match(/Texture\s*=\s*(\w+)\s*;/);
  assert(texMatch && textures.has(texMatch[1]), `Sampler ${sm[1]} references unknown texture`);
  samplers.set(sm[1], texMatch ? texMatch[1] : null);
}

const pixelShaders = new Map();
for (const ps of fxCodeOnly.matchAll(/float4\s+(\w+PS)\s*\([^)]*\)\s*:\s*SV_Target\s*\{/g)) {
  pixelShaders.set(ps[1], extractBraceBlock(fxCodeOnly, ps.index + ps[0].length - 1));
}

// 4. Verify technique passes & no read-write target hazards
const passRe = /pass\s+(\w+)\s*\{([\s\S]*?)\}/g;
let passCount = 0;
while ((m = passRe.exec(fxCodeOnly)) !== null) {
  passCount += 1;
  const [, passName, body] = m;
  const psMatch = body.match(/PixelShader\s*=\s*(\w+)\s*;/);
  const rtMatch = body.match(/RenderTarget\s*=\s*(\w+)\s*;/);
  assert(psMatch && pixelShaders.has(psMatch[1]), `Pass ${passName} references unknown PixelShader`);
  if (rtMatch) {
    const rtTex = rtMatch[1];
    assert(textures.has(rtTex), `Pass ${passName} RenderTarget ${rtTex} undeclared`);
    const psBody = pixelShaders.get(psMatch[1]) || '';
    for (const [sName, sTex] of samplers.entries()) {
      if (sTex === rtTex) {
        assert(!new RegExp(`\\b${sName}\\b`).test(psBody), `Read-write hazard in pass ${passName}: ${psMatch[1]} reads ${sName} (${rtTex}) while writing ${rtTex}`);
      }
    }
  }
}
assert(passCount === 9, `Expected 9 passes in Vuarbit technique, found ${passCount}`);

// 4b. Verify critical shader math invariants
const ambTexMatch = /texture2D\s+texVuarbitAmbient\s*\{([\s\S]*?)\}/.exec(fxCodeOnly);
assert(
  Boolean(ambTexMatch && /Width\s*=\s*4\s*;/.test(ambTexMatch[1]) && /Height\s*=\s*4\s*;/.test(ambTexMatch[1])),
  'texVuarbitAmbient must be 4x4 so 4 bilinear reads at 0.25/0.75 cover 100% of frame',
);
const linPsBody = pixelShaders.get('LinearizePS') || '';
assert(
  /depthM\s*=\s*clamp\([^;]+,\s*0\.02,\s*5000\.0\s*\)\s*;/.test(linPsBody),
  'LinearizePS must upper-clamp depthM well below RGBA16F max (65504)',
);
const nearRemapMatch = /if\s*\(\s*DepthMode\s*==\s*0\s*&&\s*depthM\s*<\s*([0-9.]+)\s*\)\s*depthM\s*=\s*([0-9.]+)\s*\+\s*depthM\s*\*\s*\(\s*([0-9.]+)\s*\/\s*([0-9.]+)\s*\)\s*;/.exec(linPsBody);
assert(Boolean(nearRemapMatch), 'LinearizePS must gate near-depth viewmodel remap to DepthMode == 0');
if (nearRemapMatch) {
  const thresh = Number(nearRemapMatch[1]);
  const base = Number(nearRemapMatch[2]);
  const span = Number(nearRemapMatch[3]);
  const denom = Number(nearRemapMatch[4]);
  assert(Math.abs(denom - thresh) < 1e-6 && Math.abs(base + span - thresh) < 1e-6, `LinearizePS near-depth remap must be continuous at ${thresh}m`);
  const mappedHand = base + 0.025 * (span / denom);
  assert(
    mappedHand >= 0.20 && mappedHand <= 0.26,
    `LinearizePS near-depth remap maps 0.025m to ${mappedHand.toFixed(4)}m (must stay in [0.20, 0.26]m for near reading/myopia focus without heavyBlur blowout)`,
  );
}
const nysMatch = /void\s+computeNystagmus\s*\([^)]*\)\s*\{/.exec(fxCodeOnly);
assert(
  Boolean(nysMatch && /dxDeg\s*\/\s*\(\s*62\.0\s*\*\s*aspect\s*\)/.test(extractBraceBlock(fxCodeOnly, nysMatch.index + nysMatch[0].length - 1))),
  'computeNystagmus must divide horizontal dxDeg by aspect for UV space',
);

// 5. Validate all 14 .ini presets against Vuarbit.fx uniforms, ranges & gen_presets output
const iniFiles = fs.readdirSync(PRESETS_DIR).filter((f) => f.endsWith('.ini')).sort();
assert(iniFiles.length === 14, `Expected 14 preset .ini files, found ${iniFiles.length}`);
const expectedPresets = new Map(buildPresetsFromFx(fxRaw).map((p) => [p.file, p.content]));
assert(expectedPresets.size === iniFiles.length, `gen_presets count (${expectedPresets.size}) != Presets/*.ini (${iniFiles.length})`);

const parsedPresets = [];
for (const file of iniFiles) {
  const txt = fs.readFileSync(path.join(PRESETS_DIR, file), 'utf8');
  assert(expectedPresets.get(file) === txt, `${file}: out of sync with gen_presets.mjs / Vuarbit.fx (run node scripts/gen_presets.mjs)`);
  assert(txt.includes('Techniques=Vuarbit@Vuarbit.fx'), `${file} missing Techniques=Vuarbit@Vuarbit.fx`);
  assert(txt.includes('[Vuarbit.fx]'), `${file} missing [Vuarbit.fx] section`);
  const section = txt.split('[Vuarbit.fx]')[1] || '';
  const values = {};
  for (const line of section.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith(';')) continue;
    const eq = trimmed.indexOf('=');
    assert(eq > 0, `${file}: malformed line "${trimmed}"`);
    const key = trimmed.slice(0, eq).trim();
    const val = Number(trimmed.slice(eq + 1).trim());
    assert(uniforms.has(key), `${file}: unknown uniform "${key}"`);
    assert(Number.isFinite(val), `${file}: non-numeric value for "${key}"`);
    const spec = uniforms.get(key);
    if (spec) {
      assert(val >= spec.min - 1e-6 && val <= spec.max + 1e-6, `${file}: ${key}=${val} out of range [${spec.min}, ${spec.max}]`);
    }
    values[key] = val;
  }
  assert(values.Preset === 0, `${file}: expected Preset=0 so explicit sliders apply, got ${values.Preset}`);
  for (const [uName, spec] of uniforms.entries()) {
    if (!spec.isSource) {
      assert(Object.hasOwn(values, uName), `${file}: missing UI uniform "${uName}"`);
    }
  }
  const fxDepthDef = uniforms.get('DepthScaleMeters')?.defVal;
  assert(
    Number.isFinite(fxDepthDef) && Math.abs(values.DepthScaleMeters - fxDepthDef) <= 1e-6,
    `${file}: DepthScaleMeters=${values.DepthScaleMeters} drifts from Vuarbit.fx default ${fxDepthDef}`,
  );
  parsedPresets.push({ file, values });
}

const sevMatch = /void\s+applyPresetSeverity\s*\([^)]*\)\s*\{/.exec(fxCodeOnly);
assert(Boolean(sevMatch), 'applyPresetSeverity() not found in Vuarbit.fx');
if (sevMatch) {
  const sevBody = extractBraceBlock(fxCodeOnly, sevMatch.index + sevMatch[0].length - 1);
  for (let id = 3; id <= 14; id += 1) {
    assert(new RegExp(`presetId\\s*==\\s*${id}\\b`).test(sevBody), `applyPresetSeverity() missing branch for Preset ${id}`);
  }
}

// 5b. Verify parity against sibling ../vuarbit/src/personas.js when present locally
const UPSTREAM_PERSONAS = path.resolve(ROOT, '..', 'vuarbit', 'src', 'personas.js');
const LENS_ENUM = ['none', 'aphakic_bifocal', 'single_vision', 'bifocal', 'progressive', 'pseudophakic_iol', 'sunglasses'];
const CVD_ENUM = ['none', 'deutan', 'protan', 'tritan', 'achromatopsia'];
let upstreamChecked = false;
if (fs.existsSync(UPSTREAM_PERSONAS)) {
  const { PERSONAS } = await import(pathToFileURL(UPSTREAM_PERSONAS).href);
  // ReShade uses Compare Normal (20/20) bypass instead of a separate Normal Vision preset
  const upstream = PERSONAS.filter((p) => p.id !== 'normal');
  assert(upstream.length === parsedPresets.length, `Upstream clinical persona count (${upstream.length}) != ReShade presets (${parsedPresets.length})`);
  for (let i = 0; i < Math.min(upstream.length, parsedPresets.length); i += 1) {
    const p = upstream[i];
    const { file, values: ini } = parsedPresets[i];
    const expectedGlassesMode = p.defaultGlassesOn ? 0 : 2;
    assert(ini.GlassesMode === expectedGlassesMode, `Upstream ${p.id} (${file}): defaultGlassesOn=${p.defaultGlassesOn} requires GlassesMode=${expectedGlassesMode}, got ${ini.GlassesMode}`);
    for (const [vKey, iniKey] of CLINICAL_FIELDS) {
      const expected = p.settings[vKey];
      const actual = vKey === 'lensProfile'
        ? LENS_ENUM[ini[iniKey]]
        : vKey === 'cvdType'
          ? CVD_ENUM[ini[iniKey]]
          : ini[iniKey];
      const ok = typeof expected === 'number'
        ? Math.abs(expected - actual) <= 1e-4
        : expected === actual;
      assert(ok, `Upstream drift on ${p.id}.${vKey} (${file}): vuarbit=${expected} vs reshade=${actual}`);
    }
  }
  upstreamChecked = true;
}

// 6. Verify invertible SDR <-> pseudo-HDR highlight shoulder using constants parsed from Vuarbit.fx
const shoulderMatch = /float\s+getShoulderA\s*\(\s*\)\s*\{[\s\S]*?([0-9.]+)\s*\*\s*\(\s*1\.0\s*-\s*exp\(\s*-([0-9.]+)\s*\*\s*b\s*\)\s*\)/.exec(fxCodeOnly);
const kneeMatch = /displayToLinearHdr[\s\S]*?if\s*\(\s*y\s*<=\s*([0-9.]+)\s*\)\s*return\s+lin;[\s\S]*?\(\s*y\s*-\s*[0-9.]+\s*\)\s*\/\s*([0-9.]+)/.exec(fxCodeOnly);
assert(Boolean(shoulderMatch && kneeMatch), 'Could not parse SDR highlight shoulder constants from Vuarbit.fx');
if (shoulderMatch && kneeMatch) {
  const aMax = Number(shoulderMatch[1]);
  const aRate = Number(shoulderMatch[2]);
  const knee = Number(kneeMatch[1]);
  const span = Number(kneeMatch[2]);
  assert(Math.abs(knee + span - 1.0) < 1e-6, `Shoulder knee (${knee}) + span (${span}) must equal 1.0`);

  const srgbToLin = (c) => (c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4));
  const linToSrgb = (c) => {
    const x = Math.min(1, Math.max(0, c));
    return x <= 0.0031308 ? x * 12.92 : 1.055 * Math.pow(x, 1 / 2.4) - 0.055;
  };
  const roundTripRgb = (rgb, boost) => {
    const a = boost <= 0.001 ? 0 : aMax * (1 - Math.exp(-aRate * boost));
    const lin = rgb.map(srgbToLin);
    const y = lin[0] * 0.2126 + lin[1] * 0.7152 + lin[2] * 0.0722;
    let hdr = lin;
    if (a > 1e-4 && y > knee) {
      const w = Math.min((y - knee) / span, 0.9995);
      const yHdr = knee + span * (w / Math.max(1 - a * w, 0.05));
      hdr = lin.map((v) => v * (yHdr / Math.max(y, 1e-6)));
    }
    const y2 = hdr[0] * 0.2126 + hdr[1] * 0.7152 + hdr[2] * 0.0722;
    let out = hdr;
    if (a > 1e-4 && y2 > knee) {
      const z = (y2 - knee) / span;
      const yOut = knee + span * (z / (1 + a * z));
      out = hdr.map((v) => v * (yOut / Math.max(y2, 1e-6)));
    }
    return out.map(linToSrgb);
  };

  const samples = [
    ...Array.from({ length: 21 }, (_, i) => [i / 20, i / 20, i / 20]),
    [1, 0, 0], [0, 1, 0], [0, 0, 1], [1, 1, 0], [0, 1, 1], [1, 0, 1], [1, 0.92, 0.3], [0.95, 0.95, 1],
  ];
  for (const boost of [0.0, 0.5, 1.0, 2.0]) {
    for (const rgb of samples) {
      const rt = roundTripRgb(rgb, boost);
      for (let ch = 0; ch < 3; ch += 1) {
        assert(Math.abs(rt[ch] - rgb[ch]) < 5e-4, `Shoulder round-trip mismatch at rgb=[${rgb}], boost=${boost}: got [${rt}]`);
      }
    }
  }
}

// 7. Privacy check (no local paths)
for (const rel of ['README.md', 'reshade-shaders/Shaders/Vuarbit.fx']) {
  const content = fs.readFileSync(path.join(ROOT, rel), 'utf8');
  assert(!/\/home\/|C:\\Users\\/i.test(content), `Local filesystem path leaked in ${rel}`);
}

if (failures > 0) {
  console.error(`\n${failures} check(s) failed.`);
  process.exit(1);
}
console.log(
  `ALL CHECKS PASSED: Vuarbit.fx (${uniforms.size} uniforms, ${passCount} passes) + ${iniFiles.length} presets verified`
  + `${upstreamChecked ? ' (+ upstream ../vuarbit parity)' : ''}. Note: no live ReShade FX compiler on PATH (static checks only).`,
);
