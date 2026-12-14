---
title: 2026 Linux Project 2 — Wait Queues (Broadcast) and Thread Identity
tags: Linux, OS, kernel
---

# 2026 Linux Project 2 — Wait Queues (Broadcast) and Thread Identity

[TOC]

## 組員

| 姓名 | 學號 |
|---|---|
| 賴丞寬 | 115522010 |
| （姓名） | （學號） |
| （姓名） | （學號） |
| （姓名） | （學號） |

GitHub repo：https://github.com/laijames/linux-project2-waitqueue

## 實驗環境

| 項目 | 內容 |
|---|---|
| OS | Ubuntu 22.04 |
| Kernel | Linux 5.15.135（`uname -r`：`5.15.135-hw`） |
| 架構 | **arm64 (aarch64)** |
| Syscall 編號 | `get_wait_queue_stats` = 450、`enter_wait_queue` = 451、`clean_wait_queue` = 452、`my_get_thread_kernel_info` = 453 |

---

## 一、實作說明

### 1. 修改的檔案

| 檔案 | 修改內容 |
|---|---|
| `kernel/mycall/my_wait_queue.c` | 新增：四個 system call 的實作 |
| `kernel/mycall/my_queue_stats.h` | 新增：課程提供的共用 header（layout 未更動） |
| `kernel/mycall/Makefile` | 新增：`obj-y := my_wait_queue.o` |
| `kernel/Makefile` | 加入 `obj-y += mycall/` |
| `include/uapi/asm-generic/unistd.h` | 登記 syscall 450～453，並把 `__NR_syscalls` 從 450 改為 454 |
| `include/linux/syscalls.h` | 加入四個 syscall 的函式宣告 |

:::warning
**arm64 和 x86_64 登記 syscall 的地方不同。** x86_64 改的是 `arch/x86/entry/syscalls/syscall_64.tbl`，但 arm64 不會讀這個檔案，它的 syscall table 是由 `include/uapi/asm-generic/unistd.h` 的 `__SYSCALL()` 巨集產生的。
我們一開始只改了 `syscall_64.tbl`，結果 `/proc/kallsyms` 裡雖然看得到 `__arm64_sys_enter_wait_queue`（函式有編進 kernel），verifier 卻顯示 `Function not implemented`（ENOSYS）。改了 `unistd.h` 並把 `__NR_syscalls` 調大之後才解決。
:::

`include/uapi/asm-generic/unistd.h`：

```c
#define __NR_futex_waitv 449
__SYSCALL(__NR_futex_waitv, sys_futex_waitv)

#define __NR_get_wait_queue_stats 450
__SYSCALL(__NR_get_wait_queue_stats, sys_get_wait_queue_stats)
#define __NR_enter_wait_queue 451
__SYSCALL(__NR_enter_wait_queue, sys_enter_wait_queue)
#define __NR_clean_wait_queue 452
__SYSCALL(__NR_clean_wait_queue, sys_clean_wait_queue)
#define __NR_my_get_thread_kernel_info 453
__SYSCALL(__NR_my_get_thread_kernel_info, sys_my_get_thread_kernel_info)

#undef __NR_syscalls
#define __NR_syscalls 454
```

`include/linux/syscalls.h`（在最後的 `#endif` 之前）：

```c
struct my_queue_stats;
asmlinkage long sys_get_wait_queue_stats(struct my_queue_stats __user *u_stats);
asmlinkage long sys_enter_wait_queue(int queue_id);
asmlinkage long sys_clean_wait_queue(int queue_id);
asmlinkage long sys_my_get_thread_kernel_info(void __user *user_buf);
```

### 2. 設計概念

每個 queue 用一個 `struct my_queue` 表示，三個 queue 放在全域陣列 `custom_queues[3]` 裡，彼此完全獨立：

```c
struct my_queue {
	wait_queue_head_t wq;      /* Linux 原生 wait queue head */
	atomic64_t event_seq;      /* 等待條件：廣播序號 */
	atomic_t active_waiters;   /* 目前睡在這個 queue 的 task 數 → q_active[i] */
	atomic_t woken_broadcast;  /* 成功 clean 的次數 → q_woken_broadcast[i] */
};
```

