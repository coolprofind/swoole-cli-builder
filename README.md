# swoole-cli-builder

基于 Alpine 3.18 容器的静态链接 `swoole-cli` 云构建仓库，支持 PHP 8.5 / 8.4 一键编译并自动发布到 GitHub Releases。

Automated static `swoole-cli` builder using an Alpine 3.18 Docker container, supporting PHP 8.5 / 8.4 builds and publishing `.tar.xz` archives + SHA256 checksums to GitHub Releases.

---

## 快速使用 / Quick Start

### 1. 触发构建 / Trigger a Build

1. 打开本仓库的 **Actions** 页面，选择左侧工作流 **Build swoole-cli**。
2. 点击右上角 **Run workflow**，按需填写参数后点击运行：

| 参数 / Input | 默认值 / Default | 说明 / Description |
| :--- | :--- | :--- |
| `php_version` | `8.5.14` | 目标 PHP 版本（支持具体版本如 `8.5.14`、`8.4.29`，或自动解析最新补丁 `latest-8.5`、`latest-8.4`；受 Swoole 上限约束 `< 8.6.0`） |
| `swoole_cli_ref` | `main` | 上游 `swoole/swoole-cli` 的分支、Tag 或 Commit SHA |
| `extensions` | `+inotify +mongodb +xlswriter` | 传递给 `prepare.php` 的扩展参数 |
| `arch` | `x86_64` | 目标架构（`x86_64` 或 `aarch64`） |

### 2. 下载与校验 / Download & Verify

构建完成后，前往仓库 **Releases** 页面下载对应版本的产物：
- `swoole-cli-v<swoole>-php<php>-linux-<arch>.tar.xz`（静态剥离可执行文件）
- `swoole-cli-v<swoole>-php<php>-linux-<arch>-debug.tar.xz`（调试符号包，若生成）
- `sha256sums.txt`（SHA-256 校验和）

```bash
# 校验完整性 / Verify checksum
sha256sum -c sha256sums.txt

# 解压并验证版本与扩展 / Extract and verify
tar -xJf swoole-cli-v*.tar.xz
./swoole-cli -v
./swoole-cli -m
```

### 3. 零停机替换本地 `/usr/bin/swoole-cli` / Zero-Downtime Local Replacement

当 `swoole-cli` 正在运行时直接覆盖会触发 `ETXTBSY`，可使用原子替换：

```bash
sudo cp -a /usr/bin/swoole-cli /usr/bin/swoole-cli.bak
sudo install -m 755 ./swoole-cli /usr/bin/swoole-cli.new
sudo mv -f /usr/bin/swoole-cli.new /usr/bin/swoole-cli
```

---

## 构建特性 / Build Highlights

- **全静态链接**：在 `alpine:3.18` 容器内编译并自动校验 `file`（`statically linked, stripped`）与 `ldd`（无动态库依赖），以及 PHP/Swoole/OpenSSL/扩展/协程冒烟测试。
- **PHP 8.5 自动适配**：当目标 PHP >= 8.5 时，自动同步 `ext/lexbor`、`ext/uri`，移除 PHP 8.4 OPcache hack，替换 `PHP_OUTPUT` 为 `AC_CONFIG_FILES`，修复 `zend_smart_string.h` 与 `register_argc_argv=1` 弃用告警。
- **Alpine 兼容修复**：自动修复 `sync-source-code.php` 在 Alpine `/bin/sh` 下写入 `ext/phar/phar_internal.h` 产生的字面 `\n#include` 问题。
- **安全缓存策略**：`/usr/local/swoole-cli` 与 `pool` 缓存严格按 `sapi/src/builder/library/**` 哈希作为 Key，避免旧 `.pc`/`.la` 链接参数污染新版本构建。

---

## 本地运行脚本 / Local Docker Usage

```bash
git clone --depth 1 https://github.com/swoole/swoole-cli.git ./swoole-cli
mkdir -p ./output

docker run --rm \
  -v "$PWD/swoole-cli:/work" \
  -v "$PWD/scripts:/scripts:ro" \
  -v "$PWD/output:/output" \
  -e PHP_VERSION=8.5.14 \
  -e EXTENSIONS="+inotify +mongodb +xlswriter" \
  alpine:3.18 \
  /bin/sh -euxc "apk add --no-cache bash && exec bash /scripts/build-swoole-cli.sh"
```
