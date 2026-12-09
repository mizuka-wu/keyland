# spikes/ — R2（内建 Apple 容器栈）可行性冒烟

结论写在 `../docs/RESEARCH.md` §13。这里只放怎么复现。

## 1. vzboot：证明「普通 SwiftPM 可执行文件」能起 Linux VM

```sh
swift build --package-path vzboot
BIN=$(swift build --package-path vzboot --show-bin-path)/vzboot
codesign -f -s - --entitlements vz.entitlements "$BIN"     # 关键：不带 entitlement 会在 validate() 就失败
VZBOOT_NET=1 VZBOOT_SEND='/bin/busybox modprobe virtio_net; /bin/busybox ifconfig eth0 192.168.64.6 netmask 255.255.255.0 up; /bin/busybox route add default gw 192.168.64.1; /bin/busybox ping -c 2 1.1.1.1' \
  "$BIN" --kernel artifacts/Image --initrd artifacts/initramfs-virt \
         --cmd "console=hvc0 rdinit=/bin/sh" --wait 30
```

- `--kernel` 必须是 raw arm64 `Image`（offset 0x38 是 `ARMd`）。
- `--initrd` 是 gzip cpio（Alpine netboot 的 `initramfs-virt` 即可）。
- `VZBOOT_SEND` 在启动 6s 后把字符串写进 guest 控制台（stdin），用来验证宿主↔guest 双向通道。
- guest 控制台同时写到 `guest-console.log`（在运行目录）。

## 2. artifacts/（下载物，不要提交）

| 文件 | 来源 | 说明 |
|---|---|---|
| `vmlinuz-virt` | `https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/aarch64/netboot/vmlinuz-virt` | Alpine 的 EFI zboot（PE + `zimg`），VZ 不接受 |
| `Image` | 由 `vmlinuz-virt` 提取：`dd if=vmlinuz-virt bs=1 skip=52152 \| gzip -dc > Image` | 34734080 字节 raw arm64 Image，Alpine 6.12.115-0-virt；与 `initramfs-virt` 的模块版本一致 |
| `initramfs-virt` | 同目录 netboot | 8922335 字节 gzip cpio，含 `/bin/busybox` 与 `/lib/modules/6.12.115-0-virt` |

`skip=52152` 是这份镜像里 gzip 流的起始偏移（`grep -abo` 用 perl 找 `\x1f\x8b\x08`），换 Alpine 版本要重新找。

Alpine CDN 很慢（~45 KB/s），`curl -C -` 断点续传跑了几轮才拿全。

## 3. 已知坑

- `com.apple.security.virtualization`：缺它 `config.validate()` 直接抛 `VZErrorDomain code=2`；本机 ad-hoc 签名带该 entitlement 就能跑。
- 串口附件必须**两条管道**（宿主→guest 一条、guest→宿主一条）。用同一根管道的两端会自回环。
- `rdinit=/bin/sh` 绕过了 Alpine 的 `/init`，所以不会自动 `modprobe virtio_net`；手动加载后 NAT 出网正常。
- init 退出会触发 `Kernel panic - not syncing: Attempted to kill init!` —— 预期内，不是失败。
- macOS 27 SDK 把 `VZLinuxBootArguments`/`VZLinuxBootConfiguration`/`memorySizeAlignment` 换成了 `VZLinuxBootLoader`（`commandLine`/`initialRamdiskURL`）+ `config.bootLoader/entropyDevices/networkDevices/platform`，类属性变 `minimumAllowedCPUCount`/`minimumAllowedMemorySize`。

## 4. 其它 spike 的执行方式（结论见 `../docs/RESEARCH.md` §18–§21）

| 目录 | 跑法 | 结论 |
|---|---|---|
| `r1/` | `up.sh` → `bootstrap.sh` →（收尾 `down.sh`） | R1（复用已装引擎）全通：18.6 s 冷启、无头 bootstrap、CLI 零改造读写；~0.98 GiB / 3.3 GB |
| `r2-lib/` | `swift build && ./.build/debug/r2lib` | `apple/containerization` 0.59.0 在 Swift 6.4 / SDK 27 上编译+链接+运行通过 |
| `s4/` | `flow.sh first` 然后 `flow.sh restart` | KEK 进钥匙串 + `--env-file /dev/stdin` 注 env 全通；重启后不需要重新 bootstrap。`swift build` 之后**不要再改源码**，否则 cdhash 变 → 读钥匙串会弹授权框（详见 §19） |
| `s5/` | `backup.sh` 然后 `restore.sh` | 备份→age→iCloud Drive→删库→恢复闭环通过（密钥与时间戳一致）；备份件写在 `~/Library/Mobile Documents/com~apple~CloudDocs/InfShellSpike/`，测完我删掉了 |

`s4/` 与 `s5/` 共用一个实例（`infshell-s4-*`，端口 18081，数据在 `s4/data`）。要彻底重来：删 `s4/data` 与 `s4/state`，再去「钥匙串访问」删 `com.infshell.spike*` 条目。
