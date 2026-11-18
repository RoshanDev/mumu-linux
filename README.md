# Ubuntu 上的 MuMu Android 15

2026-11-18 在 Ubuntu 26.04.1 amd64 上完成桌面启动实测。Android 报告 `sys.boot_completed=1`，系统指纹为 `mumu_win/mumu_win_x86_64_overseas/mumu_win_x86_64:15/V417IR/275:user/release-keys`。当前使用 CPU 软件渲染和 GTK 窗口，分辨率 720×1280。

## 首次准备

这是社区兼容性实验。运行需要 Ubuntu amd64、当前用户可读写的 `/dev/kvm`、Python 3.11+ 和用户自行取得的指定版本安装包。MuMu 软件的使用受网易条款约束，其中第 3.2 节涉及适配、修改、逆向和分发。请先核对自己的使用授权。[MuMuPlayer 使用条款](https://www.mumuplayer.com/terms-of-use.html)

在 Ubuntu 26.04 安装依赖，并将 [crane](https://github.com/google/go-containerregistry/tree/main/cmd/crane) 放入 PATH。然后在克隆的仓库目录执行：

```sh
sudo apt install qemu-system-x86 qemu-utils e2fsprogs cpio adb gcc libc6-dev python3-gi python3-gi-cairo gir1.2-gtk-3.0
mkdir -p work
# 将 MuMu Android 15 国际版引擎安装包 15.8.15.6064 放在 work/mumu15.exe
sha256sum work/mumu15.exe
./prepare.sh
./graphics/prepare.sh
```

预期 SHA-256 为 `569e82397ef6ac447c606e400e608be91c5e0815f8fd4124e71019bb48ebe702`。提取脚本会再次校验摘要。首次图形构建会下载固定版本的 reDroid 镜像。

## 启动桌面

在 Ubuntu 图形会话中执行：

```sh
./desktop.sh
```

鼠标单击对应触摸，拖动对应滑动，按住后放开可长按。右键或 Esc 返回，窗口底部有主屏幕和最近任务按钮。支持英文数字及方向键。窗口通过 ADB 周期性抓取画面，适合基本操作。关闭窗口后，脚本同步数据并关机。

启动器使用 4 个 vCPU 和 4 GiB 内存。应用和设置保存在 `work/desktop/data.qcow2`，该文件依赖同一项目内的 `work/disk2.vdi`。实测重启后仍能读回测试数据。单实例文件锁可避免两个窗口同时写入。默认 ADB 地址为 `127.0.0.1:16555`，可通过 `MUMU_ADB_PORT` 调整。安卓应用使用 QEMU NAT 上网，ADB 监听宿主回环接口。

```sh
./desktop.sh --headless
# 在另一终端
adb -s 127.0.0.1:16555 shell
```

## 验证与范围

- 已在 Ubuntu 的 GTK 窗口验证点击打开 Android 设置、返回主屏幕、重启后读回数据，以及访客网络的地址分配、DNS 解析和 ICMP 通信。
- 渲染使用 ANGLE 和 SwiftShader。声音输出、中文输入法、Windows 版工具栏、游戏键位映射和 GPU 游戏性能均未交付。未验证具体游戏、商店登录和 GMS 的完整功能。实测中 GMS 的域名验证后台任务曾报权限异常。
- 本机曾测试 scrcpy 3.3.4，MuMu 报告有 H.264 编码器，但录制未得到有效视频。当前 GTK 窗口直接读取帧缓冲，运行无需 scrcpy。

## 实现与重建

保留原厂 MuMu 内核、系统盘、Android framework、桌面应用和数据盘模板。在启动时叠加 Android 15 x86_64 图形组件，包括 SurfaceFlinger、软件 Vulkan、EGL 和显示合成器。图形组件取自固定摘要的 reDroid 发布镜像，仅作为文件来源。Linux 侧使用 QEMU/KVM。MuMu 管理服务所需的 INemuInit 回调注册和启动通知由 `graphics/nemuinit.c` 接收，依赖 Windows 宿主的控制操作没有对应实现。

MuMu 引擎为 15.8.15.6064 国际版，实测安装包通过 Authenticode 校验，签名者为 Netease Interactive Entertainment Pte. Ltd.。图形构建使用 linux/amd64 镜像清单 `sha256:58e548d78c4854f032912757dc0782d7a86b9d602ffc10b2f09fb9e86731adf3`。[MuMuPlayer 官方获取渠道](https://www.mumuplayer.com/) · [图形组件来源](https://github.com/remote-android/redroid-doc)

需要重新生成运行文件时，先关闭本项目实例，从项目目录执行：

```sh
./prepare.sh
./graphics/prepare.sh
./desktop.sh
```

基础提取使用 Python 3.11+、QEMU 工具、debugfs、cpio、gzip 和 adb。图形构建还需要 gcc、mkfs.ext4，缺少本地镜像归档时使用 crane 下载。窗口使用系统 Python 3、GTK 3、PyGObject 和 python3-gi-cairo。

早期的 `./boot.sh` 保留为原版图形栈的只读基线实验；该模式只能进入 ADB。日常使用的入口为 `./desktop.sh`。
