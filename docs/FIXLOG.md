# Fix log

## 2026-12-09 A cover that failed to save left no cover at all

Symptom: `PictureFile.store` threw (here, a locked `.heic` where the new one would go) and the older `.png` was
already deleted or trashed, so the item showed no picture.
Cause: `store` disposed of every earlier picture at `base`, then wrote the new file; `copy` did the same with the
file it replaced. A write that failed came after the old one was gone.
Fix: `store` and `copy` write to a hidden file beside, put it in place with `Disposal.replace` (`replaceItemAt`),
and only then dispose of pictures in other formats.
Rule: Never let go of the file being replaced until the new one is whole and in place: write beside, swap with
`replaceItemAt`, dispose last.
