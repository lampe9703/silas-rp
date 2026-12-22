<div align="center">

<img src="docs/icon.png" width="120" height="120" alt="Silas RP" />

<h3>一个手机上的 AI 角色扮演客户端</h3>

<p>导入角色卡 · 世界书 · 状态栏 · 多模型 · 默认不联网 · 无账号</p>

<p><em>做自己想用的那个客户端</em></p>

<p>
  <img alt="License" src="https://img.shields.io/badge/License-GPLv3-blue.svg" />
  <img alt="Flutter" src="https://img.shields.io/badge/Flutter-3.22+-02569B?logo=flutter&amp;logoColor=white" />
  <img alt="Android" src="https://img.shields.io/badge/Android-6.0+-3DDC84?logo=android&amp;logoColor=white" />
  <img alt="Network" src="https://img.shields.io/badge/Network-Only%20your%20API-orange" />
  <img alt="Account" src="https://img.shields.io/badge/Account-None-brightgreen" />
</p>

<p>
  <a href="README.en.md">English</a> ·
  <a href="#-功能">功能</a> ·
  <a href="#-暂不支持">暂不支持</a> ·
  <a href="#-安装">安装</a> ·
  <a href="#-构建">构建</a> ·
  <a href="#-许可">许可</a> ·
  <a href="#-支持作者">支持作者</a> ·
  <a href="#-免责声明">免责声明</a>
</p>

</div>

---

Silas RP 是个**个人项目**：没有团队、没有 KPI，也不卖软件——没有订阅、没有付费墙，功能全部开放。做它的原因很具体——想在手机上玩角色扮演，但一直没找到一个顺手的客户端，于是自己写一个。如果你愿意支持它继续做下去，可以看文末的「支持作者」。

> ⚠️ 本软件按 **AS IS** 提供，**无任何担保**。内置成人向开关（默认关闭），请自行判断是否适合使用。

## ✨ 功能

|  |  |
|:--|:--|
| 🎴 **角色卡** | 导入酒馆 V1/V2/V3（PNG 或 JSON），统一入口、不再分普通/高级模式。导出 PNG 时同时写标准 `character_book` 与生成参数，酒馆和其他客户端都能读回世界书与参数。 |
| 🧱 **HTML 渲染** | 角色卡里的 HTML 状态栏、面板、带 `<script>` 的交互卡片直接在气泡里渲染：样式内联、按块分段，复杂页面交给 WebView。 |
| 📖 **世界书** | 常驻与关键词两种触发。关键词是子串匹配，扫描范围含最近 8 条对话、本轮输入**和状态栏的值**——把 `P3`、`X2` 这类状态编号当关键词也能命中。注入前清洗 YAML 残留，由状态编号触发的条目单独成段放到提示词末尾。 |
| 🧩 **状态栏** | 支持 JSON 与「键：值」两种格式，记忆体随剧情推进。面板常驻不会莫名消失，点消息区任意位置就能收起。 |
| 🎛 **生成参数** | 叙述视角、温度、上下文上限、单次回复上限，一张卡一套。卡库长按封面即可调整，参数随卡一起导出，导入时自动还原。 |
| 🗣 **两套系统提示词** | 第一人称与第三人称各一份，完全独立，用哪套由卡片的「叙述视角」决定。两份都能改：点开 → 编辑 → 保存；内容与内置默认一致时自动回到默认，不会留一份旧拷贝。 |
| 🔞 **成人向模式** | 默认关闭，而且**界面上没有开关**：设置 → 关于 → 连点「Silas RP」7 次——第一次解锁并开启，之后每 7 次点击切换一次。开启后注入「越狱协议」（system 最前）与「内容尺度」两段，两段都可以在设置页改，改坏了点「恢复默认」。所有角色一律视为成年人。 |
| 🔀 **模型切换** | 可配多个 OpenAI 兼容 API（含本地模型）。会话里点输入框左边的按钮就能换，气泡上标着每条回复用的是哪个模型，换没换一眼看得出。 |
| 🔍 **思考过程** | 支持 `reasoning_content` 的模型（DeepSeek-R1、GLM-Z1、Qwen3 等）能看到这一轮它怎么想的。思考单独存一列，**不进上下文**，不会污染后面的对话。 |
| 🎚 **流式与思考强度** | 每个 API 配置可单独开关「流式输出」（关掉后等完整回复一次性显示）并选择「思考强度」：跟随模型默认 / 关闭 / 低 / 中 / 高。按模型家族自动换算成 `reasoning_effort`、`thinking`、`enable_thinking` 或 Gemini `thinking_config`，中转不认会自动去掉重试。 |
| 🎨 **生图工作台** | 角色卡仓库顶部（与「导入角色卡」同一行）可进**全局生图工作台**：汇总所有角色卡与全局生成的图片，在这里生成的图片不归属任何角色卡；删除角色卡时，它的图片会自动回退到全局图库。角色卡工作台（聊天页右上角菜单进入）顶部有三个页签：「提炼」（输入一段内容 + 选提炼模型，附带角色卡设定补全外貌，提炼成生图提示词并自动填入提示词字块）、「提示词字块」（确认/修改提示词后生图，可存字块）、「图库」（按卡隔离，大图可下载到相册）；全局工作台只有后两个页签。提示词技能可在「设置 → 提示词 → 生图画面描述技能」里改；兼容 OpenAI `/images/generations` 与本地 ComfyUI 桥接。生图模型与对话模型统一在「设置 → API 配置」里用「用途」区分。 |
| 🔊 **语音朗读（TTS）** | 在「设置 → API 配置」添加用途为「语音模型」的配置（OpenAI 兼容 `/audio/speech`，可填音色）。每条回复气泡下方都有「朗读」按钮，点一次合成并缓存（之后直接播缓存），再点停止；「连发多条」时每个气泡都是独立消息，各自独立朗读、复制、编辑、删除，按约 2.5 秒间隔依次出现；聊天页右上角菜单「朗读短句」可输入自定义短句直接朗读。 |
| 🧾 **单价与用量** | 按模型名设单价（支持 `deepseek-*` 这类通配符），统计页把 token 换算成金额。 |
| 🏷 **会话管理** | 多会话并存，可打标签（比如「保留」）、全选反选、批量删除；单条会话能导出 Markdown 或 JSON。 |

