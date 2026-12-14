# SRA 远程窗口实验版

这是给 Apple Silicon Mac（macOS 14 或更新版本）的独立实验包，可与普通预览并存。包里没有模拟帧：有窗口画面时，来自主机的实际应用。不要在含敏感信息的文档窗口上试用。

## 安装与授权

1. 解压，把 **SRA Remote Window Experiment.app** 拖到「应用程序」。这是临时签名、未公证的实验版。若 macOS 拦截，请核对附件出处，使用「系统设置 → 隐私与安全性 → 仍要打开」（若系统提供）。无需运行 `xattr -d` 移除隔离属性，也不要关闭 Gatekeeper；系统没有提供打开选项时请停止。
2. 两台 Mac 使用同一个实验包并连到同一局域网。主机选择「仅主机」，客户端选择「仅客户端」。本地网络授权由两端用户在系统提示中各自决定。
3. 主机用户须亲自在「隐私与安全性」中为 **SRA Remote Window Experiment** 开启「屏幕与系统音频录制」和「辅助功能」，并按系统要求重新打开主机应用。若 macOS 另行要求屏幕直接访问确认，也由主机用户决定。每个新版都是独立的 ad-hoc 签名构建，请重新检查权限，并在系统要求时重新授权；不会自动继承普通预览或其他实验版的权限。

## 试用 TextEdit

1. 主机选择「仅共享所选应用」，勾选「文本编辑（TextEdit）」。要测试新启动，保持「允许访问已打开的窗口」为关；可以先保存并关闭自己已经打开的 TextEdit 文档。
2. 客户端在「附近的 Mac」中选择主机并发起配对。两端核对同一个六位数配对码，由主机明确批准。
3. 在客户端的共享目录点击 TextEdit，尝试看实时窗口、点击和打字、从 Dock 或 ⌘Tab 切换到独立的远程 TextEdit，再在代理窗口按 ⌘S。使用测试内容；尝试在代理内看到并操作主机的保存表单。
4. 也可在一台 Mac 上用两个独立配置回环试用；在终端分别执行：

   ```sh
   open -n -a "/Applications/SRA Remote Window Experiment.app" --args --sra-profile TrialHost
   open -n -a "/Applications/SRA Remote Window Experiment.app" --args --sra-profile TrialClient
   ```

   分别在 TrialHost 和 TrialClient 中选择主机、客户端角色。两台 Mac 的方式更适合确认键鼠输入只作用于主机上的目标应用。

## 已知验证范围

独立 Dock/⌘Tab 条目、窗口生命周期和键鼠事件传输已用模拟帧验证。云端 Mac 上的实际 TextEdit 启动、ScreenCaptureKit 画面、CGEvent 输入注入、实际远程应用的 Dock/⌘Tab、⌘S 保存表单、多窗口及远程窗口的深色模式均未完成真实验收。权限未满足时，实验版不会生成模拟窗口。
