# Changelog

## 1.0.0 (2026-12-26)

- 首个正式版本发布（包名 `@zzq_kit/connect`）。
- 支持多候选端点配置与 4 种可插拔切换策略：`DefaultThenUpgrade`、`PriorityFirst`、`ParallelRace`（Happy Eyeballs 并发竞速）与 `Sticky`。
- 支持 `SystemNetworkMonitor` 系统网络监听：默认网 + `BEARER_VPN` 复合指纹（含 `NET_CAPABILITY_VALIDATED`、RFC 4291 `fe80::/10` 过滤、IPv6 小写去重）、双网交接 400ms 回查、迟到回调防复活与监听失败隔离。
- 支持 `HttpEndpointProber` 通用 HTTP 探测：候选级 `probePath`、`headers`、`maxRedirects`、`caPath` 覆盖、墙钟超时与取消令牌。
- 支持 `EndpointUrlRebaser` URL 基址重写：最长前缀优先、默认端口与 `%xx` 大写归一化、query/fragment 保留、防双前缀与跨源保护。
- 提供完整状态机（`ConnectState`）、类型化错误（`ConnectError` / `ConnectErrorCategory` / `ConnectErrorCode`）、被动故障转移冷却、单次短暂网络抖动重试与生命周期钩子。
- 内置 `consumer-rules.txt` 与 `obfuscation-rules.txt`，消费方开启 Release 混淆时自动保留全部公开 API。
