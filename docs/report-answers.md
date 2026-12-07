# 報告問題參考答案 & Demo 準備

> ⚠️ 這是參考答案，**請用自己的話改寫**後再放進 HackMD 報告。Demo 時助教會追問，背答案很容易被問倒，重點是理解。

---

## Q1. 執行結果截圖

在新 kernel 上執行：

```bash
./wq_verify_student
```

```bash
WQ_CPU_APPENDIX=1 ./wq_verify_student
```

截圖重點：
- 每個 Phase 的 `RESULT: PASS` 與最後的 `FINAL: PASS`
- Phase 1/2 的表格：同一 process 的 thread **TGID、PGD 相同**，**TID、Task、KStack 不同**
- Appendix multi-process：三個 child 的 **PGD 都不同**
- CPU appendix：busy-wait 約 100%、wait queue 約 0%
- 建議再附一張 `uname -r` 證明是在自己編的 kernel 上跑

---

## Q2. TID vs TGID：為什麼多個 thread 可以共用一個 TGID、但 TID 不同？

在 Linux 中，**排程的基本單位是 task**，每個 thread 都是一個獨立的 `task_struct`，各自有一個唯一的 `pid` 欄位（userspace 稱為 **TID**，用 `gettid()` 取得）。

POSIX 要求「同一個 process 的所有 thread 呼叫 `getpid()` 要得到同一個值」，所以 Linux 另外用 **TGID（Thread Group ID）** 表示「這群 thread 屬於哪個 process」。用 `clone(CLONE_THREAD | ...)` 建立 thread 時，新的 task 會拿到新的 pid（TID），但 `tgid` 沿用建立者的 tgid。第一個 thread（main thread）的 TID == TGID。

因此：
- `getpid()` 回傳的其實是 **TGID** → 同 process 的 thread 都一樣
- `gettid()` 回傳的是 **TID（task 的 pid）** → 每個 thread 不同

在 verifier 輸出中可以看到 Phase 1/2 的 thread TGID 欄位全部等於 main thread 的 TID，而 TID 欄位各不相同。

---

## Q3. 為什麼同一個 process 的 thread PGD 相同，但每個 thread 仍可以各自在 wait queue 上 block？

**PGD 屬於位址空間（`mm_struct`），wait 屬於 task（`task_struct`）**，兩者是不同層級的東西：

- 建立 thread 時使用 `CLONE_VM`，新的 task 和原本的 task **共用同一個 `mm_struct`**，所以 `current->mm->pgd`（page table 的根）是同一個，看到的是同一份 user 虛擬記憶體。
- 但每個 thread 都有自己的 `task_struct`、自己的 kernel stack、自己的 `state`（`TASK_RUNNING` / `TASK_INTERRUPTIBLE`）、自己的暫存器內容。
- 進入 wait queue 時，被掛進 `wait_queue_head_t` 串列的是一個指向**該 task** 的 `wait_queue_entry`，被設成 `TASK_INTERRUPTIBLE` 的也只有**該 task**。scheduler 是以 task 為單位排程的，所以一個 thread 睡著，同 process 的其他 thread 仍然可以照常執行。

Phase 1 正好示範這點：同一個 process 的 3 個 thread（PGD 相同）分別睡在 Q1、Q2、Q3，clean(1) 只叫醒 Q1 那個 thread，其他兩個繼續睡。

---

## Q4. `event_seq` 的角色：為什麼光有「喚醒」不足以完整描述「我們在等什麼」？

`wake_up_all()` 只做一件事：把 queue 上的 task 狀態改成 runnable。它**沒有攜帶任何「事件是否真的發生」的資訊**。Linux 的 wait queue 設計是「**被喚醒後要重新檢查條件**」，原因包括：

