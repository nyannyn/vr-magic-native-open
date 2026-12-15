// 開始畫面 → 玩（原生 VR 畫面，modules/vr-stage）→ 結束後的紀錄畫面。
// 每局會錄一段平面（單眼）影片，手的關節畫在上面，結束時存到照片；
// 另外做「關鍵畫面總表」和文字 log，可以用分享傳給 Claude。
import { useEffect, useState } from 'react';
import { Pressable, StyleSheet, Text, View } from 'react-native';
import { StatusBar } from 'expo-status-bar';
import { VrStage, VrStageModule, type LastPlay } from './modules/vr-stage';

type Screen = 'menu' | 'play' | 'after';

export default function App() {
  const [screen, setScreen] = useState<Screen>('menu');
  const [status, setStatus] = useState('');
  const [url, setUrl] = useState<string | undefined>();
  const [last, setLast] = useState<LastPlay>({});
  const [note, setNote] = useState('');

  useEffect(() => {
    try {
      setUrl(VrStageModule.liveInfo().url);
    } catch {
      setUrl(undefined);
    }
  }, [screen]);

  // 結束後等手機把影片存好
  useEffect(() => {
    if (screen !== 'after') return;
    const read = () => {
      try {
        setLast(VrStageModule.lastPlay());
      } catch {
        setLast({});
      }
    };
    read();
    const id = setInterval(read, 500);
    return () => clearInterval(id);
  }, [screen]);

  const share = async () => {
    try {
      const ok = await VrStageModule.shareLastPlay();
      setNote(ok ? '分享好了' : '');
    } catch {
      setNote('打不開分享');
    }
  };

  if (screen === 'play') {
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
        <Pressable style={styles.end} onPress={() => { setStatus(''); setNote(''); setScreen('after'); }}>
          <Text style={styles.endText}>結束</Text>
        </Pressable>
      </View>
    );
  }

  if (screen === 'after') {
    const done = last.state === 'done';
    return (
      <View style={[styles.root, styles.menu]}>
        <StatusBar hidden />
        <Text style={styles.title}>這局的紀錄</Text>
        {done ? (
          <>
            <Text style={styles.line}>玩了 {last.seconds ?? 0} 秒，錄了 {last.frames ?? 0} 張畫面，關鍵畫面 {last.moments ?? 0} 個。</Text>
            <Text style={styles.line}>影片和關鍵畫面總表：{last.photos ?? ''}</Text>
            {last.video && last.video !== '有' ? <Text style={styles.warn}>影片：{last.video}</Text> : null}
            <Pressable style={styles.start} onPress={share}>
              <Text style={styles.startText}>分享關鍵畫面和 log</Text>
            </Pressable>
            <Text style={styles.hint}>傳給 Claude：存到檔案或 AirDrop，再在聊天裡附上這幾個檔。完整影片在照片裡。</Text>
          </>
        ) : (
          <Text style={styles.line}>正在存影片…</Text>
        )}
        {note ? <Text style={styles.note}>{note}</Text> : null}
        <Pressable style={styles.again} onPress={() => setScreen('play')}>
          <Text style={styles.smallText}>再玩一局</Text>
        </Pressable>
      </View>
    );
  }

  return (
    <View style={[styles.root, styles.menu]}>
      <StatusBar hidden />
      <Text style={styles.title}>VR 魔法對戰</Text>
      <Text style={styles.line}>
        觀戰畫面（同一個 Wi-Fi 的電腦打開）：{url ? <Text style={styles.url}>{url}</Text> : '沒有連 Wi-Fi'}
      </Text>
      <Text style={styles.line}>每局都會錄平面影片，按「結束」後存到照片。</Text>
      <Pressable style={styles.start} onPress={() => setScreen('play')}>
        <Text style={styles.startText}>開始</Text>
      </Pressable>
      <Text style={styles.hint}>開始後：點螢幕放練習靶，長按切換雙眼／單眼，左上角「結束」存這一局。</Text>
    </View>
  );
}

const styles = StyleSheet.create({
  root: { flex: 1, backgroundColor: '#000' },
  menu: { padding: 28, justifyContent: 'center', backgroundColor: '#0b0d12' },
  title: { color: '#fff', fontSize: 28, fontWeight: '700', marginBottom: 14 },
  line: { color: '#cfd8e8', fontSize: 16, marginBottom: 8 },
  warn: { color: '#ff9b8a', fontSize: 15, marginBottom: 8 },
  url: { color: '#ffd36b', fontWeight: '700' },
  note: { color: '#9fe3a6', marginTop: 8 },
  start: { marginTop: 18, backgroundColor: '#ff3b5c', borderRadius: 12, paddingVertical: 14, alignItems: 'center' },
  startText: { color: '#fff', fontSize: 20, fontWeight: '700' },
  again: { marginTop: 14, paddingVertical: 12, backgroundColor: '#232a38', borderRadius: 10, alignItems: 'center' },
  smallText: { color: '#fff', fontSize: 16 },
  hint: { color: '#6f7f99', marginTop: 12, fontSize: 13 },
  status: { position: 'absolute', top: 20, left: 80, right: 80, color: '#ffd36b', fontSize: 16, textAlign: 'center' },
  end: { position: 'absolute', top: 10, left: 10, paddingVertical: 6, paddingHorizontal: 12, borderRadius: 8, backgroundColor: 'rgba(0,0,0,0.45)' },
  endText: { color: 'rgba(255,255,255,0.8)', fontSize: 15 },
});
