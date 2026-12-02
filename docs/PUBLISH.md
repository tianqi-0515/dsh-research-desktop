# 发布指南

把「资料侦察台」发布到插件市场的完整步骤。代码这边已经是可发布状态，剩下的都需要账号和网络操作。

## 已确认的发布信息

这些已经填进 `package.json` 与 `LICENSE`，无需再改：

| 项 | 值 |
| --- | --- |
| npm 包名 | `dsh-research-desktop` |
| GitHub 用户名 | `tianqi-0515` |
| 仓库地址 | `https://github.com/tianqi-0515/dsh-research-desktop` |
| 作者署名 | `tianqi-0515`（LICENSE 版权行与 `package.json` 的 `author`） |

> 备注：原定的 `dsh-research-desk` 在 npm 上已被他人占用（维护者 `sidady`，最新 0.3.4），因此改用 `dsh-research-desktop`。发布前建议再确认一次：
>
> ```bash
> npm view dsh-research-desktop version   # 报 404 才是可用
> ```

## 第一步：发布到 npm

市场优先用 npm 包安装，这是最顺的路径。

```bash
cd dsh-research-desktop

# 1. 确认包名没被占用
npm view dsh-research-desktop version

# 2. 如果被占用，改成自己的 scope：@tianqi-0515/dsh-research-desktop
#    同时改 package.json 的 name，和 cordis.patch.yml 的 name 字段

# 3. 登录并发布
npm login
npm publish --access public
```

发布前建议先本地验证打包内容：

```bash
npm pack --dry-run
```

确认输出里包含 `index.js`、`lib/`、`scripts/`、`locale/`、`docs/`、`cordis.patch.yml`、`icon.svg`、两个 README 和 `LICENSE`，**且不包含** `models` 或 `pylibs` 这类大文件。

## 第二步：推到 GitHub

```bash
cd dsh-research-desktop
git init
git add .
git commit -m "feat: research desk plugin for DSH"
git remote add origin https://github.com/tianqi-0515/dsh-research-desktop.git
git push -u origin main
```

建议同时打一个 Release 并附上 `npm pack` 产出的 `.tgz`，这样市场在 npm 不可达时还有备用安装源。

## 第三步：提 PR 收录进市场

