# MSYS 私有 Tk/Xft 字体运行时

这个仓库只解决一件事：为 AArch64 Debian 11 上的 Tk 构建一份隔离的
Tcl/Tk 9.0.3 Xft 运行时，让中文不再落到 X11 core-font 位图路径。它不安装
系统包，不依赖 systemd 或 D-Bus，不修改 `/opt/msys/current`，也不会自动切换
正在运行的 MSYS。

实际渲染链如下：

```text
Tk 控件
  -> Xft（X11 轮廓字体接口）
  -> Fontconfig（字体发现、匹配、中文回退）
  -> FreeType（字形栅格化、抗锯齿、hinting）
  -> XRender/X11（透明度混合并送到 HDMI/SPI 输出）
```

常见框架最终也使用相近的基础部件：Qt 通常是
Fontconfig/FreeType/HarfBuzz，Electron 是 Chromium 的
Skia/Fontconfig/HarfBuzz，GTK 常见 Pango/HarfBuzz/FreeType。HarfBuzz 和
Pango 主要解决阿拉伯文、印度文字等复杂塑形；普通中英文 Tk 界面先使用 Xft
即可，暂不为它们增加额外常驻进程。

## 一条命令构建并验收

在 WSL 里进入仓库后执行：

```sh
cd /mnt/g/Code/MsYs/msys-tk-xft-runtime
./scripts/install-target.sh root@192.168.1.215
```

这一个公开入口依次完成：

1. 按 `sources.lock` 下载并核对 6 个输入的大小和 SHA-256；
2. 只上传锁文件、内部构建/指针脚本和锁定缓存；
3. 在 `/opt/msys-dev/tk-xft-runtime` 内构建完整、非硬链接的私有 Python
   候选；
4. 调用维护中的 `msys-tools font-doctor` 一次，检查真实 Tk 控件、中文字宽及
   进程映射的 Xft/Fontconfig/FreeType；
5. 写入 `font-doctor.ok` 成功标记，然后停在“已验证但未激活”状态。

若编译已完成但 doctor 因显示会话暂时不可用而失败，再执行同一条命令会复用
候选并只重跑 doctor，不会再次编译。

默认候选 ID 由锁文件和构建脚本的哈希生成，命令结束时会打印路径，例如：

```text
/opt/msys-dev/tk-xft-runtime/candidates/tk9.0.3-xft-0123456789ab
```

如需保留多个实验，可显式指定短 ID：

```sh
./scripts/install-target.sh stage root@192.168.1.215 tk9-xft-test2
```

构建失败后可用同一个 ID 续编：

```sh
MSYS_TK_XFT_CANDIDATE_ID=tk9-xft-test2 \
MSYS_TK_XFT_RESUME=1 \
./scripts/install-target.sh root@192.168.1.215
```

脚本默认复用 `~/.ssh/msys-dev-ed25519` 和 SSH ControlMaster，不会反复要求
密码。常用覆盖项是：

```text
MSYS_SSH_IDENTITY          专用 SSH 私钥
CACHE_DIR                  工作站下载缓存
MSYS_SKIP_CACHE_UPLOAD=1   复用目标机上已通过锁校验的缓存
MSYS_TK_XFT_JOBS=1..16     目标机编译并行度，默认 2
MSYS_TK_XFT_DISPLAY=:24    活动显示无法自动发现时显式指定
MSYS_TK_XFT_FONT_FAMILY    验收字体，默认 Noto Sans CJK SC
```

## 显式切换和回退

只有用户明确执行下列命令才会改变这个实验仓自己的指针：

```sh
./scripts/install-target.sh activate root@192.168.1.215 tk9-xft-test2
./scripts/install-target.sh rollback root@192.168.1.215
```

稳定入口是：

```text
/opt/msys-dev/tk-xft-runtime/current
/opt/msys-dev/tk-xft-runtime/previous
```

两者都通过同一个 `state/active` generation 解析；一次原子 rename 同时切换
`current` 和 `previous`，不会出现新 current 搭配旧 previous 的中间状态。
指针工具还会拒绝没有 `font-doctor.ok` 验收标记的候选。
这些指针仅在实验目录内，既不是 `/opt/msys/current`，也不会自动重启应用。

## 为什么“装了中文字体”仍可能很糊

字体文件只是输入，清晰度还取决于整条渲染链：

- Tk 若未启用 Xft，会退回 X11 位图字体；字体家族名看似正确也不能证明启用了
  抗锯齿。
- Fontconfig 决定实际字形和中文回退；建议使用覆盖完整的 Noto Sans CJK SC
  或思源黑体，不能用拉伸后的 Latin 字体假装中文字体。
- FreeType 负责 hinting 和灰度/次像素抗锯齿。320×480 SPI 屏的 RGB 顺序、旋转
  和缩放经常不稳定，优先灰度抗锯齿；确认像素排列后才启用 RGB/BGR 次像素。
- UI 使用 Tk 的负字号（例如 `size=-16`）可直接约定像素，避免 X11 DPI、
  Fontconfig DPI 和屏幕物理 DPI 不一致导致二次缩放。
- SPI 输出应按 dirty rectangle 更新，但不能对文字层做低质量缩放或有损压缩；
  整数比例、正确像素格式和不重复缩放通常比盲目增加 hinting 更重要。

本构建保留必要的 ABI、SONAME、未解析符号、RPATH/RUNPATH、宿主字体库哈希和
inode 隔离检查。它仍是私有候选，不是可直接复制进正式 System Release 的两个
`.so` 补丁；正式发布应把 CPython、`_tkinter`、Tcl 和 Tk 作为一个锁定、带哈希的
完整运行时共同构建和交付。

## 本地检查

本轮静态和临时目录测试不连接设备：

```sh
python3 -m unittest discover -s tests -v
sh -n scripts/install-target.sh
sh -n scripts/build-target.sh
sh -n scripts/pointer-target.sh
```
