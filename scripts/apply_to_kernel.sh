#!/usr/bin/env bash
# 把本專案的 system call 加進一份 Linux kernel 原始碼樹（支援 x86_64 與 arm64）。
#
# 用法：
#   ./scripts/apply_to_kernel.sh <kernel 原始碼目錄> [起始 syscall 編號] [x86_64|arm64]
#
#   架構不指定時，自動用目前機器的架構（uname -m）。
#   Mac（M 系列晶片）上的 UTM / Parallels / VMware Fusion VM 是 arm64。
#
# 例：
#   ./scripts/apply_to_kernel.sh ~/linux-5.15.135          # 用 450~453（5.15 預設）
#   ./scripts/apply_to_kernel.sh ~/linux-6.8 462           # 6.x 要換沒被占用的號碼
#   ./scripts/apply_to_kernel.sh ~/linux-5.15.135 450 arm64
#
# 會做的事（重複執行是安全的，已加過的部分會跳過）：
#   1. 複製 kernel/mycall/ 到 <kernel>/kernel/mycall/
#   2. 在 <kernel>/kernel/Makefile 加上 obj-y += mycall/
#   3. 登記 syscall 編號：
#        x86_64：arch/x86/entry/syscalls/syscall_64.tbl
#        arm64 ：include/uapi/asm-generic/unistd.h（並更新 __NR_syscalls）
#   4. 在 include/linux/syscalls.h 加上函式宣告
set -euo pipefail

KDIR="${1:?用法: $0 <kernel 原始碼目錄> [起始 syscall 編號]}"
BASE="${2:-450}"
ARCH="${3:-$(uname -m)}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"

case "$ARCH" in
	x86_64|amd64|x86) ARCH=x86_64 ;;
	aarch64|arm64) ARCH=arm64 ;;
	*) echo "不支援的架構：$ARCH（請指定 x86_64 或 arm64）" >&2; exit 1 ;;
esac
echo "目標架構：$ARCH"

if [[ "$ARCH" == x86_64 ]]; then
	TBL="$KDIR/arch/x86/entry/syscalls/syscall_64.tbl"
else
	TBL="$KDIR/include/uapi/asm-generic/unistd.h"
fi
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
if [[ "$ARCH" == arm64 ]]; then
	if grep -q 'sys_enter_wait_queue' "$TBL"; then
		echo "[3/4] asm-generic/unistd.h 已有本專案的 syscall，略過："
		grep -E 'wait_queue|my_get_thread_kernel_info|^#define __NR_syscalls' "$TBL"
	else
		cur="$(awk '/^#define __NR_syscalls/ { print $3 }' "$TBL")"
		[[ -n "$cur" ]] || { echo "錯誤：在 $TBL 找不到 __NR_syscalls" >&2; exit 1; }
		for i in 0 1 2 3; do
			nr=$((BASE + i))
			used="$(awk -v n="$nr" '$1 == "#define" && $2 ~ /^__NR(3264)?_/ && $2 != "__NR_syscalls" && $3 == n' "$TBL")"
			if [[ -n "$used" ]]; then
				echo "錯誤：syscall 編號 $nr 已被使用：" >&2
				echo "$used" >&2
				echo "目前 __NR_syscalls = $cur，請改用 $cur 當起始編號" >&2
				exit 1
			fi
		done
		newmax=$((BASE + 4)); (( newmax < cur )) && newmax=$cur
		tmp="$(mktemp)"
		awk -v base="$BASE" -v names="${names[*]}" -v newmax="$newmax" '
			BEGIN { split(names, n, " ") }
			/^#undef __NR_syscalls/ && !done {
				for (i = 1; i <= 4; i++) {
					printf "#define __NR_%s %d\n", n[i], base + i - 1
					printf "__SYSCALL(__NR_%s, sys_%s)\n", n[i], n[i]
				}
				print ""
				done = 1
			}
			/^#define __NR_syscalls/ { print "#define __NR_syscalls " newmax; next }
			{ print }' "$TBL" > "$tmp"
		cat "$tmp" > "$TBL"
		rm -f "$tmp"
		echo "[3/4] 已加入 include/uapi/asm-generic/unistd.h："
		grep -E 'wait_queue|my_get_thread_kernel_info|^#define __NR_syscalls' "$TBL"
	fi
elif grep -q 'sys_enter_wait_queue' "$TBL"; then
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
