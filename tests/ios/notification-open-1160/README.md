# Nuri Alpha 0.4.0 (1160) notification-open regression

Run from a checkout of the matching iOS commit with Python 3 and Swift installed.

```sh
python3 tests/ios/notification-open-1160/run.py
```

This offline test compiles the actual route parser, tap and foreground callbacks,
and queue methods with small stand-ins for system types and the signed-in account.
It checks presentation prerequisites separately in source. It needs no credentials
or network access. System UI tests below were performed separately on a simulator.

## Results

- Passed offline checks for malformed and unsupported routes, valid IDs and nearby
  routes, action filtering, one completion per callback, repeated delivery, taps
  before login, stale revisions, suspended sessions, wrong accounts and tokens,
  one-time consumption and foreground presentation policy.
- Passed on an iOS 27.2 iPhone simulator with optimized code. XCUITest tapped
  a system banner delivered via simctl while the app was terminated. The synthetic
  chat message appeared, Close dismissed the sheet and the app stayed foreground.
- Passed the same banner test from the background. The process ID stayed the
  same before and after the tap. The message was visible and Close worked.
- With an existing modal and an early queued route, the first modal stayed
  visible. After dismissal the queued chat appeared. With AI off the read-only
  notice appeared. An unavailable activity showed a recoverable retry view.
  These three checks injected routes directly, without tapping a banner.

## Scope and limitations

The simulator used a separate application identifier, synthetic login, offline
responses and an empty draft for the fixture. Sign-in and the update check were
isolated. The notification delegate, route queue and destination source matched
the 1160 build. No live APNs delivery, device lock transition, real account,
production traffic or physical-device reproduction was verified. The 1159
simulator did not reproduce the reported crash on a cold banner tap. A matching
device crash stack was unavailable, so the precise failure site remains unconfirmed.
