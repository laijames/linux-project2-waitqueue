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
