# MuMu Android 15 (QEMU/KVM) 稳定性故障定位与修复记录

记录 Ubuntu 26.04 `qemu-system-x86_64` 运行 MuMu Android 15 社区移植版（见 [README.md](../README.md)）在长时运行、框架重启及 `arm64-v8a` 应用翻译场景下的三类稳定性故障背景、只读取证推导过程、可复现诊断判据与非整机重启修复方案。

> [!NOTE]
> **核心结论速览**：三类故障之间存在一条级联放大链——
> 1. **触发源**：调试工具（如 Frida）附着导致 32 位 `zygote_secondary` 在 fork 前无法进入单线程态而 `SIGABRT`，经 `init.zygote64_32.rc` 的 `onrestart restart zygote` 连坐杀死 64 位主 `zygote` 与前台应用；手动执行 `adb shell stop; start` 走同一条框架重启路径。
> 2. **`nemuinit` 桥雪崩**：框架重启时 User 0 已处于 CE 解锁态，`SystemUI` 内的 `NemuVolProvider.onCreate()` 枚举到已安装的第三方应用，因 Android 15 移除了 `AudioSystem.setVolumeForUid` 而落入 `catch` 分支调用 `INemuInit.sendNemuInitCommand`（`code=7`）；最小桩 [graphics/nemuinit.c](../graphics/nemuinit.c) 未放行 `code=7` 直接返回 `-7`（`EX_UNSUPPORTED_OPERATION`），导致 `PERSISTENT` 进程 `SystemUI` 每 ~100ms 崩溃循环并伴随每 ~500ms 启动超时 ANR，打满 AMS 锁并使 `WMShell` 远程过渡器缺位，瘫痪全局 App 启动。
> 3. **合成层 6.3 KB 纯黑屏**：`SystemUI` 崩溃导致 `WindowManager` 卡在 150 秒 `BOOT TIMEOUT: forcing display enabled` 等待期，或 `KeyguardServiceDelegate.showing=true` 锁屏遮挡隐藏全部普通 Task 图层，`SurfaceFlinger` `LayerStack=0` 无可见业务层，`SkiaGLRenderEngine`（ANGLE + SwiftShader）仅输出 `glClear(0,0,0,1)` 黑底，压缩为恒定 **6358 字节**的 `720×1280` 纯黑 PNG。

---

## 一、运行环境背景与故障上下文

### 1. 运行基线与边界

| 维度 | 当前基线 |
| --- | --- |
| 宿主与虚拟化 | Ubuntu 26.04 amd64，`qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 4 -m 4096` |
| 启动与控制通道 | [desktop.sh](../desktop.sh) `--headless`，slirp `hostfwd` `127.0.0.1:16555 -> 客机 5555`，`adb root` 可用，SELinux Permissive |
| 系统 ABI | `x86_64`，`abilist = x86_64,arm64-v8a,x86` |
| 磁盘持久化边界 | `system.vdi`、`disk3.vdi`、[graphics/prepare.sh](../graphics/prepare.sh) 生成的 `work/gfx/vendor.img` 三条 `-drive` 均带 `snapshot=on`（重启还原）；**仅 `work/desktop/data.qcow2`（`/data`）持久** |
| 图形与宿主桥叠加层 | [graphics/mount-graphics.sh](../graphics/mount-graphics.sh) 将 `work/gfx/vendor.img` 作为 `/vendor` 的 overlayfs 上层，并将 reDroid 提取的 AOSP `surfaceflinger` 与自编译 `nemuinit-linux` bind-mount 到 `/system/bin/surfaceflinger` 和 `/system/bin/nemuinit` |

### 2. 三类故障现象

1. **`nemuinit` 桥失效**：运行一段时间后，任何 App 启动均抛 `java.lang.RuntimeException: Unable to get provider com.mumu.audio.db.NemuVolProvider: java.lang.UnsupportedOperationException at android.INemuInit$Stub$Proxy.sendNemuInitCommand`，随后 `com.android.systemui` 崩溃循环，商店、桌面及所有第三方 App 无法启动。`adb shell stop; start` 几乎必现，`am force-stop com.google.android.gms` 后亦有概率触发。
2. **合成层黑屏**：`adb exec-out screencap -p` 恒输出约 6.3 KB 纯黑 PNG，此时 `dumpsys power` 显示 `mWakefulness=Awake`、`dumpsys display` 显示 `mScreenState=ON`，`input` 事件仍可送达；按 `keyevent 3` 回桌面依旧全黑（不同于 `FLAG_SECURE` 连按两次 `keyevent 4` 退出安全窗口即可恢复）。
3. **`arm64` 翻译层下的应用不稳定**：安装 `arm64-v8a` 分包的 App（如 Google One）经 `libnb.so` 运行时，启动几十秒至几分钟内被系统 `Force removing ActivityRecord` 或直接消失，`logcat` 无 `FATAL EXCEPTION`。

