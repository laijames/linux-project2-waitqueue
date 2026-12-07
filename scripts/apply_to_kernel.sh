#!/usr/bin/env bash
# 把本專案的 system call 加進一份 Linux kernel 原始碼樹（x86_64）。
#
# 用法：
#   ./scripts/apply_to_kernel.sh <kernel 原始碼目錄> [起始 syscall 編號]
#
# 例：
#   ./scripts/apply_to_kernel.sh ~/linux-5.15.135          # 用 450~453（5.15 預設）
#   ./scripts/apply_to_kernel.sh ~/linux-6.8 462           # 6.x 要換沒被占用的號碼
#
# 會做的事（重複執行是安全的，已加過的部分會跳過）：
#   1. 複製 kernel/mycall/ 到 <kernel>/kernel/mycall/
#   2. 在 <kernel>/kernel/Makefile 加上 obj-y += mycall/
#   3. 在 arch/x86/entry/syscalls/syscall_64.tbl 加上四個 syscall
#   4. 在 include/linux/syscalls.h 加上函式宣告
set -euo pipefail

KDIR="${1:?用法: $0 <kernel 原始碼目錄> [起始 syscall 編號]}"
BASE="${2:-450}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"

TBL="$KDIR/arch/x86/entry/syscalls/syscall_64.tbl"
KMK="$KDIR/kernel/Makefile"
HDR="$KDIR/include/linux/syscalls.h"

for f in "$TBL" "$KMK" "$HDR"; do
	[[ -f "$f" ]] || { echo "找不到 $f，請確認 kernel 目錄正確" >&2; exit 1; }
done

# 1. 原始碼
mkdir -p "$KDIR/kernel/mycall"
cp "$REPO/kernel/mycall/my_wait_queue.c" \
   "$REPO/kernel/mycall/my_queue_stats.h" \
   "$REPO/kernel/mycall/Makefile" "$KDIR/kernel/mycall/"
echo "[1/4] 已複製 kernel/mycall/"

# 2. kernel/Makefile
if grep -q '^obj-y += mycall/' "$KMK"; then
	echo "[2/4] kernel/Makefile 已有 mycall/，略過"
else
	printf '\nobj-y += mycall/\n' >> "$KMK"
	echo "[2/4] 已在 kernel/Makefile 加入 obj-y += mycall/"
fi

# 3. syscall table
names=(get_wait_queue_stats enter_wait_queue clean_wait_queue my_get_thread_kernel_info)
if grep -q 'sys_enter_wait_queue' "$TBL"; then
	echo "[3/4] syscall_64.tbl 已有本專案的 syscall，略過："
	grep -E 'wait_queue|my_get_thread_kernel_info' "$TBL"
else
	for i in 0 1 2 3; do
		nr=$((BASE + i))
		if awk -v n="$nr" '$1 == n { found = 1 } END { exit !found }' "$TBL"; then
			echo "錯誤：syscall 編號 $nr 已被使用：" >&2
			awk -v n="$nr" '$1 == n' "$TBL" >&2
			echo "請換一個起始編號，例如 $0 $KDIR <沒被用過的號碼>" >&2
			exit 1
		fi
	done
	# 插在最後一個 < 512 的項目之後（x32 區段 512~547 之前，不要放進 x32 區段）
	tmp="$(mktemp)"
	last="$(awk '$1 ~ /^[0-9]+$/ && $1 < 512 { ln = NR } END { print ln }' "$TBL")"
	awk -v base="$BASE" -v names="${names[*]}" -v last="$last" '
		BEGIN { split(names, n, " ") }
		{ print }
		NR == last {
			for (i = 1; i <= 4; i++)
				printf "%d\tcommon\t%s\t\tsys_%s\n", base + i - 1, n[i], n[i]
		}' "$TBL" > "$tmp"
	cat "$tmp" > "$TBL"
	rm -f "$tmp"
	echo "[3/4] 已加入 syscall_64.tbl："
	grep -E 'wait_queue|my_get_thread_kernel_info' "$TBL"
fi

# 4. include/linux/syscalls.h（插在最後的 #endif 前）
if grep -q 'sys_enter_wait_queue' "$HDR"; then
	echo "[4/4] syscalls.h 已有宣告，略過"
else
	tmp="$(mktemp)"
	awk '
		{ lines[NR] = $0 }
		END {
			last = 0
			for (i = NR; i >= 1; i--) if (lines[i] ~ /^#endif/) { last = i; break }
			for (i = 1; i <= NR; i++) {
				if (i == last) {
					print "/* 2026 Linux Project 2: wait queues */"
					print "struct my_queue_stats;"
					print "asmlinkage long sys_get_wait_queue_stats(struct my_queue_stats __user *u_stats);"
					print "asmlinkage long sys_enter_wait_queue(int queue_id);"
					print "asmlinkage long sys_clean_wait_queue(int queue_id);"
					print "asmlinkage long sys_my_get_thread_kernel_info(void __user *user_buf);"
					print ""
				}
				print lines[i]
			}
		}' "$HDR" > "$tmp"
	cat "$tmp" > "$HDR"
	rm -f "$tmp"
	echo "[4/4] 已在 include/linux/syscalls.h 加入宣告"
fi

echo
echo "完成。syscall 編號：stats=$BASE enter=$((BASE+1)) clean=$((BASE+2)) kinfo=$((BASE+3))"
if [[ "$BASE" != 450 ]]; then
	echo "注意：編號不是 450，編譯 verifier 時要加上："
	echo "  -DNR_GET_STATS=$BASE -DNR_ENTER=$((BASE+1)) -DNR_CLEAN=$((BASE+2)) -DNR_KINFO=$((BASE+3))"
fi
