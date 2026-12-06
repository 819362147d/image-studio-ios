# AI制图（iOS / IPA）

原生 SwiftUI 制图客户端（L3 原生应用）：手机只做遥控，出图在你自己的
GPU 服务器上跑。按 paipiange/uncensored-nsfw-ai-zh 导航站的推荐选型：

- 后端二选一：Forge Neo / A1111 WebUI（`--api`，默认 7860）或 ComfyUI（默认 8188）
- 底模预设参考：Lustify SDXL、Juggernaut XL Ragnarok、RealVisXL V5、
  Pony Realism、CyberRealistic Pony、CyberIllustrious（以服务器
  checkpoints 目录里的实际文件名为准，App 里可直接改名）
- 功能：提示词/负面词、尺寸（方/竖/横/小图）、步数、CFG、随机种子、
  测试连接、结果存相册/分享、本地历史

构建：GitHub Actions（macos-14 + XcodeGen + xcodebuild，免签名），
产物 ImageStudio-unsigned.ipa，自行签名后安装（SideStore 等）。

手机与服务器需同局域网，或经你自己的 VPN / 内网穿透连通；
App 已放行明文 HTTP（局域网地址）以便直连本地服务器。