---

## 二、排查思路与取证推导过程

```mermaid
flowchart TD
    A["触发源<br/>1. adb shell stop; start<br/>2. 32 位 zygote_secondary 异常退出触发<br/>init.zygote64_32.rc: onrestart restart zygote<br/>3. 运行期内存回收 / GMS 关联服务震荡"] --> B["User 0 已处于 CE 解锁态<br/>(sys.user_unlocked=1)"]
    B --> C["PERSISTENT 进程 com.android.systemui 重启<br/>执行 NemuVolProvider.onCreate()"]
    C --> D["getInstalledApplicationsAsUser(128, 0)<br/>解锁态下返回已安装的第三方 App<br/>(冷启动未解锁时该列表为空，故冷启动不崩)"]
    D --> E["VolControlHelper.setVol() 反射调用<br/>AudioSystem.setVolumeForUid(float, int)"]
    E -->|"Android 15 已移除该方法<br/>抛 NoSuchMethodException"| F["进入 catch 分支回退调用(无 try-catch):<br/>INemuInit.sendNemuInitCommand (code=7)"]
    F --> G["graphics/nemuinit.c 仅放行 code 1/2/3/8<br/>对 code=7 返回 EX_UNSUPPORTED_OPERATION (-7)"]
    G --> H["SystemUI 每 100ms 崩溃循环 + 每 500ms ANR<br/>AMS 锁饱和 + WMShell 远程过渡器缺失"]
    H --> I["故障(1): 桌面 / 商店 / 第三方 App 无法启动"]
    H --> J["WindowManager 卡在 150s BOOT TIMEOUT<br/>或 KeyguardServiceDelegate.showing=true 隐藏普通 Task"]
    J --> K["故障(2): SurfaceFlinger LayerStack=0 无可见层<br/>SkiaGLRenderEngine 输出 6358B 纯黑 PNG"]
    L["ART uffd CMC GC 与 Houdini mprotect/SIGSEGV 竞争<br/>+ 4GB RAM / IDE 8GB Swap / nemu_sys_opt compact_memory"] --> M["故障(3): arm64 进程被 Houdini exit_group 或 LMKD 清理<br/>logcat 无 Java FATAL EXCEPTION"]
```

### 阶段 1：核对挂载拓扑与排除“守护进程挂死”假说

1. 核查 [graphics/prepare.sh](../graphics/prepare.sh) 与 [graphics/mount-graphics.sh](../graphics/mount-graphics.sh)：原厂 `vaddress.ko` 依赖私有虚拟 PCI 设备 `1c87:1074`，QEMU 下无法打开 `/dev/vaddress`，因此系统启动时将 [graphics/nemuinit.c](../graphics/nemuinit.c) 编译生成的 `/gfx/nemuinit-linux` bind-mount 覆盖到 `/system/bin/nemuinit`。
2. 在故障复现态检查客机 `ps -A` 与 `service check nemuinit`：`nemuinit` 与 `surfaceflinger` 均自开机常驻未退出，而 `zygote`/`zygote64`/`system_server` PID 已刷新——证明 `nemuinit` 服务本身并未掉线，问题出在**框架或 `SystemUI` 重启后的某个特定 Binder 调用**。

### 阶段 2：拆解故障 (1) 的悖论（为何冷启动正常、框架重启必崩？）

