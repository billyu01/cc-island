# cc-island · Claude Code Dynamic Island

为每个跑着 Claude Code 的终端窗口在屏幕顶部显示一个 Dynamic Island，一眼看出哪个在忙、哪个在等你。

```
🟢 绿色  空闲，等你输入
🔴 红色  Claude 正在输出
🟡 黄色  Claude 在等你做选择
```

## 功能特性

- **Dynamic Island 风格**：类似 iPhone 的灵动岛设计，紧凑美观
- **多窗口聚合**：单个 Island 显示所有 Claude 窗口状态，点击展开列表
- **智能选择检测**：准确识别是否可以用方向键选择
- **操作提示**：显示需要的操作类型
  - `Y/N` - 需要输入 Yes/No
  - `选择` - 可以用方向键选择，Enter 确认
  - `输入` - 需要输入文本
- **自由拖动**：可以拖动 Island 到任意位置，位置会被记住
- **点击其他区域自动折叠**：展开状态下点击屏幕其他区域会自动收起

## 安装

### 从源码构建

```bash
git clone https://github.com/billyu01/cc-island.git
cd cc-island/TrafficLight
swift build -c release
```

### 创建 App Bundle

```bash
mkdir -p TrafficLight.app/Contents/MacOS
cp .build/release/TrafficLight TrafficLight.app/Contents/MacOS/
cp Sources/TrafficLight/Resources/Info.plist TrafficLight.app/Contents/
codesign --force --deep --sign - TrafficLight.app
```

## 使用

### 首次启动 - 授权辅助功能

应用需要「辅助功能」权限才能读取终端文本：

1. 启动 `TrafficLight.app`
2. 系统弹出授权请求，点击"打开系统设置"
3. 在「隐私与安全性 → 辅助功能」中勾选 **TrafficLight**
4. 重启应用

### 操作说明

| 操作 | 行为 |
|---|---|
| 点击 Island | 展开/折叠窗口列表 |
| 拖动 Island | 移动到任意位置 |
| 点击窗口项 | 激活对应终端窗口 |
| 点击其他区域 | 自动折叠 |

### 状态说明

| 颜色 | 状态 | 含义 |
|---|---|---|
| 🟢 绿色 | 空闲 | 等待输入 |
| 🔴 红色 | 思考中 | 正在输出 |
| 🟡 黄色 | 等待选择 | 需要做出选择 |

## 状态检测

每 0.5 秒采样终端内容：

- **黄灯**：检测到选择菜单（`❯` 光标 + 编号选项）或 `[y/n]` 提示
- **红灯**：输出内容发生变化
- **绿灯**：无变化

## 支持的终端

- Terminal
- iTerm / iTerm2
- Ghostty
- Alacritty
- Kitty
- Warp
- Hyper
- WezTerm
- Tabby

## 系统要求

- macOS 13+
- Apple Silicon (arm64)

## 调试

日志文件：`/tmp/dynamic_island_debug.log`

```bash
tail -f /tmp/dynamic_island_debug.log
```

## License

MIT
