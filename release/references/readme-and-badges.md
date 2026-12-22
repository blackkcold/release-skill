# README 与徽章策略

目标：README 默认可免维护；版本号、更新日志、构建号、SHA-256 与发版说明放在 `docs/releases/`、`docs/evidence/` 或 GitHub Release 正文中，不写进 README。

## 流程图

```text
发版开始
  │
  ├─ readme.mode = auto / product-only / legacy
  │     auto: README 含写死版本、静态 tag 链接、SHA、构建号或更新日志 → legacy
  │           否则 → product-only
  │
  ├─ 普通 patch / minor（product-only）
  │     └─ docs 阶段跳过 README；动态徽章自动更新；运行 check_command（若配置）
  │
  └─ major 升级（bump=major 或主版本上涨）
        ├─ 先独立判断 README 是否仍准确（功能、安装、兼容、链接、截图）
        ├─ 需要更新 → 独立 docs PR（只改产品说明，不放版本号/更新日志/SHA）
        └─ 不需要 → 在报告记录：README major review: no change
```

## 自动化边界

| 类别 | 做法 | 发版时需要改 README？ |
|---|---|---|
| 自动：动态 release 徽章 | `img.shields.io/github/v/release/<owner>/<repo>`；链接通用 `/releases` | 否 |
| 自动：静态徽章 | Android 最低版本、许可证等只在政策变化时改 | 否（政策变化除外） |
| 半自动：画廊/截图 | 界面变化时同步 review 后的图片与 manifest，并跑项目契约测试 | 仅界面变化时 |
| 禁止：版本更新说明 | 写死 `vX.Y.Z`、`code N`、`SHA-256`、更新日志、`/releases/tag/vX` 徽章链接 | 不应存在 |

动态 Stable 徽章默认不含 prerelease；不要在 Stable 徽章加入 `include_prereleases`，Dev 渠道通过 Releases/安装文档说明。

## 配置

```json
{
  "readme": {
    "mode": "product-only",
    "review_on": "major",
    "check_command": "python3 -m unittest scripts/tests/test_readme_assets.py scripts/tests/test_release_docs.py"
  }
}
```

- `mode=auto`（默认）：README 不是版本文件且不含旧式硬编码内容时解析为 `product-only`；否则解析为 `legacy` 并提示迁移。旧项目可不改配置继续运行。
- `mode=product-only`：docs 阶段不修改 README；禁止 README 出现在 `version_files`；内置检查拒绝版本号、静态 tag 链接、构建号、SHA-256 和更新日志标题；可选 `check_command` 在写入 CHANGELOG/版本文件之前运行。
- `mode=legacy`：保留旧行为（适用于仍把 README 当版本文档的项目）。
- `review_on=major`（默认）：major 版本在 Gate 1 标记 `majorReviewRequired=true` 并在报告记录审查结论；设为 `never` 可关闭。

`check_command` 必须只读、无副作用、在项目根目录可运行；失败时输出最后 40 行并停止发版。CinemaTV 使用现有 `test_readme_assets.py` 与 `test_release_docs.py` 作为契约检查，不需要额外的 README 生成脚本。

## 旧式 README 迁移（非自动化 → 自动化）

1. 识别旧 README 中的版本号、更新日志、SHA-256、构建号和 `/releases/tag/vX` 徽章链接。
2. 将版本/更新说明移到 `docs/releases/`、`docs/evidence/` 和 GitHub Release 正文。
3. 将 release 徽章改为 shields 动态地址，徽章和下载链接改指向通用 `/releases`。
4. 从规范分支同步产品型 README、画廊和链接文档；运行文档契约测试。
5. 在项目配置 `.release.json` 或 `release.config.json` 中设置 `readme.mode=product-only` 与 `readme.check_command`；把 README 从 `version_files` 移除。
6. 在迁移 PR 中说明 `legacy → product-only`，之后发版不再手改 README；major 升级只做一次独立准确性审查。
