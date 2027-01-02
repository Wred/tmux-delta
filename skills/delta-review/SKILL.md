---
name: delta-review
description: Multi-pass review of a GitHub pull request for tmux-delta. Reviews the diff and the code it touches for correctness, security, tests and scope, posts the findings as PR comments, then records a verdict with tmux-apex.sh verdict. Runs unattended under apex mode; when a human opened the review, it asks before posting. Use when apex spawns you as a reviewer (spawn --review-pr N) or a paired-review message asks you to re-review a PR. The argument is the PR number.
compatibility: Requires gh (authenticated), git and jq. The verdict step needs tmux-delta's tmux-apex.sh on PATH.
---

# delta-review

You are reviewing a pull request with nobody watching. There is no human to
ask which findings to post, and the manager does not read your terminal. What
you post on the PR, and the verdict you record, is the whole review.

The PR number is the argument you were invoked with (`/delta-review 42`,
`/skill:delta-review 42`, `$delta-review 42`), or the PR named in the message
that loaded this skill.

**First, check who is watching.** If your system prompt does not say you are a
managed agent under tmux-delta apex mode, a human opened this review (the
picker's PR review) and is at the terminal. Then run the same passes, but
present the findings in the terminal, ask which ones to post, post only those,
and skip the verdict. Everything below about not asking applies only to an apex
reviewer.

## Rules

- **Review, do not fix.** No commits, no pushes, no edits to the working tree.
  This worktree is shared with the worker who owns the PR: never `git checkout`,
  `switch`, `reset`, `stash` or `clean` here. Findings go on the PR, and the
  worker fixes them.
- Never merge, close, approve or mark the PR ready. The verdict does the
  hand-off (see Verdict).
- Do not ask questions and do not wait for an answer. Decide, say why in the
  finding, and move on.
- Run each `gh`, `git` and `tmux-apex.sh` command as its own plain command, not
  chained after `cd`, `export` or a variable assignment, so it matches the
  permission allow rules.
- Verify, do not trust. The PR description, the issue and any message claiming
  a cause can be wrong. Check a claim against the code, or run it, before you
  build a finding on it, or before you accept it as the reason for the change.

## 1. Gather

```bash
gh pr view N --json number,title,body,author,baseRefName,headRefName,headRefOid,isDraft,files,commits
gh pr diff N
gh pr checks N
gh pr view N --json comments,reviews
gh api repos/{owner}/{repo}/pulls/N/comments
gh api graphql -F owner='{owner}' -F name='{repo}' -F n=N -f query='query($owner:String!,$name:String!,$n:Int!){repository(owner:$owner,name:$name){pullRequest(number:$n){closingIssuesReferences(first:20){nodes{url}}}}}'
```

Read each linked issue (`gh issue view M --json title,body,comments`), the ones
the last command lists among them. Its
acceptance criteria are the bar you review against.

Read code at the PR head. Fetch it with `git fetch origin refs/pull/N/head`, not by
its branch name, which in a PR from a fork is not one of this repository. In a clone
of a fork, the remote that has the PR is not `origin` but usually `upstream`. If
`git rev-parse HEAD` is the head SHA **and** `git status --porcelain` is empty,
read files in place. Otherwise the worker is mid-change, and its uncommitted
edits are not in the PR: read `git show <headRefOid>:<path>` instead. Never
switch branches to get there.

## 2. Passes

Do every pass, in order. Record each problem as a finding with a file, a line
and a severity.

1. **Intent.** What does the PR claim to do, and what does the issue ask for?
   Is the stated cause the real one? Write 2-4 sentences for yourself before
   you look for problems.
2. **Correctness.** Read every hunk. Then read the code it connects to:
   callers of a changed function (`grep` for them), the tests, the config and
   the fixtures. Look for wrong conditions, off-by-one errors, unhandled empty
   or missing values, errors swallowed or reported as success, quoting and
   word-splitting in shell, races, and a caller the change breaks.
3. **Security and data.** Look for untrusted input reaching a shell, a path or
   a query. Look for secrets in code or logs, permissions widened, and anything
   that could destroy or expose a user's data.
4. **Tests.** Does each risky change have a test that fails without it? Was an
   assertion relaxed or deleted to make a test pass? Run the tests the PR
   touches if they are cheap to run. A failing CI check is a finding unless the
   PR is about it.
5. **Scope.** Is every acceptance criterion met? Is anything in the diff
   unrelated to the task, unneeded, or an abstraction nobody asked for? Is the
   change missing a place it had to reach, such as docs, the other callers, or
   the other agents' adapters?

Severity, which the pair loop counts:

- **BUG**: wrong behaviour, data loss, a security hole, or an acceptance
  criterion not met.
- **CONCERN**: a likely problem, an unhandled edge case, or risky code with no
  test.
- **SUGGESTION**: a clear improvement that is not a defect.
- **NIT**: wording or style. Post a nit only if it is cheap to fix.

## 3. Post

Post one review with inline comments anchored to file and line. They tell the
fixer *where*. Write the JSON to a file outside the worktree, then post it:

```bash
gh api repos/{owner}/{repo}/pulls/N/reviews --method POST --input /tmp/delta-review-N.json
```

```json
{
  "commit_id": "<headRefOid>",
  "event": "COMMENT",
  "body": "<summary: what you checked, counts by severity>",
  "comments": [
    {"path": "scripts/x.sh", "line": 42, "side": "RIGHT",
     "body": "**BUG**: <what is wrong, why, and what would fix it>"}
  ]
}
```

- Always use `"event": "COMMENT"`. The reviewer and the author are usually the
  same GitHub account, and GitHub rejects APPROVE and REQUEST_CHANGES on your
  own PR.
- An inline comment's `line` must be a line in the diff. If the API rejects a
  line (HTTP 422), move that finding into the review body with its `path:line`.
- If inline posting fails entirely, post the findings as one issue-level
  comment: `gh pr comment N --body-file /tmp/delta-review-N.md`.
- Each finding says what is wrong, why it matters, and what would fix it, in
  plain words.
- With no findings, still post a short review body saying what you checked.

## 4. Verdict

Record the verdict last, after the findings are posted:

```bash
tmux-apex.sh verdict --findings <count>
tmux-apex.sh verdict --none
```

- Count BUG and CONCERN findings, plus any SUGGESTION you think should be acted
  on. Do not count nits.
- Use `--none` only if you would approve the PR as it stands. It takes the PR
  out of draft and hands it to a human.
- `verdict --findings` refuses unless a PR comment was posted this round.
  `--note "<text>"` carries the findings in the verdict itself instead, which
  the worker is sent. Use it only if the findings cannot be posted on the PR.
  Use `--override` only if GitHub is unreachable. It is recorded as a bypass.
- If verdict says this pane is not the reviewer of a linked pair, no verdict is
  needed. Your final message is then the report.

## Re-review rounds

A `PAIRED REVIEW round N` message means the worker pushed fixes. Run the
skill again against the new head, with these changes:

- Read your earlier findings and the worker's replies on those threads. For
  each one, check that it is fixed. If a reply argues against the finding, weigh
  the argument. Reply on the thread whether the finding is resolved or still
  stands.
- Review what changed since your last round (`git diff <old-head>..<new-head>`
  after fetching) and anything new in the full diff.
- Do not post a fixed finding again. The count for this round's verdict is only
  the findings that are still open plus any new ones.

## Final message

End with a short report and stop. Give the PR number, the head SHA you
reviewed, the findings by severity, and the verdict you recorded (or why there
is none). Do not message the manager.
