# arch-cleanup

A simple cleanup script for Arch-based systems written in bash

## What it does

- Removes orphaned packages
- Clears old pacman package cache with adjustable aggressiveness (see `-p`)
- Removes uninstalled package cache
- Cleans the AUR cache of paru and/or yay, whichever are installed (AUR only, the pacman cache is handled by `paccache`)
- Removes unused flatpak runtimes (if flatpak is installed)
- Deletes leftover pacman temp directories
- Removes systemd coredumps
- Cleans system cache with adjustable aggressiveness (see `-c`)
- Cleans system trash (including trash on mounted drives)
- Steps run in the order above
- Checklist to pick which steps to run, with the size each one frees
- Calculates size to be freed before committing
- Dry-run mode to preview what would be removed

## Requirements

- `pacman-contrib` (for `paccache`)
```bash
sudo pacman -S pacman-contrib
```

## Installation

- Clone and run directly:
```bash
git clone https://github.com/arisvlastaras/arch-cleanup.git
cd arch-cleanup
chmod +x arch-cleanup.sh
./arch-cleanup.sh
```
- Or copy to `/usr/local/bin/` for global access:
```bash
git clone https://github.com/arisvlastaras/arch-cleanup.git
cd arch-cleanup
sudo cp arch-cleanup.sh /usr/local/bin/arch-cleanup
sudo chmod +x /usr/local/bin/arch-cleanup
```
- Or symlink into `~/.local/bin`, so `git pull` in the clone updates it (don't move or delete the clone):
```bash
git clone https://github.com/arisvlastaras/arch-cleanup.git
cd arch-cleanup
chmod +x arch-cleanup.sh
mkdir -p ~/.local/bin
ln -sf "$PWD/arch-cleanup.sh" ~/.local/bin/arch-cleanup
```
`~/.local/bin` must be on your `PATH`.

## Usage
```bash
arch-cleanup       # interactive checklist
arch-cleanup -y    # noconfirm, run every step
arch-cleanup -n    # dry run, nothing is removed
arch-cleanup -n -y # dry run without prompts
arch-cleanup -p medium # keep only the newest version of each package
arch-cleanup -c high # remove all of ~/.cache
arch-cleanup -h    # help
```

### Checklist

Run in a terminal without `-y`, the script opens a checklist of the steps that apply to your system (there is an AUR step for each of paru and yay that is installed, and the flatpak step only shows up if flatpak is installed). Everything starts ticked. Below the steps is a no-confirm option, unticked by default, which stops pacman, the AUR helper and flatpak from asking for confirmation (the same as `-y` for the ticked steps).

| Key | Action |
|---|---|
| `↑`/`↓` or `k`/`j` | move |
| `space` | tick/untick |
| `a` | tick/untick all |
| `←`/`→` or `h`/`l` | move the level slider of the pacman cache or `~/.cache` step at the cursor |
| `enter` | run the ticked steps |
| `q` | quit without removing anything |

Under the list, a short description explains the step at the cursor (for the pacman cache and `~/.cache` steps, also what the selected level removes). Steps with a known size show it next to them, and a gauge above the list shows the total for the ticked steps out of everything the list can free. The package cache steps (`paccache`, orphans, AUR, flatpak) aren't included in that total. When input isn't a terminal (e.g. piped), the script falls back to Y/n prompts; if input closes, it stops (steps already run stay done).

The checklist stretches to the terminal's width, with the key hints on the bottom row.

If the terminal is too short for the logo and broom, the checklist switches to a compact layout (title, gauge and list). If even that doesn't fit, or the terminal is narrower than 75 columns, it asks you to resize and redraws once it fits.

Output is colored when it goes to a terminal. Set `NO_COLOR=1` to turn colors off. Without a UTF-8 locale, the checklist uses plain ASCII characters.

### Pacman cache levels (`-p`)

| Level | Removes from the pacman cache (`CacheDir` in `pacman.conf`) |
|---|---|
| `low` (default) | all but the newest 3 versions of each package (`paccache -rk3`) |
| `medium` | all but the newest version of each package (`paccache -rk1`) |
| `high` | everything, installed versions included (`paccache -rk0`), so you can't downgrade or reinstall offline |

### Cache levels (`-c`)

| Level | Removes from `~/.cache` |
|---|---|
| `low` | files not modified in 30 days, shader caches and AUR helper clones (`paru`, `yay`) kept |
| `medium` (default) | everything except shader caches |
| `high` | everything, shader caches included |

The kept shader caches and the 30 day cutoff are set by `KEEP_CACHES` and `CACHE_AGE` at the top of the script.

`~/.cache` and `~/.local/share/Trash` follow `XDG_CACHE_HOME` and `XDG_DATA_HOME` when set.

### Trash on other drives

Only mounts backed by a block device (`/dev/...`) are searched, so network and FUSE mounts are skipped. A trash dir is skipped with a warning if it, or its `files`, `info` or `expunged` dir, is a symlink or isn't owned by you, or if a shared `.Trash` lacks the sticky bit. When one is skipped, KDE isn't told the trash was emptied (`ktrash6 --empty` would also empty the skipped one).

### Safety checks

The script refuses to run as root, exits if `paccache` is missing, and exits if pacman is currently running (`db.lck` exists in `DBPath`). If pacman starts later, each pacman step waits for it to finish. It asks for the sudo password before the first step that needs root; if that fails, it stops and lists the step.

If a cleanup step fails, the script carries on with the rest, lists the failed steps at the end and exits with status 1. Without no-confirm, answering no to pacman, an AUR helper or flatpak isn't counted as a failure.
