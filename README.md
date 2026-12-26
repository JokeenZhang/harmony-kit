# HarmonyKit

HarmonyOS 公共 HAR 库多模块工程（Monorepo），统一承载可跨项目复用的基础能力模块（WebDAV、Docker / NAS 客户端等）。

## 目录结构

- `connect/` — `@zzq_kit/connect`：通用多候选端点连接、可插拔切换策略（`DefaultThenUpgrade` / `PriorityFirst` / `ParallelRace` / `Sticky`）、系统网络监听（含 VPN 感知）与 URL 基址重写 HAR 库。

## 环境与约定

- **SDK**：HarmonyOS `6.1.1(24)`（`compatibleSdkVersion` / `targetSdkVersion`）
- **Hvigor**：`6.1.1`
- **严格模式**：`useNormalizedOHMUrl: true`、`caseSensitiveCheck: true`（消费方宿主工程需对齐）
- **测试框架**：`@ohos/hypium` `1.0.25` + `@ohos/hamock` `1.0.0`

## 常用命令

```bash
# 安装依赖
ohpm install

# 运行指定模块本地单测
hvigorw --no-daemon test -p module=connect@default -p buildMode=test

# 构建 Release HAR
hvigorw --no-daemon assembleHar --mode module -p module=connect@default -p product=default -p buildMode=release
```

产物输出路径：`connect/build/default/outputs/default/connect.har`。

## 新增 HAR 模块约定

1. 在根目录新建 `<lib>/` 目录并在 `build-profile.json5` 的 `modules` 中登记。
2. 包名统一使用 `@zzq_kit/<lib>`，各模块独立维护 `oh-package.json5` 的 `version`。
3. 每个模块必须具备独立 `Index.ets` 出口、`consumer-rules.txt`（保证消费方开启 Release 混淆时零配置保留导出符号）与 Hypium 本地单元测试。
4. 模块间严禁循环依赖。
5. 注释写在对应字段、语句或区块上方，禁止行尾注释。

## 外部项目消费方式

1. **离线 `.har` 包**：将 `connect.har` 复制到消费方工程 `libs/`（或 `entry/libs/`），在 `oh-package.json5` 中添加：

```json5
"dependencies": {
  "@zzq_kit/connect": "file:./libs/connect.har"
}
```

2. **私有 `ohpm-repo`**：发布到私服后，在消费方 `oh-package.json5` 按版本号引用：

```json5
"dependencies": {
  "@zzq_kit/connect": "^1.0.0"
}
```
