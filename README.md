# ams-ios-build

AMS OA 的 iOS 壳独立构建仓库。Windows 上改完壳代码 push 到 `main`，GitHub Actions 用 macOS runner 自动编译、签名、上传 TestFlight 并保留 IPA 制品。

## 结构
- `AMSWebShell/` — WKWebView 壳工程（Swift 源码 + XcodeGen 的 `project.yml`）
- `.github/workflows/ios-build.yml` — 自动构建工作流

H5 业务走线上 `https://oa.tianbaoleyuan.cn/` 热更新，不参与本仓库编译。

## 首次配置（一次性）
在 GitHub 仓库 `Settings → Secrets and variables → Actions → New repository secret` 配置：

| Secret | 说明 |
|---|---|
| `IOS_CERT_P12_BASE64` | Apple Distribution 证书 `.p12` 的 base64 |
| `IOS_CERT_PASSWORD` | .p12 密码 |
| `IOS_PROVISION_PROFILE_BASE64` | App Store/AdHoc 类型 provisioning profile 的 base64 |
| `IOS_TEAM_ID` | Apple Developer Team ID（10 位） |
| `APPSTORE_API_KEY_BASE64` | App Store Connect API 密钥 `.p8` 的 base64 |
| `APPSTORE_API_KEY_ID` | API Key ID |
| `APPSTORE_ISSUER_ID` | Issuer ID |

详见 `IOS_CI_SETUP.md`。

## 出包
1. Push 到 `main`（触发自动构建），或
2. `Actions → iOS Build & Distribute → Run workflow`（手动触发）
3. 构建完成后：TestFlight 收到新版本；Actions 页面 Artifacts 下载 IPA。

## 安全
- 证书/密钥只存 GitHub Secrets，绝不入库。
- 本仓库为 Private，仅授权人员可见。
