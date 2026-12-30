# Troubleshooting / 常见问题

## Cannot connect over SSH

Run `ssh -o BatchMode=yes <alias> true` in Terminal. Fix the SSH error there first:
confirm the host fingerprint, unlock encrypted keys in ssh-agent, check the
configured port and jump host, and ensure that the remote user can log in
without an interactive password prompt. Do not disable host-key verification
to make a warning disappear; verify a changed fingerprint with the server owner.

连接失败时，先在终端确认相同 SSH 别名能免交互登录。检查指纹、密钥、端口与跳板机。
不要通过关闭主机密钥验证来忽略身份变化。

## No GPU information

Run `nvidia-smi` as the same remote user. Check the NVIDIA driver and permissions.
ServerKiln currently supports NVIDIA GPU metrics on Linux. CPU-only servers
are supported; AMD GPU metrics are not. Process details may be limited by
`/proc` permissions or containers.

没有 GPU 信息时，先用相同账号运行 `nvidia-smi`。容器或 `/proc` 权限限制可能影响
任务详情。没有 NVIDIA GPU 的服务器仍可显示 CPU、内存等指标。

## GPU fault / 显卡故障

If a metric from `nvidia-smi` says `GPU requires reset`, the panel replaces
that GPU's bars with a white exclamation mark on red. Expand the server
to see the GPU index and the driver's reset warning in the
[red **GPU fault** row](screenshots/en/gpu-fault-dark.png).
Its utilization is excluded from history averages. Other GPUs can
still be busy, but the server cannot report idle while the warning persists.
`[N/A]` alone does not trigger this warning. ServerKiln never resets a GPU.

当 `nvidia-smi` 在指标中报告 `GPU requires reset` 时，面板会用红底白色感叹号标出
对应的 GPU。展开后，[红色警示条](screenshots/zh/gpu-fault-light.png)
会显示卡号、“显卡故障”和“驱动要求重置”，
暂时隐藏该卡的显存、利用率、温度和功耗。
历史平均利用率会跳过该卡。
其他卡仍可显示忙碌，警告解除前整机不会报告空闲。单独的 `[N/A]` 不会触发
此警告。ServerKiln 不会执行重置。

**Settings → Notifications → GPU faults and recovery** is on by default.
The Mac sends one notification per server for changes in the same poll,
including faults found on the first poll after launch. A warning repeats only
after the same GPU reports readable utilization or temperature without a reset
warning. A missing GPU or failed poll cannot confirm recovery. These alerts
respect per-server mute and bypass the activity debounce setting.

**设置 → 通知 → 显卡故障与恢复** 默认开启。Mac 会在采到变化时立即提醒，
同一服务器同轮变化合并为一条。启动后首次采到的故障也会提醒，持续故障不重复。
同一张卡不再报告需重置且利用率或温度可读时，才会提醒恢复。采集失败或卡暂时
消失不算恢复。提醒遵循单台服务器的静音设置，不受忙闲防抖次数影响。

## No notifications or delayed changes

Enable notifications for ServerKiln in macOS System Settings, check Focus mode,
the in-app switches and per-server mute. Polling, debounce and sleep affect
when a state change is seen. Running with `swift run` does not provide system
notifications; use an app bundle. A retained allocation can keep a GPU marked
busy after useful computation ends; adjust the VRAM threshold if appropriate.

检查系统通知权限、专注模式、应用内开关和单机静音。采集间隔、防抖、休眠都会影响
提醒时间。任务保留显存时可能继续显示忙碌，按需调整显存阈值。

## iCloud is unavailable

Ad-hoc builds intentionally cannot access the official iCloud container. Use
the official signed release, sign in to iCloud and enable iCloud Keychain for
direct companion access. Check the account message in Mac Settings. Direct
access needs the iPhone to reach the endpoint independently; a Mac-only VPN or
SSH proxy does not automatically become available on the phone.

ad-hoc 自编译版无法访问官方 iCloud 容器。请使用官方签名版并检查同一 iCloud 账号及
钥匙串设置。手机直连仍需自己的网络可达性，Mac 上的 VPN／代理不会自动共享。

## macOS refuses to open the download

Download again from the official GitHub Release and compare its checksum.
Official artifacts are signed and notarized. Do not disable Gatekeeper globally.
Local source builds are signed ad hoc and are distinct from official downloads.
If a verified official download still fails, report the macOS version and exact
message without including private logs.

## History has gaps

History records observations, not continuous server telemetry. Sleep, disconnection,
quitting the app and retention expiry can leave gaps. No server-side history
daemon is installed to fill those gaps later.

历史记录来自实际采样。休眠、断连、退出应用和保留期到期会造成空缺，服务器没有
额外历史守护进程来补齐缺失区间。