1. **还原 `INemuInit` 完整事务表**：
   通过客机 `/apex/com.android.art/bin/dexdump` 检查 `/system/framework/framework.jar` 的 `android.INemuInit$Stub` 静态常量，得到全部 13 个事务号：
   - `1`: `sendMessageToHost`、`2`: `setInputMethodCallback`、`3`: `setNemuInitProxyCallback`、`4`: `sendMessageToVbox`、`5`: `callHost`、`6`: `sendInputText`、**`7`: `sendNemuInitCommand`**、`8`: `restartUnhandledProxyOperations`、`9`: `getMuMuConfigsFd`、`10`: `getProp`、`11`: `setProp`、`12`: `freezeApp`、`13`: `unFreezeApp`。
   - 对照原厂 `nemuinit` 反汇编，原厂将 `code=7` 作为客机内命令/回调分发器处理并恒返回 `Status::ok()`；而 [graphics/nemuinit.c](../graphics/nemuinit.c) 只放行了 `1, 2, 3, 8`，对 `code=7` 直接返回 `AStatus_fromExceptionCode(-7)`（`EX_UNSUPPORTED_OPERATION`）。
2. **定位 `NemuVolProvider` 冷热启动差异**：
   - `dumpsys package providers` 显示 `com.mumu.audio.db.NemuVolProvider` 属于 `com.android.systemui`（`PERSISTENT | DIRECT_BOOT_AWARE`）。
   - 反编译 `NemuVolProvider.onCreate()` 与 `VolControlHelper.setVol()` 发现：`onCreate()` 调用 `pm.getInstalledApplicationsAsUser(128 /* GET_META_DATA */, userId)`（**未传 `MATCH_DIRECT_BOOT_UNAWARE`**），滤除系统应用后对每个第三方应用调用 `setVol()`。
   - **冷启动过关机制**：`SystemUI` 因 `directBootAware=true` 在 User 0 解锁前拉起，此时 PMS 对不含 `MATCH_DIRECT_BOOT_UNAWARE` 的查询仅返回 `directBootAware` 系统包，第三方应用列表为空，`setVol()` 0 次执行；未装任何第三方包的空盘同样 0 次执行。
   - **运行态重启必崩机制**：User 0 解锁后，`vold` CE 密钥常驻内核（`stop; start` 不会重锁）。一旦 `SystemUI` 重启，`getInstalledApplicationsAsUser(128, 0)` 返回已安装的第三方包并执行 `setVol()`：先反射寻找 `AudioSystem.setVolumeForUid(float, int)`（Android 15 `framework.jar` 已无此方法），抛 `NoSuchMethodException` 落入 `catch`，回退执行未加异常捕获的 `sendNemuInitCommand("audio_app_volume", ...)`（`code=7`），触发未捕获的 `UnsupportedOperationException`。
3. **全局瘫痪传导**：`SystemUI` 带 `PERSISTENT` 标志，在 `installProvider` 阶段崩溃引发 AMS ~100ms 间隔重拉与 ~500ms 间隔 `failed to complete startup` ANR 风暴，打满 AMS 锁并使 `WMShell` 远程窗口过渡控制器失联，阻塞所有 App 启动。

### 阶段 3：证伪 `libGraphicsStream.so` 假说并定位 6.3 KB 黑屏机制

1. **内存映射核实**：检查 `/proc/$(pidof surfaceflinger)/maps` 与 64 位桌面进程 `maps`，确认渲染链为 `libEGL_angle.so` → `vulkan.pastel.so`（SwiftShader）+ `gralloc.redroid.so`（ashmem）+ `hwcomposer.redroid.so`，**未加载原厂 `libGraphicsStream.so`**。
   - 同时发现两处叠加层漏项：[graphics/prepare.sh](../graphics/prepare.sh) 未覆盖 **32 位** `/vendor/lib/egl/libEGL_kona.so` 与 `/vendor/lib/hw/gralloc.kona.so`（导致 32 位渲染进程在 `eglInitialize` 触发 `SIGSEGV`），且仅放置了 `mapper@2.0-impl-2.1.so` 而漏盖了下层原厂 `/vendor/lib64/hw/android.hardware.graphics.mapper@2.0-impl.so`。
2. **像素极值检验**：对历史黑屏样本进行 RGBA 极值读取，体积恒为 **6358 字节**，尺寸 `720×1280`，像素极值 `((0, 0), (0, 0), (0, 0), (255, 255))`——对应 `SurfaceFlinger::renderScreenImpl` 无可见图层时 `glClear(0,0,0,1)` 的纯黑不透明底色。
3. **窗口状态还原**：实时 `logcat` 与 `dumpsys window policy` 证实，`SystemUI` 崩溃后，`WindowManager` 一方面卡在长达 **150 秒**的 `BOOT TIMEOUT: forcing display enabled` 等待期，另一方面 `KeyguardServiceDelegate` 保持 `showing=true, occluded=false` 锁屏遮挡判定（而绘制锁屏的 `SystemUI` 已死），导致 `LayerStack=0` 下所有普通应用及 Launcher Task 均被隐藏；按 `keyevent 3` 仅改变焦点而不解除锁屏遮挡或中断的过渡 Leash，故持续输出 6358B 黑屏。

