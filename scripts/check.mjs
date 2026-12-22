#!/usr/bin/env node
/**
 * Static syntax, ReShade FX idiom, preset parity, and optical math checks for Vuarbit.fx.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const FX_PATH = path.join(ROOT, 'reshade-shaders', 'Shaders', 'Vuarbit.fx');
const PRESETS_DIR = path.join(ROOT, 'Presets');

const fxRaw = fs.readFileSync(FX_PATH, 'utf8');
// Strip block and line comments for syntax/GLSLism scans
const fxNoComments = fxRaw
  .replace(/\/\*[\s\S]*?\*\//g, '')
  .replace(/\/\/.*$/gm, '');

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
for (const ch of fxNoComments) {
  if (ch === '{') braces += 1;
  else if (ch === '}') braces -= 1;
  else if (ch === '(') parens += 1;
  else if (ch === ')') parens -= 1;
  assert(braces >= 0, 'Unmatched closing brace }');
  assert(parens >= 0, 'Unmatched closing paren )');
}
assert(braces === 0, `Unbalanced braces: net ${braces}`);
assert(parens === 0, `Unbalanced parens: net ${parens}`);

const ifCount = (fxNoComments.match(/^\s*#if(?:ndef|def)?\b/gm) || []).length;
const endifCount = (fxNoComments.match(/^\s*#endif\b/gm) || []).length;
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
  assert(!re.test(fxNoComments), `Found forbidden ${label} in Vuarbit.fx`);
}

// 3. Parse declared uniforms, textures, samplers, and pixel shaders
const uniforms = new Map();
const uniformRe = /uniform\s+(bool|int|float[234]?)\s+(\w+)\s*<([\s\S]*?)>\s*(?:=[^;]+)?;/g;
let m;
const seenCategories = [];
let prevCategory = null;
while ((m = uniformRe.exec(fxNoComments)) !== null) {
  const [, type, name, meta] = m;
  const minMatch = meta.match(/ui_min\s*=\s*([-0-9.]+)/);
  const maxMatch = meta.match(/ui_max\s*=\s*([-0-9.]+)/);
  const typeMatch = meta.match(/ui_type\s*=\s*"([^"]+)"/);
  const catMatch = meta.match(/ui_category\s*=\s*"([^"]+)"/);
  if (catMatch) {
    const cat = catMatch[1];
    if (cat !== prevCategory) {
      assert(!seenCategories.includes(cat), `Non-contiguous ui_category "${cat}" (ReShade requires sequential grouping)`);
      seenCategories.push(cat);
      prevCategory = cat;
    }
  }
  if (typeMatch && typeMatch[1] === 'combo') {
    const itemsBlock = meta.match(/ui_items\s*=\s*([\s\S]*?);/);
    assert(Boolean(itemsBlock), `Combo uniform ${name} missing ui_items`);
    if (itemsBlock) {
      const joined = [...itemsBlock[1].matchAll(/"((?:\\.|[^"\\])*)"/g)].map((x) => x[1]).join('');
      assert(joined.endsWith('\\0'), `Combo uniform ${name} ui_items must end with \\0`);
      const count = joined.split('\\0').filter(Boolean).length;
      uniforms.set(name, { type, min: 0, max: count - 1 });
      continue;
    }
  }
  uniforms.set(name, {
    type,
    min: minMatch ? Number(minMatch[1]) : type === 'bool' ? 0 : -Infinity,
    max: maxMatch ? Number(maxMatch[1]) : type === 'bool' ? 1 : Infinity,
  });
}
assert(uniforms.size >= 40, `Expected >=40 uniforms, parsed ${uniforms.size}`);

const textures = new Set([...fxNoComments.matchAll(/texture2D\s+(\w+)\s*\{/g)].map((x) => x[1]));
const samplers = new Map();
for (const sm of fxNoComments.matchAll(/sampler2D\s+(\w+)\s*\{([\s\S]*?)\}/g)) {
  const texMatch = sm[2].match(/Texture\s*=\s*(\w+)\s*;/);
  assert(texMatch && textures.has(texMatch[1]), `Sampler ${sm[1]} references unknown texture`);
  samplers.set(sm[1], texMatch ? texMatch[1] : null);
}

function extractBraceBlock(src, openIdx) {
  let depth = 1;
  let i = openIdx + 1;
  while (i < src.length && depth > 0) {
    if (src[i] === '{') depth += 1;
    else if (src[i] === '}') depth -= 1;
    i += 1;
  }
  return src.slice(openIdx + 1, i - 1);
}

const pixelShaders = new Map();
for (const ps of fxNoComments.matchAll(/float4\s+(\w+PS)\s*\([^)]*\)\s*:\s*SV_Target\s*\{/g)) {
  pixelShaders.set(ps[1], extractBraceBlock(fxNoComments, ps.index + ps[0].length - 1));
}

// 4. Verify technique passes & no read-write target hazards
const passRe = /pass\s+(\w+)\s*\{([\s\S]*?)\}/g;
let passCount = 0;
while ((m = passRe.exec(fxNoComments)) !== null) {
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

// 5. Validate all 15 .ini presets against Vuarbit.fx uniforms & ranges
const iniFiles = fs.readdirSync(PRESETS_DIR).filter((f) => f.endsWith('.ini')).sort();
assert(iniFiles.length === 15, `Expected 15 preset .ini files, found ${iniFiles.length}`);
const parsedPresets = [];
for (const file of iniFiles) {
  const txt = fs.readFileSync(path.join(PRESETS_DIR, file), 'utf8');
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
  parsedPresets.push({ file, values });
}

// 5b. Verify Vuarbit.fx built-in Preset 1..15 blocks match Presets/*.ini 1:1
const CLINICAL_FIELDS = [
  ['aphakia', 'Aphakia'], ['lensProfile', 'LensProfile'], ['lensPowerD', 'LensPowerD'],
  ['nearAddD', 'NearAddD'], ['lensCylD', 'LensCylD'], ['lensAxisDeg', 'LensAxisDeg'],
  ['myopiaD', 'MyopiaD'], ['presbyopiaD', 'PresbyopiaD'], ['astigmatismD', 'AstigmatismD'],
  ['astigmatismAxisDeg', 'AstigmatismAxisDeg'], ['vodAcuity', 'VodAcuity'], ['vosAcuity', 'VosAcuity'],
  ['diplopiaH', 'DiplopiaH'], ['diplopiaV', 'DiplopiaV'], ['mlnScale', 'MlnScale'],
  ['phosphenes', 'Phosphenes'], ['floaters', 'Floaters'], ['glaucoma', 'Glaucoma'],
  ['amd', 'WetAMD'], ['albinism', 'OcularAlbinism'], ['cataract', 'Cataract'],
  ['diabeticRetinopathy', 'DiabeticRetinopathy'], ['retinitisPigmentosa', 'RetinitisPigmentosa'],
  ['cvdType', 'CvdType'], ['cvdSeverity', 'CvdSeverity'],
];

const rpMatch = /ClinicalParams\s+resolveParams\s*\(\s*\)\s*\{/.exec(fxNoComments);
assert(Boolean(rpMatch), 'resolveParams() not found in Vuarbit.fx');
if (rpMatch) {
  const rpBody = extractBraceBlock(fxNoComments, rpMatch.index + rpMatch[0].length - 1);
  const initSection = rpBody.split(/if\s*\(\s*Preset\s*==\s*0\s*\)/)[0] || '';
  const fxDefaults = {};
  for (const [, k, v] of initSection.matchAll(/cp\.(\w+)\s*=\s*([-0-9.]+)\s*;/g)) {
    fxDefaults[k] = Number(v);
  }
  const fxPresetBlocks = new Map();
  for (const pm of rpBody.matchAll(/else\s+if\s*\(\s*Preset\s*==\s*(\d+)\s*\)\s*\{/g)) {
    fxPresetBlocks.set(Number(pm[1]), extractBraceBlock(rpBody, pm.index + pm[0].length - 1));
  }
  assert(fxPresetBlocks.size === parsedPresets.length, `Expected ${parsedPresets.length} Preset blocks in Vuarbit.fx, found ${fxPresetBlocks.size}`);
  for (let i = 0; i < parsedPresets.length; i += 1) {
    const id = i + 1;
    const { file, values: ini } = parsedPresets[i];
    const body = fxPresetBlocks.get(id);
    assert(body !== undefined, `Missing Preset == ${id} block in Vuarbit.fx`);
    if (body === undefined) continue;
    const fxVals = { ...fxDefaults };
    for (const [, k, v] of body.matchAll(/cp\.(\w+)\s*=\s*([-0-9.]+)\s*;/g)) {
      fxVals[k] = Number(v);
    }
    const defaultGlasses = /defaultGlasses\s*=\s*true\s*;/.test(body);
    const expectedGlassesMode = defaultGlasses ? 1 : 2;
    assert(ini.GlassesMode === expectedGlassesMode, `Preset ${id} (${file}): defaultGlasses=${defaultGlasses} requires GlassesMode=${expectedGlassesMode}, got ${ini.GlassesMode}`);
    for (const [fxKey, iniKey] of CLINICAL_FIELDS) {
      assert(Object.hasOwn(fxVals, fxKey), `Preset ${id} (${file}): resolveParams() missing initializer for cp.${fxKey}`);
      assert(
        Math.abs(fxVals[fxKey] - ini[iniKey]) <= 1e-4,
        `Preset ${id} (${file}) drift on ${iniKey}: Vuarbit.fx=${fxVals[fxKey]} vs ini=${ini[iniKey]}`,
      );
    }
  }
}

// 5c. Verify parity against sibling ../vuarbit/src/personas.js when present locally
const UPSTREAM_PERSONAS = path.resolve(ROOT, '..', 'vuarbit', 'src', 'personas.js');
const LENS_ENUM = ['none', 'aphakic_bifocal', 'single_vision', 'bifocal', 'progressive', 'pseudophakic_iol', 'sunglasses'];
const CVD_ENUM = ['none', 'deutan', 'protan', 'tritan', 'achromatopsia'];
let upstreamChecked = false;
if (fs.existsSync(UPSTREAM_PERSONAS)) {
  const { PERSONAS } = await import(pathToFileURL(UPSTREAM_PERSONAS).href);
  assert(PERSONAS.length === parsedPresets.length, `Upstream persona count (${PERSONAS.length}) != ReShade presets (${parsedPresets.length})`);
  for (let i = 0; i < Math.min(PERSONAS.length, parsedPresets.length); i += 1) {
    const p = PERSONAS[i];
    const { file, values: ini } = parsedPresets[i];
    const expectedGlassesMode = p.defaultGlassesOn ? 1 : 2;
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

// 6. Verify invertible SDR <-> pseudo-HDR highlight shoulder identity
function srgbToLinear(c) {
  return c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
}
function linearToSrgb(c) {
  const x = Math.min(1, Math.max(0, c));
  return x <= 0.0031308 ? x * 12.92 : 1.055 * Math.pow(x, 1 / 2.4) - 0.055;
}
function roundTripShoulder(c, boost) {
  const a = boost <= 0.001 ? 0 : 0.93 * (1 - Math.exp(-2.85 * boost));
  const y = srgbToLinear(c);
  let yHdr = y;
  if (a > 1e-4 && y > 0.7) {
    const w = Math.min((y - 0.7) / 0.3, 0.9995);
    yHdr = 0.7 + 0.3 * (w / Math.max(1 - a * w, 0.05));
  }
  let yOut = yHdr;
  if (a > 1e-4 && yHdr > 0.7) {
    const z = (yHdr - 0.7) / 0.3;
    yOut = 0.7 + 0.3 * (z / (1 + a * z));
  }
  return linearToSrgb(yOut);
}
for (const boost of [0.0, 0.5, 1.0, 2.0]) {
  for (let i = 0; i <= 100; i += 1) {
    const c = i / 100;
    const rt = roundTripShoulder(c, boost);
    assert(Math.abs(rt - c) < 5e-4, `Shoulder round-trip mismatch at c=${c}, boost=${boost}: got ${rt}`);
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
console.log(`ALL CHECKS PASSED: Vuarbit.fx (${uniforms.size} uniforms, ${passCount} passes) + ${iniFiles.length} presets verified${upstreamChecked ? ' (+ upstream ../vuarbit parity)' : ''}.`);
