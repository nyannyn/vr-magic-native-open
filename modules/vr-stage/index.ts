// 原生 VR 畫面的 JS 介面。只在 EAS 編出來的 App 裡有（Expo Go 沒有這個原生模組）。
import { requireNativeView } from 'expo';
import type { ViewProps } from 'react-native';

export type VrStageProps = ViewProps & {
  /** true：左右眼兩個畫面（放進 VR 眼鏡）；false：一個畫面（不戴眼鏡測試） */
  stereo?: boolean;
  onStatus?: (e: { nativeEvent: { status: string } }) => void;
};

export const VrStage = requireNativeView<VrStageProps>('VrStage');