### 阶段 4：还原 `arm64` 应用静默消失与翻译层边界

1. **取证规避事项**：客机内置 `toybox grep` 调用 bionic `regexec` 处理多分支长正则时存在 `SEGV_ACCERR` 越界 bug，多关键词过滤需通过管道放到宿主机执行。
2. **Tombstone 现场还原级联杀进程**：检查 `/data/tombstones` 与 `/data/system/dropbox` 发现，当开启动态注入工具（如 `frida-server`）时，32 位 `zygote_secondary` 每 210~625 秒在 fork 前因注入线程驻留而触发 `Abort message: 'Failed to reach single-threaded state: wait_time = 4262'` `SIGABRT`；`/system/etc/init/hw/init.zygote64_32.rc` 配置了 `onrestart restart zygote`，连带 `SIGKILL` 终止 64 位主 `zygote` 及所有应用（无 Java 异常日志），并级联诱发故障 (1) 与 (2)。
3. **Native Bridge 与 Android 15 ART 兼容边界**：
   - **信号接管机制**：`/system/lib64/libnb.so` 加载 `/system/lib64/libhoudini.so`（`15.0.0.Netease_com3.0`）。Houdini 接管进程内 `SIGSEGV/SIGILL` 实现自修改代码（SMC）页跟踪，遇到不可恢复翻译故障或内存池耗尽（`Memory pool slot is used up!`）时直接调 `exit_group`，故 `logcat` 不打 Java `FATAL EXCEPTION`，仅见 `Force removing ActivityRecord`。
   - **`userfaultfd` CMC GC 冲突**：镜像默认开启 `ro.dalvik.vm.isa.arm64=x86_64` 与 `ro.dalvik.vm.enable_uffd_gc=true`。Java 代码由原生 `x86_64` ART 执行，JNI `.so` 由同进程 `libhoudini.so` 翻译；启动几十秒后后台 `userfaultfd` 并发压缩 GC 搬移堆页，易与 Houdini 的 `mprotect` 页保护钩子及 JNI 临界区指针发生竞态。
   - **内存、IDE Swap 与 Freezer 挤压**：4 GiB 客机内存下，`disk3.vdi`（模拟 `ide-hd` + `snapshot=on`）上的 `/dev/block/sdb2` 启用了 8 GiB Swap，且 `nemu_sys_opt` 周期写 `/proc/sys/vm/compact_memory`；单个 `arm64` 应用叠加 `dalvik.vm.heapgrowthlimit=192m`、SwiftShader JIT、Houdini 缓存及内嵌 `x86_64` `TrichromeWebView`（135 MB），极易触发 LMKD 回收、IDE I/O 阻塞或 Android 15 `use_freezer=true` 冻结异常清理。此外镜像已注释 32 位 ARM `houdini`，不支持 `armeabi-v7a` 子进程。

---

## 三、诊断命令、判据与修复方案

### 1. `nemuinit` 桥失效

#### 诊断命令与判据

```sh
# 核实挂载与服务状态
adb -s 127.0.0.1:16555 shell '
  service check nemuinit
  ps -A -o PID,ETIME,ARGS | grep "[n]emuinit"
  grep "/system/bin/nemuinit" /proc/1/mountinfo
'

# 对照调用 code=1 与 code=7
adb -s 127.0.0.1:16555 shell '
  service call nemuinit 1 s16 "ping" s16 "{}"
  service call nemuinit 7 s16 "audio_app_volume" s16 "10000=1.0"
'
```

- **判据**：`code=1` 返回 `Parcel(00000000 ...)`，**`code=7` 返回 `Parcel(fffffff9 ...)`**（`-7` = `EX_UNSUPPORTED_OPERATION`），且 `pm list packages -3` 非空、`sys.user_unlocked=1`。

#### 修复方案

