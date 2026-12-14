---
name: proofread-comments
description: Proofread comments in the given file(s) against .agents/style.md
argument-hint: <file or glob>
---

Read `.agents/style.md`, then read $ARGUMENTS and proofread every comment against those rules. For each violation, show `file:line`, quote the comment, name the rule broken, and suggest a concise fix. Skip comments that already comply.
