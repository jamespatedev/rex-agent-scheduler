---
# Every weekday at 09:00, in the Rex server's local time zone.
schedule: "0 9 * * MON-FRI"
agent: claude --permission-mode auto
dir: ~/github
timeout: 30m
missed: once
notify: failure
---
Say good morning, list the repos under ~/github that have uncommitted changes, and stop.
