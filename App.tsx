// 開始畫面 → 玩（原生 VR 畫面，modules/vr-stage）→ 結束後的紀錄畫面。
// 每局會錄一段平面（單眼）影片，手的關節畫在上面，結束時存到照片；
// 另外做「關鍵畫面總表」和文字 log，可以用分享傳給 Claude。
import { useEffect, useState } from 'react';
import { Pressable, StyleSheet, Text, View } from 'react-native';
import { StatusBar } from 'expo-status-bar';
import { VrStage, VrStageModule, type LastPlay, type LensSettings } from './modules/vr-stage';

type Screen = 'menu' | 'play' | 'after' | 'lens';

const LENS_DEFAULT: LensSettings = { gapMm: 63, distort: 0.5, chroma: 0.5, zoom: 1, native: true, predict: true };

function readLens(): LensSettings {
  try {
    return VrStageModule.lensSettings();
  } catch {
    return LENS_DEFAULT;
  }
}

export default function App() {
  const [screen, setScreen] = useState<Screen>('menu');
  const [status, setStatus] = useState('');
  const [url, setUrl] = useState<string | undefined>();
  const [last, setLast] = useState<LastPlay>({});
  const [note, setNote] = useState('');
  const [lens, setLens] = useState<LensSettings>(LENS_DEFAULT);
  // 節奏模式：kid（小朋友）、adult（大人）；空字串是自由練習
  const [mode, setMode] = useState<'kid' | 'adult' | ''>('');

  useEffect(() => {
    if (screen === 'lens') setLens(readLens());
  }, [screen]);

  const saveLens = (next: LensSettings) => {
    setLens(next);
    try {
      setLens(VrStageModule.setLensSettings(next));
    } catch {
      // 舊版原生模組沒有這個功能
    }
  };
  const step = (k: 'gapMm' | 'distort' | 'chroma' | 'zoom', d: number) => {
    const v = Math.round((lens[k] + d) * 100) / 100;
    saveLens({ ...lens, [k]: v });
  };
  const resetLens = () => {
    try {
      setLens(VrStageModule.resetLensSettings());
    } catch {
      setLens(LENS_DEFAULT);
    }
  };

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
          mode={mode}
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

  if (screen === 'lens') {
    const row = (label: string, value: string, k: 'gapMm' | 'distort' | 'chroma' | 'zoom', d: number) => (
      <View style={styles.lensItem} key={k}>
        <Text style={styles.lensLabel}>{label}</Text>
        <Pressable style={styles.lensBtn} onPress={() => step(k, -d)}><Text style={styles.lensBtnText}>−</Text></Pressable>
        <Text style={styles.lensValue}>{value}</Text>
        <Pressable style={styles.lensBtn} onPress={() => step(k, d)}><Text style={styles.lensBtnText}>＋</Text></Pressable>
      </View>
    );
    const toggle = (label: string, on: boolean, flip: () => void) => (
      <Pressable style={[styles.lensToggle, on && styles.lensToggleOn]} onPress={flip} key={label}>
        <Text style={styles.lensBtnText}>{label}：{on ? '開' : '關'}</Text>
      </Pressable>
    );
    return (
      <View style={styles.root}>
        <StatusBar hidden />
        <VrStage style={styles.root} stereo calibrate onStatus={() => {}} />
        <View style={styles.lensPanel}>
          <View style={styles.lensRow}>
            {row('鏡片間距', `${lens.gapMm.toFixed(0)} mm`, 'gapMm', 1)}
            {row('變形修正', lens.distort.toFixed(1), 'distort', 0.1)}
            {row('色差修正', lens.chroma.toFixed(1), 'chroma', 0.1)}
            {row('畫面大小', lens.zoom.toFixed(2), 'zoom', 0.05)}
          </View>
          <View style={styles.lensRow}>
            {toggle('原生解析度', lens.native, () => saveLens({ ...lens, native: !lens.native }))}
            {toggle('轉頭補償', lens.predict, () => saveLens({ ...lens, predict: !lens.predict }))}
            <Pressable style={styles.lensToggle} onPress={resetLens}><Text style={styles.lensBtnText}>重設</Text></Pressable>
            <Pressable style={[styles.lensToggle, styles.lensDone]} onPress={() => setScreen('menu')}><Text style={styles.lensBtnText}>完成</Text></Pressable>
          </View>
          <Text style={styles.lensHint}>放進眼鏡看：兩個紅十字合成一個就是間距對了；格線變彎就調變形，邊緣有彩邊就調色差。拿出來改完再放回去看。</Text>
        </View>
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
      <Pressable style={styles.start} onPress={() => { setMode('kid'); setScreen('play'); }}>
        <Text style={styles.startText}>節奏模式・小朋友</Text>
        <Text style={styles.startSub}>慢歌、判定寬，約 5 分鐘</Text>
      </Pressable>
      <Pressable style={[styles.start, styles.startAdult]} onPress={() => { setMode('adult'); setScreen('play'); }}>
        <Text style={styles.startText}>節奏模式・大人</Text>
        <Text style={styles.startSub}>快歌、判定嚴，連擊分數加倍</Text>
      </Pressable>
      <Pressable style={styles.again} onPress={() => { setMode(''); setScreen('play'); }}>
        <Text style={styles.smallText}>自由練習</Text>
      </Pressable>
      <Pressable style={styles.again} onPress={() => setScreen('lens')}>
        <Text style={styles.smallText}>眼鏡設定（間距、變形、色差）</Text>
      </Pressable>
      <Text style={styles.hint}>節奏模式：雞排怪出現後音樂就開始。聽提示音、看雞排怪的動作，在拍子上出招：舉手丟炸彈＝張開手擋，變紅＝握拳再張開丟火球，變藍＝比手指雷射。</Text>
      <Text style={styles.hint}>長按切換雙眼／單眼，左上角「結束」存這一局。</Text>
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
  startSub: { color: 'rgba(255,255,255,0.8)', fontSize: 13, marginTop: 2 },
  startAdult: { backgroundColor: '#6a3bff' },
  again: { marginTop: 14, paddingVertical: 12, backgroundColor: '#232a38', borderRadius: 10, alignItems: 'center' },
  smallText: { color: '#fff', fontSize: 16 },
  hint: { color: '#6f7f99', marginTop: 12, fontSize: 13 },
  status: { position: 'absolute', top: 20, left: 80, right: 80, color: '#ffd36b', fontSize: 16, textAlign: 'center' },
  end: { position: 'absolute', top: 10, left: 10, paddingVertical: 6, paddingHorizontal: 12, borderRadius: 8, backgroundColor: 'rgba(0,0,0,0.45)' },
  endText: { color: 'rgba(255,255,255,0.8)', fontSize: 15 },
  lensPanel: { position: 'absolute', left: 8, right: 8, bottom: 6, padding: 6, borderRadius: 10, backgroundColor: 'rgba(0,0,0,0.6)' },
  lensRow: { flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', marginBottom: 4 },
  lensItem: { flexDirection: 'row', alignItems: 'center' },
  lensLabel: { color: '#cfd8e8', fontSize: 13, marginRight: 4 },
  lensValue: { color: '#ffd36b', fontSize: 14, fontWeight: '700', minWidth: 52, textAlign: 'center' },
  lensBtn: { width: 34, height: 30, borderRadius: 6, backgroundColor: '#232a38', alignItems: 'center', justifyContent: 'center' },
  lensBtnText: { color: '#fff', fontSize: 15 },
  lensToggle: { paddingVertical: 6, paddingHorizontal: 12, borderRadius: 6, backgroundColor: '#232a38' },
  lensToggleOn: { backgroundColor: '#2f6b46' },
  lensDone: { backgroundColor: '#ff3b5c' },
  lensHint: { color: '#9fb0c8', fontSize: 12 },
});
