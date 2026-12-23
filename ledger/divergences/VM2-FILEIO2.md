## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| VM2-FILEIO2 | GUI save and close commands | The window manager's close runs `handle-delete-frame`: it deletes the frame when another one is visible, else runs `save-buffers-kill-emacs`, which offers to save each modified file and asks before it discards any. `C-x C-s` runs `save-buffer` | The keys run GNU's commands. A native close runs `romacs-gui-quit`, which ends the session at once unless a file buffer, hidden or not, is modified or a terminal runs; then one y/n question offers to discard them all, and any other input cancels it. | **Visible to the user**: a native close asks one question and offers no save. What `kill-buffer` leaves out is in VM2-BUFLIFE2, and FIFO behaviour without a reader in VM2-FILEIO1 | <!-- symbols: find-file, save-buffer, get-file-buffer, kill-buffer, buffer-modified-p, buffer-modified-tick, buffer-chars-modified-tick -->
