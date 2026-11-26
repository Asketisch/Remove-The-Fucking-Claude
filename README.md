<p align="center">
  <b>中文</b> · <a href="README.en.md">English</a>
</p>

# Remove-The-Fucking-Claude

一个单文件 bash 工具,一键把 `Co-Authored-By: Claude` 从 git 提交历史里赶走:改写 commit message、安全强推,并强制刷新 GitHub 仓库侧边栏的贡献者索引——让那个小头像彻底消失。

## 快速开始

要求 `bash` 与 `git`;改写优先用 `git-filter-repo`(缺失时自动 pip 安装),刷新 GitHub 侧边栏需要已登录的 `gh` CLI(可选)。

先手动确认问题来源——哪些 commit 带了 trailer:

```bash
git log --all --format='%B' | grep -niE 'Co-Authored-By:.*Claude'
```

然后把 `rm-coauthor.sh` 放进 `PATH` 或直接在目标仓库里调用,并**永远先 dry-run**:

```bash
cd /path/to/your-repo
/path/to/rm-coauthor.sh --dry-run    # 只诊断,列出受影响的 commit,不做任何改动
/path/to/rm-coauthor.sh              # 确认后执行完整流程:改写 + 强推 + 刷新
```

脚本会先在临时目录做一个 `git bundle` 全量备份并打印回滚命令,再动历史;交互式确认只在 TTY 下弹出,CI 里可直接无人值守跑。

## 用法

```text
./rm-coauthor.sh [选项]
  --dry-run             只诊断, 列出受影响的 commit, 不做任何改动
  --all                 删除所有 Co-Authored-By 行 (默认只删 Claude)
  --pattern <regex>     自定义正则, 按 message 行匹配 (^ 即行首), 如 '^Co-Authored-By:.*GPT'
  --no-push             只改写本地历史, 不 force push
  --no-refresh          改写并推送, 但跳过 GitHub 侧边栏刷新
  --all-branches        强推所有本地分支 (默认只推当前分支)
  -h, --help            显示帮助
```

几个典型组合:

```bash
./rm-coauthor.sh --all                          # 清掉所有 co-author trailer
./rm-coauthor.sh --pattern '^Co-Authored-By:.*GPT'   # 换别的助手
./rm-coauthor.sh --no-refresh                   # 不是 GitHub 仓库,只要改写+推送
./rm-coauthor.sh --all-branches --no-push       # 先把所有本地分支改干净,推送自己来
```

## 工作原理

1. **诊断** — 扫描所有本地分支的 commit message,列出命中正则的 commit(`--dry-run` 到此为止)。
2. **改写** — 优先 `git filter-repo --message-callback` 按行删除 trailer;filter-repo 缺失时自动经 pip/pipx 安装,再不行回退 `git filter-branch + sed`(兜底路径不处理 tag message,脚本会提示)。
3. **强推** — `git push --force-with-lease=<分支>:<旧SHA>`。lease 基准在改写前记录:filter-repo 会删掉 `refs/remotes`,默认 lease 会退化,显式指定后检查始终有效,远程有他人新提交时拒绝覆盖。
4. **刷新索引** — 改写后 GitHub 侧边栏的贡献者统计仍会缓存旧头像。脚本用 `gh` API 触发索引重建:临时分支设为默认 → 默认分支 rename 两次 → 切回。`gh` 不可用时会打印手动操作指引。

## 安全设计

- 改写前创建 `git bundle` 全量备份(含 refs 清单),打印回滚方法;克隆 bundle 即得到改写前的完整仓库。
- 强推一律 `--force-with-lease`,绝不盲目覆盖远程。
- 只删 commit message 里的 trailer 行,不改 author / committer;未命中的 commit SHA 不变。
- 运行前检查:必须在 git 仓库内、非 detached HEAD、已跟踪文件无未提交改动、正则可按 ERE 编译且不跨行。未跟踪文件(包括放在仓库里的脚本自身)不受改写影响,不会阻塞执行。
- 改写后自动验证:若仍有命中,中止且不推送。

## 常见问题排查

**历史已经干净,但侧边栏头像还在?** 这是预期行为,不是改写失败。GitHub 有两套数据:`/graphs/contributors`(Insights)按 author 字段实时计算,改写后立刻干净;而仓库主页右侧的 Contributors 侧边栏用的是**独立的、有滞后的统计索引**,不与 git 实时同步——这是 GitHub 官方未文档化的已知坑,所以才需要第 4 步主动触发重建。

按经验证的顺序逐级尝试(风险从低到高):

| 方法 | 操作 | 有效度 |
|------|------|--------|
| 硬刷新 | Ctrl+Shift+R / 无痕窗口 | 排除浏览器/CDN 缓存 |
| 推空 commit | `git commit --allow-empty -m reindex && git push` | 偶尔有效 |
| 切换默认分支 | Settings → Branches 切走再切回 | 偶有 |
| **rename 默认分支** | 切走默认 → rename 两次 → 切回(脚本自动化的就是这个) | **最常被报告立即生效** |
| Private↔Public 切换 | 改私有再改回公开 | 多次报告立即刷新 |
| 删仓库重建 | 删除后重建同名仓库 | 必有效但丢 star/PR/issue,不推荐 |

注意:**如果历史已经干净,重跑本脚本会在诊断阶段报"无匹配 commit"后直接退出**,不会单独执行刷新——此时按上表手动 rename,或用 `gh api` 复刻脚本第 4 步。

**"幽灵头像"不只属于 Claude。** 任何在历史 commit 里出现过、但如今不该显示的共同作者(已删除的账号、临时邮箱、Cursor 等其他工具)都会触发同样的侧边栏缓存问题,用 `--all` 或 `--pattern` 同样适用。

## 防止再次发生

- 让 AI 工具提交前 review message,或在工具配置里关掉自动 trailer(Claude Code 有相关配置项,但不保证跨版本稳定)。
- 在 CI 里定期跑 `./rm-coauthor.sh --dry-run` 作预检——非 TTY 环境自动跳过确认,命中时才报警。
- 从伦理上"如实标注 AI 参与"值得尊重,但项目归属应当署真正参与的人——工具留下的痕迹更适合放在文档说明里,而非 commit trailer。

## 注意事项

- **旧 SHA 全部失效**——引用旧 commit 的外部链接、PR、issue 会断;协作者需要重新 clone 或 `git reset --hard origin/<分支>`。
- 已 fork 的仓库不会自动同步,需通知 fork 者。
- 其他分支/tag 仍指向旧历史时,脚本会警告并提示用 `--all-branches` 及 `git push --force-with-lease origin --tags` 一并清理。
- 刷新过程中原默认分支会**短暂消失一瞬**(rename 语义如此):写死了 Production Branch 的 Vercel/Netlify 等部署可能报几秒"找不到分支",改回后自动恢复;star/watch/fork 全部保留(它们引用 owner/repo,不引用分支)。
- 侧边栏索引可能需要几分钟生效,硬刷新确认;数小时仍不更新,最后可尝试 Private↔Public 切换。
- 多人协作的关键项目里,force push 和 rename 都需要先和协作者协调,不要单方面执行。

## 许可

脚本头部注释包含完整实现说明。无附加依赖,单文件即用。
