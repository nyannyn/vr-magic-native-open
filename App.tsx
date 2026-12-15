// 整個畫面都交給原生的 VR 畫面（modules/vr-stage）：ARKit 追蹤、左右眼、手勢辨識、遊戲都在 Swift 裡。
import { useState } from 'react';
import { StyleSheet, Text, View } from 'react-native';
import { StatusBar } from 'expo-status-bar';
import { VrStage } from './modules/vr-stage';

export default function App() {
  const [status, setStatus] = useState('');
  return (
    <View style={styles.root}>
      <StatusBar hidden />
      <VrStage style={styles.root} stereo onStatus={(e) => setStatus(e.nativeEvent.status)} />
      {status && status !== 'ready' ? <Text style={styles.status}>{status}</Text> : null}
    </View>
  );
}

const styles = StyleSheet.create({
  root: { flex: 1, backgroundColor: '#000' },
  status: { position: 'absolute', top: 20, left: 20, right: 20, color: '#ffd36b', fontSize: 16, textAlign: 'center' },
});
