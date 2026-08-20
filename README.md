# Folder Notes

A sticky note for a folder. Open the folder, the note is already there.

Windows has no way to do this. `desktop.ini` gives you a hover tooltip you can only see from
the parent folder, and the preview-pane trick needs you to click a file first. Neither is a note
that is simply present when you walk into a folder.

## Use it

Double-click **Folder Notes.cmd** (or the desktop shortcut). One small always-on-top panel appears.

Click any Explorer window. The panel shows that folder's note. Type in it. It saves by itself,
about a second after you stop typing. Clear the note completely and the file is deleted, which is
how you say "this folder has no note".

Select a file in Explorer and the panel jumps to that file's section, so a note about one image
lands on that image rather than on the folder.

Close the panel when you are done. It reopens where you left it, at the size you left it.

## The notes are not in this tool

Each note is a plain markdown file named `_NOTE.md`, sitting **inside the folder it describes**.

That is the whole design. The note is readable in VS Code, greppable, diffable, committed with the
project, and visible to any agent that reads the folder, with or without this tool installed.
Delete this tool tomorrow and every note you wrote still exists and still makes sense.

Notezilla, Stickies and FolderNotes all keep notes in their own database instead. A note only one
app can open is invisible to everything else you work with, which defeats the point.

Format:

```markdown
# Inspirations

What this folder is for.

## some-image.jpeg

The note about that one image.
```

The `## <filename>` headings are what the panel jumps to when you select a file. Headings are
matched with the extension or without it, because Explorer hides known extensions and reports
`shot` where the file is really `shot.jpeg`.

## Checks

```
powershell -File folder-notes.ps1 -SelfTest   # fast, no GUI
powershell -File folder-notes.ps1 -Probe      # prints every open Explorer window it can see
```

`-Probe` is the one that matters when something looks wrong. It lists each Explorer window with the
folder it resolved, marks which tab it considers active, shows the selected file, and says whether a
note exists. Two real bugs were found by reading its output and nothing else. See `ERRORS.md`.

## Known limits

- **English Windows only.** Picking the right tab in a tabbed window means parsing the window
  title, and both `- File Explorer` and `and N more tabs` are English strings.
- **Two tabs on same-named folders in one window** cannot be told apart, since the title carries the
  folder's name and not its path. The panel picks one rather than showing nothing.
- **Desktop, This PC and Recycle Bin are skipped.** They have no filesystem path, so there is
  nowhere to put a note.
- **The preview pane will not render `_NOTE.md`.** Windows has no built-in markdown preview handler.
  The file reads fine in VS Code; the panel is what makes it readable in Explorer.