市场里的插件列表来自 [awesome-dsh-plugin](https://github.com/awesome-dsh-plugin/awesome-dsh-plugin) 生成的 `plugins.json`。

**操作方式**：fork 那个仓库 → 在它的插件清单里加一条 → 提 PR。

条目参考（字段名以该仓库的 CONTRIBUTING 为准，以下是按市场源码能确认的字段整理）：

```json
{
  "name": "dsh-research-desktop",
  "npm": "dsh-research-desktop",
  "url": "https://github.com/tianqi-0515/dsh-research-desktop",
  "category": ["research", "automation", "productivity"],
  "description": {
    "zh": "抓网页、读软件界面、视频转文字，按分类汇总成文档",
    "en": "Read web pages, drive Windows app UI, transcribe videos, and file findings into categorized digests"
  },
  "os": ["win32"],
  "engines": { "dsh": ">=0.2.2-rc.5" }
}
```

市场源码里能确认：**`name` 与 `category` 是必需字段**，安装源用 `npm` 包名或 `url` / `tarball`。

> 我这边访问 `awesome-dsh-plugin.com` 和 GitHub raw 都超时，无法核对线上最新 schema。提 PR 前请看一眼该仓库的 CONTRIBUTING 或已有条目，按实际字段调整。

## 可选：先小范围分发

如果暂时不想上公网市场，DSH 市场支持**自建目录**，团队内可以先这样用：

1. 建一个目录，放入 `plugins.json` 和 `.tgz` 安装包
2. 在市场里 **插件 → 发现 → 索引源** 添加该目录或 URL
3. 或设置环境变量 `DSHM_REGISTRY_URL` 指向自建 `plugins.json`

离线包格式：根目录放 `plugins.json`，每个条目带 `"tarball": "./tarballs/<文件名>.tgz"`。

## 已知坑与规避（都是实际踩过的）

这一节记录开发过程中真实遇到的问题，维护时先看这里能省很多时间。

### 1. `install_bundle` 会把插件搞丢，且不是原子操作

**现象**：执行 `remove_bundle` 成功、`install_bundle` 失败，插件处于「已卸载但没装回」的中间状态，所有 `rd_*` 工具消失。

**原因**：`install_bundle` 会让 pnpm 重新解析**整个 profile** 的依赖。如果 profile 里有指向外部 URL 的依赖（例如 `dsh-purge-community` 指向 GitHub release 的 `.tgz`），而该地址不可达，整轮安装就会失败：

```
[WARN] HEAD https://github.com/.../dsh-purge-community.tgz error (ETIMEDOUT)
[ERROR] fetch failed
```

**规避**：

- **改包名前先确认 `install_bundle` 能成功**，不要先卸载
- 真的卡住了，用手动方式绕过 pnpm：建目录链接 + 直接改 profile 的 `package.json`
  - `package.json` 的 `dependencies` 加 `"包名": "link:<插件源码绝对路径，用正斜杠>"`
  - `dsh.profile.bundles` 数组加包名
  - `node_modules\<包名>` 建 Junction 指向源码
  - **改前必须备份**，改后校验 JSON 能解析

### 2. 改包名要同步三处，漏一处就加载不到

| 位置 | 字段 |
| --- | --- |
| `package.json` | `name` |
| `cordis.patch.yml` | `insert[].name`（必须和 package name 完全一致） |
| `docs/PUBLISH.md` | 示例与命令里的包名 |

`cordis.patch.yml` 里如果还写着旧包名，插件会靠 `node_modules` 里的残留链接勉强加载，一旦清理就消失。

### 3. DSH 安装布局可能被改变（asar 被解包）

如有插件（例如 `dsh-purge`）把 `resources/app.asar` 解包成 `resources/app`，任何按固定路径探测 DSH 资源的代码都会失效。

**规避**：探测 DSH 版本或资源时，**同时兼容这两种布局**：

```
<安装目录>\resources\app\dsh\node_modules\@deepseek-ai\dsh\package.json
<安装目录>\resources\app.asar\dsh\node_modules\@deepseek-ai\dsh\package.json
```

本插件的 `lib/health.js` 已经这么处理。这也说明**版本哨兵**有用——正是它报出 `DSH (未识别)` 才让这个问题被发现。

### 4. PowerShell 脚本必须存成 UTF-8 **带 BOM**

Windows PowerShell 5.1 按 ANSI(GBK) 读取 `.ps1`，UTF-8 无 BOM 的中文会被误读，报「字符串缺少终止符」这类语法错误。

**规避**：所有含中文的 `.ps1` 保存为 UTF-8 with BOM。用编辑器或脚本写入后要确认 BOM 还在（`add-type`、某些编辑器保存会丢）。

### 5. `.cmd` 批处理里不要放中文和中文路径

`.cmd` 同样按 ANSI 解析，中文注释会被当成命令执行。另外 `for` 循环里的 URL 含 `?` 会被截断。

**规避**：`.cmd` 只写英文；涉及中文路径时用 `%~dp0` 从脚本自身位置推导，不要把中文路径写死在变量里。

### 6. yt-dlp 官方单文件 exe 可能跑不起来

现象：`[PYI-xxxx:ERROR] Could not create temporary directory!`，换 TEMP 目录也无效（常见于被安全软件拦截 PyInstaller 自解压）。

**规避**：改用 pip 安装 Python 模块，用 `python -m yt_dlp` 调用。`scripts/setup-video-tools.cmd` 采用的就是这条路径。

### 7. faster-whisper 与 av 版本冲突

faster-whisper 1.2.x 会调用 `av.open(metadata_errors=...)`，而 av 19 已移除该参数，报 `TypeError: open() got an unexpected keyword argument 'metadata_errors'`。

**规避**：固定 `av==12.3.0`。`scripts/setup-video-tools.cmd` 里已显式降级。

## 发布前检查清单

- [ ] `package.json` 填好 `author`、`repository`、`homepage`
- [ ] `LICENSE` 的作者署名改成你的名字
- [ ] `npm pack --dry-run` 确认没有打包 `models/`、`pylibs/`、`.preview/`
- [ ] 在一台干净机器上装一次，确认无视频组件时 8 个工具可用、`rd_video` 给出安装提示
- [ ] README 里的风险说明与实际行为一致
- [ ] 版本号从 `1.0.0` 起步，后续按语义化版本递增
