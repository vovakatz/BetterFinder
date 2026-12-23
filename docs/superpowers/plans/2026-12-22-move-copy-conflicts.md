# Move/Copy Conflict Prompt Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ask Keep Both / Cancel / Replace for each name conflict in a move or copy, with "Apply to All".

**Architecture:** A UI-free `TransferPlanner` turns sources into `TransferItem`s (exact destination plus whether replacing is allowed), awaiting an `ask` closure per conflict. The view model supplies an NSAlert as that closure, then queues the items. `FileOperationService` executes them, setting replaced items aside until the new ones are in place.

**Tech Stack:** Swift 5 mode, SwiftUI + AppKit, macOS 26.2. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-12-22-move-copy-conflicts-design.md`

## Global Constraints

- **Do not commit.** The user commits only on explicit instruction. Work on `main`.
- New files under `BetterFinder/` join the Xcode target automatically.
- Default isolation is MainActor; mark types and functions used by the background service `nonisolated`.
- Existence checks must not follow symlinks (a broken link is a conflict).
- All prompts come before any file is touched. Cancel changes nothing.
- UI checks use `.claude/skills/run-betterfinder/drive.sh` on fixtures only.

## Review Focus

- Replace while the destination folder contains the source: old folder survives. (Task 1)
- Two sources with one name: neither overwrites the other. (Task 1)
- Names differing only by case, such as `A.txt` and `a.txt`: a conflict. (Task 1)
- Cross-volume move whose original can't be deleted: the finished copy is kept. (Task 2)
- Cancel during a folder Replace: the old folder returns intact. (Task 2)

---

### Task 1: Transfer planner

**Files:**
- Create: `BetterFinder/Services/TransferPlanner.swift`
- Create: `Tests/run.sh`, `Tests/main.swift`, `Tests/PlannerTests.swift`

**Interfaces (produces):**
```swift
nonisolated struct TransferItem: Sendable, Equatable {
    let source: URL; let destination: URL; let replacesExisting: Bool
}
nonisolated enum ConflictChoice: Sendable { case keepBoth, replace }
nonisolated struct ConflictAnswer: Sendable { let choice: ConflictChoice; let applyToAll: Bool }
nonisolated struct TransferConflict: Sendable {
    let source: URL; let destination: URL
    let existingIsFolder: Bool   // real directory; false for packages and symlinks
    let canReplace: Bool
    let remaining: Int           // unresolved conflicts, including this one
}
nonisolated enum TransferPlanner {
    static func hasConflicts(sources: [URL], destination: URL, operation: FileOperationProgress.Operation) -> Bool
    /// nil means the user cancelled. `ask` returning nil means Cancel.
    @MainActor static func plan(sources: [URL], destination: URL, operation: FileOperationProgress.Operation,
        ask: (TransferConflict) async -> ConflictAnswer?) async -> [TransferItem]?
}
```

Rules:
- Process sources in `path.localizedStandardCompare` order.
- Source already directly in `destination`: move omits it; copy gets a duplicate name without asking.
- Conflict: the destination exists, or an earlier item claimed that name. Compare names lowercased in NFC.
- `canReplace` is false if the name was claimed by an earlier item, or the existing item is, or is an ancestor of, any source in the batch.
- A saved "Replace all" does not apply when `canReplace` is false; ask again.
- Keep-both names: `Report 2.pdf`, `Report 3.pdf`. Duplicate names: `Report copy.pdf`, `Report copy 2.pdf`. Folders use the whole name as the stem, so `v1.2` becomes `v1.2 2`; packages keep their extension. Skip names that exist, are claimed, or belong to another source in the batch.

- [ ] **Step 1: Test harness.** `Tests/run.sh` compiles `TransferPlanner.swift`, `FileOperationService.swift`, `URL+Extensions.swift` and `Tests/*.swift` using `xcrun swiftc -swift-version 5 -default-isolation MainActor` into a `mktemp -d` folder and runs the binary. `main.swift` provides `check(_ condition: Bool, _ name: String)`, a fresh temp folder per test, and a nonzero exit if any check fails.
- [ ] **Step 2: Write failing tests** in `PlannerTests.swift`, recording each conflict passed to `ask`:

| Test | Assertion |
|---|---|
| no conflict | `ask` never called; destination is `dest/a.txt` |
| keep both, with `a 2.txt` present | destination `a 3.txt`, `replacesExisting == false` |
| replace | destination `a.txt`, `replacesExisting == true` |
| 3 conflicts, unchecked | asked 3 times; `remaining` is 3, 2, 1 |
| 3 conflicts (2 files, 1 folder), apply to all | asked once; choice used for all 3 |
| cancel on second | returns nil; disk unchanged |
| copy within the same folder, twice | `a copy.txt`, then `a copy 2.txt`; not asked |
| move within the same folder | empty array |
| existing item contains the source (`/t/b/b` into `/t`) | `canReplace == false` |
| `x/a.txt` and `y/a.txt` | second asks with `canReplace == false` |
| `replace` + apply to all, then an item with `canReplace == false` | asked again |
| `A.txt` against `a.txt` claimed earlier | conflict |
| broken symlink at the destination | conflict, `existingIsFolder == false` |
| folder `v1.2` kept both | `v1.2 2` |

- [ ] **Step 3:** Run `Tests/run.sh`. Expected: compile failure, `TransferPlanner` not found.
- [ ] **Step 4:** Implement `TransferPlanner.swift` to the rules above.
- [ ] **Step 5:** Run `Tests/run.sh`. Expected: all checks pass, exit 0.

### Task 2: Execute planned items safely

**Files:**
- Modify: `BetterFinder/Services/FileOperationService.swift`, `BetterFinder/Services/FileOperationQueue.swift`
- Modify: `BetterFinder/ViewModels/FileListViewModel.swift` (`startFileOperation` call only, to keep the build green)
- Create: `Tests/ServiceTests.swift`

**Interfaces:**
- Consumes: `TransferItem`.
- Produces:
```swift
// FileOperationService
nonisolated func execute(items: [TransferItem], operation: FileOperationProgress.Operation,
    isCancelled: @escaping @Sendable () -> Bool = { false },
    progress: @escaping @Sendable (FileOperationProgress) -> Void) -> FileOperationResult
// FileOperationQueue
func enqueue(items: [TransferItem], destination: URL, operation: FileOperationProgress.Operation,
    onFinish: @escaping (FileOperationResult) -> Void)
```
`QueuedFileOperation` stores `items`; `sources` becomes computed, for the progress popover.

Rules:
- If the destination exists and `replacesExisting` is false, report the existing "already exists" error.
- Otherwise rename the old item to `.<name>.betterfinder-<UUID>` in the same folder, transfer, then delete it. On an error or cancel before the transfer completes, remove the partial copy and rename the old item back.
- Repeat the "is or contains the source" check before setting anything aside.
- Once every node is copied, the transfer is complete: never delete the copy or restore the old item after that, even if removing the original fails. Report that failure as an error.
- If deleting or restoring the set-aside item fails, report an error giving its hidden name.

- [ ] **Step 1: Write failing tests** in `ServiceTests.swift`:

| Test | Assertion |
|---|---|
| replace file by copy, and by move | new contents; no `.betterfinder-` leftovers; source kept / gone |
| replace folder | items only in the old folder are gone |
| `replacesExisting == false`, destination exists | error; old contents intact |
| folder replace, one source file mode 000 | error; old folder intact; no leftovers |
| folder replace, `isCancelled` true after the first progress unit | old folder intact; no leftovers |
| `replacesExisting == true`, destination equals source | error; file intact |
| keep-both destination | written to `a 2.txt`; `a.txt` intact |
| cross-volume move (small `hdiutil` image, detached afterwards) | source gone, copy present |
| cross-volume move, source parent mode 555 | error; copy present; source present |

- [ ] **Step 2:** Run `Tests/run.sh`. Expected: compile failure on `execute(items:`.
- [ ] **Step 3:** Implement the service and queue changes. Until Task 3, have `startFileOperation` map each URL to a `TransferItem` using its existing `overwrite` value.
- [ ] **Step 4:** Run `Tests/run.sh`. Expected: exit 0.
- [ ] **Step 5:** Run `xcodebuild build -project BetterFinder.xcodeproj -scheme BetterFinder -configuration Debug -quiet`. Expected: exit 0.

### Task 3: Prompt and wiring

**Files:**
- Create: `BetterFinder/Services/ConflictPrompt.swift`, `BetterFinder/Views/WindowReader.swift`
- Modify: `BetterFinder/ViewModels/FileListViewModel.swift`, `BetterFinder/ContentView.swift`, `BetterFinder/Views/MainContentView.swift`, `BetterFinder/Views/FileList/FileListView.swift`
- Modify: `README.md:44,54`, `USAGE.md:228,323`, `CLAUDE.md` ("No test suite exists" becomes a pointer to `Tests/run.sh`)

**Interfaces:**
- Consumes: everything from Tasks 1 and 2.
- Produces:
```swift
@MainActor enum ConflictPrompt {
    static func ask(_ conflict: TransferConflict, operation: FileOperationProgress.Operation, in window: NSWindow?) async -> ConflictAnswer?
    static func showErrors(_ errors: [String], in window: NSWindow?)
}
struct WindowReader: NSViewRepresentable { let onWindow: (NSWindow?) -> Void }
// FileListViewModel
@ObservationIgnored weak var hostWindow: NSWindow?
```

Copy:
- Title: `“Report.pdf” already exists in “Archive”.`
- File: `Do you want to replace it with the one you’re moving?` (or `copying`)
- Folder, appended: ` Replacing the folder removes everything in it, including items that aren’t in the new one.`
- `canReplace == false`: `This item can’t be replaced, but you can keep both.` with no Replace button.
- Buttons added in the order Replace, Cancel, Keep Both. Return triggers Keep Both, Escape cancels, and Replace is marked destructive with no key.
- Checkbox `Apply to All`, off by default, only when `remaining > 1`. Use the alert's suppression button.

Wiring:
- `WindowReader` in ContentView's background sets `hostWindow` on both view models. Show alerts as sheets there, or with `runModal()` if it is nil.
- Paste, `confirmMoveItems` and `confirmCopyItems` all go through one async method: plan, stop on nil or empty, enqueue. Capture the clipboard entry before prompting. Ignore new transfer requests from the same view model while one is prompting.
- `requestMoveItems` / `requestCopyItems` show the general confirmation only if the setting is on and `hasConflicts` is false.
- Partial failures use `showErrors`, because `errorMessage` replaces the file list. Total failures keep using `errorMessage`.
- Delete the old overwrite alert, its bindings, `conflictingNames`, `confirmOverwritePaste` and the `overwrite` parameters.

- [ ] **Step 1:** Implement the prompt, `WindowReader` and wiring.
- [ ] **Step 2:** Run the Debug build and `Tests/run.sh`. Expected: both exit 0.
- [ ] **Step 3:** With the driver, place conflicting files and a folder in `dest/inbox`, drop onto that favorite, and confirm on disk and with `alert` / `snap`: one prompt each when unchecked; one prompt in total when checked; Cancel changes nothing; Keep Both creates `IMG_0001 2.jpg`; no "Move Items?" alert after a conflict; that alert still appears without one. If the driver can't click the checkbox, extend `driver.m`.
- [ ] **Step 4:** With the driver, paste a conflicting file, and copy-paste within one folder. Expected: the prompt, then `IMG_0001 copy.jpg` with no prompt.
- [ ] **Step 5:** Update the docs listed above, then review `git diff` for leftovers of the old overwrite path.
