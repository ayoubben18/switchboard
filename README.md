# Switchboard

A macOS app for the dev servers on your machine. Register a project once, then start it, stop it, open it and read its logs from one window, instead of typing the dev commands in a terminal.

It also finds servers you started yourself. Anything listening on a port from inside a project's folder shows up under that project, and you can stop or restart it like the ones Switchboard started. Git worktrees of a project appear under it with their own servers.

## Install

You need macOS 14 or later on an Apple Silicon Mac, and the Xcode Command Line Tools for the Swift compiler:

```sh
xcode-select --install   # skip if `swiftc --version` already works
```

Then clone and build:

```sh
git clone https://github.com/ayoubben18/switchboard.git
cd switchboard
./build.sh
open /Applications/Switchboard.app
```

`build.sh` compiles the app, signs it locally (ad hoc, no Apple developer account needed), and copies it to `/Applications`. If Switchboard is already running, it quits it first. Servers it started keep running and are found again on the next launch.

To update, pull and build again:

```sh
git pull && ./build.sh
```

## Add a project

Click **Add project** at the bottom of the sidebar (⌥⌘N). Pick the folder, then give the first service a command and the port it opens:

| Field | Example |
| --- | --- |
| Folder | `~/code/my-app` |
| Command | `exec pnpm dev` |
| Port | `3000`, labeled `Web` |

Commands run in a login shell (`zsh -lc`) inside the folder, so your `PATH`, `nvm`, `pnpm` and the rest work as they do in Terminal. Starting with `exec` lets Stop reach the server directly.

For several services, or options the form doesn't have, use **Edit** on a project. It opens the project as JSON.

## The config file

Projects are saved in `~/Library/Application Support/Switchboard/apps.json`. You can edit it by hand while the app is closed. Every key shown here is required except the ones marked optional:

```json
[
  {
    "id": "my-app",
    "name": "My app",
    "folder": "~/code/my-app",
    "notes": "Database first, then the web app.",
    "openPort": 3000,
    "services": [
      {
        "id": "db",
        "name": "Postgres",
        "kind": "containers",
        "command": "docker compose up -d --wait",
        "stopCommand": "docker compose stop",
        "ports": [{ "port": 5432, "label": "Postgres", "http": false, "path": "/" }],
        "env": {}
      },
      {
        "id": "web",
        "name": "Web",
        "kind": "process",
        "command": "exec pnpm dev",
        "ports": [{ "port": 3000, "label": "Web", "http": true, "path": "/" }],
        "env": { "NODE_ENV": "development" },
        "readySeconds": 60
      }
    ]
  }
]
```

Optional keys:

- `openPort` (project): the port **Open** goes to. Defaults to the first HTTP port.
- `worktrees` (project): `false` hides the folder's git worktrees.
- `dir` (service): a subfolder to run the command in.
- `stopCommand` (service): how to stop `containers` services.
- `stopSignal` (service): `"INT"` for tools that clean up on Ctrl+C. Default `"TERM"`.
- `readySeconds` (service): how long to wait for the first port before reporting a problem.
- `perWorktree` (service): whether each worktree runs its own copy. Processes do by default, containers are shared.

Logs are written to `~/Library/Logs/Switchboard/<project>--<service>.log`.

## How it works

```mermaid
flowchart LR
  A[apps.json<br/>your projects] --> D
  B[git worktree list<br/>copies of each project] --> D
  C[lsof and ps<br/>every listening port<br/>and the folder it runs in] --> D
  D{Match by folder} --> E[Window and menu bar]
  E -- Start --> F[zsh -lc command<br/>output to a log file]
  E -- Stop --> G[TERM or INT,<br/>then KILL]
```

Every two seconds Switchboard asks macOS which processes are listening on a TCP port, and in which folder each one runs. A process belongs to the project or worktree whose folder holds it most closely. The command and the port don't matter, so the same `pnpm dev` in three folders shows up in three places, and a server on a random port is still found.

If a project declares a port that a process from another folder already holds, the project says so, for example "Port 3000 is in use by Other app (node)", and offers to stop that process and start yours.

Stop sends TERM (or INT) to the server and everything it started, then KILL to whatever is still running a few seconds later. It only stops processes that belong to that project.

## Limits

- Only TCP ports are seen, not UDP.
- A process that changes its own folder after starting, or a daemon that detaches from its parent, may be matched to the wrong project or not at all.
- Containers run outside your folders, so they're matched by the ports you declare.

## License

[MIT](LICENSE)
