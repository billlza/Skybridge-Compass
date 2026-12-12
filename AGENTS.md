# 新功能的回归检查

产品、开发脚本和测试对真实设备的系统名称只读。需要给测试实例命名时，使用本轮创建的模拟器或独立的服务实例名。只有设备所有者明确指定设备和新名称时，才单独执行系统改名。真机测试在启动前及清理后核对 Mac 的电脑名和同一台 iPad 或 iPhone 的系统名称。名称发生变化、目标换机或无法回读时，本轮验收失败。保留原始名称中的括号、数字和空格。

遇到名称带编号，先绑定同一硬件，再逐项回读系统名称、Bonjour 服务实例、蓝牙缓存条目及第三方账号别名。发布 Bonjour 服务时显式提供非空实例名，配对和文件传输使用已认证的设备身份。禁止把显示名称或服务重名结果写回系统、自动删编号，或清空缓存与配对来制造一致。Apple 回归和 P2P、WebRTC、文件传输冒烟入口在准备设备前运行 `Scripts/check_apple_name_writes.py`，临时脚本使用同一工具的 `--file` 选项。2026-12-03 的实测、历史日志缺口和复核办法见 [设备名称事故记录](Docs/ops/apple-device-name-integrity.md)。

开始修改产品代码前，在准备开发的工作副本运行下面的命令。为每项工作选择新的输出目录。命令记录实际源码、工具链、Mac 和 iOS 两套测试结果、协议一致性和实机验收规则的自测。基线失败时先定位和修复，保留失败记录，修复后重新建立基线。

```sh
python3 Scripts/check_feature_regression.py before --out .build/feature-42/before
```

完成功能后使用相同工具链、模拟器机型及系统版本再跑一次。每轮使用单独创建的干净模拟器，结束后仅删除该轮创建的设备。基线里通过的每个用例都必须继续通过，原有用例必须可追踪。若确实需要更名或拆分用例，在功能开发之前单独评审迁移并重新建立基线。CI 在每个 PR 上分别检验目标分支和拟合并的源码。改动 CLI、信令服务或其他平台时，还要在相应工程运行其原生测试和正常入口的端到端用例。

```sh
python3 Scripts/check_feature_regression.py after --baseline .build/feature-42/before --out .build/feature-42/after
```

从 `0.1.0 beta 1` 开始重新计算支持版本。首个 beta 的支持范围只有这一版各平台的签名成品。旧 1.x、15:11 iPad 内测包和两个平台的回移维护包均已退役，既有记录留作历史参考。以后有多个明确受支持的版本时，为每个支持的上一版分别验证两种升级顺序。

涉及配对、发现、身份存储、握手、文件传输以及每次版本交付时，用实际安装的签名成品双向验证 P2P 和 WebRTC。记录两端成品身份和第一次操作结果。WebRTC 由两端分别发码，首次双端核对六位数，拒绝后检查两端信任均未写入，双方记住后重启认回同一公钥且弹框次数为零。P2P 检查重启后第一次建连和 iPad 第一次回发。半程中断后核实非零偏移和剩余文件的原设备身份。逐文件对照发送源、接收端落盘回读、发送端验证回执的字节数及 SHA-256。实机记录缺失或失败时停止交付。

`real-device-release-gate` 的 `qualification_release` 选择 `0.1.0-beta.1`。Mac/iPad 和 Mac/Android 分别提交双端独立的当前成品证据，每对真机各六笔，包含 P2P 双向、Mac 发码后 WebRTC 双向、移动端发码后 WebRTC 双向。当前成品记录使用 `schemaVersion: 2`，苹果端记录当前镜像 `current`，Mac/Android 记录当前安装包 `candidate`。两份 Android 配对记录各带本端 `firstPairing`。苹果端继续提交 `physicalChecks.firstPairing` 和 `physicalChecks.largeReturn`。发布流程核实候选 Mac 签名、iOS 归档和实际安装 IPA、Android APK 和发布签名。已退役包的记录不能充当 beta 成品记录。Windows、Linux 和 iPhone 的实机链路以及签名 CLI 的正常入口也要分别留证，CI 单机结果只计入对应平台的原生测试。

在受保护的 `real-device-connectivity-matrix-public-redacted` 目录内，以 `mac-ipad-transfers-macos.json` 和 `mac-ipad-transfers-ipados.json` 保存两端独立产生的六笔传输记录。两端按各自观察顺序记录，冷启动后第一笔 P2P 由 iPad 发送。归档交接及发布时，`Scripts/check_current_apple_transfers.py` 将两份记录与已验签 Mac 和已验证归档的 IPA 摘要核对。首次配对和大文件回发的完整记录继续使用 `mac-ipad-interop-*.json`。

更改 Mac 窗口、导航或外观前，从签名成品留存完整侧栏截图。验收要看到品牌区、七个导航项、下方留白和底部用户区共享同一块玻璃，展开与收起时都检查上、下边缘。涉及协议线格式或安全状态的变更需保留既有断言与向量，逐项解释来源漂移并复核实际序列化字节。故障复现加入对应的测试入口。

当前同版本以及有支持前序的 Mac 先升级组合，还要由 Mac 发码，在同一条已核实身份的 WebRTC 会话里先发文件到 iPad，Mac 收到回执后由 iPad 首次回发。两个文件各至少 393,217 字节，覆盖曾在第 3 或第 5 个 64 KiB 块中断的情况。保留首次发送失败、已收字节数和双方回执状态。两端受保护证据的 `physicalChecks.firstPairing` 记录拒绝前后的信任摘要和双方同意后的记住状态，`physicalChecks.largeReturn` 本地记录两笔传输编号及同一个会话标识的 SHA-256。验收规则由 `Scripts/check_apple_upgrade_interop.py` 执行。
