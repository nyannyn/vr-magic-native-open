// 原生 VR 畫面的 JS 介面。只在 EAS 編出來的 App 裡有（Expo Go 沒有這個原生模組）。
import { requireNativeModule, requireNativeView } from 'expo';
import type { ViewProps } from 'react-native';

export type VrStageStatus = { status: string; url?: string };

export type VrStageProps = ViewProps & {
  /** true：左右眼兩個畫面（放進 VR 眼鏡）；false：一個畫面（不戴眼鏡測試） */
  stereo?: boolean;
  /** 眼鏡設定畫面：顯示格線和紅十字，不錄這一局 */
  calibrate?: boolean;
  /** 節奏模式：kid（小朋友，慢、判定寬）或 adult（大人，快、判定嚴、連擊加倍）；不給就是自由練習 */
  mode?: 'kid' | 'adult' | '';
  onStatus?: (e: { nativeEvent: VrStageStatus }) => void;
};

export const VrStage = requireNativeView<VrStageProps>('VrStage');

/** 上一局怎麼存的：state 是 playing / saving / done */
export type LastPlay = {
  state?: 'playing' | 'saving' | 'done';
  session?: string;
  seconds?: number;
  frames?: number;
  moments?: number;
  sheets?: number;
  video?: string;
  photos?: string;
  folder?: string;
};

/** 眼鏡設定，存在手機上 */
export type LensSettings = {
  /** 兩個鏡片中心的距離（mm） */
  gapMm: number;
  /** 鏡片變形修正，0 是關 */
  distort: number;
  /** 色差修正，0 是關 */
  chroma: number;
  /** 畫面大小 */
  zoom: number;
  /** 用螢幕原生解析度（關掉是 2 倍，比較省電） */
  native: boolean;
  /** 用陀螺儀補轉頭的延遲 */
  predict: boolean;
};

type VrStageNative = {
  lensSettings(): LensSettings;
  /** 存起來，回傳實際存的值（超出範圍會被拉回來） */
  setLensSettings(s: LensSettings): LensSettings;
  resetLensSettings(): LensSettings;
  /** 觀戰網址（同一個 Wi-Fi） */
  liveInfo(): { url?: string };
  lastPlay(): LastPlay;
  /** 打開分享：關鍵畫面總表和文字 log */
  shareLastPlay(): Promise<boolean>;
};

export const VrStageModule = requireNativeModule<VrStageNative>('VrStage');
