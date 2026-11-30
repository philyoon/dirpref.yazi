# dirpref.yazi

[![test](https://github.com/philyoon/dirpref.yazi/actions/workflows/test.yml/badge.svg)](https://github.com/philyoon/dirpref.yazi/actions/workflows/test.yml)

Remembers sort order, linemode and show-hidden per folder in Yazi. Change them in a folder
with your usual keys, and Yazi brings them back the next time you enter that folder, even
after a restart.

Plain Lua, nothing else to install, and no keymap changes. Tested on Yazi 26.9.1, on macOS
and Linux (CI runs both).

## What it saves

Every per-tab preference Yazi has:

| Field | Values |
| --- | --- |
| `sort_by` | `alphabetical`, `natural`, `mtime`, `btime`, `extension`, `size`, `random`, `none` |
| `sort_reverse`, `sort_dir_first`, `sort_sensitive`, `sort_translit` | `true` / `false` |
| `linemode` | `none`, `size`, `mtime`, `btime`, `permissions`, `owner` |
| `show_hidden` | `true` / `false` |

Yazi keeps these prefs per tab, not per folder. So a folder with nothing saved gets your
`yazi.toml` defaults (`[mgr]`) back when you enter it; otherwise one folder's sort would
carry into the next. Setting a folder back to the defaults, or clearing it (see Setup),
removes its entry.

While the current folder has an entry, the header shows `[pref]` after its path, so a
folder that sorts differently from the rest says why.

## Setup

```sh
ya pkg add philyoon/dirpref
```

Then in `~/.config/yazi/init.lua`:

```lua
require("dirpref"):setup()
```

To clear the current folder's entry (forget its prefs and go back to the defaults), bind
`plugin dirpref clear` to a key in `~/.config/yazi/keymap.toml`. `, c` is free in Yazi's
default keymap and sits with the other sort keys:

```toml
[[mgr.prepend_keymap]]
on   = [ ",", "c" ]
run  = "plugin dirpref clear"
desc = "Clear this folder's saved prefs"
```

Remove any `ind-sort` handler you already have (for example the "Folder-specific rules"
tip from the Yazi docs): it would fight with this plugin over the sort order.

## Storage

One JSON file, keyed by each folder's absolute path:

```
$XDG_STATE_HOME/yazi/dirpref.json      (default ~/.local/state/yazi/dirpref.json)
```

```json
{
  "/Users/me/Downloads": {
    "sort_by": "mtime", "sort_reverse": true, "sort_dir_first": false,
    "sort_sensitive": false, "sort_translit": false,
    "linemode": "mtime", "show_hidden": false
  }
}
```

The file is read once at startup; lookups after that are in memory. It is written only when
a folder's prefs change: the plugin re-reads it, merges the one changed folder, and swaps
the new file in with a rename. That way entries saved by another Yazi window are kept. If
the file can't be parsed, the plugin shows an error and leaves it alone rather than
overwrite it. A save that fails (a read-only folder, a full disk) also shows an error;
the change still applies for the rest of the session but is not saved.

You can edit the file by hand while Yazi is closed. Delete an entry to forget a folder.

## How it works

It uses Yazi's built-in events, taken from the source of the `cd`, `sort` and `hidden`
actions:

- `ind-stash` fires inside `cd` while the old folder is still current. The plugin compares
  that folder's prefs with what it entered with, and saves them if they differ.
- `ind-hidden` and `ind-sort` fire right after, for the new folder. The plugin fills in the
  saved prefs (or the defaults) and sets the linemode.
- `key-sort` and `key-hidden` fire when you change sort or hidden by key. The plugin saves
  right after the change is applied.
- `key-quit` and `key-close` fire when you quit or close a tab with a key bound to Yazi's own
  `quit` or `close`. The plugin saves the current folder's prefs on the spot, which catches a
  linemode change made just before.

`ind-hidden` and `ind-sort` also fire every time files in the folder change. The plugin
applies prefs only during a `cd`, so a file appearing doesn't undo a change you just made.

## Limits

- **Linemode is saved when you leave the folder, close the tab, or quit with Yazi's own quit
  key.** Yazi has no event for linemode, and `key-quit` fires only for a key bound to the
  built-in `quit`. A quit sent by a plugin or a script (`ya emit quit`, or `q` bound to
  another plugin's quit command) misses a linemode change made just before; so does a killed
  process. So does Yazi's own quit when another plugin's `key-quit` handler cancels it
  (returns nil) to quit its own way: Yazi runs the handlers in no fixed order, and a cancel
  skips the ones not run yet. Sort and hidden are saved immediately. If `q` runs another plugin's quit, put
  `plugin dirpref save` first in that binding:

  ```toml
  [[mgr.prepend_keymap]]
  on  = "q"
  run = [ "plugin dirpref save", "plugin other-plugin quit" ]
  ```
- **Prefs follow the path.** Rename or move a folder and its prefs stay with the old path.
- **Only the active tab is tracked.** The plugin reads the active tab's folder and prefs, so a
  `cd` that happens in a background tab (started by another plugin, for example) is handled
  as if it were in the active tab.
- The folder Yazi starts in gets its prefs a moment after startup, once the file is loaded.

## Development

```sh
tests/e2e.sh
```

Runs a real Yazi in a detached tmux session with only this plugin and the default keymap,
presses keys with `tmux send-keys`, and checks the JSON store and the screen (19 checks,
about 30 seconds). Needs `yazi`, `ya`, `tmux` and `jq`. Set `E2E_KEEP=1` to keep the temp
folder after a passing run.

CI runs it on every push against the pinned Yazi release (`test.yml`), and once a week
against Yazi's nightly build (`nightly.yml`), so a change in an upcoming release shows up
before it ships.

Keys go through tmux rather than `ya emit-to` because `key-sort` and `key-hidden` fire only
for real key presses.

Developing from a checkout symlinked into `~/.config/yazi/plugins` while `package.toml` also
lists the plugin: `ya pkg install` and `upgrade` write the published files through the
symlink and leave them read-only (`chmod u+w` them again), and abort the whole command when
the checkout differs from the pinned revision. So `ya pkg upgrade` can't bump the pin after a
push; get the new `rev` and `hash` from a throwaway config instead: put a `package.toml` with
only this entry (old pin) in an empty folder, run `YAZI_CONFIG_HOME=<folder> ya pkg install`,
then `YAZI_CONFIG_HOME=<folder> ya pkg upgrade philyoon/dirpref`, and copy the two lines over.

Hook handlers (`ps.sub`) run in sync context: an async call there (`fs.*`) raises "attempt
to yield from outside a coroutine", and an error in a hook silently cancels the action, so
`q` just does nothing. Wrap a suspect handler in `pcall` and write the error to a file to
see it.

## See also

- [pref-by-location.yazi](https://github.com/boydaihungst/pref-by-location.yazi) (deprecated):
  the same idea, with a save key instead of saving automatically, plus rules that match
  folders by Lua pattern.

## License

MIT