- **`enter_wait_queue(q)`**：先 snapshot 這個 queue 的 `event_seq`，再呼叫 `wait_event_interruptible()`，睡到 `event_seq != snapshot` 為止。
- **`clean_wait_queue(q)`**：先把 `event_seq` 加 1，再呼叫 `wake_up_all()`，把這個 queue 上的 waiter 全部叫醒。
- 所有共享狀態都用 kernel atomic（`atomic64_t` / `atomic_t`），**完全沒有用 spinlock**，所以不會發生「拿著 spinlock 去睡覺」的問題。
- `wait_queue_head_t` 用 `__WAIT_QUEUE_HEAD_INITIALIZER()` 直接在全域陣列元素上靜態初始化。如果先在函式裡宣告 local 的 head 再複製進陣列，裡面的 `list_head` 會指向已經消失的 stack。

幾個我們特別注意的順序：

1. **enter：先 snapshot，再 `active_waiters++`。** verifier 是看到 `q_active` 變成 1 之後才 clean。如果順序反過來，有可能 active 一加 1，verifier 就馬上 clean，這時候才去 snapshot 會拍到 clean 之後的新值，這個 thread 就永遠等不到了。
2. **clean：先 `event_seq++`，再 `wake_up_all()`。** 原因見報告問題第 7 題。這裡用 `atomic64_inc_return()`，它帶 full memory barrier。
3. **queue_id 驗證放在最前面。** 不合法（不是 1～3）就直接回 `-EINVAL`，不會動到任何計數器或 `event_seq`。
4. **被 signal 打斷時也要還原計數器。** 不管是正常醒來還是被 signal 打斷，都會 `active_waiters--`、`waiter_returns++`。被打斷時 `wait_event_interruptible()` 回傳 `-ERESTARTSYS`，我們改回傳 `-EINTR`，避免 kernel 自動重啟 syscall 時重新 snapshot、讓 `wait_attempts` 重複累加。
5. **回傳資料給 userspace。** 一律用 `copy_to_user()`，不直接解參考 user pointer。填欄位之前先 `memset()` 清零，避免洩漏 kernel stack 上的殘留資料。

`my_get_thread_kernel_info` 各欄位的來源：

| 欄位 | 來源 | 說明 |
|---|---|---|
| `pid`（TID） | `task_pid_vnr(current)` | 和 userspace 的 `gettid()` 一致（有考慮 PID namespace） |
| `tgid` | `task_tgid_vnr(current)` | 和 userspace 的 `getpid()` 一致 |
| `process_descriptor_address` | `current` | 這個 task 的 `struct task_struct *` |
| `kernel_mode_stack_address` | `task_stack_page(current)` | kernel stack 的 **base**，不是當下的 stack pointer |
| `pgd_table_address` | `current->mm->pgd`（`mm` 為 NULL 時改用 `active_mm`） | page global directory 的 kernel 虛擬位址，不是實體位址 |

### 3. 原始碼 `kernel/mycall/my_wait_queue.c`