1. **Spurious wakeup / 其他原因的喚醒**：task 可能因為 signal 或其他 code path 被叫醒，不一定是我們等的事件。
2. **Lost wakeup**：如果事件在 task「決定要睡」與「真的睡著」之間發生，單靠「被叫醒」這個動作，task 可能會錯過它。有明確的條件時，`wait_event_interruptible()` 會在睡之前先檢查條件，條件已成立就不睡。
3. **定義「下一次事件」**：作業要求非黏著（non-sticky）——新的 waiter 要等「下一次」clean。若只用一個 `ready` 旗標，clean 過後旗標一直是 true，新來的人會直接通過；若 clean 後把旗標清回 false，又可能在 waiter 檢查之前就被清掉。用 **單調遞增的 `event_seq` + 進入時拍 snapshot**，「seq 跟我的 snapshot 不一樣」就精確表示「我進來之後至少發生過一次 clean」。

所以 wakeup 是「通知」，`event_seq` 才是「等待的條件本身」。

---

## Q5. 被喚醒之後，task 會立刻跑完剩下的 userspace 程式嗎？

**不會。**

`wake_up_all()` 只是把 task 的狀態從 `TASK_INTERRUPTIBLE`（S）改成 `TASK_RUNNING`，並放回 run queue，變成 **runnable**。接下來：

1. **scheduler** 要選中它，它才會真的拿到 CPU（可能要等其他 task 用完 time slice）。
2. 它在 kernel 裡從 `schedule()` 返回，**重新檢查條件**（`event_seq != snap`），成立才離開 `wait_event_interruptible()`。
3. 更新計數器、從 syscall 返回 userspace。
4. 在 userspace 執行剩下的程式時，隨時還可能被搶占（preempt）、時間片用完、或再次 block。

流程是：`sleep (S) → runnable (R) → 被排程 → run`。這也是為什麼 verifier 在 clean 之後要用 `wait_flag()` 輪詢等待 `done`，而不是假設 clean 一回傳 waiter 就已經跑完。

---

## Q6. Busy-wait 與 State S：在 userspace 空轉和在 wait queue 上 block 有什麼本質差異？

| | Busy-wait（`while(!flag);`） | Wait queue block |
|---|---|---|
| task 狀態 | `R`（一直是 runnable / running） | `S`（`TASK_INTERRUPTIBLE`） |
| 是否在 run queue | 是，scheduler 會一直排它 | 否，scheduler 不會挑它 |
| CPU 使用 | 吃滿一個核心（~100%） | ~0%，CPU 給其他 task |
| 怎麼知道事件發生 | 自己不斷重新讀變數 | 事件發生的一方呼叫 `wake_up_all()` 主動通知 |
| 反應延遲 | 很低（一直在看） | 需要經過喚醒 + 排程 |
| 適用 | 等待時間極短（例如 kernel spinlock） | 等待時間不確定 / 較長 |

verifier 的 `WQ_CPU_APPENDIX=1` 會實際量測：busy thread 約 100% CPU，wait queue thread 約 0%。busy-wait 浪費 CPU 時間、電力，也會搶走其他 task（甚至是負責產生事件的那個 task）的執行時間。

---

## Q7. 為什麼 `event_seq` 要在 `wake_up_all()` **之前**遞增？

因為被叫醒的 waiter 會**重新檢查條件**。若順序反過來（先 wake 再 seq++）：

```
waiter (CPU0)                         cleaner (CPU1)
---------------------------------     ---------------------------------
snap = 5，睡在 wq 上
                                      wake_up_all()   ← 先叫醒
被叫醒，檢查 event_seq(=5) != 5 ?
→ 不成立，又睡回去
                                      event_seq = 6   ← 才更新
                                      （沒有人再呼叫 wake_up_all）
永遠睡著 → lost wakeup / 卡死
```

先遞增再喚醒，就保證「任何被這次 wake 叫醒的 waiter，檢查條件時一定看得到新的值」。實作上使用 `atomic64_inc_return()`，它帶有 full memory barrier；`wake_up_all()` 內部取 wait queue 的 spinlock 也提供 ordering，確保其他 CPU 上的 waiter 看得到更新。

