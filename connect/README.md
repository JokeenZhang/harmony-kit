# `@zzq_kit/connect`

通用多候选端点连接与自动切换 HarmonyOS HAR 库，适用于 WebDAV、Docker / NAS 自托管服务、个人网盘等多地址（局域网 / Tailscale / WireGuard / 公网域名）客户端。

## 能力特性

- **多候选与 4 种切换策略**：
  - `ConnectStrategy.DefaultThenUpgrade`：双端点兼容模式，先连默认地址，成功后后台探测可选地址并平滑升级。
  - `ConnectStrategy.PriorityFirst`：按候选 `priority` 顺序探测，首个可用即单次提交。
  - `ConnectStrategy.ParallelRace`：Happy Eyeballs 并发竞速，高优候选在宽限窗（`parallelGraceMs`）内成功则胜出，单次提交消除抖动。
  - `ConnectStrategy.Sticky`：切网或回前台优先复探当前活跃端点，仍健康则原地保持，失效再按优先级切换。
- **系统网络与 VPN 感知**：`SystemNetworkMonitor` 基于 `@kit.NetworkKit`，通过默认网 + `BEARER_VPN` 复合指纹（含 `NET_CAPABILITY_VALIDATED`、RFC 4291 `fe80::/10` 过滤、IPv6 小写去重）识别 Wi-Fi / 蜂窝 / VPN 切换。
- **通用 HTTP 探测**：`HttpEndpointProber` 支持候选级 `probePath`、`headers`、`maxRedirects`、`caPath` 覆盖与墙钟超时取消。
- **URL 基址重写**：`EndpointUrlRebaser` 支持最长前缀优先、默认端口（`80`/`443`）与 `%xx` 大写归一化、query/fragment 保留、防双前缀与跨源保护。
- **故障转移与类型化错误/状态机**：`ConnectState`、`ConnectError`、`ConnectErrorCategory`、`ConnectErrorCode`、被动故障转移冷却、单次短暂网络抖动重试、`onWillSwitch` / `onEndpointChanged` / `onStateChanged` / `onProbeFailed` 钩子。

## 安装方式

### 1. OpenHarmony 官方中心仓（推荐）

```bash
ohpm install @zzq_kit/connect
```

或在模块 `oh-package.json5` 中添加：

```json5
"dependencies": {
  "@zzq_kit/connect": "^1.0.0"
}
```

### 2. 离线 `.har` 引用（本地调试或内网备选）

```bash
hvigorw --no-daemon assembleHar --mode module -p module=connect@default -p product=default -p buildMode=release
```

将 `connect/build/default/outputs/default/connect.har` 复制到消费方 `libs/`，在 `oh-package.json5` 添加：

```json5
"dependencies": {
  "@zzq_kit/connect": "file:./libs/connect.har"
}
```

## 最小接入示例（Docker / 自托管服务）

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
const wan = ConnectEndpointCandidate.create('https://photos.example.com/', {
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
  // 更新业务客户端的活跃 base URL
});
coordinator.startNetworkMonitoring();

const resolution = await coordinator.connect(ConnectTriggerReason.Startup);
```

## 权限、版本与混淆说明

- **自动合并权限**：`src/main/module.json5` 已声明 `ohos.permission.INTERNET` 与 `ohos.permission.GET_NETWORK_INFO`，打进宿主 HAP 时自动合并。
- **自动保留混淆规则**：`build-profile.json5` 已配置 `consumerFiles: ["./consumer-rules.txt"]`，消费方开启 Release 混淆时自动保留全部公开 API、枚举、字段与方法。
- **系统版本**：依赖 API 23+ `http.HttpRequestOptions.customMethod` / `maxRedirects` 与 API 12+ `BEARER_VPN`；推荐宿主 `compatibleSdkVersion >= 6.1.0(23)`（本仓统一 `6.1.1(24)`，可直接运行在鸿蒙 6.1+ / 鸿蒙 7+）。
- **严格模式**：请确保消费方 `build-profile.json5` 开启 `useNormalizedOHMUrl: true`。

## 开源协议

本模块采用 [Apache License 2.0](./LICENSE) 协议开源。
