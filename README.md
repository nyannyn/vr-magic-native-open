# VR 魔法對戰（原生版）

iPhone 放進紙盒 VR 眼鏡玩的魔法遊戲。網頁版在 nyannyn/vr-headset-lab，這是原生 App 版：

- **ARKit 空間追蹤**：手機知道自己在房間裡的位置，練習靶會穩穩站在桌面或地板上。
- **左右眼畫面**：左眼是相機畫面加 3D，右眼是同一個場景往右 6.4 公分看。
- **Apple Vision 手勢**：食指指著＝雷射光（從指尖沿著食指射出去）、握拳後張開或做丟的動作＝火球、張開手掌＝手前的小護盾。
- **操作**：看看四周的地板或桌面，畫面穩定後練習靶會自己出現（至少 1 公尺遠）；長按切換左右眼／單一畫面。

## 程式在哪裡

| 檔案 | 做什麼 |
|---|---|
| `modules/vr-stage/ios/VrStageView.swift` | ARKit、左右眼、把手的位置換成空間裡的位置 |
| `modules/vr-stage/ios/HandTracker.swift` | Apple Vision 偵測手，判斷指、拳、掌 |
| `modules/vr-stage/ios/Game.swift` | 遊戲：練習靶、法術、血量、魔力（數字都在最上面） |
| `modules/vr-stage/ios/Hud.swift` | 眼前的文字 |
| `App.tsx` | 只是把原生畫面鋪滿整個螢幕 |

## 怎麼編譯上 TestFlight

GitHub → Actions → TestFlight → Run workflow。先在 GitHub 的 Mac 檢查 Swift，再用 EAS 雲端 Mac 編譯、送上 TestFlight。

需要的 repo secrets：`EXPO_TOKEN`、`ASC_KEY_P8_BASE64`。
Bundle ID `com.nyannyn.vrmagic`，App Store Connect Apple ID `6847529472`。
