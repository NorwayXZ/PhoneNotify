**取消「离开时暂停 / 静音声音」**
- 离开电脑时不再暂停视频、直播、音乐，也不再给 Mac 或单个 App 静音。修复了回来后浏览器（如 ego lite）里的视频没有声音、只能重启才恢复的问题
- 离开时仍可自动息屏、锁屏；回来时自动点亮屏幕
- 启动时不再请求「控制浏览器」和「录制系统声音」权限

**iPhone 连接更稳**
- 板子使用固定的随机蓝牙身份；配对钥匙对不上时（连续 4 次失败）自动换一个新身份，让 iPhone 重新配对
- 「Mac通知」iPhone App 会按名字重新寻找板子，板子换了身份也能自动连上
- 板子发射功率提高，并在扫描响应里带上服务 UUID，iPhone 在后台也能找到它
- 日志记录每次断开的原因
- `tools/resign-ios.sh`：免费签名的「Mac通知」App 快到 7 天时自动续签并重新安装
- `tools/keep-companion.sh`：iOS 把「Mac通知」App 关掉后，在手机解锁时自动在后台重新打开它

**其他**
- 未接来电不再重复显示

板子固件有更新，需要重新烧录（`./flash-firmware.sh`）。

**安装 / 更新**：`curl -fsSL https://raw.githubusercontent.com/NorwayXZ/PhoneNotify/main/install.sh | zsh`
