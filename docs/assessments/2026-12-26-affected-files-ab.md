# Affected files: what a reviewer can say about code it was not sent

**Date:** 2026-12-26. **Outcome:** a code review now also bundles unchanged files that use a name the change touches (v2.12).

## The question

era sends a chosen set of files and tells the reviewer to stay inside it. Does that make it miss bugs where the change is fine on its own and breaks a file nobody bundled? And if so, what fixes it: a diff, a checklist, or the missing files?

## Method

- Ten bugs were planted in commits to scratch copies of five real projects (Python, JavaScript, TypeScript). Each one breaks a file the commit does not touch: a renamed attribute, a changed unit, a changed return type, a function that now raises.
- Each setup reviewed every commit twice, so a perfect score is 20.
- Answers were scored blind to the setup. "Outside callers might break", with no caller named, counted as a miss.

## Results

| What the reviewer got | `opus` | `muse-ember` |
|---|---:|---:|
| The changed files (era before v2.12) | 8/20 | 6/20 |
| ... plus the diff and a review checklist | 8/20 | 6/20 |
| ... plus the diff, the checklist and files using the changed names | 20/20 | 20/20 |

Neither reviewer made a wrong claim in the last row.

On 24 ordinary planted bugs, visible in the changed files themselves, era already found 47/48 (`opus`) and 45/48 (`muse-ember`), and the diff and checklist moved that by one either way.

**The shipped version** differs from the prototype in the third row: it adds tests, weighs names, and has no checklist. One live round per commit found 10/10 with each reviewer. That round was read by one person who knew the answers, not scored blind.

## How files are chosen

1. The change is `-ChangeBase..` if given, else uncommitted edits to the bundled files, else the last commit.
2. Names come from changed lines and from the functions enclosing them. A name on added lines only is dropped, because nothing can depend on it yet. A name that was removed or redefined weighs 1. A name that only sits on an edited line weighs 0.3.
3. One `git grep` finds the tracked code files that use those names. A name found in more than 15 files is not followed, and the reviewer is told which ones those were.
4. Files are ranked by rarity of name, tests at half weight, and added up to 20 files and 250 KB.

## Limits

- **The sample is small and built to hit this weakness.** 20/20 is a best case, not a forecast.
- **It matches names, not meaning.** A caller reached through a string built at run time, a config file or another repository is not found.
- **Very common names are ignored**, so a change to a method called `get` adds nothing for that name.
- **The size budget is an estimate.** It stays at 70% of the tightest selected reviewer's limit in source bytes, so a very unusual file could still push a full bundle over.
- **It costs tokens.** On these small commits the estimate for `opus` went from about $0.05 to between $0.57 and $1.32 a round. `-NoAffectedFiles` turns it off.
- **Spec reviews were not tested** and are unchanged.
