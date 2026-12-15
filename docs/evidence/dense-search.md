# 密集 regular 搜索与空匹配执行

基于 `9d1b609`。编译器仅对无捕获 regular 的同原子、同 greedy/lazy、无上界且 minimum 0/1 重复做正常化，minimum 取乘积，去掉无效重复分区和 nullable epsilon 回环。有限计数间隙、minimum >1、混合优先级和捕获结构保持原图。所有变换创建独立 AST，不修改 caller 的 nodes/ranges。

零宽分析为 minimum=0 且 lazy/max=0 的重复增加 search-only 空路径，未参与的内部捕获保持 inactive，外捕获保留；消费 suffix/不可分析 alternation 拒绝该 Plan。可消费模式的 boolean full-match 语言保持，未将其设为空 literal。

合法捕获 epsilon cycles 在工作区初始化时直接选择已有 Pike。完整图可达性和零宽边的拓扑消环复用 `search_graph.Walk`；消费边不参与 epsilon cycle，native、strict、longest、extended 与旧 Pike 支持条件保持。普通降序图免 scratch，固定快路径的初始化分配保持。

新门禁同时暴露并修正旧 NOTEMPTY 边界：两个 VM 和旧 Pike 拒绝空 accept 后继续同起点的 consuming choice。NOTEMPTY_ATSTART 保留 caller 原始搜索偏移；相关约束下禁用不支持它们的 DFA/nullable fast paths。Native 路径原有空锁规则保持。

## 验证

- Zig 0.16.0，serial `-j1`；focused 34/34，Debug/ReleaseFast 各 517/517。
- 正常化 nested/flat legacy/native、有限间隙、mixed/captured、重叠 suffix、完整 4 MiB 计数和 closure work 上界。
- Eager/sticky、不可达和消费回环、重复 dispatch 边、input/from/EOF/mutable/captures、strict flags 和分配失败。
- PCRE C API 核实的 NOTEMPTY/ATSTART 同起点、后续候选、captures、序列化及 fallback 场景。
- 消费方 zgrep 已通过全部八套 10033 差分项，完整性能正负数据由 zgrep 保存；当前仍有剩余负样本，不声明整体性能目标完成。

## 日志

- [dense-search-focused.log](dense-search-focused.log)：原始 176 bytes，SHA-256 `d5a84c627b8ff0bdaf5a1dcb122ffc42f098bda1f34f07f8d139c5509e1ff278`，归档仅规范末尾换行。
- [dense-search-debug.log](dense-search-debug.log)：原始 181 bytes，SHA-256 `3d8c4e57d8ac65292f0dbb89a9363e635c3487fb6892b22c37cb19ec6d9a28c3`，归档仅规范末尾换行。
- [dense-search-release.log](dense-search-release.log)：原始 182 bytes，SHA-256 `f2fb98d2787f11809a866515a0106aca7971b6c65e05fe871ce04084004ae5d6`，归档仅规范末尾换行。