---

## Demo 可能被追問的問題（自我檢查）

1. **`wait_event_interruptible()` 內部做了什麼？** → `prepare_to_wait()`（掛上 queue + 設 `TASK_INTERRUPTIBLE`）→ 檢查條件 → `schedule()` → 醒來再檢查 → `finish_wait()`。條件檢查在「掛上 queue 之後」，所以不會 lost wakeup。
2. **interruptible 和 uninterruptible 差在哪？** → `TASK_INTERRUPTIBLE`（S）可以被 signal 叫醒，回傳 `-ERESTARTSYS`；`TASK_UNINTERRUPTIBLE`（D）不理 signal，`kill -9` 也殺不掉直到事件發生。
3. **`wake_up()` vs `wake_up_all()`？** → 兩者都會叫醒所有 non-exclusive waiter；差別在 exclusive waiter（`prepare_to_wait_exclusive`）：`wake_up()` 只叫醒 1 個 exclusive，`wake_up_all()` 叫醒全部。本作業不需要 exclusive。
4. **為什麼不能拿著 spinlock 呼叫 `wait_event_interruptible()`？** → 拿著 spinlock 時 preemption 被關掉（atomic context），此時 `schedule()` 會觸發 `BUG: scheduling while atomic`，其他 CPU 也可能一直 spin 等這把鎖 → deadlock。
5. **為什麼 `event_seq` 用 `atomic64_t`，不用 `int` + `++`？** → `++` 是 read-modify-write，多核同時 clean 會掉更新；compiler 也可能把值 cache 在暫存器裡；沒有 memory barrier，其他 CPU 看到的順序可能不同。
6. **為什麼一定要用 `copy_to_user()`？** → user pointer 可能是非法位址、沒有對應到實體頁、或指向 kernel 空間（惡意）。`copy_to_user()` 會檢查位址範圍並處理 page fault；在有 SMAP/PAN 的 CPU 上，kernel 直接存取 user 記憶體會直接 oops。
7. **為什麼要先 `memset` 再填欄位？** → struct 有 padding / 沒填的欄位，若不清零會把 kernel stack 上的殘留資料（可能含 kernel 指標）洩漏到 userspace（info leak，可用來繞過 KASLR）。
8. **`task_pid_vnr()` 和 `current->pid` 差在哪？** → `current->pid` 是全域（init namespace）的 pid；`task_pid_vnr()` 是「從目前 PID namespace 看到的 pid」，和 userspace `gettid()` 一致。在 container 裡兩者會不同。
9. **kernel stack 位址為什麼要報 base 而不是 `%rsp`？** → `%rsp` 每次呼叫深度不同都會變；base（`task_stack_page()` / `current->stack`）是固定代表「這個 task 的 kernel stack」，才能用來比較是不是同一個 task。
10. **PGD 位址是實體位址嗎？** → 不是。`mm->pgd` 是 kernel 虛擬位址；CR3 存的是它的實體位址（`__pa(mm->pgd)`，再加上 PCID 等位元）。
11. **為什麼 enter 時要先 snapshot 再 `active_waiters++`？** → verifier 看到 `q_active` 增加就會 clean；若先加 active 才 snapshot，snapshot 可能拍到 clean 之後的值，造成永遠等不到。
12. **如果 enter 被 signal 打斷會怎樣？** → `wait_event_interruptible()` 回 `-ERESTARTSYS`；本實作轉成 `-EINTR` 回給 userspace，並且仍然把 `active_waiters` 減回去、`waiter_returns` 加 1。
13. **多個 process 也能用同一組 queue 嗎？** → 可以，queue 是 kernel 全域變數，跟哪個 process 呼叫無關；Appendix 就是 3 個不同 process（PGD 不同）睡在三個 queue 上。
14. **`q_woken_broadcast` 算的是什麼？** → 成功 clean 的「次數」，沒有 waiter 也 +1；不是被叫醒的 thread 數。