- **运行态即时恢复（无需重启虚拟机，持久化于 `data.qcow2`）**：
  `NemuVolProvider` 增删改查均为空实现，直接禁用该组件：
  ```sh
  adb -s 127.0.0.1:16555 shell '
    pm disable --user 0 com.android.systemui/com.mumu.audio.db.NemuVolProvider
    killall com.android.systemui 2>/dev/null || true
  '
  ```
- **源码级修复 [graphics/nemuinit.c](../graphics/nemuinit.c)（匹配全部 13 个事务的返回类型，支持在线热替换）**：
  ```c
  extern int AParcel_writeString(AParcel *, const char *, int32_t);
  extern int AParcel_writeInt32(AParcel *, int32_t);
  extern int AParcel_writeBool(AParcel *, _Bool);

  static int transact(AIBinder *self, uint32_t code, const AParcel *in, AParcel *out) {
      (void)self;
      AStatus *status = AStatus_newOk();
      if (code == 2 || code == 3) {
          AIBinder *next = 0;
          int result = AParcel_readStrongBinder(in, &next);
          if (result) { AStatus_delete(status); return result; }
          AIBinder **slot = &callbacks[code - 2];
          if (*slot) AIBinder_decStrong(*slot);
          *slot = next;
      } else if (code == 1 || code == 4 || code == 6 || code == 7 || code == 8) {
          /* void 返回 */
      } else if (code == 5 || code == 10 || code == 11) {
          /* String 返回：callHost / getProp / setProp */
          int r = AParcel_writeStatusHeader(out, status);
          AStatus_delete(status);
          return r ? r : AParcel_writeString(out, "", 0);
      } else if (code == 9) {
          /* ParcelFileDescriptor 返回：getMuMuConfigsFd -> null typed object */
          int r = AParcel_writeStatusHeader(out, status);
          AStatus_delete(status);
          return r ? r : AParcel_writeInt32(out, 0);
      } else if (code == 12 || code == 13) {
          /* boolean 返回：freezeApp / unFreezeApp */
          int r = AParcel_writeStatusHeader(out, status);
          AStatus_delete(status);
          return r ? r : AParcel_writeBool(out, 0);
      } else {
          AStatus_delete(status);
          status = AStatus_fromExceptionCode(-7);
      }
      int result = AParcel_writeStatusHeader(out, status);
      AStatus_delete(status);
      return result;
  }
  ```
  编译后可通过 `adb push` 至 `/data/local/tmp/nemuinit-linux` 并执行 `umount /system/bin/nemuinit; mount --bind /data/local/tmp/nemuinit-linux /system/bin/nemuinit && setprop ctl.restart nemuinit` 在线热替换；下次关机后运行 `./graphics/prepare.sh` 固化进 `work/gfx/vendor.img`。

---

### 2. 合成层黑屏（6.3 KB 纯黑 PNG）

#### 诊断命令与判据

```sh
adb -s 127.0.0.1:16555 shell '
  echo "=== [A] Composition List ==="
  dumpsys SurfaceFlinger | awk "/Composition list/,/Layer Hierarchy/"
  echo "=== [B] SF Power & Composition Mode ==="
  dumpsys SurfaceFlinger | grep -E "powerMode=|usesDeviceComposition=|usesClientComposition="
  echo "=== [C] WM Keyguard & Boot Enable ==="
  dumpsys window policy | grep -E "showing=|occluded=|mSystemBooted=|screenState="
  logcat -d | grep -E "BOOT TIMEOUT: forcing display enabled|BLASTSyncEngine|RenderEngine" | tail -n 20
'
```

- **判据 1（锁屏遮挡/过渡中断空图层）**：`[A]` 无可见业务图层，且 `[C]` 显示 `showing=true, occluded=false` 或处于 `BOOT TIMEOUT: forcing display enabled` 前。
- **判据 2（SF 功率态失步）**：`dumpsys display` 为 `ON`，但 `[B]` 显示 `powerMode=Off`。
- **判据 3（`RenderEngine` 合成失效）**：`[A]` 有可见图层且 `buffer` 非 0，但 `screencap -p | wc -c` 仍恒为 `6358`。

#### 修复方案

- **第一级：无损解除遮挡与重排窗口树（针对判据 1 / 2，保留当前应用）**：
  ```sh
  adb -s 127.0.0.1:16555 shell '
    wm dismiss-keyguard
    input keyevent 224
    settings put global window_animation_scale 0
    settings put global transition_animation_scale 0
    settings put global animator_duration_scale 0
    wm size reset
    service call SurfaceFlinger 1008 i32 1
    sleep 1
    service call SurfaceFlinger 1008 i32 0
    input keyevent 3
  '
  ```
