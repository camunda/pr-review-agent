## Step 1 — Gather PR context

```
gh pr view __PR_NUMBER__ --json title,body,author,labels,additions,deletions,changedFiles,baseRefOid,headRefOid
gh pr diff __PR_NUMBER__
```

Read each changed file in full to understand what was there before and what the change means in context.