```c=
// SPDX-License-Identifier: GPL-2.0
/*
 * kernel/mycall/my_wait_queue.c
 *
 * 2026 Linux Project 2 - Wait Queues (Broadcast) and Thread Identity
 *
 * 四個 system call：
 *   get_wait_queue_stats(struct my_queue_stats __user *)   0 = success
 *   enter_wait_queue(int queue_id)                         0 = success
 *   clean_wait_queue(int queue_id)                         0 = success
 *   my_get_thread_kernel_info(void __user *)               >0 = success
 *
 * 設計重點：
 *   - 三個彼此獨立的 wait queue（queue_id = 1, 2, 3）。
 *   - 每個 queue 有自己的 event_seq（atomic64_t），作為 wait 的「條件」。
 *   - enter：先 snapshot event_seq，再 wait_event_interruptible()
 *            直到 event_seq != snapshot。
 *   - clean：先把 event_seq + 1，再 wake_up_all()（廣播喚醒）。
 *   - 不使用 spinlock，因此不會發生「拿著 spinlock 睡覺」的問題。
 */
#include <linux/kernel.h>
#include <linux/syscalls.h>
#include <linux/wait.h>
#include <linux/sched.h>
#include <linux/sched/task_stack.h>
#include <linux/atomic.h>
#include <linux/uaccess.h>
#include <linux/string.h>
#include <linux/mm_types.h>
#include <linux/pid.h>
#include <linux/errno.h>

#include "my_queue_stats.h"

#define MY_QUEUE_COUNT 3

struct my_queue {
	wait_queue_head_t wq;		/* Linux 原生 wait queue head */
	atomic64_t event_seq;		/* 廣播事件序號（wait 條件） */
	atomic_t active_waiters;	/* 目前睡在這個 queue 上的 task 數 */
	atomic_t woken_broadcast;	/* 成功 clean 的次數（不是被叫醒的 thread 數） */
};

/*
 * 靜態初始化：wait_queue_head_t 直接「就地」初始化在全域陣列元素上，
 * 不會有「把 local 變數的 list_head 複製進陣列」的指標失效問題。
 */
#define MY_QUEUE_INIT(i) {						\
	.wq = __WAIT_QUEUE_HEAD_INITIALIZER(custom_queues[i].wq),	\
	.event_seq = ATOMIC64_INIT(0),					\
	.active_waiters = ATOMIC_INIT(0),				\
	.woken_broadcast = ATOMIC_INIT(0),				\
}

static struct my_queue custom_queues[MY_QUEUE_COUNT] = {
	MY_QUEUE_INIT(0),
	MY_QUEUE_INIT(1),
	MY_QUEUE_INIT(2),
};

/* 全域統計 */
static atomic64_t global_wait_attempts = ATOMIC64_INIT(0);
static atomic64_t global_waiter_returns = ATOMIC64_INIT(0);
static atomic64_t global_wake_calls = ATOMIC64_INIT(0);

/* queue_id 合法回傳對應的 queue，否則回傳 NULL（不碰任何共享狀態） */
static struct my_queue *get_queue(int queue_id)
{
	if (queue_id < 1 || queue_id > MY_QUEUE_COUNT)
		return NULL;
	return &custom_queues[queue_id - 1];
}

/* ========== enter_wait_queue ========== */
SYSCALL_DEFINE1(enter_wait_queue, int, queue_id)
{
	struct my_queue *q = get_queue(queue_id);
	s64 snap;
	int ret;

	if (!q)
		return -EINVAL;

	/* attempts 先加，get_wait_queue_stats 才能保證 returns <= attempts */
	atomic64_inc(&global_wait_attempts);

	/*
	 * 1. 先 snapshot event_seq，再把 active_waiters + 1。
	 *    順序很重要：verifier 看到 q_active 變成 1 之後就會 clean，
	 *    此時 snapshot 一定已經拍好了，clean 造成的 seq 變化必定會被看到，
	 *    不會漏掉喚醒（lost wakeup）。
	 */
	snap = atomic64_read(&q->event_seq);
	atomic_inc(&q->active_waiters);

	/*
	 * 2. 睡到 event_seq 和 snapshot 不同為止。
	 *    wait_event_interruptible() 內部會：
	 *      prepare_to_wait -> 檢查條件 -> schedule() -> 被喚醒後再檢查條件
	 *    所以就算 clean 發生在「檢查條件」與「schedule()」之間也不會漏掉。
	 *    睡眠期間 task 狀態為 TASK_INTERRUPTIBLE（/proc 中顯示 S）。
	 */
	ret = wait_event_interruptible(q->wq,
				       atomic64_read(&q->event_seq) != snap);

	/* 3. 無論正常醒來或被 signal 打斷，都要把計數器還原 */
	atomic_dec(&q->active_waiters);
	atomic64_inc(&global_waiter_returns);

	/*
	 * 被 signal 打斷時 wait_event_interruptible 回傳 -ERESTARTSYS。
	 * 這裡改回傳 -EINTR，避免 kernel 自動重啟 syscall 時重新 snapshot、
	 * 讓 wait_attempts 重複累加；語意上「這次等待被打斷」也比較清楚。
	 */
	if (ret)
		return -EINTR;
	return 0;
}

/* ========== clean_wait_queue ========== */
SYSCALL_DEFINE1(clean_wait_queue, int, queue_id)
{
	struct my_queue *q = get_queue(queue_id);

	if (!q)
		return -EINVAL;

	/*
	 * 先更新條件（event_seq + 1），再 wake_up_all()。
	 * atomic64_inc_return() 帶 full memory barrier，
	 * 確保被喚醒的 waiter 重新檢查條件時一定看得到新的值。
	 */
	atomic64_inc_return(&q->event_seq);
	atomic_inc(&q->woken_broadcast);
	atomic64_inc(&global_wake_calls);

	/* 廣播：叫醒這個 queue 上所有的 waiter（不是 wake_one） */
	wake_up_all(&q->wq);
	return 0;
}

/* ========== get_wait_queue_stats（依 HackMD 提供的 template） ========== */
SYSCALL_DEFINE1(get_wait_queue_stats, struct my_queue_stats __user *, u_stats)
{
	struct my_queue_stats k;
	__u64 total_active = 0;
	int i;

	if (!u_stats)
		return -EINVAL;

	/* 先清零，避免把 kernel stack 上的殘留資料洩漏到 userspace */
	memset(&k, 0, sizeof(k));

	/* Best-effort；不是單一 atomic snapshot。先讀 returns 再讀 attempts */
	k.waiter_returns = (__u64)atomic64_read(&global_waiter_returns);
	smp_rmb();
	k.wait_attempts = (__u64)atomic64_read(&global_wait_attempts);
	k.wake_calls = (__u64)atomic64_read(&global_wake_calls);

	for (i = 0; i < MY_QUEUE_COUNT; i++) {
		int active = atomic_read(&custom_queues[i].active_waiters);

		if (unlikely(active < 0)) {
			pr_warn_once("my_queue: negative active_waiters q%d\n", i + 1);
			active = 0;
		}

		total_active += (__u64)active;
		k.q_active[i] = (__u32)active;
		k.q_woken_broadcast[i] =
			(__u32)atomic_read(&custom_queues[i].woken_broadcast);
		k.q_event_seq[i] =
			(__u64)atomic64_read(&custom_queues[i].event_seq);
	}

	k.version = MY_QUEUE_STATS_VERSION;
	k.size = (__u32)sizeof(k);
	k.tid = (__u32)task_pid_vnr(current);
	k.tgid = (__u32)task_tgid_vnr(current);
	k.active_waiters = total_active;

	/* 絕對不能 *u_stats = k; 直接寫 user pointer（SMAP 會 oops） */
	if (copy_to_user(u_stats, &k, sizeof(k)))
		return -EFAULT;

	return 0;
}

/* ========== my_get_thread_kernel_info ========== */
SYSCALL_DEFINE1(my_get_thread_kernel_info, void __user *, user_buf)
{
	struct my_thread_info_record rec;
	struct mm_struct *mm;

	if (!user_buf)
		return -EINVAL;

	memset(&rec, 0, sizeof(rec));

	/* 與 userspace 的 gettid()/getpid() 一致（考慮 PID namespace） */
	rec.pid = (unsigned long)task_pid_vnr(current);		/* TID  */
	rec.tgid = (unsigned long)task_tgid_vnr(current);	/* TGID */

	/* 每個 thread 各自的 task_struct（process descriptor） */
	rec.process_descriptor_address = (void *)current;

	/* 每個 thread 各自的 kernel stack「base」（不是當下的 %rsp） */
	rec.kernel_mode_stack_address = task_stack_page(current);

	/* 同一個 process 的 thread 共用 mm，所以 pgd base 相同 */
	mm = current->mm ? current->mm : current->active_mm;
	rec.pgd_table_address = mm ? (void *)mm->pgd : NULL;

	if (copy_to_user(user_buf, &rec, sizeof(rec)))
		return -EFAULT;	/* 失敗：回傳 0 或負值，不能回傳正數 */

	return 1;		/* 成功：> 0 */
}
```

