# Move/copy conflict prompt: design

Status: approved 2026-12-22

## Intent
When a move or copy meets an existing item of the same name, ask what to do,
as Finder does. Today paste offers one all-or-nothing Overwrite, and drag and
drop fails without asking (silently, if other items succeeded).

## Behavior
- Applies to paste, drops on a pane or folder, and drops on a sidebar favorite.
- One prompt per conflicting file or folder: **Keep Both**, **Cancel**, **Replace**.
- "Apply to All" appears only when more than one conflict remains. When checked,
  the choice covers all remaining files and folders. Unchecked, each one prompts.
- All prompts come before anything is transferred. Cancel stops the whole
  operation with nothing changed.
- Keep Both names the incoming item "Report 2.pdf", then 3, and so on.
- Replacing a folder swaps the entire folder. The prompt says that items only in
  the existing folder will be lost.
- Two sources with the same name also conflict with each other.
- Copy-pasting into the same folder creates "Report copy.pdf", then
  "Report copy 2.pdf", without a prompt. Cut-pasting there does nothing.
- "Move Items?" / "Copy Items?" remains, but is skipped if a conflict prompt shows.

## Safety
- Replace sets the old item aside and removes it only after the new item is in
  place. On failure or cancel the old item is restored.
- Never replace an item with itself, or replace a folder that contains the source.
- A conflict that first appears while the operation is queued is reported as an
  error, never overwritten. Errors are shown even if other items succeeded.

## Non-goals
Merging folders; a Skip button; prompting during a transfer.

## Approaches
1. **Native NSAlert before queueing, per-item choices passed to the queue
   (chosen).** Supports the checkbox and repeated prompts; Cancel is clean.
2. Extend the SwiftUI alerts. Clumsier for a sequence of prompts.
3. Prompt from the running operation. Catches late conflicts, but Cancel could
   leave a job half done.

## Left to the builder
Type names, exact wording, and the name of the set-aside item.
