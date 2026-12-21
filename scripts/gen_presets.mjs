#!/usr/bin/env node
/**
 * Generate ReShade .ini presets for all 15 Vuarbit clinical profiles.
 * Each preset sets Preset=0 (Custom) with explicit clinical parameters so users
 * can inspect and fine-tune every slider directly in the ReShade overlay.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PRESETS_DIR = path.resolve(__dirname, '..', 'Presets');

const BASE = {
  Preset: 0,
  CompareNormal: 0,
  GlassesMode: 0,
  IolGlassesSlot: 0,
  FocusEffort: 0.85,
  Squint: 0.0,
  VerticalFovDeg: 68.0,
  DepthMode: 0,
  DepthScaleMeters: 1.0,
  FallbackDistanceM: 4.0,
  AutoAccommodation: 1,
  ManualFocusDistM: 3.8,
  AutoAmbient: 1,
  ManualAmbient: 0.80,
  HdrHighlightBoost: 1.0,
  FastOptics: 0,
  Glaucoma: 0.0,
  WetAMD: 0.0,
  Cataract: 0.0,
  DiabeticRetinopathy: 0.0,
  RetinitisPigmentosa: 0.0,
  OcularAlbinism: 0.0,
  CvdType: 0,
  CvdSeverity: 0.0,
  Aphakia: 0,
  LensProfile: 0,
  FrameShape: 0,
  FrameColor: 0,
  LensPowerD: 0.0,
  NearAddD: 0.0,
  LensCylD: 0.0,
  LensAxisDeg: 90.0,
  MyopiaD: 0.0,
  PresbyopiaD: 0.0,
  AstigmatismD: 0.0,
  AstigmatismAxisDeg: 90.0,
  DominantEye: 0,
  VodAcuity: 1.0,
  VosAcuity: 1.0,
  DiplopiaH: 0.0,
  DiplopiaV: 0.0,
  MlnScale: 0.0,
  Phosphenes: 0.0,
  Floaters: 0.0,
  GlassesSlide: 0.0,
  Fatigue: 0.08,
  EyelidClose: 0.0,
};

const PRESETS = [
  {
    file: 'Vuarbit_01_Frut_Aphakia.ini',
    title: 'Frut (Childhood Aphakia)',
    overrides: {
      Aphakia: 1,
      LensProfile: 1,
      LensPowerD: 13.0,
      NearAddD: 4.0,
      LensCylD: 2.0,
      LensAxisDeg: 123.0,
      AstigmatismD: 2.0,
      AstigmatismAxisDeg: 123.0,
      VodAcuity: 0.70,
      VosAcuity: 0.15,
      DiplopiaH: -2.8,
      DiplopiaV: 0.3,
      MlnScale: 1.0,
      Phosphenes: 1.0,
      Floaters: 1.0,
      GlassesMode: 1,
    },
  },
  {
    file: 'Vuarbit_02_Grant_IOL.ini',
    title: 'Grant (Adult Pseudophakic IOL)',
    overrides: {
      LensProfile: 5,
      LensPowerD: -1.0,
      NearAddD: 3.5,
      LensCylD: 2.0,
      LensAxisDeg: 123.0,
      MyopiaD: 1.0,
      AstigmatismD: 2.0,
      AstigmatismAxisDeg: 123.0,
      VodAcuity: 0.70,
      VosAcuity: 0.15,
      DiplopiaH: -2.8,
      DiplopiaV: 0.3,
      MlnScale: 1.0,
      Phosphenes: 1.0,
      Floaters: 1.0,
      GlassesMode: 1,
      IolGlassesSlot: 0,
    },
  },
  {
    file: 'Vuarbit_03_Normal_Vision.ini',
    title: 'Normal Vision (20/20)',
    overrides: {
      GlassesMode: 2,
    },
  },
  {
    file: 'Vuarbit_04_Glaucoma.ini',
    title: 'Primary Open-Angle Glaucoma',
    overrides: {
      VodAcuity: 0.90,
      VosAcuity: 0.85,
      Glaucoma: 0.55,
      GlassesMode: 2,
    },
  },
  {
    file: 'Vuarbit_05_Wet_AMD.ini',
    title: 'Macular Degeneration (Wet AMD)',
    overrides: {
      Floaters: 0.20,
      WetAMD: 0.65,
      GlassesMode: 2,
    },
  },
  {
    file: 'Vuarbit_06_Cataracts.ini',
    title: 'Nuclear & Cortical Cataracts',
    overrides: {
      VodAcuity: 0.55,
      VosAcuity: 0.50,
      Floaters: 0.30,
      Cataract: 0.68,
      GlassesMode: 2,
    },
  },
  {
    file: 'Vuarbit_07_Diabetic_Retinopathy.ini',
    title: 'Diabetic Retinopathy',
    overrides: {
      VodAcuity: 0.55,
      VosAcuity: 0.50,
      Floaters: 0.55,
      DiabeticRetinopathy: 0.65,
      GlassesMode: 2,
    },
  },
  {
    file: 'Vuarbit_08_Retinitis_Pigmentosa.ini',
    title: 'Retinitis Pigmentosa',
    overrides: {
      VodAcuity: 0.80,
      VosAcuity: 0.80,
      RetinitisPigmentosa: 0.65,
      GlassesMode: 2,
    },
  },
  {
    file: 'Vuarbit_09_Ocular_Albinism.ini',
    title: 'Ocular Albinism (Tinted Rx Sunglasses)',
    overrides: {
      LensProfile: 6,
      LensCylD: 2.0,
      LensAxisDeg: 90.0,
      AstigmatismD: 2.0,
      AstigmatismAxisDeg: 90.0,
      VodAcuity: 0.25,
      VosAcuity: 0.25,
      OcularAlbinism: 0.75,
      GlassesMode: 1,
    },
  },
  {
    file: 'Vuarbit_10_Deuteranopia.ini',
    title: 'Deuteranopia (Red-Green CVD)',
    overrides: {
      CvdType: 1,
      CvdSeverity: 1.0,
      GlassesMode: 2,
    },
  },
  {
    file: 'Vuarbit_11_Achromatopsia.ini',
    title: 'Achromatopsia (Rod Monochromacy)',
    overrides: {
      LensProfile: 6,
      VodAcuity: 0.15,
      VosAcuity: 0.15,
      CvdType: 4,
      CvdSeverity: 1.0,
      GlassesMode: 1,
    },
  },
  {
    file: 'Vuarbit_12_Myopia.ini',
    title: 'Myopia (-4.0 D, Uncorrected)',
    overrides: {
      LensProfile: 2,
      LensPowerD: -4.0,
      MyopiaD: 4.0,
      GlassesMode: 2,
    },
  },
  {
    file: 'Vuarbit_13_Astigmatism.ini',
    title: 'Astigmatism (2.75 D x 135 deg, Uncorrected)',
    overrides: {
      LensProfile: 2,
      LensCylD: 2.75,
      LensAxisDeg: 135.0,
      AstigmatismD: 2.75,
      AstigmatismAxisDeg: 135.0,
      GlassesMode: 2,
    },
  },
  {
    file: 'Vuarbit_14_Presbyopia.ini',
    title: 'Presbyopia (+3.0 D Near Loss, Uncorrected)',
    overrides: {
      LensProfile: 4,
      NearAddD: 2.5,
      PresbyopiaD: 3.0,
      GlassesMode: 2,
    },
  },
  {
    file: 'Vuarbit_15_Low_Vision_20_200.ini',
    title: 'Low Vision (20/200)',
    overrides: {
      VodAcuity: 0.10,
      VosAcuity: 0.10,
      GlassesMode: 2,
    },
  },
];

function formatVal(v) {
  if (Number.isInteger(v)) return String(v);
  return v.toFixed(6);
}

fs.mkdirSync(PRESETS_DIR, { recursive: true });

for (const preset of PRESETS) {
  const merged = { ...BASE, ...preset.overrides };
  const lines = [
    `; Vuarbit for ReShade — ${preset.title}`,
    `; https://vuarbit.bulligan.com`,
    `PreprocessorDefinitions=`,
    `Techniques=Vuarbit@Vuarbit.fx`,
    `TechniqueSorting=Vuarbit@Vuarbit.fx`,
    ``,
    `[Vuarbit.fx]`,
    ...Object.entries(merged).map(([k, v]) => `${k}=${formatVal(v)}`),
    ``,
  ];
  fs.writeFileSync(path.join(PRESETS_DIR, preset.file), lines.join('\n'), 'utf8');
}

console.log(`Generated ${PRESETS.length} ReShade presets in ${PRESETS_DIR}`);
