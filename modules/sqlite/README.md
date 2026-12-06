# Godot VSK SQLite

This is a [SQLite](https://github.com/V-Sekai/godot-vsk-sqlite) wrapper for the Godot Engine.

## Storage

- `open` opens a file through SQLite's stock VFS (unix, or win32 on Windows). `open_in_memory` and `open_buffered` (used for `res://`) use SQLite's memory storage.
- The module builds on every platform, the web included.
- On the web, `user://` is Godot's IndexedDB-backed file system (IDBFS). SQLite writes the file in memory. The writes reach IndexedDB at Godot's next IDBFS sync: after a `FileAccess` write closes, on `JavaScriptBridge.force_fs_sync()`, or when the engine quits. A tab closed or killed before that sync loses the writes since the last one. The data survives a reload only after a sync.

## Installation

1. Clone the repository using git.

   ```
   git clone https://github.com/V-Sekai/godot-vsk-sqlite.git sqlite
   ```

## Example Usage

- [SQL Queries](https://github.com/V-Sekai/godot-vsk-sqlite/blob/master/demo/SQLite/sql_queries.gd)
- [Game Highscore](https://github.com/V-Sekai/godot-vsk-sqlite/blob/master/demo/SQLite/game_highscore.gd)
- [Item Libraries](https://github.com/V-Sekai/godot-vsk-sqlite/blob/master/demo/SQLite/item_database.gd)

## Credits

This engine module for Godot is based on `gdsqlite-native` by Khairul Hidayat in 2017.
