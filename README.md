# MicGain

在设置里调节 USB 麦克风（Samson Q2U）的输入增益与耳机音量。

- `micgaind`：root 守护进程，读 `com.jdev.micgain` 的 `gain` / `hp`，通过 UAC SET_CUR 写 Q2U 的 Feature Unit（MIC=FU6，HP=FU5）。麦克风每秒校验设备真实值并纠正（drift），耳机口只观测不强制回写（留给手机音量键）。
- `MicGainPrefs`：设置页（设置 → 麦克风增益）。
- `probe/`：KGProbe 探针（观测 com.tencent.QQKSong 的 AVAudioSession 配置）。
