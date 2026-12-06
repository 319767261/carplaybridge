# CarPlayBridge（车机桥）

按 OpenXPlay 开源部分的数据流，做 iOS 端的「屏幕 → 车机浏览器」广播 App。

## 数据流（与 OpenXPlay-Stream 对齐）

```
iPhone 屏幕 (ReplayKit)
      │  CMSampleBuffer
      ▼
VideoToolbox H.264 硬编 (Annex-B)
      │  NAL
      ▼
24 字节二进制头 + 码流  ──WebSocket──▶  车机浏览器
      ▲                                   │
      │  触控/按键 (kind=16/17)  ◀────────┘
```

线格式逐字段对齐 `OpenXPlay-Stream/kotlin/web-receiver/protocol/binary.ts`：

| 偏移 | 长度 | 字段 | 说明 |
|---|---|---|---|
| 0 | 1 | kind | 1=Video 2=Audio 3=Mic 16=Touch 17=Key |
| 1 | 1 | stream | u8 |
| 2 | 1 | flags | bit0=关键帧, bit1=GAP |
| 3 | 1 | reserved | 恒为 0 |
| 4 | 4 | sequence | u32 LE |
| 8 | 8 | pts_us | i64 LE |
| 16 | 8 | sender_clock_us | i64 LE |
| 24 | … | payload | 视频为 Annex-B；触控为 `count + count×6B` |

触控 payload：`[count][id][pressed][x:u16LE][y:u16LE]`，坐标 0..65535 映射 0..1。

## 与 OpenXPlay 的差别（必须知道）

| | OpenXPlay | 本项目 |
|---|---|---|
| 视频来源 | iPhone 作为 **AirPlay 接收端**，接 CarPlay/iAP2 会话 | **ReplayKit** 采集本机屏幕 |
| MFi 认证 | 需要自备 MFi 配件身份（plist） | **不需要** |
| 能否显示第三方 App | 能（CarPlay 全域镜像） | 只镜像本 App 前台画面 |
| 反向触控 | 经 iAP2 注入 CarPlay 窗口 | 只回传事件给本 App，**无法注入系统** |
| 授权 | AGPL-3.0（中继侧） | 本项目独立实现，仅协议字段对齐 |

**结论**：没有 MFi 硬件身份，就无法实现真正的 CarPlay 会话镜像（AirPlay 握手需 MFi 协处理器签名，`car_play_media_engine.rs` 102KB 的实现也依赖它）。这个 App 解决的是同一个问题的**可验证子集**：编码链路、本地服务、WebCodecs 接收端、反向输入通道——这些在两种方案里是同一套。

## 使用

1. iPhone 与车机连同一 Wi-Fi
2. App 里点「开始广播」，得到 `http://192.168.x.x:6975/`
3. 车机浏览器打开该地址 → 点「开始」→ 画面出现
4. 车机浏览器需支持 **WebCodecs**（Chrome/Edge 94+ 内核），否则黑屏

## 构建

```bash
brew install xcodegen
./build-ipa.sh          # → build/CarPlayBridge-unsigned.ipa
```

GitHub Actions 已在 `.github/workflows/ios.yml` 配好（`macos-14`），push 即出包。

## 限制

- 前台采集：App 退到后台后 ReplayKit 会停。要后台持续采集，需另加 **Broadcast Upload Extension**（本仓库未含该 target）
- 无音频：当前只推视频，`kind=2` 音频通道留空
- 触控仅本 App 有效（见上表）
- 未做重连风暴保护之外的码率自适应
