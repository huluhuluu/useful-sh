# perf_mode.sh

[perf_mode.sh](./perf_mode.sh) 在 Android 的普通 `adb shell` 中运行前台命令。它短暂低亮度唤醒锁屏，保持系统 Awake，再通过 [面板控制脚本](./perf_mode_panel.sh) 和 [perf_panel.jar](./perf_panel.jar) 关闭物理面板。最后一个命令退出后恢复原来的亮度、自动亮度和 USB 常亮设置，并请求系统睡眠。

适合 USB 供电下的性能测试。脚本不锁频、不更改温控或充电策略，也不解锁手机。部分设备仍会在面板关闭后调整调度参数，实际性能和功耗需要测量。

## 1. 使用条件

- 手机已锁定、熄屏、USB 供电，仅有一块物理显示屏。执行期间请勿触碰、解锁或拔掉 USB。
- 用普通 adb shell 用户执行，UID 为 2000。设备需具备 `flock`、`dumpsys`、`settings`、`input` 和 `app_process`。
- 已在 Android 15 的 Realme GT7 Pro 和 Android 16 的 Redmi K70 Pro 上验证。辅助包依赖系统隐藏接口，其他机型或系统升级后先用短命令核验。

## 2. 部署

仓库附带已编译的 DEX JAR。先检查设备和任务，确认没有其他用户占用或活动会话，再在仓库根目录用 Bash 执行。更新已有安装前先检查旧入口的 `status`。

```bash
adb devices -l
serial='替换为设备序列号'
adb -s "$serial" shell 'id -u; getprop ro.soc.model; ps -A -o PID,USER,ARGS'
```

```bash
(
  set -e
  cd sh/perf-mode
  adb -s "$serial" shell 'mkdir -p /data/local/tmp/bin'
  adb -s "$serial" push perf_mode.sh perf_mode_panel.sh perf_panel.jar /data/local/tmp/bin/
  adb -s "$serial" shell 'cd /data/local/tmp/bin && chmod 700 perf_mode.sh perf_mode_panel.sh && chmod 400 perf_panel.jar && ./perf_mode.sh status'
)
```

三个文件必须在同一目录。只有面板控制脚本可执行时，入口才会自动选用它。缺失该脚本时入口会尝试旧的 `su` 模块接口，标准安装无需该模块。若环境中设置过 `PERF_MODE_CTL`，请先取消该覆盖。

## 3. 运行和查询

在手机的 adb shell 中执行。下例在无活动会话时应依次输出 `off`、`on`、`off`。

```sh
perf=/data/local/tmp/bin/perf_mode.sh
"$perf" status
"$perf" "$perf" status
"$perf" status
```

| 调用 | 行为 |
| --- | --- |
| `"$perf" ./benchmark --label "case 1"` | 临时启用模式，保留当前目录、环境、参数、标准输入输出和前台程序退出码 |
| `"$perf" sh ./run_tests.sh` | 包裹整组前台任务，避免每个测试单独切换 |
| `"$perf" -- COMMAND [ARG ...]` | 允许程序名与保留参数同名 |
| `"$perf" on` / `"$perf" off` | 手动开启或恢复。手动开启后需手动关闭，仍有前台任务时拒绝关闭 |
| `"$perf" status` | 检查会话和当前显示状态 |
| `"$perf" --help` | 输出用法 |

`on` 表示存在本次开机的有效会话，系统 Awake、常亮生效、设备锁定且 SurfaceFlinger 报告面板关闭。`off` 仅表示无会话，不能据此判断设备空闲或频率状态。入口只等待直接子进程。以前台方式运行，避免脚本启动后台任务后立即退出。

控制异常时入口会返回 125。若外部切屏、异常退出或断电导致状态不一致，先确认没有任务运行，再执行 `"$perf" off` 和 `"$perf" status`。恢复失败会在标准错误中报告，业务程序的退出码仍保留。默认会话目录为 `/data/local/tmp/zjh/test/.perf-mode`，同一台设备上的调用者应共用同一状态目录。不要手动清理锁文件或会话记录。

## 4. 重新构建及测试

[PanelPower.java](./PanelPower.java) 可用 JDK 17、Android SDK 36 和 Build Tools 36.0.0 构建。在仓库根目录执行，需已设置 `ANDROID_HOME`。

```bash
(
  set -e
  cd sh/perf-mode
  out=$(mktemp -d)
  api="$ANDROID_HOME/platforms/android-36/android.jar"
  javac -encoding UTF-8 --release 8 -cp "$api" -d "$out" PanelPower.java
  "$ANDROID_HOME/build-tools/36.0.0/d8" --min-api 28 --lib "$api" --output "$out/perf_panel.jar" "$out/PanelPower.class"
  sha256sum "$out/perf_panel.jar" perf_panel.jar
)
```

在 Linux 上用 Python 3 和 `flock` 运行模拟控制器测试，无需连接设备。

```bash
python3 -B -m unittest discover -s sh/perf-mode/tests -p 'test_perf*.py'
```
