# LCModules

A LiveContainer module manager replacing the stock tweaks page: see signature status at a glance and sign only what is unsigned instead of re-signing a whole folder.

## Features

- Standalone Modules tab (disable the stock tweaks tab in LC's UIAddOn settings)
- Grouped by folder (UIAddOns / global / per-app), newest first
- Signature status badges, sign one or sign all unsigned (uses LC's internal signer and your imported certificate)
- Enable/disable, import, delete, rename, move between folders, share/export
- New folders, multi-select batch sign/delete, search
- Plugin self-update

## Install

Download `LCModules.dylib` from Releases, put it in `Documents/Tweaks/UIAddOns/`, sign and enable it in LiveContainer, then fully restart LC. Disable the stock tweaks tab in UIAddOn settings.

Signing calls LiveContainer's private `+[LCUtils signFilesWithURLs:completionHandler:]`; major LC changes may require updates. Restart LiveContainer after signing.
