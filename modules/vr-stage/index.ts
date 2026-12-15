// 原生 VR 畫面的 JS 介面。只在 EAS 編出來的 App 裡有（Expo Go 沒有這個原生模組）。
import { requireNativeModule, requireNativeView } from 'expo';
import type { ViewProps } from 'react-native';

export type VrStageStatus = { status: string; url?: string };

export type VrStageProps = ViewProps & {
  /** true：左右眼兩個畫面（放進 VR 眼鏡）；false：一個畫面（不戴眼鏡測試） */
  stereo?: boolean;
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

type VrStageNative = {
  /** 觀戰網址（同一個 Wi-Fi） */
  liveInfo(): { url?: string };
  lastPlay(): LastPlay;
  /** 打開分享：關鍵畫面總表和文字 log */
  shareLastPlay(): Promise<boolean>;
};

export const VrStageModule = requireNativeModule<VrStageNative>('VrStage');
