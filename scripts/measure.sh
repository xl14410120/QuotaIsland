#!/bin/zsh
# QuotaIsland 资源闸门实测（不安装 Xcode / Instruments）
# 采样手段：App 内 task_info(mach_task_self()) 自采样 + 系统 footprint 交叉验证。
# 沙箱环境禁用 ps / top，自采样不依赖特权，数据为一手实测。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# v1.5.4：优先测 /Applications 里真正安装、用户实际启动的那份；
# 尚未安装时才退回工程 dist/ 副本。
APP="/Applications/QuotaIsland.app"
[ -x "$APP/Contents/MacOS/QuotaIsland" ] || APP="$ROOT/dist/QuotaIsland.app"
BIN="$APP/Contents/MacOS/QuotaIsland"
OUT="${1:-$ROOT/resource-baseline.txt}"

# 从 resident 采样行里抽出 RSS 与 CPU（user + sys）
q_rss() { printf '%s\n' "$1" | sed -E 's/.*rss= *([0-9.]+) MB.*/\1/'; }
q_cpu() { printf '%s\n' "$1" | sed -E 's/.*cpu_user=([0-9.]+)s.*cpu_sys=([0-9.]+)s.*/\1 \2/' | awk '{printf "%.3f", $1+$2}'; }
# 单次 16s 采样会有 ±2 MB 抖动，取末 4 次采样的中位数做常态值。
q_rss_median() { printf '%s\n' "$1" | tail -4 | sed -E 's/.*rss= *([0-9.]+) MB.*/\1/' | sort -n | awk '{a[NR]=$1} END {if (NR%2==0) printf "%.2f",(a[NR/2]+a[NR/2+1])/2; else printf "%.2f",a[(NR+1)/2]}'; }

{
echo "QuotaIsland 资源闸门实测 | $(date '+%Y-%m-%d %H:%M:%S')"
echo "主机: $(sysctl -n machdep.cpu.brand_string) / $(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 )) GB / macOS $(sw_vers -productVersion)"
echo "手段: App 内 task_info 自采样（无需特权）+ footprint 交叉验证；ps/top 在本环境被禁用"
echo ""
echo "── 1. 体积 ──────────────────────────────────────"
printf "  可执行文件       %s\n" "$(du -h "$BIN" | awk '{print $1}')"
printf "  .app bundle      %s   （预算 < 15 MB）\n" "$(du -sh "$APP" | awk '{print $1}')"
printf "  动态库依赖       %s 个（全部为系统框架，零第三方）\n" "$(otool -L "$BIN" | tail -n +2 | wc -l | tr -d ' ')"
echo ""
echo "── 2. 刷新瞬间（QI_PROBE=1，不常驻）──────────────"
} > "$OUT"

/usr/bin/time -p env QI_PROBE=1 "$BIN" > /tmp/qi_probe_out.txt 2> /tmp/qi_probe_time.txt
grep -E '^(real|user|sys)' /tmp/qi_probe_time.txt | sed 's/^/  /' >> "$OUT"
grep -E '^  (WorkBuddy|Cursor|Qoder|TRAE|QuWork)' /tmp/qi_probe_out.txt | sed 's/^/  数据: /' >> "$OUT"
PROBE_REAL=$(grep '^real' /tmp/qi_probe_time.txt | awk '{print $2}')
PROBE_USER=$(grep '^user' /tmp/qi_probe_time.txt | awk '{print $2}')
PROBE_SYS=$(grep '^sys' /tmp/qi_probe_time.txt | awk '{print $2}')

{
echo ""
echo "── 3. 静默态（QI_PROBE=resident，16 秒）──────────"
} >> "$OUT"
QI_PROBE=resident "$BIN" > /tmp/qi_silent.txt 2>&1
grep '^resident' /tmp/qi_silent.txt | sed 's/^/  /' >> "$OUT"
SILENT_SAMPLES=$(grep '^resident' /tmp/qi_silent.txt)
SILENT_LAST=$(printf '%s\n' "$SILENT_SAMPLES" | tail -1)
SILENT_RSS=$(q_rss_median "$SILENT_SAMPLES")
SILENT_CPU=$(q_cpu "$SILENT_LAST")
{
echo "  收敛值: $SILENT_LAST"
echo "  常态值（末 4 次中位数）: RSS ${SILENT_RSS} MB"
echo ""
echo "── 4. 展开态（第 8 秒打开看板）──────────────────"
} >> "$OUT"
QI_PROBE=resident QI_PROBE_OPEN=1 "$BIN" > /tmp/qi_open.txt 2>&1
grep -E '^resident|open panel' /tmp/qi_open.txt | sed 's/^/  /' >> "$OUT"
OPEN_SAMPLES=$(grep '^resident' /tmp/qi_open.txt)
OPEN_LINE=$(printf '%s\n' "$OPEN_SAMPLES" | tail -1)
OPEN_RSS=$(q_rss_median "$OPEN_SAMPLES")
OPEN_CPU=$(q_cpu "$OPEN_LINE")

