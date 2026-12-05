# Retro: "it always gets re-logged-in, with 2FA too" (Thu 2026-12-04 morning)

User, 2026-12-04: "and i saw it always get relogineed, and with 2fa too, retro and suggest spec".

Status: **S1–S4 BUILT 2026-12-04 ~19:30 HKT** (user: "Yes, build S1–S4"). See `IBKR_2FA_FLOOR_SPEC.md` §7.
On the Dec 4 replay the new rules give **1 prompt and 2 pages** (the 08:00 page, then "replug the YubiKey"
once the prompt's dialog never appeared) instead of 25 launch decisions. The question in §5 is still open.

All times are HKT. Exception: `passkey-helper.log` is stamped in Windows local time, EST (HKT − 13).

Sources: `watchdog.log`, `live-login.log`, `ibc-launches.txt`, `passkey-helper.log`, `touch-ledger.jsonl`,
`proving-restart.log`, plus a live probe of `GetLastInputInfo` and the cursor.

## 1. What you saw

From **05:47 to 08:56** the LIVE gateway was closed and relaunched over and over:
- 11 IBC launches, every 5–17 min;
- 25 watchdog decisions to "launch the prompt";
- each launch opened IBKR's login and its 2FA step, and the next one cleared it again.

That is not normal operation. On a healthy day the gateway restarts once, silently, at 05:45, using its token,
and nobody sees anything.

| Time | What happened |
|---|---|
| 05:45:19 | **The daily restart's token was rejected** (`expired (routinely)`). It was the first restart after the Dec 3 21:50 login, which itself followed the Dec 2 crash. That makes **8 out of 8** IBKR rejections hitting the first restart after a full login |
| 05:46:55 → 07:56 | The watchdog logged "**quiet window, but someone is at the PC** -- launching the prompt" every ~5 min (25 times). The launch budget (3 IBC launches / 30 min) capped real launches at 11 |
| every launch | `passkey-helper`: "**no Security dialog** for this attempt within 60s". **None of the morning prompts reached the passkey/YubiKey step** |
| 08:00 | One checkpoint page |
| 08:56:28 | The hourly re-prompt. The Security dialog appeared, the PIN was entered, you touched: **logged in at 43 s** |
| 09:07:48 | **Proving restart (new, R1): IBKR accepted the token.** The gateway was back in ~20 s. By the pattern, there should be no touch before the Sunday 20:35 touch |

## 2. Why

### 2.1 The outage itself: the same first-restart rejection

The Dec 3 21:50 login was a full login after a crash. Its first restart (05:45) was rejected, as with all 7
before it. The proving restart (built yesterday evening) would have caught this at ~22:00 Dec 3, while you
were at the PC. But it depends on IBC's command server, and the `config.ini` change only took effect at the
next IBC start: this 05:45 restart.

### 2.2 The noise: my presence check was wrong (a regression from yesterday's P1-a)

- **What it does:** P1-a infers "someone is at the PC" from `GetLastInputInfo` (any keyboard or mouse input
  in the last 2 min). I also added a rule: "inside the quiet window, a present user gets the prompt".
- **The probe today:** idle time read **0.0 s at every sample, 2 s apart, for 90 s**, and the cursor moved
  hundreds of px every 0.7 s.
- **Possible sources:** you using the PC right now; or a continuous input source:
  - **RustDesk** (running);
  - **Steam** (running) with a game controller. Steam can map a drifting stick to mouse movement;
  - the 8 kHz Razer mouse jittering.
- **The morning says nobody was really there:** no prompt reached the Windows Security dialog in 3 h. That
  dialog can't appear on a locked or sleeping screen, yet the check said "present" at every look.
- **The effect:** the quiet-window exception made the morning **worse** than the old rules. The old rules
  were: nothing 05:00–08:00, then 1 prompt + 1 page at 08:00, then hourly. That's my mistake.

### 2.3 The cadence: re-prompting every 5 min clears and relaunches IBC

Each re-prompt killed the previous IBC (tidy `STOP` now) and started a new login. Even with a real person
present, a prompt every 5 min that nobody answers is noise, and it uses up IBKR's login attempts.

## 3. What went right

- **R1 works.** The proving restart at 09:07 was accepted. If the pattern holds, the token is good until
  Sunday.
- **R2 works.** All 11 clears were `tidy` (logged off at IBKR), not kills. The 08:56 login came after a tidy
  stop, and its first restart was **accepted**. That fits H5 ("rejections follow an uncleanly ended
  session"). It's one case, so not proof.
- The launch budget held IBC launches to 3 per 30 min.

## 4. Suggested spec changes (amend `IBKR_2FA_FLOOR_SPEC.md` §2.5, P1-b)

| # | Change | Why |
|---|---|---|
| **S1** | **Revert the quiet-window exception.** 05:00–08:00: no prompt and no page unless the YubiKey is (re)inserted | It caused today's 25 launches. Back to the Nov 24 rule |
| **S2** | **Presence = explicit, not inferred.** Mouse/keyboard idle time is unreliable on this PC (RustDesk, Steam controller, 8 kHz mouse). Rules: (a) never count the session as present while it is **locked** (`LogonUI.exe` running), and (b) after **2 prompts in one incident that never reached the Security dialog or got no touch**, stop auto-prompting. Page once: "**unplug and replug the YubiKey** (or double-click *IBKR Live Login*) when you're ready to touch". A key re-insert is already detected and already launches the login | A replug is unambiguous, costs you nothing, and is already wired (`key-inserted`) |
| **S3** | **Slower, smarter re-prompts:** at least 30 min between auto-launches. Never clear an IBC whose prompt is still pending. If the helper logged "no Security dialog", the next auto-launch waits for S2's explicit signal | "No Security dialog" means nobody can touch: the screen is locked, asleep or off |
| **S4** | `passkey-helper.log` stamped in **HKT** like every other log | The morning was hard to read: the helper log was 13 h off |
| **S5** | (Done, now live) The proving restart after every full login, with the command server on since 05:45 today | It turns "first restart rejected at 05:45 + a dark morning" into "touch again at once while you're there" |

**Expected effect on today:**
- 05:45 rejected → a digest line only (quiet window);
- 08:00 → one page: "replug the YubiKey when you're at the PC";
- no launches until you replug or run the shortcut, then one prompt, you touch, and the proving restart
  follows;
- **1 prompt instead of 25, and 1 page.**

The touch itself can't be avoided after a rejection. That's what R1 (proving restart) and the H5 test (R2)
are for.

## 5. One question for you

Were you at the PC, or connected via **RustDesk**, between 05:45 and 08:56? Or is a **controller or Steam**
connected that could be moving the mouse? If yes to either, S2 also needs that device or tool excluded. If
not, S2 as written covers it.
