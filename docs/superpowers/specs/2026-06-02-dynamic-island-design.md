# Dynamic Island 设计文档

## 概述

将现有的红绿灯指示器改造为 macOS 灵动岛（Dynamic Island）风格，根据 Claude Code 状态动态变化尺寸，展开时显示状态文字和会话信息。

## 设计方案

### 视觉形态

| 状态 | 尺寸 | 显示内容 |
|------|------|----------|
| 空闲（绿） | 紧凑 | 只显示小圆点（约 20x20 px） |
| 忙碌（红） | 展开 | 状态文字 + 会话信息（约 120x40 px） |
| 等待（黄） | 展开 | 状态文字 + 会话信息（约 120x40 px） |

### 展开内容

展开时显示两行信息：
- **第一行**：状态文字（"思考中" / "等待选择"）
- **第二行**：会话信息（"第 N 轮 · XXk tokens"）

### 颜色方案

- 空闲：`#34c759`（系统绿）
- 忙碌：`#ff3b30`（系统红）+ 发光效果
- 等待：`#ffcc00`（系统黄）+ 发光效果

### 交互

- **单击**：聚焦对应的终端窗口
- **拖动**：移动灵动岛位置

## 技术实现

### 文件修改

1. **TrafficLightPanel.swift** → **DynamicIslandPanel.swift**
   - 重命名类
   - 修改窗口尺寸逻辑（紧凑/展开两种状态）
   - 实现尺寸动画过渡

2. **TrafficLightView.swift** → **DynamicIslandView.swift**
   - 重新设计 SwiftUI 视图
   - 实现紧凑态（单圆点）和展开态（胶囊+文字）
   - 添加动画效果

3. **ProcessMonitor.swift**
   - 新增会话信息解析逻辑
   - 从终端输出中提取 token 统计和对话轮次

4. **TrafficLightManager.swift** → **DynamicIslandManager.swift**
   - 更新状态推送逻辑
   - 传递会话信息到面板

### 数据结构

```swift
struct SessionInfo {
    var round: Int?           // 对话轮次
    var tokensUsed: Int?      // 已使用 token 数
}

struct IslandState {
    var status: IslandStatus  // idle / thinking / waiting
    var sessionInfo: SessionInfo?
}

enum IslandStatus {
    case idle      // 空闲 - 紧凑
    case thinking  // 忙碌 - 展开
    case waiting   // 等待选择 - 展开
}
```

### 会话信息解析

从终端输出中匹配 Claude Code 的 token 显示格式：
- 匹配模式：`"Tokens: XXXXX"` 或类似格式
- 轮次：从对话上下文推断或匹配 `"[1]"`, `"[2]"` 等标记

### 动画

- 尺寸变化：`NSFrameAnimation` 或 SwiftUI `withAnimation`
- 发光效果：`Shadow` + `Animation` 实现呼吸效果
- 过渡时长：200-300ms，easeInOut 曲线

## 实现步骤

1. 重命名文件和类（TrafficLight → DynamicIsland）
2. 实现 DynamicIslandView（紧凑/展开两种形态）
3. 实现尺寸动态变化和动画
4. 添加会话信息解析逻辑
5. 集成测试
