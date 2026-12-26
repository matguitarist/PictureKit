# Fix log

## 2026-12-26 A replaced picture could still miss the Trash in an app that also uses ArchiveKit

Symptom: none seen yet; a probe with one lock per kit lost 10 moves to the Trash in 100 runs, one shared lock lost none.
Cause: 0.5.1's lock was the kit's own, so ArchiveKit's moves didn't wait for it (see the entry below).
Fix: `Disposal.moveToTrash` locks `FileManager.default`, as ArchiveKit 0.4.1 does.
Rule: Kits that don't know each other share a turn through an object of the system's, never a lock of their own.

## 2026-12-26 A replaced picture sometimes stayed beside the new one

Symptom: with pictures replaced on several threads, an old file now and then stayed as "<name> (replaced)" instead of going to the Trash (10 runs in 100 of the new test).
Cause: when two threads make a process's first moves to the Trash at the same moment, macOS refuses one of them (`NSCocoaErrorDomain 512`, underlying `dirNFErr -120`), though the file is there.
Fix: `Disposal.moveToTrash` lets one move through at a time. It is public, so an app's own moves take turns with the kit's.
Rule: Move files to the Trash through one function that takes turns, shared by the app and its kits; two separate locks don't protect each other.

## 2026-12-21 Resizing AsyncPicture flashed and restarted tasks on every pixel

Symptom: dragging a zoom slider or resizing a window containing `AsyncPicture` cancelled and restarted its `.task(id:)` on every 1 pt size change, and flashed the placeholder whenever crossing a 256 px cache step.
Cause: `AsyncPicture.target(for:)` stored unstepped pixel dimensions in `Request`, and `image(for:)` required an exact `Request` match instead of keeping the previously decoded size of the same picture while the new step decoded.
Fix: `target(for:)` returns `.stepped` targets; `image(for:)` keeps showing the previous size of the same `source` and `revision` until the new size lands.
Rule: A view whose cache rounds sizes to steps must step the request ID itself, and keep the previous size of the same item on screen while a resize decodes.

## 2026-12-21 Rotated pages stopped ScannedPDF from shrinking a manual

Symptom: `ScannedPDF.shrink` aborted and marked the file as checked if any page had a non-zero `/Rotate` angle (common for landscape fold-out pages in manuals).
Cause: `drawPage` rejected `page.rotationAngle != 0`.
Fix: `drawPage` swaps page dimensions for 90°/270° and uses `page.getDrawingTransform(.mediaBox, rect:, rotate: 0, preserveAspectRatio: true)`, while preserving PDF Title/Author/Subject metadata.
Rule: Use `CGPDFPage.getDrawingTransform` instead of manual scale+translate so page rotation and non-zero origins work automatically.

## 2026-12-09 A cursor was stored as a .png that wasn't one

Symptom: `PictureFile.store(data, at:, style: nil)` of a Windows cursor (.cur) wrote its bytes as `<id>.png`;
`Pictures.convert` with `onlyWhenSmaller` could hand back such bytes labeled with the style's type.
Cause: ImageIO reads types UTType has no entry for (`com.microsoft.cur`, `public.avis`), so `PictureInfo.type` was
nil, and the code fell back to `.png` or the style's format instead of saying it didn't know.
Fix: `store` keeps the bytes only when their type has a file extension, and otherwise writes a lossless PNG;
`convert` never returns the original bytes of such a type.
Rule: Never fill an unknown type with a default: name a file after what its bytes are, or convert them to the
type the name says.

## 2026-12-09 Trimming black bars ate a logo's clear margins

Symptom: `trimmingDarkBorders()` cropped the transparent margins off a logo or any picture with clear edges, as if
they were black bars.
Cause: it drew the picture into a premultiplied RGBA bitmap and looked only at red, green and blue: a clear pixel is
(0, 0, 0, 0) there, so it read as black.
Fix: `isDark` needs the pixel at least half opaque, and compares its color against the threshold scaled by alpha.
Rule: When testing pixel colors in a premultiplied bitmap, look at alpha first: a clear pixel's color is all zeros.

## 2026-12-09 A schematic with text was offered for shrinking

Symptom: `ScannedPDF.hasText` said false, and `isWorthShrinking` true, for PDFs whose fonts sit on the Pages node
above the page (common in files from older writers) or inside a form the page draws (stamped or merged pages), so
shrinking would have turned their searchable text into pictures.
Cause: it only looked at the `Font` dictionary in the page's own `Resources`. PDF pages inherit `Resources` from
their parents, and a Form XObject has resources of its own.
Fix: `ScannedPDF.resources(of:)` walks up `Parent` to the nearest `Resources`; `usesFont` also looks in every
Form XObject those resources name, and the forms they name, remembering the ones seen so a form drawing itself ends.
Rule: When reading a PDF's structure by hand, follow inheritance (`Resources`, `MediaBox`, `Rotate` come from the
page tree) and nested forms, with a guard against loops; or ask CGPDF / PDFKit for the resolved value.

## 2026-12-09 A replaced cover came back as the old one

Symptom: after `PictureCache.forget` for a cover replaced at the same path, a grid could still show the old cover;
a grid of the same picture decoded it once per cell; the cache's key list only ever grew.
Cause: `image(_:_:)` cached its decode when it finished, without checking whether `forget` ran meanwhile; nothing
shared a decode under way; keys were only dropped by `forget`, never when NSCache evicted an entry.
Fix: decodes under way are listed per key and shared; `forget` and `removeAll` drop them, and a decode no longer
listed isn't cached. An NSCache delegate reports evictions, under a lock of its own, and their keys are let go.
Rule: A cache filled asynchronously must check, when the result lands, that nothing invalidated it while it ran;
any index kept beside an NSCache must hear its evictions.

## 2026-12-09 A password-protected manual became white pages

Symptom: `ScannedPDF.shrink` on a PDF locked with a password wrote a smaller PDF of blank white pages over it and
returned true; a PDF that couldn't be read was offered again on every pass; a failed swap could leave no PDF at all.
Cause: `CGPDFDocument` opens a locked PDF but draws its pages empty, and nothing checked `isEncrypted`. Unreadable
files returned before the "tried" mark. The original was disposed of, then the redrawn file moved in.
Fix: `isWorthShrinking` and `shrink` refuse encrypted PDFs; every refusal and failed swap marks the file; the new
file is swapped in with `replaceItemAt` (`Disposal.replace`), the original kept beside with `.keep`.
Rule: Before redrawing a document, check that it can really be drawn (not locked, not restricted); mark every file a
batch job gives up on, or it will be retried forever.

## 2026-12-09 A cover that failed to save left no cover at all

Symptom: `PictureFile.store` threw (here, a locked `.heic` where the new one would go) and the older `.png` was
already deleted or trashed, so the item showed no picture.
Cause: `store` disposed of every earlier picture at `base`, then wrote the new file; `copy` did the same with the
file it replaced. A write that failed came after the old one was gone.
Fix: `store` and `copy` write to a hidden file beside, put it in place with `Disposal.replace` (`replaceItemAt`),
and only then dispose of pictures in other formats.
Rule: Never let go of the file being replaced until the new one is whole and in place: write beside, swap with
`replaceItemAt`, dispose last.