> 🔒 **默认不联网。** 唯一的联网行为就是你自己配置的模型 API，除此之外没有任何请求。没有账号、没有遥测——角色卡、聊天记录、思考过程全部只留在本机。

## 🚫 暂不支持

- **群聊**：没有计划，没有必要做——多角色同场完全可以用世界书实现，专门做一套群聊 UI 反而更受限。
- **酒馆正则（`regex_scripts`）**：暂不支持。正则产出的 HTML 是按电脑浏览器写的，手机窄屏上观感很差；而且 Flutter 不是浏览器，CSS 动画、定位这些本来就渲染不了。我们已经把 HTML 渲染做好了——如果你确实需要某张卡的正则效果，可以用 AI 把正则翻译成适合手机的 HTML 写进卡里。

## 📥 安装

去 [**Releases**](https://github.com/lampe9703/silas-rp/releases/latest) 下载最新的 `Silas-RP-*-arm64-v8a.apk`（近几年的手机基本都是 arm64，体积更小），直接安装；不确定就下 `universal` 通用包。

首次打开后在「设置 → API 配置」里填入你的接口地址、密钥和模型名，就可以开始聊了。

## 🛠 构建

需要 Flutter SDK ≥ 3.22（Dart ≥ 3.4）、Android SDK、JDK 17。

```bash
git clone https://github.com/lampe9703/silas-rp.git
cd silas-rp
flutter pub get

# 通用包
flutter build apk --release

# 只出 arm64（体积更小）
flutter build apk --release --target-platform android-arm64
```

产物在 `build/app/outputs/flutter-apk/`。

技术栈：Flutter + Riverpod（状态）· SQLite（本地库，含版本迁移）· Dio（流式请求）· file_picker（导入导出）。

## 📜 许可

[GNU General Public License v3.0](LICENSE) · Copyright (C) 2025 lampe9703

简言之：自由使用、修改、分发皆可；一旦把修改版对外分发，整个衍生作品必须同样以 GPL-3.0 开源。

## 📄 第三方资源

内置字体为 [霞鹜文楷 LXGW WenKai](https://github.com/lxgw/LxgwWenKai) v1.530 Regular 的子集，作者 [LXGW](https://github.com/lxgw)，基于 SIL Open Font License 1.1 授权。

- 保留 CJK 基本区（U+4E00–U+9FFF，20992 字）与常用符号区间字形，24.7 MB → 12.2 MB
- 霞鹜文楷声明了保留字体名（Reserved Font Name），子集化属于修改版本，按 OFL 要求已将内部字体名改为 `Silas WenKai`，字形未作任何改动
- 许可全文见 [assets/licenses/OFL-LXGWWenKai.txt](assets/licenses/OFL-LXGWWenKai.txt)

## 🚫 免责声明

本项目仅供学习和个人使用。用户自行配置 API Key 并承担相应费用与责任。

软件不内置任何角色卡、世界书或剧情内容；导入的卡片版权归原作者，请勿用于商业用途。内置的成人向开关仅作为写作尺度选项，使用者需自行确保所在地区与使用场景合规。

---

## 💛 支持作者

如果这个软件在某个无聊的夜晚给了你一点点慰藉：

- ⭐ 在 [GitHub](https://github.com/lampe9703/silas-rp) 点一颗星
- ☕ 在 [爱发电](https://afdian.com/a/lampe9703) 请我喝杯咖啡
- 📣 在你的朋友圈子里帮我宣传一下——把它转给那个同样在找手机端角色扮演客户端的人

三条里最管用的其实是最后一条：一个人因此找到它，比一杯咖啡值钱得多。

---

Made with ⌨️ by lampe
