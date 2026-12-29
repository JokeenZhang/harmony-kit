# HarmonyKit

面向 HarmonyOS（Stage 模型 / ArkTS）的通用 HAR 基础组件库集合，所有组件统一发布在 OpenHarmony OHPM 中心仓 `@zzq_kit` 命名空间下，适用于 WebDAV、Docker / NAS 自托管客户端等跨项目复用场景。

## 模块列表

| 包名 | 目录 | 版本 | 说明 |
| --- | --- | --- | --- |
| `@zzq_kit/connect` | [`connect/`](./connect) | `1.0.0` | 通用多候选端点连接与自动切换库（支持 4 种探测切换策略、系统网络与 VPN 切换监听、URL 基址重写与故障转移） |

> 详细 API、权限与接入说明见各模块文档：[`connect/README.md`](./connect/README.md)。

## 快速安装

在 HarmonyOS 宿主工程中通过 OHPM 安装：

```bash
ohpm install @zzq_kit/connect
```

或在模块的 `oh-package.json5` 中添加依赖：

```json5
{
  "dependencies": {
    "@zzq_kit/connect": "^1.0.0"
  }
}
```

## 快速上手（`@zzq_kit/connect`）

适用于需要同时配置局域网 IP、VPN 地址（Tailscale / WireGuard）与公网域名并自动择优切换的客户端：

```ts
import {
  ConnectEndpointCandidate,
  ConnectEndpointConfig,
  ConnectStrategy,
  ConnectTriggerReason,
  EndpointConnectionCoordinator,
  HttpEndpointProber,
  SystemNetworkMonitor
} from '@zzq_kit/connect';

const lan = ConnectEndpointCandidate.create('http://192.168.1.10:2283/', {
  id: 'lan',
  priority: 0,
  probeTimeoutMs: 500,
  probePath: '/api/server/ping'
});

const wan = ConnectEndpointCandidate.create('https://service.example.com/', {
  id: 'wan',
  priority: 1,
  probeTimeoutMs: 2500,
  probePath: '/api/server/ping'
});

const coordinator = new EndpointConnectionCoordinator(
  new HttpEndpointProber({ method: 'GET' }),
  new SystemNetworkMonitor()
);

coordinator.configure(
  ConnectEndpointConfig.fromCandidates([lan, wan], ConnectStrategy.ParallelRace)
);

coordinator.attachOnEndpointChanged((resolution) => {
  // 在此处同步更新业务客户端的当前活跃 base URL
});

coordinator.startNetworkMonitoring();
const resolution = await coordinator.connect(ConnectTriggerReason.Startup);
```

### 支持的切换策略

- `ConnectStrategy.DefaultThenUpgrade`：先连默认端点，成功后后台探测可选端点并平滑升级。
- `ConnectStrategy.PriorityFirst`：按候选 `priority` 顺序探测，首个可用即提交。
- `ConnectStrategy.ParallelRace`：并发竞速探测，高优先级候选在宽限窗（`parallelGraceMs`）内成功即胜出，单次提交避免抖动。
- `ConnectStrategy.Sticky`：切网或回到前台时优先复探当前活跃端点，仍可用则保持不动，不可用再按优先级切换。

## 环境要求

- **HarmonyOS SDK**：`6.1.1(24)`（`compatibleSdkVersion` / `targetSdkVersion`）
- **Hvigor**：`6.1.1`
- **构建严格模式**：消费方宿主工程 `build-profile.json5` 需开启 `useNormalizedOHMUrl: true`
- **权限说明**：`@zzq_kit/connect` 已声明 `ohos.permission.INTERNET` 与 `ohos.permission.GET_NETWORK_INFO`，构建宿主 HAP 时自动合并
- **混淆说明**：已配置 `consumer-rules.txt`，宿主开启 Release 混淆时自动保留公开 API

## 本地构建与测试

```bash
# 安装依赖
ohpm install

# 运行 connect 模块本地单元测试（Hypium）
hvigorw --no-daemon test -p module=connect@default -p buildMode=test

# 构建 Release HAR 产物
hvigorw --no-daemon assembleHar --mode module -p module=connect@default -p product=default -p buildMode=release
```

构建产物默认位于 `connect/build/default/outputs/default/connect.har`。

## 目录结构

```text
harmony-kit/
├── connect/               # @zzq_kit/connect HAR 模块
│   ├── src/main/          # 源码、module.json5 与资源
│   ├── src/test/          # Hypium 单元测试
│   ├── README.md          # 模块使用文档
│   ├── CHANGELOG.md       # 变更日志
│   ├── LICENSE            # Apache-2.0 协议
│   └── oh-package.json5   # 模块元信息
├── build-profile.json5    # 工程构建与模块登记配置
├── code-linter.json5      # 代码静态检查配置
├── LICENSE                # Apache-2.0 开源协议
├── NOTICE                 # 版权与归属声明
└── oh-package.json5       # 根工程依赖配置
```

## 开源协议

本项目采用 [Apache License 2.0](./LICENSE) 协议开源，版权与归属声明见 [`NOTICE`](./NOTICE)。

## 反馈与建议

如在使用过程中遇到问题或有新模块建议，欢迎提交 [Issues](https://github.com/JokeenZhang/harmony-kit/issues)。