---

## 二、執行結果

### 1. 官方 verifier

```bash
gcc -std=gnu11 -Wall -Wextra -O2 wq_verify_student.c -o wq_verify_student -pthread
./wq_verify_student
```

（請在這裡貼上終端機截圖：`uname -r` 與 `./wq_verify_student` 的完整輸出）

<!-- 把截圖拖進 HackMD 編輯器就會自動上傳，例如：
![verifier](https://hackmd.io/_uploads/xxxx.png)
-->

:::spoiler 終端機輸出（文字版）
```
$ uname -r
5.15.135-hw
$ ./wq_verify_student
================================================================
 2026 Linux Project 2 Verifier
================================================================
NR: stats=450 enter=451 clean=452 kinfo=453
Legend: TID TGID Q St ret | Task=task_struct* | PGD | KStack
Same process -> same TGID+PGD; different TID+Task+KStack
RESULT / FINAL are scored; State S/R is observational only
[Main] TID=1246 TGID=1246 Task=0xffff3b7931e1c100 PGD=0xffff3b79eeeda000 KStack=0xffff800008fc8000

[Phase 0] Invalid queue_id / NULL pointer
  q=0     enter=-1  clean=-1  (expect both < 0)
  q=4     enter=-1  clean=-1  (expect both < 0)
  q=-1    enter=-1  clean=-1  (expect both < 0)
  q=100   enter=-1  clean=-1  (expect both < 0)
  stats(NULL)=-1  (expect < 0)
  kinfo(NULL)=-1  (expect <= 0)
RESULT: PASS

[Phase 1] Isolation + same-process identity (Q1/Q2/Q3)
  before wake (same TGID+PGD, distinct TID/Task/KStack)
  ID  TID     TGID    Q  St  ret  Task               PGD                KStack
  1   1249    1246    1  S   n/a  0xffff3b7931e2e180 0xffff3b79eeeda000 0xffff800008fc0000
  2   1250    1246    2  S   n/a  0xffff3b7931e2d140 0xffff3b79eeeda000 0xffff80000b658000
  3   1251    1246    3  S   n/a  0xffff3b7931e2b0c0 0xffff3b79eeeda000 0xffff800008fd0000
  isolation of clean(1)/clean(2)/clean(3) OK
  after wake
  ID  TID     TGID    Q  St  ret  Task               PGD                KStack
  1   1249    1246    1  R   0    0xffff3b7931e2e180 0xffff3b79eeeda000 0xffff800008fc0000
  2   1250    1246    2  R   0    0xffff3b7931e2d140 0xffff3b79eeeda000 0xffff80000b658000
  3   1251    1246    3  R   0    0xffff3b7931e2b0c0 0xffff3b79eeeda000 0xffff800008fd0000
RESULT: PASS

[Phase 2] Broadcast (N waiters on Q1) + identity
  before clean
  ID  TID     TGID    Q  St  ret  Task               PGD                KStack
  1   1252    1246    1  S   n/a  0xffff3b7931e18000 0xffff3b79eeeda000 0xffff80000b658000
  2   1253    1246    1  S   n/a  0xffff3b7931e1b0c0 0xffff3b79eeeda000 0xffff800008fc0000
  3   1254    1246    1  S   n/a  0xffff3b7931e19040 0xffff3b79eeeda000 0xffff800008fd8000
  4   1255    1246    1  S   n/a  0xffff3b7931e1a080 0xffff3b79eeeda000 0xffff800008fe0000
  after clean
  ID  TID     TGID    Q  St  ret  Task               PGD                KStack
  1   1252    1246    1  R   0    0xffff3b7931e18000 0xffff3b79eeeda000 0xffff80000b658000
  2   1253    1246    1  R   0    0xffff3b7931e1b0c0 0xffff3b79eeeda000 0xffff800008fc0000
  3   1254    1246    1  R   0    0xffff3b7931e19040 0xffff3b79eeeda000 0xffff800008fd8000
  4   1255    1246    1  R   0    0xffff3b7931e1a080 0xffff3b79eeeda000 0xffff800008fe0000
RESULT: PASS

[Phase 3] Non-sticky event_seq
  waiting: done=0 state=S
  Δ attempts=1  returns=1  seq=2  woken_broadcast=2
RESULT: PASS

[Appendix] Multi-process (distinct PGDs)
  (task/kstack VAs may be reused after earlier threads exit)
  q=1 pid=1257 tgid=1257 ret=0 task=0xffff3b7931e2b0c0 pgd=0xffff3b7928a88000 kstack=0xffff800008fd0000
  q=2 pid=1258 tgid=1258 ret=0 task=0xffff3b7931e28000 pgd=0xffff3b7928a97000 kstack=0xffff800008fe0000
  q=3 pid=1259 tgid=1259 ret=0 task=0xffff3b7931e2a080 pgd=0xffff3b7928aa2000 kstack=0xffff800008fe8000
  summary pgd : 0xffff3b7928a88000 | 0xffff3b7928a97000 | 0xffff3b7928aa2000
  summary tgid: 1257 | 1258 | 1259
RESULT: PASS

================================================================
 FINAL: PASS
================================================================
```
:::

結果說明：

- **Phase 0**：不合法的 `queue_id`（0、4、-1、100）和 NULL 指標全部被拒絕，而且被拒絕時沒有改到 `q_event_seq` 和 `q_active`。
- **Phase 1**：三個 thread 分別睡在 Q1、Q2、Q3，`clean(1)` 只叫醒 Q1，三個 queue 互不影響。
  - 同一個 process 的 thread：TGID（1246）和 PGD（`0xffff3b79eeeda000`）都相同。
  - TID、Task（`task_struct`）、KStack 各不相同。
  - 睡著時 State 是 `S`，被叫醒後變 `R`。
- **Phase 2**：4 個 thread 睡在 Q1，一次 `clean(1)` 就全部叫醒（broadcast）。
- **Phase 3**：先 clean 一次，之後才進來的 waiter 必須等「第二次」clean 才會醒。`seq` 剛好增加 2，`woken_broadcast` 也增加 2，證明 `event_seq` 不是一個「永遠 ready」的旗標（non-sticky）。
- **Appendix**：三個不同的 process 各自睡在一個 queue 上，三者的 PGD 都不同（`...a88000`、`...a97000`、`...aa2000`），TGID 也各自等於自己的 PID。
- 最後 **`FINAL: PASS`**。

### 2. 重複執行（檢查 race condition）

```bash
./wq_verify_student 20
```

（請在這裡貼上截圖，最後應顯示 `FINAL: PASS (20/20)`）

### 3. Busy-wait 與 wait queue 的 CPU 使用率（不計分）

```bash
WQ_CPU_APPENDIX=1 ./wq_verify_student
```

（請在這裡貼上截圖）

在我們的開發測試中，這個測試量到 busy-wait 的 thread 約 98%～100% CPU，睡在 wait queue 上的 thread 約 0%。busy thread 的狀態是 `R`，wait queue thread 的狀態是 `S`。

---

## 三、報告問題

### Q1. 執行結果截圖

見上方「二、執行結果」。

### Q2. TID vs TGID：為什麼多個 thread 可以共用一個 TGID，但 TID 不同？

Linux 排程的基本單位是 **task**，每個 thread 在 kernel 裡都是一個獨立的 `task_struct`，各自有一個唯一的 `pid` 欄位，也就是 userspace 用 `gettid()` 拿到的 **TID**。

但 POSIX 規定同一個 process 裡的所有 thread 呼叫 `getpid()` 要拿到同一個值，所以 Linux 另外用 **TGID（Thread Group ID）** 表示「這個 task 屬於哪一個 process」。
- 用 `clone()` 帶 `CLONE_THREAD` 建立 thread 時，新的 task 會拿到一個新的 pid（TID），但 `tgid` 直接沿用建立者的。
- main thread 的 TID 就等於 TGID。

所以 `getpid()` 實際回傳的是 TGID（同一個 process 的 thread 都一樣），`gettid()` 回傳的是 TID（每個 thread 都不同）。

在我們的結果中，Phase 1、2 的所有 thread TGID 都是 1246，也就是 main thread 的 TID；但它們的 TID 是 1249～1255，各不相同。

### Q3. 為什麼同一個 process 的 thread PGD 相同，但每個 thread 仍然可以各自在 wait queue 上 block？

因為 **PGD 屬於位址空間，而等待（block）屬於 task**，兩者是不同層級的東西。

- **位址空間**：建立 thread 時帶 `CLONE_VM`，新 task 和原本的 task 共用同一個 `mm_struct`。`mm->pgd` 是 page table 的根，所以同一個 process 的 thread PGD 都相同，看到的是同一份 user 虛擬記憶體。
- **task**：每個 thread 都有自己的 `task_struct`、自己的 kernel stack、自己的狀態（`TASK_RUNNING`、`TASK_INTERRUPTIBLE` 等）和自己的暫存器內容。
- **進入 wait queue 時**：被掛到 `wait_queue_head_t` 串列上的，是一個指向「這個 task」的 `wait_queue_entry`；被設成 `TASK_INTERRUPTIBLE` 的也只有這個 task。
- **排程**：scheduler 以 task 為單位排程，所以一個 thread 睡著了，同 process 的其他 thread 還是可以照常執行。

Phase 1 就是這個情況：同一個 process 的三個 thread（PGD 都是 `0xffff3b79eeeda000`）分別睡在 Q1、Q2、Q3。`clean(1)` 只叫醒了 Q1 的那個 thread，另外兩個還在睡。

### Q4. `event_seq` 的角色：為什麼光有「喚醒」不足以完整描述「我們在等什麼」？

`wake_up_all()` 做的事只是把 queue 上的 task 改成 runnable，它**本身不帶任何「事件到底有沒有發生」的資訊**。Linux wait queue 的設計是「被叫醒之後要重新檢查條件」，原因有三個：

1. **被叫醒不一定是因為我們等的事件。** task 可能是被 signal 或其他 code path 叫醒的，所以醒來要自己確認條件是否成立。
2. **避免 lost wakeup。** 如果事件剛好發生在 task「決定要睡」和「真的睡著」之間，只靠「被叫醒」這個動作，task 可能會錯過它。有明確的條件時，`wait_event_interruptible()` 在睡之前會先檢查，條件已經成立就不睡。
3. **定義「下一次事件」。** 作業要求 non-sticky：新的 waiter 要等「下一次」clean。
   - 如果只用一個 `ready` 旗標，clean 之後旗標一直是 true，新來的人會直接通過。
   - 如果 clean 完又把旗標清回 false，又可能在 waiter 檢查之前就被清掉。
   - 用**單調遞增的 `event_seq`，加上進入時拍的 snapshot**，「seq 跟我的 snapshot 不一樣」就精確代表「我進來之後至少發生過一次 clean」。

所以 wakeup 只是「通知」，`event_seq` 才是「等待的條件本身」。Phase 3 驗證的就是這一點。

### Q5. 被喚醒之後，task 會立刻跑完剩下的 userspace 程式嗎？

**不會。**

`wake_up_all()` 只是把 task 從 `TASK_INTERRUPTIBLE`（S）改成 `TASK_RUNNING`，並放回 run queue，讓它變成 **runnable**。接下來：

1. 要等 **scheduler** 選中它，它才會真的拿到 CPU。如果 CPU 正在跑別的 task，它就要等。
2. 拿到 CPU 後，它在 kernel 裡從 `schedule()` 返回，重新檢查條件（`event_seq != snapshot`），成立才離開 `wait_event_interruptible()`。
3. 更新計數器，從 syscall 回到 userspace。
4. 執行剩下的 userspace 程式時，隨時還可能被搶占（preempt）、時間片用完、或再次 block。

整個流程是 `sleep (S) → runnable (R) → 被排程 → run`。這也是為什麼 verifier 在 clean 之後要輪詢等 `done` 旗標，而不是假設 clean 一回傳 waiter 就已經跑完了。我們的結果中，被叫醒的 thread State 顯示為 `R`，就是 runnable 的狀態。

### Q6. Busy-wait 與 State S：在 userspace 空轉和在 wait queue 上 block，本質上有什麼不同？

| | Busy-wait（`while (!flag);`） | 在 wait queue 上 block |
|---|---|---|
| task 狀態 | 一直是 `R`（running / runnable） | `S`（`TASK_INTERRUPTIBLE`） |
| 是否在 run queue 上 | 是，scheduler 會一直排它 | 否，scheduler 不會選它 |
| CPU 使用 | 吃滿一個 CPU 核心（約 100%） | 約 0%，CPU 讓給其他 task |
| 怎麼知道事件發生 | 自己一直重複讀變數 | 產生事件的一方呼叫 `wake_up_all()` 主動通知 |
| 反應延遲 | 很低（一直在看） | 要經過喚醒和排程 |
| 適合的情況 | 等待時間極短（例如 kernel 的 spinlock） | 等待時間長或不確定 |

busy-wait 會浪費 CPU 時間和電力，還會搶走其他 task 的執行時間，甚至包括負責產生事件的那個 task，反而讓事件更晚發生。block 則是把「何時該醒」交給 kernel，等待期間完全不佔 CPU。

`WQ_CPU_APPENDIX=1` 的量測結果也證實了這一點：busy-wait thread 約 100% CPU，狀態 `R`；wait queue thread 約 0%，狀態 `S`。

### Q7. 為什麼 `event_seq` 要在 `wake_up_all()` 之前遞增？

因為被叫醒的 waiter 會**重新檢查條件**。如果順序反過來，先 wake 再 `seq++`，可能發生下面的情況：

```
waiter (CPU0)                          cleaner (CPU1)
------------------------------------   ------------------------------------
snapshot = 5，睡在 wq 上
                                       wake_up_all()      ← 先叫醒
被叫醒，檢查 event_seq(5) != 5 ？
→ 條件不成立，又睡回去
                                       event_seq = 6      ← 才更新
                                       （之後不會再呼叫 wake_up_all）
永遠睡著 → lost wakeup，程式卡死
```

先遞增再喚醒，就能保證「被這次 wake 叫醒的 waiter，檢查條件時一定看得到新的值」。我們用 `atomic64_inc_return()` 遞增，它帶 full memory barrier；`wake_up_all()` 內部取 wait queue 的 spinlock 也提供了 ordering，確保其他 CPU 上的 waiter 看得到更新後的 `event_seq`。

---

## 四、遇到的問題與心得

1. **arm64 的 syscall table。** 我們的 VM 是 arm64，一開始照 x86 的做法只改 `syscall_64.tbl`，verifier 一直顯示 `Function not implemented`。用 `sudo grep wait_queue /proc/kallsyms` 檢查，發現函式名稱是 `__arm64_sys_...`，函式確實有編進 kernel，問題出在沒有登記進 arm64 的 syscall table。改 `include/uapi/asm-generic/unistd.h`，並把 `__NR_syscalls` 從 450 改成 454 之後就正常了。
2. **操作順序的重要性。** 「先 snapshot 再 `active_waiters++`」和「先 `event_seq++` 再 `wake_up_all()`」這兩個順序一旦弄反，就可能出現 lost wakeup，而且只有在特定的執行時序下才會發生，很難重現。這讓我們理解 wait queue 為什麼一定要搭配明確的條件一起用。
3. （可以補充你們自己的心得）
