# 中国大陆 App Store 上架与备案指南（ICP / 公安 / AIGC）

更新日期：2026-12-15。适用于计划将 MoMo Agent 上架至中国大陆 App Store 的开发者与自托管维护者参考（不构成法律意见，提交前请以接入商与所属省通信管理局最新要求为准）。

## 核心前置结论

1. **`.im` 域名不可办理工信部 ICP 备案**：工信部仅受理列入批复白名单的顶级域名（如 `.cn` / `.com` / `.net` / `.top` 等），马恩岛国别域名 `.im` 会被云厂商备案系统直接拦截。
2. **建议采用“海外首发 + 国区同步备案”双轨策略**：首次提审先在 App Store Connect 销售范围中取消勾选中国大陆，先行覆盖美/港/台/日等 170+ 国家/地区；同时用合规白名单域名与境内云服务器推进 APP ICP 备案。
3. **生成式 AI 合规边界**：中国大陆 App Store 对含 AI 聊天、文生图等生成式 AI 能力的新应用严格核验生成式人工智能备案/登记或国内已备案模型提供方的公章授权证明；此类网信办备案/登记目前仅受理中国大陆企业/法人主体，个人开发者主体无法直接办理。

## iOS APP ICP 备案准备清单

在阿里云、腾讯云或华为云等接入商提交 **iOS APP ICP 备案** 时需准备：

1. **合规域名与境内云主机**：
   - 在境内注册商注册白名单后缀域名（如 `.cn` / `.com`）并完成域名实名认证（通常需实名生效 3 天后方可入库）。
   - 准备一台中国大陆境内云服务器（购买时长 ≥ 3 个月以获得备案服务号）。
2. **App 基本与技术特征值**（从正式 **Apple Distribution** 发布证书公开部分导出，严禁泄露私钥）：
   - **App 名称**：与 App Store Connect 简体中文名称保持**完全一致**（`MoMo Agent`）。
   - **Bundle ID**：与提交 App Store 的正式 Bundle ID 一致。
   - **公钥 & 证书指纹（SHA-1 / MD5）**：可从 App Store `.mobileprovision` 或 `.cer` 公开证书提取：
     ```bash
     # 从 App Store 描述文件提取公开证书指纹与公钥（不接触私钥）
     security cms -D -i MoMoAgent_iOS_AppStore.mobileprovision > /tmp/profile.plist
     /usr/libexec/PlistBuddy -c "Print :DeveloperCertificates:0" /tmp/profile.plist > /tmp/dist.cer
     openssl x509 -inform DER -in /tmp/dist.cer -noout -fingerprint -sha1
     openssl x509 -inform DER -in /tmp/dist.cer -noout -fingerprint -md5
     openssl x509 -inform DER -in /tmp/dist.cer -noout -pubkey
     rm -f /tmp/profile.plist /tmp/dist.cer
     ```
3. **主体实名与核验**：身份证/营业执照、App 负责人手机号、应急联系方式、人脸活体核验及工信部短信核验（通常 7–20 个工作日下发 `X ICP备XXXXXXXX号-XA`）。
4. **后续联动项**：
   - **公安联网备案**：APP ICP 获批后 30 日内登录全国互联网安全管理服务平台（`beian.mps.gov.cn`）登记。
   - **软著（计算机软件著作权）**：建议同步通过中国版权保护中心线上免费申请，以备部分省管局抽查或名称维权。
   - **App Store Connect 填报**：取得备案号后填入「中国大陆合规信息」，并按实际主体情况准备 AIGC 合规说明或企业主体模型授权材料后再勾选开放中国大陆区。