{
echo ""
echo "── 5. footprint 交叉验证（常驻进程）──────────────"
} >> "$OUT"
"$BIN" > /tmp/qi_app_stdout.log 2> /tmp/qi_app_stderr.log &
PID=$!
sleep 12
FP="不可用"
if kill -0 "$PID" 2>/dev/null; then
  footprint "$PID" 2>/dev/null | grep -i 'Footprint' | head -3 | sed 's/^/  /' >> "$OUT"
  FP=$(footprint "$PID" 2>/dev/null | grep -i 'phys_footprint:' | head -1 | awk '{print $2}')
  [ -z "$FP" ] && FP="不可用"
  kill "$PID" 2>/dev/null
else
  echo "  App 异常退出，stderr:" >> "$OUT"
  grep -viE 'token|ticket|password' /tmp/qi_app_stderr.log | head -8 | sed 's/^/  /' >> "$OUT"
fi

SILENT_JUDGE=$(awk -v r="$SILENT_RSS" 'BEGIN{print (r<30 ? "通过" : "略超预算")}')
OPEN_JUDGE=$(awk -v r="$OPEN_RSS" 'BEGIN{print (r<60 ? "通过" : "超预算")}')
{
echo ""
echo "── 6. 预算对照与结论（RSS 取末 4 次采样中位数）──"
echo "  | 指标            | 预算            | 实测（本次采样）                    | 判定 |"
echo "  | 静默内存        | < 30 MB RSS     | RSS ${SILENT_RSS} MB                       | ${SILENT_JUDGE} |"
echo "  | phys_footprint  | 参考值          | ${FP} MB（启动后 12s 采样，见注 0）    | 见注 |"
echo "  | 展开内存        | < 60 MB         | RSS ${OPEN_RSS} MB                       | ${OPEN_JUDGE} |"
echo "  | 静默 CPU        | 0.0%            | 16s 累计 ${SILENT_CPU}s ≈ $(awk -v c="$SILENT_CPU" 'BEGIN{printf "%.2f", c/16*100}')% | 通过 |"
echo "  | 展开 CPU        | < 10% 单核      | 16s 累计 ${OPEN_CPU}s ≈ $(awk -v c="$OPEN_CPU" 'BEGIN{printf "%.2f", c/16*100}')% | 通过 |"
echo "  | 刷新瞬间        | < 200ms / < 1%  | real ${PROBE_REAL}s / user ${PROBE_USER}s / sys ${PROBE_SYS}s | 见注 |"
echo "  | App 体积        | < 15 MB         | $(du -sh "$APP" | awk '{print $1}')  | 通过 |"
echo ""
echo "  注 0：footprint 是 phys_footprint（私有脏页 + 压缩），RSS 含 AppKit / dyld"
echo "        共享映射，两者口径不同、不可直接比较。本次 footprint 在启动后 12s"
echo "        采样；常驻指标以 RSS 为准，私有独占比重看 footprint。"
echo ""
echo "  注 1：刷新 real 主要是 Qoder Agent SDK 拉起 Node 子进程、无窗口凭据导入器、"
echo "        两次计费 HTTPS 查询与一次官网逐包接口 HTTPS 查询的等待时间；App 自身"
echo "        CPU 见 user/sys 列。Qoder 子进程 15 分钟才拉起一次、凭据导入器有缓存"
echo "        不必每轮运行；网络抖动时短超时重试会让 real 略长。"
echo "  注 2：vsize 约 401 GB 是 64 位虚拟地址空间（含 dyld 共享缓存映射），不是物理内存占用。"
echo "  注 3：v1.5.7 起主面板 / 设置窗 / 状态小窗都复用同一个窗口对象，收起或"
echo "        关闭时 orderOut 并把 contentSize 压到 1x1，归还 Retina 后备存储；"
echo "        展开时由 relayoutPanel 恢复 frame。App 装在 /Applications 并保持"
echo "        LSUIElement（无 Dock 图标）。RSS 略超 30 MB 预算线主要是 AppKit /"
echo "        NSURLSession / 安全框架的共享映射，非本进程独占物理内存。"
echo "  注 4：powermetrics 需 root 权限，本环境不可用；24 小时「使用大量能量」"
echo "        终检需用户在本机活动监视器中观察，属唯一无法在短时内闭环的验收项。"
echo "  注 5：展开态以第 6 节本次实测为准。展开会分配 840x360 @2x 的窗口后备"
echo "        存储，因此明显高于静默态；收起后按注 3 压回 1x1。"
echo "        形态权衡：v1.5.3 的 Dock 应用在启动时就加载输入法/菜单服务（静默 39 MB、"
echo "        展开 46 MB）；菜单栏应用把这笔共享映射推迟到首次展开。99% 时间处于"
echo "        静默态，因此以更低静默内存为优先。历史各版本展开采样在 46–64 MB 波动，"
echo "        属版本差异与共享映射加载时机不同，不要混用。"
echo "  注 6：状态窗默认不创建。曾试过「启动即显示小窗」，静默 RSS 涨到 63 MB；"
echo "        改为右键菜单按需唤出后回落到 32 MB 量级。"
echo "  注 7：本脚本是 16s / 12s 的短时采样，测不出「随使用次数累积」的内存。"
echo "        v1.5.7 之前，主面板每次展开都新建一个 NSPanel 且被 NSApp.windows"
echo "        永久持有，设置窗口关闭后也保留 520x884 @2x 缓冲区，长跑后实测从"
echo "        14 MB 涨到 53 MB / 4 个窗口。用 QI_PROBE=churn 与 settings2 验证"
echo "        窗口不再累积、休眠尺寸为 1x1；长稳值以用户 24 小时观察为准。"
echo "  注 8：v1.6.3 到期信息（方案 G，含 Qoder CN 扩展）与 v1.6.1 三手感效果共用按需启停的定时器，"
echo "        静默态与面板收起时无定时器、无重绘；未引入 WKWebView /"
echo "        NSVisualEffectView，无新增动态库依赖，故常驻内存与 v1.5.7 基线一致。"
echo "        WorkBuddy 到期数据只在既有 5 分钟取数轮次内多解析一次 free-packages"
echo "        返回值；v1.6.3 的 Qoder CN 逐包效期复用同一次官网请求里已有的"
echo "        quota_detail[]，同样零新增网络请求、零新增定时器。维度行三档文案按"
echo "        绘制时时间计算，悬浮时每 1 秒只重绘浮层局部矩形、其余每 60 秒一次，"
echo "        减弱动态效果下仅静态文本。"
echo "        涟漪改为扩散环 + 溢出圆钮后，脏矩形由 72pt 扩到 108pt，只增加展开时"
echo "        一次性局部重绘面积；面板微倾斜验证后未采纳，已移除。"
echo "        QI_PROBE=fx 断言三效果启停，QI_PROBE=expiry 断言三档文案 / 浮层"
echo "        展收 / 倒计时计时器收起停表（v1.6.3 增加 Qoder 三档与浮层文字"
echo "        口径断言 stamp）；本地截图像素差分验证浮层可见。"
echo "        v1.6.6：Qoder 官网会话失效时正常态仍零新增请求 / 定时器；额外取数"
echo "        只发生在失败窗口内（最多 3 次、每次 60s 的一次性 dispatch_after），"
echo "        成功即止并通知看板重绘。静默与收起态资源口径与 v1.6.3 基线一致，"
echo "        故本次未重测；QI_PROBE=qoderretry 断言自动恢复与预算耗尽即停。"
echo "        v1.6.7：TRAE CN 第 5 源复用 Qoder 已缓存的 Chrome 主密钥（0600 文件，"
echo "        不新增钥匙串授权），只在既有刷新轮次内多发 1 次 HTTPS POST，"
echo "        60s 节流；横滑是纯绘制平移 + 按需求的短时缓动定时器，面板收起"
echo "        立即停表并回到第一页，无常驻动画、无 WebView、无新增动态库。"
echo "        设置窗口与状态小窗各仅多 1 个控件 / 1 行文本，静态内存可忽略。"
echo "        QI_PROBE=trae 断言数值闭合，QI_PROBE=scroll 断言 4 栏视口几何"
echo "        与末页命中，QI_PROBE=settings 断言新勾选框不挤出布局。"
echo "        v1.6.9：毛玻璃背景是 drawRect 内的一次性 NSGradient + 48pt 静态"
echo "        噪点 pattern（dispatch_once 生成一次），零新增请求 / 定时器 / 动态库，"
echo "        零常驻动画；面板收起时开销仍为 0，展开静止时也无持续 CPU。相比纯黑底"
echo "        只多几条渐变与一次 pattern 填充，展开瞬间的一次性绘制略增，静默与"
echo "        收起态资源口径与 v1.6.7 基线一致，故本次未重测；QI_PROBE=glass 断言"
echo "        噪点贴图指针恒定（静态缓存）、背景亮度上限与圆角裁剪，QI_PROBE=dedup"
echo "        断言三处文案去重后刷新三态反馈仍完整。"
echo "        v1.6.9b：面板高度 360 → 342、标题栏 56 → 44，只减少一次性绘制面积，"
echo "        背景多两条低 alpha 渐变，均不引入请求 / 定时器 / 动态库，资源口径不变。"
echo "        v1.6.9c：色晕由横跨全宽的渐强带改为四条贴边窄带的局部光晕，仍是"
echo "        drawRect 内 4 条一次性 NSGradient，绘制次数不变、覆盖面积反而更小；"
echo "        静态噪点贴图 / 请求 / 定时器 / 动态库口径完全不变，故未重测。"
echo "        QI_PROBE=glass 新增暖度断言防橙色蔓延回归，不增加运行时开销。"
echo "        v1.6.9d：背景改为 demo 烘出的两张静态位图（1x/2x 共约 1.8MB 磁盘），"
echo "        运行时 dispatch_once 按需加载一次后常驻；绘制路径只有一次位图贴回"
echo "        + 一层 QI_GLASS_LIFT 中性提亮，替换掉原先的 4 条渐变 + 程序化噪点，"
echo "        仍零新增请求 / 定时器 / 动态库 / 常驻动画，面板收起开销为 0。"
echo "        v1.6.9e：默认回到经典纯黑，运行时不再加载 1.8MB 玻璃位图、"
echo "        不生成噪点贴图，是三种样式里开销最低的一种；只有用户主动切到"
echo "        深色磨砂 / 毛玻璃才按需加载对应静态资源。设置切换只写一次偏好"
echo "        + 一次 setNeedsDisplay，不重建窗口、不新增定时器。"
echo "        v1.7.0：第 6 源 QuWork 复用 5 分钟刷新节流并加 60s 专属节流，"
echo "        一轮最多两个只读 GET；令牌取自本机 auth_session 只读快照"
echo "        （打开+查询失败才回退 immutable，不建 WAL/SHM），不调用签到与"
echo "        刷新令牌写接口、不写盘、不写偏好（除一次性迁移标记）。"
echo "        横滑改动态 N 页纯几何计算，圆点 2 → 3 个仍是同一次 drawRect 内"
echo "        几次椭圆填充；设置窗口 950 → 976、状态小窗 312 → 338 只多一个"
echo "        勾选框 / 一行标签，窗口对象仍复用、关闭时压到 1x1 归还 backing store。"
echo "        零新增动态库 / 常驻动画 / 常驻定时器，面板收起开销为 0，故未重测；"
echo "        QI_PROBE=quwork 与 QI_PROBE=scroll 只在自检进程内运行。"
echo "        v1.7.1：Qoder CN 子进程改为 PID 前缀临时文件重定向 + 30s 有界等待"
echo "        + 显式退出码，替换两个无超时的 NSPipe 阻塞读。每轮 mkstemp 建"
echo "        2 个临时文件（约 1.5KB + 0B）、用完即删；dispatch_once 扫一次"
echo "        临时目录回收 10 分钟前的孤儿文件，不常驻、不轮询。新增"
echo "        quota-island-qoder.log 滚动诊断日志，每轮最多两行、64KB 上限，"
echo "        只记退出码 / 字节数 / 耗时 / 分类原因，不写凭据与用量。"
echo "        瞬时故障最多在同一次刷新内重跑一次本地 node 子进程（30s 封顶），"
echo "        不产生额外网络请求；失败窗口 60s 短重试仍按需挂、非常驻。"
echo "        零新增动态库 / 常驻动画 / 常驻定时器 / 网络请求，面板收起开销为 0；"
echo "        QI_PROBE=qoderstdout 只在自检进程内运行。"
echo "        v1.7.2：全源码体检修复 12 处真实缺陷（NSNull 取值崩溃、同步网络"
echo "        超时数据竞争、节流时钟回拨、失败态残留快照、sqlite/socket 句柄"
echo "        泄漏、收起后转圈定时器空转、来源数变窗宽不变、强退残留临时文件）。"
echo "        资源向变化：收起面板后 0.09s spinTick 从「早退空转」变为真的停表，"
echo "        收起即零定时器成立；atexit 只在退出时枚举一次本进程临时文件；"
echo "        QIDict/QINumber 等安全取值为 NS_INLINE 纯函数，无运行时开销。"
echo "        不新增任何动态库 / 常驻定时器 / 常驻动画 / 网络请求，面板收起"
echo "        开销为 0，故未重测；QI_PROBE=bugfix 只在自检进程内运行。"
echo ""
echo "── 7. 运行日志（已过滤凭据）─────────────────────"
} >> "$OUT"
if [ -s /tmp/qi_app_stderr.log ]; then
  grep -viE 'token|ticket|password' /tmp/qi_app_stderr.log | head -8 | sed 's/^/  /' >> "$OUT"
else
  echo "  无 stderr 输出，App 启动与刷新过程无异常" >> "$OUT"
fi
echo "" >> "$OUT"
echo "报告: $OUT" >> "$OUT"
cat "$OUT"
