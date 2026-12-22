#!/usr/bin/env node
/**
 * Generate ReShade .ini presets for all 14 Vuarbit clinical profiles directly
 * from Vuarbit.fx (single source of truth). Pass --check to verify Presets/*.ini
 * match without writing.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const FX_PATH = path.join(ROOT, 'reshade-shaders', 'Shaders', 'Vuarbit.fx');
const PRESETS_DIR = path.join(ROOT, 'Presets');

export const CLINICAL_FIELDS = [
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

const PRESET_META = [
  { id: 1,  file: 'Vuarbit_01_Frut_Aphakia.ini',         title: 'Frut (Childhood Aphakia)' },
  { id: 2,  file: 'Vuarbit_02_Grant_IOL.ini',            title: 'Grant (Adult Pseudophakic IOL)' },
  { id: 3,  file: 'Vuarbit_03_Glaucoma.ini',             title: 'Primary Open-Angle Glaucoma' },
  { id: 4,  file: 'Vuarbit_04_Wet_AMD.ini',              title: 'Macular Degeneration (Wet AMD)' },
  { id: 5,  file: 'Vuarbit_05_Cataracts.ini',            title: 'Nuclear & Cortical Cataracts' },
  { id: 6,  file: 'Vuarbit_06_Diabetic_Retinopathy.ini', title: 'Diabetic Retinopathy' },
  { id: 7,  file: 'Vuarbit_07_Retinitis_Pigmentosa.ini', title: 'Retinitis Pigmentosa' },
  { id: 8,  file: 'Vuarbit_08_Ocular_Albinism.ini',      title: 'Ocular Albinism (Tinted Rx Sunglasses)' },
  { id: 9,  file: 'Vuarbit_09_Deuteranopia.ini',         title: 'Deuteranopia (Red-Green CVD)' },
  { id: 10, file: 'Vuarbit_10_Achromatopsia.ini',        title: 'Achromatopsia (Rod Monochromacy)' },
  { id: 11, file: 'Vuarbit_11_Myopia.ini',               title: 'Myopia (-4.0 D, Uncorrected)' },
  { id: 12, file: 'Vuarbit_12_Astigmatism.ini',          title: 'Astigmatism (2.75 D x 135 deg, Uncorrected)' },
  { id: 13, file: 'Vuarbit_13_Presbyopia.ini',           title: 'Presbyopia (+3.0 D Near Loss, Uncorrected)' },
  { id: 14, file: 'Vuarbit_14_Low_Vision_20_200.ini',    title: 'Low Vision (20/200)' },
];

export function stripFxComments(src) {
  return src.replace(/"(?:\\.|[^"\\])*"|\/\*[\s\S]*?\*\/|\/\/.*$/gm, (m) => (m.startsWith('"') ? m : ''));
}

export function extractBraceBlock(src, openIdx) {
  let depth = 1;
  let i = openIdx + 1;
  while (i < src.length && depth > 0) {
    if (src[i] === '{') depth += 1;
    else if (src[i] === '}') depth -= 1;
    i += 1;
  }
  return src.slice(openIdx + 1, i - 1);
}

function formatVal(v) {
  if (Number.isInteger(v)) return String(v);
  return v.toFixed(6);
}

export function buildPresetsFromFx(fxRaw = fs.readFileSync(FX_PATH, 'utf8')) {
  const fx = stripFxComments(fxRaw);
  const base = {};
  const uniformRe = /uniform\s+(?:bool|int|float[234]?)\s+(\w+)\s*<([\s\S]*?)>\s*(?:=\s*([^;]+))?;/g;
  for (const m of fx.matchAll(uniformRe)) {
    const [, name, meta, defRaw] = m;
    if (/source\s*=\s*"[^"]+"/.test(meta)) continue;
    const raw = (defRaw || '0').trim();
    base[name] = raw === 'true' ? 1 : raw === 'false' ? 0 : Number(raw);
  }
  base.Preset = 0;

  const rpMatch = /ClinicalParams\s+resolveParams\s*\(\s*\)\s*\{/.exec(fx);
  if (!rpMatch) throw new Error('resolveParams() not found in Vuarbit.fx');
  const rpBody = extractBraceBlock(fx, rpMatch.index + rpMatch[0].length - 1);
  const initSection = rpBody.split(/if\s*\(\s*Preset\s*==\s*0\s*\)/)[0] || '';
  const cpDefaults = {};
  for (const [, k, v] of initSection.matchAll(/cp\.(\w+)\s*=\s*([-0-9.]+)\s*;/g)) {
    cpDefaults[k] = Number(v);
  }
  const presetBlocks = new Map();
  for (const pm of rpBody.matchAll(/else\s+if\s*\(\s*Preset\s*==\s*(\d+)\s*\)\s*\{/g)) {
    presetBlocks.set(Number(pm[1]), extractBraceBlock(rpBody, pm.index + pm[0].length - 1));
  }
  if (presetBlocks.size !== PRESET_META.length) {
    throw new Error(`Expected ${PRESET_META.length} Preset blocks in Vuarbit.fx, found ${presetBlocks.size}`);
  }

  return PRESET_META.map((meta) => {
    const body = presetBlocks.get(meta.id);
    if (body === undefined) throw new Error(`Missing Preset == ${meta.id} in Vuarbit.fx`);
    const cpVals = { ...cpDefaults };
    for (const [, k, v] of body.matchAll(/cp\.(\w+)\s*=\s*([-0-9.]+)\s*;/g)) {
      cpVals[k] = Number(v);
    }
    const merged = { ...base };
    for (const [fxKey, iniKey] of CLINICAL_FIELDS) {
      if (!Object.hasOwn(cpVals, fxKey)) {
        throw new Error(`Preset ${meta.id} (${meta.file}): resolveParams() missing initializer for cp.${fxKey}`);
      }
      merged[iniKey] = cpVals[fxKey];
    }
    merged.GlassesMode = /defaultGlasses\s*=\s*true\s*;/.test(body) ? 0 : 2;
    const content = [
      `; Vuarbit for ReShade — ${meta.title}`,
      `; https://vuarbit.bulligan.com`,
      `PreprocessorDefinitions=`,
      `Techniques=Vuarbit@Vuarbit.fx`,
      `TechniqueSorting=Vuarbit@Vuarbit.fx`,
      ``,
      `[Vuarbit.fx]`,
      ...Object.entries(merged).map(([k, v]) => `${k}=${formatVal(v)}`),
      ``,
    ].join('\n');
    return { ...meta, content };
  });
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const checkOnly = process.argv.includes('--check');
  const generated = buildPresetsFromFx();
  if (checkOnly) {
    let mismatches = 0;
    const expectedFiles = new Set(generated.map((p) => p.file));
    const existingFiles = fs.existsSync(PRESETS_DIR)
      ? fs.readdirSync(PRESETS_DIR).filter((f) => f.endsWith('.ini')).sort()
      : [];
    for (const f of existingFiles) {
      if (!expectedFiles.has(f)) {
        console.error(`FAIL: unexpected preset file ${f}`);
        mismatches += 1;
      }
    }
    for (const preset of generated) {
      const fullPath = path.join(PRESETS_DIR, preset.file);
      if (!fs.existsSync(fullPath)) {
        console.error(`FAIL: missing preset file ${preset.file}`);
        mismatches += 1;
        continue;
      }
      const actual = fs.readFileSync(fullPath, 'utf8');
      if (actual !== preset.content) {
        console.error(`FAIL: ${preset.file} out of sync with Vuarbit.fx (run node scripts/gen_presets.mjs)`);
        mismatches += 1;
      }
    }
    if (mismatches > 0) process.exit(1);
    console.log(`Presets sync OK (${generated.length} files match Vuarbit.fx).`);
  } else {
    fs.mkdirSync(PRESETS_DIR, { recursive: true });
    const expectedFiles = new Set(generated.map((p) => p.file));
    for (const f of fs.readdirSync(PRESETS_DIR).filter((n) => n.endsWith('.ini'))) {
      if (!expectedFiles.has(f)) fs.unlinkSync(path.join(PRESETS_DIR, f));
    }
    for (const preset of generated) {
      fs.writeFileSync(path.join(PRESETS_DIR, preset.file), preset.content, 'utf8');
    }
    console.log(`Generated ${generated.length} ReShade presets in ${PRESETS_DIR}`);
  }
}
