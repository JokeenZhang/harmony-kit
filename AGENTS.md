# AGENTS.md — HarmonyKit 公共库工程规则

本仓库为 HarmonyOS 多 HAR 公共库 Monorepo，统一维护可跨项目复用的基础能力模块。

## 技术栈与构建约束

- HarmonyOS Stage 模型 + ArkTS，API 24（`6.1.1(24)`），Hvigor `6.1.1`
- 根目录 `build-profile.json5` 开启 `strictMode`（`useNormalizedOHMUrl: true`、`caseSensitiveCheck: true`），严禁提交 `signingConfigs` 私钥材料或 `local.properties`
- 无运行时第三方依赖，系统能力仅使用 HarmonyOS Kit；测试依赖 `@ohos/hypium` 1.0.25 + `@ohos/hamock` 1.0.0
- Lint：`code-linter.json5`（`@performance/recommended` + `@typescript-eslint/recommended` + `@security/*`）

## 常用命令

- 安装依赖：`ohpm install`
- 全模块或单模块单测：`hvigorw --no-daemon test -p module=connect@default -p buildMode=test`
  - 注意：`hvigorw test` 在 Hypium 断言失败时仍可能返回退出码 0，验收时必须检查输出不含 `ERROR: Error in |AssertException`
- 构建 Release HAR：`hvigorw --no-daemon assembleHar --mode module -p module=connect@default -p product=default -p buildMode=release`

## HAR 开发规范

- 每个模块必须使用 `@zzq_kit/<模块名>` 包名并独立维护版本号
- 所有对外公开的类、枚举、接口、方法与导出类型必须：
  1. 在模块根 `Index.ets` 统一导出
  2. 在 `consumer-rules.txt` 与 `obfuscation-rules.txt` 中同步补齐保留规则
  3. 配套模块级 `README.md` 与 Hypium 本地单元测试
- 严禁向公共库引入特定业务 App 依赖，严禁模块间循环依赖
- 注释统一写在对应字段、语句或区块上方，禁止行尾注释
