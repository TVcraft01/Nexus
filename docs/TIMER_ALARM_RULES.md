# Timer and alarm rules

These rules are part of the app's contract. The code and the tests follow them.

## What each one is

1. **A timer is a countdown.** It has a duration in seconds. It is `set_timer`
   with `seconds` only. A valid timer is 1 to 604800 seconds.
2. **An alarm is a clock time.** It is `set_alarm` with `hour` (0–23) and
   `minute` (0–59) only. It rings at the next local occurrence of that time.
3. **A timer is not an alarm and an alarm is not a timer.**
   - `set_timer` must never contain `hour` or `minute`.
   - `set_alarm` must never contain `seconds` or a duration.
   - A model reply that mixes the fields is refused, not guessed.
   - "Set a timer for 7:00" is not silently changed into an alarm at 07:00 and
     "set an alarm for 5 minutes" is not silently changed into a 5-minute
     timer. The missing shape is asked for or left to the user.

## Routines and waking

4. A routine alarm step uses Nexus's own reminder alarm engine (Nexus alarm id,
   Nexus notification), never Android's Clock app and never an external alarm.
5. A wake-related routine (for example a "sleep alarm" routine) may start only
   for its own routine alarm id: the exact `nexus-routine-<id>-HH-MM` id, for
   the same hour and minute as its alarm step, with no extra text. It must never
   start for:
   - a test alarm (`testAlarm: true`), or
   - a faked or lookalike id, an alarm time that is not its own step, an alarm
     id owned by another routine, or an alarm owned by the Clock app.
6. A test alarm is any alarm whose id or label is `test` or starts with
   `test-`, `test_` or `test `. Routine wake code treats it as not a routine
   alarm.

## Tests and TV's phone

7. Tests use only in-code fakes or mocked method channels. A test never creates,
   changes, dismisses or deletes an alarm, timer or clock entry on TV's real
   phone.
8. A test that creates a test alarm or test timer must remove it itself before
   the test ends, and a test-side ledger must be empty at the end of the test.
   No test alarm or test timer may outlive its test.
9. The real scheduler is tested through the mocked `dev.nexus.nexus/reminders`
   channel only, and the test asserts that no `dev.nexus.nexus/device` clock
   call was made.
