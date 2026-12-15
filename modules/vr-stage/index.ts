// 原生 VR 畫面的 JS 介面。只在 EAS 編出來的 App 裡有（Expo Go 沒有這個原生模組）。
import { requireNativeModule, requireNativeView } from 'expo';
import type { ViewProps } from 'react-native';

export type VrStageStatus = { status: string; url?: string; github?: boolean };

export type VrStageProps = ViewProps & {
  /** true：左右眼兩個畫面（放進 VR 眼鏡）；false：一個畫面（不戴眼鏡測試） */
  stereo?: boolean;
  onStatus?: (e: { nativeEvent: VrStageStatus }) => void;
};

export const VrStage = requireNativeView<VrStageProps>('VrStage');

type VrStageNative = {
  /** 觀戰網址（同一個 Wi-Fi）和 GitHub 即時上傳是否開著 */
  liveInfo(): { url?: string; github: boolean };
  /** 存 GitHub 金鑰到手機的鑰匙圈；空字串＝刪除 */
  setLiveToken(token: string): boolean;
};

export const VrStageModule = requireNativeModule<VrStageNative>('VrStage');
