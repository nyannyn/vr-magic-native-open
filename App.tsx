// 開始畫面：觀戰網址、GitHub 即時上傳設定，按「開始」後整個畫面交給原生的 VR 畫面（modules/vr-stage）。
import { useEffect, useState } from 'react';
import { Pressable, StyleSheet, Text, TextInput, View } from 'react-native';
import { StatusBar } from 'expo-status-bar';
import { VrStage, VrStageModule } from './modules/vr-stage';

export default function App() {
  const [playing, setPlaying] = useState(false);
  const [status, setStatus] = useState('');
  const [info, setInfo] = useState<{ url?: string; github: boolean }>({ github: false });
  const [token, setToken] = useState('');
  const [note, setNote] = useState('');

  const refresh = () => {
    try {
      setInfo(VrStageModule.liveInfo());
    } catch {
      setInfo({ github: false });
    }
  };
  useEffect(refresh, []);

  const save = (t: string) => {
    const ok = VrStageModule.setLiveToken(t);
    setToken('');
    setNote(ok ? (t ? '金鑰已存在這支手機' : '金鑰已刪除') : '存不進去，請再試一次');
    refresh();
  };

  if (playing) {
    return (
      <View style={styles.root}>
        <StatusBar hidden />
        <VrStage
          style={styles.root}
          stereo
          onStatus={(e) => {
            const s = e.nativeEvent.status;
            if (s !== 'ready' && s !== 'live') setStatus(s);
          }}
        />
        {status ? <Text style={styles.status}>{status}</Text> : null}
      </View>
    );
  }

  return (
    <View style={[styles.root, styles.menu]}>
      <StatusBar hidden />
      <Text style={styles.title}>VR 魔法對戰</Text>
      <Text style={styles.line}>
        觀戰畫面（同一個 Wi-Fi 的電腦打開）：{info.url ? <Text style={styles.url}>{info.url}</Text> : '沒有連 Wi-Fi'}
      </Text>
      <Text style={styles.line}>即時傳給 Claude：{info.github ? '開著' : '還沒設定金鑰'}</Text>
      <View style={styles.row}>
        <TextInput
          style={styles.input}
          value={token}
          onChangeText={setToken}
          placeholder="貼上 GitHub 金鑰（只能寫 vr-magic-live）"
          placeholderTextColor="#6f7f99"
          secureTextEntry
          autoCapitalize="none"
          autoCorrect={false}
        />
        <Pressable style={styles.small} onPress={() => token && save(token)}>
          <Text style={styles.smallText}>存</Text>
        </Pressable>
        {info.github ? (
          <Pressable style={styles.small} onPress={() => save('')}>
            <Text style={styles.smallText}>刪</Text>
          </Pressable>
        ) : null}
      </View>
      {note ? <Text style={styles.note}>{note}</Text> : null}
      <Pressable style={styles.start} onPress={() => setPlaying(true)}>
        <Text style={styles.startText}>開始</Text>
      </Pressable>
      <Text style={styles.hint}>開始後：點螢幕放練習靶，長按切換雙眼／單眼。重開 App 回到這裡。</Text>
    </View>
  );
}

const styles = StyleSheet.create({
  root: { flex: 1, backgroundColor: '#000' },
  menu: { padding: 28, justifyContent: 'center', backgroundColor: '#0b0d12' },
  title: { color: '#fff', fontSize: 28, fontWeight: '700', marginBottom: 14 },
  line: { color: '#cfd8e8', fontSize: 16, marginBottom: 8 },
  url: { color: '#ffd36b', fontWeight: '700' },
  row: { flexDirection: 'row', alignItems: 'center', marginTop: 6 },
  input: { flex: 1, color: '#fff', borderColor: '#2c3445', borderWidth: 1, borderRadius: 8, padding: 10, fontSize: 15 },
  small: { marginLeft: 8, paddingVertical: 10, paddingHorizontal: 14, backgroundColor: '#232a38', borderRadius: 8 },
  smallText: { color: '#fff', fontSize: 15 },
  note: { color: '#9fe3a6', marginTop: 6 },
  start: { marginTop: 22, backgroundColor: '#ff3b5c', borderRadius: 12, paddingVertical: 14, alignItems: 'center' },
  startText: { color: '#fff', fontSize: 20, fontWeight: '700' },
  hint: { color: '#6f7f99', marginTop: 12, fontSize: 13 },
  status: { position: 'absolute', top: 20, left: 20, right: 20, color: '#ffd36b', fontSize: 16, textAlign: 'center' },
});
