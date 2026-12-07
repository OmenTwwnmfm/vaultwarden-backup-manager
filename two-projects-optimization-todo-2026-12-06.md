# 两个项目优化 TODO（自用版）

- 依据：2026-12-06 对 vbm v1.7.1（main @ 32f2b85）与 vhm v0.7.0（main @ 8247643）的全新克隆代码审查与本地测试基线
- 基线：vbm 本地 25/26 Shell + 2/2 Python 测试通过、shellcheck error 级零告警；vhm 42 个测试文件全过、shellcheck 零告警

## vbm（vaultwarden-backup-manager v1.7.1）

当前处理版本：v1.7.2。VBM 四项全部完成，实现、本地审计、两台测试机最终远端复测、六镜像矩阵及实现提交七项 CI 均已通过；证据和最终发布门禁见 [2026-12-07 验收记录](docs/生产验收-2026-12-07.md)。下方 VHM 原始清单不在本次范围内，未打勾项不得作为已验收或已发布。

### 1. 拆分 vw-storage.py（趁它还没长成单体）

- [x] 现状：原 `scripts/vw-storage.py` 1,544 行；已拆成可信源码加载入口和八个职责模块。
- [x] 按现有函数分组拆：布局解析（`members_for` / `group_name` / `resolve_remote_*` / `local_*`）、WebDAV 传输、签名与信任（`trusted_file` / `check_payload_signature` 等）、保留清理（`prune_*` / `delete_local` / `set_local_keep`）
- [x] CLI 子命令入口保持不变，调用方（vw-backup.sh、manager-*.sh）零改动或只改工具路径
- [x] 同步更新 [22] 安装清单与 tests/test-module-manifest.sh 的覆盖断言
- [x] 验收：56 项存储测试与全部 27 个 Shell 测试通过；53 个原定义经 AST 对照，除已回归覆盖的 WebDAV 规范路径修复外保持实现一致。同组本地/WebDAV 的新旧布局列举、验证、按组删除通过。

### 2. 查清 test-git-retry.sh 的本地失败

- [x] 原现象：审查沙箱中拒绝钩子/索引断言失败；干净 Debian 12、Ubuntu 24.04 原测试通过，生产提交逻辑未绕过 hooksPath。
- [x] 注入环境级 `core.hooksPath=/dev/null` 可重现同类失败。测试清除外部 Git 配置/路径变量并断言拒绝钩子实际执行，不静默跳过；保留生产环境的 Git 钩子语义。
- [x] 验收：环境注入回归、本地测试和两台 Linux 最终回归通过；拒绝提交不污染索引，无关暂存内容保留。未取得原审查沙箱快照，精确原始环境仍不可追溯。

### 3. CI 的 shellcheck warning 级转门禁

- [x] 现状：原 CI 只以 `--severity=error` 阻断，现改为 `-x --severity=warning` 强制门禁。
- [x] warning 改为阻断；跨模块误报逐条加有原因的 directive，无整体放行。本地 ShellCheck 0.11.0 及矩阵 0.9+ 通过。
- [x] 验收：CI 中 warning 步骤改为强制，main 实现提交 `c3a5ecd` 的七项任务全部通过，见 [CI 记录](https://github.com/OmenTwwnmfm/vaultwarden-backup-manager/actions/runs/47819908289)。

### 4. 备份仓库体积：阈值告警 + 轮换流程

- [x] 背景：删除当前分支文件不回收 Git 历史对象；文档明确不自动重写历史，不删除旧库。
- [x] 增加 `GITHUB_REPO_WARN_MIB`，默认 500 MiB；`vbm status`、`[03]`、`[20]` 与后台去重通知共用阈值，边界及重复告警回归通过。
- [x] 手册补充新 Private 仓库、独立 Deploy Key、`[01]` 切换、首备份远端核验、演练及旧库只读归档流程；明确 `[12]` 只配置 WebDAV，不用于 GitHub 轮换。
- [x] 验收：第一台实际通过 `[01]` 从旧库切换至独立 Deploy Key 的新私库，首备份远端核验、从新库取回数据和隔离恢复演练通过；旧库 Archive 后重新全新克隆、验签、解密及 SQLite/附件/Send 核对通过。

## vhm（vaultwarden-hardening-manager v0.7.0）

### 1. 重启验证跑到最终 PASS 并记录（权重最高）

- [ ] 背景：v0.7.0 发布说明自己写明——重启验证脚本未重跑到最终 PASS，下一次重启后 Docker / Vaultwarden 自动恢复未验证；docs/安全与影响说明.md 第 72 行的真机演练记录仍空着
- [ ] 在带快照和 VNC 控制台的测试机上各跑一遍：① 保护期内取消 → 回滚；② 保护期超时 → 定时器回滚；③ 保护期内重启 → vhm-guard-boot.service 回滚未确认变更；④ 已确认变更在重启后保留；⑤ 重启后 Vaultwarden 容器自动恢复、HTTP 正常
- [ ] 按文档要求记录：发行版、OpenSSH、1Panel、Vaultwarden 版本与日期、开机日志、`[25]` 状态、新 SSH 会话结果，写入 docs/安全与影响说明.md
- [ ] 验收：五条路径全过且记录落盘；有一条不过，先修再记，不许只记通过的

### 2. Vaultwarden 路径的 docker 调用补 timeout

- [ ] 现状：`scripts/lib/vaultwarden.sh`、`scripts/vh-vaultwarden.sh` 里 docker 调用零 timeout（1pctl、git fetch 都有），Docker daemon 卡住时体检 [02] 和改配置会无限挂起
- [ ] 对齐其他路径的做法：inspect / ps 类加短超时（如 10 秒），启停 / 等待健康类加长超时（与现有 120 秒健康检查预算一致），超时后报错并走已有失败路径，不新增交互
- [ ] 验收：模拟 daemon 无响应（指向不存在的 DOCKER_HOST 或停掉测试容器 daemon）时，[02] 体检和 [18] 状态在超时内返回错误而不是挂起；正常路径行为不变，42 个测试全过

### 3. 维护者签名提交落地，让 UPDATE_REQUIRE_SIGNED 能用

- [ ] 现状：main 的提交未签名，`UPDATE_REQUIRE_SIGNED=1` 永远验不过，功能等于摆设（ROADMAP 已列此项）
- [ ] 给维护者提交配置 SSH 签名（与备份签名同一套 ssh-keygen 体系即可），新提交全部签名
- [ ] 公钥指纹公布在两个可核对的位置：仓库内一份（如 docs 或 README 安全声明处）+ GitHub 个人主页一份，两处一致
- [ ] 在一台测试机把 `UPDATE_REQUIRE_SIGNED="1"` 打开，实测 [27] 能正常验过一次真实更新；验不过时拒绝更新且报错可读
- [ ] 验收：上述实测通过，并把开启方法写进 docs/安全与影响说明.md

### 4. 盯住 vh-access.sh 的体积

- [ ] 现状：`scripts/vh-access.sh` 782 行，全仓最大；su 方案（[9] / [10]）的逻辑还在往里长
- [ ] 规则先行：su 相关新逻辑只进 `scripts/lib/access-su.sh` 等既有接缝，不再往 vh-access.sh 里堆；下次动 [06] 时顺手把存量 su 流程迁过去
- [ ] 验收：vh-access.sh 行数不再增长（以 v0.7.0 的 782 行为上限记在 CHANGELOG 的 Unreleased 里自查）；迁移后 42 个测试全过
