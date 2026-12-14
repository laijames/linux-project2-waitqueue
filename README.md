# 2026 Linux Project 2：Wait Queues（廣播喚醒）與 Thread Identity

> 作業原文：<https://hackmd.io/@AvrilChen/rJ7ev36Rzl>
> 本 repo 提供：kernel 端完整實作、一鍵套用腳本、官方 verifier、逐步操作手冊、報告題目參考答案。

---

## 目錄

1. [這份作業在做什麼（白話版）](#1-這份作業在做什麼白話版)
2. [需要先懂的觀念](#2-需要先懂的觀念)
3. [Repo 結構](#3-repo-結構)
4. [環境需求](#4-環境需求)
5. [快速開始（照著打就能做完）](#5-快速開始照著打就能做完)
6. [手動修改 kernel 的每一步（不用腳本時）](#6-手動修改-kernel-的每一步不用腳本時)
7. [程式碼逐段解說](#7-程式碼逐段解說)
8. [執行 verifier 與看懂輸出](#8-執行-verifier-與看懂輸出)
9. [常見錯誤與排除](#9-常見錯誤與排除)
10. [報告與 Demo 準備](#10-報告與-demo-準備)
11. [繳交規定與時程](#11-繳交規定與時程)
12. [本實作的測試紀錄](#12-本實作的測試紀錄)

---

## 1. 這份作業在做什麼（白話版）

一個 thread 如果要「等某件事發生」，最笨的做法是寫個 `while (!ready) {}` 一直空轉（busy-wait），這會把 CPU 吃到 100%。
Linux 的正確做法是 **wait queue**：讓 thread 進入睡眠（狀態 `S`），CPU 交給別人用；等事件發生時再把它叫醒。

這份作業要你 **在 Linux kernel 裡新增 4 個 system call**：

| System call | 作用 |
|---|---|
| `enter_wait_queue(q)` | 呼叫的 thread 在第 `q` 號 queue（1、2、3）上**睡覺**，直到「下一次」有人 clean 這個 queue |
| `clean_wait_queue(q)` | 把第 `q` 號 queue 的 `event_seq` 加 1，然後**叫醒這個 queue 上所有人**（廣播） |
| `get_wait_queue_stats(&stats)` | 把各種計數器填進 `struct my_queue_stats` 給 verifier 檢查 |
| `my_get_thread_kernel_info(&rec)` | 回報呼叫者的 TID、TGID、`task_struct` 位址、kernel stack 位址、PGD 位址 |

最後用助教給的 `wq_verify_student.c` 跑測試，全部 `PASS` 就拿到實作分數；另外還有書面報告和現場 Demo 問答（佔 40%）。

---

## 2. 需要先懂的觀念

### 2.1 Wait queue 與「條件」

```
enter_wait_queue(q):                     clean_wait_queue(q):
  snap = event_seq[q]                      event_seq[q]++        ← 先改條件
  睡覺，直到 event_seq[q] != snap          wake_up_all(&wq[q])   ← 再叫醒
```

- **wake_up_all() 只是把 task 從 S 變成 R（runnable）**，被叫醒的人會「重新檢查條件」，條件成立才離開；不成立就繼續睡。
- 所以一定要有一個明確的條件，這裡就是 `event_seq`。
- **非黏著（non-sticky）**：clean 過後才新來的 waiter，snapshot 拍到的是「新的」seq，必須等「下一次」clean 才會醒。`event_seq` 不是一個「永遠 ready」的旗標。

### 2.2 Task 狀態

```
執行中 (R) ──enter_wait_queue──▶ 睡眠 (S, TASK_INTERRUPTIBLE)
   ▲                                      │
   │ scheduler 挑到它                      │ clean → wake_up_all
   └────────── runnable (R) ◀─────────────┘
```

被叫醒 ≠ 立刻跑完。被叫醒只是變成 runnable，**什麼時候真的上 CPU 由 scheduler 決定**。

### 2.3 Thread identity

| 欄位 | 同一個 process 的不同 thread | 不同 process |
|---|---|---|
| TGID（= `getpid()`） | **相同** | 不同 |
| PGD（`mm->pgd`，page table 根） | **相同**（共用位址空間） | 不同 |
| TID（= `gettid()`） | 不同 | 不同 |
| `task_struct *`（process descriptor） | 不同 | 不同 |
| kernel stack | 不同 | 不同 |

Linux 裡「thread」和「process」都是一個 `task_struct`；同 process 的 thread 只是共用 `mm_struct`（所以 PGD 一樣）。等待是以 **task** 為單位，所以同 process 的不同 thread 可以各自睡在不同 queue 上。

---

## 3. Repo 結構

```
.
├── README.md                       ← 本手冊
├── kernel/mycall/
│   ├── my_wait_queue.c             ← 4 個 syscall 的實作（重點）
│   ├── my_queue_stats.h            ← 課程提供的共用 header（不可改 layout）
│   └── Makefile                    ← obj-y := my_wait_queue.o
├── verifier/
│   ├── wq_verify_student.c         ← 課程提供的官方 verifier
│   └── my_queue_stats.h            ← 同一份 header（userspace 用）
├── scripts/
│   └── apply_to_kernel.sh          ← 一鍵把 syscall 加進 kernel 原始碼
└── docs/
    ├── report-hackmd.md            ← 完整報告（HackMD 格式）
    └── report-answers.md           ← 報告 7 題的參考答案 + Demo 可能被問的問題
```

---

## 4. 環境需求

- 作業驗證環境：**Ubuntu 22.04 + Linux 5.15.135**
- **先確認你的 VM 是哪種 CPU 架構**（非常重要，兩種架構登記 syscall 的檔案不一樣）：

```bash
uname -m
```

| 輸出 | 架構 | 常見情況 | syscall 要登記在 |
|---|---|---|---|
| `x86_64` | x86_64 | Windows / Intel Mac 上的 VirtualBox、VMware | `arch/x86/entry/syscalls/syscall_64.tbl` |
| `aarch64` | **arm64** | **M 系列 Mac 上的 UTM / Parallels / VMware Fusion** | `include/uapi/asm-generic/unistd.h` |

> ⚠️ 在 arm64 上只改 `syscall_64.tbl` 是**沒用的**（arm64 根本不會讀那個檔），結果會是 syscall 函式有編進 kernel，但 verifier 跑出 `FATAL: stats failed: Function not implemented`。
- 建議 VM：4 核以上、8 GB RAM、**硬碟剩 40 GB 以上**（編 kernel 很吃空間）
- 編譯工具：

```bash
sudo apt update
```

```bash
sudo apt install -y build-essential libncurses-dev bison flex libssl-dev libelf-dev bc dwarves git wget
```

> **關於 syscall 編號**：在 5.15 上 `450~453` 是空的，剛好就是 verifier 的預設值，直接用即可。
> 如果你用的是 **6.x kernel**，450 之後已被 `set_mempolicy_home_node`、`cachestat` 等占用，必須換號碼（例如 6.8 可用 `462~465`），並在編譯 verifier 時用 `-D` 指定（見 §8.1）。

---

## 5. 快速開始（照著打就能做完）

### Step 1：取得本 repo 與 kernel 原始碼

```bash
cd ~
git clone <你的 repo 網址> linux-project2-waitqueue
```

```bash
wget https://cdn.kernel.org/pub/linux/kernel/v5.x/linux-5.15.135.tar.xz
```

```bash
tar xf linux-5.15.135.tar.xz
```

> 如果你 Project 1 已經有一份改過的 kernel 原始碼，**直接用那份就好**，不用重新下載，下面的腳本會把東西「加上去」而不會動到你原本的 syscall（但要確認編號沒撞到，腳本也會幫你檢查）。

### Step 2：把 syscall 加進 kernel（一行指令）

```bash
~/linux-project2-waitqueue/scripts/apply_to_kernel.sh ~/linux-5.15.135 450
```

腳本會自動用 `uname -m` 判斷架構（也可以在最後加 `x86_64` 或 `arm64` 強制指定），然後：
1. 把 `kernel/mycall/` 複製到 kernel 原始碼的 `kernel/mycall/`
2. 在 `kernel/Makefile` 加上 `obj-y += mycall/`
3. 登記 450~453 四個 syscall 編號：
   - x86_64：`arch/x86/entry/syscalls/syscall_64.tbl`
   - arm64：`include/uapi/asm-generic/unistd.h`（同時把 `__NR_syscalls` 從 450 改成 454）
4. 在 `include/linux/syscalls.h` 加上函式宣告

若編號已被占用，腳本會直接報錯並告訴你是誰占用，換一個起始號碼重跑即可。腳本可以重複執行，不會重複加入。

### Step 3：設定 kernel config

```bash
cd ~/linux-5.15.135
```

```bash
cp /boot/config-$(uname -r) .config
```

```bash
scripts/config --set-str SYSTEM_TRUSTED_KEYS "" --set-str SYSTEM_REVOCATION_KEYS "" --disable DEBUG_INFO
```

```bash
make olddefconfig
```

> - 清空 `SYSTEM_TRUSTED_KEYS` / `SYSTEM_REVOCATION_KEYS`：不然會因為找不到 Ubuntu 的 `debian/canonical-certs.pem` 而編譯失敗。
> - 關掉 `DEBUG_INFO`：大幅減少編譯時間與硬碟用量。
> - （可選、更快）執行 `make localmodconfig`，只編目前有載入的 module。在 VM 裡通常沒問題，但若之後缺 driver 開不了機，就改回用完整 config。

### Step 4：編譯（會花 20 分鐘到數小時，看 CPU 數）

```bash
make -j$(nproc)
```

看到最後沒有 `error` 且出現 `Kernel: arch/x86/boot/bzImage is ready` 就是成功。

### Step 5：安裝並重開機

```bash
sudo make modules_install
```

```bash
sudo make install
```

```bash
sudo update-grub
```

```bash
sudo reboot
```

> 如果開機沒有出現 GRUB 選單，可以編輯 `/etc/default/grub`，設定 `GRUB_TIMEOUT_STYLE=menu`、`GRUB_TIMEOUT=10`，再 `sudo update-grub`。開機時選 *Advanced options for Ubuntu* → `5.15.135`。

重開機後確認：

```bash
uname -r
```

應該顯示 `5.15.135`。

### Step 6：編譯並執行 verifier

```bash
cd ~/linux-project2-waitqueue/verifier
```

```bash
gcc -std=gnu11 -Wall -Wextra -O2 wq_verify_student.c -o wq_verify_student -pthread
```

```bash
./wq_verify_student
```

最後看到 `FINAL: PASS` 就完成實作部分 🎉。也可以看 busy-wait 與 wait queue 的 CPU 使用率比較（不計分）：

```bash
WQ_CPU_APPENDIX=1 ./wq_verify_student
```

### 之後只改了 `my_wait_queue.c` 怎麼辦？

不用重編整個 kernel，make 會自動只重編有變動的部分：

```bash
cp ~/linux-project2-waitqueue/kernel/mycall/my_wait_queue.c ~/linux-5.15.135/kernel/mycall/
```

```bash
cd ~/linux-5.15.135 && make -j$(nproc) && sudo make install && sudo reboot
```

---

## 6. 手動修改 kernel 的每一步（不用腳本時）

以下路徑都相對於 kernel 原始碼根目錄（例如 `~/linux-5.15.135`）。

### 6.1 放原始碼

```bash
mkdir -p kernel/mycall
```

```bash
cp ~/linux-project2-waitqueue/kernel/mycall/* kernel/mycall/
```

`kernel/mycall/Makefile` 內容：

```make
obj-y := my_wait_queue.o
```

### 6.2 `kernel/Makefile`

在檔案最後加一行：

```make
obj-y += mycall/
```

### 6.3（x86_64）`arch/x86/entry/syscalls/syscall_64.tbl`

> arm64 請跳到 [6.3b](#63barm64includeuapiasm-genericunistdh)。

在 `449 common futex_waitv sys_futex_waitv` 那行**下面**（一定要在 512 開始的 x32 區段之前）加入：

```
450	common	get_wait_queue_stats		sys_get_wait_queue_stats
451	common	enter_wait_queue		sys_enter_wait_queue
452	common	clean_wait_queue		sys_clean_wait_queue
453	common	my_get_thread_kernel_info	sys_my_get_thread_kernel_info
```

> 第三欄是名字、第四欄是 entry point，會對應到 `SYSCALL_DEFINEx(名字, ...)` 產生的 `sys_名字`，兩邊名字必須一致。

### 6.3b（arm64）`include/uapi/asm-generic/unistd.h`

arm64 沒有 `.tbl` 檔，syscall 表是由這個 header 用 `__SYSCALL()` 巨集產生的。找到檔案中段這幾行（5.15 的最後一個 syscall 是 449 `futex_waitv`）：

```c
#define __NR_futex_waitv 449
__SYSCALL(__NR_futex_waitv, sys_futex_waitv)

#undef __NR_syscalls
#define __NR_syscalls 450
```

改成：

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

> - **`__NR_syscalls` 一定要改成 454**：它決定 syscall 表的大小，沒改的話 450 以上的號碼會被當成不存在 → `Function not implemented`。
> - `__SYSCALL(編號, sys_名字)` 裡的 `sys_名字` 要和 `SYSCALL_DEFINEx(名字, ...)` 一致；arm64 會自動對應到 `__arm64_sys_名字`。
> - 改完要**重新編譯並安裝**，`make` 會因為 header 變動而重編很多檔案，屬正常現象。

### 6.4 `include/linux/syscalls.h`

在檔案最後的 `#endif` 前面加入：

```c
struct my_queue_stats;
asmlinkage long sys_get_wait_queue_stats(struct my_queue_stats __user *u_stats);
asmlinkage long sys_enter_wait_queue(int queue_id);
asmlinkage long sys_clean_wait_queue(int queue_id);
asmlinkage long sys_my_get_thread_kernel_info(void __user *user_buf);
```

然後回到 [Step 3](#step-3設定-kernel-config) 繼續。

---

## 7. 程式碼逐段解說

完整程式見 [`kernel/mycall/my_wait_queue.c`](kernel/mycall/my_wait_queue.c)。

### 7.1 資料結構

```c
struct my_queue {
	wait_queue_head_t wq;      // Linux 原生 wait queue
	atomic64_t event_seq;      // 等待條件：廣播序號
	atomic_t active_waiters;   // 目前睡在這裡的 task 數  → q_active[i]
	atomic_t woken_broadcast;  // 成功 clean 的次數       → q_woken_broadcast[i]
};
static struct my_queue custom_queues[3] = { MY_QUEUE_INIT(0), ... };

static atomic64_t global_wait_attempts;   // → wait_attempts
static atomic64_t global_waiter_returns;  // → waiter_returns
static atomic64_t global_wake_calls;      // → wake_calls
```

- `wait_queue_head_t` 用 `__WAIT_QUEUE_HEAD_INITIALIZER(custom_queues[i].wq)` **就地靜態初始化**。不能先在函式裡宣告一個 local 的 head 再複製進陣列——裡面的 `list_head` 會指回已經消失的 stack。
- 全部用 kernel atomic，**完全不需要 spinlock**，也就不會有「拿著 spinlock 去睡覺」的 bug。

### 7.2 `enter_wait_queue(q)`

```c
if (!q) return -EINVAL;                 // 1. 先驗證 queue_id，非法就直接走，不碰任何計數器
atomic64_inc(&global_wait_attempts);
snap = atomic64_read(&q->event_seq);    // 2. 先 snapshot
atomic_inc(&q->active_waiters);         // 3. 再宣告「我在等」
ret = wait_event_interruptible(q->wq, atomic64_read(&q->event_seq) != snap);
atomic_dec(&q->active_waiters);         // 4. 不管怎麼醒來都要還原
atomic64_inc(&global_waiter_returns);
return ret ? -EINTR : 0;
```

**為什麼 snapshot 要在 `active_waiters++` 之前？**
verifier 是看到 `q_active == 1` 才呼叫 clean 的。如果順序反過來，可能發生：active 先 +1 → verifier 馬上 clean（seq 變 1）→ 這時才 snapshot 拍到 1 → 永遠等不到 → 卡死。

**`wait_event_interruptible()` 怎麼避免 lost wakeup？**
它的內部流程是：「把自己掛上 queue 並設成 `TASK_INTERRUPTIBLE`」→「檢查條件」→ 條件不成立才 `schedule()`。因為「掛上 queue」在「檢查條件」之前，clean 就算剛好發生在中間，`wake_up_all()` 也會把狀態改回 running，`schedule()` 不會真的睡死。

**被 signal 打斷**：`wait_event_interruptible` 回傳 `-ERESTARTSYS`，這裡轉成 `-EINTR`，避免 kernel 自動重啟 syscall 時又重新 snapshot、重複計 `wait_attempts`。作業說明允許這兩種做法。

### 7.3 `clean_wait_queue(q)`

```c
if (!q) return -EINVAL;
atomic64_inc_return(&q->event_seq);   // 先改條件（_return 版本帶 full memory barrier）
atomic_inc(&q->woken_broadcast);      // 每次成功 clean 都 +1，即使沒有 waiter
atomic64_inc(&global_wake_calls);
wake_up_all(&q->wq);                  // 再廣播叫醒
return 0;
```

**為什麼一定要先 `event_seq++` 再 `wake_up_all()`？** 如果先叫醒，waiter 醒來檢查條件時 seq 可能還沒改，它會以為條件不成立又睡回去；而 clean 之後也不會再叫它一次 → 永遠睡死（lost wakeup）。

### 7.4 `get_wait_queue_stats(&stats)`

直接採用作業提供的 template：`memset` 清零 → 讀計數器 → 填 `version`/`size`/`tid`/`tgid` → `copy_to_user()`，失敗回 `-EFAULT`；`NULL` 指標回 `-EINVAL`。

### 7.5 `my_get_thread_kernel_info(&rec)`

| 欄位 | 填什麼 | 說明 |
|---|---|---|
| `pid` | `task_pid_vnr(current)` | TID；`_vnr` 版本會考慮 PID namespace，和 `gettid()` 一致 |
| `tgid` | `task_tgid_vnr(current)` | TGID，和 `getpid()` 一致 |
| `process_descriptor_address` | `current` | 這個 task 的 `struct task_struct *` |
| `kernel_mode_stack_address` | `task_stack_page(current)` | kernel stack 的 **base**，不是當下的 `%rsp` |
| `pgd_table_address` | `current->mm->pgd`（`mm` 為 NULL 時用 `active_mm`） | page global directory 的 kernel 虛擬位址，**不是**實體位址/CR3 |

成功回傳 `1`（> 0），`NULL` 回 `-EINVAL`，`copy_to_user` 失敗回 `-EFAULT`。

### 7.6 作業規則對照表

| 作業要求 | 本實作 |
|---|---|
| queue_id 只能是 1~3，非法回錯誤且不改任何狀態 | `get_queue()` 驗證在最前面，失敗直接 `-EINVAL` |
| 三個 queue 互相獨立 | 每個 queue 各自的 `wq` 與 `event_seq` |
| 廣播喚醒 | `wake_up_all()` |
| 非黏著事件 | 每次 enter 都重新 snapshot |
| 先更新 seq 再 wake | `atomic64_inc_return()` → `wake_up_all()` |
| 用 atomic 而非 `event_seq++` | 全部 `atomic64_t` / `atomic_t` |
| 不可直接解參考 user pointer | 只用 `copy_to_user()` |
| 填欄位前先 memset | 兩個 struct 都有 `memset` |
| 被 signal 打斷也要更新計數 | 醒來後無條件 `active_waiters--`、`waiter_returns++` |

---

## 8. 執行 verifier 與看懂輸出

### 8.1 syscall 編號不是 450~453 時

verifier 用 `#ifndef` 定義編號，所以可以直接在編譯時覆寫，不用改原始碼：

```bash
gcc -std=gnu11 -Wall -Wextra -O2 -DNR_GET_STATS=462 -DNR_ENTER=463 -DNR_CLEAN=464 -DNR_KINFO=465 wq_verify_student.c -o wq_verify_student -pthread
```

（作業說明是要你改 `wq_verify_student.c` 裡的 `#define`，兩種方式效果一樣。Demo 時助教會用自己的程式，記得告訴助教你的編號。）

### 8.2 每個 Phase 在測什麼

| Phase | 測試內容 | 常見失敗原因 |
|---|---|---|
| Preflight | `version`/`size`/`tid`/`tgid` 正確、kinfo 指標合法、queue 3 能睡能醒 | header layout 被改、syscall 編號錯、kinfo 回傳值不是 > 0 |
| 0 Invalid | `q = 0, 4, -1, 100` 要失敗；`stats(NULL)`、`kinfo(NULL)` 要失敗；失敗時不能改 `q_event_seq` / `q_active` | 先動計數器才驗證 queue_id |
| 1 Isolation | 3 個 thread 各睡在 Q1/Q2/Q3，clean(1) 只能叫醒 Q1… 並檢查同 process 的 TGID/PGD 相同、TID/Task/KStack 不同 | 三個 queue 共用同一個 wait_queue_head 或同一個 seq |
| 2 Broadcast | 4 個 thread 睡在 Q1，一次 clean(1) 全部要醒 | 用了 `wake_up()`/exclusive wait 只叫醒一個 |
| 3 Non-sticky | 先 clean(1)，再讓新 thread enter(1)，它必須等「第二次」clean 才醒；`seq` 要剛好 +2 | 用 flag 而不是 snapshot 比較 |
| Appendix Multi-process | fork 3 個 child 各睡一個 queue，PGD 必須彼此不同 | PGD 填錯（例如填成 `pgd_offset` 或固定值） |

### 8.3 預期輸出（節錄）

```
================================================================
 2026 Linux Project 2 Verifier
================================================================
NR: stats=450 enter=451 clean=452 kinfo=453
...
[Main] TID=1234 TGID=1234 Task=0xffff... PGD=0xffff... KStack=0xffffc9...

[Phase 0] Invalid queue_id / NULL pointer
  q=0     enter=-1  clean=-1  (expect both < 0)
  ...
RESULT: PASS

[Phase 1] Isolation + same-process identity (Q1/Q2/Q3)
  before wake (same TGID+PGD, distinct TID/Task/KStack)
  ID  TID     TGID    Q  St  ret  Task               PGD                KStack
  1   1235    1234    1  S   n/a  0xffff...a000      0xffff...6000      0xffffc900...
  ...
RESULT: PASS
...
 FINAL: PASS
```

> userspace 透過 `syscall()` 看到的失敗回傳值是 `-1`（真正的錯誤碼在 `errno`），所以 Phase 0 顯示 `-1` 是正常的。

可以重複跑多次抓 race condition（例如跑 20 次）：

```bash
./wq_verify_student 20
```

VM 很慢導致 timeout 時，可以把所有逾時放大：

```bash
WQ_TIMEOUT_SCALE=3 ./wq_verify_student
```

---

## 9. 常見錯誤與排除

| 症狀 | 原因 / 解法 |
|---|---|
| 編譯時 `No rule to make target 'debian/canonical-certs.pem'` | 沒清空 `SYSTEM_TRUSTED_KEYS`/`SYSTEM_REVOCATION_KEYS`，見 Step 3 |
| 編譯時 `BTF: .tmp_vmlinux.btf: pahole is not available` | 安裝 `dwarves`，或 `scripts/config --disable DEBUG_INFO_BTF` |
| `No space left on device` | 硬碟不夠，擴大 VM 磁碟，或關掉 `DEBUG_INFO`，或用 `make localmodconfig` |
| verifier：`FATAL: stats failed: Function not implemented` | ① 開的不是新 kernel（`uname -r` 確認）② verifier 編號和 syscall 表不一致 ③ **arm64 VM 卻只改了 `syscall_64.tbl`**：用 `sudo grep wait_queue /proc/kallsyms` 若看到 `__arm64_sys_...` 就是這個情況，請照 [6.3b](#63barm64includeuapiasm-genericunistdh) 改 `unistd.h` 後重編 |
| `FATAL: ABI mismatch` | `my_queue_stats.h` 的 layout 被改過，或 kernel / verifier 用了不同版本的 header |
| `FATAL: tid/tgid mismatch` / `pid/tgid mismatch` | 用了 `current->pid` 而在 container/PID namespace 裡跑；改用 `task_pid_vnr()` / `task_tgid_vnr()` |
| `FATAL: kinfo incomplete or invalid kernel pointers` | kinfo 沒回傳 > 0，或某個指標是 0 / 是 userspace 位址 / 兩個欄位填成同一個值 |
| `FATAL: another verifier holds /tmp/wq_verify_global.lock` | 前一個 verifier 還在跑（或卡住），`pkill wq_verify` 後再試 |
| 某 phase 卡住到 `FATAL: watchdog` | 典型是 lost wakeup：檢查「先 snapshot 再 active++」、「先 seq++ 再 wake_up_all」 |
| `[WARN] ... not in State S (possible busy-wait)` | 只是觀察用、不扣分；但若一直出現，代表你可能沒有真的用 wait queue 睡 |
| `[WARN] woken_broadcastΔ=...` | `q_woken_broadcast` 要在**每次成功 clean** 都 +1，不是加「被叫醒的人數」 |
| dmesg 出現 `BUG: sleeping function called from invalid context` | 在拿著 spinlock 的時候呼叫了 `wait_event_interruptible()` |
| `BUG: unable to handle page fault` 指到 syscall | 直接解參考了 user pointer，改用 `copy_to_user()` |

查看 kernel 訊息：

```bash
sudo dmesg | tail -50
```

---

## 10. 報告與 Demo 準備

報告需包含（用 **HackMD** 撰寫，把網址交到 eeclass）：

1. **組員姓名與學號**
2. **原始碼**：貼 `kernel/mycall/my_wait_queue.c`（也可以附上 syscall table 等修改）
3. **執行結果截圖**：`./wq_verify_student` 的完整終端機輸出（建議也附 `WQ_CPU_APPENDIX=1` 的結果）
4. **報告問題的回答**（共 7 題，見下）

報告問題：
1. 附上執行結果截圖
2. **TID vs TGID**：為什麼多個 thread 可以共用一個 TGID、但 TID 不同？
3. **共用位址空間 vs 各自等待**：為什麼同 process 的 thread PGD 相同，卻可以各自在 wait queue 上 block？
4. **`event_seq` 的角色**：為什麼光有「喚醒」不足以完整描述「我們在等什麼」？
5. **喚醒之後**：被叫醒是否代表 task 立刻跑完剩下的 userspace 程式？
6. **Busy-wait vs State S**：在 userspace 空轉和在 wait queue 上 block 本質上有什麼不同？
7. 為什麼 `event_seq` 要在 `wake_up_all()` **之前**遞增？

👉 完整報告（HackMD 格式，可直接貼到 HackMD）：[`docs/report-hackmd.md`](docs/report-hackmd.md)

👉 參考答案與 Demo 常見追問整理在 [`docs/report-answers.md`](docs/report-answers.md)。**請用自己的話改寫**，Demo 時助教會現場追問，40% 成績取決於你能不能講清楚。

---

## 11. 繳交規定與時程

| 項目 | 時間 |
|---|---|
| 報告截止 | **12/15 23:59**（遲交不收！） |
| 現場 Demo | **12/18**（必須到場） |

- Demo 時助教會跑他們自己寫的測試程式（類似 verifier），並問你實作與 OS 觀念問題（佔 40%）。
- 通過官方 verifier = 實作部分的分數；報告與 Demo 問答另外計分。

---

## 12. 本實作的測試紀錄

> 本 repo 的程式碼在以下環境實際編譯並跑過官方 verifier（包含作業指定的 Ubuntu 22.04 / Linux 5.15.135）：

- Kernel：Ubuntu `linux-source-6.8.0`（6.8.12，x86_64 defconfig），用 QEMU（4 vCPU）開機
  - 因為 6.8 的 450~453 已被占用，測試時使用 `462~465`（`apply_to_kernel.sh <dir> 462`）
  - 本實作用到的 API（`wait_event_interruptible`、`wake_up_all`、`atomic64_*`、`task_stack_page`、`task_pid_vnr`、`copy_to_user`）在 5.15 與 6.8 完全相同
- 結果：
  - 單次執行：Phase 0~3 與 Multi-process 全部 `RESULT: PASS`，`FINAL: PASS`
  - `./wq_verify_student 20`：**`FINAL: PASS (20/20)`**，無任何 WARN
  - CPU appendix：`busy≈99.9%  wait-queue≈0.0%`
- **arm64**：同一份程式碼以 `apply_to_kernel.sh <dir> 462 arm64` 套用，交叉編譯 6.8 arm64 kernel，用 `qemu-system-aarch64 -M virt`（4 vCPU）開機：
  - 單次執行 `FINAL: PASS`，`./wq_verify_student 10` → **`FINAL: PASS (10/10)`**
  - CPU appendix：`busy≈97.8%  wait-queue≈0.0%`
- ✅ **作業指定環境實機通過**：Ubuntu 22.04 + **Linux 5.15.135（arm64 VM，`uname -r` = `5.15.135-hw`）**，syscall 編號 450~453，官方 verifier Phase 0~3 與 Multi-process 全部 `RESULT: PASS`，**`FINAL: PASS`**，無任何 WARN。

<details>
<summary>完整輸出（QEMU / 6.8.12）</summary>

```
================================================================
 2026 Linux Project 2 Verifier
================================================================
NR: stats=462 enter=463 clean=464 kinfo=465
Legend: TID TGID Q St ret | Task=task_struct* | PGD | KStack
Same process -> same TGID+PGD; different TID+Task+KStack
RESULT / FINAL are scored; State S/R is observational only
[Main] TID=74 TGID=74 Task=0xffff95200192c740 PGD=0xffff952001390000 KStack=0xffffae14402b0000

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
  1   76      74      1  S   n/a  0xffff9520013eaac0 0xffff952001390000 0xffffae1440298000
  2   77      74      2  S   n/a  0xffff9520013eb900 0xffff952001390000 0xffffae14402b8000
  3   78      74      3  S   n/a  0xffff9520013ec740 0xffff952001390000 0xffffae14402c0000
  isolation of clean(1)/clean(2)/clean(3) OK
  after wake
  ID  TID     TGID    Q  St  ret  Task               PGD                KStack
  1   76      74      1  R   0    0xffff9520013eaac0 0xffff952001390000 0xffffae1440298000
  2   77      74      2  R   0    0xffff9520013eb900 0xffff952001390000 0xffffae14402b8000
  3   78      74      3  R   0    0xffff9520013ec740 0xffff952001390000 0xffffae14402c0000
RESULT: PASS

[Phase 2] Broadcast (N waiters on Q1) + identity
  before clean
  ID  TID     TGID    Q  St  ret  Task               PGD                KStack
  1   79      74      1  S   n/a  0xffff9520013ed580 0xffff952001390000 0xffffae14402c8000
  2   80      74      1  S   n/a  0xffff9520013ee3c0 0xffff952001390000 0xffffae14402d0000
  3   81      74      1  S   n/a  0xffff9520013e9c80 0xffff952001390000 0xffffae14402d8000
  4   82      74      1  S   n/a  0xffff9520013e8e40 0xffff952001390000 0xffffae14402e0000
  after clean
  ID  TID     TGID    Q  St  ret  Task               PGD                KStack
  1   79      74      1  R   0    0xffff9520013ed580 0xffff952001390000 0xffffae14402c8000
  2   80      74      1  R   0    0xffff9520013ee3c0 0xffff952001390000 0xffffae14402d0000
  3   81      74      1  R   0    0xffff9520013e9c80 0xffff952001390000 0xffffae14402d8000
  4   82      74      1  R   0    0xffff9520013e8e40 0xffff952001390000 0xffffae14402e0000
RESULT: PASS

[Phase 3] Non-sticky event_seq
  waiting: done=0 state=S
  Δ attempts=1  returns=1  seq=2  woken_broadcast=2
RESULT: PASS

[Appendix] Multi-process (distinct PGDs)
  (task/kstack VAs may be reused after earlier threads exit)
  q=1 pid=84 tgid=84 ret=0 task=0xffff9520013e8e40 pgd=0xffff952001a14000 kstack=0xffffae14402e0000
  q=2 pid=85 tgid=85 ret=0 task=0xffff9520013ed580 pgd=0xffff952001a0e000 kstack=0xffffae14402e8000
  q=3 pid=86 tgid=86 ret=0 task=0xffff9520013e9c80 pgd=0xffff952001a0c000 kstack=0xffffae14402f0000
  summary pgd : 0xffff952001a14000 | 0xffff952001a0e000 | 0xffff952001a0c000
  summary tgid: 84 | 85 | 86
RESULT: PASS

================================================================
 FINAL: PASS
================================================================

[Appendix][INFO] Busy-wait vs wait-queue CPU (~2s)
  busy_tid=87 st=R | wq_tid=88 st=S
  ~2.0s CPU: busy≈99.9%  wait-queue≈0.0%
```
</details>

---

## 授權

`kernel/mycall/my_wait_queue.c` 為 Linux kernel 程式碼，採 GPL-2.0。
`verifier/` 與 `my_queue_stats.h` 為課程提供之檔案，版權屬原作者。