- **第二级：图形合成服务链热重启（针对判据 3，完成故障 1 止血后执行，无需重启 QEMU）**：
  ```sh
  adb -s 127.0.0.1:16555 shell '
    setprop ctl.restart vendor.gralloc-2-0
    setprop ctl.restart vendor.hwcomposer-2-1
    setprop ctl.restart surfaceflinger
  '
  ```
- **离线加固 [graphics/prepare.sh](../graphics/prepare.sh)**：补建 `ln -s android.hardware.graphics.mapper@2.0-impl-2.1.so vendor/lib64/hw/android.hardware.graphics.mapper@2.0-impl.so`，并从 `root.tar` 同步提取 32 位 ANGLE 与 `gralloc.redroid.so` 覆盖 `vendor/lib/` 下的原厂 `kona` 库。

---

### 3. `arm64` 翻译层下的应用不稳定

#### 诊断命令与判据

```sh
# 查询 AMS 持久化的真实退出原因
adb -s 127.0.0.1:16555 shell dumpsys activity exit-info com.google.android.apps.subscriptions.red

# 在宿主机侧过滤 events 与信号日志
adb -s 127.0.0.1:16555 logcat -b events -b main -b crash | \
  grep -E "am_proc_died|am_kill|am_lowmemory|Force removing|houdini|lmkd|zygote"

# 检查是否伴随 zygote_secondary 级联重启
adb -s 127.0.0.1:16555 shell 'ls -lt /data/tombstones/ | head -n 8; ls -lt /data/system/dropbox/ | head -n 8'
```

- **判据**：
  - 同刻出现 32 位 `zygote` tombstone 与 `SYSTEM_RESTART` → **调试器注入致 `zygote_secondary` 超时自杀并连坐主 `zygote`**。
  - 无 `SYSTEM_RESTART` 且 `exit-info` 为 `APP CRASH(NATIVE)` / `SIGNALED` / `EXIT_SELF` → **ART `uffd` GC 与 Houdini 页保护冲突或翻译内存池耗尽**。
  - `exit-info` 为 `LOW_MEMORY` / `OTHER KILLS BY SYSTEM` → **内存不足、IDE Swap 阻塞或 Freezer 误杀**。

#### 稳定性配置项

1. **宿主机 [desktop.sh](../desktop.sh) QEMU 参数**：
   ```sh
   -cpu host,-avx512f,-pku,-cet -smp cores=4,threads=1,sockets=1 -m 8192
   ```
   扩容内存至 8 GiB，屏蔽 `-avx512f,-pku,-cet` 扩展寄存器态以兼容 `libhoudini.so` 信号栈恢复，固定单线程核拓扑减少弱序竞态。
2. **客机运行态与持久化调优**：
   ```sh
   adb -s 127.0.0.1:16555 shell '
     # 完整 AOT 预编译目标 arm64 包为 x86_64 机器码，消除运行期 JIT 与 Houdini 双重动态编译竞争
     cmd package compile -m everything -f com.google.android.apps.subscriptions.red

     # 禁用 Cached App Freezer 与虚幻进程上限（持久化于 data.qcow2）
     settings put global cached_apps_freezer disabled
     device_config put activity_manager_native_boot use_freezer false
     device_config put activity_manager max_phantom_processes 2147483647
     device_config set_sync_disabled_for_tests persistent

     # 停用强制内存规整守护进程并卸载低速模拟 IDE Swap
     stop nemu_sys_opt
     stop nemufreepfn
     swapoff /dev/block/sdb2 2>/dev/null || true
   '
   ```
3. **镜像叠加层固化项**：
   - 在 `vendor/build.prop` 调大 `dalvik.vm.heapgrowthlimit=384m`；
   - 在 `init.zygote64.rc` 的 `app_process64` 参数追加 `-XX:CollectorType=CC`（或启动前覆盖 `ro.dalvik.vm.enable_uffd_gc=false`）切回传统并发拷贝 GC；
   - 在 `linux-kona.rc` 移除 `swapon_all` 与 `start nemu_sys_opt`；
   - 动态注入调试时避免全局附着 `zygote_secondary`，或在 initrd 中移除 `init.zygote64_32.rc` 的 `onrestart restart zygote`。
