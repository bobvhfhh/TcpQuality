# TcpQuality

TCP 质量检测脚本，默认检测全国三网运营商节点。

本仓库复刻自 [ningyvu/TcpQuality](https://github.com/ningyvu/TcpQuality)，原始项目为 [ibsgss/TcpQuality](https://github.com/ibsgss/TcpQuality)。本分支在上游基础上改进输入校验、失败处理、结果保存和回归测试。

## 快速运行

需要 Git 和 Bash；Linux 默认 rootfs 模式还需要 curl。在尚无 `TcpQuality` 子目录的位置运行：

```bash
git clone --depth 1 --branch main https://github.com/bobvhfhh/TcpQuality.git && bash TcpQuality/runTcpQuality.sh
```

克隆成功后才会运行入口。Linux 默认进入临时 Debian rootfs，需要 root 或 sudo；不带检测参数时显示交互菜单，可选择三网回程、教育网、国际互联、单线程测速和报告上传。克隆后可直接用 `bash TcpQuality/runTcpQuality.sh --help` 查看帮助，或用 `bash TcpQuality/runTcpQuality.sh -v4 --intl` 运行指定项目，无需再次克隆。

入口优先使用同目录的 core、rootfs 运行器和辅助源码。缺少所需本地脚本时，稳定入口默认从本仓库 `bobvhfhh/TcpQuality/main` 下载，可用 `TCPQUALITY_RAW_BASE` 指定下载地址；rootfs 所需的辅助源码也会回退到本仓库，可用 `TCPQUALITY_ASSET_BASE` 指定辅助源码回退地址。下载的 Bash 主执行脚本在执行前检查非空与语法：空内容退出 `1`，语法无效退出 `2`，失败后清理下载临时文件。

探测节点与线路数据使用上游 `tcpquality.ibsgss.uk` 服务，可用 `GET_NODES_URL` 和 `TCPQUALITY_ROUTE_ASN_API` 覆盖。在线报告默认上传 CSV 至 `https://tcpquality.org/generate`，可用 `TCPQUALITY_REPORT_API` 指定兼容的上传接口；持有报告链接的人可以查看其中的检测结果。使用 `--no-rank-upload` 可关闭报告上传。速度排名还需要配置 `TCPQUALITY_RANK_SESSION_API` 并取得有效会话，该地址默认为空。

## 支持参数

使用 `--no-rootfs` 可选择宿主模式；非 Linux 入口也会直接运行宿主 core。TCP SYN 探测需要 root，单线程测速目前仅支持 Linux。Debian rootfs 的预构建包支持 amd64 和 arm64，默认依次尝试上游 `ibsgss/TcpQuality` 的 GitHub Release 与 ibsgss 镜像，使用 `v1.latest` 稳定通道；预构建包不可用时回退到 Debian OCI，再尝试本地 debootstrap 或 Docker。可用 `TCPQUALITY_ROOTFS_RELEASE_TAG` 指定通道或不可变版本，用 `TCPQUALITY_ROOTFS_GITHUB_REPOSITORY` 指定其他 rootfs Release 仓库。

`runTcpQuality-beta.sh` 保留为上游 beta 入口：默认从 `ibsgss/TcpQuality/main` 下载主入口，再从 `ibsgss/TcpQuality/v1beta` 下载 core 和 rootfs 运行器，选择 `v1beta.latest` rootfs。主入口来源可用 `TCPQUALITY_ENTRY_BASE` 覆盖，后续脚本来源可用 `TCPQUALITY_RAW_BASE` 覆盖。本仓库的稳定修复由 `main` 分支提供。以下入口参数由 `runTcpQuality.sh` 处理：

- `--no-rootfs`：直接在宿主环境运行检测 core。
- `--rootfs-distro NAME`：选择 `debian` 或 `alpine`，默认 `debian`。Alpine 为实验模式，当前不支持单线程测速。
- `--debug-rootfs`：正常退出后保留本次临时 rootfs；INT/TERM 中断仍会清理临时 rootfs。
- `--allow-speedtest-staged`：保留的 rootfs 透传选项；当前 core 不提供三段限速测速，普通单线程测速使用 curl，不修改 qdisc/ifb。
- `--rootfs-help`：显示 rootfs 运行器帮助；缺少本地运行器时从配置的源码地址下载，校验非空与 Bash 语法后运行，无需提权。

rootfs 运行结束后会将 CSV、日志和诊断产物移到宿主输出目录，默认 `/tmp`，可用 `TCPQUALITY_OUTPUT_DIR` 设置；运行器的 `--output DIR` 等选项见 `--rootfs-help`。创建目录或移动文件失败时，会打印并保留含原始产物的临时目录，重试保存成功后再删除。保存失败不会改变检测进程的退出码。收到 TERM 时，运行器会终止 guest、保存已有输出并执行清理。

检测参数：

- `-h`、`--help`：显示帮助信息并退出。
- `-c NUM`、`--count NUM`：设置每个节点的 SYN 发包数量，范围 1-600；三网和教育网默认 25，国际互联 SYN 默认 15，显式设置后统一使用指定值。
- `-s NUM`、`--size NUM`：指定三网、教育网和国际 TCP SYN 探测的 IP 包总长度，范围 0-65535，单位为 B；默认 `0`，表示标准无负载 SYN，过小的数值按协议最小头部发送。IPv4 大包回程使用独立的包长策略。
- `-p NUM`、`--parallel NUM`：设置并行节点数上限，范围 1-31，默认根据可用内存自动选择；内存不足时会调低手动指定的上限。
- `-v4`、`--v4`：仅探测 IPv4。
- `-v6`、`--v6`：仅探测 IPv6。
- `--only-large`：仅探测 IPv4大包回程。
- `--cernet`：仅探测 CERNET IPv4 和 CERNET2 IPv6。
- `--all`：检测 IPv4/IPv6、CERNET/CERNET2、国际互联和单线程测速。
- `--route`：仅做三网回程线路识别，跳过 nping 丢包探测和报告上传。
- `--route-protocol PROTO`：选择 `--route` 使用的 `tcp`、`udp` 或 `both` 协议，默认 `tcp`。
- `--speedtest`：完成 TCP 质量探测后，追加单线程测速。
- `--only-speedtest`：仅运行单线程测速。
- `--intl`：单独使用时仅运行国际互联；与 `-v4`、`-v6`、`--all` 等组合时追加国际互联。国际任务会自动跳过不可用的地址族：`--intl -v6` 仅运行 IPv6 iPerf3 和 Telegram DC，IPv4 不可用时其他组合也保留 IPv6 国际任务并跳过仅支持 IPv4 的网站/CDN 项目；没有可执行的国际任务时会提示跳过。
- `--no-rank-upload`：关闭报告上传和速度排名。
- `--province CODE`：仅检测指定省份，可重复；也支持 `-bj`、`-sh`、`-gd` 等省份简写。
- `--debug`：保留临时文件并输出调试信息；在线报告取得报告 ID 后会上传探测诊断包，排名会话状态/响应文件不纳入上传包，含当前会话 token 的诊断文件也会排除。

普通三网测试会使用同一批节点额外识别 UDP 回程线路，并在终端和在线报告的“UDP回程”中显示 IPv4/IPv6 线路；不探测 UDP 延迟或丢包率。UDP 线路识别会增加测试时间，中间节点不响应时线路可能显示 `Hidden`。

IPv4 大包预检使用 1200 B 报文；通过预检后，各节点约四分之三的探测使用 900–1200 B，其余使用 120、240 或 480 B，发包数由 `-c` 设置。显式 `-s` 的普通探测包长与这套策略分别生效。

nping 执行失败记录为 `NPING_ERROR`；IPv6 探测会在可获取二层路由信息时尝试二层发包回退，预检同时校验本次 SYN 对应的 ACK。合并主备节点结果时，丢包率按总发送和接收数计算，平均 RTT 按有效响应数量加权。后台任务会核对退出状态，Bash 5.1 以下的回退分支也会保留已完成任务的状态；路由内部 worker 或测速后台阶段异常退出，以及结果文件为空时，会提示任务未完成并保留中间结果，已有的测速部分状态仍会加载。

国际互联包含 Telegram DC1–DC5；地址和端口在本次运行中从中央 `getNodes` 服务获取，缺失的地址族使用内置引导地址，实际探测会跳过不可用的 IPv4/IPv6。

国际节点 iPerf3 的每个节点/协议/方向最多尝试 10 次，主节点和备用节点各自计数，共用默认 45 秒尝试预算；连续 5 个端口拒绝连接时提前结束当前节点，网络不可达时立即结束当前节点。可通过 `TCPQUALITY_INTERNATIONAL_IPERF_BUDGET_SECONDS` 设置 1–600 秒。iPerf3 或 timeout 非零退出时，本次尝试判为失败，即使 JSON 已包含连接信息或 RTT；未成功且仍有预算时继续重试或切换备用节点。DNS 解析耗时可能额外超出预算；没有 `timeout` 命令时，单次 iPerf 运行可能超过剩余预算。

以下国际互联设置同时适用于宿主运行和默认 rootfs 运行：

| 环境变量 | 默认值 | 用途 |
| --- | --- | --- |
| `TCPQUALITY_INTERNATIONAL_MAX_IPS` | `2` | 每个域名最多探测的 IPv4 地址数 |
| `TCPQUALITY_INTERNATIONAL_IPERF_SECONDS` | `5` | 每次 iPerf3 测试秒数 |
| `TCPQUALITY_INTERNATIONAL_IPERF_RATE` | `1M` | iPerf3 目标速率 |
| `TCPQUALITY_INTERNATIONAL_IPERF_CONNECT_TIMEOUT_MS` | `5000` | iPerf3 连接超时，单位毫秒 |
| `TCPQUALITY_INTERNATIONAL_IPERF_BUDGET_SECONDS` | `45` | 主备节点共用尝试预算，范围 1–600 秒 |

国内 TOS 和 Apple IPv6 测速节点支持 CRLF 与末行无换行的 TSV。TOS 节点使用公网 IPv4 校验，跳过非法地址、私网地址及不匹配的地址族；Apple IPv6 沿用现有 IPv6 地址校验。

TOS 目标计数器无法启动、读取失败或字节零增量时，本次测速会禁用排名并清除排名凭证，后续成功探测不会恢复资格。通过 `ss` 获取 RTT 和重传快照时，按远端地址和端口精确匹配连接，IPv6 的展开与压缩写法视为同一地址。

普通 Apple CDN 上传和下载测速将非 2xx HTTP 响应、连接重置等 curl 错误记录为失败。达到 `--max-time` 的退出码 28，只有在已经传输数据且耗时达到配置窗口时才保留样本，并按传输字节数除以完整耗时计算平均速度；提前超时和零字节样本判为失败。固定节点的严格 Apple IPv6 上传分支继续保留 HTTP 413 已接收前缀的测速语义。

## 本地检查

在仓库根目录运行以下检查；回归测试通过命令桩覆盖入口、参数、依赖、节点、路由、核心探测、并发、国际互联、单线程测速、报告诊断包凭证过滤、rootfs 清理、发布产物校验和旧版 Bash 等待分支，无需 root、真实网络或 rootfs：

```bash
bash tests/check.sh
bash tests/test-entry-and-args.sh
bash tests/test-nodes-and-routes.sh
bash tests/test-probes-and-workers.sh
bash tests/test-international-and-speedtest.sh
bash tests/test-report-upload-and-rootfs-cleanup.sh
bash tests/test-ci-and-portability.sh
bash tests/test-tcpinfo.sh
```

测试记录保存在已加入 Git 忽略规则的 `artifacts/`；各脚本末尾输出的 `Artifacts` 路径指向本次用例的日志和命令桩记录。核心探测及国际互联/测速测试默认使用 `artifacts/tmp/test-runs/`。

`test-ci-and-portability.sh` 在本机 Bash 中模拟旧版本的分支选择；`test-tcpinfo.sh` 需要 Linux 和 GCC 12 及以上，编译并装载真实 preload 库，通过系统调用桩检查完整/短 TCP_INFO 回复与失败处理；非 Linux 或没有 GCC 时显示 `SKIP`。旧内核未返回的 TCP_INFO 尾部字段按零处理。

`main`、`v1beta` 的 push 和 PR 涉及脚本、测试、采样源码或 rootfs 工作流等配置路径时，CI 检查所有生产/测试 Shell 脚本并运行上述离线回归，也支持手动触发。rootfs 发布以这些检查通过为前提；两个分支共用发布队列，发布前核对构建产物的 SHA256，并拒绝复用已有不可变 Git 标签。发布写权限仅授予最终发布 job。

## 许可证

本仓库基于 `ibsgss/TcpQuality` 经 `ningyvu/TcpQuality` 修改，按 GPL-3.0-only 授权，详见 [LICENSE](LICENSE)。上游代码版权归原作者及贡献者。预构建 rootfs 中的 Debian 软件包、NextTrace/nexttrace-tiny 等第三方组件仍按各自许可证授权；再分发时须遵守其许可条款。

## 上游项目 Star History

<a href="https://www.star-history.com/?repos=ibsgss%2FTcpQuality&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=ibsgss/TcpQuality&type=date&theme=dark&legend=top-left&sealed_token=Zs4QOC765auILr4Kt8LKyJ9F2B6_v7FVhAE93bGIGF_kDRms7WxmWT4bZxnJkk-Z8hthp7lXnR-hJxW_eYmEvEgzEtm7KnnOsgkO0zjLz9YvcSlnRuOte0TPYsYgJo0Brf12TkFJ0JGH-xejWEnBE0OZmJAP529da8ou3j5ASigsZ6L6PP2ISBIDa1IV" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=ibsgss/TcpQuality&type=date&legend=top-left&sealed_token=Zs4QOC765auILr4Kt8LKyJ9F2B6_v7FVhAE93bGIGF_kDRms7WxmWT4bZxnJkk-Z8hthp7lXnR-hJxW_eYmEvEgzEtm7KnnOsgkO0zjLz9YvcSlnRuOte0TPYsYgJo0Brf12TkFJ0JGH-xejWEnBE0OZmJAP529da8ou3j5ASigsZ6L6PP2ISBIDa1IV" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=ibsgss/TcpQuality&type=date&legend=top-left&sealed_token=Zs4QOC765auILr4Kt8LKyJ9F2B6_v7FVhAE93bGIGF_kDRms7WxmWT4bZxnJkk-Z8hthp7lXnR-hJxW_eYmEvEgzEtm7KnnOsgkO0zjLz9YvcSlnRuOte0TPYsYgJo0Brf12TkFJ0JGH-xejWEnBE0OZmJAP529da8ou3j5ASigsZ6L6PP2ISBIDa1IV" />
 </picture>
</a>
